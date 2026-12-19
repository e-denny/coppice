;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; logind: what the session manager asks the compositor to do.
;;;;
;;;; The framework knows how to listen to logind (cf.backend.headless, LOGIND.lisp);
;;;; this file is the policy a running rattoon puts on top.  Two signals matter and they
;;;; lead to the same place:
;;;;
;;;;   PrepareForSleep(true)  the machine is about to sleep, so lock first
;;;;   Session.Lock           the session has been asked to lock, so lock now
;;;;
;;;; Both go through LOCK-NOW, which is exactly what the idle timeout and the (lock)
;;;; binding use, so there is one lock path and one supervision of the child.  The
;;;; session lock itself belongs to the client that takes it; a compositor cannot
;;;; release it, so Unlock is noted and handed back to the client.
;;;;
;;;; A sleep that logind is holding waits for the locked frame.  The framework's monitor
;;;; owns the delaying descriptor, and PREPARE-FOR-SLEEP answers whether a frame is coming
;;;; at all; the lock protocol's own moment (lock.lisp's SESSION-LOCK-REQUESTED) is what
;;;; releases the hold.  A lock taken for any other reason releases nothing, because no
;;;; sleep is waiting.
;;;;
;;;; Starting the monitor is best-effort and belongs to the program rather than to
;;;; START: a session built by a test, a --check-config run and a container with no system
;;;; bus all keep working with no monitor at all.

(in-package #:rattoon)

;;; ---------------------------------------------------------------------------
;;; The subscription
;;; ---------------------------------------------------------------------------

(defun start-logind-monitor (compositor)
  "Subscribe COMPOSITOR to logind's sleep and lock signals, and return the monitor.

Returns NIL when there is no system bus or no logind session, which is a session without
those signals rather than a failure; the reason is in the log.  Idempotent in the sense
that a second call replaces a monitor that has been closed, and does not open a second
connection while one is live."
  (let ((existing (compositor-logind-monitor compositor)))
    (when (and existing (not (cf:logind-monitor-disabled-p existing)))
      (return-from start-logind-monitor existing))
    (when existing
      (cf:close-logind-monitor existing))
    (setf (compositor-logind-monitor compositor)
          (cf:open-logind-monitor compositor))))

(defun poll-logind-monitor (compositor)
  "Read and act on whatever logind has said since the last cycle; returns COMPOSITOR.

Called once per session cycle with no wait, so a signal that arrived while the compositor
was busy is handled at the end of that cycle.  A session with no monitor does nothing."
  (let ((monitor (compositor-logind-monitor compositor)))
    (when monitor
      (cf:poll-logind-monitor monitor)))
  compositor)

(defun stop-logind-monitor (compositor)
  "Close COMPOSITOR's logind subscription, if it has one, and return COMPOSITOR.

Idempotent, because a session that stops twice must not close a descriptor twice."
  (let ((monitor (compositor-logind-monitor compositor)))
    (when monitor
      (cf:close-logind-monitor monitor)
      (setf (compositor-logind-monitor compositor) nil)))
  compositor)

;;; ---------------------------------------------------------------------------
;;; The policy
;;; ---------------------------------------------------------------------------

(defmethod cf:prepare-for-sleep ((compositor rattoon-compositor) starting-p)
  "Lock the session before the machine sleeps, and say what state it woke into.

Returns true when the sleep is worth holding: a lock client was started, or one is
already on its way and will present its frame.  A session that is already locked is
ready as it stands, and a session with no lock command cannot become ready, so both
answer NIL and the machine is not held for a frame that will not come.  The waking
signal starts nothing and answers NIL; the framework takes a new hold afterwards."
  (if starting-p
      (cond
        ((cf:compositor-locked-p compositor)
         (srv:log-message :info "logind: the machine is going to sleep, and the session is locked")
         nil)
        (t
         (srv:log-message :info "logind: the machine is going to sleep, locking the session")
         (or (lock-now compositor)
             ;; A client that was already starting will lock when it connects, so the
             ;; sleep should wait for it even though nothing new was started here.
             (and (compositor-lock-process compositor) t))))
      (progn
        (srv:log-message :info "logind: the machine woke, and the session is ~:[unlocked~;locked~]"
                         (cf:compositor-locked-p compositor))
        nil)))

(defmethod cf:logind-session-lock-requested ((compositor rattoon-compositor))
  "Lock the session because logind asked it to, through the idle timeout's own path."
  (srv:log-message :info "logind: the session has been asked to lock")
  (lock-now compositor))

(defmethod cf:logind-session-unlock-requested ((compositor rattoon-compositor))
  "Record that logind asked the session to unlock, and leave the lock client to it.

The session lock is the client's under ext-session-lock, so this compositor cannot release
it; a client that listens to logind itself, or a person at the keyboard, is what unlocks.
Killing the running client to obey the signal would turn a session-manager request into a
way past the lock screen, which is not this compositor's policy."
  (declare (ignore compositor))
  (srv:log-message :info
                   "logind: the session has been asked to unlock; the lock client owns the release")
  nil)
