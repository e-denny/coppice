;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; relative-pointer version 1 on the server side: zwp_relative_pointer_manager_v1
;;;; and zwp_relative_pointer_v1.
;;;;
;;;; A client asks for a relative pointer object for one of its wl_pointer objects
;;;; and receives relative_motion events carrying the deltas of every pointer motion,
;;;; without the absolute position and without the clipping a screen edge applies to
;;;; it.  That is what a game or a 3D application needs when the pointer is locked
;;;; (pointer-constraints, which suppresses wl_pointer.motion but not this) or when
;;;; it tracks motion across several outputs.
;;;;
;;;; The protocol has one request on the manager and one on the object, and one
;;;; event.  The deltas come from the backend, because the non-accelerated delta --
;;;; the motion before acceleration and other device transformations -- exists only
;;;; where the device event was decoded: SEND-RELATIVE-MOTION is the seam a backend
;;;; or compositor calls with the accelerated and unaccelerated vectors.  Whether a
;;;; client hears an event is decided here from the seat's pointer focus and the
;;;; pointer's own focus, which is the protocol's rule: a relative pointer shares
;;;; the focus of its wl_pointer and emits nothing while that pointer is unfocused.

(in-package #:wayland.server)

(defconstant +relative-pointer-version+ 1
  "The only zwp_relative_pointer_manager_v1 version there has been.")

;;; ---------------------------------------------------------------------------
;;; The global
;;; ---------------------------------------------------------------------------

(defun add-relative-pointer-manager-global
    (display &key (version +relative-pointer-version+))
  "Register zwp_relative_pointer_manager_v1 on DISPLAY and return the GLOBAL.

VERSION is the version advertised, which is 1.  Binding the global lets a client
ask for one relative pointer object per wl_pointer; the global carries no initial
events."
  (add-global display
              :interface "zwp_relative_pointer_manager_v1"
              :version version
              :resource-class 'zwp-relative-pointer-manager-v1))

;;; ---------------------------------------------------------------------------
;;; The manager
;;; ---------------------------------------------------------------------------

(defmethod zwp-relative-pointer-manager-v1.destroy
    ((manager zwp-relative-pointer-manager-v1))
  "Destroy MANAGER; the relative pointers it made stay alive, as the spec says.

Each object drops its pointer to the manager, because the manager's id is gone.
Relative motion keeps flowing to the objects until their own client destroys
them, their pointer dies or the session ends."
  (dolist (object (zwp-relative-pointer-manager-v1-objects manager))
    (when (eq (zwp-relative-pointer-v1-manager object) manager)
      (setf (zwp-relative-pointer-v1-manager object) nil)))
  (setf (zwp-relative-pointer-manager-v1-objects manager) nil)
  (destroy-resource manager))

(defmethod zwp-relative-pointer-manager-v1.get-relative-pointer
    ((manager zwp-relative-pointer-manager-v1) pointer)
  "Create a relative pointer for POINTER and return it.

POINTER must be a wl_pointer from MANAGER's connection; anything else is
invalid_object on the manager, since this protocol has no manager error of its
own.  The object shares POINTER's focus, so it becomes inert when the pointer
dies but remains a legal object until its client destroys it."
  (let ((client (resource-client manager)))
    (unless (and (typep pointer 'pointer)
                 (eq client (resource-client pointer)))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "get_relative_pointer needs a wl_pointer from this connection"))
    (let ((object (allocate-resource
                   client
                   (resolve-interface "zwp_relative_pointer_v1")
                   :version (resource-version manager)
                   :class 'zwp-relative-pointer-v1
                   :destroy-function #'destroy-relative-pointer)))
      (setf (zwp-relative-pointer-v1-manager object) manager
            (zwp-relative-pointer-v1-pointer object) pointer)
      (push object (pointer-relative-pointers pointer))
      (setf (zwp-relative-pointer-manager-v1-objects manager)
            (append (zwp-relative-pointer-manager-v1-objects manager)
                    (list object)))
      (log-message :debug "client ~D: relative pointer ~D for wl_pointer ~D"
                   (client-id client) (resource-id object) (resource-id pointer))
      object)))

;;; ---------------------------------------------------------------------------
;;; The relative pointer
;;; ---------------------------------------------------------------------------

(defmethod zwp-relative-pointer-v1.destroy ((object zwp-relative-pointer-v1))
  "Destroy OBJECT; relative motion stops reaching it at once."
  (destroy-resource object))

(defun destroy-relative-pointer (object)
  "OBJECT's id is gone: unlink it from its pointer and manager.  Returns NIL."
  (let ((pointer (zwp-relative-pointer-v1-pointer object)))
    (when pointer
      (setf (pointer-relative-pointers pointer)
            (remove object (pointer-relative-pointers pointer) :test #'eq))
      (setf (zwp-relative-pointer-v1-pointer object) nil)))
  (let ((manager (zwp-relative-pointer-v1-manager object)))
    (when manager
      (setf (zwp-relative-pointer-manager-v1-objects manager)
            (remove object (zwp-relative-pointer-manager-v1-objects manager)
                    :test #'eq))
      (setf (zwp-relative-pointer-v1-manager object) nil)))
  nil)

(defun forget-pointer-relative-pointers (pointer)
  "POINTER died: its relative pointers become inert, not destroyed.

The client still owns their ids and may destroy them later; a relative pointer
with no pointer receives no events.  Called from DESTROY-POINTER.  Returns NIL."
  (dolist (object (pointer-relative-pointers pointer))
    (when (eq pointer (zwp-relative-pointer-v1-pointer object))
      (setf (zwp-relative-pointer-v1-pointer object) nil)))
  (setf (pointer-relative-pointers pointer) nil)
  nil)

;;; ---------------------------------------------------------------------------
;;; Sending motion
;;; ---------------------------------------------------------------------------

(defun relative-pointer-time ()
  "The current time in microseconds, wrapped to 64 bits.

relative_motion carries a 64-bit microsecond timestamp split into two uint
arguments, unlike the millisecond timestamps of wl_pointer.  The reactor's
monotonic clock is the source, so every relative motion of one frame reports the
same kind of instant as the surface's frame callbacks."
  (logand (round (* 1000000 (monotonic-now))) #xFFFFFFFFFFFFFFFF))

(defun send-relative-motion (seat dx dy dx-unaccel dy-unaccel &key (time nil))
  "Send relative_motion to every relative pointer sharing SEAT's pointer focus.

DX and DY are the accelerated motion deltas and DX-UNACCEL and DY-UNACCEL the
deltas before acceleration, in the surface-local units wl_pointer.motion uses;
the protocol lets a compositor with no separate raw figure pass the same values.
TIME is the 64-bit microsecond timestamp, defaulting to RELATIVE-POINTER-TIME.

A relative pointer hears a motion only while its own wl_pointer has focus on the
seat's focused surface: the protocol says it shares the pointer's focus and emits
nothing without one.  A motion that the seat's focus surface belongs to one client
therefore reaches that client's relative pointers and no other's.  Returns the
number of relative pointer objects sent to."
  (let ((focus (seat-pointer-focus seat))
        (micros (or time (relative-pointer-time))))
    (unless focus
      (return-from send-relative-motion 0))
    (let ((count 0)
          (hi (ldb (byte 32 32) micros))
          (lo (ldb (byte 32 0) micros)))
      (dolist (binding (seat-bindings seat))
        (dolist (pointer (seat-resource-pointers binding))
          (when (and (eq focus (pointer-surface pointer))
                     (not (resource-destroyed-p pointer)))
            (dolist (object (pointer-relative-pointers pointer))
              (unless (resource-destroyed-p object)
                (zwp-relative-pointer-v1.relative-motion
                 object hi lo dx dy dx-unaccel dy-unaccel)
                (incf count))))))
      (when (plusp count)
        (log-message :debug "seat ~A: relative motion ~D,~D (~D,~D raw) to ~D object~:P"
                     (seat-name seat) dx dy dx-unaccel dy-unaccel count))
      count)))
