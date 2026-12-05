;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The session lock's policy: what this compositor hides, draws and focuses while
;;;; a client holds the session.
;;;;
;;;; The protocol state machine is cl-wayland-server's SESSION-LOCK.LISP, and it
;;;; leaves three questions open.  What does locking look like?  Here: every
;;;; surface that is not a lock surface is made invisible, the output is cleared
;;;; to an opaque colour, and the lock surfaces are overlay nodes above the
;;;; window stack.  What size is a lock surface?  The output's.  Who has the
;;;; keyboard?  The lock client, once its surface maps, and nobody else.
;;;;
;;;; The server sends the locked event as soon as SESSION-LOCK-REQUESTED returns
;;;; true, and the protocol forbids that event before a frame that hides the
;;;; unlocked session has been presented.  That is why the method below draws the
;;;; frame instead of asking for one: the promise is about pixels that have left
;;;; the compositor, and a queued frame is a promise about the future.
;;;;
;;;; Deliberately not here: starting a lock on an idle timeout, blanking the
;;;; outputs after a delay, logind sleep and lid handling, and choosing what to
;;;; focus on unlock.  Those are the lock *flow*, a policy of its own; this file
;;;; is the protocol's half of it.

(in-package #:cf.backend.headless)

;;; ---------------------------------------------------------------------------
;;; Reading the state
;;; ---------------------------------------------------------------------------

(defun lock-surface-p (surface)
  "Whether SURFACE's role is a session lock surface."
  (let ((shell (and surface (srv:surface-shell-surface surface))))
    (and shell (typep shell 'srv:ext-session-lock-surface-v1) t)))

(defun lock-surface-node-visible-p (compositor lock-surface)
  "Whether LOCK-SURFACE should be drawn: its lock must be the lock in force."
  (let ((lock (srv:ext-session-lock-surface-v1-lock lock-surface)))
    (and lock
         (eq lock (compositor-session-lock compositor))
         (srv:ext-session-lock-v1-locked-p lock)
         t)))

(defun lock-pointer-surface (compositor &optional (x (compositor-cursor-x compositor))
                                             (y (compositor-cursor-y compositor)))
  "The mapped lock surface of the lock in force under X, Y, or the first one.

This is who the pointer belongs to while the session is locked.  It is looked up rather
than remembered because a lock client may commit its surface, replace it or lose it, and
the answer should follow the scene instead of a copy of it.  X and Y are layout
coordinates and default to the pointer's: with one lock surface per output, the one the
pointer is over is the one that gets the pointer."
  (let ((lock (compositor-session-lock compositor))
        (fallback nil))
    (when lock
      (dolist (surface (compositor-surfaces compositor))
        (let ((shell (srv:surface-shell-surface surface)))
          (when (and (typep shell 'srv:ext-session-lock-surface-v1)
                     (eq (srv:ext-session-lock-surface-v1-lock shell) lock)
                     (srv:surface-mapped-p surface))
            (let ((output (surface-output surface)))
              (cond ((and output (output-contains-p output x y))
                     (return-from lock-pointer-surface surface))
                    ((null fallback) (setf fallback surface))))))))
    fallback))

;;; ---------------------------------------------------------------------------
;;; Hiding and restoring the session
;;; ---------------------------------------------------------------------------

(defun hide-session-for-lock (compositor)
  "Make every surface that is not a lock surface invisible; returns how many.

Invisible rather than removed: a node that stays in the scene keeps its place and
its stacking for the moment the session is unlocked, and the scene already draws,
hit-tests and damages only what is visible.  A window that maps while locked is
hidden the same way, in the commit path."
  (let ((hidden 0))
    (dolist (surface (compositor-surfaces compositor))
      (unless (lock-surface-p surface)
        (let ((node (surface-scene-node surface)))
          (when (and node (scene:node-visible-p node))
            (setf (scene:node-visible-p node) nil)
            (incf hidden)))))
    (srv:log-message :debug "session locked: ~D surface~:P hidden" hidden)
    hidden))

(defun show-session-after-unlock (compositor)
  "Make every mapped surface visible again; returns how many.

A surface that unmapped while the session was locked has no node to show, so it is
skipped: its own next commit places it as usual."
  (let ((shown 0))
    (dolist (surface (compositor-surfaces compositor))
      (when (and (srv:surface-mapped-p surface)
                 (not (lock-surface-p surface)))
        (let ((node (surface-scene-node surface)))
          (when (and node (not (scene:node-visible-p node)))
            (setf (scene:node-visible-p node) t)
            (incf shown)))))
    (srv:log-message :debug "session unlocked: ~D surface~:P shown" shown)
    shown))

(defun forget-lock-surfaces (compositor)
  "Take every lock surface's node out of the scene; returns how many.

The client's lock surfaces stay addressable until it destroys them, so the objects
survive; only their pictures go, because a lock surface after unlocking is a
picture of a session that is no longer locked."
  (let ((forgotten 0))
    (dolist (surface (copy-list (compositor-surfaces compositor)))
      (when (lock-surface-p surface)
        (when (surface-scene-node surface)
          (forget-surface compositor surface)
          (incf forgotten))))
    forgotten))

;;; ---------------------------------------------------------------------------
;;; The hooks the server calls
;;; ---------------------------------------------------------------------------

(defmethod srv:session-lock-requested ((compositor headless-compositor) lock)
  "Accept LOCK's request, hide the session, and present the locked frame.

The protocol makes the locked event conditional on a frame that leaves none of the
unlocked session visible having been presented on every output, and the server
sends it as soon as this returns true, so the frame is drawn here and the answer is
true only once the pixels are in the target.  Hiding is a visibility change rather
than a removal, which is what makes unlocking cheap and exact.

Three things belong to the flow rather than to the protocol and are done here because
this is the one moment that knows the session is becoming locked: the window with the
keyboard is remembered for the unlock, a drag in flight is cancelled, and the screen is
woken if it had been blanked -- a lock whose pixels never leave the compositor because a
blank frame won the race is a session that still looks unlocked.  The pointer is hidden
for the same reason it is hidden on a blank: a locked screen with an arrow on it shows a
stranger where a person's mouse is.

One output is rendered, so one frame is the whole answer.  Returns true."
  (setf (compositor-session-lock compositor) lock
        (compositor-locked-p compositor) t
        (compositor-lock-restore-focus compositor)
        (srv:seat-keyboard-focus (compositor-seat compositor))
        ;; The idle clock starts again from the lock, so that the rest of a long lock is
        ;; not an idle period that fires a second client the moment it ends.
        (compositor-idle-since compositor) (ffi:monotonic-seconds))
  (when (srv:data-drag-active-p (compositor-seat compositor))
    (srv:cancel-data-drag (compositor-seat compositor)))
  (unblank-outputs compositor)
  (hide-cursor compositor :lock)
  (hide-session-for-lock compositor)
  ;; No window keeps the keyboard while the session is locked.  The lock client takes
  ;; it when its surface maps, through SHELL-TAKES-KEYBOARD-FOCUS, and the pointer goes
  ;; to the same surface so that a click cannot reach a hidden window.
  (focus-surface compositor nil)
  (update-pointer compositor)
  (invalidate-output compositor)
  (render-frame compositor)
  (srv:log-message :info "session locked by client ~D"
                   (srv:client-id (srv:resource-client lock)))
  t)

(defmethod srv:session-lock-unlocked ((compositor headless-compositor) lock)
  "The session is unlocked: give the window stack back and draw it.

The client asked for this, so it is a restoration rather than a policy: what was
hidden is shown again, the lock surfaces' pictures are taken out of the scene, and the
keyboard goes back to the window that had it when the lock was taken, if that window is
still mapped.  A window that closed while the session was locked leaves the keyboard
unowned, which is the same answer a closed window gets at any other time.  The idle clock
starts again from the unlock, so a lock that lasted an hour does not immediately blank or
lock the session it has just given back.

Returns NIL."
  (declare (ignore lock))
  (setf (compositor-locked-p compositor) nil
        (compositor-session-lock compositor) nil)
  (srv:log-message :info "session unlocked")
  (show-cursor compositor :lock)
  ;; The keyboard is given up before the lock surfaces go, so removing them cannot
  ;; hand it to a window: the window that had it gets it back explicitly, below.
  (focus-surface compositor nil)
  (forget-lock-surfaces compositor)
  (show-session-after-unlock compositor)
  (setf (compositor-idle-since compositor) (ffi:monotonic-seconds)
        (compositor-idle-lock-requested-p compositor) nil)
  (let ((restore (prog1 (compositor-lock-restore-focus compositor)
                   (setf (compositor-lock-restore-focus compositor) nil))))
    (when (and restore
               (not (srv:resource-destroyed-p restore))
               (srv:surface-mapped-p restore)
               (shell-takes-keyboard-focus compositor (srv:surface-shell-surface restore)))
      (focus-surface compositor restore)))
  (update-pointer compositor)
  (invalidate-output compositor)
  (request-frame compositor)
  nil)

(defmethod srv:session-lock-surface-size ((output cf-output))
  "The size a lock surface for OUTPUT must be: that output's layout rectangle.

The configure is in the surface's own coordinates, and a lock surface's buffer is
expected to be the size of the output it covers, so the output's layout size is the
answer rather than the device size -- each output's own, because a lock surface covers
one output and not the union of them.  An output with no state behind it falls back to
the protocol layer's answer."
  (let ((state (cf-output-state output)))
    (if state
        (values (output-width state) (output-height state))
        (call-next-method))))

(defmethod srv:session-lock-surface-committed ((surface cf-surface)
                                               (lock-surface srv:ext-session-lock-surface-v1))
  "SURFACE has committed as LOCK-SURFACE: show it above everything, or not at all.

The node is created on the first mapped commit by ON-NEW-LOCK-SURFACE and lives in
the scene's overlay, so it covers the window stack without being part of it.  A lock
surface whose lock is not the one in force -- a refused lock, or one already
unlocked -- keeps its node hidden: the protocol says a lock surface is only
displayed while the lock succeeded.  Returns NIL."
  (let* ((owner (srv:surface-owner surface))
         (compositor (and owner (cf-compositor-headless owner)))
         (node (and compositor (surface-scene-node surface))))
    (when (and compositor node)
      (if (lock-surface-node-visible-p compositor lock-surface)
          (progn
            (let ((output (surface-output surface)))
              (scene:set-node-position node (output-x output) (output-y output)))
            (scene:node-raised node)
            (setf (scene:node-visible-p node) t)
            ;; This surface owns the pointer now, at the position it already has; it is
            ;; what gives a lock client pointer enter and motion.
            (update-pointer compositor))
          (setf (scene:node-visible-p node) nil)))
    nil))

(defmethod srv:session-lock-surface-closed ((surface cf-surface)
                                            (lock-surface srv:ext-session-lock-surface-v1))
  "A lock surface is going away: take its node out of the scene.

The compositor's fallback for an output with no lock surface is the locked
background, which the frame paints whenever nothing covers it, so nothing else is
needed here.  SURFACE is NIL when its wl_surface died first, and then the node has
already been pruned with it.  Returns NIL."
  (declare (ignore lock-surface))
  (let* ((owner (srv:surface-owner surface))
         (compositor (and owner (cf-compositor-headless owner))))
    (when compositor
      (forget-surface compositor surface)))
  nil)

;;; ---------------------------------------------------------------------------
;;; The node a lock surface draws through
;;; ---------------------------------------------------------------------------

(defmethod on-new-lock-surface ((compositor headless-compositor) surface
                                (lock-surface srv:ext-session-lock-surface-v1))
  "Give a mapped lock surface an overlay node at the output's origin, and return it.

The overlay is the one place above every window, which is what a lock surface is
for; keeping it out of the tree also keeps it out of the focus stack and out of the
layer-shell arrangement.  Visibility is SHOW-LOCK-SURFACE's answer, because a lock
surface may map before its lock is in force."
  (let ((node (scene:scene-add-overlay-node (compositor-scene compositor)
                                            (scene:make-buffer-node surface)
                                            :x 0 :y 0)))
    (setf (surface-scene-node surface) node
          ;; A lock surface whose lock was refused, or is no longer in force, maps
          ;; without being shown: the protocol only displays a successful lock.
          (scene:node-visible-p node)
          (and (lock-surface-node-visible-p compositor lock-surface) t))
    (srv:log-message :debug "client ~D: surface ~D mapped as a lock surface"
                     (srv:client-id (srv:resource-client surface))
                     (srv:resource-id surface))
    node))

(defmethod shell-takes-keyboard-focus ((compositor headless-compositor)
                                       (shell srv:ext-session-lock-surface-v1))
  "Whether a lock surface may take the keyboard: yes once its lock is in force.

A lock surface that maps before the locked event is not shown, so it is not given
the keyboard either.  Returns true or NIL."
  (declare (ignore shell))
  (let ((lock (compositor-session-lock compositor)))
    (and (compositor-locked-p compositor)
         lock
         (srv:ext-session-lock-v1-locked-p lock)
         t)))
