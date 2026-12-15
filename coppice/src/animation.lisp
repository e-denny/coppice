;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Motion: easing curves, a small animation clock, and the two transitions
;;;; coppice animates with them -- a workspace crossfade and the overview
;;;; opening and closing (docs/config-and-control.md §5.8-§5.9, D251).
;;;;
;;;; An animation is a duration, a curve and two functions: UPDATE receives the eased
;;;; progress from 0 to 1 and changes the scene, FINISH puts the final state back and
;;;; does whatever had to wait until the motion ended.  There is no retained timeline
;;;; and no dependency on an animation library: the compositor keeps a list on itself,
;;;; the reactor timer wakes it at about sixty frames a second while the list is not
;;;; empty, and a frame is requested after every tick.  With both configured durations
;;;; zero -- the built-in default -- no animation is created and every operation is the
;;;; instant one it always was.

(in-package #:cl-user)

(in-package #:coppice)

(defvar *animation-clock* #'ffi:monotonic-seconds
  "The function an animation reads the current time from, in seconds.

It is a variable so a test can drive progress by hand: binding it to a closure over a
number makes a transition advance exactly as far as the test says without sleeping.")

(defun animation-now ()
  "The current time on the animation clock, in seconds."
  (funcall *animation-clock*))

(defun easing-function (easing)
  "The function EASING names, mapping progress 0..1 to an eased 0..1.

EASING is a keyword -- :LINEAR, :EASE-IN-CUBIC, :EASE-OUT-CUBIC (the default),
:EASE-IN-OUT-CUBIC or :EASE-OUT-QUAD -- or an ordinary function.  Signals an error for
an unknown keyword, because a mistyped curve in a configuration file should name
itself rather than silently falling back."
  (cond
    ((functionp easing) easing)
    ((eq easing :linear) (lambda (x) x))
    ((eq easing :ease-in-cubic) (lambda (x) (* x x x)))
    ((eq easing :ease-out-cubic)
     (lambda (x) (- 1d0 (expt (- 1d0 x) 3))))
    ((eq easing :ease-in-out-cubic)
     (lambda (x)
       (if (< x 0.5d0)
           (* 4d0 x x x)
           (- 1d0 (/ (expt (- 2d0 (* 2d0 x)) 3) 2d0))))) ; placeholder replaced below
    ((eq easing :ease-out-quad)
     (lambda (x) (- 1d0 (* (- 1d0 x) (- 1d0 x)))))
    (t (error "unknown easing ~S; use :linear, :ease-in-cubic, :ease-out-cubic, ~
:ease-in-out-cubic or :ease-out-quad" easing))))

(defun set-animations (&rest options)
  "Set how long the session's transitions take and return the settings now in force.

OPTIONS are :WORKSPACE-DURATION and :OVERVIEW-DURATION in seconds (zero, the default,
means instant) and :EASING, a curve keyword or function as EASING-FUNCTION takes.  A
duration must be a non-negative real.  A change applies to the next transition, not to
one already in flight.

    (set-animations :workspace-duration 0.18 :overview-duration 0.16
                    :easing :ease-out-cubic)"
  (let* ((compositor (config-compositor))
         (workspace (getf options :workspace-duration))
         (overview (getf options :overview-duration))
         (easing (getf options :easing))
         (unknown (plist-without-keys options
                                      '(:workspace-duration :overview-duration :easing))))
    (when unknown
      (error "unknown animation option~P ~S" (length unknown) unknown))
    (flet ((check-duration (value name)
             (unless (and (realp value) (not (minusp value)))
               (error "~S must be a non-negative number of seconds, not ~S" name value))
             (float value 1d0)))
      (when workspace
        (setf (compositor-workspace-duration compositor)
              (check-duration workspace :workspace-duration)))
      (when overview
        (setf (compositor-overview-duration compositor)
              (check-duration overview :overview-duration)))
      (when easing
        (easing-function easing)
        (setf (compositor-animation-easing compositor) easing))
      (list :workspace-duration (compositor-workspace-duration compositor)
            :overview-duration (compositor-overview-duration compositor)
            :easing (compositor-animation-easing compositor)))))

(defstruct (animation (:constructor %make-animation (key start duration easing update
                                                         finish)))
  "One animation in flight: when it began, what curve to use, and what it changes.

KEY identifies the animation so a second one of the same kind replaces it; UPDATE takes
the eased progress and FINISH restores the final state.  The compositor owns the list."
  key
  start
  duration
  easing
  update
  finish)

(defun schedule-animation-timer (compositor)
  "Arrange for COMPOSITOR to tick again in about one frame, if anything is animating.

The timer is a single reactor timer: it fires, clears the slot, ticks, and the tick
schedules the next one if animations remain.  With nothing in flight there is no timer
and the session returns to being purely event-driven."
  (let ((timer (compositor-animation-timer compositor)))
    (when (and (null timer) (compositor-animations compositor))
      (setf (compositor-animation-timer compositor)
            (reactor:add-timer
             (srv:display-reactor (cf:compositor-display compositor))
             (/ 1d0 60d0)
             (lambda (timer)
               (declare (ignore timer))
               (setf (compositor-animation-timer compositor) nil)
               (tick-animations compositor)))))
    (unless (compositor-animations compositor)
      (when timer
        (reactor:cancel-timer (srv:display-reactor (cf:compositor-display compositor))
                              timer)
        (setf (compositor-animation-timer compositor) nil)))
    compositor))

(defun tick-animations (compositor &key (now (animation-now)))
  "Advance COMPOSITOR's animations to NOW, finish the ones that reached their end, and
return how many remain.

UPDATE and FINISH run here, on the compositor's thread and between protocol events, the
same safe point configuration and keybindings run at.  FINISH functions run after the
list has been pruned, so a finish callback that starts the next animation sees a clean
list.  A frame is requested even when an update changed nothing, because a callback
that fires after a tick may be the thing that repaints."
  (let ((finished '())
        (remaining '()))
    (dolist (animation (compositor-animations compositor))
      (let* ((raw (max 0d0
                       (min 1d0
                            (/ (- now (animation-start animation))
                               (animation-duration animation)))))
             (progress (funcall (easing-function (animation-easing animation)) raw)))
        (funcall (animation-update animation) progress)
        (if (>= raw 1d0)
            (push animation finished)
            (push animation remaining))))
    (setf (compositor-animations compositor) (nreverse remaining))
    (dolist (animation (nreverse finished))
      (when (animation-finish animation)
        (funcall (animation-finish animation))))
    (cf:request-frame compositor)
    (schedule-animation-timer compositor)
    (length (compositor-animations compositor))))

(defun cancel-animation (compositor key)
  "Finish and remove COMPOSITOR's animation called KEY, if one is in flight.

Finishing rather than dropping it means the scene returns to a state that agrees with
the model even when a second command interrupted the motion; returns true when an
animation was cancelled."
  (let ((animation (find key (compositor-animations compositor)
                         :key #'animation-key :test #'eq)))
    (when animation
      (setf (compositor-animations compositor)
            (remove animation (compositor-animations compositor) :test #'eq))
      (funcall (animation-update animation) 1d0)
      (when (animation-finish animation)
        (funcall (animation-finish animation)))
      (schedule-animation-timer compositor)
      t)))

(defun cancel-all-animations (compositor)
  "Finish every animation COMPOSITOR has in flight and clear the list."
  (dolist (animation (reverse (compositor-animations compositor)))
    (funcall (animation-update animation) 1d0)
    (when (animation-finish animation)
      (funcall (animation-finish animation))))
  (setf (compositor-animations compositor) nil)
  (schedule-animation-timer compositor)
  compositor)

(defun start-animation (compositor &key key duration easing update finish)
  "Start an animation on COMPOSITOR and return it, or NIL when DURATION is not positive.

KEY is matched with EQ; an animation already in flight under the same key is finished
first.  DURATION is in seconds, EASING is what EASING-FUNCTION accepts, UPDATE is called
with eased progress starting immediately at zero and then on every tick, and FINISH is
called once at the end.  With a zero duration UPDATE and FINISH run once immediately and
no animation is left behind, so a configured zero costs no timer and no frame."
  (if (not (and (realp duration) (plusp duration)))
      (progn
        (when update (funcall update 1d0))
        (when finish (funcall finish))
        nil)
      (progn
        (when key (cancel-animation compositor key))
        (let ((animation (%make-animation key (animation-now)
                                          (float duration 1d0)
                                          easing update finish)))
          (push animation (compositor-animations compositor))
          (let ((progress (funcall (easing-function easing) 0d0)))
            (when update (funcall update progress)))
          (cf:request-frame compositor)
          (schedule-animation-timer compositor)
          animation))))

(defun workspace-scene-nodes (workspace)
  "The scene nodes that draw WORKSPACE: its clients and every frame's chrome.

A transition fades the whole screen side of a group, so the list is the clients' buffer
nodes plus each frame's shadow, background, border, title, tabs and highlight.  Nodes are
listed once each even if a frame's stack repeats one."
  (let ((nodes '()))
    (flet ((add (node)
             (when (and node (not (member node nodes :test #'eq)))
               (push node nodes))))
      (dolist (frame (append (container-frames (workspace-frames workspace))
                             (workspace-floating-frames workspace)))
        (dolist (client (frame-stack frame))
          (add (cf:surface-scene-node client)))
        (let ((deco (frame-decoration-nodes frame)))
          (when deco
            (add (frame-decoration-nodes-shadow deco))
            (add (frame-decoration-nodes-background deco))
            (add (frame-decoration-nodes-border deco))
            (add (frame-decoration-nodes-title deco))
            (add (frame-decoration-nodes-highlight deco))
            (dolist (tab (frame-decoration-nodes-tabs deco))
              (add (cdr tab)))))))
    nodes))

(defun animate-workspace-transition (compositor region old new)
  "Crossfade REGION from OLD to NEW on COMPOSITOR, and return the animation or NIL.

The model has already switched and NEW is laid out; this fades OLD's clients and chrome
from one to zero while NEW's fade in, then hides OLD and lets SYNC-DECORATIONS drop its
chrome.  REGION is accepted for the caller's documentation of what moved and is not
otherwise needed: the groups themselves own their nodes.  A transition whose duration is
zero does nothing, because SELECT-GROUP only calls this when it is positive."
  (declare (ignore region))
  (let ((old-nodes (and old (workspace-scene-nodes old)))
        (new-nodes (workspace-scene-nodes new)))
    (when (or old-nodes new-nodes)
      (start-animation compositor
                       :key :workspace
                       :duration (compositor-workspace-duration compositor)
                       :easing (compositor-animation-easing compositor)
                       :update (lambda (progress)
                                 (dolist (node old-nodes)
                                   (setf (scene:node-opacity node) (- 1d0 progress)))
                                 (dolist (node new-nodes)
                                   (setf (scene:node-opacity node) progress)))
                       :finish (lambda ()
                                 (dolist (node old-nodes)
                                   (setf (scene:node-opacity node) 1d0))
                                 (dolist (node new-nodes)
                                   (setf (scene:node-opacity node) 1d0))
                                 (setf (compositor-transition-groups compositor)
                                       (remove old (compositor-transition-groups compositor)
                                               :test #'eq))
                                 (when old (show-workspace old nil))
                                 (sync-decorations compositor)
                                 (cf:request-frame compositor))))))
