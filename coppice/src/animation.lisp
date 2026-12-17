;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Motion: curves, per-event animation settings, the animation clock, and the
;;;; transitions coppice moves with them (docs/config-and-control.md §5.8.1,
;;;; D251, D252).
;;;;
;;;; A curve maps elapsed time to progress.  A duration-based curve is a function
;;;; from 0..1 to an eased value; a spring is a damped oscillator whose settle time
;;;; is its own duration, so the caller's duration does not apply to it.  Built-in
;;;; names cover the common cases, a cubic Bézier or a spring may be written
;;;; directly, and DEFINE-CURVE registers a reusable name.
;;;;
;;;; An animation is a key, a curve, a duration and two functions: UPDATE receives
;;;; the eased progress and changes the scene, FINISH puts the final state back and
;;;; does what had to wait until the motion ended.  A physics animation instead
;;;; carries a STEP function called with elapsed seconds and answering true when it
;;;; has settled.  There is no retained timeline and no animation library: the
;;;; compositor keeps a list on itself, the reactor timer wakes it at about sixty
;;;; frames a second while the list is not empty, and a frame is requested after
;;;; every tick.
;;;;
;;;; Every event has its own table (windows in and out, move, resize, minimize,
;;;; workspaces, overview, scratchpad, dialogs, border, dim-unfocused, layers and
;;;; drag physics), all inheriting the top-level :ENABLED, :DURATION and :CURVE.
;;;; The built-in defaults keep every duration at zero, so a session that says
;;;; nothing still moves instantly.

(in-package #:cl-user)

(in-package #:coppice)

(defvar *animation-clock* #'ffi:monotonic-seconds
  "The function an animation reads the current time from, in seconds.

It is a variable so a test can drive progress by hand: binding it to a closure over a
number makes a transition advance exactly as far as the test says without sleeping.")

(defun animation-now ()
  "The current time on the animation clock, in seconds."
  (funcall *animation-clock*))

;;; ---------------------------------------------------------------------------
;;; Curves
;;; ---------------------------------------------------------------------------

(defstruct (animation-curve (:constructor %make-animation-curve (name function spring-p duration)))
  "One resolved curve: its name, evaluator, whether it is a spring, and its length.

FUNCTION takes progress 0..1 for a duration-based curve and elapsed seconds for a
spring.  DURATION is the event's duration for the former and the spring's own settle
time for the latter.  A spring's values may exceed 1 while it overshoots."
  name function spring-p duration)

(defvar *animation-curve-registry* (make-hash-table :test #'equal)
  "Named curves a configuration registered with DEFINE-CURVE, keyed by upper-case name.")

(defun clear-custom-curves ()
  "Drop every curve DEFINE-CURVE registered, so a reload starts from the built-ins."
  (clrhash *animation-curve-registry*))

(defun define-curve (name spec)
  "Register the curve called NAME as SPEC and return NAME.

NAME is a symbol or a string and SPEC is anything RESOLVE-ANIMATION-CURVE accepts: a
built-in keyword, a cubic Bézier as a four-number list or comma-separated string, a
spring as (:SPRING DAMPING STIFFNESS) or \"spring:DAMPING,STIFFNESS\", a function, or
another registered name.  A configuration reload clears these definitions.

    (define-curve :my-bezier '(0.05 0.9 0.1 1.0))
    (define-curve :my-bounce '(:spring 0.5 200))"
  (let* ((key (string-upcase (string name)))
         (curve (resolve-animation-curve spec)))
    (setf (gethash key *animation-curve-registry*) curve)
    name))

(defun define-effect (name &rest options)
  "Register the shader effect called NAME and return its normalised keyword.

OPTIONS are passed to CF.RENDER:DEFINE-EFFECT: :GLSL is a GLES2 fragment shader
following the effect contract, :PIXEL is an optional CPU function of (U V PROGRESS
WIDTH HEIGHT) returning the source UV, and :DESCRIPTION is prose.  A configuration
reload clears effects registered this way and re-evaluates the file from the shipped
presets.

    (define-effect :glow :glsl my-shader :description custom-preset)"
  (apply #'render:define-effect name options))

(defun split-curve-parameters (text)
  "TEXT split on commas, semicolons and whitespace, as a list of trimmed strings."
  (loop for start = 0 then (1+ end)
        while (< start (length text))
        for end = (or (position-if (lambda (c) (member c '(#\, #\; #\Space #\Tab)))
                                   text :start start)
                      (length text))
        when (> end start)
          collect (string-trim " " (subseq text start end))))

(defun parse-curve-string (text)
  "Parse TEXT as a spring (:SPRING DAMPING STIFFNESS) or a four-number Bézier.
Returns a curve spec list, or signals an error naming TEXT."
  (let* ((trimmed (string-trim " " text))
         (lower (string-downcase trimmed)))
    (cond
      ((uiop:string-prefix-p "spring" lower)
       (let* ((colon (position #\: trimmed))
              (rest (if colon (subseq trimmed (1+ colon)) (subseq trimmed 6)))
              (parts (split-curve-parameters rest)))
         (unless (= 2 (length parts))
           (error "a spring curve needs damping and stiffness, not ~S" text))
         (list :spring (parse-real parts :name text)
               (parse-real (cdr parts) :name text))))
      (t
       (let ((parts (split-curve-parameters trimmed)))
         (unless (= 4 (length parts))
           (error "a cubic Bézier curve needs four numbers, not ~S" text))
         (list (parse-real parts :name text) (parse-real (cdr parts) :name text)
               (parse-real (cddr parts) :name text)
               (parse-real (cdddr parts) :name text)))))))

(defun parse-real (parts &key name)
  "First of PARTS as a real number, or an error naming NAME and the bad text."
  (let ((value (ignore-errors (let ((*read-eval* nil))
                                (read-from-string (first parts))))))
    (unless (realp value)
      (error "~S is not a number in curve ~S" (first parts) name))
    (float value 1d0)))

(defun curve-input-number (value what spec)
  "VALUE as a real, or an error naming WHAT and SPEC."
  (let ((number (typecase value
                  (real (float value 1d0))
                  (string (ignore-errors (let ((*read-eval* nil))
                                           (read-from-string (string-trim " " value)))))
                  (t nil))))
    (unless (realp number)
      (error "~S needs a number for ~A, not ~S" spec what value))
    (float number 1d0)))

(defun bezier-component (t-or-u a1 a2)
  "Cubic Bézier coordinate at parameter U with control points A1 and A2."
  (let ((u (- 1d0 t-or-u)))
    (+ (* 3d0 u u t-or-u a1)
       (* 3d0 u t-or-u t-or-u a2)
       (* t-or-u t-or-u t-or-u))))

(defun make-bezier-function (x1 y1 x2 y2 spec)
  "A function evaluating the cubic Bézier (0,0), (X1,Y1), (X2,Y2), (1,1).

X coordinates are held to 0..1 so the curve is a function of time; a y outside
0..1 is allowed because an overshooting ease is a real curve."
  (let ((x1 (max 0d0 (min 1d0 x1)))
        (x2 (max 0d0 (min 1d0 x2))))
    (lambda (x)
      (let ((x (float x 1d0)))
        (cond
          ((<= x 0d0) 0d0)
          ((>= x 1d0) 1d0)
          (t
           (let ((t-param
                   (if (and (= x1 0d0) (= x2 0d0))
                       0d0
                       ;; Bisection is plenty: twenty-four iterations get
                       ;; within a millionth of the parameter and cannot
                       ;; diverge on a flat curve the way Newton can.
                       (let ((low 0d0) (high 1d0) (middle 0.5d0))
                         (dotimes (i 24)
                           (setf middle (* 0.5d0 (+ low high)))
                           (let ((value (bezier-component middle x1 x2)))
                             (if (< value x)
                                 (setf low middle)
                                 (setf high middle))))
                         middle))))
             (bezier-component t-param y1 y2))))))))

(defun spring-value-at (damping stiffness elapsed)
  "The step response of a spring at ELAPSED seconds, starting at 0 and aiming at 1.

DAMPING is the damping ratio: below 1 overshoots, 1 arrives without overshoot, above 1
approaches more slowly.  STIFFNESS is the squared natural frequency, so greater
stiffness settles faster."
  (let* ((zeta (max 1d-6 damping))
         (omega (sqrt (max 1d-6 stiffness)))
         (time (max 0d0 (float elapsed 1d0))))
    (cond
      ((= time 0d0) 0d0)
      ((< zeta 1d0)
       (let* ((omega-d (* omega (sqrt (- 1d0 (* zeta zeta)))))
              (envelope (exp (- (* zeta omega time)))))
         (- 1d0 (* envelope (+ (cos (* omega-d time))
                               (* (/ zeta (sqrt (- 1d0 (* zeta zeta))))
                                  (sin (* omega-d time))))))))
      ((<= (abs (- zeta 1d0)) 1d-6)
       (- 1d0 (* (exp (- (* omega time))) (+ 1d0 (* omega time)))))
      (t
       (let* ((root (sqrt (- (* zeta zeta) 1d0)))
              (r1 (* -1d0 omega (- zeta root)))
              (r2 (* -1d0 omega (+ zeta root)))
              (denominator (- r2 r1)))
         (- 1d0 (/ (- (* r2 (exp (* r1 time)))
                      (* r1 (exp (* r2 time))))
                   denominator)))))))

(defun spring-settle-duration (damping stiffness)
  "How long DAMPING and STIFFNESS take to settle within a thousandth of the target,
in seconds.  A spring has no duration the caller can choose, so this is its own."
  (let ((elapsed 0d0)
        (within 0)
        (step (/ 1d0 200d0)))
    (loop while (< elapsed 20d0)
          for value = (spring-value-at damping stiffness elapsed)
          do (if (< (abs (- 1d0 value)) 1d-3)
                 (incf within)
                 (setf within 0))
             (when (>= within 10)
               (return (max step (+ elapsed (* step 2)))))
             (incf elapsed step)
          finally (return 20d0))))

(defun make-spring-curve (damping stiffness name)
  "An ANIMATION-CURVE for the spring DAMPING and STIFFNESS, named NAME."
  (let ((damping (max 0.01d0 (min 100d0 damping)))
        (stiffness (max 1d-3 stiffness)))
    (%make-animation-curve
     name
     (lambda (elapsed) (spring-value-at damping stiffness elapsed))
     t
     (spring-settle-duration damping stiffness))))

(defun builtin-curve (name)
  "The built-in ANIMATION-CURVE NAME names, or NIL when it names none."
  (flet ((bezier (x1 y1 x2 y2)
           (%make-animation-curve
            name (make-bezier-function x1 y1 x2 y2 name) nil 0d0))
         (fn (function)
           (%make-animation-curve name function nil 0d0)))
    (case name
      (:linear (fn (lambda (x) x)))
      (:ease (bezier 0.25d0 0.1d0 0.25d0 1d0))
      (:ease-in (bezier 0.42d0 0d0 1d0 1d0))
      (:ease-out (bezier 0d0 0d0 0.58d0 1d0))
      (:ease-in-out (bezier 0.42d0 0d0 0.58d0 1d0))
      (:ease-in-cubic (fn (lambda (x) (* x x x))))
      (:ease-out-cubic (fn (lambda (x) (- 1d0 (expt (- 1d0 x) 3)))))
      (:ease-in-out-cubic
       (fn (lambda (x)
             (if (< x 0.5d0)
                 (* 4d0 x x x)
                 (- 1d0 (/ (expt (- 2d0 (* 2d0 x)) 3) 2d0))))))
      (:ease-out-quad (fn (lambda (x) (- 1d0 (* (- 1d0 x) (- 1d0 x))))))
      (:snappy (bezier 0.2d0 0.9d0 0.1d0 1d0))
      (:bounce (make-spring-curve 0.45d0 900d0 name))
      (:elastic (make-spring-curve 0.25d0 700d0 name))
      (t nil))))

(defun resolve-animation-curve (spec)
  "SPEC as an ANIMATION-CURVE.

SPEC is a built-in keyword (:LINEAR, :EASE, :EASE-IN, :EASE-OUT, :EASE-IN-OUT,
:EASE-IN-CUBIC, :EASE-OUT-CUBIC, :EASE-IN-OUT-CUBIC, :EASE-OUT-QUAD, :SNAPPY,
:BOUNCE, :ELASTIC), a name registered with DEFINE-CURVE, a function of progress,
a cubic Bézier as four numbers or a comma-separated string, or a spring as
(:SPRING DAMPING STIFFNESS) or \"spring:DAMPING,STIFFNESS\".  Signals an error for
anything else, because a mistyped curve in a configuration file should name itself
rather than silently falling back."
  (cond
    ((typep spec 'animation-curve) spec)
    ((functionp spec) (%make-animation-curve :function spec nil 0d0))
    ((stringp spec) (resolve-animation-curve (parse-curve-string spec)))
    ((and (listp spec) (member (first spec) '(:spring :bezier) :test #'eq))
     (ecase (first spec)
       (:spring
        (unless (= 3 (length spec))
          (error "a spring curve needs damping and stiffness, not ~S" spec))
        (make-spring-curve (curve-input-number (second spec) "damping" spec)
                           (curve-input-number (third spec) "stiffness" spec)
                           spec))
       (:bezier
        (unless (= 5 (length spec))
          (error "a cubic Bézier curve needs four numbers, not ~S" spec))
        (destructuring-bind (x1 y1 x2 y2) (mapcar (lambda (v)
                                                    (curve-input-number v "a Bézier coordinate"
                                                                        spec))
                                                  (rest spec))
          (%make-animation-curve
           spec (make-bezier-function x1 y1 x2 y2 spec) nil 0d0)))))
    ((and (listp spec) (= 4 (length spec)) (every #'realp spec))
     (resolve-animation-curve (cons :bezier spec)))
    ((and (listp spec) (= 2 (length spec)) (every #'realp spec))
     ;; A two-number list is the shortest way to write a spring.
     (resolve-animation-curve (list* :spring spec)))
    ((symbolp spec)
     (or (builtin-curve (and (keywordp spec) spec))
         (gethash (string-upcase (symbol-name spec)) *animation-curve-registry*)
         (error "unknown curve ~S; use a built-in name, a Bézier, a spring, a function, ~
or a curve registered with DEFINE-CURVE" spec)))
    ((realp spec)
     (error "~S is not a curve; write a built-in name, four Bézier numbers, a spring ~
(:spring damping stiffness) or a function" spec))
    (t (error "~S is not a curve" spec))))

(defun easing-function (easing)
  "The function EASING names, mapping progress 0..1 to an eased 0..1.

Kept for callers that only want a duration-based curve; a spring is evaluated at its
own timeline and RESOLVE-ANIMATION-CURVE is what the animation clock uses."
  (let ((curve (resolve-animation-curve easing)))
    (if (animation-curve-spring-p curve)
        (let ((duration (max 1d-3 (animation-curve-duration curve))))
          (lambda (x) (funcall (animation-curve-function curve) (* x duration))))
        (animation-curve-function curve))))

(defun curve-value-at (curve elapsed duration)
  "CURVE's value at ELAPSED seconds over DURATION, clamped for a duration curve.

A spring is read at elapsed seconds directly and may overshoot; a duration curve sees
a raw progress clamped to 0..1 so a frame that arrives late stops at the end rather
than running past it."
  (if (animation-curve-spring-p curve)
      (funcall (animation-curve-function curve) elapsed)
      (funcall (animation-curve-function curve)
               (if (plusp duration)
                   (max 0d0 (min 1d0 (/ elapsed duration)))
                   1d0))))

;;; ---------------------------------------------------------------------------
;;; What each event is configured to do
;;; ---------------------------------------------------------------------------

(defparameter +animation-event-kinds+
  '(:windows-in :windows-out :windows-minimize :windows-move :windows-resize
    :windows-opacity :workspaces :overview :scratchpad :dialogs :border
    :dim-unfocused :layers :windows-drag)
  "The event tables SET-ANIMATIONS takes, in documentation order.")

(defparameter +animation-event-defaults+
  '((:windows-in :style :fade :scale 0.5d0)
    (:windows-out :style :fade :scale 0.8d0)
    (:windows-minimize :scale 0.5d0)
    (:windows-move :style :slide)
    (:windows-resize :style :slide)
    (:windows-opacity :style :fade)
    (:workspaces :style :fade)
    (:overview :style :fade)
    (:scratchpad :style :fade :dim 0.8d0 :blur nil)
    (:dialogs :style :fade :dim 0.3d0)
    (:border :style :color)
    (:dim-unfocused :style :fade :dim 0.0d0)
    (:layers :style :fade)
    (:windows-drag :physics nil))
  "Per-event defaults for fields an event does not name.

Durations default to the top-level :DURATION (zero out of the box), curves to the
top-level :CURVE, and the style and dim values here are what a table means when it
only sets :ENABLED or :DURATION.")

(defstruct (animation-event
            (:constructor make-animation-event
                (&key (enabled t) duration curve style scale dim blur physics
                      (stiffness 36.0d0) (damping 6.5d0) (coupling 100.0d0)
                      (pointer-response 2.0d0) (max-displacement-px 200.0d0)
                      (settle-after-pause-s 0.25d0) workspace-curve effect)))
  "One event table: overrides and its own extras.

ENABLED and DURATION/CURVE override the top-level defaults; nil duration or curve
means inherit.  STYLE, SCALE, DIM and BLUR are the event's visual values; PHYSICS
turns on the elastic-sheet drag and the tuning slots are its clamps."
  (enabled t)
  (duration nil)
  (curve nil)
  (style nil)
  (scale nil)
  (dim nil)
  (blur nil)
  (physics nil)
  (workspace-curve nil)
  (effect nil)
  (stiffness 36.0d0)
  (damping 6.5d0)
  (coupling 100.0d0)
  (pointer-response 2.0d0)
  (max-displacement-px 200.0d0)
  (settle-after-pause-s 0.25d0))

(defstruct (animation-settings (:constructor %make-animation-settings))
  "The session's motion settings: the master switch, defaults and event tables."
  (enabled t)
  (duration 0d0)
  (curve :ease-out-cubic)
  (events nil))

(defun animation-settings-of (compositor)
  "COMPOSITOR's ANIMATION-SETTINGS, creating the default ones on first use."
  (or (compositor-animation-settings compositor)
      (setf (compositor-animation-settings compositor)
            (%make-animation-settings))))

(defun animation-event-settings (compositor kind)
  "The ANIMATION-EVENT table for KIND on COMPOSITOR, creating it on first use."
  (let* ((settings (animation-settings-of compositor))
         (entry (assoc kind (animation-settings-events settings))))
    (or (cdr entry)
        (let ((event (make-animation-event)))
          (push (cons kind event) (animation-settings-events settings))
          event))))

(defun animation-event-default (kind key)
  "KIND's default for KEY from +ANIMATION-EVENT-DEFAULTS+, or NIL."
  (let ((plist (getf +animation-event-defaults+ kind)))
    (getf plist key)))

(defun event-animation-enabled-p (compositor kind)
  "True when KIND is switched on in COMPOSITOR and the master switch is on.

This is the question DIM/BLUR and drag physics ask -- a value that stays active even
when its fade is disabled -- while a transition asks EVENT-ANIMATION-TIMING, which
also requires a positive duration or a spring."
  (and (animation-settings-of compositor)
       (animation-settings-enabled (animation-settings-of compositor))
       (animation-event-enabled (animation-event-settings compositor kind))))

(defun event-animation-timing (compositor kind)
  "COMPOSITOR's live timing for KIND, as three values: active, duration and curve.

ACTIVE is true only when the master switch and the event are enabled and the resolvee
has a positive duration (a spring brings its own, so a zero configured duration does
not disable it).  DURATION and CURVE are the resolved values either way so a caller
can ask what would be used."
  (let* ((settings (animation-settings-of compositor))
         (event (animation-event-settings compositor kind))
         (curve (resolve-animation-curve
                 (or (animation-event-curve event)
                     (animation-settings-curve settings))))
         (raw (or (animation-event-duration event)
                  (animation-settings-duration settings)
                  0d0))
         (duration (if (animation-curve-spring-p curve)
                       (animation-curve-duration curve)
                       (float raw 1d0))))
    (values (and (animation-settings-enabled settings)
                 (animation-event-enabled event)
                 (plusp duration))
            duration curve)))

(defun event-animation-workspace-timing (compositor kind)
  "COMPOSITOR's live timing for KIND using its :WORKSPACE-CURVE when one is set.

Same three values as EVENT-ANIMATION-TIMING, but the overview's filmstrip curve
overrides the event's own curve for navigation."
  (let* ((settings (animation-settings-of compositor))
         (event (animation-event-settings compositor kind))
         (curve (resolve-animation-curve
                 (or (animation-event-workspace-curve event)
                     (animation-event-curve event)
                     (animation-settings-curve settings))))
         (raw (or (animation-event-duration event)
                  (animation-settings-duration settings)
                  0d0))
         (duration (if (animation-curve-spring-p curve)
                       (animation-curve-duration curve)
                       (float raw 1d0))))
    (values (and (animation-settings-enabled settings)
                 (animation-event-enabled event)
                 (plusp duration))
            duration curve)))

(defun event-style (compositor kind)
  "The style keyword KIND is configured with on COMPOSITOR, or the event's default."
  (or (animation-event-style (animation-event-settings compositor kind))
      (animation-event-default kind :style)
      :fade))

(defun event-scale (compositor kind)
  "The scale KIND is configured with on COMPOSITOR, or the event's default."
  (or (animation-event-scale (animation-event-settings compositor kind))
      (animation-event-default kind :scale)
      0.5d0))

(defun event-dim (compositor kind)
  "The dim value KIND is configured with on COMPOSITOR, or the event's default.

Dim values stay in force when animation is disabled, which is what makes an unfocused
window darken or a scratchpad backdrop appear without a fade."
  (or (animation-event-dim (animation-event-settings compositor kind))
      (animation-event-default kind :dim)
      0d0))

(defun event-blur (compositor kind)
  "The blur value KIND is configured with on COMPOSITOR, or the event's default."
  (or (animation-event-blur (animation-event-settings compositor kind))
      (animation-event-default kind :blur)
      nil))

(defun event-effect (compositor kind)
  "The shader effect KIND is configured with on COMPOSITOR, or NIL.

`:NONE` is treated as no effect, as is an unset table, so a transition always has a
simple question to ask before touching any scene node."
  (let ((value (animation-event-effect (animation-event-settings compositor kind))))
    (and value (not (eq value :none)) value)))

;;; ---------------------------------------------------------------------------
;;; Setters
;;; ---------------------------------------------------------------------------

(defun check-animation-duration (value name)
  "VALUE as a non-negative number of seconds, or an error naming NAME."
  (unless (and (realp value) (not (minusp value)))
    (error "~A must be a non-negative number of seconds, not ~S" name value))
  (float value 1d0))

(defun check-animation-style (kind value)
  "VALUE as a style keyword KIND may use, or an error naming the options."
  (let* ((style (config-keyword value))
         (allowed (case kind
                    ((:windows-in :windows-out)
                     '(:popin :zoom :slide :fade :none))
                    (:workspaces '(:fade :slide :reveal))
                    (:overview '(:fade :slide :none))
                    ((:windows-minimize :windows-resize :windows-opacity
                      :scratchpad :dialogs :border :dim-unfocused :layers)
                     '(:fade :slide :popin :zoom :color :none))
                    (t '(:fade :none)))))
    (unless (member style allowed :test #'eq)
      (error "~S is not a ~S style; use one of ~{~S~^, ~}" value kind allowed))
    style))

(defun check-animation-dim (value name)
  "VALUE as an opacity 0..1, or an error naming NAME."
  (unless (and (realp value) (<= 0 value 1))
    (error "~A must be between 0 and 1, not ~S" name value))
  (float value 1d0))

(defun clamp-animation-tuning (value low high name)
  "VALUE clamped to LOW..HIGH, logging when the configuration wrote something else.

Umbrel clamps out-of-range drag tuning and logs a diagnostic; keeping the session
alive with a value that can be simulated is better than refusing to start over a
tuning knob."
  (let ((number (float value 1d0)))
    (cond
      ((< number low)
       (srv:log-message :warn "animation: ~A ~S is below ~S; using ~S" name value low low)
       (float low 1d0))
      ((> number high)
       (srv:log-message :warn "animation: ~A ~S is above ~S; using ~S" name value high high)
       (float high 1d0))
      (t number))))

(defun apply-animation-event-options (event kind options)
  "Apply OPTIONS (a plist) to EVENT, validating names and values; return EVENT."
  (loop for (key value) on options by #'cddr
        do (case key
             (:enabled (setf (animation-event-enabled event) (and value t)))
             (:duration
              (setf (animation-event-duration event)
                    (check-animation-duration value
                                              (format nil "~S :duration" kind))))
             (:curve
              (resolve-animation-curve value)
              (setf (animation-event-curve event) value))
             (:style
              (setf (animation-event-style event) (check-animation-style kind value)))
             (:scale
              (unless (and (realp value) (plusp value))
                (error "~S :scale must be a positive number, not ~S" kind value))
              (setf (animation-event-scale event) (float value 1d0)))
             (:dim
              (setf (animation-event-dim event)
                    (check-animation-dim value (format nil "~S :dim" kind))))
             (:blur
              (setf (animation-event-blur event) (and value t)))
             (:physics
              (setf (animation-event-physics event) (and value t)))
             (:workspace-curve
              (resolve-animation-curve value)
              (setf (animation-event-workspace-curve event) value))
             (:effect
              (if (null value)
                  (setf (animation-event-effect event) nil)
                  (progn
                    (unless (or (symbolp value) (stringp value))
                      (error "~S :effect needs an effect name, not ~S" kind value))
                    (let ((effect (render:find-effect value)))
                      (unless effect
                        (error "unknown effect ~S for ~S; registered effects are ~{~S~^, ~}"
                               value kind (render:effect-names)))
                      (setf (animation-event-effect event)
                            (render:effect-name effect))))))
             (:stiffness
              (setf (animation-event-stiffness event)
                    (clamp-animation-tuning value 1d0 10000d0
                                            "windows-drag :stiffness")))
             (:damping
              (setf (animation-event-damping event)
                    (clamp-animation-tuning value 1d0 100d0
                                            "windows-drag :damping")))
             (:coupling
              (setf (animation-event-coupling event)
                    (clamp-animation-tuning value 0d0 10000d0
                                            "windows-drag :coupling")))
             (:pointer-response
              (setf (animation-event-pointer-response event)
                    (clamp-animation-tuning value 0d0 10d0
                                            "windows-drag :pointer-response")))
             (:max-displacement-px
              (setf (animation-event-max-displacement-px event)
                    (clamp-animation-tuning value 1d0 4000d0
                                            "windows-drag :max-displacement-px")))
             (:settle-after-pause-s
              (setf (animation-event-settle-after-pause-s event)
                    (clamp-animation-tuning value 0.1d0 5d0
                                            "windows-drag :settle-after-pause-s")))
             (otherwise
              (error "unknown option ~S for the ~S animation table" key kind))))
  event)

(defun set-animations (&rest options)
  "Set how the session animates and return a plist of the settings now in force.

Top-level options are:

  :ENABLED   the master switch for every transition (default true)
  :DURATION  the default duration in seconds for non-spring curves (default zero,
             which keeps a session that says nothing instant)
  :CURVE     the default curve (default :EASE-OUT-CUBIC)
  :EASING    an alias for :CURVE
  :WORKSPACE-DURATION, :OVERVIEW-DURATION
             the short form for the :WORKSPACES and :OVERVIEW tables

Each event table is a plist under its own keyword:

  :WINDOWS-IN :WINDOWS-OUT :WINDOWS-MINIMIZE :WINDOWS-MOVE :WINDOWS-RESIZE
  :WINDOWS-OPACITY :WORKSPACES :OVERVIEW :SCRATCHPAD :DIALOGS :BORDER
  :DIM-UNFOCUSED :LAYERS :WINDOWS-DRAG

An event table takes :ENABLED, :DURATION, :CURVE and its own extras -- :STYLE
(:POPIN, :ZOOM, :SLIDE, :FADE, :NONE; workspaces also :REVEAL), :SCALE for popin,
:WORKSPACE-CURVE for the overview, :DIM and :BLUR for the backdrops, and for the
drag table :PHYSICS plus :STIFFNESS, :DAMPING, :COUPLING, :POINTER-RESPONSE,
:MAX-DISPLACEMENT-PX and :SETTLE-AFTER-PAUSE-S.

    (set-animations :enabled t :duration 0.25 :curve :ease-out
                    :windows-in '(:style :popin :scale 0.5 :curve :ease-out)
                    :windows-out '(:style :popin :scale 0.8 :curve :ease-out)
                    :windows-drag '(:physics t :stiffness 36 :damping 6.5))

A change applies to the next transition, not to one already in flight."
  (let* ((compositor (config-compositor))
         (settings (animation-settings-of compositor))
         (unknown '()))
    (loop for (key value) on options by #'cddr
          do (cond
               ((eq key :enabled)
                (setf (animation-settings-enabled settings) (and value t)))
               ((eq key :duration)
                (setf (animation-settings-duration settings)
                      (check-animation-duration value :duration)))
               ((member key '(:curve :easing) :test #'eq)
                (resolve-animation-curve value)
                (setf (animation-settings-curve settings) value))
               ((eq key :workspace-duration)
                (setf (animation-event-duration
                       (animation-event-settings compositor :workspaces))
                      (check-animation-duration value :workspace-duration)))
               ((eq key :overview-duration)
                (setf (animation-event-duration
                       (animation-event-settings compositor :overview))
                      (check-animation-duration value :overview-duration)))
               ((member key +animation-event-kinds+ :test #'eq)
                (unless (or (null value) (listp value))
                  (error "the ~S animation table needs a plist of options, not ~S"
                         key value))
                (apply-animation-event-options
                 (animation-event-settings compositor key) key value))
               (t (push key unknown))))
    (when unknown
      (error "unknown animation option~P ~S" (length unknown) (nreverse unknown)))
    (animation-settings-summary compositor)))

(defun animation-settings-summary (&optional (compositor (config-compositor)))
  "COMPOSITOR's animation settings as a plist, the keys SET-ANIMATIONS takes."
  (let* ((settings (animation-settings-of compositor))
         (events '()))
    (dolist (kind +animation-event-kinds+)
      (let ((event (animation-event-settings compositor kind)))
        (when (or (animation-event-duration event)
                  (animation-event-curve event)
                  (animation-event-style event)
                  (animation-event-scale event)
                  (not (eq (animation-event-enabled event) t))
                  (animation-event-dim event)
                  (animation-event-blur event)
                  (animation-event-physics event)
                  (animation-event-effect event)
                  (animation-event-workspace-curve event))
          (push (list :enabled (animation-event-enabled event)
                      :duration (animation-event-duration event)
                      :curve (animation-event-curve event)
                      :style (animation-event-style event)
                      :scale (animation-event-scale event)
                      :dim (animation-event-dim event)
                      :blur (animation-event-blur event)
                      :physics (animation-event-physics event)
                      :workspace-curve (animation-event-workspace-curve event)
                      :effect (animation-event-effect event))
                events))))
    (list :enabled (animation-settings-enabled settings)
          :duration (animation-settings-duration settings)
          :curve (animation-settings-curve settings)
          :events events)))

;;; Compatibility accessors: the names the settings had before the event tables.
(defun compositor-workspace-duration (compositor)
  "How long a workspace transition takes on COMPOSITOR, in seconds."
  (let ((event (animation-event-settings compositor :workspaces)))
    (or (animation-event-duration event)
        (animation-settings-duration (animation-settings-of compositor))
        0d0)))

(defun (setf compositor-workspace-duration) (value compositor)
  "Set the workspace transition duration on COMPOSITOR and return VALUE."
  (setf (animation-event-duration (animation-event-settings compositor :workspaces))
        (check-animation-duration value :workspace-duration)))

(defun compositor-overview-duration (compositor)
  "How long an overview open or close takes on COMPOSITOR, in seconds."
  (let ((event (animation-event-settings compositor :overview)))
    (or (animation-event-duration event)
        (animation-settings-duration (animation-settings-of compositor))
        0d0)))

(defun (setf compositor-overview-duration) (value compositor)
  "Set the overview animation duration on COMPOSITOR and return VALUE."
  (setf (animation-event-duration (animation-event-settings compositor :overview))
        (check-animation-duration value :overview-duration)))

(defun compositor-animation-easing (compositor)
  "The default animation curve COMPOSITOR uses."
  (animation-settings-curve (animation-settings-of compositor)))

(defun (setf compositor-animation-easing) (value compositor)
  "Set COMPOSITOR's default animation curve and return VALUE."
  (resolve-animation-curve value)
  (setf (animation-settings-curve (animation-settings-of compositor)) value))

;;; ---------------------------------------------------------------------------
;;; The clock
;;; ---------------------------------------------------------------------------

(defstruct (animation (:constructor %make-animation (key start duration curve update
                                                         finish step)))
  "One animation in flight: when it began, what curve to use, and what it changes.

KEY identifies the animation so a second one of the same kind replaces it; UPDATE takes
the eased progress and FINISH restores the final state.  STEP, when set, receives the
elapsed seconds and answers true when the animation has finished; a physics simulation
uses it instead of a curve and duration.  The compositor owns the list."
  key
  start
  duration
  curve
  update
  finish
  step)

(defun schedule-animation-timer (compositor)
  "Arrange for COMPOSITOR to tick again in about one frame, if anything is animating.

The timer is a single reactor timer: it fires, clears the slot, ticks, and the tick
schedules the next one if animations remain.  With nothing in flight there is no timer
and the session returns to being purely event-driven."
  (let ((timer (compositor-animation-timer compositor)))
    (when (and (null timer) (compositor-animations compositor))
      (setf (compositor-animation-timer compositor)
            (reactor:add-timer
             (srv:display-reactor (cf:compositor-display compositor))
             (/ 1d0 60d0)
             (lambda (timer)
               (declare (ignore timer))
               (setf (compositor-animation-timer compositor) nil)
               (tick-animations compositor)))))
    (unless (compositor-animations compositor)
      (when timer
        (reactor:cancel-timer (srv:display-reactor (cf:compositor-display compositor))
                              timer)
        (setf (compositor-animation-timer compositor) nil)))
    compositor))

(defun tick-animations (compositor &key (now (animation-now)))
  "Advance COMPOSITOR's animations to NOW, finish the ones that ended, and return how
many remain.

UPDATE and FINISH run here, on the compositor's thread and between protocol events, the
same safe point configuration and keybindings run at.  A curve animation finishes when
its duration has elapsed; a STEP animation answers for itself.  FINISH functions run
after the list has been pruned, so a finish callback that starts the next animation sees
a clean list.  A frame is requested even when an update changed nothing, because a
callback that fires after a tick may be the thing that repaints."
  (let ((finished '())
        (remaining '()))
    (dolist (animation (compositor-animations compositor))
      (let* ((elapsed (max 0d0 (- now (animation-start animation))))
             (done (if (animation-step animation)
                       (funcall (animation-step animation) elapsed)
                       (let* ((curve (animation-curve animation))
                              (duration (animation-duration animation))
                              (progress (curve-value-at curve elapsed duration)))
                         (when (animation-update animation)
                           (funcall (animation-update animation) progress))
                         (>= elapsed duration)))))
        (if done
            (push animation finished)
            (push animation remaining))))
    (setf (compositor-animations compositor) (nreverse remaining))
    (dolist (animation (nreverse finished))
      (when (animation-finish animation)
        (funcall (animation-finish animation))))
    (cf:request-frame compositor)
    (schedule-animation-timer compositor)
    (length (compositor-animations compositor))))

(defun cancel-animation (compositor key)
  "Finish and remove COMPOSITOR's animation called KEY, if one is in flight.

Finishing rather than dropping it means the scene returns to a state that agrees with
the model even when a second command interrupted the motion; returns true when an
animation was cancelled."
  (let ((animation (find key (compositor-animations compositor)
                         :key #'animation-key :test #'equal)))
    (when animation
      (setf (compositor-animations compositor)
            (remove animation (compositor-animations compositor) :test #'eq))
      (unless (animation-step animation)
        (when (animation-update animation)
          (funcall (animation-update animation) 1d0)))
      (when (animation-finish animation)
        (funcall (animation-finish animation)))
      (schedule-animation-timer compositor)
      t)))

(defun cancel-all-animations (compositor)
  "Finish every animation COMPOSITOR has in flight and clear the list."
  (dolist (animation (reverse (compositor-animations compositor)))
    (unless (animation-step animation)
      (when (animation-update animation)
        (funcall (animation-update animation) 1d0)))
    (when (animation-finish animation)
      (funcall (animation-finish animation))))
  (setf (compositor-animations compositor) nil)
  (schedule-animation-timer compositor)
  compositor)

(defun start-animation (compositor &key key duration easing curve update finish step)
  "Start an animation on COMPOSITOR and return it, or NIL when nothing moves.

KEY is matched with EQUAL, because keys such as `(:LAYOUT-FRAME FRAME)` are built fresh
at each call; an animation already in flight under the same key is finished first.
DURATION is in seconds and EASING (or CURVE) is anything RESOLVE-ANIMATION-CURVE
accepts; a spring overrides DURATION with its own settle time.
UPDATE is called with eased progress starting immediately at zero and then on every
tick, and FINISH is called once at the end.  With a zero duration UPDATE and FINISH run
once immediately and no animation is left behind, so a configured zero costs no timer
and no frame.  STEP, when given, is a physics-style callback called with elapsed seconds
and returning true when finished; UPDATE and DURATION are then ignored."
  (cond
    (step
     (when key (cancel-animation compositor key))
     (let ((animation (%make-animation key (animation-now) 0d0 nil nil finish step)))
       (push animation (compositor-animations compositor))
       ;; A step animation starts at elapsed zero so the first frame after a
       ;; layout change already shows the old geometry, not the final one for
       ;; one frame before the clock catches up.
       (when (funcall step 0d0)
         (setf (compositor-animations compositor)
               (remove animation (compositor-animations compositor) :test #'eq))
         (when finish (funcall finish))
         (return-from start-animation nil))
       (cf:request-frame compositor)
       (schedule-animation-timer compositor)
       animation))
    (t
     (let* ((curve-object (resolve-animation-curve (or curve easing :ease-out-cubic)))
            (effective-duration
              (if (animation-curve-spring-p curve-object)
                  (animation-curve-duration curve-object)
                  (float (or duration 0d0) 1d0))))
       (if (not (plusp effective-duration))
           (progn
             (when update (funcall update 1d0))
             (when finish (funcall finish))
             nil)
           (progn
             (when key (cancel-animation compositor key))
             (let ((animation (%make-animation key (animation-now) effective-duration
                                               curve-object update finish nil)))
               (push animation (compositor-animations compositor))
               (when update
                 (funcall update (curve-value-at curve-object 0d0 effective-duration)))
               (cf:request-frame compositor)
               (schedule-animation-timer compositor)
               animation)))))))

;;; ---------------------------------------------------------------------------
;;; Workspace transitions
;;; ---------------------------------------------------------------------------

;;; ---------------------------------------------------------------------------
;;; Applying a named effect to a group of nodes
;;; ---------------------------------------------------------------------------

(defun capture-node-effects (nodes)
  "NODES as a list of (NODE EFFECT PROGRESS) records, for a later restore."
  (loop for node in nodes
        when node
          collect (list node (scene:node-effect node)
                            (scene:node-effect-progress node))))

(defun restore-node-effects (states)
  "Put every node in STATES back to the effect and progress it was captured with."
  (dolist (state states)
    (destructuring-bind (node effect progress) state
      (when node
        (setf (scene:node-effect node) effect
              (scene:node-effect-progress node) progress)))))

(defun set-nodes-effect (nodes effect progress)
  "Apply EFFECT at PROGRESS 0..1 to NODES, doing nothing when EFFECT is NIL."
  (when (and effect (not (eq effect :none)))
    (let ((progress (max 0d0 (min 1d0 (float progress 1d0)))))
      (dolist (node nodes)
        (when node
          (setf (scene:node-effect node) effect
                (scene:node-effect-progress node) progress))))))

(defun workspace-scene-nodes (workspace)
  "The scene nodes that draw WORKSPACE: its clients and every frame's chrome.

A transition moves the whole screen side of a group, so the list is the clients'
buffer nodes plus each frame's shadow, background, border, title, tabs and highlight.
Nodes are listed once each even if a frame's stack repeats one."
  (let ((nodes '()))
    (flet ((add (node)
             (when (and node (not (member node nodes :test #'eq)))
               (push node nodes))))
      (dolist (frame (append (container-frames (workspace-frames workspace))
                             (workspace-floating-frames workspace)))
        (dolist (client (frame-stack frame))
          (add (cf:surface-scene-node client)))
        (let ((deco (frame-decoration-nodes frame)))
          (when deco
            (add (frame-decoration-nodes-shadow deco))
            (add (frame-decoration-nodes-background deco))
            (add (frame-decoration-nodes-border deco))
            (add (frame-decoration-nodes-title deco))
            (add (frame-decoration-nodes-highlight deco))
            (add (frame-decoration-nodes-shade deco))
            (dolist (tab (frame-decoration-nodes-tabs deco))
              (add (cdr tab)))))))
    nodes))

(defun workspace-slide-offset (compositor region old new width)
  "How far, in layout pixels, OLD slides away when REGION switches from OLD to NEW.

The direction follows the groups' order: going to a later group moves the old screen
left and the new one in from the right; going back moves the other way."
  (declare (ignore compositor))
  (let* ((old-index (or (region-group-index region old) 0))
         (new-index (or (region-group-index region new) 0))
         (direction (if (>= new-index old-index) 1 -1)))
    (* direction (max 1 width))))

(defun workspace-reveal-rect (region old new progress)
  "The output-local rectangle of NEW revealed at PROGRESS in REGION.

The reveal wipes horizontally: going to a later group uncovers the new screen from
the left, and going back uncovers it from the right.  A zero progress rectangle has
zero width, which gives every incoming node an empty clip and leaves the old screen
alone; progress one is the whole region."
  (let* ((width (region-width region))
         (height (region-height region))
         (old-index (or (region-group-index region old) 0))
         (new-index (or (region-group-index region new) 0))
         (revealed (max 0 (min width (round (* width (max 0d0 (min 1d0 progress)))))))
         (x (if (>= new-index old-index)
                (region-x region)
                (+ (region-x region) (- width revealed)))))
    (list x (region-y region) revealed height)))

(defun animate-workspace-transition (compositor region old new)
  "Animate REGION from OLD to NEW on COMPOSITOR, and return the animation or NIL.

The model has already switched and NEW is laid out.  The :WORKSPACES table's style
picks the motion: :FADE crossfades the two groups' nodes, :SLIDE moves OLD out and NEW
in from the opposite side, and :REVEAL wipes NEW in over OLD with a moving clip, so
the incoming workspace is uncovered without blending the two pictures.  A transition
whose timing is not active does nothing."
  (multiple-value-bind (active duration curve)
      (event-animation-timing compositor :workspaces)
    (when active
      (let* ((old-nodes (and old (workspace-scene-nodes old)))
             (new-nodes (workspace-scene-nodes new))
             (style (event-style compositor :workspaces))
             (effect (event-effect compositor :workspaces))
             (old-effects (capture-node-effects old-nodes))
             (new-effects (capture-node-effects new-nodes))
             (slide-p (eq style :slide))
             (reveal-p (eq style :reveal))
             (offset (if slide-p
                         (workspace-slide-offset compositor region old new
                                                  (region-width region))
                         0))
             (old-positions (loop for node in old-nodes
                                  collect (list node (scene:node-x node)
                                                    (scene:node-y node))))
             (new-positions (loop for node in new-nodes
                                  collect (list node (scene:node-x node)
                                                    (scene:node-y node)))))
        (when (or old-nodes new-nodes)
          (when slide-p
            (dolist (state new-positions)
              (destructuring-bind (node x y) state
                (scene:set-node-position node (+ x offset) y))))
          (when reveal-p
            (dolist (node new-nodes)
              (setf (scene:node-clip-rect node)
                    (workspace-reveal-rect region old new 0d0))))
          (start-animation
           compositor
           :key :workspace
           :duration duration
           :curve curve
           :update (lambda (progress)
                     (let ((effect-progress (max 0d0 (- 1d0 (min 1d0 (max 0d0 progress))))))
                       (set-nodes-effect old-nodes effect effect-progress)
                       (set-nodes-effect new-nodes effect effect-progress))
                     (cond
                       (slide-p
                        (progn
                          ;; OLD leaves by `offset', NEW arrives from the far side.
                          (dolist (state old-positions)
                            (destructuring-bind (node x y) state
                              (scene:set-node-position node (- x (* offset progress)) y)))
                          (dolist (state new-positions)
                            (destructuring-bind (node x y) state
                              (scene:set-node-position
                               node (- (+ x offset) (* offset progress)) y)))))
                       (reveal-p
                        (let ((rect (workspace-reveal-rect region old new progress)))
                          (dolist (node old-nodes)
                            (setf (scene:node-opacity node) 1d0))
                          (dolist (node new-nodes)
                            (setf (scene:node-opacity node) 1d0
                                  (scene:node-clip-rect node) rect))))
                       (t
                        (dolist (node old-nodes)
                          (setf (scene:node-opacity node)
                                (max 0d0 (- 1d0 (min 1d0 (max 0d0 progress))))))
                        (dolist (node new-nodes)
                          (setf (scene:node-opacity node)
                                (max 0d0 (min 1d0 progress)))))))
           :finish (lambda ()
                     (dolist (state old-positions)
                       (destructuring-bind (node x y) state
                         (scene:set-node-position node x y)))
                     (dolist (state new-positions)
                       (destructuring-bind (node x y) state
                         (scene:set-node-position node x y)))
                     (dolist (node old-nodes)
                       (setf (scene:node-opacity node) 1d0))
                     (dolist (node new-nodes)
                       (setf (scene:node-opacity node) 1d0
                             (scene:node-clip-rect node) nil))
                     (restore-node-effects old-effects)
                     (restore-node-effects new-effects)
                     (setf (compositor-transition-groups compositor)
                           (remove old (compositor-transition-groups compositor)
                                   :test #'eq))
                     (when old (show-workspace old nil))
                     (sync-decorations compositor)
                     (cf:request-frame compositor))))))))

;;; ---------------------------------------------------------------------------
;;; Accessor documentation
;;; ---------------------------------------------------------------------------
;;
;; A DEFSTRUCT has no per-slot documentation, so an accessor this package exports
;; gets its docstring attached here, where a REPL asking (DOCUMENTATION ... 'FUNCTION)
;; finds it.

(setf (documentation 'animation-event-enabled 'function)
      "Whether the event table is switched on; the master switch still has to agree."
      (documentation 'animation-event-duration 'function)
      "The event's own duration in seconds, or NIL to inherit the top-level duration."
      (documentation 'animation-event-curve 'function)
      "The event's own curve spec, or NIL to inherit the top-level curve."
      (documentation 'animation-event-style 'function)
      "The event's transition style keyword, or NIL for the event's default."
      (documentation 'animation-event-scale 'function)
      "The scale a popin or zoom transition starts or ends at, or NIL for the default."
      (documentation 'animation-event-dim 'function)
      "The opacity of the shade or backdrop an event draws, or NIL for the default."
      (documentation 'animation-event-blur 'function)
      "Whether the scratchpad backdrop blurs what is behind it."
      (documentation 'animation-event-physics 'function)
      "Whether dragging a floating window uses the elastic-sheet simulation."
      (documentation 'animation-event-workspace-curve 'function)
      "The curve the overview's filmstrip movement uses, or NIL to inherit."
      (documentation 'animation-event-effect 'function)
      "The named effect the transition draws its picture through, or NIL.")
