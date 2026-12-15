;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Floating: every frame keeps the rectangle it was given.
;;;;
;;;; Nothing is tiled here, so a frame keeps the size a client asked for and two frames
;;;; may overlap.  A frame that has no rectangle yet is cascaded from the region's
;;;; corner, so a newly launched window is visible rather than exactly on top of the
;;;; last one.  This is the layout a region runs beside a tiling one on a wide screen.

(in-package #:cl-user)

(in-package #:coppice)

(defclass floating (layout)
  ()
  (:documentation
   "A layout that leaves every frame where the user put it.

Each frame's own RECT is its place, clamped so it stays inside the region; a frame with
no rectangle yet is cascaded from the region's corner.  GAP is the cascade's step, so a
floating region can have loose or tight stacks of new windows."))

(defun make-floating-layout (&key (gap 0) (margin 0))
  "A floating layout with MARGIN around the region and GAP between cascaded frames.

Both default to 0 and must not be negative.  Returns the layout."
  (unless (and (integerp margin) (not (minusp margin)))
    (error "MARGIN must be a non-negative integer, not ~S" margin))
  (make-instance 'floating :name :floating :gap gap :margin margin))

(defmethod layout-insertion ((layout floating))
  :float)

(defmethod layout-floats-p ((layout floating))
  "A floating layout gives every frame its own rectangle instead of dividing the region."
  t)

(defmethod layout-frame-rects ((layout floating) group x y width height)
  "Give each frame of GROUP its own rectangle inside the region.

A frame with a remembered rectangle keeps it, clamped; one without is cascaded by its
position in layout order."
  (multiple-value-bind (x y width height)
      (inset-rect x y width height (layout-margin layout))
    (loop for frame in (container-frames (workspace-frames group))
          for index from 0
          for rect = (or (clamp-frame-rect (frame-rect frame) x y width height)
                         (cascade-rect index x y width height
                                       :offset (max 1 (layout-gap layout))))
          collect (list* frame rect))))

(define-layout :floating (options)
  "Frames stay where the user put them; new ones cascade (D144, D143)."
  (make-floating-layout :gap (getf options :gaps 0)
                        :margin (getf options :margin 0)))
