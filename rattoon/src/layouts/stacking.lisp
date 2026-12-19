;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Stacking: the sway/ion3 arrangement -- every frame the size of the region, stacked.
;;;;
;;;; Each frame gets the region's rectangle, offset downwards by one step so the stack
;;;; reads as a pile of windows rather than one window; every client is displayed, which
;;;; is what makes the pile a stack and not a monocle.  The focused frame's client is the
;;;; one that ends up on top, because raising follows the focus, so the step is what
;;;; shows a user that there is more than one window there.
;;;;
;;;; On a compositor with decorations, the step is the title strip.  This build has none,
;;;; so the step is a number a configuration can set: 24 pixels by default, which is
;;;; visible without eating the region.

(in-package #:cl-user)

(in-package #:rattoon)

(defclass stacking (layout)
  ((step :initarg :step :initform 24 :accessor stacking-step))
  (:documentation
   "Every frame fills the region, offset by STEP, with every client displayed.

STEP is how far each frame is pushed down from the region's top edge, so N frames show
N strips; it must be a non-negative integer and is what a decorated compositor would
draw as a title bar.  The last frame in layout order is the lowest, and the focused
client is raised above all of them by the compositor's own raise-on-focus."))

(defun make-stacking-layout (&key (step 24) (gap 0) (margin 0))
  "A stacking layout with STEP between the stacked frames, and a margin at the edge.

STEP defaults to 24 and must be a non-negative integer; GAP is accepted for the shared
layout interface and is not used, because a stack has no neighbours to put a gap
between.  Returns the layout."
  (unless (and (integerp step) (not (minusp step)))
    (error "STEP must be a non-negative integer, not ~S" step))
  (make-instance 'stacking :name :stacking :step step :gap gap :margin margin))

(defmethod layout-display ((layout stacking))
  :stack)

(defmethod layout-frame-rects ((layout stacking) group x y width height)
  "Give every frame of GROUP the region's rectangle, offset by one more STEP each.

The offset is clamped so the last frame still starts inside the region: a step larger
than the region divided by the number of frames would push a frame's origin off the
screen, and a stack whose top strip is off-screen is not a stack a user can click."
  (multiple-value-bind (x y width height)
      (inset-rect x y width height (layout-margin layout))
    (let* ((frames (container-frames (workspace-frames group)))
           (count (length frames))
           (step (if (plusp count)
                     (min (stacking-step layout) (floor (1- height) count))
                     (stacking-step layout))))
      (loop for frame in frames
            for index from 0
            for frame-y = (+ y (* index step))
            collect (list frame x frame-y width (max 1 (- height (* index step))))))))

(define-layout :stacking (options)
  "Sway/ion3 style: every frame fills the region, stacked with a visible step."
  (make-stacking-layout :step (getf options :step 24)
                        :gap (getf options :gaps 0)
                        :margin (getf options :margin 0)))

(define-layout :tabbed (options)
  "Sway/ion3 style stacking, under the name sway gives it."
  (make-stacking-layout :step (getf options :step 24)
                        :gap (getf options :gaps 0)
                        :margin (getf options :margin 0)))
