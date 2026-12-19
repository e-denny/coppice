;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Scrolling: a strip of columns that follows the focus, in niri's sense.
;;;;
;;;; The group's frame tree is read as columns: a :ROW split's children are columns, a
;;;; :COLUMN split is one column with its frames stacked vertically, and a lone frame is
;;;; one column.  Columns are laid left to right and the strip is shifted left by however
;;;; far the focused column overflows the region's right edge: while the columns fit, the
;;;; strip starts at the left edge, so the first window sits on the left and a second
;;;; appears beside it on the right; once they do not fit, the focused column ends at the
;;;; right edge and each new column pushes the one before it to the left and the first of
;;;; them off the strip.  Nothing is animated and nothing is cached: the offset is a sum of
;;;; widths, recomputed when the focus moves.
;;;;
;;;; A column's width is the group's own setting first (WORKSPACE-LAYOUT-SETTING),
;;;; then the layout's, then the default share of the region.  That ordering is what
;;;; makes ADJUST-COLUMN-WIDTH a per-group command rather than a per-region one: a
;;;; region's layout object is shared by its groups, and widening a column should not
;;;; widen it on every group of the screen.

(in-package #:cl-user)

(in-package #:rattoon)

(defparameter +default-extent-presets+ '(1/3 1/2 2/3 1)
  "The fractions a column steps through when a file names none.

The four niri and Umbriel use, which is the vocabulary a person who has used either
already knows: a third, a half, two thirds, the whole region.")

(defclass scrolling (layout)
  ((column-width :initarg :column-width :initform nil :accessor scrolling-column-width)
   (share :initarg :share :initform 1/2 :accessor scrolling-share)
   (extent-presets :initarg :extent-presets :initform +default-extent-presets+
                   :accessor scrolling-extent-presets)
   (default-extent :initarg :default-extent :initform nil
                   :accessor scrolling-default-extent))
  (:documentation
   "Columns laid left to right, scrolled only as far as the focused column overflows.

While the columns fit, the strip starts at the region's left edge: the first window sits
on the left and a second appears beside it on the right.  A strip wider than the region
is shifted left by its overflow, so the focused column ends at the region's right edge and
the columns before it fill the space to its left -- a third half-width column puts the
second on the left and the first off the edge.

COLUMN-WIDTH, when set, is every column's width in layout coordinates; when it is NIL a
column takes its own EXTENT (a fraction of the region's width), else DEFAULT-EXTENT,
else SHARE of the region (one half by default), except that a group with a single column
uses the whole width, because one window that is half a screen with nothing beside it
reads as a mistake rather than a column.  The group's own :COLUMN-WIDTH setting overrides
all of them (ADJUST-COLUMN-WIDTH writes it).

EXTENT-PRESETS are the fractions CYCLE-EXTENT steps a column through, and DEFAULT-EXTENT
is the one a column with no extent of its own starts at.  Those two are the difference
between a strip of equal columns and a strip where a window can be worth a third of the
screen or all of it."))

(defun make-scrolling-layout (&key column-width (share 1/2) (gap 0) (margin 0)
                                   (extent-presets +default-extent-presets+)
                                   default-extent)
  "A scrolling layout with COLUMN-WIDTH (or an extent, or SHARE of the region) and a gap.

COLUMN-WIDTH is a positive integer or NIL; SHARE is between 1/5 and 1, which keeps a
column wide enough to use.  EXTENT-PRESETS is a non-empty list of fractions between 1/5
and 1, the values CYCLE-EXTENT steps through, and DEFAULT-EXTENT is the fraction a column
with no extent of its own takes, or NIL for the share.  GAP is the space between columns
and inside a column's stack; MARGIN is the space around the region.  Returns the layout."
  (unless (or (null column-width)
              (and (integerp column-width) (plusp column-width)))
    (error "COLUMN-WIDTH must be a positive integer or NIL, not ~S" column-width))
  (unless (and (consp extent-presets)
               (every (lambda (extent) (and (realp extent) (< 0 extent 1.001))) extent-presets))
    (error "EXTENT-PRESETS must be a non-empty list of fractions, not ~S" extent-presets))
  (unless (or (null default-extent)
              (and (realp default-extent) (< 0 default-extent 1.001)))
    (error "DEFAULT-EXTENT must be a fraction or NIL, not ~S" default-extent))
  (make-instance 'scrolling
                 :name :scrolling
                 :column-width column-width
                 :share (max 1/5 (min 1 share))
                 :extent-presets (copy-list extent-presets)
                 :default-extent default-extent
                 :gap gap :margin margin))

(defmethod layout-insertion ((layout scrolling))
  :scroll)

(defun scrolling-columns (container)
  "The columns of CONTAINER, each a list of frames, left to right.

A :ROW split's children are columns; a :COLUMN split is one column whose frames stack;
a lone frame is a column of one.  The walk flattens nested :ROW splits, so a column
appended by wrapping the tree -- which is what the :SCROLL insertion does -- reads as one
more column at the right rather than as a column of columns."
  (labels ((collect (node)
             (cond ((typep node 'frame) (list (list node)))
                   ((eq (split-direction node) :row)
                    (append (collect (split-first node))
                            (collect (split-second node))))
                   (t (list (container-frames node))))))
    (collect container)))

(defun scrolling-column-of (columns frame)
  "The index of the column of COLUMNS holding FRAME, or NIL."
  (position frame columns :test (lambda (frame column) (member frame column :test #'eq))))

(defun scrolling-focus-column (group columns)
  "The column of COLUMNS the group's focused client is in, or 0.

The focused frame is where the keyboard is; a group whose focused client is gone, or
which has no focus at all, shows its first column, because a strip with no focus has to
start somewhere and the leftmost column is where a user would look."
  (let* ((focus (workspace-focused group))
         (frame (and focus (workspace-frame-of group focus))))
    (or (and frame (scrolling-column-of columns frame)) 0)))

(defun scrolling-column-extent (column)
  "The fraction COLUMN asks for, or NIL when none of its frames has an extent.

A column is a list of frames, and its frames are kept with one extent between them
(SETF SCROLLING-COLUMN-EXTENT writes all of them), so the first one that has an answer
is the column's.  A disagreement -- which only a consume or an expel can make, by moving
frames between columns -- is read as the first frame's answer rather than as an error."
  (loop for frame in column
        for extent = (frame-extent frame)
        when extent return extent))

(defun (setf scrolling-column-extent) (extent column)
  "Give every frame of COLUMN EXTENT, so the column keeps its width as focus moves."
  (dolist (frame column)
    (setf (frame-extent frame) extent))
  extent)

(defun scrolling-column-size (layout group column region-width column-count)
  "The width COLUMN gets in a strip of COLUMN-COUNT columns, in a region REGION-WIDTH wide.

The most specific answer wins: the group's own pixel setting (a drag or a key wrote it),
then the column's extent, then the layout's pixel width, then the layout's default
extent, and finally the share of the region -- except that a lone column takes the whole
width, because one window at half the screen scrolled to the edge looks like a bug.  The
answer never exceeds the region's width and is never zero, because a client is asked for
its size and zero is not one."
  (let* ((setting (workspace-layout-setting group :column-width))
         (extent (scrolling-column-extent column))
         (default (scrolling-default-extent layout))
         (natural
           (cond (setting setting)
                 (extent (round (* region-width extent)))
                 ((scrolling-column-width layout))
                 (default (round (* region-width default)))
                 ((<= column-count 1) region-width)
                 (t (floor (* region-width (scrolling-share layout)))))))
    (max 1 (min region-width natural))))

(defun scrolling-strip-offset (widths focus gap region-width)
  "How far left the strip of WIDTHS is shifted to show column FOCUS, GAP between columns.

Zero while the columns up to FOCUS fit in REGION-WIDTH: the strip starts at the left
edge, so a second half-width column appears to the right of the first and the screen fills
up instead of the strip scrolling.  A strip that has outgrown the region is shifted by
exactly the overflow, so the focused column ends at the region's right edge and the
columns before it take the rest of the screen."
  (let* ((before (loop for column-width in widths
                       for index below focus
                       sum (+ column-width gap)))
         (focused (or (nth focus widths) 0)))
    (max 0 (- (+ before focused) region-width))))

(defmethod layout-frame-rects ((layout scrolling) group x y width height)
  "Lay GROUP's columns out as a strip, shifted only as far as the focused column overflows.

Each column has its own width -- its extent, or the layout's answer for a column that
asked for none -- and frames inside it share its height, top to bottom, with the layout's
gap between them.  Columns are laid left to right from the region's left inset while they
fit, so a window that arrives opens to the right of the one before it; a strip wider than
the region is shifted left by the overflow of the focused column, so the focused column
ends at the region's right edge and the columns before it are what the person sees to its
left.  The offsets are the same arithmetic the overview uses, so an overview of a
scrolling group is a picture of the strip, not of the visible part of it."
  (multiple-value-bind (x y width height)
      (inset-rect x y width height (layout-margin layout))
    (let* ((columns (scrolling-columns (workspace-frames group)))
           (gap (layout-gap layout))
           (count (length columns))
           (widths (mapcar (lambda (column)
                             (scrolling-column-size layout group column width count))
                           columns))
           (focus (scrolling-focus-column group columns))
           (offset (scrolling-strip-offset widths focus gap width)))
      (loop with column-x = (- x offset)
            for column in columns
            for column-width in widths
            append (pair-frames-with-rects
                    column
                    (loop for tile-height in (tile-sizes height (length column) gap)
                          for index from 0
                          collect (list column-x (+ y (* index (+ tile-height gap)))
                                        column-width tile-height)))
            do (incf column-x (+ column-width gap))))))

(defmethod layout-boundaries ((layout scrolling) group x y width height)
  "The line between the focused column and its neighbour, when the strip is divided.

A strip with one column is not divided, so it has no line: the region's edge is not a
boundary between windows.  The line is the focused column's left edge when the column
before it is on screen -- the focused column ends at the region's right edge once the
strip has overflowed -- and its right edge when it is the first column, which is the only
side that has a neighbour then.  :ORIGIN is the focused column's other edge, so the pixel
width a drag writes to the group's :COLUMN-WIDTH setting is the distance between the line
and that edge: dragging the left edge left widens the column, the same value
ADJUST-COLUMN-WIDTH writes."
  (multiple-value-bind (x y width height)
      (inset-rect x y width height (layout-margin layout))
    (let* ((columns (scrolling-columns (workspace-frames group)))
           (gap (layout-gap layout))
           (count (length columns))
           (focus (scrolling-focus-column group columns))
           (widths (mapcar (lambda (column)
                             (scrolling-column-size layout group column width count))
                           columns))
           (offset (scrolling-strip-offset widths focus gap width))
           (column-width (or (nth focus widths) 0))
           (focus-x (+ x
                       (loop for column-width in widths
                             for index below focus
                             sum (+ column-width gap))
                       (- offset)))
           (half-gap (floor gap 2)))
      (when (> count 1)
        (if (zerop focus)
            (list (list :kind :column-width :target group :axis :x
                        :origin x :extent width
                        :side :right
                        :position (+ focus-x column-width half-gap)
                        :start y :length height))
            (let ((line (- focus-x half-gap)))
              (list (list :kind :column-width :target group :axis :x
                          :origin (+ line column-width) :extent width
                          :side :left
                          :position line
                          :start y :length height))))))))

;;; ---------------------------------------------------------------------------
;;; Consuming and expelling a frame (D155)
;;; ---------------------------------------------------------------------------
;;
;; A column is a list of frames read out of the group's tree; the strip is written back
;; from the lists, right-nested, because the scrolling layout takes its geometry from the
;; column widths and not from the tree's ratios.  Rebuilding is what makes these two
;; operations simple and exact: the columns come out of SCROLLING-COLUMNS, one list is
;; changed, and the tree is made again in the same order.

(defun scrolling-column-tree (frames)
  "FRAMES as one column: the frame itself, or a :COLUMN split of them in order."
  (if (null (rest frames))
      (first frames)
      (reduce (lambda (first second)
                (make-frame-split first second :direction :column :ratio 1/2))
              frames :from-end t)))

(defun scrolling-set-columns (group columns)
  "Install COLUMNS, a list of lists of frames, as GROUP's frame tree and return it.

The strip is right-nested :ROW splits, which is the shape SCROLLING-COLUMNS reads back
as one column per list.  A column of one frame stays that frame, so a single-window
strip is one frame rather than a split.  The group keeps at least one frame: an empty
list is refused, because a group with no frame has nowhere for a launch to go."
  (unless columns
    (error "a group keeps at least one frame"))
  (let ((tree (reduce (lambda (first second)
                        (make-frame-split first second :direction :row :ratio 1/2))
                      (mapcar #'scrolling-column-tree columns)
                      :from-end t)))
    (setf (workspace-frames group) tree)
    tree))

(defun scrolling-focused-frame (group)
  "The frame of GROUP holding its focused client, or NIL."
  (let ((focus (workspace-focused group)))
    (and focus (workspace-frame-of group focus))))

(defun scrolling-consume-frame (group)
  "Move GROUP's focused frame into the column before it and return the frame.

The frame becomes the last member of the previous column, so the two windows stack
vertically and the strip loses a column; the focus stays on the client that moved.  A
frame in the first column has no column before it -- there is nothing to consume into --
so nothing happens and NIL is returned, which is what a key bound to this does at the
left end of the strip."
  (let* ((columns (scrolling-columns (workspace-frames group)))
         (frame (scrolling-focused-frame group))
         (index (and frame (scrolling-column-of columns frame))))
    (when (and index (plusp index))
      (let* ((column (nth index columns))
             (previous (nth (1- index) columns))
             (remaining (remove frame column :test #'eq))
             (columns (append (subseq columns 0 (1- index))
                              (list (append previous (list frame)))
                              (if remaining (list remaining) '())
                              (nthcdr (1+ index) columns))))
        (scrolling-set-columns group columns)
        frame))))

(defun scrolling-expel-frame (group)
  "Give GROUP's focused frame a column of its own, after the one it is in, and return it.

A frame that is already alone in its column is a column, so there is nothing to expel
and NIL is returned; that is what a key bound to this does when the strip is already one
window per column.  The new column goes immediately after the old one, so expelling
twice walks a stack out to the right rather than to the end."
  (let* ((columns (scrolling-columns (workspace-frames group)))
         (frame (scrolling-focused-frame group))
         (index (and frame (scrolling-column-of columns frame))))
    (when (and index (> (length (nth index columns)) 1))
      (let* ((column (nth index columns))
             (remaining (remove frame column :test #'eq))
             (columns (append (subseq columns 0 index)
                              (list remaining (list frame))
                              (nthcdr (1+ index) columns))))
        (scrolling-set-columns group columns)
        frame))))

(defun adjust-column-width (group delta &optional (layout nil))
  "Widen (positive DELTA) or narrow (negative) GROUP's columns by DELTA pixels.

The width is stored as the group's own :COLUMN-WIDTH setting, so a region's other
groups keep the width they had; LAYOUT defaults to the group's effective layout and is
used only to read the starting width.  The result is clamped to the region: narrower
than a tenth of it is unusable, wider than it is pointless.  Returns the new width."
  (let* ((layout (or layout (workspace-effective-layout group)))
         (region (workspace-region group))
         (region-width (if region (region-width region) 1280))
         (columns (scrolling-columns (workspace-frames group)))
         (focus (scrolling-focus-column group columns))
         (current (or (workspace-layout-setting group :column-width)
                      (scrolling-column-size layout group (nth focus columns)
                                             region-width (length columns))))
         (new (max (floor region-width 10) (min region-width (+ current delta)))))
    (setf (workspace-layout-setting group :column-width) new)
    new))

(define-layout :scrolling (options)
  "Columns left to right, scrolled so the focused column ends at the right edge when the
strip does not fit (niri)."
  (make-scrolling-layout :column-width (getf options :column-width nil)
                         :extent-presets (getf options :extent-presets
                                                +default-extent-presets+)
                         :default-extent (getf options :default-extent nil)
                         :gap (getf options :gaps 0)
                         :margin (getf options :margin 0)))
