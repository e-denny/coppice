;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The idle clock: how long the session has been untouched, and what happens when it
;;;; has been untouched for too long.
;;;;
;;;; idle-inhibit answers whether a client holds the session awake (IDLE-INHIBIT.LISP);
;;;; this file is the clock that asks.  Two delays are measured from the last input:
;;;; BLANK turns the screen black, and TIMEOUT asks for a session lock.  Neither is a
;;;; protocol: they are policy, and a compositor that configures neither never starts
;;;; the timer.
;;;;
;;;; The state machine is a function of the last activity and the current time, which is
;;;; why IDLE-TICK takes a time.  A test advances the clock by calling it with a
;;;; timestamp instead of sleeping, and the reactor timer is only the thing that calls it
;;;; on the monotonic clock in a running session.
;;;;
;;;; The blank itself is a black frame: the output keeps scanning it out, because a frame
;;;; is the one thing every backend can do.  A backend that can also stop driving the
;;;; connector offers COMPOSITOR-OUTPUT-POWER, and the blank asks it after the frame is on
;;;; the screen while waking asks it before the frame is drawn (D182).  And a lock is a
;;;; client's, so the timeout asks REQUEST-SESSION-LOCK: the framework cannot hold the
;;;; session itself, and a compositor names the program that will.

(in-package #:cf.backend.headless)

(defparameter *idle-tick-interval* 1.0
  "How often a running session asks the idle clock whether a delay has expired, in
seconds.

One second is the resolution a lock timeout wants: a person does not notice the
difference between 300 and 301 seconds of idleness, and one wakeup a second is not a
cost.  A test with a short timeout calls IDLE-TICK itself instead of waiting.")

;;; ---------------------------------------------------------------------------
;;; The pointer's own visibility
;;; ---------------------------------------------------------------------------

(defun hide-cursor (compositor reason)
  "Hide COMPOSITOR's pointer for REASON, remembering what visibility to restore.

REASON is a keyword naming who asked -- :BLANK or :LOCK -- and hiding twice for the same
reason changes nothing.  The first reason saves whether the pointer was visible at all,
so a backend that had already hidden it (a nested session whose parent draws the pointer)
gets its own answer back rather than a newly shown arrow.  Returns COMPOSITOR."
  (let ((hidden (compositor-cursor-hidden-by compositor)))
    (unless (member reason hidden)
      (unless hidden
        (setf (compositor-cursor-restore-visible-p compositor)
              (compositor-cursor-visible-p compositor)))
      (setf (compositor-cursor-hidden-by compositor) (cons reason hidden)
            (compositor-cursor-visible-p compositor) nil)))
  compositor)

(defun show-cursor (compositor reason)
  "Stop hiding COMPOSITOR's pointer for REASON, showing it when nothing else hides it.

The value restored is the one HIDE-CURSOR saved, so a session that had no pointer of its
own before the blank or the lock still has none after it.  Returns COMPOSITOR."
  (let ((hidden (remove reason (compositor-cursor-hidden-by compositor))))
    (setf (compositor-cursor-hidden-by compositor) hidden)
    (when (null hidden)
      (setf (compositor-cursor-visible-p compositor)
            (compositor-cursor-restore-visible-p compositor))))
  compositor)

;;; ---------------------------------------------------------------------------
;;; The policy
;;; ---------------------------------------------------------------------------

(defun idle-policy-p (compositor)
  "Whether COMPOSITOR has an idle delay to enforce."
  (or (compositor-idle-timeout compositor)
      (compositor-idle-blank-timeout compositor)))

(defun set-idle-policy (compositor &key timeout blank)
  "Make COMPOSITOR lock after TIMEOUT seconds and blank after BLANK, and return it.

TIMEOUT and BLANK are seconds from the last input, or NIL for \"never\".  Installing a
policy restarts the clock and forgets the previous period's blank and lock attempt, and
a policy with neither delay stops the timer and leaves the session awake.  Signals an
error for a negative or non-numeric delay.

Both delays are absolute: BLANK 60 and TIMEOUT 300 mean a black screen at one minute and
a lock request at five, not a lock five minutes after the screen went black.  A BLANK
smaller than TIMEOUT is therefore the useful arrangement."
  (dolist (pair (list (cons :timeout timeout) (cons :blank blank)))
    (let ((value (cdr pair)))
      (unless (or (null value) (and (realp value) (not (minusp value))))
        (error "~:(~A~) must be a non-negative number of seconds or NIL, not ~S"
               (car pair) value))))
  (stop-idle-timer compositor)
  (setf (compositor-idle-timeout compositor) (and timeout (coerce timeout 'double-float))
        (compositor-idle-blank-timeout compositor)
        (and blank (coerce blank 'double-float))
        (compositor-idle-since compositor)
        (and (idle-policy-p compositor) (ffi:monotonic-seconds))
        (compositor-idle-blanked-p compositor) nil
        (compositor-idle-lock-requested-p compositor) nil)
  (when (idle-policy-p compositor)
    (start-idle-timer compositor))
  compositor)

(defun start-idle-timer (compositor)
  "Arrange IDLE-TICK on the monotonic clock every *IDLE-TICK-INTERVAL* seconds."
  (let ((reactor (srv:display-reactor (compositor-display compositor))))
    (setf (compositor-idle-timer compositor)
          (reactor:add-timer
           reactor *idle-tick-interval*
           (lambda (timer)
             (declare (ignore timer))
             (idle-tick compositor))
           :repeat *idle-tick-interval*)))
  compositor)

(defun stop-idle-timer (compositor)
  "Take COMPOSITOR's idle timer out of its reactor; returns COMPOSITOR."
  (let ((timer (compositor-idle-timer compositor)))
    (when timer
      (reactor:cancel-timer (srv:display-reactor (compositor-display compositor)) timer)
      (setf (compositor-idle-timer compositor) nil)))
  compositor)

;;; ---------------------------------------------------------------------------
;;; Waking, blanking and locking
;;; ---------------------------------------------------------------------------

(defun note-input-activity (compositor)
  "Record that somebody used COMPOSITOR: restart the idle clock and wake the screen.

Called from every injected event, which is the one path a device's input takes, so a
compositor's own keybindings, a drag and a client's keys all count as use.  A blanked
screen is woken; a locked one is not, because the lock client owns the screen and its
wake-up policy is its own.  Either way the clock restarts, and the previous period's
lock attempt is forgotten so that a later timeout may ask again.  Returns true when the
screen had been blank, NIL otherwise."
  (setf (compositor-idle-since compositor) (ffi:monotonic-seconds))
  (unless (compositor-locked-p compositor)
    (setf (compositor-idle-lock-requested-p compositor) nil))
  (if (compositor-idle-blanked-p compositor)
      (progn (unblank-outputs compositor) t)
      nil))

(defun call-output-power (compositor on-p)
  "Ask the backend to switch each output's signal ON-P, or off; return true when any did.

This is the one part of a blank a compositor cannot do with pixels: a card can stop
driving a connector, and the monitor then says so instead of showing a black picture.
The hook is the backend's because the card is, and it is per output because a card with
two connectors switches two signals off.  A compositor without one -- headless, nested --
answers NIL, and its blank remains the black frame it drew.  A backend that refuses or
cannot (a legacy CRTC, a screen that is not ours) answers NIL for the same reason: the
frame is still the blank."
  (let ((called nil))
    (dolist (output (compositor-outputs compositor))
      (let ((hook (or (output-power-hook output)
                      (and (eq output (compositor-primary-output compositor))
                           (compositor-output-power compositor)))))
        (when (and hook (funcall hook compositor on-p))
          (setf called t))))
    called))

(defun blank-outputs (compositor)
  "Blank COMPOSITOR's screen until it is used again, and return COMPOSITOR.

The blank is a frame with no items in it, painted now rather than queued: a blank that
arrives a cycle later can lose a race with a client's commit.  Nothing is unmapped,
hidden or forgotten -- every surface keeps its node and its buffer -- so waking is one
frame and no re-layout.  The pointer is hidden too, because a blank screen with an arrow
on it is a screen somebody is looking at."
  (setf (compositor-idle-blanked-p compositor) t)
  (hide-cursor compositor :blank)
  (invalidate-output compositor)
  (srv:log-message :debug "idle: the screen is blank")
  ;; The frame first: a card that stops driving its connector while the previous frame
  ;; is still in flight would leave the screen showing what it had, and a blank that
  ;; arrives before its pixels is not a blank.
  (render-frame compositor)
  (call-output-power compositor nil)
  compositor)

(defun unblank-outputs (compositor)
  "Wake COMPOSITOR's screen, if it was blank, and return COMPOSITOR.

The next frame repaints everything, because the last frame the damage history knows
about is the blank one and this frame's items are back."
  (when (compositor-idle-blanked-p compositor)
    (setf (compositor-idle-blanked-p compositor) nil)
    (show-cursor compositor :blank)
    ;; The signal first: the waking frame is about to be drawn, and an output switched
    ;; on afterwards would show its first frames late.
    (call-output-power compositor t)
    (invalidate-output compositor)
    (srv:log-message :debug "idle: the screen is awake")
    (request-frame compositor))
  compositor)

(defgeneric request-session-lock (compositor)
  (:documentation
   "Ask COMPOSITOR to lock the session, and return true when a lock client is on its way.

The idle timeout calls this once per idle period; a manual lock calls it through
LOCK-SESSION.  The framework's default does nothing but say so in the log: holding the
session is a client's job under ext-session-lock, so a compositor names the program that
will lock it.  A method that starts a client may return true at once, before the client
has connected; what makes the session locked is the protocol's locked event, not this
answer.")
  (:method ((compositor headless-compositor))
    (declare (ignore compositor))
    (srv:log-message :info
                     "idle: no lock client is configured, so the session stays unlocked")
    nil))

(defun lock-session (compositor)
  "Ask for a lock now, at most once per idle period; returns REQUEST-SESSION-LOCK's answer.

The attempt is recorded before the hook runs, so the idle timer does not ask again while
the first client is connecting and a manual lock is the same attempt as an idle one.  The
flag is cleared by input and by unlocking, so a failed attempt is retried only after the
person has come back and left again."
  (setf (compositor-idle-lock-requested-p compositor) t)
  (request-session-lock compositor))

(defun idle-tick (compositor &optional (now (ffi:monotonic-seconds)))
  "Advance COMPOSITOR's idle clock to NOW and return the phase: :ACTIVE, :IDLE or :BLANKED.

The answer is the state after the tick: :BLANKED means the screen is blank, :IDLE means a
lock was asked for, and :ACTIVE means neither.  A locked session and an idle-inhibited one
are both awake by definition -- the lock client owns the screen, and an inhibitor is a
client saying the output must not blank or lock -- so neither transitions here.

An inhibitor restarts the clock rather than pausing it, so the timeout is measured from
the moment the last inhibitor went away rather than from whenever the session was last
touched, and it wakes a blanked screen: a client that has just asked that the output stay
usable is a reason to show it."
  (let ((since (compositor-idle-since compositor)))
    (cond
      ((null since) :active)
      ((compositor-locked-p compositor)
       (if (compositor-idle-blanked-p compositor) :blanked :active))
      ((idle-inhibited-p compositor)
       (setf (compositor-idle-since compositor) now)
       (unblank-outputs compositor)
       (if (compositor-idle-blanked-p compositor) :blanked :active))
      (t
       (let ((elapsed (- now since)))
         (when (and (compositor-idle-blank-timeout compositor)
                    (not (compositor-idle-blanked-p compositor))
                    (>= elapsed (compositor-idle-blank-timeout compositor)))
           (blank-outputs compositor))
         (when (and (compositor-idle-timeout compositor)
                    (not (compositor-idle-lock-requested-p compositor))
                    (>= elapsed (compositor-idle-timeout compositor)))
           (lock-session compositor))
         (cond ((compositor-idle-blanked-p compositor) :blanked)
               ((compositor-idle-lock-requested-p compositor) :idle)
               (t :active)))))))
