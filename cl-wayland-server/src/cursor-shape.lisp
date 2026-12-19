;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; cursor-shape version 2 on the server side: wp_cursor_shape_manager_v1 and
;;;; wp_cursor_shape_device_v1.
;;;;
;;;; The protocol is an alternative to wl_pointer.set_cursor: instead of a surface
;;;; full of pixels, a client names one of the CSS cursor shapes and the compositor
;;;; draws its own picture for it.  There are no events and no double-buffered
;;;; state.  A manager makes a device for a pointer, the device's set_shape names a
;;;; shape, and the two requests that change a pointer's image -- set_cursor and
;;;; set_shape -- replace each other.
;;;;
;;;; A shape takes effect only when the pointer is over one of the requesting
;;;; client's surfaces and the request names the latest wl_pointer.enter serial,
;;;; which is the protocol's way of saying "this is the pointer you are looking
;;;; at, not a stale one".  Because the request is ignored rather than refused when
;;;; those do not hold, the state on the pointer is the only evidence that it was
;;;; accepted.
;;;;
;;;; The picture itself is a compositor question: the protocol names a shape, not
;;;; pixels.  POINTER-CURSOR-SHAPE-CHANGED carries the keyword to a compositor,
;;;; which decides how a hand or an I-beam is drawn; the framework draws a table of
;;;; shapes and leaves a compositor free to override any of them.

(in-package #:wayland.server)

(defconstant +cursor-shape-version+ 2
  "The newest wp_cursor_shape_manager_v1 version implemented.

Version 2 added the dnd_ask and all_resize shapes; everything else is version 1.
The tablet-tool half of the manager exists in both versions and is served here
for a zwp_tablet_tool_v2 from the same connection; its set_shape request is
gated on the tool's proximity serial and surface like the pointer's enter
serial and focus.")

;;; ---------------------------------------------------------------------------
;;; The hook a compositor answers
;;; ---------------------------------------------------------------------------

(defgeneric pointer-cursor-shape-changed (pointer shape)
  (:documentation
   "POINTER's named cursor shape is now SHAPE, or NIL when a surface replaced it.

SHAPE is a keyword such as :DEFAULT, :TEXT or :NWSE-RESIZE.  A compositor that
draws its own cursors turns it into pixels and asks for a frame; the default does
nothing, because a transport-only server draws no pointer.  Returns NIL.")
  (:method (pointer shape)
    (declare (ignore pointer shape))
    nil))

;;; ---------------------------------------------------------------------------
;;; Shape values
;;; ---------------------------------------------------------------------------

(defun cursor-shape-keyword (value version)
  "VALUE, a wp_cursor_shape_device_v1.shape wire value, as a keyword or NIL.

VERSION is the device's version: dnd_ask and all_resize are version 2, so a
version-1 client naming 35 or 36 gets NIL, which SET-SHAPE reports as
invalid_shape.  Zero and values past the enum are NIL for every version."
  (case value
    (1 :default)
    (2 :context-menu)
    (3 :help)
    (4 :pointer)
    (5 :progress)
    (6 :wait)
    (7 :cell)
    (8 :crosshair)
    (9 :text)
    (10 :vertical-text)
    (11 :alias)
    (12 :copy)
    (13 :move)
    (14 :no-drop)
    (15 :not-allowed)
    (16 :grab)
    (17 :grabbing)
    (18 :e-resize)
    (19 :n-resize)
    (20 :ne-resize)
    (21 :nw-resize)
    (22 :s-resize)
    (23 :se-resize)
    (24 :sw-resize)
    (25 :w-resize)
    (26 :ew-resize)
    (27 :ns-resize)
    (28 :nesw-resize)
    (29 :nwse-resize)
    (30 :col-resize)
    (31 :row-resize)
    (32 :all-scroll)
    (33 :zoom-in)
    (34 :zoom-out)
    (35 (and (>= version 2) :dnd-ask))
    (36 (and (>= version 2) :all-resize))
    (t nil)))

;;; ---------------------------------------------------------------------------
;;; The global
;;; ---------------------------------------------------------------------------

(defun add-cursor-shape-manager-global (display &key (version +cursor-shape-version+))
  "Register wp_cursor_shape_manager_v1 on DISPLAY and return the GLOBAL.

VERSION is the version advertised, and every device a client makes inherits it.
A compositor that draws no cursors may still advertise the global: the request is
accepted and the shape is recorded, which is what keeps a client from falling
back to surface cursors for no reason."
  (add-global display
              :interface "wp_cursor_shape_manager_v1"
              :version version
              :resource-class 'wp-cursor-shape-manager-v1))

;;; ---------------------------------------------------------------------------
;;; The manager
;;; ---------------------------------------------------------------------------

(defmethod wp-cursor-shape-manager-v1.destroy ((manager wp-cursor-shape-manager-v1))
  "Destroy MANAGER; the devices it made stay alive, as the spec says.

Each device drops its pointer to the manager, because the manager's id is gone.
The shapes the devices set are unaffected."
  (dolist (device (wp-cursor-shape-manager-v1-devices manager))
    (when (eq (wp-cursor-shape-device-v1-manager device) manager)
      (setf (wp-cursor-shape-device-v1-manager device) nil)))
  (setf (wp-cursor-shape-manager-v1-devices manager) nil)
  (destroy-resource manager))

(defmethod wp-cursor-shape-manager-v1.get-pointer ((manager wp-cursor-shape-manager-v1)
                                                   pointer)
  "Create a cursor-shape device for POINTER and return it.

POINTER must be a wl_pointer from MANAGER's connection; anything else is
invalid_object on the manager, since this protocol has no manager error of its
own.  The device becomes inert if the pointer is destroyed, but remains a legal
object until its client destroys it."
  (let ((client (resource-client manager)))
    (unless (and (typep pointer 'pointer)
                 (eq client (resource-client pointer)))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "get_pointer needs a wl_pointer from this connection"))
    (let ((device (allocate-resource
                   client
                   (resolve-interface "wp_cursor_shape_device_v1")
                   :version (resource-version manager)
                   :class 'wp-cursor-shape-device-v1
                   :destroy-function #'destroy-cursor-shape-device)))
      (setf (wp-cursor-shape-device-v1-manager device) manager
            (wp-cursor-shape-device-v1-pointer device) pointer)
      (push device (pointer-cursor-shape-devices pointer))
      (setf (wp-cursor-shape-manager-v1-devices manager)
            (append (wp-cursor-shape-manager-v1-devices manager) (list device)))
      (log-message :debug "client ~D: cursor shape device ~D for wl_pointer ~D"
                   (client-id client) (resource-id device) (resource-id pointer))
      device)))

(defmethod wp-cursor-shape-manager-v1.get-tablet-tool-v2
    ((manager wp-cursor-shape-manager-v1) tablet-tool)
  "Create a cursor-shape device for TABLET-TOOL and return it.

TABLET-TOOL must be a zwp_tablet_tool_v2 from MANAGER's connection; anything
else is invalid_object on the manager.  The device becomes inert when the tool
is destroyed, but remains a legal object until its client destroys it."
  (let ((client (resource-client manager)))
    (unless (and (typep tablet-tool 'zwp-tablet-tool-v2)
                 (eq client (resource-client tablet-tool)))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "get_tablet_tool_v2 needs a zwp_tablet_tool_v2 from this \
connection"))
    (let ((device (allocate-resource
                   client
                   (resolve-interface "wp_cursor_shape_device_v1")
                   :version (resource-version manager)
                   :class 'wp-cursor-shape-device-v1
                   :destroy-function #'destroy-cursor-shape-device)))
      (setf (wp-cursor-shape-device-v1-manager device) manager
            (wp-cursor-shape-device-v1-tablet-tool device) tablet-tool)
      (push device (zwp-tablet-tool-v2-cursor-shape-devices tablet-tool))
      (setf (wp-cursor-shape-manager-v1-devices manager)
            (append (wp-cursor-shape-manager-v1-devices manager) (list device)))
      (log-message :debug "client ~D: cursor shape device ~D for tablet tool ~D"
                   (client-id client) (resource-id device)
                   (resource-id tablet-tool))
      device)))

;;; ---------------------------------------------------------------------------
;;; The device
;;; ---------------------------------------------------------------------------

(defmethod wp-cursor-shape-device-v1.destroy ((device wp-cursor-shape-device-v1))
  "Destroy DEVICE; the cursor shape it set stays in force."
  (destroy-resource device))

(defun destroy-cursor-shape-device (device)
  "DEVICE's id is gone: unlink it from its pointer or tablet tool and manager.

Returns NIL."
  (let ((pointer (wp-cursor-shape-device-v1-pointer device)))
    (when pointer
      (setf (pointer-cursor-shape-devices pointer)
            (remove device (pointer-cursor-shape-devices pointer) :test #'eq))
      (setf (wp-cursor-shape-device-v1-pointer device) nil)))
  (let ((tablet-tool (wp-cursor-shape-device-v1-tablet-tool device)))
    (when tablet-tool
      (setf (zwp-tablet-tool-v2-cursor-shape-devices tablet-tool)
            (remove device (zwp-tablet-tool-v2-cursor-shape-devices tablet-tool)
                    :test #'eq))
      (setf (wp-cursor-shape-device-v1-tablet-tool device) nil)))
  (let ((manager (wp-cursor-shape-device-v1-manager device)))
    (when manager
      (setf (wp-cursor-shape-manager-v1-devices manager)
            (remove device (wp-cursor-shape-manager-v1-devices manager)
                    :test #'eq))
      (setf (wp-cursor-shape-device-v1-manager device) nil)))
  nil)

(defmethod wp-cursor-shape-device-v1.set-shape ((device wp-cursor-shape-device-v1)
                                                serial shape)
  "Name SHAPE as DEVICE's cursor image, if SERIAL is the current focus serial.

SHAPE must be a value the device's version defines, otherwise invalid_shape.  For
a pointer device SERIAL must be the latest wl_pointer.enter and the pointer must
be over a surface of the device's client; for a tablet-tool device SERIAL must
be the tool's latest proximity_in and that proximity surface must belong to the
client.  The protocol says a stale or unfocused request changes nothing.  An
accepted request replaces a cursor surface and is announced through
POINTER-CURSOR-SHAPE-CHANGED or TABLET-TOOL-CURSOR-SHAPE-CHANGED.  Returns NIL."
  (let* ((client (resource-client device))
         (keyword (cursor-shape-keyword shape (resource-version device))))
    (unless keyword
      (protocol-error client (resource-id device)
                      +wp-cursor-shape-device-v1-error-invalid-shape+
                      "~D is not a cursor shape this device's version defines"
                      shape))
    (let ((pointer (wp-cursor-shape-device-v1-pointer device))
          (tablet-tool (wp-cursor-shape-device-v1-tablet-tool device)))
      (cond
        (pointer
         (let* ((seat (pointer-seat pointer))
                (focus (seat-pointer-focus seat)))
           (when (and (eql serial (pointer-enter-serial pointer))
                      focus
                      (eq client (resource-client focus)))
             (setf (pointer-cursor-shape pointer) keyword
                   (pointer-cursor-surface pointer) nil
                   (pointer-cursor-hotspot-x pointer) 0
                   (pointer-cursor-hotspot-y pointer) 0)
             (pointer-cursor-shape-changed pointer keyword)
             (log-message :debug "client ~D: pointer ~D cursor shape ~(~A~)"
                          (client-id client) (resource-id pointer) keyword))))
        (tablet-tool
         (let ((surface (zwp-tablet-tool-v2-proximity-surface tablet-tool)))
           (when (and (not (resource-destroyed-p tablet-tool))
                      surface
                      (not (resource-destroyed-p surface))
                      (eql serial (zwp-tablet-tool-v2-proximity-serial tablet-tool))
                      (eq client (resource-client surface)))
             (tablet-tool-cursor-surface-cleared tablet-tool)
             (setf (zwp-tablet-tool-v2-cursor-shape tablet-tool) keyword)
             (tablet-tool-cursor-shape-changed tablet-tool keyword)
             (log-message :debug "client ~D: tablet tool ~D cursor shape ~(~A~)"
                          (client-id client) (resource-id tablet-tool)
                          keyword))))))
  nil))
