;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Explicit synchronization on the compositor side: a DRM timeline backend for
;;;; linux-drm-syncobj-v1, and the gate that decides when the global is offered.
;;;;
;;;; The protocol state machine in cl-wayland-server owns the surface's pending
;;;; and committed points.  This file supplies the card's implementation of the
;;;; four timeline calls, marks linux-dmabuf buffers as supporting explicit sync,
;;;; and checks the two promises the global makes: the session draws dma-bufs,
;;;; and the card's driver has timeline syncobjs.
;;;;
;;;; A timeline handle carries the DRM device it was imported on.  After a VT
;;;; switch the seat closes the card descriptor and the kernel drops every handle
;;;; on it; a stale handle must not be passed to a new descriptor where the same
;;;; number could name somebody else's syncobj.  The backend therefore compares
;;;; the handle's device with the output's current device before every operation
;;;; and treats a handle whose card is gone as already satisfied.

(in-package #:cl-user)

(in-package #:cf.syncobj)

(defstruct (drm-syncobj-handle (:constructor make-drm-syncobj-handle (device handle)))
  "A DRM syncobj handle and the device descriptor it belongs to.

DEVICE is the drm-device object that imported the descriptor.  Keeping it here
is what lets WAIT and SIGNAL notice that a VT switch closed the old descriptor
instead of applying an old handle number to a new one."
  device
  handle)

(defclass drm-syncobj-backend ()
  ((device :initarg :device :initform nil :reader drm-syncobj-backend-device)
   (device-function :initarg :device-function :initform nil
                    :reader drm-syncobj-backend-device-function))
  (:documentation
   "The timeline backend for one DRM device, or one VT output's current device.

DEVICE is fixed for a session that owns one descriptor.  DEVICE-FUNCTION, when
present, is asked on every call and returns the output's current drm-device; the
VT backend uses it so a re-enable opens a fresh descriptor without replacing the
manager global the clients already bound."))

(defun make-drm-syncobj-backend (&key device device-function)
  "Return a DRM syncobj backend over DEVICE or over DEVICE-FUNCTION's answer."
  (make-instance 'drm-syncobj-backend :device device :device-function device-function))

(defun drm-syncobj-backend-current-device (backend)
  "The DRM device BACKEND should use right now, or NIL when there is none."
  (let ((function (drm-syncobj-backend-device-function backend)))
    (if function
        (funcall function)
        (drm-syncobj-backend-device backend))))

(defun current-backend-device (backend)
  "The live DRM device for BACKEND, or NIL when its descriptor is gone."
  (let ((device (drm-syncobj-backend-current-device backend)))
    (and device
         (drm:drm-device-open-p device)
         device)))

(defmethod srv:syncobj-import-timeline ((backend drm-syncobj-backend) descriptor)
  "Import DESCRIPTOR into the card's timeline syncobjs and return its handle."
  (let ((device (current-backend-device backend)))
    (unless (and device (drm:drm-syncobj-timeline-supported-p device))
      (error "the DRM device does not support timeline synchronization objects"))
    (make-drm-syncobj-handle
     device
     (drm:drm-syncobj-import-timeline device descriptor))))

(defmethod srv:syncobj-destroy-timeline ((backend drm-syncobj-backend) handle)
  "Destroy HANDLE's syncobj when its device is still the one BACKEND uses."
  (let ((device (current-backend-device backend)))
    (when (and device
               (drm-syncobj-handle-p handle)
               (eq device (drm-syncobj-handle-device handle)))
      (drm:drm-syncobj-destroy-timeline device (drm-syncobj-handle-handle handle))))
  nil)

(defmethod srv:syncobj-wait-timeline ((backend drm-syncobj-backend) handle point
                                      &key timeout-ms)
  "Wait for HANDLE to reach POINT on the card, or answer true if the card left.

A handle imported on a descriptor that a VT switch closed no longer names a
fence; waiting on its number through a new descriptor could wait on an unrelated
syncobj, so the honest answer is that there is nothing left to wait for."
  (let ((device (current-backend-device backend)))
    (if (and device
             (drm-syncobj-handle-p handle)
             (eq device (drm-syncobj-handle-device handle)))
        (drm:drm-syncobj-timeline-wait device (drm-syncobj-handle-handle handle) point
                                        :timeout-ms timeout-ms)
        t)))

(defmethod srv:syncobj-signal-timeline ((backend drm-syncobj-backend) handle point)
  "Signal POINT on HANDLE when its card is still open; otherwise do nothing."
  (let ((device (current-backend-device backend)))
    (if (and device
             (drm-syncobj-handle-p handle)
             (eq device (drm-syncobj-handle-device handle)))
        (drm:drm-syncobj-timeline-signal device (drm-syncobj-handle-handle handle) point)
        t)))

(defmethod srv:syncobj-timeline-handles-identical-p
    ((backend drm-syncobj-backend) handle-a handle-b)
  "True when two imported handles name the same syncobj on the same device."
  (and (drm-syncobj-handle-p handle-a)
       (drm-syncobj-handle-p handle-b)
       (eq (drm-syncobj-handle-device handle-a)
           (drm-syncobj-handle-device handle-b))
       (= (drm-syncobj-handle-handle handle-a)
          (drm-syncobj-handle-handle handle-b))))

(defmethod srv:syncobj-buffer-supported-p ((buffer render:dmabuf-buffer))
  "linux-dmabuf buffers always support explicit synchronization."
  (declare (ignore buffer))
  t)

(defun display-offers-interface-p (display interface)
  "True when DISPLAY has a global announced as INTERFACE."
  (and (find interface (srv:display-globals display)
             :key #'srv:global-interface :test #'string=)
       t))

(defun ensure-syncobj-global (display device &key device-function)
  "Offer wp_linux_drm_syncobj_manager_v1 on DISPLAY for DEVICE when it is honest.

The global is registered at most once and only when both halves exist: the
session already offers zwp_linux_dmabuf_v1 (so a client has a buffer type the
protocol supports), and DEVICE's driver advertises timeline syncobjs.  DEVICE
may be NIL when DEVICE-FUNCTION will answer later; in that case the function is
asked for the capability answer now and a device that appears later is picked up
by the next call.  Returns the existing global when it is already advertised,
the new global when registered, or NIL when the session cannot honour it."
  (or (find "wp_linux_drm_syncobj_manager_v1" (srv:display-globals display)
            :key #'srv:global-interface :test #'string=)
      (let ((device (or device (and device-function (funcall device-function)))))
        (when (and device
                   (drm:drm-syncobj-timeline-supported-p device)
                   (display-offers-interface-p display "zwp_linux_dmabuf_v1"))
          (srv:add-syncobj-manager-global
           display
           (make-drm-syncobj-backend :device device
                                     :device-function device-function))))))
