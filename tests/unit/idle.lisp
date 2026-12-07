;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; idle: the clock, the blank and the lock request.
;;;;
;;;; The policy is a function of the last activity and a time, so these tests advance it
;;;; by calling CF:IDLE-TICK with a timestamp rather than by sleeping; the one test that
;;;; sleeps is the one that checks the timer really drives it.  A recording compositor
;;;; stands in for a lock client, because starting one is a program's job
;;;; (coppice/src/lock.lisp) and a test image must not fork.
;;;;
;;;; The test under "What the screen shows" uses a raw client, because "the screen is
;;;; black" and "a client whose window was covered still gets its buffer back" are
;;;; claims about a frame.

(in-package #:cl-user)

(defpackage #:wayland.test.idle
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:cf #:cf)
                    (#:scene #:cf.scene)
                    (#:wire #:wayland.wire)
                    (#:ffi #:wayland.ffi))
  (:import-from #:wayland.test.server
                #:with-display
                #:run-server
                #:raw-connect
                #:send-message
                #:send-bind
                #:send-get-registry
                #:read-events
                #:make-client-pool
                #:send-create-pool
                #:send-create-buffer
                #:attach-buffer)
  (:documentation
   "Tests for the idle clock: the timeouts, the blank, the inhibitor and the request."))

(in-package #:wayland.test.idle)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------
;;
;; Everything the tests share: a runtime directory, a compositor whose lock request is
;; counted, the macro that brings one up, and the raw-client steps the frame test needs.
;; The compositor is 160 by 120 with a known background and no pointer, so a pixel can be
;; compared against a colour rather than against a picture.

(defvar *directory-counter* 0)

(defun make-test-directory ()
  "Return a private runtime directory for a compositor fixture.

The name carries the universal time and a counter, so two fixtures in one image do not
share a socket, and the directory is chmodded to #o700, because the socket the compositor
puts in it must be reachable only by this user.  The path comes back with its trailing
slash, as the compositor's runtime directory expects."
  (let ((path (format nil "/tmp/cl-wayland-idle-clock-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defclass recording-idle-compositor (cf:headless-compositor)
  ((lock-requests :initform 0 :accessor recording-lock-requests)
   (inhibited :initform nil :accessor recording-inhibited))
  (:documentation
   "A compositor whose lock request is counted and whose inhibition is a slot.

Both are policy stand-ins.  RECORDING-LOCK-REQUESTS counts the idle policy's attempts,
where a real request starts a lock program, and RECORDING-INHIBITED stands in for the
real inhibition, which walks the mapped surfaces and asks whether any of them holds the
session open (tests/unit/idle-inhibit.lisp has its own tests)."))

(defmethod cf:request-session-lock ((compositor recording-idle-compositor))
  "Count the request and answer true, as a compositor with a lock client would.

The idle policy records its attempt before this runs, so the fixture needs only the
count to tell one idle period's request from the next; a real method would start the
client and could answer before it connected."
  (incf (recording-lock-requests compositor))
  t)

(defmethod cf:idle-inhibited-p ((compositor recording-idle-compositor))
  "Return the inhibition slot, so a test can say a client is holding the session open.

The slot is the whole state: setting it is how the fixture models an inhibitor, and
nothing here inspects a surface."
  (recording-inhibited compositor))

(defmacro with-idle-compositor ((compositor &key (background #xFFFF0000)) &body body)
  "Run BODY with COMPOSITOR bound to a recording compositor on a private socket.

COMPOSITOR is a headless compositor of class RECORDING-IDLE-COMPOSITOR, 160 by 120, with
BACKGROUND as the clear colour in 0xAARRGGBB and with the pointer hidden so pixel tests
never sample the arrow.  The server's log level is :WARN, so the compositor's progress
log does not bury a test's own output.  The display is closed and the runtime directory
removed afterwards, whether BODY returns or signals; the value of BODY is returned."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width 160 :height 120
                                :background ,background
                                :display-name "idle-clock-test-0"
                                :runtime-dir ,directory
                                :compositor-class 'recording-idle-compositor)))
              (setf (cf:compositor-cursor-visible-p ,compositor) nil)
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun start (compositor)
  "Return the moment COMPOSITOR's idle clock is measuring from.

This is the monotonic time the policy was installed at, or the last input after that, so
a test that adds an offset to it measures from the same origin the policy uses.  It is
NIL when no policy is running."
  (cf:compositor-idle-since compositor))

(defun announced-globals (events)
  "Return the globals announced in EVENTS as a list of (INTERFACE NAME VERSION).

EVENTS is what READ-EVENTS returned, each event being (OBJECT OPCODE READER).  A
global's arguments are read out of its reader here, which is what lets the fixture look a
global up by name rather than by a position that a compositor offering more globals
would change."
  (loop for (id opcode reader) in events
        when (and (= 2 id) (= 0 opcode))
          collect (let* ((name (wire:read-uint reader))
                         (interface (wire:read-string reader))
                         (version (wire:read-uint reader)))
                    (list interface name version))))

(defun bind-shm-and-compositor (display socket &key (shm-id 33) (compositor-id 30)
                                                (surface-id 31))
  "Bind wl_shm and wl_compositor on SOCKET and create one wl_surface.

DISPLAY is run after each request, so the registry's globals and the new object exist
before the next step.  SHM-ID, COMPOSITOR-ID and SURFACE-ID are the client-side ids to
use, and the version bound is the lower of 1 and what the server offers.  The wl_shm
format events the bind produces are drained, so the caller starts with an empty queue.
Returns SOCKET."
  (send-get-registry socket 2)
  (run-server display)
  (let ((globals (announced-globals (read-events socket))))
    (dolist (bind (list (list "wl_shm" shm-id)
                        (list "wl_compositor" compositor-id)))
      (destructuring-bind (interface id) bind
        (let ((global (assoc interface globals :test #'string=)))
          (unless global
            (error "the compositor does not offer ~A" interface))
          (send-bind socket 2 (second global) interface
                     (min 1 (third global)) id)))))
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (run-server display)
  (read-events socket)                          ; the two wl_shm.format events
  socket)

(defun map-surface (display socket &key (shm-id 33) (surface-id 31)
                                      (pool-id 20) (buffer-id 21))
  "Give surface SURFACE-ID an 8x4 ARGB8888 buffer and commit it, so the surface maps.

DISPLAY is run after each request.  SHM-ID names the wl_shm the pool is made on, and
POOL-ID and BUFFER-ID are the client-side ids for the pool and the buffer.  The pool's
descriptor is closed as soon as the server has taken the buffer, so the descriptor does
not outlive the assertion.  The buffer is filled with green, which is the pixel the frame
test looks for.  Returns NIL."
  (multiple-value-bind (fd size) (make-client-pool 8 4 #xFF00FF00)
    (unwind-protect
         (progn
           (send-create-pool socket pool-id fd size :shm-id shm-id)
           (run-server display)
           (send-create-buffer socket pool-id buffer-id 0 8 4 32
                               srv:+wl-shm-format-argb8888+)
           (run-server display))
      (ffi:close-fd fd)))
  (attach-buffer socket buffer-id surface-id)
  (send-message socket surface-id 6 nil)        ; wl_surface.commit
  (run-server display)
  nil)

(defun mapped-surface-of (compositor)
  "Return the first mapped surface in COMPOSITOR's scene, or NIL.

The fixture has one client, so the answer is that client's surface when the commit took
effect; NIL is what a map that failed looks like."
  (find-if (lambda (surface) (srv:surface-mapped-p surface))
           (cf:compositor-surfaces compositor)))

;;; ---------------------------------------------------------------------------
;;; The clock
;;; ---------------------------------------------------------------------------
;;
;; Each test installs a policy, ticks the clock by hand and then asks what the phase and
;; the counted lock requests say.  The phases are the policy's whole visible answer:
;; :ACTIVE, :IDLE for a lock that has been asked for, and :BLANKED for a dark screen.

(deftest the-timeout-asks-for-a-lock-once
  (with-idle-compositor (compositor)
    (cf:set-idle-policy compositor :timeout 10)
    (let ((start (start compositor)))
      (ok (eq :active (cf:idle-tick compositor (+ start 5)))
          "before the timeout the session is active")
      (ok (= 0 (recording-lock-requests compositor)) "and nothing has been asked for")
      (ok (eq :idle (cf:idle-tick compositor (+ start 11))) "the timeout asks for a lock")
      (ok (= 1 (recording-lock-requests compositor)) "once")
      (ok (eq :idle (cf:idle-tick compositor (+ start 60)))
          "and the session stays idle until it is used")
      (ok (= 1 (recording-lock-requests compositor))
          "a second tick does not start a second client"))))

(deftest input-restarts-the-clock-and-forgets-the-attempt
  (with-idle-compositor (compositor)
    (cf:set-idle-policy compositor :timeout 10)
    (let ((start (start compositor)))
      (cf:idle-tick compositor (+ start 11))
      (ok (= 1 (recording-lock-requests compositor)))
      (cf:note-input-activity compositor)
      (ok (eq :active (cf:idle-tick compositor (cf:compositor-idle-since compositor)))
          "input restarts the clock")
      (let ((restarted (cf:compositor-idle-since compositor)))
        (ok (eq :active (cf:idle-tick compositor (+ restarted 5))))
        (ok (= 1 (recording-lock-requests compositor))
            "the first period's attempt is not repeated")
        (ok (eq :idle (cf:idle-tick compositor (+ restarted 11))))
        (ok (= 2 (recording-lock-requests compositor))
            "a new idle period may ask again")))))

(deftest a-policy-with-no-delays-never-fires
  (with-idle-compositor (compositor)
    (cf:set-idle-policy compositor)
    (ok (null (cf:compositor-idle-since compositor)) "the clock is not running")
    (ok (eq :active (cf:idle-tick compositor (+ (ffi:monotonic-seconds) 100000)))
        "a tick long after the start is still active")
    (ok (= 0 (recording-lock-requests compositor)))
    (ok (not (cf:compositor-idle-blanked-p compositor)))))

(deftest an-inhibited-session-never-blanks-or-locks
  (with-idle-compositor (compositor)
    (setf (recording-inhibited compositor) t)
    (cf:set-idle-policy compositor :timeout 10 :blank 5)
    (let ((start (start compositor)))
      (ok (eq :active (cf:idle-tick compositor (+ start 1000)))
          "an inhibitor keeps the session active however long it is untouched")
      (ok (= 0 (recording-lock-requests compositor)) "no lock is asked for")
      (ok (not (cf:compositor-idle-blanked-p compositor)) "and nothing is blanked")
      (ok (>= (cf:compositor-idle-since compositor) (+ start 1000))
          "the clock is measured from the inhibition, not from the last input"))))

(deftest a-locked-session-does-not-blank-or-lock-again
  (with-idle-compositor (compositor)
    (cf:set-idle-policy compositor :timeout 10 :blank 5)
    ;; The lock protocol is tested in tests/unit/session-lock.lisp; this test is about
    ;; the idle policy's reading of it, so the state is set directly.
    (setf (cf:compositor-locked-p compositor) t)
    (let ((start (start compositor)))
      (ok (eq :active (cf:idle-tick compositor (+ start 1000))))
      (ok (= 0 (recording-lock-requests compositor)) "a lock in force is not asked for")
      (ok (not (cf:compositor-idle-blanked-p compositor))
          "and the lock client owns the screen, not the blank"))))

(deftest input-wakes-a-blanked-screen
  (with-idle-compositor (compositor)
    ;; The fixture hides the pointer so pixel tests do not sample the arrow; this test is
    ;; about the blank's own hiding, so it starts with a visible one.
    (setf (cf:compositor-cursor-visible-p compositor) t)
    (cf:set-idle-policy compositor :blank 10)
    (let ((start (start compositor)))
      (ok (eq :blanked (cf:idle-tick compositor (+ start 11))) "the screen blanks")
      (ok (cf:compositor-idle-blanked-p compositor))
      (ok (not (cf:compositor-cursor-visible-p compositor)) "and the pointer is hidden")
      (ok (cf:note-input-activity compositor) "input wakes it")
      (ok (not (cf:compositor-idle-blanked-p compositor)))
      (ok (cf:compositor-cursor-visible-p compositor) "and the pointer comes back"))))

(deftest a-blank-asks-the-backend-to-switch-the-signal-off
  (with-idle-compositor (compositor)
    (let ((calls '()))
      (setf (cf:compositor-output-power compositor)
            (lambda (compositor on-p)
              (declare (ignore compositor))
              (push on-p calls)
              t))
      (cf:set-idle-policy compositor :blank 10)
      (let ((start (start compositor)))
        (ok (eq :blanked (cf:idle-tick compositor (+ start 11))))
        (ok (equal '(nil) calls) "the blank switched the signal off")
        (ok (= #xFF000000 (cf:frame-pixel compositor 40 40))
            "and the black frame was drawn before the hook ran")
        (cf:note-input-activity compositor)
        (ok (equal '(t nil) calls) "waking switched it on again")
        ;; Waking with nothing to wake must not touch the card.
        (cf:note-input-activity compositor)
        (ok (equal '(t nil) calls) "an awake screen asks for nothing")))))

(deftest a-backend-that-cannot-switch-the-signal-still-blanks
  (with-idle-compositor (compositor)
    (setf (cf:compositor-output-power compositor) (lambda (compositor on-p)
                                                   (declare (ignore compositor on-p))
                                                   nil))
    (cf:set-idle-policy compositor :blank 10)
    (let ((start (start compositor)))
      (ok (eq :blanked (cf:idle-tick compositor (+ start 11)))
          "the frame is the blank when the card has no switch")
      (ok (= #xFF000000 (cf:frame-pixel compositor 40 40))))))

(deftest the-idle-timer-drives-the-clock
  (with-idle-compositor (compositor)
    (let ((cf.backend.headless::*idle-tick-interval* 0.01))
      (cf:set-idle-policy compositor :timeout 0.03)
      (let ((display (cf:compositor-display compositor)))
        (loop repeat 500
              until (= 1 (recording-lock-requests compositor))
              do (sleep 0.005)
                 (srv:run-once display :timeout 0.005)))
      (ok (= 1 (recording-lock-requests compositor))
          "the reactor's timer asked for the lock without anybody calling IDLE-TICK"))))

;;; ---------------------------------------------------------------------------
;;; What the screen shows
;;; ---------------------------------------------------------------------------
;;
;; A blank that only sets a slot is not a blank, and a window covered by one must still
;; get its buffer back.  Both are claims about pixels, so this section drives a raw client
;; and reads the frame.

(deftest a-blank-screen-is-black-and-a-client-is-still-released
  (with-idle-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-shm-and-compositor display socket)
             (map-surface display socket)
             (ok (mapped-surface-of compositor) "the raw client's surface mapped")
             (cf:set-idle-policy compositor :blank 10)
             (cf:render-frame compositor)
             (let ((before (cf:compositor-presented-count compositor))
                   (start (start compositor)))
               (ok (= #xFFFF0000 (cf:frame-pixel compositor 40 40))
                   "the background is on screen before the blank")
               (ok (= #xFF00FF00 (cf:frame-pixel compositor 2 2))
                   "and the client's green buffer is drawn")
               (ok (eq :blanked (cf:idle-tick compositor (+ start 11))))
               (ok (= #xFF000000 (cf:frame-pixel compositor 2 2))
                   "the blank covers the window")
               (ok (= #xFF000000 (cf:frame-pixel compositor 40 40))
                   "and the background")
               (cf:render-frame compositor)
               (ok (> (cf:compositor-presented-count compositor) before)
                   "a mapped surface is still released and presented while blank")))
        (ffi:close-fd socket)))))
