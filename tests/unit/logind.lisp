;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; logind: the subscription, and what each signal asks the compositor to do.
;;;;
;;;; A scripted bus stands in for logind: a socket pair preloaded with the answers to the
;;;; handshake, Hello, GetSession and three AddMatch calls, followed by whatever signal the
;;;; test is about.  Nothing here forks a process or talks to the real system bus, so the
;;;; suite runs equally in a container and on a machine with no logind.
;;;;
;;;; The hooks are recorded rather than performed, because what a compositor does with
;;;; "the machine is going to sleep" is coppice's policy, which has its own test; this file
;;;; is about the plumbing that gets the signal from the bus to the hook.

(in-package #:cl-user)

(defpackage #:wayland.test.logind
  (:use #:cl #:rove)
  (:local-nicknames (#:cf #:cf)
                    (#:dbus #:cf.dbus)
                    (#:ffi #:wayland.ffi))
  (:import-from #:wayland.test.dbus
                #:agree-unix-fd
                #:auth-ok
                #:reply-message
                #:signal-message
                #:write-octets)
  (:documentation
   "Tests for cf.backend.headless's logind monitor: the signals and the hooks."))

(in-package #:wayland.test.logind)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------
;;; A recording compositor, a function and a macro that hold a session id in the
;;; environment, and two macros that put a scripted broker on the other end of a socket
;;; pair.

(defclass recording-compositor (cf:headless-compositor)
  ((sleeps :initform nil :accessor recording-sleeps)
   (locks :initform 0 :accessor recording-locks)
   (unlocks :initform 0 :accessor recording-unlocks)
   (prepares :initform nil :accessor recording-prepares))
  (:documentation
   "A compositor whose three logind hooks are recorded instead of performed.

The display is not needed for these tests, because no hook draws anything, so instances are
made with a NIL display rather than through MAKE-HEADLESS-COMPOSITOR, which would open a
socket for a subject that never uses one."))

(defmethod cf:prepare-for-sleep ((compositor recording-compositor) starting-p)
  (push starting-p (recording-sleeps compositor))
  (and starting-p (recording-prepares compositor)))

(defmethod cf:logind-session-lock-requested ((compositor recording-compositor))
  (incf (recording-locks compositor)))

(defmethod cf:logind-session-unlock-requested ((compositor recording-compositor))
  (incf (recording-unlocks compositor)))

(defun set-session-id (value)
  "Set the XDG_SESSION_ID environment variable to VALUE, or remove it when VALUE is NIL."
  (if value
      (setf (uiop:getenv "XDG_SESSION_ID") value)
      #+sbcl (sb-posix:unsetenv "XDG_SESSION_ID")
      #-sbcl (setf (uiop:getenv "XDG_SESSION_ID") "")))

(defmacro with-session-id ((id) &body body)
  "Run BODY with XDG_SESSION_ID set to ID, or removed when ID is NIL, then restore it.

ID is evaluated first.  Returns the value of the last form in BODY."
  `(let ((previous (uiop:getenv "XDG_SESSION_ID")))
     (unwind-protect
          (progn
            (set-session-id ,id)
            ,@body)
       (set-session-id previous))))

(defparameter *session-path* "/org/freedesktop/login1/session/_9")

(defun logind-head (&key unix-fd)
  "The broker's answers to the handshake, Hello, GetSession and the three AddMatch calls.

UNIX-FD true adds the reply to NEGOTIATE_UNIX_FD, so the connection can carry descriptors.
Returns the concatenated octets."
  (concatenate '(vector (unsigned-byte 8))
               (auth-ok)
               (if unix-fd
                   (agree-unix-fd)
                   (make-array 0 :element-type '(unsigned-byte 8)))
               (reply-message 1 1 :signature "s" :arguments '(":1.30"))
               (reply-message 2 2 :signature "o" :arguments (list *session-path*))
               (reply-message 3 3)
               (reply-message 4 4)
               (reply-message 5 5)))

(defun inhibit-reply (serial)
  "The broker's answer to the SERIAL-th Inhibit call, as octets.

The body names descriptor zero; the descriptor itself is written with the octets by
WRITE-MESSAGE-WITH-FDS, because a message's control data is not part of its encoding."
  (reply-message serial serial :signature "h" :arguments '(0)))

(defun write-message-with-fds (fd octets fds)
  "Write OCTETS to FD, carrying FDS as ancillary data when there are any."
  (if fds
      (ffi:send-with-ancillary fd octets 0 (length octets) fds)
      (write-octets fd octets)))

(defmacro with-holding-logind ((monitor compositor hold &rest extra) &body body)
  "Run BODY with MONITOR on a descriptor-passing broker whose sleep inhibitor is HOLD.

MONITOR and COMPOSITOR are bound to the monitor and to a recording compositor.  The broker
negotiates descriptor passing and answers the Inhibit call with HOLD, one end of a socket
pair the caller owns.  EXTRA holds further octets to write after that reply, so a test
names only the signals it is about.  The connection, the broker and both pair ends are
closed on the way out.  Returns the value of the last form in BODY."
  (let ((other (gensym "HOLD-OTHER")))
    `(multiple-value-bind (client broker) (ffi:make-socket-pair)
       (multiple-value-bind (,hold ,other) (ffi:make-socket-pair)
         (unwind-protect
              (let ((connection nil) (,monitor nil))
                (write-octets broker (logind-head :unix-fd t))
                (write-message-with-fds broker (inhibit-reply 6) (list ,hold))
                ,@(when extra
                    `((write-octets broker
                                    (concatenate '(vector (unsigned-byte 8)) ,@extra))))
                (setf connection (dbus:connect-fd client :unix-fd t))
                (let ((,compositor (make-instance 'recording-compositor
                                                  :display nil :width 100 :height 80)))
                  (setf ,monitor (cf:open-logind-monitor ,compositor :connection connection))
                  (unwind-protect (locally ,@body)
                    (when ,monitor (cf:close-logind-monitor ,monitor)))))
           (ignore-errors (ffi:close-fd broker))
           (ignore-errors (ffi:close-fd ,hold))
           (ignore-errors (ffi:close-fd ,other)))))))

(defun logind-script (&rest extra)
  "The broker's answers to the handshake, Hello, GetSession and three AddMatch calls,
followed by EXTRA.

Returns the concatenated octets."
  (apply #'concatenate '(vector (unsigned-byte 8)) (logind-head) extra))

(defmacro with-scripted-logind ((monitor compositor &rest extra) &body body)
  "Run BODY with MONITOR on a scripted bus and COMPOSITOR bound to a recording compositor.

The script is the standard subscription followed by EXTRA, so a test names only the
signals it is about.  The connection, the monitor and the broker's end are all closed on
the way out.  Returns the value of the last form in BODY."
  `(multiple-value-bind (client broker) (ffi:make-socket-pair)
     (unwind-protect
          (let ((connection nil) (,monitor nil))
            (write-octets broker (logind-script ,@extra))
            (setf connection (dbus:connect-fd client))
            (let ((,compositor (make-instance 'recording-compositor
                                              :display nil :width 100 :height 80)))
              (setf ,monitor (cf:open-logind-monitor ,compositor :connection connection))
              (unwind-protect (locally ,@body)
                (when ,monitor (cf:close-logind-monitor ,monitor)))))
       (ignore-errors (ffi:close-fd broker)))))

;;; ---------------------------------------------------------------------------
;;; The subscription
;;; ---------------------------------------------------------------------------
;;; Opening a monitor from the session id in the environment, and the cases where that
;;; yields nothing: no session, a connector asked for the wrong bus, no bus at all.

(deftest the-session-is-found-through-the-environment
  (with-session-id ("9")
    (with-scripted-logind (monitor compositor)
      (ok monitor "a bus that answers every question yields a monitor")
      (ok (string= *session-path* (cf:logind-monitor-session-path monitor))
          "the session id in XDG_SESSION_ID is the one asked about")
      (ok (eq compositor (cf:logind-monitor-compositor monitor)))
      (ok (not (cf:logind-monitor-disabled-p monitor))
          "and the connection is live")
      (ok (null (cf:logind-monitor-inhibit-fd monitor))
          "a bus that never negotiated descriptors holds no sleep"))))

(deftest a-process-with-no-session-gets-no-monitor
  (with-session-id (nil)
    (multiple-value-bind (client broker) (ffi:make-socket-pair)
      (unwind-protect
           (let ((connection nil))
             (write-octets broker
                           (concatenate '(vector (unsigned-byte 8))
                                        (auth-ok)
                                        (reply-message 1 1 :signature "s" :arguments '(":1.31"))
                                        (reply-message 2 2 :type dbus:+error-message+
                                                              :error-name "org.freedesktop.login1.NoSessionForPID"
                                                              :signature "s"
                                                              :arguments '("PID 1 does not belong to any known session"))))
             (setf connection (dbus:connect-fd client))
             (let* ((compositor (make-instance 'recording-compositor
                                               :display nil :width 100 :height 80))
                    (monitor (cf:open-logind-monitor compositor :connection connection)))
               (ok (null monitor) "no session means no monitor, not an error")
               (ok (not (ffi:fd-open-p client))
                   "and the connection the monitor would have owned is closed")))
        (ignore-errors (ffi:close-fd broker))))))

(deftest the-monitor-asks-for-the-address-the-environment-names
  (with-session-id ("9")
    (multiple-value-bind (client broker) (ffi:make-socket-pair)
      (unwind-protect
           (let ((connection nil) (asked :none) (asked-fds :none))
             (write-octets broker (logind-script))
             (setf connection (dbus:connect-fd client))
             (let ((cf.backend.headless:*logind-connector*
                     (lambda (&key address unix-fd)
                       (setf asked address asked-fds unix-fd)
                       connection)))
               (let ((monitor (cf:open-logind-monitor
                               (make-instance 'recording-compositor
                                              :display nil :width 100 :height 80))))
                 (ok (not (eq :none asked)) "the connector was asked for a bus")
                 (ok (string= (dbus:system-bus-address) asked)
                     "with the address SYSTEM-BUS-ADDRESS names, not NIL")
                 (ok (eq t asked-fds)
                     "and asked for descriptor passing, which the sleep hold needs")
                 (ok monitor "and the monitor uses the connection it answered with")
                 (when monitor (cf:close-logind-monitor monitor)))))
        (ignore-errors (ffi:close-fd broker))))))

(deftest an-unreachable-bus-is-not-an-error
  (with-session-id ("9")
    (let* ((compositor (make-instance 'recording-compositor
                                      :display nil :width 100 :height 80))
           (monitor (cf:open-logind-monitor
                     compositor
                     :address "unix:path=/tmp/cl-wayland-no-such-bus-socket")))
      (ok (null monitor) "a session with no system bus simply has no sleep signals"))))

;;; ---------------------------------------------------------------------------
;;; The signals
;;; ---------------------------------------------------------------------------
;;; What each of the three subscribed signals asks of the compositor, that another signal
;;; does nothing, and that a bus which closes or a monitor closed twice behaves quietly.

(deftest prepare-for-sleep-is-a-boolean-hook
  (with-session-id ("9")
    (with-scripted-logind
        (monitor compositor
         (signal-message 6 "/org/freedesktop/login1"
                         "org.freedesktop.login1.Manager" "PrepareForSleep"
                         :signature "b" :arguments '(t))
         (signal-message 7 "/org/freedesktop/login1"
                         "org.freedesktop.login1.Manager" "PrepareForSleep"
                         :signature "b" :arguments '(nil)))
      (cf:poll-logind-monitor monitor)
      (ok (equal '(nil t) (recording-sleeps compositor))
          "going to sleep is true and waking is false, newest first"))))

(deftest the-session-lock-signal-asleep-is-the-lock-request
  (with-session-id ("9")
    (with-scripted-logind
        (monitor compositor
         (signal-message 6 *session-path* "org.freedesktop.login1.Session" "Lock"))
      (cf:poll-logind-monitor monitor)
      (ok (= 1 (recording-locks compositor))
          "Session.Lock asks the compositor to lock"))))

(deftest the-session-unlock-signal-is-noted-not-performed
  (with-session-id ("9")
    (with-scripted-logind
        (monitor compositor
         (signal-message 6 *session-path* "org.freedesktop.login1.Session" "Unlock"))
      (cf:poll-logind-monitor monitor)
      (ok (= 1 (recording-unlocks compositor))
          "Session.Unlock reaches its hook")
      (ok (zerop (recording-locks compositor))
          "and asks for no lock"))))

(deftest another-signal-on-the-same-connection-is-ignored
  (with-session-id ("9")
    (with-scripted-logind
        (monitor compositor
         (signal-message 6 "/org/freedesktop/login1"
                         "org.freedesktop.login1.Manager" "SessionNew"
                         :signature "so" :arguments '("3" "/org/freedesktop/login1/session/_33")))
      (cf:poll-logind-monitor monitor)
      (ok (null (recording-sleeps compositor)))
      (ok (zerop (recording-locks compositor)))
      (ok (zerop (recording-unlocks compositor))
          "a signal the monitor did not subscribe to does nothing"))))

(deftest polling-a-closed-connection-disables-the-monitor-once
  (with-session-id ("9")
    (multiple-value-bind (client broker) (ffi:make-socket-pair)
      (unwind-protect
           (let ((connection nil))
             (write-octets broker (logind-script))
             (setf connection (dbus:connect-fd client))
             (let* ((compositor (make-instance 'recording-compositor
                                               :display nil :width 100 :height 80))
                    (monitor (cf:open-logind-monitor compositor :connection connection)))
               (ffi:close-fd broker)
               (cf:poll-logind-monitor monitor)
               (ok (cf:logind-monitor-disabled-p monitor)
                   "a bus that has gone closes the monitor")
               (ok (eq monitor (cf:poll-logind-monitor monitor))
                   "polling a disabled monitor is harmless")))
        (ignore-errors (ffi:close-fd broker))))))

(deftest closing-a-monitor-twice-is-harmless
  (with-session-id ("9")
    (with-scripted-logind (monitor compositor)
      (cf:close-logind-monitor monitor)
      (ok (cf:logind-monitor-disabled-p monitor) "the first close disables it")
      (ok (eq monitor (cf:close-logind-monitor monitor))
          "and a second close finds the work already done"))))

;;; ---------------------------------------------------------------------------
;;; The sleep hold
;;;
;;; A delay inhibitor is a descriptor logind hands back; while it is open the machine
;;; waits.  The monitor takes one when it opens because a hold has to exist before the
;;; sleep starts, so these tests are about when it is closed: a lock that is coming keeps
;;; it, a lock that is already there or that cannot start does not, the locked frame
;;; releases it, and a frame that never arrives is given up on once the grace period passes.

(deftest a-monitor-holds-a-sleep-from-the-moment-it-opens
  (with-session-id ("9")
    (with-holding-logind (monitor compositor hold)
      (let ((held (cf:logind-monitor-inhibit-fd monitor)))
        (ok (integerp held) "the monitor holds a descriptor")
        (ok (ffi:fd-open-p held) "and it is open")
        (ok (not (= held hold))
            "as this process's own duplicate of the broker's descriptor")
        (ok (null (cf:logind-monitor-sleep-held-until monitor))
            "while no sleep is waiting")))))

(deftest a-sleep-waits-while-a-frame-is-coming
  (with-session-id ("9")
    (with-holding-logind
        (monitor compositor hold
         (signal-message 7 "/org/freedesktop/login1"
                         "org.freedesktop.login1.Manager" "PrepareForSleep"
                         :signature "b" :arguments '(t)))
      (setf (recording-prepares compositor) t)
      (cf:poll-logind-monitor monitor)
      (let ((held (cf:logind-monitor-inhibit-fd monitor)))
        (ok held "the sleep is held")
        (ok (ffi:fd-open-p held) "with the descriptor still open")
        (ok (cf:logind-monitor-sleep-held-until monitor)
            "and a deadline, so a frame that never comes does not hold for ever")))))

(deftest a-locked-frame-lets-the-sleep-go
  (with-session-id ("9")
    (with-holding-logind
        (monitor compositor hold
         (signal-message 7 "/org/freedesktop/login1"
                         "org.freedesktop.login1.Manager" "PrepareForSleep"
                         :signature "b" :arguments '(t)))
      (setf (recording-prepares compositor) t)
      (cf:poll-logind-monitor monitor)
      (let ((held (cf:logind-monitor-inhibit-fd monitor)))
        (ok (cf:release-sleep-inhibitor monitor)
            "the moment the locked frame is presented releases the sleep")
        (ok (not (ffi:fd-open-p held)) "and closes the descriptor")
        (ok (null (cf:logind-monitor-inhibit-fd monitor)))
        (ok (not (cf:release-sleep-inhibitor monitor))
            "releasing a second time finds nothing to release")))))

(deftest a-sleep-with-nothing-coming-is-not-held
  (with-session-id ("9")
    (with-holding-logind
        (monitor compositor hold
         (signal-message 7 "/org/freedesktop/login1"
                         "org.freedesktop.login1.Manager" "PrepareForSleep"
                         :signature "b" :arguments '(t)))
      ;; The recording compositor answers NIL for the sleep start, so nothing will lock.
      (let ((held (cf:logind-monitor-inhibit-fd monitor)))
        (cf:poll-logind-monitor monitor)
        (ok (not (ffi:fd-open-p held))
            "a descriptor that waits for no frame would delay the sleep for nothing")
        (ok (null (cf:logind-monitor-inhibit-fd monitor)))))))

(deftest a-hold-that-waits-too-long-is-given-up
  (with-session-id ("9")
    (with-holding-logind
        (monitor compositor hold
         (signal-message 7 "/org/freedesktop/login1"
                         "org.freedesktop.login1.Manager" "PrepareForSleep"
                         :signature "b" :arguments '(t)))
      (setf (recording-prepares compositor) t)
      (let ((cf.backend.headless:*sleep-inhibitor-grace-seconds* 0.0)
            (held (cf:logind-monitor-inhibit-fd monitor)))
        (cf:poll-logind-monitor monitor)
        (ok (ffi:fd-open-p held) "the frame has until the deadline to arrive")
        (cf:poll-logind-monitor monitor)
        (ok (not (ffi:fd-open-p held))
            "a frame that never arrives does not keep the machine awake")))))

(deftest waking-takes-a-new-descriptor-for-the-next-sleep
  (with-session-id ("9")
    (multiple-value-bind (client broker) (ffi:make-socket-pair)
      (multiple-value-bind (first-hold first-other) (ffi:make-socket-pair)
        (multiple-value-bind (second-hold second-other) (ffi:make-socket-pair)
          (unwind-protect
               (let ((connection nil) (monitor nil))
                 (write-octets broker (logind-head :unix-fd t))
                 (write-message-with-fds broker (inhibit-reply 6) (list first-hold))
                 (write-octets broker
                               (concatenate '(vector (unsigned-byte 8))
                                            (signal-message 7 "/org/freedesktop/login1"
                                                            "org.freedesktop.login1.Manager"
                                                            "PrepareForSleep"
                                                            :signature "b" :arguments '(t))
                                            (signal-message 8 "/org/freedesktop/login1"
                                                            "org.freedesktop.login1.Manager"
                                                            "PrepareForSleep"
                                                            :signature "b" :arguments '(nil))))
                 (write-message-with-fds broker (inhibit-reply 7) (list second-hold))
                 (setf connection (dbus:connect-fd client :unix-fd t))
                 (let ((compositor (make-instance 'recording-compositor
                                                  :display nil :width 100 :height 80)))
                   (setf monitor (cf:open-logind-monitor compositor :connection connection))
                   (let ((first-held (cf:logind-monitor-inhibit-fd monitor)))
                     (cf:poll-logind-monitor monitor)
                     (let ((second-held (cf:logind-monitor-inhibit-fd monitor)))
                       (ok (and second-held (ffi:fd-open-p second-held))
                           "waking takes a descriptor for the next sleep")
                       (ok (not (eql first-held second-held))
                           "a new one, because the first was closed for the sleep")
                       (ok (equal '(nil t) (recording-sleeps compositor))
                           "and the waking hook ran"))))
                 (when monitor (cf:close-logind-monitor monitor)))
            (ignore-errors (ffi:close-fd broker))
            (ignore-errors (ffi:close-fd first-hold))
            (ignore-errors (ffi:close-fd first-other))
            (ignore-errors (ffi:close-fd second-hold))
            (ignore-errors (ffi:close-fd second-other))))))))

(deftest closing-a-monitor-lets-go-of-the-sleep
  (with-session-id ("9")
    (with-holding-logind (monitor compositor hold)
      (let ((held (cf:logind-monitor-inhibit-fd monitor)))
        (cf:close-logind-monitor monitor)
        (ok (not (ffi:fd-open-p held))
            "a compositor that stops must not keep the machine awake")))))
