;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The overview: every group of every region as a tile, drawn over the screen.
;;;;
;;;; D146 made the overview a computed view -- OVERVIEW, OVERVIEW-FRAMES and the three
;;;; commands -- and left the drawing for later.  This is the drawing, and it keeps the
;;;; same rule: nothing is stored.  The tiles are computed from the model each time the
;;;; overview opens, so they cannot be stale; what is kept is only the overlay's nodes and
;;;; the selection, which are what a person is looking at.
;;;;
;;;; A tile is one (region, group) of one output: a group that is not selected is drawn
;;;; too, which is the point of an overview -- it is how a group of a region on the other
;;;; side of a split is reached without switching to it first.  Inside a tile the group's
;;;; own arrangement is scaled into the tile, so the picture says how the group arranges,
;;;; not only that it exists.
;;;;
;;;; The overlay is the framework's: a second root above every window and below the cursor,
;;;; never hit-tested.  Its background is opaque, so the windows under it are culled out of
;;;; the frame rather than painted over, and no window policy has to know it is up.  Keys
;;;; and the pointer reach it through the seams the framework already has for a modal
;;;; overlay (SWITCHER-KEY, ON-POINTER-BUTTON, ON-POINTER-MOTION), which is why the
;;;; overview can be modal without a new protocol.
;;;;
;;;; The pictures are snapshots: taken once, when the overview opens, at the size they are
;;;; drawn at.  A live thumbnail is the wrong answer for the reason cf.switcher records --
;;;; a client repaints when it likes, so the panel would repaint with it -- and a second
;;;; reason besides: a drag can carry a client to another tile, and the picture of it should
;;;; be the picture the person picked up.

(in-package #:cl-user)

(in-package #:rattoon)

;;; ---------------------------------------------------------------------------
;;; What it looks like
;;; ---------------------------------------------------------------------------

(defparameter +overview-background-colour+ #xFF101010
  "The sheet the tiles are drawn on: opaque, so the windows under it are culled, not painted over.")

(defparameter +overview-tile-colour+ #xFF1C1C1C
  "A tile's own rectangle, a shade above the sheet so the tile's extent is visible.")

(defparameter +overview-frame-colour+ #xFF4A4A4A
  "A frame's rectangle, drawn under its picture and left showing as a one-pixel border.

An empty frame is this rectangle and nothing else, which is what makes an empty slot read
as a place rather than as a gap.")

(defparameter +overview-label-colour+ #xFFB8B8B8
  "Tile labels: which region and group the tile is.")

(defparameter +overview-highlight-colour+ #xFF3A5F8A
  "The ring around the entry the keyboard would choose.")

(defparameter +overview-drop-colour+ #xFF8A6A2A
  "The ring around the frame a drag would drop into, when it is not also the selection.")

(defparameter +overview-close-colour+ #xFFB04040
  "The small box that closes a window, in the corner of its picture.")

(defparameter +overview-frame-title-colour+ #xFFE8E8E8
  "A frame's title, drawn over its picture or in its own tab.")

(defparameter +overview-ghost-colour+ #xFF2E4A2E
  "The footprint of the window a drag is carrying, drawn under the pointer.

A rectangle rather than a picture: a snapshot taken per motion would add a node to the
overlay, and a changed draw-list order is a full repaint by definition (D161).  The
drop ring still says where it would land; the ghost says what is being carried.")

(defparameter +overview-tab-height+ 8
  "The height of a stacked frame's tab strip, in layout pixels, when the frame can hold one.

Eight is a 5x7 font and a pixel of space, and a frame shorter than three strips gets none:
a strip that covers the picture would be worse than the picture.")

(defparameter +overview-gap+ 8
  "Layout pixels between two tiles and between the grid and the screen's edge.")

(defparameter +overview-label-height+ 12
  "Layout pixels at the top of a tile, where its label goes.")

(defparameter +overview-highlight-border+ 2
  "Layout pixels of ring drawn round the selected frame, so the picture does not cover it.")

(defparameter +overview-close-size+ 8
  "The side of the close box, in layout pixels.")

(defparameter +overview-drag-threshold+ 4
  "How far the pointer must move with a button down before a click becomes a drag.

A press that never leaves its own pixel is a click -- a hand is not that steady -- and a
press that moves further is carrying the window somewhere.")

(defparameter +overview-minimum-frame-size+ 6
  "A frame smaller than this in either direction is not drawn and does not take a press.

At a grid of many groups a frame can be two pixels wide, and two pixels of picture is a
smudge that would eat the presses meant for the tile.")

;;; ---------------------------------------------------------------------------
;;; The grid
;;; ---------------------------------------------------------------------------

(defun overview-grid (count width height)
  "The columns and rows a grid of COUNT tiles uses inside WIDTH x HEIGHT, as two values.

The grid follows the screen's shape: a wider screen gets more columns than rows, so four
groups on a 16:9 screen are two by two rather than four in a row.  The ideal column count is
rounded rather than rounded up -- rounding up turns four tiles into three columns and two rows
with two holes in it -- and then it is nudged one either way when a neighbouring count divides
the tiles exactly, because a grid with no holes in it is worth a slightly less square tile: nine
groups are three by three rather than four by three with three empty cells.

A count or a screen of zero answers one tile, so a caller never divides by a grid it does not
have."
  (if (or (not (plusp count)) (not (plusp width)) (not (plusp height)))
      (values 1 1)
      (let* ((ideal (max 1 (round (sqrt (* count (/ (float width)
                                                    (float height)))))))
             (columns (or (loop for candidate in (list ideal (1- ideal) (1+ ideal))
                                when (and (plusp candidate) (zerop (mod count candidate)))
                                  return candidate)
                          ideal))
             (columns (max 1 (min count columns))))
        (values columns (ceiling count columns)))))

(defun overview-tile-rects (count width height &key (gap +overview-gap+))
  "COUNT equal tile rectangles filling WIDTH x HEIGHT, in row order, as (X Y WIDTH HEIGHT).

The grid is centred by construction -- the margin is the same GAP on every side and
between every pair -- and the tiles are as large as that leaves.  A remainder of a few
pixels goes to the right and bottom margins rather than to one oversized tile, because a
grid whose last tile is wider than the others reads as a mistake."
  (multiple-value-bind (columns rows) (overview-grid count width height)
    (let* ((inner-width (max 1 (- width (* 2 gap) (* gap (1- columns)))))
           (inner-height (max 1 (- height (* 2 gap) (* gap (1- rows)))))
           (tile-width (max 1 (floor inner-width columns)))
           (tile-height (max 1 (floor inner-height rows))))
      (loop for index below count
            for column = (mod index columns)
            for row = (floor index columns)
            collect (list (+ gap (* column (+ tile-width gap)))
                          (+ gap (* row (+ tile-height gap)))
                          tile-width tile-height)))))

(defun overview-fit (region-width region-height box-width box-height)
  "The scale and offset that fit REGION-WIDTH x REGION-HEIGHT inside a box, as three values.

The scale, then the X and Y of the region's top-left corner inside the box.  The region
keeps its shape and is centred, and it is never blown up past its own size: a tile larger
than the region it shows would turn a small arrangement into a blurry one, and the tiles
of a grid are usually smaller than the region anyway."
  (let* ((scale (min 1.0
                     (/ (float (max 1 box-width)) (max 1 region-width))
                     (/ (float (max 1 box-height)) (max 1 region-height))))
         (width (round (* region-width scale)))
         (height (round (* region-height scale))))
    (values scale
            (floor (- box-width width) 2)
            (floor (- box-height height) 2))))

;;; ---------------------------------------------------------------------------
;;; The tiles
;;; ---------------------------------------------------------------------------

(defun overview-label (output region group multiple-output-p)
  "The label of a tile: the region and the group, and the output when there is more than one.

A name is the region's or the group's own, and a region or a group made by a command may
have none; the placeholder says so rather than leaving the tile anonymous."
  (let ((region-name (or (region-name region) "region"))
        (group-name (or (workspace-name group) "?")))
    (if multiple-output-p
        (format nil "~A ~A/~A" (or (output-name output) "output") region-name group-name)
        (format nil "~A/~A" region-name group-name))))

(defun overview-close-rect (rect size bar)
  "The close box in RECT, SIZE pixels square, or NIL when RECT is too small for one.

SIZE is the frame's scaled share of +OVERVIEW-CLOSE-SIZE+, so the box is 2 or 3 pixels in a
dense grid instead of an eight-pixel square that fills the bar it sits in.  BAR, when the
frame draws one, is where the box goes -- inset from its right end and centred in it, which
is where a title bar's own control would be; a frame with no bar puts the box in the
picture's corner.  A box on a four-pixel picture would be all box, so a frame too small to
hold one gets none and a press there is a press on the picture."
  (destructuring-bind (x y width height) rect
    (when (and (>= width (* 3 size)) (>= height (* 2 size)))
      (if bar
          (destructuring-bind (bar-x bar-y bar-width bar-height) bar
            (list (+ bar-x (- bar-width size 1))
                  (+ bar-y (max 0 (floor (- bar-height size) 2)))
                  size size))
          (list (+ x (- width size)) y size size)))))

(defun overview-bar-font (decoration bar-height)
  "The font a frame's title is drawn with in the overview, or NIL.

A bar is scaled with its frame, so its text is too: the size in the decoration's own font
description, times the share of the bar that survived the scaling, in the decoration's own
family.  A title scaled with the picture is a smudge at a dense grid and a name at a sparse
one, which is what the screen would look like from the same distance; the alternative -- a
legible font at a fixed size -- is text that covers most of a small bar.

NIL when the bar is too short for a font at all, and NIL when the description has no size to
scale, so a caller that gets NIL draws no title rather than a wrongly sized one."
  (let* ((description (decoration-bar-font decoration))
         (space (and description (position #\Space description :from-end t))))
    (when space
      (let ((family (subseq description 0 space))
            (size (parse-integer description :start (1+ space) :junk-allowed t))
            (bar (decoration-bar-height decoration)))
        (when (and size (plusp size) (plusp bar) (>= bar-height 3))
          (format nil "~A ~D" family
                  (max 1 (round (* size bar-height) bar))))))))

(defun overview-frame-title (client)
  "CLIENT's title, or NIL when it has none to show."
  (let ((title (and client (surface-title client))))
    (and title (plusp (length title)) title)))

(defun overview-tab-rects (rect clients shown)
  "One segment per client of a stacked frame, along the bottom of RECT, or NIL.

The strip is where a tab is visible and clickable: the shown client's segment is marked so
the picture above it reads as that client's, and a press on another segment chooses that
client.  A frame with one client has nothing to choose and gets no strip; a frame too small
or too narrow for a readable one gets none either, for the same reason a frame that scaled
away is not drawn."
  (destructuring-bind (x y width height) rect
    (let ((count (length clients))
          (strip (min +overview-tab-height+ (floor height 3))))
      (when (and (> count 1) (>= strip 4) (>= width (* 2 count)))
        (loop for client in clients
              for index from 0
              for left = (+ x (floor (* index width) count))
              for right = (+ x (floor (* (1+ index) width) count))
              collect (list :client client
                            :rect (list left (+ y (- height strip))
                                        (max 1 (1- (- right left))) strip)
                            :shown (eq client shown)))))))

(defun overview-tile-frames (region content rects)
  "The frames of RECTS placed inside CONTENT, one plist per frame.

RECTS is what WORKSPACE-FRAME-RECTS answers -- (FRAME X Y WIDTH HEIGHT) in the region's
coordinates -- and CONTENT is the part of the tile below the label.  Each plist holds the
frame, its rectangle in output coordinates, the content rectangle inside its chrome, the
bar it draws when its decoration draws one, the live clients of its stack, the client that
is its tab, and the close box, if the frame is big enough for one.

The arrangement is scaled rather than re-laid out: the group's own policy decided where its
frames are, and a picture that rearranged them would be a second opinion about the same
group."
  (destructuring-bind (box-x box-y box-width box-height) content
    (multiple-value-bind (scale offset-x offset-y)
        (overview-fit (region-width region) (region-height region)
                      box-width box-height)
      ;; The frame's chrome is scaled with the frame, which is what makes the picture
      ;; agree with the screen: a bar 26 pixels high on the screen is its own share of 26
      ;; in the tile, the client's rectangle is the one below it, and a decoration that
      ;; draws no bar leaves one rectangle with no band for a title to sit in.
      (flet ((place (rect-x rect-y rect-width rect-height)
               (list (+ box-x offset-x (round (* scale (- rect-x (region-x region)))))
                     (+ box-y offset-y (round (* scale (- rect-y (region-y region)))))
                     (round (* scale rect-width))
                     (round (* scale rect-height)))))
        (loop for (frame frame-x frame-y frame-width frame-height) in rects
              for rect = (place frame-x frame-y frame-width frame-height)
              for decoration = (frame-drawing-decoration frame)
              for content-rect = (multiple-value-bind (x y width height)
                                     (frame-content-rect decoration frame-x frame-y
                                                         frame-width frame-height)
                                   (place x y width height))
              for bar = (let ((bar (frame-bar-rect decoration frame-x frame-y
                                                  frame-width frame-height)))
                          (and bar (apply #'place bar)))
              for close-size = (max 2 (round (* +overview-close-size+ scale)))
              ;; A frame that scaled away is left out rather than drawn as a sliver: it
              ;; could not be identified, so it could not be chosen on purpose.
              when (and (>= (third rect) +overview-minimum-frame-size+)
                        (>= (fourth rect) +overview-minimum-frame-size+))
                collect (let ((clients (remove-if-not #'live-window-p (frame-stack frame)))
                              (shown (frame-shown-client frame)))
                          (list :frame frame
                                :rect rect
                                :content content-rect
                                :bar bar
                                :clients clients
                                :shown shown
                                :title (overview-frame-title shown)
                                :title-font (and bar
                                                 (overview-bar-font decoration
                                                                    (fourth bar)))
                                :tabs (overview-tab-rects rect clients shown)
                                :close (and clients
                                            (overview-close-rect rect close-size
                                                                 bar)))))))))

(defun overview-tile (output region group rect index multiple-output-p)
  "TILE for GROUP of REGION on OUTPUT, drawn in RECT; INDEX is the tile's place in the grid.

Returns a plist of the output, the region, the group, the label, the tile's own rectangle,
its frames, and its entries -- one per live client, in the order a key visits them."
  (destructuring-bind (x y width height) rect
    (let* ((frames (overview-tile-frames
                    region
                    (list x (+ y +overview-label-height+)
                          width (max 1 (- height +overview-label-height+)))
                    (workspace-frame-rects group
                                           (region-x region) (region-y region)
                                           (region-width region) (region-height region))))
           (entries (loop for frame in frames
                          append (loop for client in (getf frame :clients)
                                       collect (list :tile index
                                                     :client client
                                                     :region region
                                                     :group group
                                                     :frame (getf frame :frame)
                                                     :rect (getf frame :rect))))))
      (list :output output :region region :group group :index index
            :label (overview-label output region group multiple-output-p)
            :rect rect :frames frames :entries entries))))

(defun overview-layout (&optional (compositor *compositor*))
  "Every group of every region of COMPOSITOR as a tile, with its arrangement scaled into it.

Returns a plist of :WIDTH and :HEIGHT (the screen the grid covers), :TILES in output,
region and group order, and :ENTRIES, the clients of every tile in the order the keyboard
visits them.  Empty frames are in the tiles and not in the entries, because they are drop
targets rather than choices.

Nothing here is remembered: the tiles are the model's answer computed now, which is what
keeps an overview from disagreeing with the screen (D146)."
  (let* ((width (cf:compositor-width compositor))
         (height (cf:compositor-height compositor))
         (slots (loop for output in (compositor-outputs compositor)
                      nconc (loop for region in (region-leaves
                                                 (first (output-regions output)))
                                  nconc (loop for group across (region-groups region)
                                              collect (list output region group)))))
         (rects (overview-tile-rects (length slots) width height))
         (multiple-output-p (rest (compositor-outputs compositor)))
         (tiles (loop for (output region group) in slots
                      for rect in rects
                      for index from 0
                      collect (overview-tile output region group rect index
                                             multiple-output-p))))
    (list :width width :height height :tiles tiles
          :entries (loop for tile in tiles append (getf tile :entries)))))

;;; ---------------------------------------------------------------------------
;;; The view
;;; ---------------------------------------------------------------------------

(defstruct (overview-view (:constructor make-overview-view (compositor layout)))
  "One opening of the overview: its tiles, the selection and the overlay nodes it owns.

It exists only while the overview is up, and hiding it removes the nodes it added.  The
compositor holds it in COMPOSITOR-OVERVIEW and nothing else does.  POINTER is the press
in progress, as a plist of where it started, what it started on, and whether it has
moved far enough to be a drag.  GHOST is the footprint a drag carries under the pointer."
  (compositor nil :read-only t)
  (layout nil :read-only t)
  (index 0)
  ;; The overlay nodes each tile owns, in the grid's order, so an open/close
  ;; animation can slide the tiles without moving the background and the rings.
  (tile-nodes nil)
  (highlight nil)
  (drop nil)
  (ghost nil)
  (pointer nil))

;; A DEFSTRUCT has no per-slot documentation, so the accessors' docstrings are attached here.
(setf (documentation 'overview-view-index 'function)
      "The entry the overview's ring is on, as an index into its layout's entries."
      (documentation 'overview-view-layout 'function)
      "The grid the view drew: its tiles, each holding the entries it stands for."
      (documentation 'overview-view-ghost 'function)
      "The footprint node a drag carries under the pointer, hidden when nothing is dragged."
      (documentation 'overview-view-tile-nodes 'function)
      "The overlay nodes each tile owns, in the grid's order.")

(defun overview-view-selected (view)
  "The entry the overview's ring is on, or NIL when there is nothing to choose."
  (and view (nth (overview-view-index view) (getf (overview-view-layout view) :entries))))

;;; ---------------------------------------------------------------------------
;;; Drawing
;;; ---------------------------------------------------------------------------

(defun overview-add-rect (scene rect colour)
  "Put a filled RECT in COLOUR in SCENE's overlay and return the node."
  (destructuring-bind (x y width height) rect
    (scene:scene-add-overlay-node
     scene (scene:make-rect-node (max 1 width) (max 1 height) colour) :x x :y y)))

(defun overview-add-label (scene text x y width colour &key font)
  "Put TEXT at (X, Y), cut to WIDTH, in SCENE's overlay and return the node, or NIL.

FONT, when given, is a Pango description: the text is shaped at that size and ellipsised by
the shaper at WIDTH rather than cut for the bitmap font.  That is what a frame's title uses,
because its size belongs to the picture rather than to the font -- the tile is a smaller
screen, and the screen's title bar does not grow when the window does.

A label with no room left after the cut is not drawn: a single ellipsis says nothing that
the empty space does not."
  (let* ((cut (if font text (font:truncate-text text (max 1 width))))
         (node (if font
                   (scene:make-text-node cut :colour colour :font font
                                               :max-width (max 1 width))
                   (scene:make-text-node cut :colour colour))))
    (when (plusp (length cut))
      (scene:scene-add-overlay-node scene node :x x :y y))))

(defun overview-add-picture (scene compositor frame rect)
  "Put a snapshot of FRAME's tab into RECT, and return the node, or NIL when it has no pixels.

RECT is the frame's content rectangle -- inside its border and its bar, the rectangle the
client is configured to -- so the picture covers what the client owns and nothing the
frame draws: the bar above it keeps its title, and a frame whose decoration draws no bar
has its picture touching the border, which is what is on the screen.  The snapshot is
taken at the size the picture is drawn at, once, so drawing it later is a copy rather
than a resample.  A client with no drawable buffer -- or one that has gone between the
layout and this call -- leaves the frame's rectangle showing, which is the same picture
an empty frame has."
  (destructuring-bind (x y width height) rect
    (let ((client (getf frame :shown)))
      (when (and client (live-window-p client) (plusp width) (plusp height))
        (multiple-value-bind (octets pixel-width pixel-height)
            ;; The window, not its toplevel surface: a client that paints its page
            ;; into a sub-surface has a toplevel buffer that is chrome with a hole in
            ;; it, so a picture of one buffer is a bar over nothing (D245).
            (cf:snapshot-window
             client width height
             :scale (scene:scene-scale (cf:compositor-scene compositor))
             ;; The session's own renderer, because a dma-buf client's picture is
             ;; only drawable by the one that imported it; the reference renderer
             ;; refuses it, and that refusal used to take the whole draw with it.
             :renderer (cf:compositor-renderer compositor))
          (when octets
            (scene:scene-add-overlay-node
             scene (scene:make-snapshot-node octets pixel-width pixel-height
                                             width height)
             :x x :y y)))))))

(defun overview-add-tabs (scene frame)
  "Draw FRAME's tab strip, and return the number of tabs drawn.

The shown tab is the highlight colour, so the picture above it is the tab it names; the
others are the frame's own colour, which is what makes them read as tabs rather than as
part of the picture."
  (let ((tabs (getf frame :tabs)))
    (dolist (tab tabs)
      (overview-add-rect scene (getf tab :rect)
                         (if (getf tab :shown)
                             +overview-highlight-colour+
                             +overview-frame-colour+)))
    (length tabs)))

(defun overview-add-frame-title (scene frame)
  "Put FRAME's title where the screen has it: in the bar it draws, or in its tabs.

A stacked frame names each tab, because that is what makes the strip a list of choices.
A frame with one window draws its title in the frame's own bar and nowhere else: whether
there is a bar is the decoration's answer, so a frame whose configuration switched titles
off draws no title here either, and one that draws a bar has the title inside it, above
the picture rather than over it.  A bar scaled too short for the bitmap font gets no
title, for the same reason a tab strip that short gets none."
  (let ((tabs (getf frame :tabs))
        (bar (getf frame :bar)))
    (cond
      (tabs
       (dolist (tab tabs)
         (destructuring-bind (tab-x tab-y tab-width tab-height) (getf tab :rect)
           (when (>= tab-height +overview-tab-height+)
             (overview-add-label scene
                                 (or (overview-frame-title (getf tab :client)) "")
                                 (+ tab-x 2) (+ tab-y 1) (max 1 (- tab-width 4))
                                 +overview-frame-title-colour+)))))
      (bar
       (let ((font (getf frame :title-font)))
         (destructuring-bind (bar-x bar-y bar-width bar-height) bar
           (when (and font (>= bar-width 8))
             (overview-add-label scene (or (getf frame :title) "")
                                 (+ bar-x 2) (+ bar-y 1) (max 1 (- bar-width 4))
                                 +overview-frame-title-colour+ :font font)))))))
  frame)

(defun overview-draw (view)
  "Create VIEW's overlay nodes and return VIEW.

The background is opaque, so the windows under the overview are culled out of the frame
rather than painted over: the overview is a picture of the model, not a sheet you can see
through.  Everything is created once per opening -- the tiles, the labels, the frame
rectangles, the pictures and the two rings -- because rebuilding the list on a keypress
would change the draw list's order, and a changed order is a full repaint by definition."
  (let* ((compositor (overview-view-compositor view))
         (scene (cf:compositor-scene compositor))
         (layout (overview-view-layout view))
         (tile-lists (make-hash-table :test #'eq)))
    (labels ((children () (scene:node-children (scene:scene-overlay scene)))
           (remember (tile start)
             (setf (gethash tile tile-lists)
                   (append (gethash tile tile-lists) (copy-list (nthcdr start (children)))))))
      (scene:scene-clear-overlay scene)
      (overview-add-rect scene (list 0 0 (getf layout :width) (getf layout :height))
                         +overview-background-colour+)
      (dolist (tile (getf layout :tiles))
        (let ((start (length (children)))
              (rect (getf tile :rect)))
          (overview-add-rect scene rect +overview-tile-colour+)
          (overview-add-label scene (getf tile :label)
                              (+ (first rect) 4) (+ (second rect) 3)
                              (- (third rect) 8) +overview-label-colour+)
          (remember tile start)))
      ;; The rings go under the pictures: a ring drawn over a picture would hide the top of
      ;; the window, and a picture inset by the frame border leaves an unfilled ring showing.
      (setf (overview-view-highlight view)
            (overview-add-rect scene (list 0 0 1 1) +overview-highlight-colour+)
            (overview-view-drop view)
            (overview-add-rect scene (list 0 0 1 1) +overview-drop-colour+))
      (setf (scene:node-visible-p (overview-view-highlight view)) nil
            (scene:node-visible-p (overview-view-drop view)) nil)
      (dolist (tile (getf layout :tiles))
        (let ((start (length (children))))
          (dolist (frame (getf tile :frames))
            (let ((rect (getf frame :rect)))
              (overview-add-rect scene rect +overview-frame-colour+)
              (overview-add-picture scene compositor frame (getf frame :content))
              (overview-add-tabs scene frame)
              (overview-add-frame-title scene frame)
              (let ((close (getf frame :close)))
                (when close
                  (overview-add-rect scene close +overview-close-colour+)))))
          (remember tile start)))
      ;; The ghost goes over the pictures: it is the thing in the hand, and a footprint under
      ;; a picture would be the one node a drag could not show.
      (setf (overview-view-ghost view)
            (overview-add-rect scene (list 0 0 1 1) +overview-ghost-colour+))
      (setf (scene:node-visible-p (overview-view-ghost view)) nil)
      (setf (overview-view-tile-nodes view)
            (loop for tile in (getf layout :tiles) collect (gethash tile tile-lists))))
    (cf:request-frame compositor)
    view))

(defun overview-show-ring (node rect border)
  "Put NODE round RECT, BORDER pixels out, and make it visible.

The node's colour is the ring's colour, so a caller that wants both rings visible on the
same frame passes a wider border for the one underneath."
  (when node
    (destructuring-bind (x y width height) rect
      (scene:set-node-position node (- x border) (- y border))
      (scene:set-node-size node (+ width (* 2 border)) (+ height (* 2 border)))
      (setf (scene:node-visible-p node) t))))

(defun overview-ring-rect (rect border)
  "RECT grown by BORDER on every side, as (X Y WIDTH HEIGHT)."
  (destructuring-bind (x y width height) rect
    (list (- x border) (- y border)
          (+ width (* 2 border)) (+ height (* 2 border)))))

(defun overview-move-highlight (view)
  "Put VIEW's selection ring round the selected entry's frame, with no rebuild.

Navigation slides the ring from where it was drawn to its new place under the
overview's :WORKSPACE-CURVE when that table is active; with animation off it jumps."
  (let* ((entry (overview-view-selected view))
         (node (overview-view-highlight view))
         (rect (and entry (getf entry :rect)))
         (compositor (overview-view-compositor view)))
    (if rect
        (let* ((target (overview-ring-rect rect +overview-highlight-border+))
               (old (and node (scene:node-visible-p node)
                         (list (scene:node-x node) (scene:node-y node)
                               (scene:node-width node) (scene:node-height node)))))
          (multiple-value-bind (active duration curve)
              (event-animation-workspace-timing compositor :overview)
            (cancel-animation compositor :overview-highlight)
            (if (and active node old (not (equal old target)))
                (progn
                  (setf (scene:node-visible-p node) t)
                  (start-animation
                   compositor
                   :key :overview-highlight
                   :duration duration
                   :curve curve
                   :update (lambda (progress)
                             (destructuring-bind (ox oy ow oh) old
                               (destructuring-bind (tx ty tw th) target
                                 (scene:set-node-position node
                                                          (lerp ox tx progress)
                                                          (lerp oy ty progress))
                                 (scene:set-node-size node
                                                      (max 1 (round (lerp ow tw progress)))
                                                      (max 1 (round (lerp oh th progress)))))))
                   :finish (lambda ()
                             (destructuring-bind (tx ty tw th) target
                               (scene:set-node-position node tx ty)
                               (scene:set-node-size node tw th)))))
                (overview-show-ring node rect +overview-highlight-border+))))
        (progn
          (when compositor (cancel-animation compositor :overview-highlight))
          (when node (setf (scene:node-visible-p node) nil))))
    view))

(defun overview-show-drop (view target)
  "Show the drop ring round TARGET's frame, or hide it when TARGET is NIL.

The drop ring is drawn three pixels out rather than two, so a frame that is both the
selection and the drop target shows both rings instead of one ring drawn twice."
  (let ((node (overview-view-drop view))
        (rect (and target (getf target :rect))))
    (when node
      (if rect
          (overview-show-ring node rect (1+ +overview-highlight-border+))
          (setf (scene:node-visible-p node) nil)))
    view))

;;; ---------------------------------------------------------------------------
;;; Finding what is under the pointer
;;; ---------------------------------------------------------------------------

(defun overview-hit (view x y)
  "What (X, Y) is over in VIEW, as a plist, or NIL when it is the background.

The plist's :KIND is :CLOSE (with :ENTRY), :TAB (with :ENTRY and :RECT), :CLIENT (with
:ENTRY), :FRAME (with :TILE and :FRAME) or :TILE (with :TILE).  A close box is asked first
because it is smaller than the picture it sits on; a tab after it, because the strip is a
row of small choices; a frame with a client is an entry; an empty frame is a drop target
and chooses its group."
  (dolist (tile (getf (overview-view-layout view) :tiles))
    (destructuring-bind (tile-x tile-y tile-width tile-height) (getf tile :rect)
      (when (and (<= tile-x x (+ tile-x tile-width))
                 (<= tile-y y (+ tile-y tile-height)))
        (dolist (frame (getf tile :frames))
          (let ((close (getf frame :close)))
            (when (and close
                       (destructuring-bind (close-x close-y close-width close-height) close
                         (and (<= close-x x (+ close-x close-width))
                              (<= close-y y (+ close-y close-height)))))
              (return-from overview-hit
                (list :kind :close :tile tile :frame (getf frame :frame)
                      :entry (find (getf frame :frame)
                                   (getf tile :entries)
                                   :key (lambda (entry) (getf entry :frame))
                                   :test #'eq)
                      :rect (getf frame :rect))))))
        (dolist (frame (getf tile :frames))
          (dolist (tab (getf frame :tabs))
            (destructuring-bind (tab-x tab-y tab-width tab-height) (getf tab :rect)
              (when (and (<= tab-x x (+ tab-x tab-width))
                         (<= tab-y y (+ tab-y tab-height)))
                (return-from overview-hit
                  (list :kind :tab :tile tile :frame (getf frame :frame)
                        :entry (find (getf tab :client) (getf tile :entries)
                                     :key (lambda (entry) (getf entry :client))
                                     :test #'eq)
                        :rect (getf tab :rect)))))))
        (dolist (frame (getf tile :frames))
          (destructuring-bind (frame-x frame-y frame-width frame-height) (getf frame :rect)
            (when (and (<= frame-x x (+ frame-x frame-width))
                       (<= frame-y y (+ frame-y frame-height)))
              (let ((entry (find (getf frame :frame) (getf tile :entries)
                                 :key (lambda (entry) (getf entry :frame))
                                 :test #'eq)))
                (return-from overview-hit
                  (if entry
                      (list :kind :client :tile tile :frame (getf frame :frame)
                            :entry entry :rect (getf frame :rect))
                      (list :kind :frame :tile tile :frame (getf frame :frame)
                            :rect (getf frame :rect))))))))
        (return-from overview-hit (list :kind :tile :tile tile :rect (getf tile :rect))))))
  nil)

(defun overview-frame-at (view x y)
  "The frame of VIEW's grid under (X, Y), as a plist of :TILE, :FRAME and :RECT, or NIL.

This is the drop target's hit test: any frame of any tile, whether it has clients or not,
because a drop into a frame that already holds a window is how that window gains a tab."
  (let ((hit (overview-hit view x y)))
    (case (getf hit :kind)
      ((:client :frame) (list :tile (getf hit :tile) :frame (getf hit :frame)
                              :rect (getf hit :rect)))
      (t nil))))

;;; ---------------------------------------------------------------------------
;;; Walking and choosing
;;; ---------------------------------------------------------------------------

(defun overview-select-index (view index)
  "Put VIEW's ring on entry INDEX, wrapping at either end, and return the entry.

Wrapping is what makes two keys enough to visit everything, which is the same argument the
window cycle makes (D148): a separate first and last would be two keys nobody presses."
  (let* ((entries (getf (overview-view-layout view) :entries))
         (count (length entries)))
    (when (plusp count)
      (setf (overview-view-index view) (mod index count))
      (overview-move-highlight view)
      (overview-view-selected view))))

(defun overview-entry-of (entry)
  "ENTRY, an overview entry, as the OVERVIEW-ENTRY the model's commands take.

The three commands -- select, move and close -- took entries from OVERVIEW; this is the
same shape, so the view reuses them rather than repeating what selecting a window means."
  (make-overview-entry (getf entry :client) (getf entry :region) (getf entry :group)
                       (getf entry :frame) (getf entry :rect) nil))

(defun overview-step-tile (view step)
  "Select the first entry of the next tile in the STEP direction that has one.

Tiles with nothing in them are stepped over rather than selected: a ring on an empty tile
would be a ring nothing happens to when Enter is pressed.  Wrapping at the grid's ends
means two keys still visit every non-empty tile."
  (let* ((layout (overview-view-layout view))
         (entries (getf layout :entries))
         (tiles (coerce (getf layout :tiles) 'vector))
         (count (length tiles))
         (selected (overview-view-selected view))
         (current (or (and selected (getf selected :tile)) 0)))
    (when (plusp count)
      (loop for offset from 1 to count
            for index = (mod (+ current (* step offset)) count)
            for entry = (first (getf (aref tiles index) :entries))
            when entry
              do (return (overview-select-index view (position entry entries :test #'eq)))))))

(defun overview-next (&optional (compositor *compositor*))
  "Highlight the next client of the overview, wrapping, and return its entry.

COMPOSITOR defaults to *COMPOSITOR*.  The order is the tiles', then each frame's, then each
frame's stack, so Tab visits a group's windows in the order the group arranges them."
  (let ((view (and compositor (compositor-overview compositor))))
    (and view (overview-select-index view (1+ (overview-view-index view))))))

(defun overview-previous (&optional (compositor *compositor*))
  "Highlight the previous client of the overview, wrapping, and return its entry."
  (let ((view (and compositor (compositor-overview compositor))))
    (and view (overview-select-index view (1- (overview-view-index view))))))

(defun overview-next-tile (&optional (compositor *compositor*))
  "Highlight the first client of the next tile that has one, and return its entry."
  (let ((view (and compositor (compositor-overview compositor))))
    (and view (overview-step-tile view 1))))

(defun overview-previous-tile (&optional (compositor *compositor*))
  "Highlight the first client of the previous tile that has one, and return its entry."
  (let ((view (and compositor (compositor-overview compositor))))
    (and view (overview-step-tile view -1))))

(defun overview-choose-entry (compositor entry)
  "Show ENTRY's group, focus its client and take the overview away.

This is the click and the Enter, and it is OVERVIEW-SELECT: the region selects the group,
the group focuses the tab, the layout is applied and the keyboard moves there."
  (overview-hide compositor)
  (overview-select (overview-entry-of entry) compositor))

(defun overview-choose-frame (compositor view tile frame)
  "Show TILE's group and choose FRAME as where the next launch goes, then take the overview away.

SWITCH-WORKSPACE is the path, not REGION-SELECT: selecting a group is not the same thing
as showing it, and a picture chosen in the overview must not leave the group it came from
still on screen behind it."
  (declare (ignore view))
  (overview-hide compositor)
  (let ((region (getf tile :region))
        (group (getf tile :group)))
    (switch-workspace group :region region :compositor compositor)
    (workspace-focus-frame group frame)
    (apply-layout compositor)
    (cf:request-frame compositor)
    frame))

(defun overview-choose (view)
  "Act on the entry VIEW's ring is on: select and focus it, and take the overview away."
  (let ((entry (overview-view-selected view)))
    (when entry
      (overview-choose-entry (overview-view-compositor view) entry))))

(defun overview-close-entry (entry)
  "Ask ENTRY's client to close; the overview stays up and follows it when it goes.

The request is a protocol close, so the client decides and the window leaves its group
when it unmaps.  The picture is drawn from a snapshot, so it stays until the window has
gone; WORKSPACE-REMOVE-WINDOW refreshes the overview then, which is why nothing is hidden
here.  Returns the client, or NIL when it was already gone."
  (overview-close (overview-entry-of entry)))

(defun overview-drop (compositor entry target)
  "Move ENTRY's client into the frame TARGET names and take the overview away.

This is MOVE-CLIENT, so a drop from one region to another is a membership change under the
one-display rule (D145); a drop on the client's own frame changes nothing.  Returns the
client, or NIL when it has gone."
  (overview-hide compositor)
  (let ((client (getf entry :client))
        (tile (getf target :tile)))
    (when (live-window-p client)
      (move-client client (getf tile :region) (getf tile :group)
                   :frame (getf target :frame) :compositor compositor))))

;;; ---------------------------------------------------------------------------
;;; The pointer
;;; ---------------------------------------------------------------------------

(defun overview-press (compositor view x y)
  "Begin a click or a drag at (X, Y), or close a window when the press is on its close box.

COMPOSITOR is part of the pointer handler's shape rather than used here: a press writes the
view's own pointer state, and the close it may ask for leaves the overview up, so there is
nothing on the compositor to change."
  (declare (ignore compositor))
  (let ((hit (overview-hit view x y)))
    (if (eq (getf hit :kind) :close)
        (overview-close-entry (getf hit :entry))
        (progn
          (setf (overview-view-pointer view)
                (let ((rect (getf hit :rect)))
                  (list :x x :y y :hit hit :entry (getf hit :entry) :moved nil
                        :grab-x (and rect (- x (first rect)))
                        :grab-y (and rect (- y (second rect))))))
          ;; The ring follows the press, so the picture under the hand is the picture a
          ;; release would choose.
          (when (getf hit :entry)
            (overview-select-index view
                                   (position (getf hit :entry)
                                             (getf (overview-view-layout view) :entries)
                                             :test #'eq)))))))

(defun overview-motion (compositor view x y)
  "Track the press in progress: a drag once it has moved, with the frame under it marked."
  (declare (ignore compositor))
  (let ((pointer (overview-view-pointer view)))
    (when pointer
      (unless (getf pointer :moved)
        (when (or (> (abs (- x (getf pointer :x))) +overview-drag-threshold+)
                  (> (abs (- y (getf pointer :y))) +overview-drag-threshold+))
          (setf (getf pointer :moved) t)))
      (when (getf pointer :moved)
        (overview-show-drop view (and (getf pointer :entry)
                                      (overview-frame-at view x y)))
        (overview-show-ghost view (getf pointer :entry) x y
                             (getf pointer :grab-x) (getf pointer :grab-y)))
      (setf (overview-view-pointer view) pointer))))

(defun overview-show-ghost (view entry x y grab-x grab-y)
  "Put the ghost of the window ENTRY describes under the pointer, or hide it.

GRAB-X and GRAB-Y are where the press landed inside the entry's picture, so the ghost is
held where the hand took it rather than jumping its top-left corner under the pointer.  The
ghost keeps the entry's scaled size and follows the pointer; a drag holds the footprint of a
window, not a second copy of its pixels (D206)."
  (let ((node (overview-view-ghost view))
        (rect (and entry (getf entry :rect))))
    (when node
      (if rect
          (progn
            (scene:set-node-position node (- x (or grab-x 0)) (- y (or grab-y 0)))
            (scene:set-node-size node (third rect) (fourth rect))
            (setf (scene:node-visible-p node) t))
          (setf (scene:node-visible-p node) nil)))
    view))

(defun overview-release (compositor view x y)
  "Finish the press: choose what was clicked, drop what was dragged, or close on the background."
  (let* ((pointer (overview-view-pointer view))
         (hit (getf pointer :hit))
         (entry (getf pointer :entry))
         (target (and (getf pointer :moved) (overview-frame-at view x y))))
    (setf (overview-view-pointer view) nil)
    (overview-show-drop view nil)
    (overview-show-ghost view nil 0 0 nil nil)
    (cond
      ((null pointer) nil)
      ((getf pointer :moved)
       (when target (overview-drop compositor entry target)))
      ((null hit) (overview-hide compositor))
      (t (case (getf hit :kind)
           ((:client :tab) (overview-choose-entry compositor entry))
           (:frame (overview-choose-frame compositor view (getf hit :tile) (getf hit :frame)))
           (:tile (overview-hide compositor)
                  (switch-workspace (getf (getf hit :tile) :group)
                                    :region (getf (getf hit :tile) :region)
                                    :compositor compositor))
           (t (overview-hide compositor))))))
  t)

(defun overview-pointer-button (compositor view button state)
  "Hand a pointer button event to the overview while it is up."
  (when (eq button :left)
    (let ((x (cf:compositor-cursor-x compositor))
          (y (cf:compositor-cursor-y compositor)))
      (case state
        (:pressed (overview-press compositor view x y))
        (:released (overview-release compositor view x y))))))

;;; ---------------------------------------------------------------------------
;;; Keys
;;; ---------------------------------------------------------------------------

(defparameter +overview-keys+
  '("Tab" "ISO_Left_Tab" "j" "k" "h" "l" "Up" "Down" "Left" "Right"
    "Return" "c" "Escape")
  "The keys the overview answers itself, so they are never handed to a binding.

Every other press goes to a binding when the configuration has one for it.  The overlay
covers the screen, and it must not disable the configuration that put it there: the console
chord (Ctrl+Alt+F1..F12) is the way out of a session whose keyboard is grabbed (D240), and
a screenshot binding is how a person shows what the overlay looks like.  Both are bindings,
and neither is the overlay's to eat.")

(defun overview-yields-key-p (compositor name)
  "True when NAME, with the modifiers down now, is a key COMPOSITOR has bound.

A binding is the person's own configuration, and the overview is a view: the keys it does
not answer itself are the configuration's.  A binding that changes the model leaves this
overview as it was computed, and showing it again computes it again -- the same answer it
gives after any change it did not make itself."
  (and (not (member name +overview-keys+ :test #'string-equal))
       (let ((modifiers (cf:compositor-modifiers compositor)))
         (and modifiers
              (cf.keybindings:binding-for (cf:compositor-keybindings compositor)
                                          name
                                          (input:modifiers-depressed modifiers))))))

(defun overview-key (compositor name state)
  "Act on the key NAME in STATE while the overview is open, and return true.

Only a press acts, and a press the overview does not use is still consumed: a client the
overview is covering must not be typed into by a keypress aimed at the overlay, and a key
that fell through to the framework would open a switcher on top of the overview.  The one
exception is a press the configuration has bound, which is the compositor's own key and
runs behind the overlay (OVERVIEW-YIELDS-KEY-P).

Tab and j/k walk the entries, h/l walk the tiles, Enter chooses and Escape closes.  The
tile keys are what the grid is for: a region's other group is one key away instead of a
walk through every window of the current one."
  (when (and (compositor-overview compositor)
             (eq state :pressed)
             (overview-yields-key-p compositor name))
    (return-from overview-key nil))
  (when (eq state :pressed)
    (let ((view (compositor-overview compositor)))
      (when view
        (cond
          ((member name '("Tab" "j" "Down") :test #'string-equal)
           (overview-next compositor))
          ((member name '("ISO_Left_Tab" "k" "Up") :test #'string-equal)
           (overview-previous compositor))
          ((member name '("l" "Right") :test #'string-equal)
           (overview-next-tile compositor))
          ((member name '("h" "Left") :test #'string-equal)
           (overview-previous-tile compositor))
          ((string-equal name "Return") (overview-choose view))
          ((string-equal name "c")
           (let ((entry (overview-view-selected view)))
             (when entry (overview-close-entry entry))))
          ((string-equal name "Escape") (overview-hide compositor))
          (t nil)))))
  t)

;;; ---------------------------------------------------------------------------
;;; Opening and closing
;;; ---------------------------------------------------------------------------

(defparameter +overview-animation-offset+ 18
  "How far, in layout pixels, a tile starts below its place while the overview opens.

The offset is what makes the grid read as arriving rather than appearing: the opacity
fade alone is a cross-dissolve, and a small slide gives the tiles a direction.")

(defun overview-capture-positions (nodes)
  "NODES as a list of (NODE X Y), the positions an animation must restore."
  (loop for node in nodes
        collect (list node (scene:node-x node) (scene:node-y node))))

(defun overview-tile-node-list (view)
  "Every node VIEW's tiles own, flattened."
  (apply #'append (overview-view-tile-nodes view)))

(defun overview-animate-in (compositor view)
  "Start COMPOSITOR's opening animation for VIEW, if one is configured."
  (multiple-value-bind (active duration curve)
      (event-animation-timing compositor :overview)
    (let* ((scene (cf:compositor-scene compositor))
           (nodes (copy-list (scene:node-children (scene:scene-overlay scene))))
           (effect (event-effect compositor :overview))
           (effect-states (capture-node-effects nodes))
           (tiles (overview-capture-positions (overview-tile-node-list view))))
      (when (and active nodes)
        (dolist (node nodes)
          (setf (scene:node-opacity node) 0d0))
        (dolist (state tiles)
          (destructuring-bind (node x y) state
            (scene:set-node-position node x (+ y +overview-animation-offset+))))
        (start-animation
         compositor
         :key :overview
         :duration duration
         :curve curve
       :update (lambda (progress)
                 (dolist (node nodes)
                   (setf (scene:node-opacity node) progress))
                 (set-nodes-effect nodes effect (- 1d0 progress))
                 (dolist (state tiles)
                   (destructuring-bind (node x y) state
                     (scene:set-node-position
                      node x (+ y (* +overview-animation-offset+ (- 1d0 progress)))))))
       :finish (lambda ()
                 (dolist (node nodes)
                   (setf (scene:node-opacity node) 1d0))
                 (dolist (state tiles)
                   (destructuring-bind (node x y) state
                     (scene:set-node-position node x y)))
                 (when effect (restore-node-effects effect-states))))))))

(defun overview-animate-out (compositor view)
  "Start COMPOSITOR's closing animation for VIEW's overlay, if one is configured."
  (multiple-value-bind (active duration curve)
      (event-animation-timing compositor :overview)
    (let* ((scene (cf:compositor-scene compositor))
           (nodes (copy-list (scene:node-children (scene:scene-overlay scene))))
           (effect (event-effect compositor :overview))
           (effect-states (capture-node-effects nodes))
           (tiles (overview-capture-positions (overview-tile-node-list view))))
      (when (and active nodes)
        (start-animation
         compositor
         :key :overview
         :duration duration
         :curve curve
       :update (lambda (progress)
                 (dolist (node nodes)
                   (setf (scene:node-opacity node) (- 1d0 progress)))
                 (set-nodes-effect nodes effect (- 1d0 progress))
                 (dolist (state tiles)
                   (destructuring-bind (node x y) state
                     (scene:set-node-position
                      node x (+ y (* +overview-animation-offset+ progress))))))
       :finish (lambda ()
                 (dolist (node nodes)
                   (setf (scene:node-opacity node) 1d0))
                 (dolist (state tiles)
                   (destructuring-bind (node x y) state
                     (scene:set-node-position node x y)))
                 (when effect (restore-node-effects effect-states))
                 (unless (compositor-overview compositor)
                   (scene:scene-clear-overlay scene)
                   (cf:request-frame compositor))))))))

(defun overview-show (&optional (compositor *compositor*))
  "Draw COMPOSITOR's overview over the screen and return the view.

Every group of every region becomes a tile, so a group that is not selected is visible and
reachable.  A press in flight is ended first, because the overlay takes the pointer and a
grab would keep it.  Showing an overview that is already up rebuilds it, which is what a
command that shows the current state should do."
  (when compositor
    (cancel-animation compositor :overview)
    (when (compositor-overview compositor)
      (setf (compositor-overview compositor) nil)
      (scene:scene-clear-overlay (cf:compositor-scene compositor))))
  (cf:end-active-grab compositor :reason :requested)
  (let* ((layout (overview-layout compositor))
         (view (make-overview-view compositor layout)))
    (setf (compositor-overview compositor) view)
    (set-cursor-shape :arrow compositor)
    (overview-draw view)
    (overview-select-index view 0)
    (overview-animate-in compositor view)
    view))

(defun overview-hide (&optional (compositor *compositor*))
  "Take COMPOSITOR's overview off the screen, and return true when there was one.

The overlay's nodes are removed, so nothing of the overview is left in the scene.  The
windows were never changed -- the overview only draws -- so the screen comes back as it
was, except for whatever the person chose on the way out.  With an overview duration
configured the removal waits for the closing fade, while the view is already detached so
input reaches the desktop again."
  (let ((view (and compositor (compositor-overview compositor))))
    (when view
      (when compositor (cancel-animation compositor :overview))
      (setf (compositor-overview compositor) nil)
      (if (and compositor
               (nth-value 0 (event-animation-timing compositor :overview)))
          (overview-animate-out compositor view)
          (scene:scene-clear-overlay (cf:compositor-scene compositor)))
      (cf:request-frame compositor)
      t)))

(defun overview-refresh (&optional (compositor *compositor*))
  "Rebuild COMPOSITOR's overview from the model, keeping the ring where it can.

Called when a window leaves while the overview is up: the tiles are computed from the model
but the pictures are snapshots, so a refresh is the only way a picture of a closed window
can go.  The ring stays on the client it was on, or on the same position when that client
has gone; a press in flight is dropped, because the rectangles it started on belong to the
old grid.  Returns the new view, or NIL when no overview was up."
  (let ((view (and compositor (compositor-overview compositor))))
    (when view
      (cancel-animation compositor :overview)
      (let* ((selected (overview-view-selected view))
             (client (and selected (getf selected :client)))
             (index (overview-view-index view))
             (layout (overview-layout compositor))
             (entries (getf layout :entries))
             (fresh (make-overview-view compositor layout)))
        (setf (compositor-overview compositor) fresh)
        (overview-draw fresh)
        (let ((where (or (and client
                              (position client entries
                                        :key (lambda (entry) (getf entry :client))
                                        :test #'eq))
                         (and entries (min index (1- (length entries)))))))
          (if (and where (>= where 0))
              (overview-select-index fresh where)
              (overview-move-highlight fresh)))
        fresh))))

(defun overview-toggle (&optional (compositor *compositor*))
  "Show COMPOSITOR's overview, or hide it when it is up, and return the view or NIL.

This is the command a binding calls: (define-key \"Super+o\" (overview-toggle))."
  (if (and compositor (compositor-overview compositor))
      (progn (overview-hide compositor) nil)
      (overview-show compositor)))

;;; ---------------------------------------------------------------------------
;;; The seams that make it modal
;;; ---------------------------------------------------------------------------

(defmethod cf:switcher-key ((compositor rattoon-compositor) name state)
  "While the overview is open it holds the keyboard; otherwise the framework's switcher answers.

The framework asks this seam before a grab or a binding, which is exactly where a modal
overlay belongs: a key pressed while the overview is up is the overview's, and the same
seam is what stops Alt+Tab from drawing a second overlay on top of it.  The overview gives
back the one kind of key that is not its to answer -- a press the configuration bound, so
the console chord keeps working behind it (OVERVIEW-YIELDS-KEY-P)."
  (if (compositor-overview compositor)
      (overview-key compositor name state)
      (call-next-method)))

(defmethod cf:on-pointer-button :around ((compositor rattoon-compositor) button state)
  "While the overview is open, presses and releases are its clicks and drags, not a client's.

The press is consumed -- the framework's own path would focus the window under the pointer
and hand it the click -- and the release finishes whatever the press began."
  (if (compositor-overview compositor)
      (progn (overview-pointer-button compositor (compositor-overview compositor)
                                      button state)
             t)
      (call-next-method)))

(defmethod cf:on-pointer-motion :around ((compositor rattoon-compositor))
  "A motion while the overview is up tracks its drag, and asks no cursor shape.

The overview has no gesture to announce with a resize arrow: the pointer over it is choosing,
so the shape stays the arrow."
  (let ((view (compositor-overview compositor)))
    (if view
        (progn (overview-motion compositor view
                                (cf:compositor-cursor-x compositor)
                                (cf:compositor-cursor-y compositor))
               t)
        (call-next-method))))
