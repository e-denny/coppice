;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; pointer-constraints version 1 on the server side: zwp_pointer_constraints_v1,
;;;; zwp_locked_pointer_v1 and zwp_confined_pointer_v1.
;;;;
;;;; A client asks to freeze its pointer (a lock: games, 3D views) or to keep it
;;;; inside a region of a surface (a confine: cursor capture in a window).  The
;;;; protocol is a state machine over three things the seat already owns -- the
;;;; pointer focus, its surface-local position, and the surface's input region --
;;;; so this file owns the constraints and their activation rules, and SEAT.LISP
;;;; calls in at the three moments an answer can change:
;;;;
;;;;   SET-POINTER-FOCUS   focus left the surface: deactivate; focus arrived:
;;;;                       activate if the pointer is inside the region.
;;;;   SEND-POINTER-MOTION a locked pointer emits no wl_pointer.motion; a confined
;;;;                       one has its position clamped into the region; then the
;;;;                       constraint is re-checked, because moving into the region
;;;;                       is what activates one that was only pending.
;;;;   surface commit      the pending region and cursor hint become current, and
;;;;                       an active constraint whose region no longer holds the
;;;;                       pointer deactivates.
;;;;
;;;; The compositor's own geometry is not here: whether a locked pointer's scene
;;;; cursor stops moving, or how a confine region maps to output coordinates, is
;;;; the framework's pointer path (cl-compositor-framework/src/headless.lisp).
;;;; What this file answers for it is ACTIVE-POINTER-CONSTRAINT, the constraint's
;;;; kind and its effective region in surface-local coordinates.

(in-package #:wayland.server)

(defconstant +pointer-constraints-version+ 1
  "The only zwp_pointer_constraints_v1 version there has been.")

;;; ---------------------------------------------------------------------------
;;; Small geometry helpers on rectangle lists
;;; ---------------------------------------------------------------------------
;;
;; A region snapshot is a list of (X Y WIDTH HEIGHT) rectangles, or :EMPTY for a
;; wl_region with no rectangles, or NIL for "the surface's input region".  The
;; constraints protocol intersects the client's region with the surface's input
;; region, so the two lists need intersection and a point test that do not exist
;; in REGION.LISP, which only builds wl_region sets.

(defun rectangle-intersection (first second)
  "The overlap of two (X Y WIDTH HEIGHT) rectangles, or NIL when they miss."
  (destructuring-bind (ax ay aw ah) first
    (destructuring-bind (bx by bw bh) second
      (let ((x (max ax bx))
            (y (max ay by))
            (right (min (+ ax aw) (+ bx bw)))
            (bottom (min (+ ay ah) (+ by bh))))
        (when (and (< x right) (< y bottom))
          (list x y (- right x) (- bottom y)))))))

(defun rectangles-intersect (first second)
  "Every overlap of a rectangle in FIRST with one in SECOND, as a new list.

The result may hold overlapping rectangles, which is legal for a region: only
the area is defined.  A list with nothing in it covers no area."
  (let ((result '()))
    (dolist (a first)
      (dolist (b second)
        (let ((overlap (rectangle-intersection a b)))
          (when overlap (push overlap result)))))
    (nreverse result)))

(defun rectangles-contain-p (rectangles x y)
  "True when the point (X, Y) lies inside one of RECTANGLES.

Rectangles are half-open, as everywhere in the protocol: a rectangle is X through
X+WIDTH-1 and Y through Y+HEIGHT-1."
  (loop for (rx ry width height) in rectangles
        thereis (and (<= rx x) (< x (+ rx width))
                     (<= ry y) (< y (+ ry height)))))

(defun rectangles-clamp-point (rectangles x y)
  "Clamp (X, Y) into the nearest of RECTANGLES; two values.

A point already inside a rectangle is returned unchanged.  Otherwise the point
closest to it on any rectangle's last covered row or column is returned (the
rectangle with the smallest squared distance wins), so a pointer pushed past an
edge comes to rest on the nearest pixel of the region instead of on the
exclusive edge a half-open test would refuse.  The two values are the clamped X
and Y; they are X and Y unchanged when RECTANGLES is empty."
  (if (or (null rectangles) (rectangles-contain-p rectangles x y))
      (values x y)
      (let ((best-x x) (best-y y) (best-distance nil))
        (dolist (rectangle rectangles)
          (destructuring-bind (rx ry width height) rectangle
            (let* ((max-x (- (+ rx width) 1))
                   (max-y (- (+ ry height) 1))
                   (cx (max rx (min x max-x)))
                   (cy (max ry (min y max-y)))
                   (dx (- x cx))
                   (dy (- y cy))
                   (distance (+ (* dx dx) (* dy dy))))
              (when (or (null best-distance) (< distance best-distance))
                (setf best-x cx best-y cy best-distance distance)))))
        (values best-x best-y))))

;;; ---------------------------------------------------------------------------
;;; The global
;;; ---------------------------------------------------------------------------

(defun add-pointer-constraints-global
    (display &key (version +pointer-constraints-version+))
  "Register zwp_pointer_constraints_v1 on DISPLAY and return the GLOBAL.

VERSION is the version advertised, which is 1.  Binding the global lets a client
lock or confine a pointer; the global carries no initial events."
  (add-global display
              :interface "zwp_pointer_constraints_v1"
              :version version
              :resource-class 'zwp-pointer-constraints-v1))

;;; ---------------------------------------------------------------------------
;;; Constraint kinds, events and effective regions
;;; ---------------------------------------------------------------------------

(defun pointer-constraint-kind (constraint)
  "The kind of CONSTRAINT: :LOCK for zwp_locked_pointer_v1, :CONFINE for the other."
  (etypecase constraint
    (zwp-locked-pointer-v1 :lock)
    (zwp-confined-pointer-v1 :confine)))

(defun constraint-activation-event (constraint)
  "Send CONSTRAINT's activation event: locked or confined."
  (etypecase constraint
    (zwp-locked-pointer-v1 (zwp-locked-pointer-v1.locked constraint))
    (zwp-confined-pointer-v1 (zwp-confined-pointer-v1.confined constraint))))

(defun constraint-deactivation-event (constraint)
  "Send CONSTRAINT's deactivation event: unlocked or unconfined."
  (etypecase constraint
    (zwp-locked-pointer-v1 (zwp-locked-pointer-v1.unlocked constraint))
    (zwp-confined-pointer-v1 (zwp-confined-pointer-v1.unconfined constraint))))

(defun pointer-constraint-effective-region (constraint)
  "The surface-local region CONSTRAINT allows the pointer in, as a region.

Returns :WHOLE when neither the constraint nor the surface's input region limits
the area (the whole surface), NIL when nothing is allowed (the constraint's
region or the input region is empty), and otherwise a list of (X Y WIDTH HEIGHT)
rectangles: the constraint's committed region intersected with the surface's
committed input region, whichever of the two was given.  The surface's bound is
the caller's: this layer does not know the layout size of a buffer."
  (let* ((surface (pointer-constraint-surface constraint))
         (input (and surface (not (resource-destroyed-p surface))
                     (surface-input-region surface)))
         (own (pointer-constraint-region constraint)))
    (cond
      ((or (null surface)
           (eq own :empty)
           (eq input :empty))
       nil)
      ((and (null own) (null input))
       :whole)
      ((null own) (copy-list input))
      ((null input) (copy-list own))
      (t (rectangles-intersect own input)))))

(defun pointer-constraint-contains-p (constraint x y)
  "True when the surface-local point (X, Y) is inside CONSTRAINT's region.

A :WHOLE region contains every point; an empty one contains none."
  (let ((region (pointer-constraint-effective-region constraint)))
    (cond
      ((eq region :whole) t)
      ((null region) nil)
      (t (rectangles-contain-p region x y)))))

(defun pointer-constraint-clamp-point (constraint x y &key width height)
  "Clamp the surface-local point (X, Y) into CONSTRAINT's region; two values.

WIDTH and HEIGHT, when given, are the surface's layout size, which is what a
:WHOLE region -- no constraint region and no input region -- is bounded by.
Otherwise only an explicit region's rectangles bound the point.  Returns the
clamped X and Y; a point the region cannot contain at all is returned unchanged,
which the caller reads as no usable position."
  (let ((region (pointer-constraint-effective-region constraint)))
    (cond
      ((eq region :whole)
       (if (and width height (plusp width) (plusp height))
           (values (max 0 (min x (1- width)))
                   (max 0 (min y (1- height))))
           (values x y)))
      ((null region) (values x y))
      (t (rectangles-clamp-point region x y)))))

;;; ---------------------------------------------------------------------------
;;; Activation and deactivation
;;; ---------------------------------------------------------------------------

(defun activate-pointer-constraint (constraint)
  "Make CONSTRAINT active and tell its client with locked or confined.

Activation requires the pointer to be focused on the constraint's surface and
inside its region, which its caller has checked.  Returns CONSTRAINT."
  (unless (pointer-constraint-active-p constraint)
    (setf (pointer-constraint-active-p constraint) t)
    (constraint-activation-event constraint)
    (log-message :debug "client ~D: ~(~A~) constraint ~D active for wl_surface ~D"
                 (client-id (resource-client constraint))
                 (pointer-constraint-kind constraint)
                 (resource-id constraint)
                 (let ((surface (pointer-constraint-surface constraint)))
                   (if surface (resource-id surface) 0))))
  constraint)

(defun deactivate-pointer-constraint (constraint &key (notify t))
  "Make CONSTRAINT inactive, send unlocked or unconfined, and return CONSTRAINT.

An active oneshot constraint is spent by the deactivation and never activates
again; a persistent one may.  NOTIFY NIL skips the event for a pointer or surface
that is going away, where the object is becoming inert rather than simply
inactive."
  (when (pointer-constraint-active-p constraint)
    (setf (pointer-constraint-active-p constraint) nil)
    (when (eq :oneshot (pointer-constraint-lifetime constraint))
      (setf (pointer-constraint-spent-p constraint) t))
    (when notify
      (constraint-deactivation-event constraint))
    (log-message :debug "client ~D: ~(~A~) constraint ~D inactive"
                 (client-id (resource-client constraint))
                 (pointer-constraint-kind constraint)
                 (resource-id constraint)))
  constraint)

(defun active-pointer-constraint (seat surface)
  "The active lock or confine constraint on SURFACE for SEAT, or NIL.

There is at most one live constraint per surface and seat, because a second
request raises already_constrained, so this is a single answer.  SURFACE may be
NIL, which has none."
  (when surface
    (find-if (lambda (constraint)
               (and (eq seat (pointer-constraint-seat constraint))
                    (pointer-constraint-active-p constraint)
                    (not (resource-destroyed-p constraint))))
             (surface-pointer-constraints surface))))

(defun update-pointer-constraints (seat surface x y)
  "Re-evaluate SURFACE's constraints for SEAT with the pointer at surface-local (X, Y).

An active constraint whose region no longer contains the pointer deactivates; an
inactive constraint that is not spent activates when SURFACE is the seat's
pointer focus and (X, Y) is inside its region.  The walk is over a copy: a
deactivation or activation sends an event, and the list must not change under
the caller.  Returns NIL."
  (when surface
    (dolist (constraint (copy-list (surface-pointer-constraints surface)))
      (when (and (eq seat (pointer-constraint-seat constraint))
                 (eq surface (pointer-constraint-surface constraint))
                 (not (resource-destroyed-p constraint)))
        (cond
          ((pointer-constraint-active-p constraint)
           (unless (and (eq surface (seat-pointer-focus seat))
                        (pointer-constraint-contains-p constraint x y))
             (deactivate-pointer-constraint constraint)))
          ((and (not (pointer-constraint-spent-p constraint))
                (eq surface (seat-pointer-focus seat))
                (pointer-constraint-contains-p constraint x y))
           (activate-pointer-constraint constraint)))))
    nil))

(defun pointer-constraint-focus-changed (seat surface has-focus x y)
  "The seat's pointer focus changed for SURFACE: HAS-FOCUS says gained or lost.

SURFACE losing focus deactivates its active constraint for SEAT: a lock or a
confinement is over once the pointer is no longer over the surface.  Gaining
focus runs the ordinary check, which activates a constraint whose region already
contains (X, Y).  Called from SET-POINTER-FOCUS after the wl_pointer enter and
leave events, so a client that hears locked has already heard enter.  Returns
NIL."
  (when surface
    (if has-focus
        (update-pointer-constraints seat surface x y)
        (dolist (constraint (copy-list (surface-pointer-constraints surface)))
          (when (and (eq seat (pointer-constraint-seat constraint))
                     (pointer-constraint-active-p constraint))
            (deactivate-pointer-constraint constraint)))))
  nil)

;;; ---------------------------------------------------------------------------
;;; The manager
;;; ---------------------------------------------------------------------------

(defmethod zwp-pointer-constraints-v1.destroy ((manager zwp-pointer-constraints-v1))
  "Destroy MANAGER; the constraints it made stay alive, as the spec says.

Each constraint drops its pointer to the manager, because the manager's id is
gone.  The locks and confinements stay in force until their own client destroys
them or their surface or pointer goes away."
  (dolist (constraint (zwp-pointer-constraints-v1-constraints manager))
    (when (eq (pointer-constraint-manager constraint) manager)
      (setf (pointer-constraint-manager constraint) nil)))
  (setf (zwp-pointer-constraints-v1-constraints manager) nil)
  (destroy-resource manager))

(defun pointer-constraint-lifetime-keyword (value)
  "VALUE, a wp_pointer_constraints_v1.lifetime wire value, as :ONESHOT or :PERSISTENT.

NIL for a value outside the enum, which the caller reports as a protocol error."
  (case value
    (#.+zwp-pointer-constraints-v1-lifetime-oneshot+ :oneshot)
    (#.+zwp-pointer-constraints-v1-lifetime-persistent+ :persistent)
    (otherwise nil)))

(defun create-pointer-constraint (manager kind surface pointer region lifetime-value)
  "Make a lock (KIND :LOCK) or confine (:CONFINE) object and return it.

SURFACE, POINTER and REGION must be objects of MANAGER's client; anything else
is invalid_object on the manager, since this protocol has one error of its own
and it is for a second constraint on the same surface.  LIFETIME-VALUE is the
protocol's lifetime enum.  REGION is snapshotted at request time because the
client may destroy the wl_region immediately.  A surface may have only one
constraint per seat, so a second request raises already_constrained.  The new
constraint is evaluated at once: a client whose pointer is already focused on
the surface, inside the region, receives locked or confined without a further
commit."
  (let ((client (resource-client manager))
        (lifetime (pointer-constraint-lifetime-keyword lifetime-value)))
    (unless (and (typep surface 'surface)
                 (eq client (resource-client surface)))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "~:[lock_pointer~;confine_pointer~] needs a wl_surface from this connection"
                      (eq kind :confine)))
    (unless (and (typep pointer 'pointer)
                 (eq client (resource-client pointer)))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "~:[lock_pointer~;confine_pointer~] needs a wl_pointer from this connection"
                      (eq kind :confine)))
    (when (and region
               (not (and (typep region 'region)
                         (eq client (resource-client region)))))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "the constraint region must be a wl_region from this connection"))
    (unless lifetime
      (protocol-error client (resource-id manager) +error-invalid-method+
                      "~D is not a wp_pointer_constraints_v1.lifetime value"
                      lifetime-value))
    (let* ((seat (pointer-seat pointer))
           (existing (find-if (lambda (constraint)
                                (and (eq seat (pointer-constraint-seat constraint))
                                     (not (resource-destroyed-p constraint))))
                              (surface-pointer-constraints surface))))
      (when existing
        (protocol-error client (resource-id manager)
                        +zwp-pointer-constraints-v1-error-already-constrained+
                        "wl_surface ~D already has a ~(~A~) constraint for seat ~A"
                        (resource-id surface)
                        (pointer-constraint-kind existing)
                        (seat-name seat)))
      (let ((object (allocate-resource
                     client
                     (resolve-interface (if (eq kind :lock)
                                            "zwp_locked_pointer_v1"
                                            "zwp_confined_pointer_v1"))
                     :version (resource-version manager)
                     :class (if (eq kind :lock)
                                'zwp-locked-pointer-v1
                                'zwp-confined-pointer-v1)
                     :destroy-function #'destroy-pointer-constraint)))
        (setf (pointer-constraint-manager object) manager
              (pointer-constraint-surface object) surface
              (pointer-constraint-pointer object) pointer
              (pointer-constraint-seat object) seat
              (pointer-constraint-lifetime object) lifetime
              ;; The initial region is current at once: the spec's intersection
              ;; rule applies to the request that created the constraint, and a
              ;; client rarely commits between lock_pointer and expecting locked.
              (pointer-constraint-region object)
              (if region (or (region-rectangles region) :empty) nil))
        (push object (surface-pointer-constraints surface))
        (push object (pointer-constraints pointer))
        (setf (zwp-pointer-constraints-v1-constraints manager)
              (append (zwp-pointer-constraints-v1-constraints manager)
                      (list object)))
        (log-message :debug "client ~D: ~(~A~) constraint ~D for wl_surface ~D (lifetime ~(~A~))"
                     (client-id client) kind (resource-id object)
                     (resource-id surface) lifetime)
        (when (eq surface (seat-pointer-focus seat))
          (update-pointer-constraints seat surface
                                      (seat-pointer-x seat) (seat-pointer-y seat)))
        object))))

(defmethod zwp-pointer-constraints-v1.lock-pointer
    ((manager zwp-pointer-constraints-v1) surface pointer region lifetime)
  "Create a zwp_locked_pointer_v1 for SURFACE on POINTER; LIFETIME is the enum."
  (create-pointer-constraint manager :lock surface pointer region lifetime))

(defmethod zwp-pointer-constraints-v1.confine-pointer
    ((manager zwp-pointer-constraints-v1) surface pointer region lifetime)
  "Create a zwp_confined_pointer_v1 for SURFACE on POINTER; LIFETIME is the enum."
  (create-pointer-constraint manager :confine surface pointer region lifetime))

;;; ---------------------------------------------------------------------------
;;; The constraint objects
;;; ---------------------------------------------------------------------------

(defmethod zwp-locked-pointer-v1.destroy ((object zwp-locked-pointer-v1))
  "Destroy OBJECT; an active lock unlocks the pointer with it."
  (destroy-resource object))

(defmethod zwp-confined-pointer-v1.destroy ((object zwp-confined-pointer-v1))
  "Destroy OBJECT; an active confinement ends with it."
  (destroy-resource object))

(defun destroy-pointer-constraint (object)
  "OBJECT's id is gone: unlink it and end its constraint if active.  Returns NIL.

No unlocked/unconfined event is sent: the object's id is destroyed in the same
request, so there is nothing to hear it on, and the protocol's destroy request
says the compositor will unlock the pointer rather than that it announces it."
  (setf (pointer-constraint-active-p object) nil)
  (let ((surface (pointer-constraint-surface object)))
    (when surface
      (setf (surface-pointer-constraints surface)
            (remove object (surface-pointer-constraints surface) :test #'eq))))
  (let ((pointer (pointer-constraint-pointer object)))
    (when pointer
      (setf (pointer-constraints pointer)
            (remove object (pointer-constraints pointer) :test #'eq))))
  (let ((manager (pointer-constraint-manager object)))
    (when manager
      (setf (zwp-pointer-constraints-v1-constraints manager)
            (remove object (zwp-pointer-constraints-v1-constraints manager)
                    :test #'eq))))
  (setf (pointer-constraint-surface object) nil
        (pointer-constraint-pointer object) nil
        (pointer-constraint-seat object) nil
        (pointer-constraint-manager object) nil)
  nil)

(defun set-pointer-constraint-region (object region)
  "Store REGION as OBJECT's pending region; nil is the surface's input region.

REGION must be a wl_region from OBJECT's client or NIL.  The rectangles are
snapshotted now because the client may destroy the wl_region immediately.  The
change is double-buffered and applied at the surface's next commit, like every
other piece of a wl_surface's state.  An object whose surface has died ignores
the request, as the protocol says for an inert constraint.  Returns NIL."
  (let ((client (resource-client object)))
    (when (and region
               (not (and (typep region 'region)
                         (eq client (resource-client region)))))
      (protocol-error client (resource-id object) +error-invalid-object+
                      "set_region needs a wl_region from this connection"))
    (let ((surface (pointer-constraint-surface object)))
      (when (and surface (not (resource-destroyed-p surface)))
        (setf (pointer-constraint-pending-region object)
              (if region (or (region-rectangles region) :empty) nil)
              (pointer-constraint-pending-region-p object) t))))
  nil)

(defmethod zwp-locked-pointer-v1.set-region ((object zwp-locked-pointer-v1) region)
  "Set OBJECT's pending lock region; applied at the surface's next commit."
  (set-pointer-constraint-region object region))

(defmethod zwp-confined-pointer-v1.set-region ((object zwp-confined-pointer-v1) region)
  "Set OBJECT's pending confine region; applied at the surface's next commit."
  (set-pointer-constraint-region object region))

(defmethod zwp-locked-pointer-v1.set-cursor-position-hint
    ((object zwp-locked-pointer-v1) surface-x surface-y)
  "Store OBJECT's pending cursor position hint, applied at the next commit.

SURFACE-X and SURFACE-Y are fixed-point surface-local coordinates: where the
client draws its own cursor, which a compositor may use to warp the pointer when
the lock ends so it does not jump.  An object whose surface has died ignores the
request.  Returns NIL."
  (let ((surface (pointer-constraint-surface object)))
    (when (and surface (not (resource-destroyed-p surface)))
      (setf (zwp-locked-pointer-v1-pending-cursor-position-hint object)
            (list surface-x surface-y)
            (zwp-locked-pointer-v1-cursor-position-hint-pending-p object) t)))
  nil)

;;; ---------------------------------------------------------------------------
;;; Commit and teardown hooks
;;; ---------------------------------------------------------------------------

(defmethod surface-pointer-constraint-commit ((surface surface))
  "Make SURFACE's pending constraint state current and re-check its constraints.

Called from wl_surface.commit after the input region is current, so the effective
region the re-check intersects against is the one this commit installed.  A
pending region or cursor position hint becomes current; then each constraint of
the surface whose seat focuses this surface is evaluated at the seat's pointer
position, which activates one that now qualifies and deactivates an active one
whose region no longer contains the pointer.  Returns NIL."
  (when (surface-pointer-constraints surface)
    (dolist (constraint (copy-list (surface-pointer-constraints surface)))
      (when (eq surface (pointer-constraint-surface constraint))
        (when (pointer-constraint-pending-region-p constraint)
          (setf (pointer-constraint-region constraint)
                (pointer-constraint-pending-region constraint)
                (pointer-constraint-pending-region constraint) nil
                (pointer-constraint-pending-region-p constraint) nil))
        (when (and (typep constraint 'zwp-locked-pointer-v1)
                   (zwp-locked-pointer-v1-cursor-position-hint-pending-p constraint))
          (setf (zwp-locked-pointer-v1-cursor-position-hint constraint)
                (zwp-locked-pointer-v1-pending-cursor-position-hint constraint)
                (zwp-locked-pointer-v1-pending-cursor-position-hint constraint) nil
                (zwp-locked-pointer-v1-cursor-position-hint-pending-p constraint) nil))))
    (dolist (constraint (copy-list (surface-pointer-constraints surface)))
      (let ((seat (pointer-constraint-seat constraint)))
        (when (and seat (eq surface (seat-pointer-focus seat)))
          (update-pointer-constraints seat surface
                                      (seat-pointer-x seat) (seat-pointer-y seat))))))
  nil)

(defun forget-surface-pointer-constraints (surface)
  "The surface died: every constraint on it becomes inert, as the protocol says.

An active constraint is deactivated first and its client told, because the client
may still be alive even though the surface it drew on is gone: the lock or
confinement really has ended.  The objects stay allocated with their ids until
their own client destroys them; requests on them are ignored.  Called from
SURFACE-DESTROYED.  Returns NIL."
  (dolist (constraint (copy-list (surface-pointer-constraints surface)))
    (when (eq surface (pointer-constraint-surface constraint))
      (when (pointer-constraint-active-p constraint)
        (setf (pointer-constraint-active-p constraint) nil)
        (when (eq :oneshot (pointer-constraint-lifetime constraint))
          (setf (pointer-constraint-spent-p constraint) t))
        (constraint-deactivation-event constraint))
      (let ((pointer (pointer-constraint-pointer constraint)))
        (when pointer
          (setf (pointer-constraints pointer)
                (remove constraint (pointer-constraints pointer) :test #'eq))
          (setf (pointer-constraint-pointer constraint) nil)))
      (setf (pointer-constraint-surface constraint) nil
            (pointer-constraint-seat constraint) nil)))
  (setf (surface-pointer-constraints surface) nil)
  nil)

(defun forget-pointer-pointer-constraints (pointer)
  "POINTER died: the constraints made for it become inert.

A lock or confinement is tied to the pointer that asked for it; with the pointer
gone there is nothing to constrain, so the active state ends silently and the
objects may still be destroyed.  They leave their surface's list, so a fresh
pointer may constrain the same surface again.  Called from DESTROY-POINTER.
Returns NIL."
  (dolist (constraint (copy-list (pointer-constraints pointer)))
    (setf (pointer-constraint-active-p constraint) nil)
    (let ((surface (pointer-constraint-surface constraint)))
      (when surface
        (setf (surface-pointer-constraints surface)
              (remove constraint (surface-pointer-constraints surface) :test #'eq))))
    (setf (pointer-constraint-surface constraint) nil
          (pointer-constraint-pointer constraint) nil
          (pointer-constraint-seat constraint) nil))
  (setf (pointer-constraints pointer) nil)
  nil)
