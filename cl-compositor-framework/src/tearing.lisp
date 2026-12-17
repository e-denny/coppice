;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; VRR / adaptive sync metadata and the tearing-control answers a compositor asks.
;;;;
;;;; The protocol state machine in cl-wayland-server owns the per-surface hint and
;;;; its double buffering.  This file is the framework's half: an output records
;;;; whether variable refresh is wanted and tells its backend through a hook, and a
;;;; surface's last presentation reports whether it was vsync'd for presentation-time.
;;;;
;;;; Tearing itself is a backend decision -- an asynchronous page flip on a card
;;;; that advertises it -- so RENDER-OUTPUT-FRAME records whether the frame allows it
;;;; and the VT presenter reads that flag before choosing the flip.

(in-package #:cf.backend.headless)

(defun set-output-adaptive-sync (output enabled-p)
  "Ask OUTPUT's backend to enable (ENABLED-P true) or disable variable refresh.

The output's ADAPTIVE-SYNC-P records the request, and the backend hook installed by
a backend with a real connector programs the hardware.  A headless or nested output
has no hook: the metadata still changes, which is what a configuration setter and a
policy query observe.  Returns OUTPUT."
  (let ((enabled (and enabled-p t)))
    (unless (eq enabled (output-adaptive-sync-p output))
      (setf (output-adaptive-sync-p output) enabled)
      (let ((hook (output-adaptive-sync-hook output)))
        (when hook
          (funcall hook enabled)))))
  output)

(defmethod srv:presentation-vsync-p ((surface cf-surface))
  "Whether SURFACE's output has a vertical retrace that paced its last presentation.

A headless or nested output answers NIL: it has no retrace to claim.  A VT output
answers true unless the last frame it drew was presented asynchronously for a
tearing-control surface."
  (let* ((owner (srv:surface-owner surface))
         (compositor (and owner (cf-compositor-headless owner)))
         (output (and compositor (surface-output-of compositor surface))))
    (and output
         (output-vertical-retrace-p output)
         (not (output-frame-tearing-p output))
         t)))
