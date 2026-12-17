;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; tearing-control version 1 on the server side: wp_tearing_control_manager_v1
;;;; and wp_tearing_control_v1.
;;;;
;;;; A client asks to have one of its surfaces presented with asynchronous page
;;;; flips, accepting tearing in exchange for lower latency.  The hint is
;;;; double-buffered with the surface's other state and takes effect at
;;;; wl_surface.commit; destroying the object schedules a revert to vsync for the
;;;; next commit rather than changing the current hint immediately.
;;;;
;;;; The protocol has no events.  The manager's one request makes an object per
;;;; surface, and the object's one request records the hint.  Whether the hint is
;;;; honoured -- an async flip on hardware that allows one, a direct scanout frame,
;;;; or nothing at all -- is the compositor's decision; this file owns the state
;;;; and exposes SURFACE-PRESENTATION-HINT for the compositor to read.

(in-package #:wayland.server)

(defconstant +tearing-control-version+ 1
  "The only wp_tearing_control_manager_v1 version there has been.")

;;; ---------------------------------------------------------------------------
;;; The global
;;; ---------------------------------------------------------------------------

(defun add-tearing-control-manager-global
    (display &key (version +tearing-control-version+))
  "Register wp_tearing_control_manager_v1 on DISPLAY and return the GLOBAL.

VERSION is the version advertised, which is 1.  Binding the global lets a client
request a tearing-control object for any of its surfaces; the global itself carries
no initial events."
  (add-global display
              :interface "wp_tearing_control_manager_v1"
              :version version
              :resource-class 'wp-tearing-control-manager-v1))

;;; ---------------------------------------------------------------------------
;;; The manager
;;; ---------------------------------------------------------------------------

(defmethod wp-tearing-control-manager-v1.destroy
    ((manager wp-tearing-control-manager-v1))
  "Destroy MANAGER; the objects it made stay alive, as the spec says.

Each object drops its pointer to the manager, because the manager's object id is
gone.  The hints its objects set stay in force until their own client destroys
them or their surface goes away."
  (dolist (object (wp-tearing-control-manager-v1-objects manager))
    (when (eq (wp-tearing-control-v1-manager object) manager)
      (setf (wp-tearing-control-v1-manager object) nil)))
  (setf (wp-tearing-control-manager-v1-objects manager) nil)
  (destroy-resource manager))

(defmethod wp-tearing-control-manager-v1.get-tearing-control
    ((manager wp-tearing-control-manager-v1) surface)
  "Create a tearing-control object for SURFACE and return it.

SURFACE must be a wl_surface from MANAGER's connection; anything else is
invalid_object on the manager.  A surface may have at most one live object, so a
second request raises the protocol's tearing_control_exists error.  The new object
starts with the surface's default vsync hint and changes nothing until the client
sets one and the surface commits."
  (let ((client (resource-client manager)))
    (unless (and (typep surface 'surface)
                 (eq client (resource-client surface)))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "get_tearing_control needs a wl_surface from this connection"))
    (let ((existing (surface-tearing-control surface)))
      (when (and existing (not (resource-destroyed-p existing)))
        (protocol-error client (resource-id manager)
                        +wp-tearing-control-manager-v1-error-tearing-control-exists+
                        "wl_surface ~D already has tearing control object ~D"
                        (resource-id surface) (resource-id existing))))
    (let ((object (allocate-resource
                   client
                   (resolve-interface "wp_tearing_control_v1")
                   :version (resource-version manager)
                   :class 'wp-tearing-control-v1
                   :destroy-function #'destroy-tearing-control)))
      (setf (wp-tearing-control-v1-manager object) manager
            (wp-tearing-control-v1-surface object) surface
            (surface-tearing-control surface) object)
      (setf (wp-tearing-control-manager-v1-objects manager)
            (append (wp-tearing-control-manager-v1-objects manager)
                    (list object)))
      (log-message :debug "client ~D: tearing control ~D for wl_surface ~D"
                   (client-id client) (resource-id object) (resource-id surface))
      object)))

;;; ---------------------------------------------------------------------------
;;; The per-surface object
;;; ---------------------------------------------------------------------------

(defmethod wp-tearing-control-v1.set-presentation-hint
    ((object wp-tearing-control-v1) hint)
  "Record HINT as OBJECT's pending presentation hint.

HINT is the protocol's presentation_hint enum: 0 is vsync and 1 is async.  The
state is double-buffered, so it takes effect at the associated surface's next
commit rather than now.  A value outside the enum is a protocol error: no client
can mean anything by it, and storing it would leave the compositor comparing a
hint it does not understand.  Setting a hint on an object whose surface has died
does nothing, because the protocol makes the object inert.  Returns NIL."
  (let ((keyword (case hint
                   (#.+wp-tearing-control-v1-presentation-hint-vsync+ :vsync)
                   (#.+wp-tearing-control-v1-presentation-hint-async+ :async)
                   (otherwise nil))))
    (unless keyword
      (protocol-error (resource-client object) (resource-id object)
                      +error-invalid-method+
                      "~D is not a wp_tearing_control_v1.presentation_hint value"
                      hint))
    (let ((surface (wp-tearing-control-v1-surface object)))
      (when (and surface (not (resource-destroyed-p surface)))
        (setf (surface-pending-presentation-hint surface) keyword
              (surface-presentation-hint-pending-p surface) t))))
  nil)

(defmethod wp-tearing-control-v1.destroy ((object wp-tearing-control-v1))
  "Destroy OBJECT; its surface's hint reverts to vsync at the next commit."
  (destroy-resource object))

(defun destroy-tearing-control (object)
  "OBJECT's id is gone: unlink it and schedule the hint to revert to vsync.

The current hint stays in force until wl_surface.commit, as the protocol says.
A surface that has already been destroyed has no hint left to change, so only the
links are cleared.  Returns NIL."
  (let ((surface (wp-tearing-control-v1-surface object)))
    (when surface
      (when (eq object (surface-tearing-control surface))
        (setf (surface-tearing-control surface) nil))
      (unless (resource-destroyed-p surface)
        (setf (surface-pending-presentation-hint surface) :vsync
              (surface-presentation-hint-pending-p surface) t))
      (setf (wp-tearing-control-v1-surface object) nil)))
  (let ((manager (wp-tearing-control-v1-manager object)))
    (when manager
      (setf (wp-tearing-control-manager-v1-objects manager)
            (remove object (wp-tearing-control-manager-v1-objects manager)
                    :test #'eq))
      (setf (wp-tearing-control-v1-manager object) nil)))
  nil)

;;; ---------------------------------------------------------------------------
;;; Applying the hint at commit
;;; ---------------------------------------------------------------------------

(defmethod surface-tearing-commit ((surface surface))
  "Make SURFACE's pending presentation hint current at commit."
  (when (surface-presentation-hint-pending-p surface)
    (setf (surface-presentation-hint surface)
          (surface-pending-presentation-hint surface)
          (surface-presentation-hint-pending-p surface) nil))
  nil)

(defun forget-surface-tearing-control (surface)
  "The surface died: its tearing-control object becomes inert, not destroyed.

The client still owns the id and may destroy it later; a destroy then has no
surface state to revert and does only the unlinking.  Called from the surface
teardown hook.  Returns NIL."
  (let ((object (surface-tearing-control surface)))
    (when object
      (setf (surface-tearing-control surface) nil
            (wp-tearing-control-v1-surface object) nil)))
  (setf (surface-presentation-hint surface) :vsync
        (surface-pending-presentation-hint surface) :vsync
        (surface-presentation-hint-pending-p surface) nil)
  nil)
