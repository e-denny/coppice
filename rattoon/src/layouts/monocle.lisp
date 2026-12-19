;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Monocle: one frame fills the region, and only its client is shown.
;;;;
;;;; The other frames keep their place in the group -- in layout order, and in the
;;;; focus cycle -- and are given the same rectangle, because the moment the focus
;;;; moves to one of them it is the one that fills the region.  What makes this a
;;;; monocle rather than a stack is LAYOUT-DISPLAY: only the focused frame's tab is
;;;; displayed, so the group is one window at a time and no overlap is ever drawn.

(in-package #:cl-user)

(in-package #:rattoon)

(defclass monocle (layout)
  ()
  (:documentation
   "One frame fills the region; the others are arranged but not shown.

FOCUSED-FRAME decides which one is on screen, so moving the focus is moving the
monocle, and a group's frames are still a sensible list to cycle through.  A frame
holding several clients shows its selected tab; the rest of the tab stack is not drawn,
which makes the tab stack the group's own business and not the layout's."))

(defun make-monocle-layout (&key (margin 0))
  "A monocle layout with MARGIN between the frame and the region's edge.

MARGIN defaults to 0 and must not be negative.  Returns the layout."
  (unless (and (integerp margin) (not (minusp margin)))
    (error "MARGIN must be a non-negative integer, not ~S" margin))
  (make-instance 'monocle :name :monocle :margin margin))

(defmethod layout-display ((layout monocle))
  :single)

(defmethod layout-frame-rects ((layout monocle) group x y width height)
  "Give every frame of GROUP the region's rectangle.

Every frame, not only the focused one: the rectangle is where a frame *would* be, and
which of them is visible is LAYOUT-DISPLAY's answer.  That keeps the overview honest
about a monocle group -- it reports the group's frames at the same place, and the one
entry that is displayed is the focused frame's."
  (multiple-value-bind (x y width height)
      (inset-rect x y width height (layout-margin layout))
    (pair-frames-with-rects (container-frames (workspace-frames group))
                            (loop repeat (container-frame-count (workspace-frames group))
                                  collect (list x y width height)))))

(define-layout :monocle (options)
  "One window at a time, filling the region; the group's frames cycle behind it."
  (make-monocle-layout :margin (getf options :margin 0)))
