;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; wl_compositor and wl_surface: the pending/current state machine that a shm
;;;; client needs (docs/architecture.md §3, docs/memory-and-rendering.md §3).
;;;;
;;;; wl_surface is a double buffer.  A client attaches a buffer, damages it, sets
;;;; regions and asks for frame callbacks; nothing becomes visible until commit,
;;;; and commit is where the previous contents stop being the compositor's to use:
;;;;
;;;;   attach(buf) ... commit   -> current-buffer := buf, the old one released
;;;;   damage(x,y,w,h)          -> accumulated, handed to the compositor on commit
;;;;   frame(callback)          -> fires after the frame containing this commit is
;;;;                               presented, never at commit time
;;;;
;;;; A callback committed together with a buffer must not fire before that buffer
;;;; is on screen, which is why committed callbacks wait for SURFACE-PRESENTED.
;;;;
;;;; Policy is not here.  What a compositor does about a commit is a generic
;;;; function with a do-nothing default, so `wayland.server` works without a
;;;; renderer and a compositor specialises only the hooks it needs.
;;;;
;;;; Regions (opaque, input) are snapshotted when the client sets them and made
;;;; current at commit.  Interpreting them is drawing policy, so this file only
;;;; stores them; a compositor reads SURFACE-OPAQUE-REGION and SURFACE-INPUT-REGION
;;;; itself.

(in-package #:wayland.server)

;;; ---------------------------------------------------------------------------
;;; The hooks a compositor specialises
;;; ---------------------------------------------------------------------------

(defgeneric surface-commit-noted (surface)
  (:documentation
   "SURFACE's commit has become current: settle protocol state that names it.

Called after the commit has been applied and before SURFACE-COMMITTED, so a
compositor that presents synchronously from its own hook still sees the settled
state.  This is where a request that associates an object with the next commit --
presentation feedback -- is bound to this one.  The default returns NIL.")
  (:method (surface)
    (declare (ignore surface))
    nil))

(defgeneric surface-viewport-commit (surface)
  (:documentation
   "Apply SURFACE's pending wp_viewport crop-and-scale state, if any.

Called from wl_surface.commit after the new buffer is current and before
SURFACE-COMMITTED, because the validation needs the buffer the commit just
installed and the compositor needs the geometry the commit just changed.  It may
signal a protocol error on the viewport.  The default returns NIL.")
  (:method (surface)
    (declare (ignore surface))
    nil))

(defgeneric surface-color-commit (surface)
  (:documentation
   "Apply SURFACE's pending wp_color_manager_v1 image description, if any.

Called from wl_surface.commit after the new buffer is current and before
SURFACE-COMMITTED, because a colour transformation at draw time reads the
committed description.  The default does nothing, which is correct for a surface
that never spoke the colour management protocol.  Returns NIL.")
  (:method (surface)
    (declare (ignore surface))
    nil))

(defgeneric surface-tearing-commit (surface)
  (:documentation
   "Apply SURFACE's pending wp_tearing_control_v1 presentation hint, if any.

Called from wl_surface.commit after the new buffer is current and before
SURFACE-COMMITTED, so a compositor presenting the commit reads the hint that
belongs to it.  The default returns NIL.")
  (:method (surface)
    (declare (ignore surface))
    nil))

(defgeneric surface-pointer-constraint-commit (surface)
  (:documentation
   "Apply SURFACE's pending pointer-constraint state and re-check its constraints.

Called from wl_surface.commit after the surface's input region is current and
before SURFACE-COMMITTED: a pending lock/confine region or cursor position hint
becomes current, and a constraint whose region now excludes the pointer
deactivates.  The default returns NIL.")
  (:method (surface)
    (declare (ignore surface))
    nil))

(defgeneric surface-sync-check-commit (surface)
  (:documentation
   "Check SURFACE's pending explicit-sync points against its commit.

Called from APPLY-SURFACE-COMMIT before the pending buffer becomes current, so
every wp_linux_drm_syncobj_surface_v1 protocol error is raised at the commit
that violates it and leaves the surface's previous state intact.  The default
does nothing, which is right for a surface with no syncobj object.  Returns NIL.")
  (:method (surface)
    (declare (ignore surface))
    nil))

(defgeneric surface-sync-commit (surface attached-p)
  (:documentation
   "Make SURFACE's pending explicit-sync points current at commit.

ATTACHED-P is true when this commit carried wl_surface.attach, including an
attach of NIL (an unmap).  A commit that attaches a buffer drops the previous
commit's points and moves the pending pair to current; a commit that attaches
nothing leaves the current points in place.  The default returns NIL.")
  (:method (surface attached-p)
    (declare (ignore surface attached-p))
    nil))

(defgeneric surface-sync-buffer-released (surface)
  (:documentation
   "SURFACE has finished using its current buffer.

Called when the compositor releases the surface's current buffer and when a
commit replaces the buffer, so an explicit sync release point is signalled at
the first moment the client may safely reuse the pixels.  The default does
nothing.  Returns NIL.")
  (:method (surface)
    (declare (ignore surface))
    nil))

(defgeneric surface-committed (surface damage)
  (:documentation
   "Called when SURFACE's pending state has become current.

DAMAGE is the list of (X Y WIDTH HEIGHT) rectangles the client reported, in
surface-local coordinates; it may be empty.  The list is a snapshot: the surface
has already cleared its pending damage, so a compositor that needs the rectangles
later keeps its own copy.

It is called after the shell role's SURFACE-SHELL-COMMITTED hook, so any configure
the commit implies is already queued.  The default does nothing and returns NIL: a
transport-only server has no output to damage.  A compositor specialises this to
mark its output dirty and schedule a frame.")
  (:method ((surface surface) damage)
    (declare (ignore surface damage))
    nil))

(defgeneric surface-damage-since-frame (surface)
  (:documentation
   "The damage SURFACE has reported since a frame last painted it.

Returns a list of (X Y WIDTH HEIGHT) rectangles in surface-local coordinates, or
NIL when no pixels are owed.  It is the content half of a frame's damage: the
geometry half is the difference between two draw lists, which only the compositor
can compute.

The protocol layer merely carries the value.  A compositor accumulates here --
every commit's damage adds to it -- and clears it once a frame has painted those
pixels, which is what makes a partial repaint possible without asking the client
again.  The default returns NIL: a transport-only server has no frames.")
  (:method ((surface surface))
    (declare (ignore surface))
    nil))

(defgeneric (setf surface-damage-since-frame) (damage surface)
  (:documentation
   "Record DAMAGE as the damage a frame still owes SURFACE.

DAMAGE is a list of (X Y WIDTH HEIGHT) rectangles in surface-local coordinates, or
NIL once those pixels have been painted.  The default ignores both arguments and
returns NIL; a compositor specialises this to store the value where
SURFACE-DAMAGE-SINCE-FRAME can read it back.")
  (:method (damage (surface surface))
    (declare (ignore damage surface))
    nil))

(defgeneric surface-presented-noted (surface)
  (:documentation
   "SURFACE's current contents have just been presented: answer protocol feedback.

This is the protocol half of presentation, called by SURFACE-PRESENTED after the
frame callbacks fire.  A compositor that specialises SURFACE-PRESENTED must call
this at its own presented moment, or a client asking for presentation feedback
waits forever.  The default returns NIL.")
  (:method (surface)
    (declare (ignore surface))
    nil))

(defgeneric surface-presented (surface)
  (:documentation
   "Called when the frame containing SURFACE's current contents has been presented.

The surface's committed frame callbacks may fire from now on.  The default fires
them immediately with the current time, which is right for a compositor that
renders synchronously: the pixels the client waits for are already on screen.  It
then calls SURFACE-PRESENTED-NOTED, which answers presentation feedback.  A
compositor that renders asynchronously specialises this to fire them from its
frame path, after the frame is actually presented; calling the next method there
keeps both the callbacks and the feedback answer.  The default returns the number
of callbacks that fired.")
  (:method ((surface surface))
    (prog1 (fire-frame-callbacks surface (frame-timestamp))
      (surface-presented-noted surface))))

;;; ---------------------------------------------------------------------------
;;; Shell role hooks
;;; ---------------------------------------------------------------------------
;;
;; A wl_surface draws; what it *is* -- a toplevel, a popup, a layer surface -- is
;; a role, and in this server the role is a separate protocol object linked from
;; SURFACE-SHELL-SURFACE.  Three hooks are all the commit path needs to offer:
;;
;;   CHECK-COMMIT  before the pending state becomes current: the role may refuse
;;                 the commit (xdg_surface: a buffer before the first ack).
;;   COMMITTED     after it: the role may produce events the commit implies
;;                 (xdg_surface: the initial configure).
;;   LOST          the surface died under the role, so the role must stop
;;                 pointing at it.
;;
;; The defaults do nothing, so a bare wl_surface commits without role checks, and a
;; role pays only for the hooks it defines.

(defgeneric surface-shell-check-commit (shell-surface surface)
  (:documentation
   "Called before SURFACE's pending state becomes current.

SHELL-SURFACE is the role object linked from the surface.  It may refuse the
commit by signalling a protocol error, and the default accepts every commit.  The
hook runs before anything becomes visible, so a refused commit leaves the
surface's previous state intact.  Returns NIL.")
  (:method (shell-surface surface)
    (declare (ignore shell-surface surface))
    nil))

(defgeneric surface-shell-committed (shell-surface surface damage)
  (:documentation
   "Called after SURFACE's pending state has become current.

SHELL-SURFACE is the role object linked from the surface, and DAMAGE is the list
of (X Y WIDTH HEIGHT) rectangles the commit carried, in surface-local
coordinates.  The hook runs before SURFACE-COMMITTED, so a configure that this
commit implies is queued before the render that might satisfy it.  The default
returns NIL.")
  (:method (shell-surface surface damage)
    (declare (ignore shell-surface surface damage))
    nil))

(defgeneric surface-shell-lost (shell-surface surface)
  (:documentation
   "Called when SURFACE is destroyed while SHELL-SURFACE still describes it.

SURFACE's link to the role has already been cleared, so the role must drop its own
pointer to the surface: a later request that writes to the destroyed id would
otherwise reach a dead resource.  The default returns NIL.")
  (:method (shell-surface surface)
    (declare (ignore shell-surface surface))
    nil))

(defgeneric surface-destroyed (surface)
  (:documentation
   "Called when SURFACE is about to be destroyed.

The generic hook for objects that refer to a surface without being its role; an
idle inhibitor is one.  It runs after SURFACE-SHELL-LOST and before the buffers are
released, so a method may still read the surface.  Every such object must stop
pointing at SURFACE: its own id may outlive the surface, but no request on it may
reach the destroyed resource.  The default returns NIL.")
  (:method (surface)
    (declare (ignore surface))
    nil))

(defun frame-timestamp ()
  "The current time in milliseconds, wrapped to 32 bits.

That is the unit and range wl_callback.done carries, so the value needs no
conversion at the protocol boundary."
  (logand (round (* 1000 (monotonic-now))) #xFFFFFFFF))

;;; ---------------------------------------------------------------------------
;;; Frame callbacks
;;; ---------------------------------------------------------------------------

(defun fire-frame-callbacks (surface &optional (timestamp (frame-timestamp)))
  "Send wl_callback.done to every committed callback of SURFACE, then destroy it.

SURFACE is the surface whose committed callbacks are waiting for presentation.
TIMESTAMP is the time in milliseconds reported to the client, truncated to 32
bits, and defaults to (FRAME-TIMESTAMP): one reading shared by every callback in
the call, so callbacks of one frame report the same instant.

Each callback is one-shot: the client chose its id, so destroying it sends
wl_display.delete_id and the id becomes reusable.  Returns the number of
callbacks that were waiting."
  (let ((callbacks (prog1 (surface-committed-callbacks surface)
                     (setf (surface-committed-callbacks surface) nil))))
    (log-message :debug "surface ~D: firing ~D frame callback~:P"
                 (resource-id surface) (length callbacks))
    (dolist (callback callbacks)
      (unless (resource-destroyed-p callback)
        (wl-callback.done callback timestamp)
        (destroy-resource callback)))
    (length callbacks)))

;;; ---------------------------------------------------------------------------
;;; Buffer lifetime
;;; ---------------------------------------------------------------------------
;;
;; A buffer's lifetime is the same question for every kind of wl_buffer: once
;; attached, the compositor owns it until it says otherwise, and the client may not
;; write into it until it hears wl_buffer.release.  What "saying otherwise" costs is
;; the buffer's business -- shared memory just flips a flag, a dma-buf may have to
;; wait for a GPU -- so the surface code asks a generic and each kind answers.

(defgeneric claim-buffer (buffer)
  (:documentation
   "Take ownership of BUFFER when a surface attaches it.

BUFFER is the wl_buffer an attach carried.  From this call until RELEASE-BUFFER the
compositor owns the pixels and the client may not write into them; claiming at
attach rather than at commit is what keeps a client from overwriting pixels the
compositor is still drawing.  The default does nothing and returns NIL, so a
buffer kind with nothing to record costs nothing.")
  (:method (buffer)
    (declare (ignore buffer))
    nil))

(defgeneric release-buffer (buffer)
  (:documentation
   "Give BUFFER back, so the client may reuse its pixels.

BUFFER is the wl_buffer that was attached, and the compositor is done with it once
this returns.  Each attach is released at most once: a second release would tell
the client it may write while the compositor is still reading.  The default does
nothing and returns NIL; a buffer kind specialises this to send wl_buffer.release.")
  (:method (buffer)
    (declare (ignore buffer))
    nil))

(defgeneric retain-buffer (buffer)
  (:documentation
   "Keep BUFFER's pixels readable while a surface shows them, and return BUFFER.

A surface's current buffer outlives the client's wl_buffer resource: the client may
destroy it as soon as the compositor has released it and still expect the picture to
stay on screen, which is exactly what swaylock does.  Retaining is what keeps the
pixels mapped and any renderer's copy alive past that request; UNRETAIN-BUFFER is
called when the surface replaces the buffer or dies.  The default does nothing, for a
buffer kind whose lifetime is its own.")
  (:method (buffer)
    buffer))

(defgeneric unretain-buffer (buffer)
  (:documentation
   "Stop retaining BUFFER, finishing its destruction if the client is done with it.

Called when a surface no longer shows BUFFER, either because another buffer replaced
it or because the surface died.  The default does nothing; a kind that counts retains
finishes the destroy here when the last one goes and the wl_buffer resource is
already gone.  Returns BUFFER.")
  (:method (buffer)
    buffer))

(defgeneric buffer-usable-p (buffer)
  (:documentation
   "Whether BUFFER's pixels may still be read by a compositor.

A wl_buffer resource the client destroyed is not usable, unless a surface retains it;
a buffer that failed to import is not usable either.  The default answers for a plain
resource: usable until it is destroyed.  Returns a boolean.")
  (:method (buffer)
    (not (resource-destroyed-p buffer))))

(defmethod claim-buffer ((buffer shm-buffer))
  (claim-shm-buffer buffer))

(defmethod release-buffer ((buffer shm-buffer))
  (release-shm-buffer buffer))

;; These three specialise the generics defined above, so they live here rather than in
;; SHM.LISP, which loads first: a method that arrives before its generic makes the
;; generic a redefinition when this file is loaded.

(defmethod retain-buffer ((buffer shm-buffer))
  (retain-shm-buffer buffer))

(defmethod unretain-buffer ((buffer shm-buffer))
  (unretain-shm-buffer buffer))

(defmethod buffer-usable-p ((buffer shm-buffer))
  (shm-buffer-usable-p buffer))

(defun release-surface-buffer (surface)
  "Release SURFACE's current buffer, so the client may reuse its pixels.

Called once the compositor has drawn the surface, or has given up on drawing it.  A
surface with no current buffer -- never attached, or already destroyed -- is a
no-op, and then the return value is NIL; otherwise it is whatever RELEASE-BUFFER
returned."
  (let ((buffer (surface-current-buffer surface)))
    (when buffer
      (surface-sync-buffer-released surface)
      (release-buffer buffer))))

(defmethod wl-surface.set-buffer-transform ((surface surface) transform)
  "Accept the transform a version 2 client may set, and store it for the renderer.

TRANSFORM is a wl_output.transform value, 0 through 7, where 0 means upright.  This
layer only checks and stores it: turning the buffer is drawing, which belongs to
the compositor's renderer, and that code reads SURFACE-BUFFER-TRANSFORM back at
frame time.  A value outside the enum is a protocol error, because nothing
downstream could interpret it.  Returns SURFACE."
  (when (or (minusp transform) (> transform 7))
    (protocol-error (resource-client surface) (resource-id surface)
                    +wl-surface-error-invalid-transform+
                    "transform ~D is not a wl_output.transform value" transform))
  (setf (surface-buffer-transform surface) transform)
  (when (plusp transform)
    (log-message :debug "client ~D: surface ~D buffer transform ~D"
                 (client-id (resource-client surface)) (resource-id surface)
                 transform))
  surface)

(defmethod wl-surface.set-buffer-scale ((surface surface) scale)
  "Accept a positive buffer scale, and store it for the renderer.

SCALE is the number of buffer pixels per surface coordinate; zero or a negative
value is a protocol error, since the layout size divides by it.  The surface's
layout size is its buffer divided by SCALE, so hit testing, configure sizes and
grabs all follow a client that drew at a higher density, and the renderer divides
it out at draw time.  A compositor that advertised scale 2 and ignored this request
would show the client's window at half the size the client expected.  Returns
SURFACE."
  (unless (plusp scale)
    (protocol-error (resource-client surface) (resource-id surface)
                    +wl-surface-error-invalid-scale+
                    "buffer scale ~D is not positive" scale))
  (setf (surface-buffer-scale surface) scale)
  (unless (= scale 1)
    (log-message :debug "client ~D: surface ~D buffer scale ~D"
                 (client-id (resource-client surface)) (resource-id surface) scale))
  surface)

(defun destroy-surface (surface)
  "Finish SURFACE: tell its role, release its current buffer, destroy its callbacks.

A callback that will never fire is destroyed rather than leaked: the client's id
comes back, and the client's event loop stops waiting for it.  A shell role that
describes this surface is told it has lost it, so that no later request can write
to an id that no longer exists.  The role is dropped first, so the hooks cannot see
half-cleared state, and objects that merely refer to the surface -- an idle
inhibitor -- are told through SURFACE-DESTROYED next.  Only the current buffer is
released; a buffer attached but never committed is dropped without a release.
Returns NIL."
  (let ((shell (surface-shell-surface surface)))
    (when shell
      (setf (surface-shell-surface surface) nil)
      (surface-shell-lost shell surface)))
  (surface-destroyed surface)
  (let ((buffer (surface-current-buffer surface)))
    (when buffer
      (unretain-buffer buffer)))
  (release-surface-buffer surface)
  (dolist (callback (append (surface-committed-callbacks surface)
                            (surface-pending-frame-callbacks surface)))
    (unless (resource-destroyed-p callback)
      (destroy-resource callback)))
  (setf (surface-committed-callbacks surface) nil
        (surface-pending-frame-callbacks surface) nil
        (surface-current-buffer surface) nil
        (surface-pending-buffer surface) nil
        (surface-mapped-p surface) nil))

;;; ---------------------------------------------------------------------------
;;; wl_compositor
;;; ---------------------------------------------------------------------------

(defmethod wl-compositor.create-surface ((compositor compositor))
  (let ((surface (allocate-resource (resource-client compositor)
                                    (resolve-interface "wl_surface")
                                    :version (resource-version compositor)
                                    :class (compositor-surface-class compositor)
                                    :destroy-function #'destroy-surface)))
    (setf (surface-owner surface) compositor)
    (log-message :debug "client ~D: surface ~D created as ~A"
                 (client-id (resource-client compositor))
                 (resource-id surface)
                 (class-name (class-of surface)))
    surface))

;; wl_compositor.create_region is implemented in REGION.LISP.  This file only ever
;; stores a snapshot of a region, taken when the client names it in a request,
;; because the client may destroy the wl_region immediately afterwards.

;;; ---------------------------------------------------------------------------
;;; wl_surface
;;; ---------------------------------------------------------------------------

(defmethod wl-surface.attach ((surface surface) buffer x y)
  ;; Attaching transfers the pixels to the compositor until they are presented
  ;; and released; an attach of NIL is an unmap and claims nothing, so the
  ;; current buffer stays in place until the commit.
  (when buffer
    (claim-buffer buffer))
  ;; A buffer attached and then replaced before any commit never reached the
  ;; screen, so it is released now rather than dropped: a client that attached it
  ;; is waiting to write into it again.  A synchronized sub-surface can commit
  ;; several times before its parent does, which is exactly when this happens.
  (let ((superseded (and (surface-pending-attach-p surface)
                         (surface-pending-buffer surface))))
    (when (and superseded (not (eq superseded buffer)))
      (release-buffer superseded)))
  (setf (surface-pending-attach-p surface) t
        (surface-pending-buffer surface) buffer
        (surface-pending-x surface) (or x 0)
        (surface-pending-y surface) (or y 0))
  surface)

(defmethod wl-surface.damage ((surface surface) x y width height)
  "Add one damage rectangle to SURFACE's pending damage.

X, Y, WIDTH and HEIGHT are surface-local coordinates, with NIL read as zero.  The
rectangle accumulates until a commit hands the whole list to the compositor.
Nothing is clipped here: only the renderer knows the buffer's bounds.  Returns
SURFACE."
  (push (list (or x 0) (or y 0) (or width 0) (or height 0))
        (surface-pending-damage surface))
  surface)

(defmethod wl-surface.damage-buffer ((surface surface) x y width height)
  "Add one damage rectangle in the buffer's own pixels to SURFACE's pending damage.

X, Y, WIDTH and HEIGHT are buffer coordinates: unaffected by the buffer scale and the
buffer transform, which is why a client that draws with a library that knows neither
can still say what it repainted.  The rectangle is kept apart from the surface-local
damage until the commit, because the transform and scale may change in between; the
compositor converts it then, when those are current.  A rectangle with no area is
ignored, which is what the protocol's silence about it amounts to.  Returns SURFACE."
  (when (and (plusp width) (plusp height))
    (push (list x y width height) (surface-pending-buffer-damage surface)))
  surface)

(defmethod wl-surface.frame ((surface surface))
  "Create the wl_callback the client asked for and queue it for this commit.

The callback stays pending until the commit moves it to the committed set, and it
fires only when the frame containing that commit is presented.  Returns the new
callback resource."
  (let ((callback (allocate-resource (resource-client surface)
                                     (resolve-interface "wl_callback")
                                     :version 1
                                     :class 'callback)))
    (setf (surface-pending-frame-callbacks surface)
          (append (surface-pending-frame-callbacks surface)
                  (list callback)))
    callback))

(defmethod wl-surface.set-opaque-region ((surface surface) region)
  "Store the opaque region as pending, snapping it at request time.

REGION is the wl_region the request named, or NIL to clear the region.  The
rectangles are taken now, not at commit time, because the client is free to
destroy the wl_region as soon as this request has been sent -- which is exactly
what weston's own clients do.  Snapshotting later would read a region whose
rectangles are already gone (found by weston-eventdemo, which sets an input region
covering its window and destroys it immediately).  Returns SURFACE."
  (setf (surface-pending-opaque-region surface)
        (and region (region-rectangles region))
        (surface-pending-opaque-region-p surface) t)
  surface)

(defmethod wl-surface.set-input-region ((surface surface) region)
  "Store the input region as pending, snapshotted at request time.

REGION is the wl_region the request named, or NIL to clear the region, and the
rectangles are taken now for the same reason the opaque region's are: the client
may destroy the wl_region right after sending this request.

The stored value has three states, and they are not two: NIL is \"no region was
set\", so the whole surface takes input; :EMPTY is an empty wl_region, so none of
it does, which is how a client makes a window click-through; and a list is exactly
those rectangles.  Returns SURFACE."
  (setf (surface-pending-input-region surface)
        (if region (or (region-rectangles region) :empty) nil)
        (surface-pending-input-region-p surface) t)
  surface)

(defgeneric surface-commit-cached-p (surface)
  (:documentation
   "Whether SURFACE's commit caches its state instead of applying it.

True only for a sub-surface that behaves as synchronized, which is the protocol's
rule for a surface that is in synchronized mode or whose parent is.  The commit
then waits for the parent's commit, where the state is applied.  The default is NIL,
so every surface of a server without wl_subcompositor commits straight through.")
  (:method (surface)
    (declare (ignore surface))
    nil))

(defgeneric surface-commit-cached (surface)
  (:documentation
   "Note that SURFACE's commit is waiting for its parent's commit; returns SURFACE.

Called only when SURFACE-COMMIT-CACHED-P is true.  The pending state is already the
surface's own, so caching is a note rather than a copy: nothing is cleared and
nothing is applied.  The default returns SURFACE.")
  (:method (surface)
    surface))

(defgeneric surface-subsurface-lost (surface)
  (:documentation
   "SURFACE is no longer a sub-surface, because its wl_subsurface or its parent died.

The association is gone immediately, as the protocol says a destroy is.  A
compositor forgets the node it placed for SURFACE here; the default returns NIL.")
  (:method (surface)
    (declare (ignore surface))
    nil))

(defun apply-surface-commit (surface)
  "Make SURFACE's pending state current, release what it replaced, and hand damage on.

The order matters.  The new buffer becomes current first, so the release of the old
one cannot be mistaken for the release of the new one.  Then the frame callbacks
move to the committed set, because a callback committed *with* a buffer must not
fire before that buffer was presented.  The damage goes to the shell role's hook
and then to SURFACE-COMMITTED as a list of (X Y WIDTH HEIGHT) rectangles in
surface-local coordinates.  A sub-surface's own cached state is applied before the
compositor is told, so a hook that reads the tree sees the whole commit.  Returns
SURFACE."
  (let ((attached-p (surface-pending-attach-p surface))
        (damage (nreverse (surface-pending-damage surface)))
        (shell (surface-shell-surface surface)))
    ;; The role gets its veto before anything becomes visible: an xdg_surface
    ;; refuses a buffer attached before its first configure was acked.  Explicit
    ;; sync validates its points here too, before a bad commit changes anything.
    (when shell
      (surface-shell-check-commit shell surface))
    (surface-sync-check-commit surface)
    (when attached-p
      (let ((old (surface-current-buffer surface))
            (new (surface-pending-buffer surface)))
        (setf (surface-current-buffer surface) new
              (surface-current-x surface) (surface-pending-x surface)
              (surface-current-y surface) (surface-pending-y surface)
              (surface-mapped-p surface) (and new t)
              (surface-pending-attach-p surface) nil
              (surface-pending-buffer surface) nil)
        ;; The new buffer becomes the compositor's to read until it is replaced,
        ;; even if the client destroys the resource meanwhile.
        (when (and new (not (eq old new)))
          (retain-buffer new))
        ;; A buffer replaced without ever being presented (two commits in one
        ;; batch) is released here, or the client would wait for it forever.  A
        ;; buffer that *was* presented has been released already and this is a
        ;; no-op.
        (when (and old (not (eq old new)))
          (surface-sync-buffer-released surface)
          (unretain-buffer old)
          (release-buffer old))
        (surface-sync-commit surface t)))
    (unless attached-p
      (surface-sync-commit surface nil))
    (setf (surface-pending-damage surface) nil)
    ;; The buffer-coordinate damage becomes current here, alongside the state that
    ;; says how to read it.  The compositor converts it after this returns.
    (when (surface-pending-buffer-damage surface)
      (setf (surface-buffer-damage surface)
            (nreverse (surface-pending-buffer-damage surface))
            (surface-pending-buffer-damage surface) nil))
    ;; Regions were copied when they were set (the client may have destroyed the
    ;; wl_region since), so committing only moves the pending copy to current.
    (when (surface-pending-opaque-region-p surface)
      (setf (surface-opaque-region surface) (surface-pending-opaque-region surface)
            (surface-pending-opaque-region-p surface) nil
            (surface-pending-opaque-region surface) nil))
    (when (surface-pending-input-region-p surface)
      (setf (surface-input-region surface) (surface-pending-input-region surface)
            (surface-pending-input-region-p surface) nil
            (surface-pending-input-region surface) nil))
    (setf (surface-committed-callbacks surface)
          (append (surface-committed-callbacks surface)
                  (surface-pending-frame-callbacks surface)))
    (setf (surface-pending-frame-callbacks surface) nil)
    (setf (surface-committed-p surface) t)
    (log-message :debug "client ~D: surface ~D committed (mapped ~S, damage ~D)"
                 (client-id (resource-client surface))
                 (resource-id surface)
                 (surface-mapped-p surface)
                 (length damage))
    ;; The role's turn, before the compositor's: a configure has to be queued
    ;; before the render that might satisfy it.
    (when shell
      (surface-shell-committed shell surface damage))
    (surface-viewport-commit surface)
    (surface-color-commit surface)
    (surface-tearing-commit surface)
    (surface-pointer-constraint-commit surface)
    ;; Text-input version 2 applies a committed cursor rectangle on the focused
    ;; surface's next commit, so the input-method popup and the text it belongs
    ;; to are placed against the same frame.
    (text-input-surface-committed surface)
    (surface-commit-noted surface)
    ;; Nested sub-surfaces are part of the same commit: a grandchild that was
    ;; cached because its parent is synchronized becomes current here too.
    (surface-subsurfaces-commit surface)
    (surface-committed surface damage)
    surface))

(defgeneric surface-subsurfaces-commit (surface)
  (:documentation
   "Apply SURFACE's pending sub-surface placement and its cached sub-surface state.

Called from APPLY-SURFACE-COMMIT, before SURFACE-COMMITTED.  The protocol
double-buffers a sub-surface's position and stacking on the parent, so the pending
lists become current here; a sub-surface whose commit was cached because it is
effectively synchronized is then applied, recursively.  The default does nothing:
a server with no sub-surfaces has nothing to apply.")
  (:method (surface)
    (declare (ignore surface))
    nil))

(defmethod wl-surface.commit ((surface surface))
  "Commit SURFACE: apply its state, or cache it for its parent if it is synchronized.

A sub-surface that behaves as synchronized does not apply anything at its own
commit: the protocol makes the parent's commit the moment its state becomes
visible, which is what lets a client draw in step with a window.  Every other
surface applies its pending state at once.  Returns SURFACE."
  (if (surface-commit-cached-p surface)
      (surface-commit-cached surface)
      (apply-surface-commit surface)))

(defmethod wl-surface.destroy ((surface surface))
  (destroy-resource surface))
