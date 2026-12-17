;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The framework's half of colour management and HDR output metadata.
;;;;
;;;; The protocol state machine in cl-wayland-server owns image-description
;;;; validation and the surface's double-buffered state.  This file answers the two
;;;; questions the server asks of a compositor: what colour encoding an output
;;;; expects, and what encoding it prefers for a surface.  Changing an output's
;;;; description tells every colour-output object and every surface feedback on that
;;;; output, and invalidates the frame so the tone mapping is recomputed.
;;;;
;;;; Output metadata itself is a COLOR-DESCRIPTION value held on the framework
;;;; output.  A DRM backend can derive one from the connector's EDID and HDR static
;;;; metadata; a headless output starts with the sRGB default and a caller may set
;;;; any description the protocol can express.

(in-package #:cf.backend.headless)

(defmethod srv:color-output-key ((output cf-output))
  "The framework output behind the wl_output resource, or the resource itself."
  (or (cf-output-state output) output))

(defmethod srv:color-output-key ((output headless-output))
  "A framework output is its own colour-output key."
  output)

(defmethod srv:color-output-description ((output headless-output))
  "OUTPUT's current colour description."
  (output-color-description output))

(defmethod srv:color-output-live-p ((output headless-output))
  "True while OUTPUT is still one of its compositor's outputs."
  (let ((compositor (output-compositor output)))
    (and compositor (member output (compositor-outputs compositor)) t)))

(defmethod srv:surface-color-output-key ((surface cf-surface))
  "The key of the output SURFACE is on, or NIL before it belongs to one."
  (let* ((owner (srv:surface-owner surface))
         (compositor (and owner (cf-compositor-headless owner)))
         (output (and compositor (surface-output-of compositor surface))))
    (and output (srv:color-output-key output))))

(defmethod srv:surface-preferred-image-description ((surface cf-surface))
  "The description of the output SURFACE is on, or the sRGB default."
  (let* ((owner (srv:surface-owner surface))
         (compositor (and owner (cf-compositor-headless owner)))
         (output (and compositor (surface-output-of compositor surface))))
    (if output
        (output-color-description output)
        (srv:color-description-srgb))))

(defun set-output-color-description (output description)
  "Make DESCRIPTION the colour encoding OUTPUT expects; return OUTPUT.

The description is a COLOR-DESCRIPTION value.  An equal description changes
nothing.  Otherwise the output's colour-output objects are told their image
description changed, every surface's colour feedback on that output is told its
preferred encoding changed, and the next frame repaints in full so tone mapping
is not left on the old description."
  (unless (srv:color-description-p description)
    (error "an output colour description must be a color-description, not ~S"
           description))
  (unless (srv:color-description-equal-p (output-color-description output) description)
    (let* ((compositor (output-compositor output))
           (display (and compositor (compositor-display compositor))))
      (setf (output-color-description output) description)
      (when display
        (srv:notify-color-output-changed display output))
      (invalidate-output compositor)))
  output)
