;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; logind: the session's own state, as the system service tells it.
;;;;
;;;; A compositor learns about a lid closing, a sleep or a request to lock the session
;;;; from logind over D-Bus; no kernel interface says so, and a VT switch is a different
;;;; event.  This file subscribes to the two signals that matter and turns them into the
;;;; policy hooks a compositor answers:
;;;;
;;;;   PrepareForSleep(true)   the machine is about to sleep
;;;;   Session.Lock           the session has been asked to lock
;;;;   Session.Unlock         the session has been asked to unlock
;;;;
;;;; The monitor is deliberately best-effort.  A container has no system bus, a seatd
;;;; session has no logind session, and a headless test has neither; each of those is a
;;;; reason to carry on without sleep and lock signals, not a reason to fail to start.
;;;; OPEN-LOGIND-MONITOR says so in the log and returns NIL.
;;;;
;;;; What is done with a signal is the compositor's, so it is a generic hook.  The
;;;; defaults only log: a compositor that has no lock program cannot lock, and one that
;;;; does answers PREPARE-FOR-SLEEP by locking through the same path the idle timeout uses.
;;;;
;;;; A sleep is not merely announced, it can be held.  logind takes a *delay inhibitor*
;;;; for sleep as a descriptor it hands back: while that descriptor is open the machine
;;;; waits, and closing it is what lets the sleep happen.  The monitor takes one when it
;;;; opens -- a hold has to exist before the sleep starts, so it cannot be arranged after
;;;; the signal -- releases it once the compositor says the locked frame is presented, and
;;;; takes a new one when the machine wakes.  Descriptor passing is negotiated in the
;;;; handshake for exactly this; a bus that will not pass descriptors leaves a monitor
;;;; without a hold, which is the state the lock flow was in before it existed.
;;;;
;;;; The hold is bounded.  If the lock frame never arrives -- a lock client that hangs, a
;;;; compositor with no lock program that claimed otherwise -- the monitor releases the
;;;; sleep after *SLEEP-INHIBITOR-GRACE-SECONDS* and says so, because holding a machine
;;;; awake for a frame that will never be painted is worse than sleeping unlocked.

(in-package #:cf.backend.headless)

;;; ---------------------------------------------------------------------------
;;; The hooks
;;; ---------------------------------------------------------------------------

(defgeneric prepare-for-sleep (compositor starting-p)
  (:documentation
   "Tell COMPOSITOR that the machine is going to sleep, or has woken up.

STARTING-P is true for the signal before the sleep and NIL for the one after it.  The
framework's method only logs: whether to lock, and what to do with a session that is
still locked on the way back, is a compositor's policy.  A compositor that has a lock
program normally requests a lock when STARTING-P is true.

Returns true when the compositor is arranging for the session to be locked and will call
RELEASE-SLEEP-INHIBITOR once the locked frame is presented, which is what keeps a waiting
sleep waiting.  NIL means nothing more is coming -- the session is already locked, no
lock program is configured, or it would not start -- so a sleep that is waiting is
released at once rather than held for a frame that will never be painted.")
  (:method ((compositor headless-compositor) starting-p)
    (declare (ignore compositor))
    (srv:log-message :info "logind: the machine is ~:[waking~;going to sleep~]"
                     starting-p)
    nil))

(defgeneric logind-session-lock-requested (compositor)
  (:documentation
   "Tell COMPOSITOR that logind asked its session to lock.

This is the same request the idle timeout makes, arriving from the session manager
instead of from a person's absence; the framework's method only logs.")
  (:method ((compositor headless-compositor))
    (declare (ignore compositor))
    (srv:log-message :info "logind: the session has been asked to lock")))

(defgeneric logind-session-unlock-requested (compositor)
  (:documentation
   "Tell COMPOSITOR that logind asked its session to unlock.

The session lock belongs to a client, so a compositor cannot release it and the
framework's method only logs.  What a compositor with a lock client can do about it is
that client's business, not this hook's.")
  (:method ((compositor headless-compositor))
    (declare (ignore compositor))
    (srv:log-message :info "logind: the session has been asked to unlock")))

;;; ---------------------------------------------------------------------------
;;; The monitor
;;; ---------------------------------------------------------------------------

(defvar *logind-connector* (lambda (&key address unix-fd)
                             (dbus:connect :address address :unix-fd unix-fd))
  "How a monitor reaches the bus: a function of :ADDRESS and :UNIX-FD.

The default connects, asking for descriptor passing when the monitor wants a sleep hold.
A test binds this to a scripted connection so that the call path which chooses the address
and the negotiation is exercised without a system bus; it is the same kind of seam as
rattoon's lock launcher, and for the same reason.")

(defparameter *sleep-inhibitor-grace-seconds* 4.0
  "How long a sleep is held waiting for a locked frame, in seconds.

logind stops waiting at its own InhibitDelayMaxSec (five seconds by default) and sleeps
regardless, so this is deliberately shorter: a compositor that has not painted by then
has a lock client that is not going to, and holding the machine for it is worse than
sleeping.")

(defparameter *sleep-inhibitor-why* "the session is locked before the machine sleeps"
  "What logind shows a person in its inhibitor list.

A parameter rather than a constant because a string constant is a fresh object on each
load, which SBCL refuses to redefine.")

(defparameter *prepare-for-sleep-rule*
  "type='signal',sender='org.freedesktop.login1',interface='org.freedesktop.login1.Manager',member='PrepareForSleep'"
  "The match rule for the sleep signal, which is the manager's rather than a session's.")

(defclass logind-monitor ()
  ((connection :initarg :connection :reader logind-monitor-connection)
   (compositor :initarg :compositor :reader logind-monitor-compositor)
   (session-path :initarg :session-path :initform nil :reader logind-monitor-session-path)
   (inhibit-fd :initform nil :accessor logind-monitor-inhibit-fd)
   (sleep-held-until :initform nil :accessor logind-monitor-sleep-held-until)
   (disabled-p :initform nil :accessor logind-monitor-disabled-p))
  (:documentation
   "A subscription to the parts of logind a compositor cares about.

CONNECTION is the system-bus connection, COMPOSITOR the compositor the hooks are called
on, and SESSION-PATH the logind session object this process belongs to -- the path whose
Lock and Unlock signals are wanted.  INHIBIT-FD is the delay inhibitor held for the next
sleep, or NIL when the bus does not pass descriptors.  SLEEP-HELD-UNTIL is the deadline by
which a locked frame must arrive, and is NIL when no sleep is waiting for this
compositor.  DISABLED-P is set once the connection has failed or been closed, so an outer
loop stops asking."))

(defun logind-session-object (connection interface member signature arguments)
  "Ask logind for one session object path, or NIL when it knows no such session."
  (declare (ignore interface))
  (handler-case
      (let ((reply (dbus:call connection "/org/freedesktop/login1"
                              "org.freedesktop.login1.Manager" member
                              :destination "org.freedesktop.login1"
                              :signature signature
                              :arguments arguments)))
        (dbus:reader-string (dbus:message-reader reply)))
    (dbus:dbus-call-error () nil)))

(defun logind-session-path (connection)
  "The logind session object path this process belongs to, or NIL.

The session id from XDG_SESSION_ID comes first: logind puts it in the session's
environment, it survives being started through a shell, and it is the identifier a person
and loginctl use.  GetSessionByPID is the fallback for a process whose environment does
not carry it; it answers only when the kernel's session scope has the process, which a
compositor started by a display manager normally is and a test run from a terminal
usually is not.  A process outside any logind session -- a container, a seatd session --
has no answer at all, which is not an error."
  (let ((id (uiop:getenv "XDG_SESSION_ID")))
    (or (and (stringp id) (plusp (length id))
             (logind-session-object connection "org.freedesktop.login1.Manager"
                                    "GetSession" "s" (list id)))
        (logind-session-object connection "org.freedesktop.login1.Manager"
                               "GetSessionByPID" "u" (list (ffi:process-id))))))

(defun take-sleep-inhibitor (monitor)
  "Ask logind to delay a sleep until MONITOR's descriptor is closed, and return it.

A monitor holds a descriptor for the whole of a quiet session: logind takes the delay
inhibitor into account when a sleep starts, and a descriptor opened after that moment
delays nothing.  Returns NIL when the connection did not negotiate descriptor passing or
logind refused, which leaves a session that may sleep at once rather than one that cannot
start."
  (let ((held (logind-monitor-inhibit-fd monitor)))
    (when held (return-from take-sleep-inhibitor held))
    (unless (dbus:connection-unix-fd-p (logind-monitor-connection monitor))
      (return-from take-sleep-inhibitor nil))
    (handler-case
        (let ((reply (dbus:call (logind-monitor-connection monitor)
                                "/org/freedesktop/login1"
                                "org.freedesktop.login1.Manager" "Inhibit"
                                :destination "org.freedesktop.login1"
                                :signature "ssss"
                                :arguments (list "sleep" "rattoon"
                                                 *sleep-inhibitor-why* "delay"))))
          (let ((fd (dbus:reader-fd (dbus:message-reader reply))))
            (setf (logind-monitor-inhibit-fd monitor) fd
                  (logind-monitor-sleep-held-until monitor) nil)
            (srv:log-message :info "logind: a sleep will wait for the session to be locked")
            fd))
      (dbus:dbus-error (condition)
        (srv:log-message :warn "logind: the sleep inhibitor is off (~A)" condition)
        nil))))

(defun close-sleep-inhibitor (monitor)
  "Close whatever descriptor MONITOR holds for sleep and forget any waiting sleep.

Returns true when a descriptor was closed.  Closing is what lets logind proceed, so this
is the one operation both an answered sleep and a monitor that is shutting down use."
  (let ((fd (logind-monitor-inhibit-fd monitor)))
    (setf (logind-monitor-inhibit-fd monitor) nil
          (logind-monitor-sleep-held-until monitor) nil)
    (when fd
      (ignore-errors (ffi:close-fd fd))
      t)))

(defun release-sleep-inhibitor (monitor)
  "Close MONITOR's delaying descriptor, letting a sleep logind is holding proceed.

Only a descriptor that is holding a sleep the compositor is still preparing to lock is
closed; one that is merely standing for the next sleep is left open, so a lock taken for
its own sake does not quietly disarm the hold.  Returns true when a waiting sleep was
released."
  (when (logind-monitor-sleep-held-until monitor)
    (let ((closed (close-sleep-inhibitor monitor)))
      (when closed
        (srv:log-message :info "logind: the sleep is no longer held"))
      closed)))

(defun open-logind-monitor (compositor &key (address (dbus:system-bus-address)) connection
                                            (inhibit t))
  "Subscribe COMPOSITOR to logind's sleep and session lock signals, and return a monitor.

ADDRESS is the system bus, taken from the environment by default.  CONNECTION is an
already-open bus connection to use instead of opening ADDRESS, which is the seam a test
uses to stand a scripted bus in place; either way the monitor owns the connection until
CLOSE-LOGIND-MONITOR.  INHIBIT asks logind to hold a sleep until this compositor is
ready, which needs a connection that negotiated descriptor passing.  Returns NIL, after
logging at info level, when the bus is unreachable, the handshake fails, or this process
belongs to no logind session: a compositor without sleep signals is a compositor with
less policy, not a compositor that cannot start."
  (handler-case
      (let* ((connection (or connection (funcall *logind-connector*
                                                 :address address
                                                 :unix-fd (and inhibit t))))
             (session (logind-session-path connection)))
        (if (null session)
            (progn
              (dbus:disconnect connection)
              (srv:log-message :info
                               "logind: this process belongs to no logind session, so sleep and lock signals are off")
              nil)
            ;; A subscription that fails half way gives the connection back rather than
            ;; leaving a socket nobody can reach: the monitor is the only owner it has.
            (handler-case
                (progn
                  (dbus:add-match connection *prepare-for-sleep-rule*)
                  (dolist (member '("Lock" "Unlock"))
                    (dbus:add-match connection
                                    (format nil "type='signal',sender='org.freedesktop.login1',path='~A',interface='org.freedesktop.login1.Session',member='~A'"
                                            session member)))
                  (srv:log-message :info "logind: watching ~A for sleep and lock signals" session)
                  (let ((monitor (make-instance 'logind-monitor
                                                :connection connection
                                                :compositor compositor
                                                :session-path session)))
                    (when inhibit (take-sleep-inhibitor monitor))
                    monitor))
              (dbus:dbus-error (condition)
                (dbus:disconnect connection)
                (error condition)))))
    (dbus:dbus-error (condition)
      (srv:log-message :info "logind: the session monitor is off (~A)" condition)
      nil)
    (ffi:io-error (condition)
      (srv:log-message :info "logind: the system bus is not reachable (~A)" condition)
      nil)))

(defun dispatch-logind-message (monitor message)
  "Run the hook MESSAGE implies on MONITOR's compositor.

Only signals are interesting, and only the three the monitor subscribes to; anything else
-- a reply, another service's signal that a match let through -- is ignored.  The sleep
signal also moves the hold: going to sleep while the compositor is preparing keeps the
descriptor open until the locked frame is presented, going to sleep with nothing coming
closes it at once, and waking takes a descriptor for the next one."
  (when (= (dbus:message-type message) dbus:+signal-message+)
    (let ((compositor (logind-monitor-compositor monitor))
          (interface (dbus:message-interface message))
          (member (dbus:message-member message)))
      (cond
        ((and (string= interface "org.freedesktop.login1.Manager")
              (string= member "PrepareForSleep"))
         (if (dbus:reader-boolean (dbus:message-reader message))
             (if (prepare-for-sleep compositor t)
                 (setf (logind-monitor-sleep-held-until monitor)
                       (+ (ffi:monotonic-seconds) *sleep-inhibitor-grace-seconds*))
                 (close-sleep-inhibitor monitor))
             (progn
               (prepare-for-sleep compositor nil)
               (take-sleep-inhibitor monitor))))
        ((string= interface "org.freedesktop.login1.Session")
         (cond
           ((string= member "Lock") (logind-session-lock-requested compositor))
           ((string= member "Unlock") (logind-session-unlock-requested compositor))))))))

(defun poll-logind-monitor (monitor)
  "Read whatever the bus has for MONITOR, run the hooks, and return MONITOR.

Called once per session cycle with no wait.  A sleep that has waited longer than
*SLEEP-INHIBITOR-GRACE-SECONDS* for its frame is released first, so a lock client that
never paints cannot keep the machine awake.  A connection that has failed is closed and
the monitor is disabled, which is logged once rather than every cycle."
  (when (and monitor (not (logind-monitor-disabled-p monitor)))
    (let ((deadline (logind-monitor-sleep-held-until monitor)))
      (when (and deadline (>= (ffi:monotonic-seconds) deadline))
        (when (close-sleep-inhibitor monitor)
          (srv:log-message :warn
                           "logind: the lock frame did not arrive in time, so the sleep is released"))))
    (handler-case
        (dbus:drain-messages (logind-monitor-connection monitor)
                             :timeout-ms 0
                             :each (lambda (message)
                                     (dispatch-logind-message monitor message)))
      (dbus:dbus-error (condition)
        (srv:log-message :warn "logind: the session monitor is off: ~A" condition)
        (setf (logind-monitor-disabled-p monitor) t)
        (ignore-errors (dbus:disconnect (logind-monitor-connection monitor))))))
  monitor)

(defun close-logind-monitor (monitor)
  "Close MONITOR's sleep hold and bus connection and mark it disabled; returns MONITOR.

Idempotent, so a session that stops twice does not close a descriptor twice."
  (when monitor
    (close-sleep-inhibitor monitor)
    (ignore-errors (dbus:disconnect (logind-monitor-connection monitor)))
    (setf (logind-monitor-disabled-p monitor) t))
  monitor)
