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
;;;;
;;;; Scrolling is the pointer's other half.  A scroll with a modifier held may name a
;;;; command -- wheel down for the next group, wheel up for the last -- and is then the
;;;; compositor's, while an ordinary scroll is the client's.  The binding lives in the
;;;; same table a key does, under the names ScrollUp, ScrollDown, ScrollLeft and
;;;; ScrollRight, so a file writes (define-key "Super+ScrollDown" (switch-workspace :next)) and
;;;; a reload diffs it like any other binding; what this file adds is the reading of an
;;;; axis event as one of those names, and the cooldown that turns a stream of them into
;;;; one command per gesture.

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
          ;; The same rule as a click: the chrome is the focus's, and this path reaches
          ;; focus without a command.  Nothing else redraws the frame until the pointer
          ;; settles somewhere that needs a layout.  The model follows too, or the keys a
          ;; person presses next would act on the window the pointer left.
          (cf:focus-surface compositor surface)
          (sync-focused-window compositor)
          (sync-decorations compositor))))))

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

;;; ---------------------------------------------------------------------------
;;; Scrolls that are commands
;;; ---------------------------------------------------------------------------

(defparameter +scroll-binding-names+
  '(((:vertical . 1) . "ScrollDown")
    ((:vertical . -1) . "ScrollUp")
    ((:horizontal . 1) . "ScrollRight")
    ((:horizontal . -1) . "ScrollLeft"))
  "The binding name a scroll of one axis in one direction is found under.

Positive vertical is down and positive horizontal is right, which is what wl_pointer
means by the sign of an axis value.  A scroll of zero is no direction at all and names
nothing.")

(defun scroll-binding-name (axis value)
  "The binding name a scroll of AXIS by VALUE asks for, or NIL for no movement."
  (and (plusp (abs value))
       (cdr (assoc (cons axis (if (plusp value) 1 -1)) +scroll-binding-names+
                   :test #'equal))))

(defun scroll-binding-cooling-down-p (compositor)
  "Whether COMPOSITOR ran a scroll command too recently to run another.

A wheel reports one event per notch, but a touchpad reports a hundred events for one
flick, and a command run per event would cross the whole group list before the fingers
stopped.  The cooldown makes one gesture one command: an event inside the window is
consumed -- the client must not scroll a window the modifier took the scroll for -- and
changes nothing."
  (< (ffi:monotonic-seconds) (compositor-scroll-binding-until compositor)))

(defun note-scroll-binding (compositor)
  "Start COMPOSITOR's cooldown for the scroll command that just ran."
  (setf (compositor-scroll-binding-until compositor)
        (+ (ffi:monotonic-seconds) (compositor-scroll-binding-interval compositor)))
  compositor)

(defmethod cf:on-pointer-axis ((compositor coppice-compositor) axis value)
  "A scroll with a modifier held is a command; anything else is the client's.

The name is looked up in the same table the keys use, with the modifier mask depressed
at that moment, so an unbound modifier+scroll is still ordinary scrolling.  A matched
binding consumes the event whether or not the cooldown lets it run, because the picture
and the command belong to the compositor once the modifier says so.  Returns true when
the event was the compositor's."
  (let* ((name (scroll-binding-name axis value))
         (mask (input:modifiers-depressed (cf:compositor-modifiers compositor)))
         (binding (and name (cf.keybindings:binding-for
                             (cf:compositor-keybindings compositor) name mask))))
    (when binding
      (unless (scroll-binding-cooling-down-p compositor)
        (funcall (cf.keybindings:keybinding-function binding))
        (note-scroll-binding compositor))
      t)))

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

;;; ---------------------------------------------------------------------------
;;; Configuring the pointer
;;; ---------------------------------------------------------------------------

(defun set-pointer (&rest options)
  "Set the pointer: :accel-speed, :accel-profile, :natural-scroll,
:focus-follows-mouse and :focus-delay.

The acceleration keys are libinput's own vocabulary; the focus keys say whether the
keyboard follows the pointer and how long the pointer rests first.  A key that is
absent leaves that answer alone."
  (let* ((compositor (config-compositor))
         (plist (copy-list options)))
    (cf:set-pointer-settings
     compositor
     (loop for (key value) on plist by #'cddr
           when (member key '(:accel-speed :accel-profile :natural-scroll))
             append (list key value)))
    (when (or (member :focus-follows-mouse plist)
              (member :focus-delay plist))
      (set-focus-follows-mouse compositor
                               (getf plist :focus-follows-mouse)
                               :delay (getf plist :focus-delay)))
    plist))
