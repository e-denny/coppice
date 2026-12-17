;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; linux-drm-syncobj-v1 on the server side: wp_linux_drm_syncobj_manager_v1,
;;;; wp_linux_drm_syncobj_timeline_v1 and wp_linux_drm_syncobj_surface_v1.
;;;;
;;;; Explicit synchronization replaces the implicit fences a GPU driver keeps
;;;; inside an imported dma-buf with two timeline points per commit: an acquire
;;;; point the compositor waits on before sampling the buffer, and a release
;;;; point it signals when it is done with it.  This file owns the protocol's
;;;; state machine and the timeline reference counts; the DRM calls themselves
;;;; sit behind four generic functions so a recording backend can answer them
;;;; without a card and the framework can bind them to libdrm.
;;;;
;;;; The points are double-buffered with the surface's other state and checked
;;;; against the commit that carries them.  A surface object only exists while
;;;; the client keeps it alive; its timeline handles outlive both the timeline
;;;; object and the surface object because the protocol says destroying a
;;;; timeline does not unset points that were set before the last commit.

(in-package #:wayland.server)

(defconstant +drm-syncobj-version+ 1
  "The only wp_linux_drm_syncobj_manager_v1 version there has been.")

(defparameter +syncobj-wait-timeout-ms+ 1000
  "How long a frame waits on a client's acquire point before going on.

The protocol lets the compositor wait until the client's rendering is done; a
client that never signals must not wedge the session for ever, so the wait is
bounded by the same second a page flip allows and the refusal is logged once.")

;;; ---------------------------------------------------------------------------
;;; The backend contract
;;; ---------------------------------------------------------------------------

(defgeneric syncobj-import-timeline (backend descriptor)
  (:documentation
   "Import DESCRIPTOR as a timeline syncobj on BACKEND; return an opaque handle.

The descriptor is the client's DRM syncobj fd, still open when this is called.
NIL or an error means the timeline could not be imported, which the protocol's
import_timeline request turns into invalid_timeline.  The handle is opaque to
this file: only the matching backend methods interpret it."))

(defgeneric syncobj-destroy-timeline (backend handle)
  (:documentation
   "Drop BACKEND's handle for a timeline syncobj once no point references it."))

(defgeneric syncobj-wait-timeline (backend handle point &key timeout-ms)
  (:documentation
   "Wait until timeline HANDLE reaches POINT, at most TIMEOUT-MS milliseconds.

Returns true when the point is signalled, NIL when the wait timed out.  A
backend that cannot wait on the handle (the card was closed by a VT switch) may
answer true rather than block the session on a fence that no longer exists."))

(defgeneric syncobj-signal-timeline (backend handle point)
  (:documentation
   "Signal POINT on timeline HANDLE; return true when the kernel took it."))

(defgeneric syncobj-timeline-handles-identical-p (backend handle-a handle-b)
  (:documentation
   "True when HANDLE-A and HANDLE-B name the same timeline syncobj on BACKEND.

Used for the conflicting_points check: acquire and release points on one
timeline must be ordered.  The default compares handles with EQL, which is right
for a backend returning a Lisp object per timeline; a DRM backend compares the
imported kernel handles, so one timeline imported twice through two descriptors
may not compare identical.")
  (:method (backend handle-a handle-b)
    (declare (ignore backend))
    (eql handle-a handle-b)))

(defgeneric syncobj-buffer-supported-p (buffer)
  (:documentation
   "True when BUFFER can take explicit synchronization.

The protocol guarantees it for buffers created by any version of linux-dmabuf;
shared memory has no DRM fence to name, so the framework marks those buffers
unsupported and a commit carrying one is the protocol's unsupported_buffer.
The default is NIL.")
  (:method (buffer)
    (declare (ignore buffer))
    nil))

;;; ---------------------------------------------------------------------------
;;; Timeline handles and their reference counts
;;; ---------------------------------------------------------------------------

(defstruct (syncobj-point (:constructor %make-syncobj-point (timeline point)))
  "One committed or pending timeline point: TIMELINE and a 64-bit POINT value.

WAITED-P records that the acquire point has been waited on, so a surface drawn
again while the same commit is current does not wait twice.  SIGNALED-P does the
same for the release point.  The two *-LOGGED-P slots keep a timeout or refusal
to one line rather than one per frame."
  timeline
  point
  (waited-p nil)
  (wait-logged-p nil)
  (signaled-p nil)
  (signal-logged-p nil))

(defstruct (syncobj-timeline (:constructor %make-syncobj-timeline (backend handle)))
  "A backend timeline handle with the number of points that still need it.

The protocol resource owns one reference and every surface point that names the
timeline owns one more, so destroying the resource while a surface still holds a
committed point leaves the handle alive until that point is replaced or the
surface dies."
  backend
  handle
  (references 1 :type fixnum))

(defun retain-syncobj-timeline (timeline)
  "Add one reference to TIMELINE and return it."
  (incf (syncobj-timeline-references timeline))
  timeline)

(defun release-syncobj-timeline (timeline)
  "Drop one reference to TIMELINE, destroying its handle when the last goes.

Errors from a backend whose device has already gone are ignored: a VT switch
closes the DRM descriptor and the kernel frees every handle on it, so there is
nothing left to destroy and no client to tell.  Returns NIL."
  (when timeline
    (let ((remaining (decf (syncobj-timeline-references timeline))))
      (when (<= remaining 0)
        (let ((handle (syncobj-timeline-handle timeline))
              (backend (syncobj-timeline-backend timeline)))
          (setf (syncobj-timeline-handle timeline) nil)
          (when (and handle backend)
            (ignore-errors (syncobj-destroy-timeline backend handle)))))))
  nil)

(defun make-syncobj-point (timeline point)
  "Make a POINT on TIMELINE and take the timeline reference it owns."
  (retain-syncobj-timeline timeline)
  (%make-syncobj-point timeline point))

(defun free-syncobj-point (point)
  "Release POINT's timeline reference; NIL is a no-op."
  (when point
    (release-syncobj-timeline (syncobj-point-timeline point)))
  nil)

(defun syncobj-timelines-identical-p (a b)
  "True when timeline A and timeline B name the same underlying syncobj."
  (and a b
       (eq (syncobj-timeline-backend a) (syncobj-timeline-backend b))
       (syncobj-timeline-handles-identical-p
        (syncobj-timeline-backend a)
        (syncobj-timeline-handle a)
        (syncobj-timeline-handle b))))

;;; ---------------------------------------------------------------------------
;;; The global
;;; ---------------------------------------------------------------------------

(defun add-syncobj-manager-global (display backend &key (version +drm-syncobj-version+))
  "Register wp_linux_drm_syncobj_manager_v1 on DISPLAY for BACKEND and return it.

BACKEND is the object implementing the SYNC-DRM generic functions; NIL means
this session cannot import a DRM timeline and the global is not registered at
all, because a global is a promise.  The global carries no initial events."
  (when backend
    (add-global display
                :interface "wp_linux_drm_syncobj_manager_v1"
                :version version
                :resource-class 'wp-linux-drm-syncobj-manager-v1
                :bind (lambda (resource)
                        (setf (wp-linux-drm-syncobj-manager-v1-backend resource) backend)
                        resource))))

;;; ---------------------------------------------------------------------------
;;; The manager
;;; ---------------------------------------------------------------------------

(defmethod wp-linux-drm-syncobj-manager-v1.destroy
    ((manager wp-linux-drm-syncobj-manager-v1))
  "Destroy MANAGER; its timelines and surface objects stay alive, as the spec says."
  (destroy-resource manager))

(defmethod wp-linux-drm-syncobj-manager-v1.import-timeline
    ((manager wp-linux-drm-syncobj-manager-v1) descriptor)
  "Import DESCRIPTOR as a timeline syncobj and return the new timeline object.

The descriptor is owned by this server once received: it is closed on every
path, success or failure.  A backend that cannot import it -- a bad fd, a card
without timeline syncobjs -- is invalid_timeline on MANAGER, as the protocol
says.  Returns the timeline resource."
  (let ((client (resource-client manager))
        (backend (wp-linux-drm-syncobj-manager-v1-backend manager))
        (handle nil)
        (failure nil))
    (handler-case
        (setf handle (syncobj-import-timeline backend descriptor))
      (error (condition)
        (setf failure condition)))
    (close-fd descriptor)
    (when (or (null handle) failure)
      (protocol-error client (resource-id manager)
                      +wp-linux-drm-syncobj-manager-v1-error-invalid-timeline+
                      "the timeline descriptor could not be imported: ~A"
                      (or failure "the backend answered no handle")))
    (let ((object (allocate-resource
                   client
                   (resolve-interface "wp_linux_drm_syncobj_timeline_v1")
                   :version (resource-version manager)
                   :class 'wp-linux-drm-syncobj-timeline-v1
                   :destroy-function #'destroy-syncobj-timeline-object)))
      (setf (wp-linux-drm-syncobj-timeline-v1-timeline object)
            (%make-syncobj-timeline backend handle))
      (log-message :debug "client ~D: syncobj timeline ~D imported"
                   (client-id client) (resource-id object))
      object)))

(defmethod wp-linux-drm-syncobj-manager-v1.get-surface
    ((manager wp-linux-drm-syncobj-manager-v1) surface)
  "Create the explicit-sync object for SURFACE and return it.

SURFACE must be a wl_surface from MANAGER's connection, and a surface may have
at most one live object at a time -- a second request is the protocol's
surface_exists error.  The object starts with no pending points."
  (let ((client (resource-client manager)))
    (unless (and (typep surface 'surface)
                 (eq client (resource-client surface)))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "get_surface needs a wl_surface from this connection"))
    (let ((existing (surface-syncobj-surface surface)))
      (when (and existing (not (resource-destroyed-p existing)))
        (protocol-error client (resource-id manager)
                        +wp-linux-drm-syncobj-manager-v1-error-surface-exists+
                        "wl_surface ~D already has syncobj object ~D"
                        (resource-id surface) (resource-id existing))))
    (let ((object (allocate-resource
                   client
                   (resolve-interface "wp_linux_drm_syncobj_surface_v1")
                   :version (resource-version manager)
                   :class 'wp-linux-drm-syncobj-surface-v1
                   :destroy-function #'destroy-syncobj-surface-object)))
      (setf (wp-linux-drm-syncobj-surface-v1-surface object) surface
            (surface-syncobj-surface surface) object)
      (log-message :debug "client ~D: syncobj surface ~D for wl_surface ~D"
                   (client-id client) (resource-id object) (resource-id surface))
      object)))

;;; ---------------------------------------------------------------------------
;;; The timeline and surface objects
;;; ---------------------------------------------------------------------------

(defmethod wp-linux-drm-syncobj-timeline-v1.destroy
    ((object wp-linux-drm-syncobj-timeline-v1))
  "Destroy OBJECT; points already set on surfaces keep their reference to the timeline."
  (destroy-resource object))

(defun destroy-syncobj-timeline-object (object)
  "OBJECT's id is gone: release the timeline reference the resource owned."
  (let ((timeline (wp-linux-drm-syncobj-timeline-v1-timeline object)))
    (setf (wp-linux-drm-syncobj-timeline-v1-timeline object) nil)
    (release-syncobj-timeline timeline))
  nil)

(defmethod wp-linux-drm-syncobj-surface-v1.destroy
    ((object wp-linux-drm-syncobj-surface-v1))
  "Destroy OBJECT; pending points may be discarded, committed ones are not affected."
  (destroy-resource object))

(defun destroy-syncobj-surface-object (object)
  "OBJECT's id is gone: unlink it and discard only its pending points."
  (let ((surface (wp-linux-drm-syncobj-surface-v1-surface object)))
    (when surface
      (when (eq object (surface-syncobj-surface surface))
        (setf (surface-syncobj-surface surface) nil))
      ;; The spec makes points set since the last commit discardable; points
      ;; belonging to the last commit stay with the surface until it commits
      ;; again or releases the buffer.
      (unless (resource-destroyed-p surface)
        (free-syncobj-point (surface-pending-sync-acquire surface))
        (free-syncobj-point (surface-pending-sync-release surface))
        (setf (surface-pending-sync-acquire surface) nil
              (surface-pending-sync-release surface) nil))
      (setf (wp-linux-drm-syncobj-surface-v1-surface object) nil)))
  nil)

(defun syncobj-surface-active-p (object)
  "True when OBJECT still points at a live wl_surface."
  (let ((surface (wp-linux-drm-syncobj-surface-v1-surface object)))
    (and surface (not (resource-destroyed-p surface)))))

(defun require-syncobj-timeline (object timeline)
  "Return TIMELINE's handle wrapper, or signal invalid_object on OBJECT.

TIMELINE must be a live wp_linux_drm_syncobj_timeline_v1 from OBJECT's client;
a foreign or wrong-typed object is not something the protocol can mean."
  (let ((client (resource-client object)))
    (unless (and (typep timeline 'wp-linux-drm-syncobj-timeline-v1)
                 (eq client (resource-client timeline))
                 (not (resource-destroyed-p timeline))
                 (wp-linux-drm-syncobj-timeline-v1-timeline timeline))
      (protocol-error client (resource-id object) +error-invalid-object+
                      "set_*_point needs a live syncobj timeline from this connection"))
    (wp-linux-drm-syncobj-timeline-v1-timeline timeline)))

(defun combine-point (hi lo)
  "The unsigned 64-bit point value made from its two 32-bit halves."
  (logior (ash (logand hi #xFFFFFFFF) 32)
          (logand lo #xFFFFFFFF)))

(defun set-sync-point (object timeline hi lo slot)
  "Validate and store a pending point on OBJECT's surface.

SLOT is :ACQUIRE or :RELEASE and chooses which pending slot is replaced; an
existing pending point is released, since the protocol says a later request in
the same commit cycle replaces the earlier one.  Returns NIL."
  (let ((client (resource-client object)))
    (unless (syncobj-surface-active-p object)
      (protocol-error client (resource-id object)
                      +wp-linux-drm-syncobj-surface-v1-error-no-surface+
                      "set_~(~A~)_point after the associated wl_surface was destroyed"
                      slot))
    (let ((surface (wp-linux-drm-syncobj-surface-v1-surface object))
          (timeline-handle (require-syncobj-timeline object timeline))
          (point nil))
      (setf point (make-syncobj-point timeline-handle (combine-point hi lo)))
      (ecase slot
        (:acquire
         (free-syncobj-point (surface-pending-sync-acquire surface))
         (setf (surface-pending-sync-acquire surface) point))
        (:release
         (free-syncobj-point (surface-pending-sync-release surface))
         (setf (surface-pending-sync-release surface) point)))))
  nil)

(defmethod wp-linux-drm-syncobj-surface-v1.set-acquire-point
    ((object wp-linux-drm-syncobj-surface-v1) timeline point-hi point-lo)
  "Set OBJECT's pending acquire timeline point from POINT-HI and POINT-LO."
  (set-sync-point object timeline point-hi point-lo :acquire))

(defmethod wp-linux-drm-syncobj-surface-v1.set-release-point
    ((object wp-linux-drm-syncobj-surface-v1) timeline point-hi point-lo)
  "Set OBJECT's pending release timeline point from POINT-HI and POINT-LO."
  (set-sync-point object timeline point-hi point-lo :release))

;;; ---------------------------------------------------------------------------
;;; Applying points at commit and using them for rendering
;;; ---------------------------------------------------------------------------

(defun reject-commit (surface code control &rest arguments)
  "Signal an explicit-sync commit error on SURFACE's syncobj object."
  (let ((object (surface-syncobj-surface surface)))
    (apply #'protocol-error (resource-client surface) (resource-id object)
           code control arguments)))

(defmethod surface-sync-check-commit ((surface surface))
  "Validate SURFACE's pending explicit-sync points against this commit.

The protocol's errors are checked in the order the XML lists them: a non-null
buffer that cannot take explicit sync is unsupported_buffer; an attach-less
commit (or a detach) carrying a point is no_buffer; a non-null buffer without
both points is no_acquire_point or no_release_point; and an acquire point at or
past its release point on the same timeline is conflicting_points.  A surface
with no live syncobj object has nothing to validate."
  (let ((object (surface-syncobj-surface surface)))
    (when (and object (not (resource-destroyed-p object)))
      (let* ((acquire (surface-pending-sync-acquire surface))
             (release (surface-pending-sync-release surface))
             (buffer (and (surface-pending-attach-p surface)
                          (surface-pending-buffer surface))))
        (cond
          ((null buffer)
           ;; No non-null buffer was attached in this commit.  Any pending point
           ;; has no buffer to belong to, which is no_buffer.
           (when (or acquire release)
             (reject-commit surface
                            +wp-linux-drm-syncobj-surface-v1-error-no-buffer+
                            "a timeline point was set without a buffer in the same commit")))
          ((not (syncobj-buffer-supported-p buffer))
           (reject-commit surface
                          +wp-linux-drm-syncobj-surface-v1-error-unsupported-buffer+
                          "buffer ~D does not support explicit synchronization"
                          (resource-id buffer)))
          ((null acquire)
           (reject-commit surface
                          +wp-linux-drm-syncobj-surface-v1-error-no-acquire-point+
                          "a buffer was attached without an acquire timeline point"))
          ((null release)
           (reject-commit surface
                          +wp-linux-drm-syncobj-surface-v1-error-no-release-point+
                          "a buffer was attached without a release timeline point"))
          ((and (syncobj-timelines-identical-p
                 (syncobj-point-timeline acquire)
                 (syncobj-point-timeline release))
                (>= (syncobj-point-point acquire)
                    (syncobj-point-point release)))
           (reject-commit surface
                          +wp-linux-drm-syncobj-surface-v1-error-conflicting-points+
                          "acquire point ~D is not below release point ~D on the same timeline"
                          (syncobj-point-point acquire)
                          (syncobj-point-point release))))))
    nil))

(defun signal-surface-release-point (surface)
  "Signal SURFACE's current release point once, if it has one pending."
  (let ((point (surface-sync-release-point surface)))
    (when (and point (not (syncobj-point-signaled-p point)))
      (setf (syncobj-point-signaled-p point) t)
      (let ((timeline (syncobj-point-timeline point)))
        (handler-case
            (unless (syncobj-signal-timeline
                     (syncobj-timeline-backend timeline)
                     (syncobj-timeline-handle timeline)
                     (syncobj-point-point point))
              (unless (syncobj-point-signal-logged-p point)
                (setf (syncobj-point-signal-logged-p point) t)
                (log-message :warn
                             "surface ~D: explicit-sync release point ~D was refused"
                             (resource-id surface) (syncobj-point-point point))))
          (error (condition)
            (unless (syncobj-point-signal-logged-p point)
              (setf (syncobj-point-signal-logged-p point) t)
              (log-message :warn
                           "surface ~D: explicit-sync release point ~D failed: ~A"
                           (resource-id surface) (syncobj-point-point point)
                           condition)))))))
  nil)

(defmethod surface-sync-commit ((surface surface) attached-p)
  "Move SURFACE's pending sync points to current when a buffer was attached.

A previous commit's release point is signalled before its points are dropped,
because superseding a commit -- even with the same buffer -- means the
compositor has finished with that commit's usage.  When no buffer was attached,
the current points stay exactly as they were and any stray pending point is
discarded."
  (let ((current-acquire (surface-sync-acquire-point surface))
        (current-release (surface-sync-release-point surface))
        (pending-acquire (surface-pending-sync-acquire surface))
        (pending-release (surface-pending-sync-release surface)))
    (if attached-p
        (progn
          (signal-surface-release-point surface)
          (free-syncobj-point current-acquire)
          (free-syncobj-point current-release)
          (setf (surface-sync-acquire-point surface) pending-acquire
                (surface-sync-release-point surface) pending-release
                (surface-pending-sync-acquire surface) nil
                (surface-pending-sync-release surface) nil))
        (progn
          (free-syncobj-point pending-acquire)
          (free-syncobj-point pending-release)
          (setf (surface-pending-sync-acquire surface) nil
                (surface-pending-sync-release surface) nil))))
  nil)

(defmethod surface-sync-buffer-released ((surface surface))
  "Signal SURFACE's current release point; the acquire point and commit stay."
  (signal-surface-release-point surface)
  nil)

(defun surface-sync-release-pending-p (surface)
  "True when SURFACE has a committed release point not yet signalled.

A renderer that reads a client's buffer on the GPU uses this before the final
flush that precedes signalling: with no explicit sync there is no reason to pay
for a GPU wait."
  (let ((point (surface-sync-release-point surface)))
    (and point (not (syncobj-point-signaled-p point)) t)))

(defun ensure-surface-sync-acquire (surface)
  "Wait on SURFACE's committed acquire point before its buffer is sampled.

The wait happens once per committed point: a surface drawn again between
commits already knows the acquire point was reached.  A timeout or a backend
failure is logged once and the frame goes on -- the alternative is a compositor
frozen on a client's broken fence.  Returns true when the buffer may be sampled
(including when there is no acquire point), NIL on a timeout or failure."
  (let ((point (surface-sync-acquire-point surface)))
    (if (or (null point) (syncobj-point-waited-p point))
        t
        (let ((timeline (syncobj-point-timeline point)))
          (handler-case
              (if (syncobj-wait-timeline
                   (syncobj-timeline-backend timeline)
                   (syncobj-timeline-handle timeline)
                   (syncobj-point-point point)
                   :timeout-ms +syncobj-wait-timeout-ms+)
                  (progn (setf (syncobj-point-waited-p point) t) t)
                  (progn
                    (unless (syncobj-point-wait-logged-p point)
                      (setf (syncobj-point-wait-logged-p point) t)
                      (log-message :warn
                                   "surface ~D: explicit-sync acquire point ~D timed out"
                                   (resource-id surface)
                                   (syncobj-point-point point)))
                    nil))
            (error (condition)
              (unless (syncobj-point-wait-logged-p point)
                (setf (syncobj-point-wait-logged-p point) t)
                (log-message :warn
                             "surface ~D: explicit-sync acquire point ~D failed: ~A"
                             (resource-id surface)
                             (syncobj-point-point point) condition))
              nil))))))

(defun forget-surface-syncobj (surface)
  "The surface died: release its points and make its syncobj object inert.

The current buffer's release point is signalled if it had not been yet, so a
client waiting on it is not left hanging because its surface was destroyed.
The client still owns the syncobj surface object's id and may destroy it; a
later request on it reports no_surface.  Returns NIL."
  (let ((object (surface-syncobj-surface surface)))
    (signal-surface-release-point surface)
    (free-syncobj-point (surface-sync-acquire-point surface))
    (free-syncobj-point (surface-sync-release-point surface))
    (free-syncobj-point (surface-pending-sync-acquire surface))
    (free-syncobj-point (surface-pending-sync-release surface))
    (setf (surface-sync-acquire-point surface) nil
          (surface-sync-release-point surface) nil
          (surface-pending-sync-acquire surface) nil
          (surface-pending-sync-release surface) nil
          (surface-syncobj-surface surface) nil)
    (when object
      (setf (wp-linux-drm-syncobj-surface-v1-surface object) nil)))
  nil)
