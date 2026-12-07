;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; A demonstration lock client: take the session with ext-session-lock and give it back.
;;;;
;;;; This is the consumer the session lock flow needs in order to be exercised end to
;;;; end: the compositor starts it when the session has been idle, it asks for the lock,
;;;; one lock surface is configured and covered with a flat colour, and the session is
;;;; unlocked on a key press or after a delay.  One output is covered, the wl_output the
;;;; collected registry list yields first; that is enough for the flow the tool exists to
;;;; drive.
;;;;
;;;; It is deliberately *not* a product lock screen -- it authenticates nobody, draws one
;;;; flat colour, and unlocks on any key press or after a fixed delay -- and it says so
;;;; in its usage output, because a lock screen that lets anybody in is worse than no
;;;; lock screen at all.  A real one asks PAM for a password; that is a product decision
;;;; of its own.
;;;;
;;;; Run it through scripts/lock-demo.sh, which sets up the Lisp image:
;;;;
;;;;   lock-demo.sh                          lock, then unlock on a key press
;;;;   lock-demo.sh --unlock-after 3         lock, then unlock after three seconds
;;;;   lock-demo.sh --colour 203040          fill the lock surface with that colour
;;;;
;;;; --unlock-after exists for a session with no input at all -- a headless check, a
;;;; nested session nobody is touching -- so that the unlock path can be tested without
;;;; a person at the keyboard.  A key press is the real answer and the default.

(asdf:load-system "cl-wayland-client")

(defpackage #:coppice-lock-demo
  (:use #:cl)
  (:local-nicknames (#:wc #:wayland.client)
                    (#:ffi #:wayland.ffi))
  (:export #:main
           #:run-demo))

(in-package #:coppice-lock-demo)

(defparameter +answer-timeout+ 5
  "How long to wait for one of the compositor's answers, in seconds.")

(defstruct demo-request
  "What one invocation asked for."
  (colour #xFF202020)
  (unlock-after nil))

;; The options are parsed before a connection is opened, so that a typo fails at once and
;; names the word at fault: nothing below ever sees a half-filled request.

(defun parse-colour (text)
  "Parse TEXT as a colour and return it in the ARGB form the buffer fill takes.

TEXT is exactly six hexadecimal digits, RRGGBB, with no prefix and no alpha byte.  The
result is #xAARRGGBB with the alpha byte set to #xFF, so the colour is opaque -- the form
WAYLAND.CLIENT:CLIENT-BUFFER-FILL expects.  Signals an error when TEXT is not six
hexadecimal digits, rather than guessing at what was meant."
  (unless (and (= 6 (length text))
               (every (lambda (character) (digit-char-p character 16)) text))
    (error "~S is not a colour; the form is six hexadecimal digits, for example 203040"
           text))
  (logior #xFF000000 (parse-integer text :radix 16)))

(defun parse-arguments (arguments)
  "Turn the command line into a DEMO-REQUEST, or return :HELP for --help.

ARGUMENTS is the list of words this tool owns, as SCRIPT-ARGUMENTS returns them.  The
options are --colour RRGGBB, --unlock-after SECONDS and --help; the first sets the fill
colour, the second a delay after which to unlock without a key press, and the third ends
the parse at once.  Signals an error naming the offending word when an option is
unknown, when its value is missing or malformed, or when --unlock-after is negative."
  (let ((request (make-demo-request)))
    (loop while arguments
          do (let ((argument (pop arguments)))
               (cond
                 ((string= argument "--colour")
                  (let ((value (pop arguments)))
                    (unless value (error "--colour needs six hexadecimal digits"))
                    (setf (demo-request-colour request) (parse-colour value))))
                 ((string= argument "--unlock-after")
                  (let ((value (pop arguments)))
                    (unless value (error "--unlock-after needs a number of seconds"))
                    (let ((seconds (parse-integer value :junk-allowed t)))
                      (unless (and seconds (not (minusp seconds)))
                        (error "~S is not a number of seconds" value))
                      (setf (demo-request-unlock-after request) seconds))))
                 ((string= argument "--help")
                  (return-from parse-arguments :help))
                 (t (error "~S is not an option this tool knows" argument)))))
    request))

;;; ---------------------------------------------------------------------------
;;; Talking to the compositor
;;; ---------------------------------------------------------------------------
;;; Everything that puts a request on the wire lives below this line: binding a global,
;;; waiting for an answer, and covering an output with a lock surface.  It is kept apart
;;; from the option parsing above and the entry point below because those are about the
;;; command line, while this is about the protocol.

(defun find-global (globals interface)
  "Return the entry GLOBALS holds for INTERFACE, or NIL when it holds none.

GLOBALS is the list of (NAME INTERFACE VERSION) argument lists collected from
wl_registry.global events, most recently announced first.  INTERFACE is the wire name as
a string, and the match is by name because a global's numeric name says nothing about its
type.  The entry's three elements are the global's name, its interface name and the
highest version the compositor offers for it."
  (find interface globals :key #'second :test #'string=))

(defun bind-interface (registry globals interface version)
  "Bind INTERFACE from REGISTRY at VERSION, clamped to what the compositor offered.

REGISTRY is the wl_registry proxy, GLOBALS the globals collected from it, and INTERFACE
the wire name of the one to bind.  VERSION is the version this client was written
against; the lower of it and the advertised maximum goes on the wire, so a compositor
older than the client still binds.  Signals an error when GLOBALS holds no entry for
INTERFACE, since a missing global cannot be worked around.  Returns the new proxy."
  (let ((global (find-global globals interface)))
    (unless global
      (error "the compositor does not offer ~A" interface))
    (wc:wl-registry.bind registry (first global) interface
                         (min version (third global)))))

(defun wait-for (display predicate description &key deadline)
  "Dispatch DISPLAY until PREDICATE is true, or signal an error naming DESCRIPTION.

DISPLAY is the connection to pump, and PREDICATE a function of no arguments that is
called before the first dispatch and after every one.  DESCRIPTION is a phrase naming
what is being waited for -- the lock's answer, say -- and it goes into the error, which
is signalled once +ANSWER-TIMEOUT+ seconds pass without an answer.

DEADLINE, when given, is an internal-time deadline: passing it ends the wait the same
way, for a caller that has a cut-off of its own; nothing in this file passes one, since
the --unlock-after wait times its own loop.  Each dispatch waits at most 0.05 seconds, so
the predicate is checked often enough for such a cut-off to be honoured closely.
Returns T."
  (let ((limit (+ (get-internal-real-time)
                  (* +answer-timeout+ internal-time-units-per-second))))
    (loop
      (when (funcall predicate) (return t))
      (when (or (and deadline (>= (get-internal-real-time) deadline))
                (>= (get-internal-real-time) limit))
        (error "the compositor did not answer ~A within ~D seconds"
               description +answer-timeout+))
      (wc:dispatch display :timeout 0.05))))

(defun cover-output (display lock compositor output shm colour)
  "Create a lock surface for OUTPUT on LOCK, fill it with COLOUR and return the pieces.

DISPLAY is the connection to flush and pump, LOCK the session lock that owns the surface,
COMPOSITOR the wl_compositor that makes the wl_surface, OUTPUT the wl_output the surface
is for, SHM the wl_shm that backs the pixels, and COLOUR an ARGB integer as PARSE-COLOUR
returns one.

The configure event is waited for before any buffer exists, because the lock surface's
size is the compositor's to choose; the buffer is allocated at the configure's width and
height, filled, acked, attached, damaged over the whole surface and committed.

Returns a plist holding :surface, :lock-surface, :pool, :buffer, :width and :height.  The
pool and the buffer have to outlive the call, because they are the pixels the surface is
showing; the caller destroys all of them when it unlocks."
  (let ((surface (wc:wl-compositor.create-surface compositor))
        (configure nil)
        (lock-surface nil))
    (setf lock-surface (wc:ext-session-lock-v1.get-lock-surface
                        lock surface output))
    (push (lambda (event &rest arguments)
            (when (eq event :configure)
              (setf configure arguments)))
          (wc:proxy-hooks lock-surface))
    (wc:flush display)
    (wait-for display (lambda () configure) "the lock surface's configure")
    (destructuring-bind (serial width height) configure
      (let* ((stride (* 4 width))
             (pool (wc:make-client-pool shm (* stride height)))
             (buffer (wc:allocate-client-buffer pool
                                                :width width :height height
                                                :stride stride :format 0)))
        (wc:client-buffer-fill buffer colour)
        (wc:ext-session-lock-surface-v1.ack-configure lock-surface serial)
        (wc:wl-surface.attach surface buffer 0 0)
        (wc:wl-surface.damage surface 0 0 width height)
        (wc:wl-surface.commit surface)
        (wc:flush display)
        (list :surface surface :lock-surface lock-surface
              :pool pool :buffer buffer :width width :height height)))))

(defun run-demo (request)
  "Lock the session, cover an output, wait and unlock; returns T.

REQUEST is a DEMO-REQUEST: the colour to fill with and an optional number of seconds
after which to unlock without a key press.

The connection is opened, the globals the demo needs (wl_compositor, wl_shm, wl_output,
wl_seat and ext_session_lock_manager_v1) are bound, the lock is requested and its answer
waited for.  An answer of :finished is the compositor refusing the lock; :locked lets the
output be covered, after which the wait ends on a key press or at the --unlock-after
deadline.  Teardown runs on every path out, errors included: the session is given back
first, then the surfaces, the buffer and the pool are destroyed and the connection
closed, each step guarded so that one failure does not stop the rest.

Signals an error when the compositor refuses the lock or never answers; the lock is
released even when that error unwinds through here."
  (let* ((display (wc:connect))
         (globals '())
         (lock nil)
         (answer nil)
         (locked-at nil)
         (key-pressed nil)
         (surfaces '())
         (pool nil)
         (buffer nil))
    (unwind-protect
         (progn
           (let ((registry (wc:wl-display.get-registry display)))
             (push (lambda (event &rest arguments)
                     (when (eq event :global)
                       (push arguments globals)))
                   (wc:proxy-hooks registry))
             (wc:roundtrip display)
             (let* ((compositor (bind-interface registry globals "wl_compositor" 1))
                    (shm (bind-interface registry globals "wl_shm" 1))
                    (output (bind-interface registry globals "wl_output" 1))
                    (seat (bind-interface registry globals "wl_seat" 1))
                    (manager (bind-interface registry globals
                                             "ext_session_lock_manager_v1" 1))
                    (keyboard (wc:wl-seat.get-keyboard seat)))
               (push (lambda (event &rest arguments)
                       (declare (ignore arguments))
                       (when (eq event :key)
                         (setf key-pressed t)))
                     (wc:proxy-hooks keyboard))
               (setf lock (wc:ext-session-lock-manager-v1.lock manager))
               (push (lambda (event &rest arguments)
                       (declare (ignore arguments))
                       (when (member event '(:locked :finished))
                         (setf answer event)))
                     (wc:proxy-hooks lock))
               (wc:flush display)
               (wait-for display (lambda () answer) "the lock's answer")
               (when (eq answer :finished)
                 (error "the compositor refused the lock"))
               (format t "lock-demo: lock requested~%")
               (setf locked-at (get-internal-real-time))
               (let ((covered (cover-output display lock compositor output shm
                                            (demo-request-colour request))))
                 (push (getf covered :lock-surface) surfaces)
                 (push (getf covered :surface) surfaces)
                 (format t "lock-demo: locked, ~Dx~D~%"
                         (getf covered :width) (getf covered :height))
                 ;; Keep the buffer and the pool alive until the unlock: they are the
                 ;; pixels the lock surface is showing.
                 (setf pool (getf covered :pool)
                       buffer (getf covered :buffer))
                 (wc:flush display)
                 ;; The wait ends on a key press, which is the real answer, or at the
                 ;; --unlock-after deadline, whichever comes first.  The deadline is
                 ;; counted from the lock rather than from here, so the time spent
                 ;; covering the output comes out of the delay instead of being added
                 ;; to it.
                 (let ((deadline (and (demo-request-unlock-after request)
                                      (+ locked-at
                                         (* (demo-request-unlock-after request)
                                            internal-time-units-per-second)))))
                   (loop
                     (when (or key-pressed
                               (and deadline (>= (get-internal-real-time) deadline)))
                       (return))
                     (wc:dispatch display :timeout 0.05)))
                 (when key-pressed
                   (format t "lock-demo: a key was pressed~%"))))))
      ;; Every path out of the body arrives here.  The session is given back before the
      ;; surfaces go, and each step is guarded: a failure while freeing must not leave
      ;; the session locked.
      (ignore-errors
        (when lock
          (wc:ext-session-lock-v1.unlock-and-destroy lock)
          (wc:flush display)
          (format t "lock-demo: unlocked~%")))
      (dolist (surface surfaces)
        (ignore-errors
          (typecase surface
            (wc:session-lock-surface (wc:ext-session-lock-surface-v1.destroy surface))
            (t (wc:wl-surface.destroy surface)))))
      (ignore-errors
        (when buffer (wc:destroy-client-buffer buffer)))
      (ignore-errors
        (when pool (wc:destroy-client-pool pool)))
      (ignore-errors (wc:disconnect display)))
    t))

(defun script-arguments ()
  "Return the command-line words after --, or NIL when there is no --.

scripts/lock-demo.sh puts this tool's own arguments after the separator, because
everything before it belongs to SBCL: the script's own --load and --eval, and the image's
options.  NIL means no options were given, which parses as the default request."
  (let ((arguments (uiop:command-line-arguments)))
    (or (cdr (member "--" arguments :test #'string=)) '())))

(defun main (&optional (arguments (script-arguments)))
  "Run the command line; returns an exit status as an integer.

ARGUMENTS is the list of words this tool owns and defaults to what SCRIPT-ARGUMENTS finds
after the -- separator.  --help prints the usage, with the warning that the client
authenticates nobody, and returns 0, as does a request that locks and unlocks.  A
malformed option, a refused lock or an unanswered request prints the reason on standard
error and returns 1."
  (handler-case
      (let ((request (parse-arguments arguments)))
        (if (eq request :help)
            (progn
              (format t "usage: lock-demo [--colour RRGGBB] [--unlock-after SECONDS]~%")
              (format t "~&A demonstration lock client: it authenticates nobody.~%")
              0)
            (progn (run-demo request) 0)))
    (error (condition)
      (format *error-output* "lock-demo: ~A~%" condition)
      1)))
