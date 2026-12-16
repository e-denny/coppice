;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Dragging a line the arrangement is divided by.
;;;;
;;;; What a drag writes is one of four things, and each answers a question the model can
;;;; ask rather than one this file guesses:
;;;;
;;;;   A REGION SPLIT divides the screen, so every layout respects it: change its ratio
;;;;   and each side's layout divides the smaller rectangle by its own rule.
;;;;
;;;;   A FRAME SPLIT is an arrangement inside one group, so the policy says where its
;;;;   lines are -- LAYOUT-BOUNDARIES (D151).  Dwindle's lines are its tree's splits;
;;;;   a policy that arranges by position answers NIL, because dragging a line it would
;;;;   ignore is a control that does nothing.
;;;;
;;;;   A MASTER RATIO and a COLUMN WIDTH are also inside one group, and the policy that
;;;;   divides by them answers with them (D152).  Both are written as the group's own
;;;;   settings, never as the layout's: a region shares its layout object among its
;;;;   groups, so dragging the divider in one group must not move it in every group.
;;;
;;;;   A FLOATING FRAME's RECTANGLE is the fifth, and it is not a line at all: a floating
;;;;   window is outside the tree a layout divides, so the press that moves or resizes it
;;;;   is the press that would otherwise be its own.  The grab writes the frame's
;;;;   rectangle, which is the floating frame's whole place and size (D156, D158).  A key
;;;;   asks the same question with a direction instead of a pointer: MOVE-FLOATING and
;;;;   RESIZE-FLOATING nudge that rectangle, and an edge that reaches the region's edge,
;;;;   a neighbour's edge or a grid lands on it (D160, D202).
;;;;
;;;; Enumerating all of them through the same description keeps one hit test and one
;;;; grab: a boundary is a line (its axis, its position, its own extent) and a value to
;;;; write (the span it divides and what object owns the value).  A region split's span
;;;; is its rectangle; the others' are the spaces the layout drew, with the same
;;;; arithmetic the layout used to draw them.
;;;;
;;;; The gesture is a modifier and the left button within a few pixels of a line.  A
;;;; modifier is required because a line is the edge of a client's rectangle rather
;;;; than a gap (a split has no gap, D143), so without one the press belongs to the
;;;; client -- and a compositor that takes those silently is a compositor whose windows
;;;; cannot be clicked at their edges.  Which modifier is the configuration's: Super
;;;; unless SET-DRAG-MODIFIER names another, because the built-in key map uses Alt.

(in-package #:cl-user)

(in-package #:coppice)

(defparameter +boundary-tolerance+ 5
  "How far from a boundary a press still grabs it, in layout pixels.")

(defparameter *drag-modifiers*
  `((:super . ,input:+modifier-mod4+)
    (:alt . ,input:+modifier-mod1+)
    (:ctrl . ,input:+modifier-control+))
  "The modifiers SET-DRAG-MODIFIER accepts, and the mask each names.

These are the same modifiers a binding may name, spelled as keywords because a section
holds keywords and not masks; SUPER is Mod4 and ALT is Mod1, as in a key specification.
DRAG-MODIFIER-MASK is what reads one.")

(defun drag-modifier-mask (name)
  "The xkbcommon modifier mask NAME (a keyword) names.

A name the section does not list answers NIL; the checker refuses it before a session
starts, so this is the belt to that braces."
  (cdr (assoc name *drag-modifiers* :test #'eq)))

(defun drag-modifier-p (&optional (compositor *compositor*))
  "True when the modifier that turns a press into a drag is held.

The modifier is the configuration's, from SET-DRAG-MODIFIER: Super unless the file
says otherwise, because the built-in key map uses Alt and a pointer gesture should not
share a modifier with the keys that walk windows and groups.  A file that runs nested
inside a compositor which takes Super -- or on a keyboard with no Super key -- names
another one instead of losing the gesture."
  (and compositor
       (logtest (compositor-drag-modifier compositor)
                (input:modifiers-depressed (cf:compositor-modifiers compositor)))))

(defun tiled-window-p (client &optional (compositor *compositor*))
  "True when CLIENT is in a frame the arrangement owns rather than a floating one.

A client the model does not hold yet -- one being placed, or one that has mapped without
a frame -- is not tiled: the arrangement has not claimed its rectangle, so a gesture on
it is the framework's to make."
  (and client compositor
       (let ((frame (window-frame client compositor)))
         (and frame (null (floating-frame-of-client compositor client))))))

;;; A tiled window's rectangle is the layout's, so a client that asks to move or resize
;;; itself is asking the compositor to take it out of the arrangement.  Running that as a
;;; free grab is what makes a window slide out from under its frame's border and bar, and
;;; the layout pass puts it back on release, so the gesture is refused instead: a tiled
;;; window cannot be dragged out of its tile by its own title bar.  A floating window is
;;; unaffected -- the grab moves it and GRAB-ENDED writes the rectangle into the frame.

(defmethod srv:toplevel-move-requested :around ((surface cf:cf-surface)
                                                toplevel serial seat)
  "Refuse a client-requested move of a tiled window; pass everything else through."
  (declare (ignore serial seat))
  (let ((compositor (cf:surface-compositor surface)))
    (if (and (typep compositor 'coppice-compositor)
             (tiled-window-p surface compositor))
        (progn
          (srv:log-message :debug
                           "toplevel ~D: a move request on a tiled window is refused; the arrangement owns its rectangle"
                           (srv:resource-id toplevel))
          nil)
        (call-next-method))))

(defmethod srv:toplevel-resize-requested :around ((surface cf:cf-surface)
                                                  toplevel serial seat edges)
  "Refuse a client-requested resize of a tiled window; pass everything else through."
  (declare (ignore serial seat edges))
  (let ((compositor (cf:surface-compositor surface)))
    (if (and (typep compositor 'coppice-compositor)
             (tiled-window-p surface compositor))
        (progn
          (srv:log-message :debug
                           "toplevel ~D: a resize request on a tiled window is refused; the arrangement owns its rectangle"
                           (srv:resource-id toplevel))
          nil)
        (call-next-method))))

;;; ---------------------------------------------------------------------------
;;; Which lines exist
;;; ---------------------------------------------------------------------------

(defun region-splits (node)
  "Every split of NODE, in layout order."
  (if (typep node 'region-split)
      (cons node (append (region-splits (region-first node))
                         (region-splits (region-second node))))
      '()))

(defun region-split-boundary (split)
  "SPLIT as a boundary description, the line between its two sides.

The position comes from the first side's own rectangle rather than from the ratio, so
the line is exactly where the arithmetic that drew it put it; a region split has no gap,
so the pointer and the line agree exactly."
  (let ((first (region-first split)))
    (ecase (region-split-direction split)
      (:row (list :kind :region-split :target split :axis :x
                  :origin (region-x split)
                  :extent (max 1 (region-width split))
                  :position (+ (region-x first) (region-width first))
                  :start (region-y split)
                  :length (region-height split)))
      (:column (list :kind :region-split :target split :axis :y
                     :origin (region-y split)
                     :extent (max 1 (region-height split))
                     :position (+ (region-y first) (region-height first))
                     :start (region-x split)
                     :length (region-width split))))))

(defun region-split-boundaries (node)
  "Every draggable line of the region tree NODE."
  (mapcar #'region-split-boundary (region-splits node)))

(defun layout-boundaries-of (region)
  "Every draggable line of REGION's selected group, or NIL when it shows none."
  (let ((group (region-selection region)))
    (when group
      (layout-boundaries (workspace-effective-layout group) group
                         (region-x region) (region-y region)
                         (region-width region) (region-height region)))))

(defun boundary-at (compositor x y)
  "The boundary of COMPOSITOR nearest (X, Y) within tolerance, or NIL.

The nearest line wins, so a press in a corner where a region division and a frame
division meet moves the one that is closer -- and a line whose span does not cover the
press is not a candidate, which is what keeps a press on one half of a nested division
from grabbing the other half's line."
  (let ((best nil)
        (best-distance (1+ +boundary-tolerance+)))
    (dolist (output (compositor-outputs compositor))
      (let ((tree (first (output-regions output))))
        (dolist (boundary (append (region-split-boundaries tree)
                                  (loop for region in (region-leaves tree)
                                        append (layout-boundaries-of region))))
          (let ((distance (boundary-distance boundary x y)))
            (when (and distance (< distance best-distance))
              (setf best boundary
                    best-distance distance))))))
    best))

(defun boundary-distance (boundary x y)
  "How far (X, Y) is from BOUNDARY, or NIL when the press is not beside it."
  (let ((start (getf boundary :start))
        (length (getf boundary :length)))
    (ecase (getf boundary :axis)
      (:x (when (<= start y (+ start length))
            (abs (- x (getf boundary :position)))))
      (:y (when (<= start x (+ start length))
            (abs (- y (getf boundary :position))))))))

;;; ---------------------------------------------------------------------------
;;; What a drag writes
;;; ---------------------------------------------------------------------------

(defun boundary-ratio (boundary coordinate)
  "The ratio BOUNDARY gets when the pointer is at COORDINATE on its axis.

COORDINATE is the pointer's X for a vertical line and its Y for a horizontal one.  The
result is clamped to the range a split may have, so a drag past an edge stops at a
sliver rather than turning a side inside out."
  (let ((ratio (/ (- coordinate (getf boundary :origin))
                  (max 1 (getf boundary :extent)))))
    (max 0.05 (min 0.95 (coerce ratio 'single-float)))))

(defun resize-boundary (boundary coordinate)
  "Move BOUNDARY to COORDINATE and return the value it now has.

The value is a ratio for the things that divide space by a share -- a region split, a
frame split, a master column -- and pixels for a scrolling column, which is a width.
A region split is resized after its ratio changes, because its children's rectangles
are derived from it; a frame split only records the ratio and the layout recomputes; a
master ratio and a column width are written as the group's own settings, so the other
groups of the region keep theirs (D148, D152)."
  (let ((target (getf boundary :target)))
    (ecase (getf boundary :kind)
      (:region-split
       (let ((ratio (boundary-ratio boundary coordinate)))
         (setf (region-split-ratio target) ratio)
         (region-resize target (region-x target) (region-y target)
                        (region-width target) (region-height target))
         ratio))
      (:frame-split
       (let ((ratio (boundary-ratio boundary coordinate)))
         (setf (split-ratio target) ratio)
         ratio))
      (:master-ratio
       ;; A master column narrower than a tenth or wider than nine tenths is what the
       ;; constructor refuses, so a drag stops at the same place a configuration does.
       (let ((ratio (max 0.1 (min 0.9 (boundary-ratio boundary coordinate)))))
         (setf (workspace-layout-setting target :master-ratio) ratio)
         ratio))
      (:column-width
       ;; A strip's line is the focused column's right edge when it is the first column
       ;; and its left edge otherwise, because a strip that has overflowed is anchored to
       ;; the region's right edge.  :SIDE names which edge the line is and :ORIGIN is the
       ;; column's other edge, so the width the drag means is the distance between them --
       ;; dragging the left edge leftward widens the column.
       (let* ((region (workspace-region target))
              (region-width (if region (region-width region) 1280))
              (distance (if (eq (getf boundary :side) :left)
                            (- (getf boundary :origin) coordinate)
                            (- coordinate (getf boundary :origin))))
              (width (max (floor region-width 10)
                          (min region-width distance))))
         (setf (workspace-layout-setting target :column-width) width)
         width)))))

;;; ---------------------------------------------------------------------------
;;; The grab
;;; ---------------------------------------------------------------------------

(defclass boundary-grab (cf.grab:grab)
  ((boundary :initarg :boundary :reader boundary-grab-boundary)
   (compositor :initarg :compositor :reader boundary-grab-compositor)
   ;; How far the pointer was from the line when the drag began.  Kept so the line
   ;; follows the pointer's *movement*: a press five pixels off the line does not jump
   ;; the line five pixels on the first motion.
   (offset :initarg :offset :reader boundary-grab-offset))
  (:documentation
   "A drag of one boundary: a region split's line, a frame split's, or a group setting's.

The grab holds the boundary description, the compositor, and the pointer's offset from
the line.  Every motion writes the new value through RESIZE-BOUNDARY and lays the screen
out again, so the window keeps up with the mouse; there is nothing to commit when the
button is released, because the value *is* the state.  A region split's ratio is not
written to the state file (a region tree is configuration, D143); a frame split's lives
in the group's frame tree, and a master ratio or column width in the group's layout
settings -- both the group's own arrangement, not the region's."))

(defmethod cf.grab:grab-motion ((grab boundary-grab) x y)
  "Move the boundary GRAB holds to the pointer, and lay the screen out again."
  (let* ((boundary (boundary-grab-boundary grab))
         (coordinate (ecase (getf boundary :axis)
                       (:x x)
                       (:y y))))
    (resize-boundary boundary (+ coordinate (boundary-grab-offset grab)))
    (let ((*animate-layout-changes* nil))
      (apply-layout (boundary-grab-compositor grab)))))

(defun begin-boundary-grab (compositor boundary x y)
  "Start dragging BOUNDARY, with the pointer at (X, Y), and return the grab."
  (let ((pointer (ecase (getf boundary :axis) (:x x) (:y y))))
    (cf:start-grab
     compositor
     (make-instance 'boundary-grab
                    :boundary boundary
                    :compositor compositor
                    :offset (- (getf boundary :position) pointer)))))

;;; ---------------------------------------------------------------------------
;;; Moving and resizing a floating window
;;;
;; A floating frame is outside the tree a layout divides, so the arrangement cannot say
;; where the press inside it belongs: the window's own rectangle is what a drag changes.
;; The grab writes the frame's RECT, which is the same slot a floating layout uses
;; (D156), and lays the screen out again, so the model and the pixels cannot disagree.
;; ---------------------------------------------------------------------------

(defparameter +floating-resize-tolerance+ 8
  "How close to a floating window's edge a press resizes rather than moves, in pixels.

Wider than a boundary's five because a floating window's edge is also where its shadow
and its client-side decoration live, so a person aiming at the edge is less exact there.")

(defparameter +floating-minimum-size+ 64
  "The smallest a drag may make a floating window, in both directions.

A window smaller than this has no title area left to grab and nothing to read, so a drag
stops here rather than at a sliver.")

(defun frame-stack-index (compositor frame)
  "Where FRAME's shown client sits in COMPOSITOR's scene, or NIL when it is not on screen.

The index is the position in the scene root's child list, so a later (higher) number is a
window drawn over an earlier one.  A frame with no shown client, a client whose node is
hidden, and a frame that has not been drawn yet have no index: they cannot be hit by a
press, because there are no pixels there to hit (D249)."
  (let* ((scene (cf:compositor-scene compositor))
         (children (and scene (scene:node-children (scene:scene-root scene))))
         (client (frame-shown-client frame))
         (node (and client (cf:surface-scene-node client))))
    (when (and children node (scene:node-visible-p node))
      (position node children))))

(defun floating-frame-at (compositor x y)
  "The floating frame under (X, Y), as a plist, or NIL.

Only the selected group of each region is on screen, so only those groups are searched.
The rectangles are the ones WORKSPACE-FRAME-RECTS reports, so the press lands where the
window is drawn.  A frame floats when it is in the group's FLOATING list or when the
group's layout floats -- the :floating layout has frames of its own too, even though they
remain leaves of the tree.  The frame drawn highest in the scene wins when two overlap; a
maximized frame is left alone, because its rectangle is not where its pixels are."
  (let ((best nil) (best-index -1))
    (dolist (output (compositor-outputs compositor))
      (dolist (region (region-leaves (first (output-regions output))))
        (let ((group (region-selection region)))
          (when group
            (dolist (entry (workspace-frame-rects group
                                                  (region-x region)
                                                  (region-y region)
                                                  (region-width region)
                                                  (region-height region)))
              (destructuring-bind (frame frame-x frame-y frame-width frame-height) entry
                (when (and (workspace-floating-frame-p group frame)
                           (not (frame-maximized-p frame))
                           (<= frame-x x (+ frame-x frame-width))
                           (<= frame-y y (+ frame-y frame-height)))
                  (let ((index (frame-stack-index compositor frame)))
                    (when (and index (> index best-index))
                      (setf best (list :frame frame :group group :region region
                                       :rect (list frame-x frame-y frame-width frame-height))
                            best-index index))))))))))
    best))

(defun floating-edges (rect x y)
  "The edges or corner of RECT the pointer at (X, Y) is close enough to resize from.

Returns a list of :LEFT, :RIGHT, :TOP and :BOTTOM; two of them is a corner.  The empty
list means the press moves the window instead.  A window narrower than twice the
tolerance matches both of its edges, which is harmless: the drag then resizes the whole
width."
  (destructuring-bind (rect-x rect-y width height) rect
    (let ((edges '()))
      (when (<= (abs (- x rect-x)) +floating-resize-tolerance+)
        (push :left edges))
      (when (<= (abs (- x (+ rect-x width))) +floating-resize-tolerance+)
        (push :right edges))
      (when (<= (abs (- y rect-y)) +floating-resize-tolerance+)
        (push :top edges))
      (when (<= (abs (- y (+ rect-y height))) +floating-resize-tolerance+)
        (push :bottom edges))
      (nreverse edges))))

(defclass floating-grab (cf.grab:grab)
  ((frame :initarg :frame :reader floating-grab-frame)
   (group :initarg :group :reader floating-grab-group)
   (region :initarg :region :reader floating-grab-region)
   (compositor :initarg :compositor :reader floating-grab-compositor)
   ;; :MOVE when the press was inside the window, :RESIZE when it was on an edge.
   (mode :initarg :mode :reader floating-grab-mode)
   (edges :initarg :edges :initform nil :reader floating-grab-edges)
   (start-x :initarg :start-x :reader floating-grab-start-x)
   (start-y :initarg :start-y :reader floating-grab-start-y)
   ;; The rectangle the drag started from, so the movement is applied to it each time
   ;; rather than accumulated: a lost motion event cannot leave the window drifting.
   (origin-rect :initarg :origin-rect :reader floating-grab-origin-rect)
   ;; The elastic-sheet state when drag physics is on, or NIL for a rigid drag.
   (physics :initform nil :accessor floating-grab-physics))
  (:documentation
   "A drag of one floating window: its position when the press was inside it, its size
when the press was on an edge.

The grab writes the frame's rectangle and lays the screen out again, so the window's
place is model state that the next layout pass agrees with -- the same contract a
boundary drag has with a ratio.  There is nothing to commit on release: the rectangle
is the state.  It is not written to the state file, so a restart cascades the window
again (D156)."))

(defun move-floating-rect (rect dx dy region)
  "RECT moved by (DX, DY) on REGION, kept inside the region."
  (destructuring-bind (x y width height) rect
    (clamp-frame-rect (list (+ x dx) (+ y dy) width height)
                      (region-x region) (region-y region)
                      (region-width region) (region-height region))))

(defun resize-floating-rect (rect edges dx dy region)
  "RECT resized from EDGES by (DX, DY), with the opposite edges held still.

The edge or edges the drag started on follow the pointer; the others stay where they
were, so dragging the left edge moves the left side under the hand and lets the right
side alone.  The result stays inside REGION and no side goes below
+FLOATING-MINIMUM-SIZE+.  A drag that cannot move a side as far as the pointer asks
stops that side at the limit and lets the other axis keep following."
  (destructuring-bind (x y width height) rect
    (let* ((left (region-x region))
           (top (region-y region))
           (right (+ left (region-width region)))
           (bottom (+ top (region-height region)))
           (new-x x) (new-y y) (new-width width) (new-height height))
      (when (member :left edges)
        (setf new-x (max left (min (+ x dx) (+ x width (- +floating-minimum-size+))))
              new-width (- (+ x width) new-x)))
      (when (member :right edges)
        (setf new-width (max +floating-minimum-size+
                             (min (+ width dx) (- right x)))))
      (when (member :top edges)
        (setf new-y (max top (min (+ y dy) (+ y height (- +floating-minimum-size+))))
              new-height (- (+ y height) new-y)))
      (when (member :bottom edges)
        (setf new-height (max +floating-minimum-size+
                              (min (+ height dy) (- bottom y)))))
      (list new-x new-y new-width new-height))))

(defmethod cf.grab:grab-motion ((grab floating-grab) x y)
  "Move or resize the floating frame GRAB holds, and lay the screen out again."
  (let* ((rect (floating-grab-origin-rect grab))
         (dx (- x (floating-grab-start-x grab)))
         (dy (- y (floating-grab-start-y grab)))
         (region (floating-grab-region grab))
         (moved (if (eq (floating-grab-mode grab) :move)
                    (move-floating-rect rect dx dy region)
                    (resize-floating-rect rect (floating-grab-edges grab)
                                          dx dy region))))
    (setf (frame-rect (floating-grab-frame grab)) moved)
    (let ((*animate-layout-changes* nil))
      (apply-layout (floating-grab-compositor grab)))
    (let ((physics (floating-grab-physics grab)))
      (when (and physics (eq (floating-grab-mode grab) :move))
        (physics-pointer-move physics x y moved)))))

(defun begin-floating-grab (compositor floating x y &key mode (edges nil edges-supplied-p))
  "Start moving or resizing the window FLOATING describes, with the pointer at (X, Y).

A press within +FLOATING-RESIZE-TOLERANCE+ of an edge or corner resizes from it, and a
press anywhere else inside the window moves it.  MODE and EDGES are for a press on a
frame's own chrome: the title bar moves the window even at a point the tolerance would
call an edge, and a corner of the bar still resizes from its corner.  Returns the grab."
  (let* ((rect (getf floating :rect))
         (edges (if edges-supplied-p edges (floating-edges rect x y)))
         (mode (or mode (if edges :resize :move)))
         (grab (make-instance 'floating-grab
                              :frame (getf floating :frame)
                              :group (getf floating :group)
                              :region (getf floating :region)
                              :compositor compositor
                              :mode mode
                              :edges edges
                              :start-x x
                              :start-y y
                              :origin-rect rect)))
    (when (eq mode :move)
      (setf (floating-grab-physics grab)
            (drag-physics-state compositor
                                (getf floating :frame)
                                (getf floating :group)
                                (getf floating :region)
                                rect x y)))
    (cf:start-grab compositor grab)))

(defun floating-frame-of-client (compositor client)
  "The floating frame holding CLIENT, and the group and region it belongs to.

Returns three values: the frame, or NIL when the client is tiled or not placed; the
group; the region.  Every group of every region is searched, not only the selected
ones, because a client that asked to move is on screen but the model does not have to
agree about which group is showing to say where it lives."
  (dolist (output (compositor-outputs compositor))
    (dolist (region (region-leaves (first (output-regions output))))
      (dolist (group (coerce (region-groups region) 'list))
        (let ((frame (workspace-frame-of group client)))
          (when (and frame
                     (workspace-floating-frame-p group frame)
                     (not (frame-maximized-p frame)))
            (return-from floating-frame-of-client
              (values frame group region)))))))
  nil)

(defun frame-chrome-hit (compositor x y)
  "The topmost frame under (X, Y) and what a bare press on its chrome would do, or NIL.

Returns a plist (:frame FRAME :group GROUP :region REGION :rect RECT :mode MODE :edges
EDGES), or NIL when the point is on a client's pixels rather than on chrome the compositor
drew.  The bar of a frame is chrome: on a floating frame it moves the window, on a tiled
one it focuses it.  A floating frame's border and edge tolerance also resize it -- a
corner resizes even where it meets the bar.  Only the topmost frame under the point is
asked, so a bar behind another window is never pressed through it; a frame whose bar was
configured away and whose border is zero has no bare-press chrome at all, which keeps a
window with client-side decoration entirely the client's."
  (let ((best-frame nil) (best-group nil) (best-region nil) (best-rect nil)
        (best-index -1))
    (dolist (output (compositor-outputs compositor))
      (dolist (region (region-leaves (first (output-regions output))))
        (let ((group (region-selection region)))
          (when group
            (dolist (entry (workspace-frame-rects group
                                                  (region-x region)
                                                  (region-y region)
                                                  (region-width region)
                                                  (region-height region)))
              (destructuring-bind (frame frame-x frame-y frame-width frame-height) entry
                (let ((index (frame-stack-index compositor frame)))
                  (when (and index (frame-shown-client frame) (> index best-index)
                             (<= frame-x x (+ frame-x frame-width))
                             (<= frame-y y (+ frame-y frame-height)))
                    (setf best-frame frame
                          best-group group
                          best-region region
                          best-rect (list frame-x frame-y frame-width frame-height)
                          best-index index)))))))))
    (when best-frame
      (destructuring-bind (frame-x frame-y frame-width frame-height) best-rect
        (let* ((decoration (frame-drawing-decoration best-frame))
               (bar (frame-bar-rect decoration frame-x frame-y
                                    frame-width frame-height))
               (on-bar (and bar
                            (destructuring-bind (bar-x bar-y bar-width bar-height) bar
                              (and (<= bar-x x (+ bar-x bar-width))
                                   (< x (+ bar-x bar-width))
                                   (<= bar-y y (+ bar-y bar-height))
                                   (< y (+ bar-y bar-height))))))
               (floating (and (workspace-floating-frame-p best-group best-frame)
                              (not (frame-maximized-p best-frame))))
               (edges (and floating (floating-edges best-rect x y)))
               (chrome (or (decoration-bar-drawn-p decoration)
                           (plusp (decoration-border-width decoration))))
               (corner (and edges
                            (or (member :left edges) (member :right edges))
                            (or (member :top edges) (member :bottom edges))))
               (mode (cond ((and floating chrome corner) :resize)
                           (on-bar (if floating :move :focus))
                           ((and floating chrome edges) :resize)
                           (t nil))))
          (when mode
            (list :frame best-frame :group best-group :region best-region
                  :rect best-rect :mode mode :edges edges)))))))

(defun press-frame-chrome (compositor chrome x y)
  "Focus the frame CHROME names and start the drag its chrome promises; return true.

A press on any frame's bar gives its shown client the keyboard and raises it with its
popups.  A bar on a floating frame -- one in the group's floating list or one the
:floating layout keeps at its own rectangle -- also starts a move grab, so dragging the
bar carries the window; a corner or edge of such a frame starts a resize grab instead.
A tiled frame's bar only focuses it, because the arrangement owns where it sits (D158)."
  (let ((frame (getf chrome :frame))
        (group (getf chrome :group))
        (client (frame-shown-client (getf chrome :frame))))
    (when (and group client)
      (focus-client group client compositor))
    (when (member (getf chrome :mode) '(:move :resize))
      (begin-floating-grab compositor
                           (list :frame frame :group group
                                 :region (getf chrome :region)
                                 :rect (getf chrome :rect))
                           x y
                           :mode (getf chrome :mode)
                           :edges (getf chrome :edges))))
  t)

(defun coppice-compositor-of-grab (grab)
  "The coppice compositor owning GRAB, or NIL when another system's compositor does.

The framework's move and resize grabs are used by every compositor built on it --
tinywl, the framework's own tests -- so the write-back that ends a drag must answer only
for a compositor whose windows are coppice's regions and frames."
  (let ((compositor (cf.grab:grab-owner grab)))
    (and (typep compositor 'coppice-compositor) compositor)))

(defun client-of-node (node)
  "The surface drawn by scene NODE, or NIL when NODE is not a client's buffer."
  (and (typep node 'scene:buffer-node) (scene:buffer-node-surface node)))

(defun commit-floating-rect (compositor client rect)
  "Set the floating frame holding CLIENT to RECT, clamped inside its region, or do nothing.

This is how a drag that the framework ran ends in the model: the grab moved a scene node,
and a floating window's place is the frame's rectangle, so the node becomes the rectangle
rather than the next layout pass undoing the move.  A tiled client has no floating frame,
so nothing is committed and the layout pass is what puts it back where the arrangement
says.  Returns the frame it wrote, or NIL."
  (multiple-value-bind (frame group region) (floating-frame-of-client compositor client)
    (declare (ignore group))
    (when frame
      (setf (frame-rect frame)
            (clamp-frame-rect rect
                              (region-x region) (region-y region)
                              (region-width region) (region-height region))))))

(defmethod cf.grab:grab-ended :after ((grab cf.grab:move-grab) reason)
  "A client-requested move of a floating window becomes the frame's rectangle.

A client moves itself with xdg_toplevel.move from a title bar it drew, and the framework
runs that as a move grab on the scene node.  For a floating window the node's position is
not the state -- the frame's rectangle is -- so the drag is written back here; a tiled
window is arranged by its layout, which the layout pass restores.  The grab moves the
node, which draws the buffer, so the rectangle is recovered from the window geometry and
the frame's own chrome: a client-side decoration's shadow and the frame's border and bar
are all outside the rectangle the person dragged.  A move that was superseded commits
what it had done rather than losing it, so REASON is not consulted."
  (declare (ignore reason))
  (let ((compositor (coppice-compositor-of-grab grab))
        (node (cf.grab:grab-node grab)))
    (when compositor
      (let ((client (client-of-node node)))
        (when client
          (multiple-value-bind (frame group region)
              (floating-frame-of-client compositor client)
            (declare (ignore group region))
            (when frame
              (multiple-value-bind (content-x content-y) (client-visible-position client)
                (multiple-value-bind (left top)
                    (frame-content-insets (frame-drawing-decoration frame))
                  (let ((rect (frame-rect frame)))
                    (commit-floating-rect compositor client
                                          (list (- content-x left) (- content-y top)
                                                (third rect) (fourth rect))))))))))
      (apply-layout compositor)
      (update-cursor-shape compositor))))

(defmethod cf.grab:grab-ended :after ((grab cf.grab:resize-grab) reason)
  "A client-requested resize of a floating window becomes the frame's rectangle.

The size is the one the drag asked for, which the grab has already sent as a configure;
the client's own buffer may still be on its way, and the frame's rectangle is what the
next layout pass asks for.  Both numbers are window-geometry numbers, so the frame's
rectangle is the size plus the frame's own border and bar, placed from the window's
visible origin rather than its buffer's.  A tiled window is put back by the layout pass
as above."
  (declare (ignore reason))
  (let ((compositor (coppice-compositor-of-grab grab))
        (node (cf.grab:grab-node grab)))
    (when compositor
      (let ((client (client-of-node node)))
        (when client
          (multiple-value-bind (frame group region)
              (floating-frame-of-client compositor client)
            (declare (ignore group region))
            (when frame
              (multiple-value-bind (content-x content-y) (client-visible-position client)
                (multiple-value-bind (left top right bottom)
                    (frame-content-insets (frame-drawing-decoration frame))
                  (commit-floating-rect
                   compositor client
                   (list (- content-x left) (- content-y top)
                         (+ (cf.grab:resize-grab-requested-width grab) left right)
                         (+ (cf.grab:resize-grab-requested-height grab) top bottom)))))))))
      (apply-layout compositor)
      (update-cursor-shape compositor))))

;;; ---------------------------------------------------------------------------
;;; Nudging a floating window from the keyboard
;;
;; A pointer puts a window where the eye wants it; a key has to be told a direction and a
;; distance, and then it should be able to mean a line without counting pixels.  The
;; nudge is the same arithmetic the drag uses -- MOVE-FLOATING-RECT and
;; RESIZE-FLOATING-RECT -- so the two gestures cannot disagree about the floor, the region
;; or the opposite edges, and SNAP-EDGE adds the lines a key may land on: the region's
;; edge, another window's edge flush against it or in line with it, and a grid.
;; ---------------------------------------------------------------------------

(defparameter +floating-nudge-step+ 8
  "How far one key press moves or resizes a floating window, in pixels.

The same distance as +FLOATING-RESIZE-TOLERANCE+: a nudge reaches the edge the pointer
would call an edge, so a key and a hand agree about where a window is at the edge.")

(defun rect-edge (rect edge)
  "The coordinate of RECT's EDGE: its left or right X, its top or bottom Y."
  (destructuring-bind (x y width height) rect
    (ecase edge
      (:left x)
      (:right (+ x width))
      (:top y)
      (:bottom (+ y height)))))

(defun region-edge (region edge)
  "The coordinate of REGION's EDGE, on the same axis RECT-EDGE works in."
  (ecase edge
    (:left (region-x region))
    (:right (+ (region-x region) (region-width region)))
    (:top (region-y region))
    (:bottom (+ (region-y region) (region-height region)))))

(defun floating-neighbours (group frame region)
  "The rectangles of GROUP's frames other than FRAME, inside REGION.

A tiled frame's rectangle is the one the arrangement divides the region into and a
floating frame's is its own, so both are lines a nudged window can line up with.  FRAME
is left out because a window cannot snap to the place it is already in."
  (loop for (other x y width height)
          in (workspace-frame-rects group
                                    (region-x region) (region-y region)
                                    (region-width region) (region-height region))
        unless (eq other frame)
          collect (list x y width height)))

(defun neighbour-lines (rects edge)
  "The coordinates RECTS offer a window's EDGE: flush against each, and in line with each.

A window moving right meets a neighbour with its right edge at the neighbour's left; a
window further along has its right edge at the neighbour's right.  Both are what a
person means by being in line with that one, so both are candidates, and the other axis
reads the same way for the top and bottom edges."
  (loop for (x y width height) in rects
        append (ecase edge
                 ((:left :right)
                  (let ((left x) (right (+ x width)))
                    (if (eq edge :left) (list right left) (list left right))))
                 ((:top :bottom)
                  (let ((top y) (bottom (+ y height)))
                    (if (eq edge :top) (list bottom top) (list top bottom)))))))

(defun nearest-reached-line (value before lines tolerance)
  "The nearest of LINES to VALUE, within TOLERANCE, that VALUE has come nearer than BEFORE.

BEFORE is the edge's coordinate when the gesture started, and LINES is a list of
coordinates the edge may land on.  Requiring the edge to have come nearer is what stops
a line being sticky: a step that moves a window off an edge lands one step away, which is
the tolerance, so a bare distance test would pull it back onto the line it just left.  A
line the window has passed over still qualifies, which is what snapping through a line
means: it lands on it rather than just short of it.  Returns NIL when no line is near
enough, which is distinct from a line that is exactly where the edge already is."
  (let ((best nil)
        (best-distance (1+ tolerance)))
    (dolist (line lines)
      (let ((distance (abs (- line value))))
        (when (and (<= distance tolerance)
                   (< distance (abs (- line before)))
                   (< distance best-distance))
          (setf best line best-distance distance))))
    best))

(defun grid-line (value origin step)
  "The line of a STEP grid, measured from ORIGIN, nearest VALUE."
  (+ origin (* step (round (- value origin) step))))

(defun snap-edge (rect before edge region neighbours grid)
  "Where EDGE of a nudged window lands, or NIL when it reached no line.

The lines are the region's own edge, another window's edges -- flush against one, or in
line with one -- and, when GRID is a step, the grid lines measured from the region's
origin.  A window's edge and the region's edge win over the grid: a window that has a
neighbour to line up with does, and the grid is what is left for one that has none."
  (let* ((value (rect-edge rect edge))
         (was (rect-edge before edge))
         (lines (cons (region-edge region edge)
                      (neighbour-lines neighbours edge))))
    (or (nearest-reached-line value was lines +floating-resize-tolerance+)
        (and grid
             (nearest-reached-line
              value was
              (list (grid-line value
                               (if (member edge '(:left :right))
                                   (region-x region)
                                   (region-y region))
                               grid))
              +floating-resize-tolerance+)))))

(defun floating-rect-inside-p (rect region)
  "True when RECT is at least +FLOATING-MINIMUM-SIZE+ and lies inside REGION."
  (destructuring-bind (x y width height) rect
    (and (>= width +floating-minimum-size+)
         (>= height +floating-minimum-size+)
         (<= (region-x region) x)
         (<= (region-y region) y)
         (<= (+ x width) (+ (region-x region) (region-width region)))
         (<= (+ y height) (+ (region-y region) (region-height region))))))

(defun snap-moved-rect (rect before edge region neighbours &key grid)
  "RECT translated so EDGE, which the nudge brought to a line, sits on it.

RECT is where the nudge put the window and BEFORE is where it was.  A move keeps the
window's size, so the whole rectangle shifts by the distance the edge still has to go,
and the result is clamped inside REGION again: a grid line just past the region's edge
is a place the window may not end up."
  (let* ((line (or (snap-edge rect before edge region neighbours grid)
                   (rect-edge rect edge)))
         (shift (- line (rect-edge rect edge))))
    (if (zerop shift)
        rect
        (destructuring-bind (x y width height) rect
          (if (member edge '(:left :right))
              (clamp-frame-rect (list (+ x shift) y width height)
                                (region-x region) (region-y region)
                                (region-width region) (region-height region))
              (clamp-frame-rect (list x (+ y shift) width height)
                                (region-x region) (region-y region)
                                (region-width region) (region-height region)))))))

(defun snap-resized-rect (rect before edge region neighbours &key grid)
  "RECT with EDGE on the nearest line it reached, the opposite side held where it is.

RECT is where the resize put the window and BEFORE is where it was, which is what says
whether the edge is arriving or leaving.  A resize moves one side, so only that side
changes: snapping the left edge moves the window's origin, and the right edge stays.  A
line that would make the window smaller than the least size, or push it out of the
region, is not taken: the resize has already stopped at that limit and snapping must not
undo it."
  (let ((line (or (snap-edge rect before edge region neighbours grid)
                  (rect-edge rect edge))))
    (if (= line (rect-edge rect edge))
        rect
        (destructuring-bind (x y width height) rect
          (let ((snapped (ecase edge
                           (:left (list line y (- (+ x width) line) height))
                           (:right (list x y (- line x) height))
                           (:top (list x line width (- (+ y height) line)))
                           (:bottom (list x y width (- line y))))))
            (if (floating-rect-inside-p snapped region)
                snapped
                rect))))))

(defun direction-edge (direction)
  "The edge of a rectangle that DIRECTION names.

A command is told :UP and :DOWN, which is how a person says where a window goes; a
rectangle has a top and a bottom, which is what the geometry and the snapping work in.
This is the one place the two vocabularies meet."
  (ecase direction
    (:left :left)
    (:right :right)
    (:up :top)
    (:down :bottom)))

(defun focused-floating-frame (&optional (compositor *compositor*))
  "The floating frame the focused client is in, its region, and its group, or NIL.

Three values: the frame, or NIL when the focused client is tiled or there is none; the
region the frame is clamped to; and the group it belongs to.  Keyboard focus is what says
which window a key means, so a key that nudges a floating window works on the window the
person is looking at rather than on whichever floating window a pointer touched last, and
the group is what says which other windows it can line up with."
  (multiple-value-bind (frame group region)
      (floating-frame-of-client compositor
                                (first (cf:compositor-focus-stack compositor)))
    (when frame (values frame region group))))

(defun floating-frame-current-rect (group frame region)
  "The rectangle GROUP's layout currently draws FRAME with, as (X Y WIDTH HEIGHT).

A frame that has only just joined a :floating layout may have no FRAME-RECT yet and is
still cascaded on screen; this asks WORKSPACE-FRAME-RECTS, which the drawing also reads,
so a key that nudges the window starts from the pixels the person is looking at."
  (let ((entry (find frame
                     (workspace-frame-rects group
                                            (region-x region) (region-y region)
                                            (region-width region) (region-height region))
                     :key #'first :test #'eq)))
    (when entry (rest entry))))

(defun move-floating (direction &key (step +floating-nudge-step+) (snap t) grid
                                  (compositor *compositor*))
  "Move the focused floating window STEP pixels in DIRECTION and return its rectangle.

DIRECTION is :LEFT, :RIGHT, :UP or :DOWN, and STEP is a whole number of pixels.  The
window moves by translating, so its size is untouched, and it stays inside its region
however far it is nudged.  With SNAP true -- the default -- a window that comes within
+FLOATING-RESIZE-TOLERANCE+ of the region's edge, or of another window's edge, lands on
that line while moving towards it: flush against a neighbour, or in line with one, so one
key press can mean flush against that window without the person counting pixels.  GRID, a
whole number of pixels, adds a grid, measured from the region's origin, for a window with
no neighbour to line up with; a window edge and the region's edge win over it.  SNAP NIL
moves by exactly STEP, every time.  The region is the one the window already lives in, not
the focused region, because a floating window cannot be pushed out of the region that
holds it.

Returns the rectangle the window now has, or NIL when the focused client is not a
floating window, so a binding that moves one is harmless while a tile has the focus."
  (multiple-value-bind (frame region group) (focused-floating-frame compositor)
    (let ((before (and frame (or (frame-rect frame)
                                 (floating-frame-current-rect group frame region)))))
      (when before
        (let* ((dx (ecase direction (:left (- step)) (:right step) ((:up :down) 0)))
               (dy (ecase direction (:up (- step)) (:down step) ((:left :right) 0)))
               (moved (move-floating-rect before dx dy region))
               (rect (if snap
                         (snap-moved-rect moved before (direction-edge direction) region
                                          (floating-neighbours group frame region)
                                          :grid grid)
                         moved)))
          (setf (frame-rect frame) rect)
          (apply-layout compositor)
          rect)))))

(defun resize-floating (direction &key (step +floating-nudge-step+) (snap t) grid
                                     (compositor *compositor*))
  "Grow the focused floating window STEP pixels towards DIRECTION and return its rect.

DIRECTION names the edge that moves -- :LEFT, :RIGHT, :UP or :DOWN -- so the opposite
edges stay where they are, which is the same gesture the pointer makes from an edge.  A
negative STEP shrinks from that edge, so (RESIZE-FLOATING :LEFT :STEP -20) pulls the
left side in by twenty pixels.  The region, the smallest size and the snapping are the
same as MOVE-FLOATING's, applied to the edge that moved: a resize may land flush against
another window, in line with one, or on the grid GRID names.

Returns the rectangle the window now has, or NIL when the focused client is not a
floating window."
  (multiple-value-bind (frame region group) (focused-floating-frame compositor)
    (let ((before (and frame (or (frame-rect frame)
                                 (floating-frame-current-rect group frame region)))))
      (when before
        (let* ((dx (ecase direction (:left (- step)) (:right step) ((:up :down) 0)))
               (dy (ecase direction (:up (- step)) (:down step) ((:left :right) 0)))
               (resized (resize-floating-rect before (list (direction-edge direction))
                                              dx dy region))
               (rect (if snap
                         (snap-resized-rect resized before (direction-edge direction) region
                                            (floating-neighbours group frame region)
                                            :grid grid)
                         resized)))
          (setf (frame-rect frame) rect)
          (apply-layout compositor)
          rect)))))

;;; ---------------------------------------------------------------------------
;;; What the pointer looks like
;;;
;; A ring around a line or a window edge is a promise about the next press, so the picture
;; is chosen from the same hit tests the press uses: no second idea of where a boundary is.
;; ---------------------------------------------------------------------------

(defun cursor-shape-at (compositor x y)
  "The shape the pointer should have at (X, Y): the gesture under it, or :ARROW.

A floating window is over the tiles, so its edges are asked first: a corner is a diagonal
arrow, one edge its axis, and the body of the window the four-way move arrow.  A boundary
line is a resize arrow on its axis.  Anything else is the arrow, because the press there
belongs to the client."
  (let ((floating (floating-frame-at compositor x y)))
    (if floating
        (cursor-shape-for-edges (floating-edges (getf floating :rect) x y))
        (let ((boundary (boundary-at compositor x y)))
          (if boundary
              (cursor-shape-for-axis (getf boundary :axis))
              :arrow)))))

(defun update-cursor-shape (compositor)
  "Show the shape the gesture under the pointer would use, and return it.

With the drag modifier held the shape is the one CURSOR-SHAPE-AT finds -- a floating
window's body or edges, or a boundary line.  Without it only the chrome the compositor
drew can promise a press: a floating frame's bar is the move arrow and its border or edge
its resize arrow, while the client's own pixels stay the client's, so the arrow is the
honest shape there (D159).  Nothing under the pointer is the arrow."
  (let* ((x (cf:compositor-cursor-x compositor))
         (y (cf:compositor-cursor-y compositor)))
    (set-cursor-shape
     (if (drag-modifier-p compositor)
         (cursor-shape-at compositor x y)
         (let ((chrome (frame-chrome-hit compositor x y)))
           (cond ((null chrome) :arrow)
                 ((eq (getf chrome :mode) :resize)
                  (cursor-shape-for-edges (getf chrome :edges)))
                 ((eq (getf chrome :mode) :move) :move)
                 (t :arrow))))
     compositor)))

(defmethod cf:on-pointer-motion ((compositor coppice-compositor))
  "A motion over a boundary or a floating edge shows what the press would do.

The shape is decided before the seat hears the motion, so the picture and the hit test
that a press would use are the same arithmetic.  The keys decide the modifier, and a
modifier pressed while the pointer rests does not reach here: the shape changes on the
next motion, which is the event a person produces before pressing anyway."
  (update-cursor-shape compositor))

(defmethod cf.grab:grab-motion :before ((grab boundary-grab) x y)
  "A boundary drag keeps its arrow while the button is down, modifier or no modifier."
  (declare (ignore x y))
  (set-cursor-shape (cursor-shape-for-axis (getf (boundary-grab-boundary grab) :axis))
                    (boundary-grab-compositor grab)))

(defmethod cf.grab:grab-motion :before ((grab floating-grab) x y)
  "A floating drag keeps the shape it started with: the move arrow or the corner's."
  (declare (ignore x y))
  (set-cursor-shape (if (eq (floating-grab-mode grab) :move)
                        :move
                        (cursor-shape-for-edges (floating-grab-edges grab)))
                    (floating-grab-compositor grab)))

(defmethod cf.grab:grab-ended :after ((grab boundary-grab) reason)
  "When a boundary drag ends, the pointer goes back to what it is over now.

The release is consumed by the grab, so ON-POINTER-BUTTON never sees it; this is where
the arrow, or the shape the pointer would have without a drag, comes back."
  (declare (ignore reason))
  (update-cursor-shape (boundary-grab-compositor grab)))

(defmethod cf.grab:grab-ended :after ((grab floating-grab) reason)
  "A floating drag's release settles a physics sheet and asks the pointer what it is over."
  (declare (ignore reason))
  (physics-release (floating-grab-physics grab))
  (update-cursor-shape (floating-grab-compositor grab)))

(defmethod cf:on-pointer-button ((compositor coppice-compositor) button state)
  "A press on a tab or a frame's chrome chooses it; a drag moves or resizes a floating window.

A press on a tab is the bar's: it selects the client whose tab it landed on, whether or
not a modifier is held, because the bar is chrome rather than a client's pixels.  A press
on a frame's title bar focuses its window and raises it, and on a floating window starts a
drag that moves it -- that gesture needs no modifier because the bar is the compositor's
own chrome.  A press on a floating frame's border or edge resizes it without a modifier
too.  With the drag modifier held, the whole floating frame -- one in the group's floating
list or one the :floating layout keeps at its own rectangle -- moves, or resizes within
eight pixels of an edge, and a boundary line behind it resizes the two sides; the floating
window is drawn over the tiles, so it hears the press before a line behind it does.  The
press that starts a drag is consumed, and so is the release: the grab owns the pointer
until then, which is why a client never sees a press it should not act on.  A press on a
client's pixels without the modifier takes the framework's path -- focus what is under the
pointer and let the client hear the click.  A drag-and-drop in flight owns the pointer,
so the press belongs to the drag that is carrying something."
  ;; A press on a tab is chrome's, before any gesture: it chooses the tab the pointer
  ;; names, the same operation a key does, and the client never sees the click.
  (when (and (eq button :left) (eq state :pressed)
             (not (srv:data-drag-active-p (cf:compositor-seat compositor))))
    (multiple-value-bind (frame client)
        (tab-at compositor (cf:compositor-cursor-x compositor)
                (cf:compositor-cursor-y compositor))
      (when frame
        (select-tab frame client compositor)
        (return-from cf:on-pointer-button t))))
  (prog1
      (if (and (eq button :left) (eq state :pressed)
               (not (srv:data-drag-active-p (cf:compositor-seat compositor))))
          (let* ((x (cf:compositor-cursor-x compositor))
                 (y (cf:compositor-cursor-y compositor))
                 (modified (drag-modifier-p compositor))
                 (floating (floating-frame-at compositor x y))
                 (chrome (and (not modified) (frame-chrome-hit compositor x y))))
            (cond
              ((and modified floating)
               (begin-floating-grab compositor floating x y)
               t)
              ((and modified (not floating))
               (let ((boundary (boundary-at compositor x y)))
                 (if boundary
                     (progn (begin-boundary-grab compositor boundary x y) t)
                     (call-next-method))))
              (chrome
               (press-frame-chrome compositor chrome x y))
              (t (call-next-method))))
          (call-next-method))
    ;; A press can change the keyboard focus without going through any command: the
    ;; framework's click-to-focus runs inside CALL-NEXT-METHOD, and a command is not on
    ;; that path.  Both answers the focus has are resolved again here, where every press
    ;; passes: the group's focused client, which is what a command acts on, and the
    ;; chrome, which is the focus's -- an active frame wears the active colours.  A press
    ;; the compositor took for itself changes no focus and costs one walk over the frames.
    (when (eq state :pressed)
      (sync-focused-window compositor)
      (sync-decorations compositor))
    ;; A release ends the drag, so the picture goes back to what the pointer is over now;
    ;; a press that started a drag keeps the shape it started with.
    (when (eq state :released)
      (update-cursor-shape compositor))))

(defun end-grab (&optional (compositor *compositor*))
  "End the pointer interaction COMPOSITOR is in and return true when one ended.

This is the command a binding gives a drag a way out of, because the default bindings
leave Escape to the clients:
(define-key \"Super+Escape\" (end-grab)).  It ends any grab, not only a boundary drag, since
cancelling the mouse is what a person means by it."
  (and compositor (cf:end-active-grab compositor :reason :requested)))

;;; ---------------------------------------------------------------------------
;;; Configuring the drag gesture
;;; ---------------------------------------------------------------------------

(defun set-drag-modifier (modifier)
  "Set the modifier that turns a press into a drag: :super, :alt or :ctrl.

Returns the mask it installed.  The modifier is read by the press, the floating grab,
the boundary grab and the gesture cursor shape alike, so one call changes the whole
gesture."
  (let* ((compositor (config-compositor))
         (mask (drag-modifier-mask (config-keyword modifier))))
    (unless mask
      (error "~S is not a drag modifier; write :super, :alt or :ctrl" modifier))
    (setf (compositor-drag-modifier compositor) mask)
    mask))
