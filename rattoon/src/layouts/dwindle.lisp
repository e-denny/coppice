;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Dwindle: the frame tree is the geometry.
;;;;
;;;; Every split divides its space by its own direction and ratio, recursively, so a
;;;; user who drags a boundary has changed the layout and a user who switches to this
;;;; layout gets exactly the tree they built.  A new frame splits the focused frame's
;;;; space across the other axis, alternating as the tree deepens, which is the spiral
;;;; every dwindle has.

(in-package #:cl-user)

(in-package #:rattoon)

(defclass dwindle (layout)
  ()
  (:documentation
   "A layout that follows the frame tree: every split divides its space by its own
direction and ratio.

This is the layout for a user who arranges the screen by hand.  The first client fills
the region, the next splits it across, the next splits one of those along the other
axis, and so on, because WORKSPACE-ADD-WINDOW alternates the split direction as it
inserts.  A split the user dragged is honoured exactly: the tree is the geometry."))

(defun make-dwindle-layout (&key (gap 0) (margin 0))
  "A dwindle layout with GAP between frames and MARGIN at the region's edge.

Both default to 0 and must not be negative.  Returns the layout."
  (unless (and (integerp gap) (not (minusp gap)))
    (error "GAP must be a non-negative integer, not ~S" gap))
  (unless (and (integerp margin) (not (minusp margin)))
    (error "MARGIN must be a non-negative integer, not ~S" margin))
  (make-instance 'dwindle :name :dwindle :gap gap :margin margin))

(defmethod layout-insertion ((layout dwindle))
  :split)

(defmethod layout-frame-rects ((layout dwindle) group x y width height)
  "Divide the region by GROUP's own splits, recursively.

A frame leaf takes whatever rectangle the splits above it left it, empty or not.  The
margin applies once, at the region's edge, and the gap is taken at each split."
  (multiple-value-bind (x y width height)
      (inset-rect x y width height (layout-margin layout))
    (labels ((walk (node node-x node-y node-width node-height)
               (if (typep node 'frame)
                   (list (list node node-x node-y node-width node-height))
                   (multiple-value-bind (first-x first-y first-width first-height
                                         second-x second-y second-width second-height)
                       (split-rects node-x node-y node-width node-height
                                    (split-direction node) (split-ratio node)
                                    (layout-gap layout))
                     (append (walk (split-first node) first-x first-y
                                   first-width first-height)
                             (walk (split-second node) second-x second-y
                                   second-width second-height))))))
      (walk (workspace-frames group) x y width height))))

(defmethod layout-boundaries ((layout dwindle) group x y width height)
  "The lines between DWINDLE's frames, in the coordinates the frames will get.

The walk is the one LAYOUT-FRAME-RECTS makes, because the line a pointer sees has to
be the line the frames were drawn at: the margin is applied once at the region's edge,
each split takes its gap, and a nested split's rectangle comes from the splits above it.
With a gap, the line sits in the middle of it, and a drag maps the pointer's position
across the split's space to the ratio, so the two agree to within half a gap."
  (multiple-value-bind (x y width height)
      (inset-rect x y width height (layout-margin layout))
    (let ((gap (layout-gap layout))
          (lines '()))
      (labels ((walk (node node-x node-y node-width node-height)
                 (unless (typep node 'frame)
                   (multiple-value-bind (first-x first-y first-width first-height
                                         second-x second-y second-width second-height)
                       (split-rects node-x node-y node-width node-height
                                    (split-direction node) (split-ratio node) gap)
                     (ecase (split-direction node)
                       (:row
                        (push (list :kind :frame-split :target node :axis :x
                                    :origin node-x
                                    :extent (max 1 (- node-width gap))
                                    :position (+ first-x first-width (floor gap 2))
                                    :start node-y :length node-height)
                              lines))
                       (:column
                        (push (list :kind :frame-split :target node :axis :y
                                    :origin node-y
                                    :extent (max 1 (- node-height gap))
                                    :position (+ first-y first-height (floor gap 2))
                                    :start node-x :length node-width)
                              lines)))
                     (walk (split-first node) first-x first-y first-width first-height)
                     (walk (split-second node) second-x second-y
                           second-width second-height)))))
        (walk (workspace-frames group) x y width height))
      (nreverse lines))))

(defun dwindle-split-direction (container frame)
  "The direction a new frame splits off FRAME with, alternating from FRAME's parent.

A frame at the root splits :ROW, so the second window is side by side; one already
under a :ROW split splits :COLUMN, and the other way round.  FRAME must be a frame of
CONTAINER (not a client that lives in one).  Returns :ROW or :COLUMN."
  (ecase (or (container-depth-direction container frame) :column)
    (:row :column)
    (:column :row)))

(define-layout :dwindle (options)
  "Splits that follow the frame tree, alternating axis as the tree deepens."
  (make-dwindle-layout :gap (getf options :gaps 0)
                       :margin (getf options :margin 0)))
