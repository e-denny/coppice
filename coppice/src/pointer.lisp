;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; pointer.lisp: what the pointer asks of the keyboard.
;;;;
;;;; A compositor has one keyboard and one pointer, and who owns the keys is a policy
;;;; question with two honest answers: click-to-focus, where a press decides, and
;;;; follow-the-mouse, where the window under the pointer has them while it rests there.
;;;; The framework's press path is click-to-focus and stays the default; this file adds
;;;; the second answer as a setting, because it is a matter of taste and not of protocol.
;;;;
;;;; The two answers are not exclusive: follow-the-mouse still lets a press focus -- and
;;;; raise -- below, so a session that follows the mouse can click a window that is under
;;;; another without the keyboard moving back to the one on top.  Nothing here focuses a
;;;; window the person did not point at: the pointer is moved by a device, and a window
;;;; that maps under a resting pointer waits for the next motion, which is what a person
;;;; produces before typing anyway.
;;;;
;;;; A delay is a timer, not a poll: the motion arms one, the next motion replaces it,
;;;; and the frame the timer fires in focuses whatever the pointer has settled on.  The
;;;; clock is the reactor's, which is the same clock the idle policy uses.

(in-package #:cl-user)

(in-package #:coppice)

;;; ---------------------------------------------------------------------------
;;; Following the mouse
;;; ---------------------------------------------------------------------------

(defun focus-under-pointer (compositor)
  "Give the keyboard to the window under the pointer, and return it, or NIL.

The window takes the keys without being raised and without the client hearing a click,
because moving the mouse is not pressing a button: a session that both follows the mouse
and raises on hover would rearrange itself under the person's hand.

Nothing happens when nothing takes the keys: the pointer over the bare output, a bar or a
notification whose role does not want them, a lock screen, a window that already has them,
and a drag-and-drop in flight, where the window that was dragged from must keep hearing
the keys until the drop."
  (let ((seat (cf:compositor-seat compositor)))
    (unless (srv:data-drag-active-p seat)
      (multiple-value-bind (surface) (cf:surface-under-cursor compositor)
        (when (and surface
                   (not (eq surface (srv:seat-keyboard-focus seat)))
                   (cf:shell-takes-keyboard-focus
                    compositor (srv:surface-shell-surface surface)))
          (cf:focus-surface compositor surface))))))

(defun cancel-focus-follow-timer (compositor)
  "Forget COMPOSITOR's pending follow-the-mouse step, and return COMPOSITOR.

A timer that has already fired is left to the reactor, which drops it; the slot is what
this clears, so nothing fires twice for one rest."
  (let ((timer (compositor-focus-follow-timer compositor)))
    (when timer
      (reactor:cancel-timer (srv:display-reactor (cf:compositor-display compositor)) timer)
      (setf (compositor-focus-follow-timer compositor) nil)))
  compositor)

(defun arm-focus-follow-timer (compositor delay)
  "Arrange FOCUS-FOLLOW-FIRED after DELAY seconds, replacing one already armed.

DELAY is a positive number of seconds, measured on the monotonic clock.  Replacing rather
than adding a second timer is what makes the delay \"how long the pointer has rested\":
every motion restarts the clock, so a pointer crossing the screen never stops on a window
it merely passed over."
  (cancel-focus-follow-timer compositor)
  (setf (compositor-focus-follow-timer compositor)
        (reactor:add-timer (srv:display-reactor (cf:compositor-display compositor))
                           delay
                           (lambda (timer)
                             (declare (ignore timer))
                             (focus-follow-fired compositor))))
  compositor)

(defun focus-follow-fired (compositor)
  "The pointer has rested for the configured delay: the keyboard follows it.

This is the timer's callback and the function a test calls instead of waiting, so the
decision and the clock stay apart.  Returns what FOCUS-UNDER-POINTER returns."
  (setf (compositor-focus-follow-timer compositor) nil)
  (focus-under-pointer compositor))

(defun set-focus-follows-mouse (compositor follows-p &key delay)
  "Make COMPOSITOR's keyboard follow the pointer, or stop it following; return COMPOSITOR.

FOLLOWS-P is true to follow the mouse and NIL to leave the keyboard where a press put it.
DELAY, when given and positive, is how long the pointer must rest on a window before the
keyboard moves there; NIL or zero is at once.  A delay is kept even while following is
off, so turning it back on does not lose the setting.  Signals an error for a delay that
is negative or not a number, which is a configuration mistake rather than a policy."
  (when (and delay (not (and (realp delay) (not (minusp delay)))))
    (error "the follow-the-mouse delay must be a non-negative number of seconds or NIL, not ~S"
           delay))
  (setf (compositor-focus-follows-mouse compositor) (and follows-p t)
        (compositor-focus-follow-delay compositor)
        (and delay (plusp delay) (coerce delay 'double-float)))
  (unless follows-p
    (cancel-focus-follow-timer compositor))
  compositor)

(defmethod cf:on-pointer-motion :after ((compositor coppice-compositor))
  "The pointer moved: the window under it takes the keys, at once or after the delay.

An AFTER method rather than the only method, because the framework's own answer to a
motion -- the picture the pointer has and the surface the seat hears about -- is decided
first; only then is the keyboard's turn.  A motion a grab owns never arrives here: the
grab is driving a drag, and a drag is what the person is doing.  A motion while the
overview is open does not arrive either, because the overview's method answers it: its
tiles are not windows a keyboard belongs in until one is chosen."
  (when (compositor-focus-follows-mouse compositor)
    (let ((delay (compositor-focus-follow-delay compositor)))
      (if delay
          (arm-focus-follow-timer compositor delay)
          (focus-under-pointer compositor)))))
