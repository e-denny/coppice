;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; idle: the clock, the blank and the lock request.
;;;;
;;;; The policy is a function of the last activity and a time, so these tests advance it
;;;; by calling CF:IDLE-TICK with a timestamp rather than by sleeping; the one test that
;;;; sleeps is the one that checks the timer really drives it.  A recording compositor
;;;; stands in for a lock client, because starting one is a program's job (LOCK.lisp) and
;;;; a test image must not fork.
;;;;
;;;; The last two tests use a raw client, because "the screen is black" and "a client
;;;; whose window was covered still gets its buffer back" are claims about a frame.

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

(defvar *directory-counter* 0)

(defun make-test-directory ()
  "A private runtime directory for a compositor fixture."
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

Both are policy stand-ins: a real lock request starts a program, and the real
inhibition walks the mapped surfaces (IDLE-INHIBIT.LISP has its own tests)."))

(defmethod cf:request-session-lock ((compositor recording-idle-compositor))
  "Count the request and say a lock client is on its way."
  (incf (recording-lock-requests compositor))
  t)

(defmethod cf:idle-inhibited-p ((compositor recording-idle-compositor))
  "The slot, so a test can say a client is holding the session open."
  (recording-inhibited compositor))

(defmacro with-idle-compositor ((compositor &key (background #xFFFF0000)) &body body)
  "A headless compositor of the recording class on a private socket, and a quiet server."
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
  "The idle clock's own start: the moment the policy was installed."
  (cf:compositor-idle-since compositor))

(defun announced-globals (events)
  "A list of (INTERFACE NAME VERSION) built from the registry's EVENTS.

Each event is (OBJECT OPCODE READER), and a global's arguments are read from its reader;
reading them here is what lets the fixture bind by name rather than by an order that a
compositor with more globals would change."
  (loop for (id opcode reader) in events
        when (and (= 2 id) (= 0 opcode))
          collect (let* ((name (wire:read-uint reader))
                         (interface (wire:read-string reader))
                         (version (wire:read-uint reader)))
                    (list interface name version))))

(defun bind-shm-and-compositor (display socket &key (shm-id 33) (compositor-id 30)
                                                (surface-id 31))
  "Bind wl_shm and wl_compositor, then create one surface."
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
  (read-events socket)                          ; the two shm format events
  socket)

(defun map-surface (display socket &key (shm-id 33) (surface-id 31)
                                      (pool-id 20) (buffer-id 21))
  "Give SURFACE an 8x4 ARGB8888 buffer and commit it, so it maps."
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
  "The server's own surface for the fixture's raw client, or NIL."
  (find-if (lambda (surface) (srv:surface-mapped-p surface))
           (cf:compositor-surfaces compositor)))

;;; ---------------------------------------------------------------------------
;;; The clock
;;; ---------------------------------------------------------------------------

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
