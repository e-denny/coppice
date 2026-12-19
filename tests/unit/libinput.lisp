;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; cf.backend.libinput: classification, key naming, pointer arithmetic and what
;;;; the sink is told.
;;;;
;;;; No device is opened and no context is created, with one exception: the last test
;;;; here creates a libinput *path* context with nothing in it, because the seat's
;;;; availability is a fact about a real driver and about no device at all.  Everything
;;;; else below the RAW-EVENT boundary is ordinary Lisp, and a test constructs the raw
;;;; events a device would have produced.  The line is deliberate -- it is the same
;;;; line cf.backend.drm draws at its six kernel calls -- because the interesting
;;;; mistakes here are not CFFI ones.  They are "the pointer teleported after a drag
;;;; off the edge", "the shifted keysym did not map back to its key", "a scroll was
;;;; delivered twice", and "the pointer and the keyboard never came back after a VT
;;;; switch".
;;;;
;;;; What only a real device answers -- whether libinput opens an event node at
;;;; all, what the kernel calls it, which capabilities it has -- is
;;;; scripts/input-gate.lisp's business.

(in-package #:cl-user)

(defpackage #:wayland.test.libinput
  (:use #:cl #:rove)
  (:local-nicknames (#:li #:cf.backend.libinput)
                    (#:input #:cf.input)
                    (#:session #:cf.session)
                    (#:srv #:wayland.server)
                    (#:ffi #:wayland.ffi)
                    (#:cf #:cf))
  (:documentation "Tests for cf.backend.libinput: the decode chain below the C
boundary."))

(in-package #:wayland.test.libinput)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defvar *events* '()
  "The sink's recording: (kind payload) pairs in arrival order, most recent first.")

(defun recording-driver (&key (width 800) (height 600))
  (setf *events* '())
  (li:make-input-driver
   :width width :height height
   :sink (lambda (kind payload) (push (list kind payload) *events*))))

(defun delivered (kind)
  "Return the payloads delivered as KIND, oldest first.

KIND is an event keyword such as :KEY or :AXIS.  The sink pushes onto *EVENTS*,
so the recording is reversed to recover arrival order."
  (loop for (delivered-kind payload) in (reverse *events*)
        when (eq delivered-kind kind) collect payload))

(defun events-by-kind ()
  (mapcar #'first (reverse *events*)))

(defmacro with-driver ((variable &rest arguments) &body body)
  `(let ((,variable (recording-driver ,@arguments)))
     (unwind-protect (progn ,@body)
       (li:close-input ,variable))))

(defun raw (kind &rest arguments)
  (apply #'li:make-raw-event :kind kind arguments))

;;; ---------------------------------------------------------------------------
;;; Classification
;;; ---------------------------------------------------------------------------

(deftest every-decoded-type-has-a-kind-and-nothing-else-does
  (ok (eq :device-added (li:event-kind 1)))
  (ok (eq :device-removed (li:event-kind 2)))
  (ok (eq :keyboard-key (li:event-kind 300)))
  (ok (eq :motion (li:event-kind 400)))
  (ok (eq :motion-absolute (li:event-kind 401)))
  (ok (eq :button (li:event-kind 402)))
  (ok (eq :scroll-wheel (li:event-kind 404)))
  (ok (eq :scroll-finger (li:event-kind 405)))
  (ok (eq :scroll-continuous (li:event-kind 406)))
  (ok (null (li:event-kind 0)) "NONE is not an event")
  (ok (null (li:event-kind 403))
      "the legacy axis event is deliberately not decoded: libinput >= 1.19 also
       sends it in addition to the new scroll events, so decoding both scrolls
       twice")
  (ok (null (li:event-kind 500)) "touch is not in this slice"))

(deftest gesture-event-types-have-kinds
  (ok (eq :gesture-swipe-begin (li:event-kind li:+event-gesture-swipe-begin+)))
  (ok (eq :gesture-swipe-update (li:event-kind li:+event-gesture-swipe-update+)))
  (ok (eq :gesture-swipe-end (li:event-kind li:+event-gesture-swipe-end+)))
  (ok (eq :gesture-pinch-begin (li:event-kind li:+event-gesture-pinch-begin+)))
  (ok (eq :gesture-pinch-update (li:event-kind li:+event-gesture-pinch-update+)))
  (ok (eq :gesture-pinch-end (li:event-kind li:+event-gesture-pinch-end+)))
  (ok (eq :gesture-hold-begin (li:event-kind li:+event-gesture-hold-begin+)))
  (ok (eq :gesture-hold-end (li:event-kind li:+event-gesture-hold-end+)))
  (ok (eq :swipe (li:gesture-of-event-kind :gesture-swipe-update)))
  (ok (eq :pinch (li:gesture-of-event-kind :gesture-pinch-begin)))
  (ok (eq :hold (li:gesture-of-event-kind :gesture-hold-end)))
  (ok (null (li:gesture-of-event-kind :motion))))

(deftest a-swipe-gesture-reaches-the-sink-in-three-phases
  (with-driver (driver)
    (li:apply-raw-event driver (raw :gesture-swipe-begin :time 100 :fingers 3))
    (li:apply-raw-event driver (raw :gesture-swipe-update :time 110 :fingers 3
                                    :dx 12.5d0 :dy -4d0))
    (li:apply-raw-event driver (raw :gesture-swipe-end :time 120 :fingers 3 :cancelled t))
    (ok (= 3 (li:input-driver-gesture-count driver)))
    (let ((payloads (delivered :gesture)))
      (ok (= 3 (length payloads)))
      (ok (eq :swipe (getf (first payloads) :gesture)))
      (ok (eq :begin (getf (first payloads) :phase)))
      (ok (= 100 (getf (first payloads) :time)))
      (ok (= 3 (getf (first payloads) :fingers)))
      (ok (eq :update (getf (second payloads) :phase)))
      (ok (= 12.5d0 (getf (second payloads) :dx)))
      (ok (= -4d0 (getf (second payloads) :dy)))
      (ok (eq :end (getf (third payloads) :phase)))
      (ok (eq t (getf (third payloads) :cancelled))))))

(deftest a-pinch-update-carries-scale-and-rotation
  (with-driver (driver)
    (li:apply-raw-event driver (raw :gesture-pinch-begin :time 50 :fingers 2))
    (li:apply-raw-event driver (raw :gesture-pinch-update :time 60 :fingers 2
                                    :dx 1.5d0 :dy 2.5d0
                                    :scale 1.75d0 :rotation 30d0))
    (li:apply-raw-event driver (raw :gesture-pinch-end :time 70 :fingers 2 :cancelled nil))
    (let ((payloads (delivered :gesture)))
      (ok (= 3 (length payloads)))
      (ok (eq :pinch (getf (first payloads) :gesture)))
      (ok (= 2 (getf (first payloads) :fingers)))
      (let ((update (second payloads)))
        (ok (eq :update (getf update :phase)))
        (ok (= 1.5d0 (getf update :dx)))
        (ok (= 2.5d0 (getf update :dy)))
        (ok (= 1.75d0 (getf update :scale)))
        (ok (= 30d0 (getf update :rotation))))
      (ok (eq nil (getf (third payloads) :cancelled))))))

(deftest a-hold-gesture-has-begin-and-end-only
  (with-driver (driver)
    (li:apply-raw-event driver (raw :gesture-hold-begin :time 10 :fingers 1))
    (li:apply-raw-event driver (raw :gesture-hold-end :time 20 :fingers 1 :cancelled t))
    (ok (= 2 (li:input-driver-gesture-count driver)))
    (let ((payloads (delivered :gesture)))
      (ok (= 2 (length payloads)))
      (ok (eq :hold (getf (first payloads) :gesture)))
      (ok (eq :begin (getf (first payloads) :phase)))
      (ok (= 1 (getf (first payloads) :fingers)))
      (ok (eq :end (getf (second payloads) :phase)))
      (ok (eq t (getf (second payloads) :cancelled))))))

(deftest every-gesture-call-resolves-in-the-library
  (dolist (name '("libinput_event_get_gesture_event"
                  "libinput_event_gesture_get_time"
                  "libinput_event_gesture_get_finger_count"
                  "libinput_event_gesture_get_cancelled"
                  "libinput_event_gesture_get_dx"
                  "libinput_event_gesture_get_dy"
                  "libinput_event_gesture_get_scale"
                  "libinput_event_gesture_get_angle_delta"))
    (ok (cffi:foreign-symbol-pointer name) name)))

(deftest states-and-buttons-get-names
  (ok (eq :pressed (li:key-state-keyword 1)))
  (ok (eq :released (li:key-state-keyword 0)))
  (ok (eq :pressed (li:button-state-keyword 1)))
  (ok (eq :released (li:button-state-keyword 0)))
  (ok (eq :left (li:button-name #x110)))
  (ok (eq :right (li:button-name #x111)))
  (ok (eq :middle (li:button-name #x112)))
  (ok (eql #x120 (li:button-name #x120))
      "a button with no name keeps its code rather than becoming NIL")
  (ok (eq :vertical (li:axis-keyword 0)))
  (ok (eq :horizontal (li:axis-keyword 1))))

(deftest the-seat-speaks-keysym-names-not-evdev-codes
  ;; libinput reports what the kernel reports -- an evdev code -- while INJECT-KEY
  ;; takes the keysym name a keybinding table uses.  This is the join between the
  ;; two, and it is the direction where a miss silently yields NIL rather than an
  ;; error.
  (ok (equal "a" (input:key-name-for-code 30)))
  (ok (= 30 (input:keycode "a"))
      "the name found is the one KEYCODE maps back to its own code")
  (ok (equal "Shift_L" (input:key-name-for-code 42)))
  (ok (equal "Control_L" (input:key-name-for-code 29)))
  (ok (equal "Alt_L" (input:key-name-for-code 56)))
  (ok (equal "F1" (input:key-name-for-code 59)))
  (ok (equal "Escape" (input:key-name-for-code 1)))
  (ok (null (input:key-name-for-code 240))
      "KEY_UNKNOWN is in no keymap and is not an error")
  (ok (null (input:key-name-for-code nil))))

;;; ---------------------------------------------------------------------------
;;; Pointer arithmetic
;;; ---------------------------------------------------------------------------

(deftest a-coordinate-is-clamped-into-the-output
  (ok (= 0 (li:clamp-coordinate -12 800)))
  (ok (= 799 (li:clamp-coordinate 1000 800)))
  (ok (= 400 (li:clamp-coordinate 400.4 800)))
  (ok (= 0 (li:clamp-coordinate 40 nil)) "no output yet means the origin")
  (ok (= 0 (li:clamp-coordinate 40 0)) "a zero-width output cannot be entered"))

(deftest deltas-accumulate-into-a-position
  (with-driver (driver)
    (li:apply-raw-event driver (raw :motion :dx 10d0 :dy 5d0))
    (ok (= 10 (li:input-driver-pointer-x driver)))
    (ok (= 5 (li:input-driver-pointer-y driver)))
    (li:apply-raw-event driver (raw :motion :dx -3d0 :dy 2d0))
    (ok (= 7 (li:input-driver-pointer-x driver)))
    (ok (= 7 (li:input-driver-pointer-y driver)))
    (ok (= 2 (li:input-driver-motion-count driver)))
    (ok (equal '(10 7) (mapcar (lambda (p) (getf p :x)) (delivered :motion))))
    (ok (= 7 (getf (second (delivered :motion)) :x)) "the sink hears every position")))

(deftest a-motion-carries-its-unaccelerated-deltas
  ;; The unaccelerated pair is what wp_relative_pointer_v1.relative_motion reports
  ;; beside the accelerated deltas (D267); the raw event keeps both.
  (with-driver (driver)
    (li:apply-raw-event driver (raw :motion :dx 10d0 :dy 4d0
                                    :dx-unaccel 6d0 :dy-unaccel 2d0))
    (let ((payload (first (delivered :motion))))
      (ok (= 10d0 (getf payload :dx)))
      (ok (= 4d0 (getf payload :dy)))
      (ok (= 6d0 (getf payload :dx-unaccel)))
      (ok (= 2d0 (getf payload :dy-unaccel))))))

(deftest the-pointer-does-not-wander-off-the-edge
  ;; A mouse pushed 5000 pixels past the right edge and brought back by 5 must be
  ;; at 794, not at 5794 with a clamp applied once: the accumulation, not just the
  ;; report, has to be clamped.
  (with-driver (driver)
    (li:apply-raw-event driver (raw :motion :dx 5000d0 :dy 5000d0))
    (ok (= 799 (li:input-driver-pointer-x driver)))
    (ok (= 599 (li:input-driver-pointer-y driver)))
    (li:apply-raw-event driver (raw :motion :dx -5d0 :dy -5d0))
    (ok (= 794 (li:input-driver-pointer-x driver)))
    (ok (= 594 (li:input-driver-pointer-y driver)))))

(deftest an-absolute-device-sets-the-position
  (with-driver (driver)
    (li:apply-raw-event driver (raw :motion-absolute :absolute-x 123.6d0 :absolute-y 45.2d0))
    (ok (= 124 (li:input-driver-pointer-x driver)))
    (ok (= 45 (li:input-driver-pointer-y driver)))
    (li:apply-raw-event driver (raw :motion-absolute :absolute-x 9000d0 :absolute-y -3d0))
    (ok (= 799 (li:input-driver-pointer-x driver)))
    (ok (= 0 (li:input-driver-pointer-y driver)))))

;;; ---------------------------------------------------------------------------
;;; What a device is told to do
;;;
;; The two decisions below are the ones a session's settings change, and they are pure
;; functions of what the session asked for and what the device can do.  The setters they
;; feed are libinput's, below this file's test line like every other C call.
;;; ---------------------------------------------------------------------------

(deftest natural-scrolling-is-the-device-s-default-until-a-session-says-otherwise
  (ok (li:natural-scroll-p nil t)
      "with nothing said, a touchpad scrolls with the content")
  (ok (not (li:natural-scroll-p nil nil))
      "and a wheel keeps libinput's direction")
  (ok (li:natural-scroll-p '(:natural-scroll t) nil)
      "a session that asks for it gets it on a wheel too")
  (ok (not (li:natural-scroll-p '(:natural-scroll nil) t))
      "and one that refuses it takes it off a touchpad")
  (ok (li:natural-scroll-p '(:accel-speed 0.2d0) t)
      "a setting another key names does not decide this one"))

(deftest every-call-the-pointer-settings-make-resolves-in-the-library
  ;; A defcfun name is a string, so a misspelling fails at the first device rather than at
  ;; load, and this is the one part of these settings a unit test cannot reach: there is
  ;; no device to hand it.  The library's own symbols are the oracle here, as nm is the
  ;; drm tests'.
  (dolist (name '("libinput_device_config_accel_is_available"
                  "libinput_device_config_accel_get_profiles"
                  "libinput_device_config_accel_set_speed"
                  "libinput_device_config_accel_set_profile"
                  "libinput_device_config_scroll_has_natural_scroll"
                  "libinput_device_config_scroll_set_natural_scroll_enabled"
                  "libinput_device_ref"
                  "libinput_device_unref"))
    (ok (cffi:foreign-symbol-pointer name) name)))

(deftest an-acceleration-profile-is-one-bit-of-what-a-device-offers
  (ok (= li:+accel-profile-flat+ (li:accel-profile-mask :flat)))
  (ok (= li:+accel-profile-adaptive+ (li:accel-profile-mask :adaptive)))
  (ok (null (li:accel-profile-mask nil)) "nothing said, no profile written")
  (ok (null (li:accel-profile-mask :none))
      "and NONE is libinput's placeholder, not a profile to apply")
  (ok (plusp (logand (li:accel-profile-mask :adaptive)
                     (logior li:+accel-profile-flat+ li:+accel-profile-adaptive+)))
      "the bit a setter takes is the bit the device reports"))

;;; ---------------------------------------------------------------------------
;;; What the sink is told
;;; ---------------------------------------------------------------------------

(deftest a-key-arrives-as-its-keysym-name
  (with-driver (driver)
    (li:apply-raw-event driver (raw :keyboard-key :key 30 :key-state :pressed))
    (li:apply-raw-event driver (raw :keyboard-key :key 30 :key-state :released))
    (ok (= 2 (li:input-driver-key-count driver)))
    (ok (equal '(("a" :pressed) ("a" :released))
               (mapcar (lambda (p) (list (getf p :name) (getf p :state)))
                       (delivered :key))))
    (ok (= 30 (getf (first (delivered :key)) :code))
        "the code is kept: a log line and a debugger both want it")))

(deftest a-key-the-table-does-not-name-is-reported-not-dropped
  ;; "Nothing happened" and "there is no such key" are different reports.  A
  ;; multimedia key must not look like a broken compositor.
  (with-driver (driver)
    (li:apply-raw-event driver (raw :keyboard-key :key 240 :key-state :pressed))
    (ok (= 1 (li:input-driver-unknown-key-count driver)))
    (ok (null (delivered :key)))
    (ok (equal '((:code 240)) (delivered :unknown-key)))))

(deftest a-button-arrives-with-its-name
  (with-driver (driver)
    (li:apply-raw-event driver (raw :button :button #x110 :button-state :pressed))
    (ok (= 1 (li:input-driver-button-count driver)))
    (let ((payload (first (delivered :button))))
      (ok (eq :left (getf payload :button)))
      (ok (eq :pressed (getf payload :state)))
      (ok (= #x110 (getf payload :code))))))

(deftest a-scroll-carries-its-axis-and-value
  (with-driver (driver)
    (li:apply-raw-event driver (raw :scroll-wheel :axis :vertical :value 15d0))
    (li:apply-raw-event driver (raw :scroll-finger :axis :horizontal :value -3d0))
    (ok (= 2 (li:input-driver-axis-count driver)))
    (ok (equal '((:vertical 15d0) (:horizontal -3d0))
               (mapcar (lambda (p) (list (getf p :axis) (getf p :value)))
                       (delivered :axis))))
    (ok (equal '(:scroll-wheel :scroll-finger)
               (mapcar (lambda (p) (getf p :source)) (delivered :axis)))
        "the source stays in the payload so a caller can tell a wheel from a finger")))

(deftest devices-are-tracked-by-sysname
  (with-driver (driver)
    (li:apply-raw-event driver
                        (raw :device-added
                             :device '(:name "Virtual keyboard" :sysname "event99"
                                       :vendor 1 :product 1 :caps (:keyboard))))
    (li:apply-raw-event driver
                        (raw :device-added
                             :device '(:name "Virtual mouse" :sysname "event98"
                                       :vendor 1 :product 2 :caps (:pointer))))
    (ok (equal '("event98" "event99") (li:input-driver-device-names driver)))
    (ok (= 2 (li:input-driver-device-added-count driver)))
    (li:apply-raw-event driver
                        (raw :device-removed
                             :device '(:name "Virtual keyboard" :sysname "event99"
                                       :vendor 1 :product 1 :caps (:keyboard))))
    (ok (equal '("event98") (li:input-driver-device-names driver)))
    (ok (= 1 (li:input-driver-device-removed-count driver)))
    (ok (eq :device-added (first (events-by-kind))))))

(deftest an-undecoded-event-is-counted-and-nothing-else
  (with-driver (driver)
    (li:apply-raw-event driver (raw nil))
    (ok (= 1 (li:input-driver-ignored-count driver)))
    (ok (= 1 (li:input-driver-event-count driver))
        "it was seen and counted as ignored, which is what a touch event is")
    (ok (null (delivered :key)))))

(deftest a-sink-that-signals-does-not-stop-decoding
  ;; The error is recorded *and* logged.  A policy seam that keeps its own failures to
  ;; itself is how a dma-buf the overview could not draw went unseen for a whole session:
  ;; the condition was in the driver's list and nowhere the person at the screen could
  ;; look, so the session appeared to do nothing at all.
  (let ((driver (li:make-input-driver
                 :width 100 :height 100
                 :sink (lambda (kind payload)
                         (declare (ignore kind payload))
                         (error "sink policy failed"))))
        (log (make-string-output-stream)))
    (unwind-protect
         (let ((srv:*log-stream* log)
               (srv:*log-level* :warn))
           (ok (eq :key (li:apply-raw-event
                         driver (raw :keyboard-key :key 30 :key-state :pressed))))
           (ok (= 1 (length (li:input-driver-callback-errors driver))))
           (let ((line (get-output-stream-string log)))
             (ok (search "[warn]" line) "the dropped error is logged at :warn")
             (ok (search "sink policy failed" line) "with the condition's own text")
             (ok (search "a key callback" line)
                 "and the kind of event it was handling"))
           (li:apply-raw-event driver (raw :keyboard-key :key 31 :key-state :pressed))
           (ok (= 2 (li:input-driver-key-count driver))))
      (li:close-input driver))))

(deftest a-driver-with-no-sink-still-decodes
  ;; MAKE-INPUT-DRIVER's default sink does nothing; the counters are then the only
  ;; evidence, which is what the gate's "did anything arrive" check reads.
  (let ((driver (li:make-input-driver :width 10 :height 10)))
    (unwind-protect
         (progn
           (li:apply-raw-event driver (raw :keyboard-key :key 30 :key-state :pressed))
           (ok (= 1 (li:input-driver-event-count driver))))
      (li:close-input driver))))

;;; ---------------------------------------------------------------------------
;;; The seat's availability
;;; ---------------------------------------------------------------------------
;;
;; A VT switch is the one moment the seat takes every device away, and it does that
;; before any compositor hook runs.  CF:START-INPUT parks the driver across the disable
;; and resumes it after the enable, because the driver is the only thing that can reopen
;; what libinput lost.  The test needs a real context (the flag RESUME-INPUT clears lives
;; on one) and no device: a path context with nothing added opens nothing and needs no
;; privilege.  The seat is a session double -- the state machine and the hook list are the
;; real ones -- because what is under test is the wiring, not libseat.

(defclass availability-session (session:session)
  ()
  (:documentation
   "A seat with no provider behind it, so that its availability can be fired by hand.

No device is ever opened on it, and the one call a disable makes to the provider is
answered here rather than reaching libseat, which does not accept a null seat."))

(defmethod session:%acknowledge-disable ((session availability-session))
  (declare (ignore session))
  t)

(defvar *directory-counter* 0)

(defmacro with-input-compositor ((compositor) &body body)
  "Run BODY with COMPOSITOR bound to a headless compositor on a private socket.

Only the availability test needs one, and it needs it for one thing: a reactor and a
display for START-INPUT to hang the driver's descriptor on.  The compositor is 64 by 64,
the log is at :WARN, and the runtime directory is removed afterwards."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (format nil "/tmp/cl-wayland-input-test-~D-~D/"
                               (get-universal-time) (incf *directory-counter*)))
           (srv:*log-level* :warn))
       (ensure-directories-exist ,directory)
       (ffi:chmod-path (string-right-trim "/" ,directory) #o700)
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width 64 :height 64
                                :display-name "libinput-seat-test-0"
                                :runtime-dir ,directory)))
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                   :validate t))))))

(deftest a-seats-pause-parks-the-input-driver
  ;; The flag is the mechanism, not a proxy for it: POLL-INPUT returns without
  ;; dispatching while it is set, and RESUME-INPUT is what clears it after reopening the
  ;; devices through the seat.  With no device in the context there is nothing to reopen,
  ;; so the pair's effect is exactly visible and nothing here depends on hardware.
  (with-input-compositor (compositor)
    (let* ((seat (make-instance 'availability-session :id 0 :name "seat0"))
           (driver (cf:start-input compositor :udev nil :session seat)))
      (unwind-protect
           (progn
             (session:note-seat-enabled seat)
             (ok (not (li:input-driver-suspended-p driver))
                 "an enabled seat is a driver that reads its devices")
             (ok (= 1 (length (session:session-on-disabled seat)))
                 "the seat's disable has the driver's hook on it")
             (session:note-seat-disabled seat)
             (ok (li:input-driver-suspended-p driver)
                 "a disable parks the driver, so POLL-INPUT reads nothing")
             (session:note-seat-enabled seat)
             (ok (not (li:input-driver-suspended-p driver))
                 "and the enable resumes it, which is how the devices come back"))
        (cf:stop-input driver)
        (ok (null (session:session-on-enabled seat))
            "stopping the driver takes its enable hook off the seat")
        (ok (null (session:session-on-disabled seat))
            "and its disable hook, so a later enable cannot resume a freed context")))))
