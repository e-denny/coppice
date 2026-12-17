;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; cf.scene: a retained node tree per output (docs/framework.md §4).
;;;;
;;;; Seven node kinds cover everything the compositor draws.  TREE-NODE groups
;;;; children and draws them in order, and the root is one.  BUFFER-NODE draws a
;;;; mapped wl_surface from its current buffer.  RECT-NODE is a solid rectangle
;;;; for backgrounds, borders and letterboxing.  BITMAP-NODE holds premultiplied
;;;; ARGB8888 pixels the compositor owns: IMAGE-NODE is the software cursor and
;;;; SNAPSHOT-NODE a window's picture taken once.  TEXT-NODE is a string in the
;;;; built-in 5x7 font.
;;;;
;;;; One tree is what the compositor arranges; the overlay is what it draws on
;;;; top of everything without arranging it.  The overlay is a second root --
;;;; above the windows, below the cursor, never hit-tested -- so the Alt+Tab
;;;; switcher can cover the screen without becoming part of the desktop.  A
;;;; layer-shell layer is a different thing: a group with a fixed place in the
;;;; stacking order.
;;;;
;;;; Positions are in the parent's space, so a root child's position is
;;;; output-local, the space the renderer and hit testing both work in.  A
;;;; node's position plus its surface's attach offset is where its pixels go:
;;;; the attach offset is the client's statement about its content, window
;;;; placement the compositor's, and keeping them separate lets the compositor
;;;; move a window without lying to the client about its buffer.
;;;;
;;;; Layout coordinates (also called output-local or surface-local) are what the
;;;; compositor's policies, configure sizes, hit tests and grabs speak.  The
;;;; scene is retained in layout coordinates and converts to the target's device
;;;; pixels once per frame, in SCENE-DRAW-LIST, dividing out a client's buffer
;;;; scale on the way: a scale-2 buffer on a scale-2 output is a 1:1 copy, which
;;;; is the point of the protocol's buffer scale.
;;;;
;;;; The tree is retained, not rebuilt per frame, because rules, workspaces,
;;;; overview and animations all need the node to exist between frames.
;;;;
;;;; The output scale is a positive rational, not necessarily a whole number: a 4K panel
;;;; at 3/2 is 2560x1440 layout coordinates by 3840x2160 device pixels.  Every conversion
;;;; below multiplies by that number and rounds, so a position and a length are each whole
;;;; device pixels; two adjacent rectangles can overlap by one pixel at a fractional scale
;;;; but never leave a gap, which is the error that would show as a hairline.  A buffer or
;;;; bitmap whose draw ratio is not whole is sampled bilinearly; a whole ratio is a pixel
;;;; copy.  Clients are told a whole number and the fractional answer in 120ths by the
;;;; server (wp-fractional-scale), so a client that cannot speak fractional scale draws at
;;;; ceiling(scale) and is sampled down here.
;;;;
;;;; Layer-shell layers and the effects passes are not part of this package.
(in-package #:cl-user)

(in-package #:cf.scene)

(defparameter +cursor-width+ 16)
(defparameter +cursor-height+ 16)

(defstruct (mesh (:constructor make-mesh (columns rows points)))
  "A COLUMNS x ROWS grid of warp points, row-major, each (X Y U V).

X and Y are device pixels after the scene has transformed the node's local
points, and U and V are source coordinates: normalized bitmap coordinates for a
bitmap, or normalized rest-footprint coordinates for a shadow."
  columns rows points)


;;; ---------------------------------------------------------------------------
;;; Nodes
;;; ---------------------------------------------------------------------------

(defclass scene-node ()
  ((parent :initform nil :accessor node-parent)
   (x :initform 0 :accessor node-x)
   (y :initform 0 :accessor node-y)
   (visible-p :initform t :accessor node-visible-p)
   ;; Opacity from 0 to 1, applied to this node and everything under it.  A tree
   ;; node's opacity multiplies its children's, so fading an overlay is one slot
   ;; on its root; a workspace transition fades a window's client and its chrome
   ;; together through the same value.
   (opacity :initform 1.0 :accessor node-opacity)
   ;; Per-node scale about its own top-left, in layout space.  A node's scale
   ;; multiplies its descendants' positions and sizes as well as its own, so a
   ;; window's frame can grow, shrink or stretch for an animation without any
   ;; node being rebuilt: the client's buffer is drawn into the scaled rectangle,
   ;; a title bar scales with its frame, and the same values restore the frame
   ;; to the layout the moment an animation ends.
   (scale-x :initform 1.0 :accessor node-scale-x)
   (scale-y :initform 1.0 :accessor node-scale-y)
   ;; Output-local layout rectangle this node and its descendants are clipped to,
   ;; or NIL for no clip.  A workspace reveal sets it on the incoming group's nodes
   ;; to grow the new screen out of the old one without a shader or a snapshot.
   (clip-rect :initform nil :accessor node-clip-rect)
   ;; A named effect applied to this node's picture and its descendants' pictures,
   ;; or NIL for none, and the effect's strength from 0 (identity) to 1 (full).
   ;; The registry lives in cf.render; a rect or shadow has no picture to warp, so
   ;; an ancestor's effect reaches its buffer, bitmap and text leaves.
   (effect :initform nil :accessor node-effect)
   (effect-progress :initform 1.0 :accessor node-effect-progress)
   ;; Whether the pointer can land on the node.  A compositor's own chrome -- a
   ;; frame's border, a bar, an accent -- is drawn but is not something to click,
   ;; and a node that is not hit is passed through to whatever it covers.
   (hit-test-p :initform t :accessor node-hit-test-p))
  (:documentation
   "Anything that occupies a place in an output's tree.

A node's position is in its parent's coordinate space; the parent of a root
child is the output, so that position is output-local.  Moving a node changes
its position and leaves the node itself alone: the node survives frames, which
is what makes the tree retained rather than immediate.  HIT-TEST-P defaults to
true; a node whose pixels the compositor draws for its own reasons sets it to
NIL, and the hit test then finds whatever is behind it."))

(defclass tree-node (scene-node)
  ((children :initform nil :accessor node-children))
  (:documentation
   "A group whose children are drawn in order, back to front, at its position.

The scene's root is one of these, and so is each layer-shell layer: a layer is
a group with a fixed place in the stacking order rather than a new kind of
node."))

(defclass buffer-node (scene-node)
  ((surface :initarg :surface :reader buffer-node-surface)
   ;; The part of the surface this node draws, in surface-local coordinates, or
   ;; NIL for the whole buffer.  A compositor that draws a window's chrome sets
   ;; it to the window geometry the client declared, so the shadow a client-side
   ;; decoration paints outside its window is not drawn over the frame.
   (clip :initarg :clip :initform nil :accessor buffer-node-clip)
   ;; The corner radii of the buffer's rounded clip, as (TOP-LEFT TOP-RIGHT
   ;; BOTTOM-RIGHT BOTTOM-LEFT) in layout pixels, or NIL for square corners.
   ;; They apply to CLIP's rectangle when one is set, or to the whole surface
   ;; layout rectangle otherwise, so a client's pixels round off with its frame
   ;; without the renderer needing a second node (D257).
   (clip-radii :initarg :clip-radii :initform nil :accessor buffer-node-clip-radii))
  (:documentation
   "A mapped wl_surface, drawn from whatever buffer it currently has.

Its size is the buffer's size, the client's own answer, because a compositor
that thinks a window is bigger than its pixels puts hit-testable area where
there is nothing to see.  CLIP, when given, is the rectangle of the buffer the
node draws, in surface-local coordinates; pixels outside it are not drawn.  The
window geometry a client declares (`xdg_surface.set_window_geometry`) is the
rectangle a compositor that draws its own chrome wants, because the shadow
around it belongs to the client's decoration and not to the window."))

(defclass rect-node (scene-node)
  ((width :initarg :width :initform 0 :accessor node-width)
   (height :initarg :height :initform 0 :accessor node-height)
   (color :initarg :color :initform #xFF000000 :accessor rect-node-color)
   ;; A rounded corner radius in layout pixels, and a border band's width.  Zero
   ;; radius is a square rectangle; a positive thickness strokes the outline instead
   ;; of filling the shape, which is how a frame's border rounds its corners.
   (radius :initarg :radius :initform 0 :accessor rect-node-radius)
   (thickness :initarg :thickness :initform 0 :accessor rect-node-thickness)
   ;; A backdrop blur radius in layout pixels: before the rectangle is filled, the
   ;; pixels already drawn under its shape are blurred.  Zero leaves the backdrop
   ;; sharp, which is the default and costs a renderer with no blur path nothing.
   (blur :initarg :blur :initform 0 :accessor rect-node-blur)
   ;; A mesh, when set, bends the shape over its grid the same way a snapshot's
   ;; mesh bends its pixels.  Drag physics gives a frame's background and border
   ;; the client's lattice so the chrome deforms with the window it surrounds
   ;; (D256).
   (mesh :initarg :mesh :initform nil :accessor node-mesh))
  (:documentation
   "A solid rectangle in premultiplied 0xAARRGGBB: backgrounds, borders, and
letterboxing when an output's aspect ratio and a fullscreen client's differ.

RADIUS rounds the corners and THICKNESS turns the node into that shape's outline
rather than its fill, so a background is a rounded rectangle and a border is the same
rectangle stroked: four rectangles cannot round a corner.  BLUR, when positive, makes
the renderer blur whatever is already under the shape before filling it, which is the
frosted backdrop a translucent frame asks for.  MESH bends the shape with a deforming
window; its UVs are the shape's rest-space coordinates."))

(defclass shadow-node (scene-node)
  ((width :initarg :width :initform 0 :accessor node-width)
   (height :initarg :height :initform 0 :accessor node-height)
   (colour :initarg :colour :initform #x80000000 :accessor shadow-node-colour)
   (radius :initarg :radius :initform 0 :accessor shadow-node-radius)
   (blur :initarg :blur :initform 0 :accessor shadow-node-blur)
   (mesh :initarg :mesh :initform nil :accessor node-mesh))
  (:documentation
   "A soft shadow around a rounded rectangle the size of this node.

WIDTH and HEIGHT are the shape being shadowed, RADIUS its corner radius and BLUR the
falloff in layout pixels: the node's drawn footprint is the shape plus BLUR on every
side, so its damage and clip include the soft edge.  COLOUR is premultiplied
0xAARRGGBB.  A shadow is chrome, not content: a compositor places it beneath the
frame whose geometry it follows."))

(defclass bitmap-node (scene-node)
  ((octets :initarg :octets :accessor bitmap-node-octets)
   ;; The bitmap's own pixel size, which is not always the size it is drawn: the
   ;; cursor is 16x16 pixels and is drawn 32x32 at scale 2, while a snapshot is
   ;; taken at the size it will be drawn, so the two agree.
   (source-width :initarg :source-width :initform 0 :accessor bitmap-node-source-width)
   (source-height :initarg :source-height :initform 0 :accessor bitmap-node-source-height)
   (mesh :initarg :mesh :initform nil :accessor node-mesh))
  (:documentation
   "Pixel memory the compositor owns, not a client's: premultiplied ARGB8888,
row-major.

What a bitmap node has that a buffer node does not is a lifetime of its own:
the client that supplied the pixels may redraw, resize or disconnect, and the
picture stays what it was.  A cursor needs that (it must survive the client
that set it), and so does a thumbnail (it must not change under a draw item
whose signature says it did not)."))

(defclass image-node (bitmap-node)
  ((width :initarg :width :accessor node-width)
   (height :initarg :height :accessor node-height))
  (:documentation
   "Premultiplied ARGB8888 pixels owned by the compositor, not by a client:
currently only the software cursor, because a cursor is composited last and must
not be a client surface.  A client may set a cursor *surface*, which is a
different object."))

(defclass snapshot-node (bitmap-node)
  ((width :initarg :width :accessor node-width)
   (height :initarg :height :accessor node-height))
  (:documentation
   "A picture of a client's buffer, taken once and drawn into a chosen box.

A buffer node draws whatever the client last committed, at the size the client
chose, and its size is never a value the compositor invented.  A snapshot is a
*copy* whose size and lifetime are the compositor's: downscaled once, at the
resolution it will be shown at, so drawing it later is a 1:1 copy rather than a
resample per frame.

The copy also makes a row's picture honest with the damage diff: the draw
item's signature carries the octets, and a vector already allocated does not
change, so a client that keeps repainting its window does not keep repainting
its thumbnail.  Whether the picture is *current* is then a policy question with
a single answer -- it shows the window as it looked when the picture was taken
-- rather than an accident of what happened to be damaged that frame."))

(defclass text-node (scene-node)
  ((text :initarg :text :initform "" :accessor text-node-text)
   (colour :initarg :colour :initform #xFFFFFFFF :accessor text-node-colour)
   ;; A Pango font description such as "Inter 10", or NIL for the built-in 5x7
   ;; font.  A font is a value, not a switch: the same node draws either way,
   ;; and a session whose Pango is missing still has a node, drawn from the
   ;; bitmap font.
   (font :initarg :font :initform nil :accessor text-node-font)
   ;; The widest the text may be, in layout pixels, or NIL for no limit.  The
   ;; shaped path ellipsises at this width; the bitmap path truncates at it.
   (max-width :initarg :max-width :initform nil :accessor text-node-max-width)
   ;; One raster, kept until the text, the colour, the font, the maximum width,
   ;; the scale or the shaping path changes.  A switcher or a tab strip draws
   ;; the same titles for as long as it is up, and a raster per frame per row
   ;; would be a bitmap allocation per frame per row
   ;; (docs/memory-and-rendering.md §11).
   (cache-key :initform nil :accessor text-node-cache-key)
   (cache :initform nil :accessor text-node-cache)
   ;; A mesh, when set, bends the shaped raster with the frame whose chrome the
   ;; text belongs to, as a frame's title and tabs do during drag physics (D256).
   (mesh :initarg :mesh :initform nil :accessor node-mesh))
  (:documentation
   "A string, measured in layout pixels and drawn at the output's scale.

Measured, not sized by the caller: NODE-WIDTH is the text's own answer, so a
layout that places a title places it where its pixels end.  TEXT-NODE-FONT names
a Pango font description; when it is present and CF.TEXT says Pango is available
the string is shaped and drawn from a cached image, and otherwise the built-in
5x7 font draws it.  TEXT-NODE-MAX-WIDTH bounds the line in layout pixels, with
an ellipsis when the text does not fit.  The colour is premultiplied 0xAARRGGBB
like a rectangle's.  An empty string has no size and draws no item, which is what
lets a row with no title still have a row."))

;;; ---------------------------------------------------------------------------
;;; DEFCLASS defines no type predicates (DEFSTRUCT does), and the tree walk
;;; below reads better with names than with TYPEP forms in every branch.
(declaim (inline tree-node-p buffer-node-p rect-node-p shadow-node-p bitmap-node-p
                 image-node-p snapshot-node-p text-node-p))
(defun tree-node-p (node) (typep node 'tree-node))
(defun buffer-node-p (node) (typep node 'buffer-node))
(defun rect-node-p (node) (typep node 'rect-node))
(defun shadow-node-p (node) (typep node 'shadow-node))
(defun bitmap-node-p (node) (typep node 'bitmap-node))
(defun image-node-p (node) (typep node 'image-node))
(defun snapshot-node-p (node) (typep node 'snapshot-node))
(defun text-node-p (node) (typep node 'text-node))

(defun image-node-octets (node)
  "Return NODE's pixels; the reader lives on BITMAP-NODE and is kept here so
image nodes can be asked for their octets by their own name."
  (bitmap-node-octets node))

(defun image-node-source-size (node)
  "Return NODE's picture pixel size as two values, WIDTH and HEIGHT.

A bitmap node's drawn box is in layout pixels and its picture is in pixels of its
own: the built-in arrow is a 16-pixel picture in a 16-pixel box at any scale, a themed
one is a 24-pixel picture in a 16-pixel box on a 3/2 output, and a snapshot is taken at
the size it is drawn.  A source size that was never stated is the node's own size, which
is the 1:1 case and the reason the slot defaults to zero."
  (values (let ((source (bitmap-node-source-width node)))
            (if (plusp source) source (node-width node)))
          (let ((source (bitmap-node-source-height node)))
            (if (plusp source) source (node-height node)))))

;;; ---------------------------------------------------------------------------
;;; Constructors
;;; ---------------------------------------------------------------------------

(defun make-buffer-node (surface)
  "Return a BUFFER-NODE that draws SURFACE at its current buffer.

SURFACE is a wl_surface; the node's size follows the surface's current buffer
and its buffer scale, so it changes when the client commits a different buffer.
Returns the node."
  (make-instance 'buffer-node :surface surface))

(defun make-rect-node (width height color &key (radius 0) (thickness 0)
                                                    (blur 0))
  "Return a RECT-NODE: a WIDTH x HEIGHT shape in COLOR.

WIDTH and HEIGHT are layout pixels, and COLOR is premultiplied 0xAARRGGBB.  RADIUS
rounds the corners, in layout pixels, and defaults to 0, the square rectangle.
THICKNESS, when positive, strokes the shape's outline at that width instead of filling
it, which is a border.  BLUR, when positive, blurs the backdrop under the shape before
filling it, in layout pixels.  Returns the node."
  (make-instance 'rect-node :width width :height height :color color
                            :radius radius :thickness thickness :blur blur))

(defun make-shadow-node (width height color &key (radius 0) (blur 0))
  "Return a SHADOW-NODE for a WIDTH x HEIGHT rounded shape in COLOR.

WIDTH and HEIGHT are the shadowed shape's layout size, RADIUS its corner radius and
BLUR the soft falloff in layout pixels; the drawn footprint extends BLUR beyond the
shape on every side.  COLOR is premultiplied 0xAARRGGBB.  Returns the node."
  (make-instance 'shadow-node :width width :height height :colour color
                              :radius radius :blur blur))

(defun make-image-node (octets width height)
  "Return an IMAGE-NODE drawing OCTETS, WIDTH x HEIGHT premultiplied ARGB8888
pixels.

OCTETS is a row-major vector of bytes; WIDTH and HEIGHT are both the bitmap's
pixel size and the layout box it is drawn into.  Returns the node."
  (make-instance 'image-node :octets octets :width width :height height
                             :source-width width :source-height height))

(defun make-snapshot-node (octets pixel-width pixel-height width height)
  "Return a SNAPSHOT-NODE drawing OCTETS (PIXEL-WIDTH x PIXEL-HEIGHT pixels)
as a WIDTH x HEIGHT layout box.

The two sizes are given separately because they mean different things:
PIXEL-WIDTH and PIXEL-HEIGHT are how many pixels the picture has, WIDTH and
HEIGHT how much of the output it covers.  A snapshot is normally taken at
exactly the device size it will be drawn at, which makes drawing it a copy
rather than a resample.  Returns the node."
  (make-instance 'snapshot-node :octets octets
                                :source-width pixel-width :source-height pixel-height
                                :width width :height height))

(defun make-text-node (text &key (colour #xFFFFFFFF) font max-width)
  "Return a TEXT-NODE drawing TEXT, in the built-in 5x7 font or in FONT.

TEXT is the string and COLOUR its premultiplied 0xAARRGGBB colour, defaulting
to opaque white.  FONT, when given, is a Pango font description such as
\"Inter 10\"; the node is shaped by CF.TEXT when Pango is available and falls back
to the bitmap font when it is not.  MAX-WIDTH bounds the line in layout pixels
and ellipsises it; NIL means no bound.  Returns the node."
  (make-instance 'text-node :text text :colour colour
                            :font font :max-width max-width))

(defun text-node-fitted-text (node)
  "The string the bitmap font draws for NODE.

The shaped path ellipsises inside Pango, so it is given the full title.  The
bitmap font has no shaping and no ellipsis, so the node truncates for it here --
which is also the reference a headless test compares against, and the fallback
when a shaped raster cannot be made.  Returns a string."
  (let ((text (text-node-text node))
        (max-width (text-node-max-width node)))
    (if max-width
        (font:truncate-text text max-width)
        text)))

(defun text-node-shaped-p (node)
  "Does NODE ask CF.TEXT to shape its string?

True when it names a font and Pango is loaded.  It says which path is tried, not
which one produced the last raster: a font Pango cannot shape answers NIL from
measurement and rendering, and the node then draws the bitmap font instead.
Returns a boolean."
  (and (text-node-font node) (text:available-p)))

(defun text-node-raster (node &optional (scale 1))
  "Return NODE's text as premultiplied ARGB8888 at SCALE; four values.

SCALE is the output's scale, defaulting to 1, and may be fractional: a 3/2 output
asks Pango for a 1.5-times resolution, so the glyphs are drawn at the density they
are shown at rather than rastered larger and resampled.  The bitmap fallback font
has whole-pixel cells, so it is rastered at the next whole scale and the caller
draws the result smaller; the fourth value is the whole scale the octets were made
at, which is SCALE itself for the shaped path.  The raster is cached on the text,
the colour, the font, the maximum width, the scale and the path taken, so a frame
that draws the same title twice allocates nothing for it.  A shaped raster that
Pango cannot produce falls back to the bitmap font rather than leaving the bar
empty.

Returns (values OCTETS WIDTH HEIGHT RASTER-SCALE), with WIDTH and HEIGHT in the
pixels of the raster; WIDTH is zero for empty text."
  (let* ((shaped (text-node-shaped-p node))
         (raster-scale (if shaped (max 1 scale) (max 1 (ceiling scale))))
         (key (list (text-node-text node) (text-node-colour node)
                    (text-node-font node) (text-node-max-width node) raster-scale
                    shaped)))
    (unless (equal key (text-node-cache-key node))
      (multiple-value-bind (octets width height)
          (if shaped
              (text:render-text (text-node-text node)
                                :font (text-node-font node)
                                :colour (text-node-colour node)
                                :scale scale
                                :maximum-width (text-node-max-width node))
              (values nil 0 0))
        (when (null octets)
          (multiple-value-setq (octets width height)
            (font:rasterize-text (text-node-fitted-text node)
                                 (text-node-colour node) raster-scale)))
        (setf (text-node-cache node) (list octets width height raster-scale)
              (text-node-cache-key node) key)))
    (values (first (text-node-cache node))
            (second (text-node-cache node))
            (third (text-node-cache node))
            (fourth (text-node-cache node)))))

;;; ---------------------------------------------------------------------------
;;; Layout size: what a surface occupies
;;; ---------------------------------------------------------------------------
;;
;; A buffer is pixels; a surface is a size in layout coordinates.  The two
;; differ by the client's buffer scale and, for a rotated buffer, by a swapped
;; pair of axes.  Everything the compositor *decides* -- where a window goes,
;; what a click hits, what a configure asks for -- is in layout coordinates, so
;; the conversion happens here and nowhere else.

(defun surface-layout-size (surface)
  "Return SURFACE's size in layout coordinates as two values, width then height.

The values are the buffer size divided by the client's buffer scale, with the
axes swapped for the quarter-turn transforms, and are both zero when SURFACE is
NIL or has no current buffer.  Sizes are rounded up: a client whose buffer is
not a whole multiple of its scale is malformed, and covering one pixel too many
is the failure a person does not see."
  (multiple-value-bind (viewport-width viewport-height)
      (and surface (srv:surface-viewport-size surface))
    (if viewport-width
        (values (max 1 viewport-width) (max 1 viewport-height))
        (let ((buffer (and surface (surface-current-buffer surface))))
          (if buffer
              (let ((scale (max 1 (or (and surface (surface-buffer-scale surface)) 1))))
                (multiple-value-bind (width height)
                    (render:buffer-display-size (render:buffer-pixel-width buffer)
                                                (render:buffer-pixel-height buffer)
                                                (or (surface-buffer-transform surface) 0))
                  (values (max 1 (ceiling width scale))
                          (max 1 (ceiling height scale)))))
              (values 0 0))))))

(defmethod node-width ((node buffer-node))
  (let ((surface (buffer-node-surface node)))
    (if surface
        (nth-value 0 (surface-layout-size surface))
        0)))

(defmethod node-height ((node buffer-node))
  (let ((surface (buffer-node-surface node)))
    (if surface
        (nth-value 1 (surface-layout-size surface))
        0)))

(defmethod node-width ((node scene-node))
  "Return zero: a node with no size of its own, such as a group, measures
nothing.

Nodes that do have a size, such as rectangles, image nodes, snapshots and text,
override this method."
  0)

(defmethod node-height ((node scene-node))
  0)

;; A text node is laid out in layout pixels whatever scale it is drawn at, so a
;; switcher's arithmetic is the same at scale 1 and scale 2.  A shaped node asks
;; Pango, which is where a proportional font's widths come from; the bitmap node
;; asks the font table.  Pango answering NIL means the text could not be shaped,
;; and the bitmap measurement is then the honest one.
(defmethod node-width ((node text-node))
  (if (text-node-shaped-p node)
      (multiple-value-bind (width) (text:measure-text
                                    (text-node-text node)
                                    :font (text-node-font node)
                                    :maximum-width (text-node-max-width node))
        (or width (font:text-width (text-node-fitted-text node))))
      (font:text-width (text-node-fitted-text node))))

(defmethod node-height ((node text-node))
  (if (text-node-shaped-p node)
      (multiple-value-bind (width height) (text:measure-text
                                           (text-node-text node)
                                           :font (text-node-font node)
                                           :maximum-width (text-node-max-width node))
        (cond ((null width)
               (if (plusp (font:text-width (text-node-fitted-text node)))
                   (font:text-height)
                   0))
              ((plusp width) height)
              (t 0)))
      (if (plusp (font:text-width (text-node-fitted-text node)))
          (font:text-height)
          0)))

;;; ---------------------------------------------------------------------------
;;; The scene
;;; ---------------------------------------------------------------------------

(defclass scene ()
  ((width :initarg :width :accessor scene-width)
   (height :initarg :height :accessor scene-height)
   (root :initarg :root :reader scene-root)
   ;; What the compositor draws *over* the desktop without arranging it: the
   ;; Alt+Tab switcher.  A second root, drawn after the tree and before the
   ;; cursor, deliberately outside the tree: an overlay is not a window, so it
   ;; must not be hit-tested, raised, cycled or clamped, and the surest way to
   ;; guarantee that is not to let it be found.  The cursor keeps that rule.
   (overlay :initarg :overlay :reader scene-overlay)
   ;; Drawn after everything else, at the pointer's position.  It is a node so
   ;; that it has a position and a drawing rule like every other node, but it is
   ;; deliberately *not* a child of the root: it must never be hit-tested, or it
   ;; would be the one thing the pointer can never leave.
   (cursor :initarg :cursor :reader scene-cursor)
   (cursor-visible-p :initform t :accessor scene-cursor-visible-p)
   ;; True when the pointer is drawn by something outside this scene -- a DRM
   ;; cursor plane.  A separate flag from CURSOR-VISIBLE-P because the two
   ;; questions are different: a nested session hides the built-in arrow because
   ;; its parent draws *a* pointer, and still draws a client's cursor image
   ;; itself; a cursor plane draws the pointer, both kinds, so the frame must
   ;; contain neither.
   (cursor-drawn-elsewhere-p :initform nil :accessor scene-cursor-drawn-elsewhere-p)
   ;; The pointer image a *client* has installed (wl_pointer.set_cursor), if
   ;; any, and where its hotspot is inside the image.  Drawn at the pointer
   ;; instead of the built-in arrow: the image is the client's statement about
   ;; what the pointer means where it happens to be (an I-beam over text, a
   ;; resize arrow on a border), and a compositor that always draws its own
   ;; arrow throws that away.  NIL means "no client image": the built-in arrow
   ;; is drawn, so a pointer never disappears over the bare output.
   (cursor-surface :initform nil :accessor scene-cursor-surface)
   (cursor-hotspot-x :initform 0 :accessor scene-cursor-hotspot-x)
   (cursor-hotspot-y :initform 0 :accessor scene-cursor-hotspot-y)
   ;; The image the *compositor* owns and draws as the pointer -- the built-in arrow,
   ;; or a resize arrow chosen from what is under the pointer -- and where its hotspot
   ;; sits inside the image.  Separate from the client's hotspot above because the two
   ;; pictures have different anchors: an arrow points with its corner, a resize arrow
   ;; is centred on the pointer.  CURSOR-OVERRIDE-P says the compositor's image is the
   ;; one to draw even when a client has installed one, which is what a gesture the
   ;; compositor owns asks for (D159).
   (cursor-image-hotspot-x :initform 0 :accessor scene-cursor-image-hotspot-x)
   (cursor-image-hotspot-y :initform 0 :accessor scene-cursor-image-hotspot-y)
   ;; The image for a cursor shape the *client* named (cursor-shape-v1), if any,
   ;; and where its hotspot sits.  It is a third picture beside the client's
   ;; surface and the compositor's own image: the client asked for a named shape,
   ;; the compositor drew the pixels, and a gesture the compositor owns may still
   ;; override it.  NIL CURSOR-SHAPE means no named shape is in force.
   (cursor-shape :initform nil :accessor scene-cursor-shape)
   (cursor-shape-octets :initform nil :accessor scene-cursor-shape-octets)
   (cursor-shape-width :initform 0 :accessor scene-cursor-shape-width)
   (cursor-shape-height :initform 0 :accessor scene-cursor-shape-height)
   ;; The picture's own pixel size, which is the layout size only when the art was
   ;; drawn at one device pixel per layout pixel.  A themed cursor on a 3/2 output
   ;; is a 24-pixel picture shown as a 16-pixel box, so the two numbers are not the
   ;; same and a sampler told the wrong one reads a stride that is not the image's.
   (cursor-shape-source-width :initform 0 :accessor scene-cursor-shape-source-width)
   (cursor-shape-source-height :initform 0 :accessor scene-cursor-shape-source-height)
   (cursor-shape-hotspot-x :initform 0 :accessor scene-cursor-shape-hotspot-x)
   (cursor-shape-hotspot-y :initform 0 :accessor scene-cursor-shape-hotspot-y)
   (cursor-override-p :initform nil :accessor scene-cursor-override-p)
   ;; Layout coordinate -> device pixel.  The tree, its positions, its sizes and
   ;; everything the compositor decides stay in layout coordinates; this is the
   ;; one number that turns them into the target's pixels.
   (scale :initarg :scale :initform 1 :accessor scene-scale)
   ;; Scratch regions for the per-frame clip and damage arithmetic, kept and
   ;; reused rather than allocated: a frame allocates none of them in steady
   ;; state, and growing the pool once is cheaper than a malloc per item per
   ;; frame (docs/memory-and-rendering.md §11).
   (regions :initform nil :accessor scene-regions))
  (:documentation
   "One output's tree, plus its overlay and its cursor.

The output size is here because the scene is the thing that knows what fits.
SCALE is the device pixels per layout coordinate.  The compositor still owns the
target, the background fill and the frame clock."))

(defun make-scene (width height &key (cursor-image (make-cursor-image)) (scale 1))
  "Return a SCENE for a WIDTH x HEIGHT output.

WIDTH and HEIGHT are layout coordinates and SCALE, defaulting to 1, is the
device pixels per layout coordinate.  CURSOR-IMAGE is the premultiplied
ARGB8888 octets of the built-in arrow and defaults to MAKE-CURSOR-IMAGE's arrow.
The scene starts with a root, an empty overlay and a visible cursor and no
other nodes.  Returns the scene."
  (let* ((root (make-instance 'tree-node))
         (overlay (make-instance 'tree-node))
         (cursor (make-instance 'image-node
                                :octets cursor-image
                                :width +cursor-width+
                                :height +cursor-height+)))
    (make-instance 'scene :width width :height height :scale scale
                          :root root :overlay overlay :cursor cursor)))

(defun set-scene-cursor-shape-image (scene shape octets width height
                                      &key hotspot-x hotspot-y
                                        source-width source-height)
  "Make SHAPE's image the named cursor SCENE draws for the client.

SHAPE is the keyword the client named, or NIL to withdraw the shape; OCTETS,
WIDTH and HEIGHT describe the compositor's picture for it, and HOTSPOT-X and
HOTSPOT-Y default to 0.  SOURCE-WIDTH and SOURCE-HEIGHT are the picture's own
pixel size and default to WIDTH and HEIGHT: a theme on a fractional output has
more pixels than the box it is shown in, and the sampler has to be told which.
The shape is drawn after a client's cursor surface and before the compositor's own
image, so a gesture that sets CURSOR-OVERRIDE-P still wins.  Passing NIL as SHAPE
clears the stored pixels.  Returns SCENE."
  (setf (scene-cursor-shape scene) shape
        (scene-cursor-shape-octets scene) (if shape octets nil)
        (scene-cursor-shape-width scene) (if shape (or width 0) 0)
        (scene-cursor-shape-height scene) (if shape (or height 0) 0)
        (scene-cursor-shape-source-width scene)
        (if shape (or source-width width 0) 0)
        (scene-cursor-shape-source-height scene)
        (if shape (or source-height height 0) 0)
        (scene-cursor-shape-hotspot-x scene) (if shape (or hotspot-x 0) 0)
        (scene-cursor-shape-hotspot-y scene) (if shape (or hotspot-y 0) 0))
  scene)

(defun set-scene-cursor-image (scene octets width height &key hotspot-x hotspot-y
                                                          source-width source-height)
  "Make OCTETS, drawn as a WIDTH x HEIGHT layout box, the pointer image SCENE draws.

The compositor owns this image: it is what is drawn when no client has installed a
cursor, and what is drawn instead of a client's while the scene's CURSOR-OVERRIDE-P is
true.  SOURCE-WIDTH and SOURCE-HEIGHT are the picture's own pixel size and default to
WIDTH and HEIGHT; a themed picture on a scale-2 output is twice the layout size, and
the node has to carry both numbers or the sampler reads the wrong stride.
HOTSPOT-X and HOTSPOT-Y default to 0, so an image drawn like the built-in arrow
points with its top-left corner; a resize arrow gives the centre of its 16x16 box and
therefore sits under the pointer.  Replacing the pixels in place is the whole operation
because a cursor is composited last and has no children.  Returns SCENE."
  (let ((cursor (scene-cursor scene)))
    (setf (bitmap-node-octets cursor) octets
          (bitmap-node-source-width cursor) (or source-width width 0)
          (bitmap-node-source-height cursor) (or source-height height 0)
          (node-width cursor) width
          (node-height cursor) height
          (scene-cursor-image-hotspot-x scene) (or hotspot-x 0)
          (scene-cursor-image-hotspot-y scene) (or hotspot-y 0))
    scene))

(defun scene-region (scene index)
  "Return scratch region number INDEX for SCENE, created on first use and reused
afterwards.

INDEX is zero-based; the pool grows by appending.  A region is only valid until
the next frame uses the same index, which is what lets one pool serve the clip
arithmetic without being cleared by hand."
  (let ((pool (scene-regions scene)))
    (if (< index (length pool))
        (nth index pool)
        (let ((region (render:make-region)))
          (setf (scene-regions scene) (append pool (list region)))
          region))))

;;; ---------------------------------------------------------------------------
;;; Tree operations
;;; ---------------------------------------------------------------------------

(defun scene-add-node (scene node &key (x 0) (y 0))
  "Put NODE on top of SCENE, at (X, Y) in output space.

X and Y are layout coordinates and default to 0.  NODE is appended to the root's
children, so it draws above its siblings, and its parent becomes the root.
Returns NODE."
  (setf (node-parent node) (scene-root scene)
        (node-x node) x
        (node-y node) y)
  ;; Appending is "on top" because drawing walks the list front to back.
  (setf (node-children (scene-root scene))
        (append (node-children (scene-root scene)) (list node)))
  node)

(defun scene-place-node-below (scene node &key below (x 0) (y 0))
  "Put NODE in SCENE's root directly beneath BELOW, at (X, Y).

BELOW is a sibling node or NIL; beneath it in draw order, so a decoration is
behind the window it belongs to rather than over it.  NIL puts NODE at the
bottom of the stack, below every other root child.  NODE is taken out of
whatever parent it had first, so placing a node twice moves it rather than
duplicating it.  Returns NODE."
  (scene-remove-node node)
  (let* ((root (scene-root scene))
         (children (node-children root))
         (position (and below (position below children :test #'eq))))
    (setf (node-parent node) root
          (node-x node) x
          (node-y node) y
          (node-children root)
          (if position
              (append (subseq children 0 position)
                      (list node)
                      (subseq children position))
              (cons node children))))
  node)

(defun scene-place-node-above (scene node &key above (x 0) (y 0))
  "Put NODE in SCENE's root directly above ABOVE, at (X, Y).

ABOVE is a sibling node or NIL; above it in draw order, so a frame's border is drawn
over the client whose corners it rounds.  NIL puts NODE on top of the stack, above
every other root child.  NODE is taken out of whatever parent it had first, so placing
a node twice moves it rather than duplicating it.  Returns NODE."
  (scene-remove-node node)
  (let* ((root (scene-root scene))
         (children (node-children root))
         (position (and above (position above children :test #'eq))))
    (setf (node-parent node) root
          (node-x node) x
          (node-y node) y
          (node-children root)
          (if position
              (append (subseq children 0 (1+ position))
                      (list node)
                      (subseq children (1+ position)))
              (append children (list node)))))
  node)

(defun scene-remove-node (node)
  "Take NODE out of its parent's children and clear its parent.

Idempotent: a node that has no parent is left alone.  Returns NODE."
  (let ((parent (node-parent node)))
    (when parent
      (setf (node-children parent) (remove node (node-children parent) :test #'eq)
            (node-parent node) nil)))
  node)

(defun scene-order-nodes (scene nodes anchor)
  "Make NODES one contiguous run among ANCHOR's siblings, in the order given.

ANCHOR is one of NODES and already has a parent; the run takes ANCHOR's place in
that parent's children, so the order of everything else is unchanged.  The parent is
whatever holds the anchor -- the scene's root for a window, the scene's overlay for a
lock surface -- which is what lets a sub-surface of either be gathered around it
without the caller knowing which.  A surface's node is placed by the compositor's
policy, and this is what gathers its sub-surfaces around it without moving the
window: the node stays where it was and the children are inserted just before or
just after it.  Nodes that are somewhere else are taken out of their parent and
adopted by ANCHOR's.  Returns NODES."
  (declare (ignore scene))
  (let ((parent (node-parent anchor)))
    (unless parent
      (return-from scene-order-nodes nodes))
    (dolist (node nodes)
      (unless (eq (node-parent node) parent)
        (scene-remove-node node)
        (setf (node-parent node) parent)))
    (let* ((children (node-children parent))
           (anchor-position (position anchor children :test #'eq)))
      (unless anchor-position
        (return-from scene-order-nodes nodes))
      (let* ((before (subseq children 0 anchor-position))
             (after (subseq children (1+ anchor-position)))
             (run (append (remove-if (lambda (child)
                                       (member child nodes :test #'eq))
                                     before)
                          nodes
                          (remove-if (lambda (child)
                                       (member child nodes :test #'eq))
                                     after))))
        (unless (equal run children)
          (setf (node-children parent) run))))
    nodes))

(defun node-raised (node)
  "Move NODE to the top of its parent's stacking order; returns it.

A client that commits a new buffer is asking for its window to come forward,
and raising is how the compositor answers that.  A node with no parent is
unchanged."
  (let ((parent (node-parent node)))
    (when parent
      (setf (node-children parent)
            (append (remove node (node-children parent) :test #'eq)
                    (list node))))
    node))

(defun node-position (node)
  "Return NODE's position in its parent's space as two values, X and Y."
  (values (node-x node) (node-y node)))

(defun scene-add-overlay-node (scene node &key (x 0) (y 0))
  "Put NODE in SCENE's overlay at (X, Y), above every window and below the
cursor.

X and Y are layout coordinates and default to 0.  The overlay is how a
compositor draws something outside the desktop: the Alt+Tab switcher's
panel and titles.  NODE's parent becomes the overlay, which is not a child of
SCENE-ROOT.  Nothing that hit-tests, cycles, raises or re-clamps walks the
overlay, so an overlay node cannot be clicked, focused or moved by accident.
Returns NODE."
  (let ((overlay (scene-overlay scene)))
    (setf (node-parent node) overlay
          (node-x node) x
          (node-y node) y)
    ;; Appending is "on top", as in SCENE-ADD-NODE.
    (setf (node-children overlay)
          (append (node-children overlay) (list node))))
  node)

(defun scene-clear-overlay (scene)
  "Take everything out of SCENE's overlay; returns how many nodes there were.

Idempotent, and the one call a compositor makes when its overlay goes away: the
next frame's draw list no longer contains those nodes, so the damage diff
repaints what they were covering."
  (let ((overlay (scene-overlay scene)))
    (prog1 (length (node-children overlay))
      (dolist (child (node-children overlay))
        (setf (node-parent child) nil))
      (setf (node-children overlay) nil))))

(defun set-node-position (node x y)
  "Move NODE to (X, Y) in its parent's space; returns NODE.

X and Y are layout coordinates.  Moving is cheap and keeps the node, so callers
that animate a position call this once per frame."
  (setf (node-x node) x
        (node-y node) y)
  node)

(defun set-node-size (node width height)
  "Resize NODE to WIDTH x HEIGHT layout pixels; returns it.

WIDTH and HEIGHT are layout coordinates.  Only the sizes that are the
compositor's to set are accepted: a rectangle's (a border, a selection bar) and
an image node's (a cursor image).  A buffer node's size is its client's answer,
a text node's is its font's, and a snapshot's is the box it was taken for;
setting those would be a second truth about the same pixels.  Signals an error
for any other kind of node."
  (typecase node
    ((or rect-node image-node shadow-node)
     (setf (node-width node) width
           (node-height node) height)
     node)
    (t (error "~S has no size of its own to set" node))))

;;; ---------------------------------------------------------------------------
;;; Hit testing
;;; ---------------------------------------------------------------------------

(defun input-region-accepts-p (surface x y)
  "Return true when SURFACE takes input at its own (X, Y).

X and Y are surface-local coordinates, tested against the committed input
region: NIL for \"no region was ever set\", where the whole surface takes
input; :EMPTY for an empty wl_region, a common and legal way to make a surface
input-transparent; or a list of rectangles.  Honouring the rectangle list is
what makes the gap in a client-drawn shadow or popup clickable through."
  (let ((region (surface-input-region surface)))
    (cond ((null region) t)
          ((eq region :empty) nil)
          (t (loop for (rx ry width height) in region
                   thereis (and (<= rx x) (< x (+ rx width))
                                (<= ry y) (< y (+ ry height))))))))

(defun buffer-node-accepts-p (node x y)
  "Return true when (X, Y), in NODE's own space, lands on NODE's surface.

A surface with no current buffer, no mapped role or no area takes nothing."
  (let ((surface (buffer-node-surface node))
        (width (node-width node))
        (height (node-height node)))
    (and surface
         (surface-mapped-p surface)
         (plusp width)
         (plusp height)
         (<= 0 x) (< x width)
         (<= 0 y) (< y height)
         (input-region-accepts-p surface x y))))

(defun node-accepts-p (node x y)
  "Return true when NODE takes input at (X, Y) in NODE's own space.

Only buffer nodes and rectangles can be hit; other kinds never are."
  (cond ((buffer-node-p node) (buffer-node-accepts-p node x y))
        ;; A rectangle is a part of the scene like any other and can be hit;
        ;; whether it *takes* input is the compositor's policy (it focuses
        ;; BUFFER-NODEs only).
        ((rect-node-p node)
         (and (plusp (node-width node)) (plusp (node-height node))
              (<= 0 x) (< x (node-width node))
              (<= 0 y) (< y (node-height node))))
        (t nil)))

(defun node-at (node x y)
  "Return the frontmost node under (X, Y), with (X, Y) in NODE's parent space.

Returns three values: the node, and the hit point's X and Y in that node's own
space; NIL for all three when nothing takes the point.  The walk is front to
back, so a window on top of another wins even where they overlap, which is the
whole point of a stacking order.  A node whose HIT-TEST-P is NIL is passed
through: the compositor drew it, but it is not a thing to click."
  (when (and (node-visible-p node) (node-hit-test-p node))
    (let* ((sx (if (plusp (node-scale-x node)) (node-scale-x node) 1.0))
           (sy (if (plusp (node-scale-y node)) (node-scale-y node) 1.0))
           (lx (/ (- x (node-x node)) sx))
           (ly (/ (- y (node-y node)) sy)))
      (cond
        ((tree-node-p node)
         (dolist (child (reverse (node-children node)))
           (multiple-value-bind (hit hx hy) (node-at child lx ly)
             (when hit (return-from node-at (values hit hx hy))))))
        ((node-accepts-p node lx ly)
         (values node lx ly))))))

(defun scene-hit-test (scene x y)
  "Return the frontmost node under (X, Y) in output space; three values like
NODE-AT.

A point with nothing under it returns NIL for all three values: there is no
background node, so the bare output is genuinely nothing, and the compositor
treats it as \"no surface takes this input\" rather than as a window."
  (node-at (scene-root scene) x y))

;;; ---------------------------------------------------------------------------
;;; Drawing: what to draw, where, and what has to be repainted
;;; ---------------------------------------------------------------------------
;;
;; A frame is three passes over one list.  SCENE-DRAW-LIST turns the tree into
;; draw items in device pixels, back to front; SCENE-DAMAGE-BETWEEN compares
;; this frame's list with the last one and says which pixels differ;
;; SCENE-RENDER-ITEMS draws the items, each through a clip that is its own
;; rectangle minus everything opaque above it and minus everything undamaged.
;;
;; One list is why the passes cannot disagree: the same rectangles decide the
;; damage and the draw, so a window that moved and a window that redrew are the
;; same kind of event to both.

(defstruct (draw-item (:constructor %make-draw-item))
  ;; NODE is what the damage diff matches on, and for the cursor item it is
  ;; always the scene's cursor node: a client's cursor image and the built-in
  ;; arrow are the same item with a different picture, not two things that come
  ;; and go.
  node
  (kind :rect)
  ;; Device pixels.
  (x 0) (y 0) (width 0) (height 0)
  ;; Where surface-local (0,0) is, in device pixels; buffer items only.
  (surface-x 0) (surface-y 0)
  surface
  buffer
  (transform 0)
  ;; :nearest or :bilinear, chosen once for the output's scale by SCALE-FILTER.
  (filter :nearest)
  colour
  octets
  ;; The bitmap's own pixel size, when it differs from the drawn size (a
  ;; cursor).
  (source-width 0) (source-height 0)
  ;; A rectangle's corner radius and border thickness, in device pixels; zero
  ;; radius is a square fill and a positive thickness strokes it.
  (radius 0) (thickness 0)
  ;; A backdrop blur radius in device pixels, or a shadow's soft falloff.
  (blur 0)
  ;; The node's effective opacity for this frame, from 0 to 1.
  (opacity 1.0)
  ;; A named effect for this item's picture and how strongly to apply it, or NIL
  ;; and 1.0 for the plain draw.
  effect
  (effect-progress 1.0)
  ;; Device rectangles this item hides completely, for opaque culling.
  opaque
  ;; Device rectangles where this item's content changed since the last frame.
  damage
  ;; The node's own clip rectangle in output-layout coordinates resolved to device
  ;; pixels by APPLY-NODE-CLIPS-TO-ITEMS, or NIL.  A reveal transition moves it.
  user-clip
  ;; A MESH struct for a bitmap, rectangle, text raster or shadow bent over a
  ;; grid, or NIL for the flat path.
  mesh
  (cursor-p nil)
  ;; The region this item is drawn through; NIL means unclipped.
  clip
  ;; A viewport-cropped item draws its whole buffer into an expanded rectangle
  ;; and is clipped to its destination; this is that destination in device
  ;; pixels, or NIL when no crop is in force.
  viewport-clip
  ;; The rounded clip of a buffer item, as (X Y WIDTH HEIGHT TL TR BR BL) in
  ;; device pixels, or NIL for the square path (D257).
  clip-rounded
  ;; The colour transformation from this buffer's image description to the
  ;; output's, or NIL when they are the same and the renderer can copy pixels.
  color-transform)

(defun mesh-signature (mesh)
  "A structure EQUAL can compare for MESH, or NIL when there is no warp."
  (when mesh
    (let ((points (mesh-points mesh)))
      (list (mesh-columns mesh) (mesh-rows mesh)
            (loop for index below (length points)
                  collect (let ((point (elt points index)))
                            (list (first point) (second point)
                                  (third point) (fourth point))))))))

(defun draw-item-signature (item)
  "What has to stay equal for two frames to draw the same pixels for ITEM.

Geometry is compared separately, because the damage diff needs the old
rectangle as well as the new one; this is the *content*: which buffer, which
bitmap, which colour."
  (list (draw-item-kind item)
        (draw-item-surface item)
        (draw-item-buffer item)
        (draw-item-transform item)
        (draw-item-colour item)
        (draw-item-octets item)
        (draw-item-width item)
        (draw-item-height item)
        (draw-item-source-width item)
        (draw-item-source-height item)
        (draw-item-filter item)
        (draw-item-viewport-clip item)
        (draw-item-radius item)
        (draw-item-thickness item)
        (draw-item-blur item)
        (draw-item-opacity item)
        (draw-item-effect item)
        (draw-item-effect-progress item)
        (mesh-signature (draw-item-mesh item))
        (draw-item-clip-rounded item)
        (render:color-transform-signature (draw-item-color-transform item))
        (draw-item-user-clip item)))

(declaim (inline scale-coordinate))
(defun scale-coordinate (value scale)
  "Return VALUE in layout coordinates as a device pixel index, rounded to
nearest.

SCALE is the output scale, device pixels per layout coordinate."
  (round (* value scale)))

(defun scale-length (value scale)
  "Return VALUE as a device length of at least one pixel at SCALE.

A visible thing is never zero wide, so a small layout length still covers one
pixel."
  (max 1 (round (* value scale))))

(defun scale-radius (value scale)
  "Return VALUE as a device length at SCALE, zero included.

A corner radius and a border thickness are unlike a width: zero is a value with a
meaning -- a square corner, no border -- so a small one rounds to zero instead of
being widened to a pixel."
  (max 0 (round (* value scale))))

(defun scale-filter (scale)
  "The sampler for a picture drawn on an output at SCALE.

A whole-number scale is a pixel copy at an integer ratio, and nearest-neighbour is
both faster and sharper than any interpolation.  A fractional scale is a ratio no
pixel grid shares -- a 2x buffer on a 3/2 output -- where nearest would drop or
duplicate rows and leave a window with a visible comb; there bilinear sampling is
the only honest answer.  The rule is about the output rather than each item so
that every item on one output samples the same way."
  (if (integerp scale) :nearest :bilinear))

(defun surface-local-rect-to-device (rect surface-x surface-y scale
                                     &optional surface-width surface-height)
  "Return RECT (X Y WIDTH HEIGHT), surface-local, as a device rectangle.

SURFACE-X and SURFACE-Y are where the surface's origin is in device pixels, so
this needs no origin for the node: a damage rectangle or an opaque region is
relative to the surface, which is relative to nothing else.  SCALE is the output
scale.

SURFACE-WIDTH and SURFACE-HEIGHT, when given, clip the rectangle to the surface
first, and every caller that has them passes them.  A client may name more
pixels than it has -- GTK damages (0, 0, INT_MAX, INT_MAX) for a whole-surface
repaint -- and scaling that by 2 gives 4294967294, which is not a rectangle
pixman can hold: it logged `Invalid rectangle passed` on every frame of a
nautilus session.  Damage outside the surface cannot mean anything, so it is
clipped here, in surface coordinates, before the scale can overflow."
  (destructuring-bind (x y width height) rect
    (let* ((x1 (max 0 x))
           (y1 (max 0 y))
           (x2 (min (+ x width) (or surface-width (+ x width))))
           (y2 (min (+ y height) (or surface-height (+ y height))))
           (clipped-width (max 0 (- x2 x1)))
           (clipped-height (max 0 (- y2 y1))))
      (list (+ surface-x (scale-coordinate x1 scale))
            (+ surface-y (scale-coordinate y1 scale))
            (if (plusp clipped-width) (scale-length clipped-width scale) 0)
            (if (plusp clipped-height) (scale-length clipped-height scale) 0)))))

(defmethod render:note-buffer-damage ((buffer srv:shm-buffer) surface damage)
  "Note which of BUFFER's pixels DAMAGE says the client changed.

BUFFER is an shm buffer and SURFACE the surface it was committed for.  A
client's damage is stated in the surface's coordinates, and a renderer that
keeps a copy of the pixels -- a GPU texture -- needs it in the buffer's, so each
rectangle goes through RENDER:SURFACE-RECT-TO-BUFFER-RECT, the seam's transform
table read backwards; the copy and the draw then cannot disagree about which
pixel is which.

The rectangles are unioned into one region with a generation count rather than
kept as a list of the previous frame's rectangles: two commits between two
frames are one upload, and the region is cleared only when every renderer's copy
has caught up with it, so a copy that is behind by one frame or ten is handed
everything it missed rather than a guess.  Returns BUFFER."
  (multiple-value-bind (layout-width layout-height) (surface-layout-size surface)
    (let ((region (srv:shm-buffer-damage buffer))
          (transform (or (srv:surface-buffer-transform surface) 0)))
      (unless region
        (setf region (setf (srv:shm-buffer-damage buffer) (render:make-region))))
      (dolist (rect damage)
        (destructuring-bind (x y width height)
            (render:surface-rect-to-buffer-rect rect layout-width layout-height
                                                (render:buffer-pixel-width buffer)
                                                (render:buffer-pixel-height buffer)
                                                transform)
          (render:region-add region x y width height)))
      ;; A commit that named no pixels changed none, and saying otherwise would
      ;; make every re-attach of an unchanged buffer an upload.
      (when damage
        (incf (srv:shm-buffer-damage-generation buffer)))))
  buffer)

(defmethod srv:buffer-destroyed ((buffer srv:shm-buffer))
  "Drop BUFFER's damage note and every renderer's copy of these pixels.

Returns BUFFER."
  (render:release-buffer-caches buffer)
  (let ((region (srv:shm-buffer-damage buffer)))
    (when region
      (render:destroy-region region)
      (setf (srv:shm-buffer-damage buffer) nil)))
  buffer)

(defun opaque-rects-from-surface (surface surface-x surface-y scale)
  "Return SURFACE's committed opaque region as device rectangles, or NIL when it
hides nothing.

SURFACE-X and SURFACE-Y are the surface's origin in device pixels and SCALE is
the output scale.  An XRGB8888 buffer is opaque everywhere by definition -- its
alpha bits are undefined and must not be blended -- so a client need not set a
region to get the benefit.  An ARGB buffer hides only what the client says it
does."
  (let ((buffer (and surface (surface-current-buffer surface))))
    (when buffer
      (if (render:buffer-opaque-p buffer)
          (multiple-value-bind (layout-width layout-height) (surface-layout-size surface)
            (list (list surface-x surface-y
                        (scale-length layout-width scale)
                        (scale-length layout-height scale))))
          (multiple-value-bind (layout-width layout-height) (surface-layout-size surface)
            (let ((region (surface-opaque-region surface)))
              (when region
                (loop for rect in region
                      collect (surface-local-rect-to-device
                               rect surface-x surface-y scale
                               layout-width layout-height)))))))))

(defun surface-clip-to-device (node origin-x origin-y scale layout-width layout-height)
  "NODE's clip, in device pixels at ORIGIN, or NIL when it draws the whole buffer.

ORIGIN-X and ORIGIN-Y are the surface's origin in device pixels, LAYOUT-WIDTH and
LAYOUT-HEIGHT its size in layout coordinates.  The clip is a surface-local rectangle,
so it maps through the same conversion as a damage rectangle and stays with the node
when the compositor moves it."
  (let ((clip (buffer-node-clip node)))
    (and clip
         (surface-local-rect-to-device clip origin-x origin-y scale
                                       layout-width layout-height))))

(defun rect-overlap (a b)
  "The overlap of device rectangles A and B, as (X Y WIDTH HEIGHT).

A zero width or height means they miss, which is a clip that draws nothing."
  (destructuring-bind (ax ay aw ah) a
    (destructuring-bind (bx by bw bh) b
      (let ((x1 (max ax bx))
            (y1 (max ay by))
            (x2 (min (+ ax aw) (+ bx bw)))
            (y2 (min (+ ay ah) (+ by bh))))
        (list x1 y1 (max 0 (- x2 x1)) (max 0 (- y2 y1)))))))

(defun rect-subtract-box (rect cut)
  "Return RECT minus CUT as a list of zero to four rectangles.

RECT and CUT are (X Y WIDTH HEIGHT) in device pixels.  A disjoint CUT answers RECT
unchanged; an overlapping one is split into the strips on its four sides, so the
pieces cover exactly the part of RECT outside CUT with no overlap."
  (destructuring-bind (rx ry rw rh) rect
    (destructuring-bind (cx cy cw ch) cut
      (let ((x1 (max rx cx)) (y1 (max ry cy))
            (x2 (min (+ rx rw) (+ cx cw))) (y2 (min (+ ry rh) (+ cy ch))))
        (if (or (>= x1 x2) (>= y1 y2))
            (list rect)
            (let ((pieces '()))
              (when (< rx x1) (push (list rx ry (- x1 rx) rh) pieces))
              (when (< x2 (+ rx rw)) (push (list x2 ry (- (+ rx rw) x2) rh) pieces))
              (when (< ry y1) (push (list x1 ry (- x2 x1) (- y1 ry)) pieces))
              (when (< y2 (+ ry rh))
                (push (list x1 y2 (- x2 x1) (- (+ ry rh) y2)) pieces))
              (nreverse pieces)))))))

(defun rounded-clip-opaque-rects (rects clip-rounded)
  "RECTS minus the corner squares of CLIP-ROUNDED that are rounded away.

RECTS are opaque device rectangles already clipped to CLIP-ROUNDED's bounding box.
Removing each rounded corner's square (not just the circular arc) is conservative: the
result never claims a pixel the rounded clip hides, which is what opaque culling needs
to be exact about the background."
  (destructuring-bind (cx cy cw ch tl tr br bl) clip-rounded
    (let ((cuts (remove nil (list
                             (when (plusp tl) (list cx cy tl tl))
                             (when (plusp tr)
                               (list (- (+ cx cw) tr) cy tr tr))
                             (when (plusp br)
                               (list (- (+ cx cw) br) (- (+ cy ch) br) br br))
                             (when (plusp bl)
                               (list cx (- (+ cy ch) bl) bl bl))))))
      (let ((current rects))
        (dolist (cut cuts current)
          (setf current
                (loop for rect in current
                      append (rect-subtract-box rect cut))))))))

(defun make-buffer-item (node surface x y scale &optional (opacity 1.0)
                                                   (scale-x 1.0) (scale-y 1.0)
                                                   effect (effect-progress 1.0)
                                                   color-transform)
  "Return a draw item for SURFACE drawn at X, Y, in device pixels.

X and Y are NODE's *accumulated* position in layout coordinates -- its own and every
ancestor's -- so a node under something that is itself placed is drawn where the frame
draws it rather than where it says it is relative to its parent.  COLLECT-DRAW-ITEMS
computes that position for every kind of node; a buffer node that read NODE-X itself was
the one kind that could disagree with the frame, and a picture taken from a window's own
origin is where that showed: the item landed at the window's place on the output instead
of at the picture's top-left, and a window far enough along the output fell outside the
picture entirely.

The item's destination is the surface's layout size, which a viewport may have
changed, and its source is the whole buffer unless the client set a viewport source
rectangle.  A source rectangle is drawn without asking the renderer to crop: the
whole buffer is stretched into an expanded rectangle and the item is clipped to its
destination, which is the same linear map seen from the other end.  NODE's CLIP, when
it has one, bounds the item as well, and the opaque rectangles are clipped with it so
what is not drawn cannot hide anything above it.  Damage and opaque rectangles stay in
the destination's coordinates."
  (let* ((buffer (surface-current-buffer surface))
         (buffer-scale (max 1 (or (surface-buffer-scale surface) 1)))
         (origin-x (scale-coordinate (+ x (surface-current-x surface)) scale))
         (origin-y (scale-coordinate (+ y (surface-current-y surface)) scale))
         (transform (or (surface-buffer-transform surface) 0)))
    (multiple-value-bind (display-width display-height)
        (render:buffer-display-size (render:buffer-pixel-width buffer)
                                    (render:buffer-pixel-height buffer)
                                    transform)
      (multiple-value-bind (layout-width layout-height) (surface-layout-size surface)
        (let* ((full-width (/ display-width buffer-scale))
               (full-height (/ display-height buffer-scale))
               (source (srv:surface-viewport-source surface))
               (draw-x origin-x)
               (draw-y origin-y)
               (draw-width (max 1 (round (* (scale-length layout-width scale) scale-x))))
               (draw-height (max 1 (round (* (scale-length layout-height scale) scale-y))))
               (clip (surface-clip-to-device node origin-x origin-y scale
                                            layout-width layout-height))
               (radii (buffer-node-clip-radii node))
               (rounded-clip
                 (let ((device-radii (and radii
                                          (mapcar (lambda (radius)
                                                    (scale-radius (max 0 radius) scale))
                                                  radii))))
                   (when (and device-radii (some #'plusp device-radii))
                     (let ((base (or clip
                                     (list origin-x origin-y
                                           (scale-length layout-width scale)
                                           (scale-length layout-height scale)))))
                       (append base device-radii)))))
               (clip-bounds (or clip (and rounded-clip (subseq rounded-clip 0 4))))
               (viewport-clip clip-bounds))
          (when source
            (destructuring-bind (source-x source-y source-width source-height) source
              (let ((x-scale (/ layout-width source-width))
                    (y-scale (/ layout-height source-height)))
                (setf draw-x (scale-coordinate
                              (- (+ x (surface-current-x surface))
                                 (* source-x x-scale))
                              scale)
                      draw-y (scale-coordinate
                              (- (+ y (surface-current-y surface))
                                 (* source-y y-scale))
                              scale)
                      draw-width (max 1 (round (* full-width x-scale scale scale-x)))
                      draw-height (max 1 (round (* full-height y-scale scale scale-y)))
                      viewport-clip (if clip-bounds
                                        (rect-overlap clip-bounds
                                                      (list origin-x origin-y
                                                            (scale-length layout-width scale)
                                                            (scale-length layout-height scale)))
                                        (list origin-x origin-y
                                              (scale-length layout-width scale)
                                              (scale-length layout-height scale)))))))
          (%make-draw-item
           :node node
           :kind :buffer
           :surface surface
           :buffer buffer
           :transform transform
           :x draw-x :y draw-y
           :width draw-width
           :height draw-height
           :surface-x origin-x
           :surface-y origin-y
           ;; A client's buffer is sampled at the output's scale over its own buffer
           ;; scale.  On a whole-number output that ratio is whole for every client,
           ;; so the buffer is copied pixel for pixel; on a fractional one it is not,
           ;; and the downscale is bilinear.
           :filter (scale-filter scale)
           :effect effect
           :effect-progress effect-progress
           :viewport-clip viewport-clip
           :clip-rounded rounded-clip
           :color-transform color-transform
           :opaque (if (and (>= opacity 1) (= scale-x 1.0) (= scale-y 1.0))
                       (let ((rects (opaque-rects-from-surface surface origin-x origin-y scale)))
                         (when clip-bounds
                           (setf rects
                                 (loop for rect in rects
                                       for overlap = (rect-overlap rect clip-bounds)
                                       when (and (plusp (third overlap))
                                                 (plusp (fourth overlap)))
                                         collect overlap)))
                         (if rounded-clip
                             (rounded-clip-opaque-rects rects rounded-clip)
                             rects))
                       nil)
           :damage (if (and (= scale-x 1.0) (= scale-y 1.0))
                       (loop for rect in (surface-damage-since-frame surface)
                             collect (surface-local-rect-to-device
                                      rect origin-x origin-y scale
                                      layout-width layout-height))
                       (list (list draw-x draw-y draw-width draw-height)))
           :cursor-p nil))))))

(defun client-cursor-usable-p (surface)
  "Return true when SURFACE is a pointer image that can be drawn right now.

SURFACE is the client's cursor surface, which is a wl_surface like any other:
it needs a current buffer and must not have been destroyed.  It is deliberately
*not* held to SURFACE-MAPPED-P: that predicate is about a surface's role being
mapped, and a cursor image is not a window; it is drawn whenever the client has
put pixels in it."
  (and surface
       (not (resource-destroyed-p surface))
       (let ((buffer (surface-current-buffer surface)))
         (and buffer (srv:buffer-usable-p buffer)))))

(defun make-cursor-item (scene scale)
  "Return the pointer's draw item, or NIL when the frame must not contain one.

SCALE is the output scale.  The item carries the client's image when one is
usable and the built-in arrow otherwise.  The arrow is drawn at 16x16 layout
pixels, so it grows with the output scale rather than being resampled to some
other size; it stays an arrow.  The sampler is the output's (SCALE-FILTER): a
whole scale keeps the arrow's hard edge, a fractional one interpolates it so the
edge is even."
  (let ((cursor (scene-cursor scene))
        (surface (scene-cursor-surface scene)))
    (cond
      ;; A backend that draws the pointer itself -- a cursor plane -- must not
      ;; get a second one painted into the frame under it, whichever kind it is.
      ((scene-cursor-drawn-elsewhere-p scene) nil)
      ((and (not (scene-cursor-override-p scene))
            (client-cursor-usable-p surface))
       (let* ((buffer (surface-current-buffer surface))
              (buffer-scale (max 1 (or (surface-buffer-scale surface) 1)))
              (transform (or (surface-buffer-transform surface) 0))
              ;; The hotspot is in layout coordinates, so it is subtracted
              ;; *before* scaling: that is what makes it mean what the protocol
              ;; says it means.
              (x (scale-coordinate (- (node-x cursor) (scene-cursor-hotspot-x scene)) scale))
              (y (scale-coordinate (- (node-y cursor) (scene-cursor-hotspot-y scene)) scale)))
         (multiple-value-bind (display-width display-height)
             (render:buffer-display-size (render:buffer-pixel-width buffer)
                                         (render:buffer-pixel-height buffer)
                                         transform)
           (%make-draw-item
            :node cursor
            :kind :buffer
            :surface surface
            :buffer buffer
            :transform transform
            :x x :y y
            :width (max 1 (round (/ (* display-width scale) buffer-scale)))
            :height (max 1 (round (/ (* display-height scale) buffer-scale)))
            :surface-x x
            :surface-y y
            :filter (scale-filter scale)
            :damage (multiple-value-bind (layout-width layout-height)
                        (surface-layout-size surface)
                      (loop for rect in (surface-damage-since-frame surface)
                            collect (surface-local-rect-to-device
                                     rect x y scale layout-width layout-height)))
            :cursor-p t))))
      ((and (not (scene-cursor-override-p scene))
            (scene-cursor-shape scene)
            (scene-cursor-visible-p scene))
       (%make-draw-item
        :node cursor
        :kind :image
        :x (scale-coordinate (- (node-x cursor)
                                (scene-cursor-shape-hotspot-x scene))
                             scale)
        :y (scale-coordinate (- (node-y cursor)
                                (scene-cursor-shape-hotspot-y scene))
                             scale)
        :width (scale-length (scene-cursor-shape-width scene) scale)
        :height (scale-length (scene-cursor-shape-height scene) scale)
        :octets (scene-cursor-shape-octets scene)
        :source-width (let ((source (scene-cursor-shape-source-width scene)))
                        (if (plusp source) source (scene-cursor-shape-width scene)))
        :source-height (let ((source (scene-cursor-shape-source-height scene)))
                         (if (plusp source) source (scene-cursor-shape-height scene)))
        :filter (scale-filter scale)
        :cursor-p t))
      ((and (scene-cursor-visible-p scene) (node-visible-p cursor))
       (%make-draw-item
        :node cursor
        :kind :image
        :x (scale-coordinate (- (node-x cursor) (scene-cursor-image-hotspot-x scene)) scale)
        :y (scale-coordinate (- (node-y cursor) (scene-cursor-image-hotspot-y scene)) scale)
        :width (scale-length (node-width cursor) scale)
        :height (scale-length (node-height cursor) scale)
        :octets (image-node-octets cursor)
        :source-width (node-width cursor)
        :source-height (node-height cursor)
        :filter (scale-filter scale)
        :cursor-p t))
      (t nil))))

;;; ---------------------------------------------------------------------------
;;; Pictures the compositor owns: a snapshot of a client's buffer, taken once
;;; ---------------------------------------------------------------------------
;;
;; A thumbnail is a *copy*, and the copy is the design.  Drawing the client's
;; buffer straight into a small rectangle looks simpler and is wrong three ways:
;; the buffer changes whenever the client draws, so the item's signature changes
;; and the panel repaints on every client frame; the client may destroy the
;; buffer while the overlay is up; and the result is a picture whose freshness
;; depends on what else happened to be damaged that frame.  Copying once, at the
;; resolution it will be shown at, makes the thumbnail a constant -- and a
;; constant is something a damage diff can reason about.
;;
;; What a picture is *of* is a window, not a surface, and a window is a surface
;; tree: CF.SNAPSHOT-WINDOW walks it where the nodes and the surfaces meet, and
;; builds the copy from the same draw items a frame draws.

(defun transform-node-mesh (mesh x y scale node-sx node-sy)
  "Transform MESH's local points by a node's position and scale, into device pixels.

X and Y are the node's accumulated layout position, NODE-SX and NODE-SY the
accumulated scale, and SCALE the output scale.  Returns a MESH of device points
with the UVs unchanged."
  (let ((points (mesh-points mesh)))
    (make-mesh
     (mesh-columns mesh) (mesh-rows mesh)
     (loop for index below (length points)
           for point = (elt points index)
           for px = (* scale (+ x (* node-sx (first point))))
           for py = (* scale (+ y (* node-sy (second point))))
           collect (list (round px) (round py) (third point) (fourth point))))))

(defun make-bitmap-mesh-item (node x y scale opacity node-sx node-sy
                              &key effect (effect-progress 1.0))
  "A draw item for bitmap NODE warped by its mesh, or NIL when its mesh is absent."
  (let* ((mesh (node-mesh node))
         (transformed (transform-node-mesh mesh x y scale node-sx node-sy))
         (source-width (bitmap-node-source-width node))
         (source-height (bitmap-node-source-height node)))
    (multiple-value-bind (bx by bw bh) (render:mesh-bounds (mesh-points transformed))
      (%make-draw-item
       :node node
       :kind :image
       :x bx :y by :width bw :height bh
       :octets (bitmap-node-octets node)
       :source-width (if (plusp source-width) source-width (node-width node))
       :source-height (if (plusp source-height) source-height (node-height node))
       :filter (scale-filter scale)
       :opacity opacity
       :effect effect
       :effect-progress effect-progress
       :mesh transformed
       :cursor-p nil))))

(defun make-bitmap-item (node x y scale &optional (opacity 1.0) (scale-x 1.0) (scale-y 1.0)
                                              effect (effect-progress 1.0))
  "Return a draw item for bitmap NODE.

X and Y are NODE's accumulated parent position in layout coordinates, and SCALE
is the output scale.  The picture's own size and the size it is drawn are two
different numbers: the cursor's are 16x16 pixels into 16x16 layout coordinates
(so 32x32 device pixels at scale 2), a snapshot's are equal by construction, and
neither is the other's business.  A picture drawn at a fractional ratio -- the
built-in 16-pixel arrow on a 3/2 output, 16 pixels into 24 -- is sampled
bilinearly so it keeps its shape instead of growing an uneven edge."
  (let ((width (max 1 (round (* (scale-length (node-width node) scale) scale-x))))
        (height (max 1 (round (* (scale-length (node-height node) scale) scale-y))))
        (source-width (bitmap-node-source-width node))
        (source-height (bitmap-node-source-height node)))
    (%make-draw-item :node node
                     :kind :image
                     :x (scale-coordinate x scale)
                     :y (scale-coordinate y scale)
                     :width width :height height
                     :octets (bitmap-node-octets node)
                     :source-width (if (plusp source-width) source-width width)
                     :source-height (if (plusp source-height) source-height height)
                     :filter (scale-filter scale)
                     :opacity opacity
                     :effect effect
                     :effect-progress effect-progress
                     :cursor-p nil)))

(defun layout-rect-overlap (a b)
  "The overlap of layout rectangles A and B, or NIL when they miss."
  (destructuring-bind (ax ay aw ah) a
    (destructuring-bind (bx by bw bh) b
      (let ((x1 (max ax bx)) (y1 (max ay by))
            (x2 (min (+ ax aw) (+ bx bw))) (y2 (min (+ ay ah) (+ by bh))))
        (when (and (< x1 x2) (< y1 y2))
          (list x1 y1 (- x2 x1) (- y2 y1)))))))

(defun effective-node-clip-rect (node)
  "NODE and its ancestors' clip rectangle in output-layout coordinates, or NIL."
  (let ((clip nil))
    (loop for current = node then (node-parent current)
          while current
          do (let ((own (node-clip-rect current)))
               (when own
                 (setf clip (if clip (layout-rect-overlap clip own) (copy-list own))))))
    clip))

(defun apply-node-clips-to-items (items scale)
  "Resolve each ITEM's node clip chain into a device rectangle on the item."
  (dolist (item items)
    (let* ((node (draw-item-node item))
           (clip (and node (effective-node-clip-rect node))))
      (when clip
        (destructuring-bind (x y width height) clip
          (let ((x1 (scale-coordinate x scale))
                (y1 (scale-coordinate y scale))
                (x2 (scale-coordinate (+ x width) scale))
                (y2 (scale-coordinate (+ y height) scale)))
            (setf (draw-item-user-clip item)
                  (list x1 y1 (max 0 (- x2 x1)) (max 0 (- y2 y1)))))))))
  items)

(defun collect-draw-items (node base-x base-y scale items &key (include-hidden nil)
                                                              (opacity 1.0)
                                                              (base-scale-x 1.0)
                                                              (base-scale-y 1.0)
                                                              (base-effect nil)
                                                              (base-effect-progress 1.0)
                                                              (apply-node-clips t)
                                                              (output-color-description nil))
  "Push NODE's subtree's draw items onto ITEMS, back to front; return ITEMS.

BASE-X and BASE-Y are NODE's parent's accumulated position in layout
coordinates, and SCALE is the output scale.  ITEMS accumulates in reverse draw
order because PUSH prepends, so the caller reverses the result.

A node that is not visible contributes nothing and leaves ITEMS alone: a hidden
window in the middle of a group must not take the items collected before it with
it, which is why the accumulator is returned outside the visibility test rather
than as the body of it.  INCLUDE-HIDDEN is for the one caller that is not drawing
a frame: a window's picture is taken from nodes the screen is not showing, because
a window on another workspace is exactly what an overlay is for."
  (when (or include-hidden (node-visible-p node))
    (let* ((own-sx (if (plusp (node-scale-x node)) (node-scale-x node) 1.0))
           (own-sy (if (plusp (node-scale-y node)) (node-scale-y node) 1.0))
           (layer-sx base-scale-x)
           (layer-sy base-scale-y)
           (node-sx (* layer-sx own-sx))
           (node-sy (* layer-sy own-sy))
           (x (+ base-x (* layer-sx (node-x node))))
           (y (+ base-y (* layer-sy (node-y node))))
           (effective-opacity
             (max 0.0 (min 1.0 (* opacity (node-opacity node)))))
           (effect (or (node-effect node) base-effect))
           (effect-progress (if (node-effect node)
                                (node-effect-progress node)
                                base-effect-progress)))
      (cond
        ((tree-node-p node)
         (dolist (child (node-children node))
           (setf items (collect-draw-items child x y scale items
                                           :include-hidden include-hidden
                                           :opacity effective-opacity
                                           :base-scale-x node-sx
                                           :base-scale-y node-sy
                                           :base-effect effect
                                           :base-effect-progress effect-progress
                                           :apply-node-clips nil
                                           :output-color-description output-color-description))))
        ((buffer-node-p node)
         (let* ((surface (buffer-node-surface node))
                (buffer (and surface (surface-current-buffer surface))))
           ;; A client may destroy its wl_buffer and still expect the picture to
           ;; stay up; the surface retains the pixels until it replaces them, so the
           ;; question is the buffer's own answer rather than the resource's.
           (when (and buffer
                      (srv:buffer-usable-p buffer)
                      (surface-mapped-p surface))
             (push (make-buffer-item node surface x y scale effective-opacity
                                     node-sx node-sy effect effect-progress
                                     (render:color-transform-for
                                      (srv:surface-image-description surface)
                                      output-color-description))
                   items))))
        ((rect-node-p node)
         (let* ((colour (rect-node-color node))
                (radius (scale-radius (rect-node-radius node) scale))
                (thickness (scale-radius (rect-node-thickness node) scale))
                (blur (scale-radius (rect-node-blur node) scale))
                (x0 (scale-coordinate x scale))
                (y0 (scale-coordinate y scale))
                (w (max 1 (round (* (scale-length (node-width node) scale) node-sx))))
                (h (max 1 (round (* (scale-length (node-height node) scale) node-sy))))
                (mesh (node-mesh node)))
           (if mesh
               ;; A warped shape is not a rectangle any more: its bounds include
               ;; the lattice displacement, and its opaque region cannot be used
               ;; for occlusion culling.
               (let* ((transformed (transform-node-mesh mesh x y scale node-sx node-sy)))
                 (multiple-value-bind (bx by bw bh)
                     (render:mesh-bounds (mesh-points transformed))
                   (push (%make-draw-item
                          :node node
                          :kind :rect
                          :x bx :y by :width bw :height bh
                          :source-width w :source-height h
                          :colour colour :radius radius :thickness thickness :blur blur
                          :opacity effective-opacity
                          :mesh transformed
                          :cursor-p nil)
                         items)))
               (push (%make-draw-item
                      :node node
                      :kind :rect
                      :x x0 :y y0 :width w :height h
                      :colour colour :radius radius :thickness thickness :blur blur
                      :opacity effective-opacity
                      ;; A rectangle with a translucent colour hides nothing; an
                      ;; opaque one hides everything under it.  A rounded one, a
                      ;; stroked one, a blurred one and a faded one leave their
                      ;; corners, their interior or their backdrop showing, so they
                      ;; hide only what they actually paint opaquely.
                      :opaque (when (and (= 255 (ldb (byte 8 24) colour))
                                         (zerop radius) (zerop thickness) (zerop blur)
                                         (>= effective-opacity 1))
                                (list (list x0 y0 w h)))
                      :cursor-p nil)
                     items))))
        ((shadow-node-p node)
         (let* ((blur (scale-radius (shadow-node-blur node) scale))
                (radius (scale-radius (shadow-node-radius node) scale))
                (x0 (scale-coordinate x scale))
                (y0 (scale-coordinate y scale))
                (w (max 1 (round (* (scale-length (node-width node) scale) node-sx))))
                (h (max 1 (round (* (scale-length (node-height node) scale) node-sy))))
                (mesh (node-mesh node)))
           (if mesh
               (let* ((transformed (transform-node-mesh mesh x y scale node-sx node-sy))
                      (footprint-w (+ w (* 2 blur)))
                      (footprint-h (+ h (* 2 blur))))
                 (multiple-value-bind (bx by bw bh)
                     (render:mesh-bounds (mesh-points transformed))
                   (push (%make-draw-item
                          :node node
                          :kind :shadow
                          :x bx :y by :width bw :height bh
                          :colour (shadow-node-colour node)
                          :radius radius :blur blur
                          :source-width footprint-w :source-height footprint-h
                          :opacity effective-opacity
                          :mesh transformed
                          :cursor-p nil)
                         items)))
               (push (%make-draw-item
                      :node node
                      :kind :shadow
                      :x (- x0 blur) :y (- y0 blur)
                      :width (+ w (* 2 blur)) :height (+ h (* 2 blur))
                      :colour (shadow-node-colour node)
                      :radius radius :blur blur
                      :opacity effective-opacity
                      :cursor-p nil)
                     items))))
        ((bitmap-node-p node)
         ;; A cursor image and a window's snapshot are the same kind of thing to
         ;; the renderer -- pixels the compositor owns, drawn into a device
         ;; rectangle -- and differ only in whether that rectangle is the
         ;; picture's own size.  A mesh bends the picture over its own grid.
         (push (if (node-mesh node)
                   (make-bitmap-mesh-item node x y scale effective-opacity node-sx node-sy
                                          :effect effect :effect-progress effect-progress)
                   (make-bitmap-item node x y scale effective-opacity node-sx node-sy
                                     effect effect-progress))
               items))
        ((text-node-p node)
         ;; Rasterised at the output's scale and drawn at the size it came back:
         ;; a shaped raster is already the device size it is shown at, so text is
         ;; crisp at any scale rather than an upscaled 5x7 picture.  The bitmap
         ;; fallback font has whole-pixel cells, so it is rastered at the next
         ;; whole scale and drawn smaller, which is why the drawn size is derived
         ;; from the raster's own scale rather than assumed equal.  Empty text has
         ;; no item at all.
         (multiple-value-bind (octets width height raster-scale)
             (text-node-raster node scale)
           (when (and (plusp width) (plusp height))
             (let* ((filter (if (= raster-scale scale)
                                :nearest
                                (scale-filter scale)))
                    (mesh (node-mesh node)))
               (if mesh
                   (let* ((transformed (transform-node-mesh mesh x y scale
                                                            node-sx node-sy)))
                     (multiple-value-bind (bx by bw bh)
                         (render:mesh-bounds (mesh-points transformed))
                       (push (%make-draw-item :node node
                                              :kind :image
                                              :x bx :y by :width bw :height bh
                                              :octets octets
                                              :source-width width
                                              :source-height height
                                              :filter filter
                                              :opacity effective-opacity
                                              :effect effect
                                              :effect-progress effect-progress
                                              :mesh transformed
                                              :cursor-p nil)
                             items)))
                   (let* ((drawn-width (max 1 (round (* width (/ scale raster-scale)
                                                        node-sx))))
                          (drawn-height (max 1 (round (* height (/ scale raster-scale)
                                                         node-sy)))))
                     (push (%make-draw-item :node node
                                            :kind :image
                                            :x (scale-coordinate x scale)
                                            :y (scale-coordinate y scale)
                                            :width drawn-width :height drawn-height
                                            :octets octets
                                            :source-width width
                                            :source-height height
                                            :filter filter
                                            :opacity effective-opacity
                                            :effect effect
                                            :effect-progress effect-progress
                                            :cursor-p nil)
                           items))))))))))
  (when apply-node-clips
    (apply-node-clips-to-items items scale))
  items)

(defun offset-draw-item (item dx dy)
  "Shift every device rectangle ITEM carries by DX and DY; return ITEM.

An item's place is not only its X and Y: the surface origin, the opaque
rectangles, the content damage and a viewport's destination are all in the same
space, and a compositor that moves a frame by moving only X and Y leaves damage
and occlusion behind in the old place.  Zero offsets leave the item alone, which
is the single-output case and allocates nothing."
  (unless (and (zerop dx) (zerop dy))
    (flet ((shift (rect)
             (list (+ (first rect) dx) (+ (second rect) dy)
                   (third rect) (fourth rect))))
      (incf (draw-item-x item) dx)
      (incf (draw-item-y item) dy)
      (incf (draw-item-surface-x item) dx)
      (incf (draw-item-surface-y item) dy)
      (setf (draw-item-opaque item) (mapcar #'shift (draw-item-opaque item))
            (draw-item-damage item) (mapcar #'shift (draw-item-damage item))
            (draw-item-viewport-clip item) (let ((clip (draw-item-viewport-clip item)))
                                            (and clip (shift clip)))
            (draw-item-clip-rounded item)
            (let ((clip (draw-item-clip-rounded item)))
              (and clip
                   (list (+ (first clip) dx) (+ (second clip) dy)
                         (third clip) (fourth clip)
                         (fifth clip) (sixth clip) (seventh clip) (eighth clip)))))))
  item)

(defun draw-item-intersects-rect-p (item x y width height)
  "Whether ITEM's own rectangle overlaps the device rectangle X, Y, WIDTH, HEIGHT."
  (and (< (draw-item-x item) (+ x width))
       (< x (+ (draw-item-x item) (draw-item-width item)))
       (< (draw-item-y item) (+ y height))
       (< y (+ (draw-item-y item) (draw-item-height item)))))

(defun scene-draw-list (scene &key (scale nil) origin-x origin-y clip
                                     output-color-description)
  "Return every draw item the scene would draw this frame, back to front, in
device pixels.

SCALE overrides the scene's scale.  The list holds the tree (the desktop), then
the overlay drawn over it, then the cursor: the overlay and the cursor are the
two things outside the tree, and neither is ever hit-tested.  This one list is
what the damage diff and the draw both read, so they cannot disagree about what
a frame contains.

ORIGIN-X and ORIGIN-Y, in layout coordinates, are the point the device
coordinates are measured from, and CLIP is a device rectangle: together they are
how one shared scene is drawn as several outputs.  An output at (1280, 0) draws
origin (1280, 0) with the clip (0, 0, its own device width and height), so an
item on another output lands outside the clip and is dropped rather than drawn
at a negative coordinate.  Both default to the whole scene at the origin, which
is the single-output frame."
  (let* ((scale (or scale (scene-scale scene)))
         ;; COLLECT-DRAW-ITEMS pushes onto the list it is given and returns the
         ;; new head, so each root is collected into NIL and the result reversed
         ;; into draw order.
         (items (nreverse (collect-draw-items (scene-root scene) 0 0 scale nil
                                              :output-color-description
                                              output-color-description)))
         (overlay (nreverse (collect-draw-items (scene-overlay scene) 0 0 scale nil
                                                :output-color-description
                                                output-color-description)))
         (cursor (make-cursor-item scene scale))
         ;; Appended, not pushed: the cursor is drawn *after* everything in the
         ;; tree, and a pointer that is drawn under a window is a pointer nobody
         ;; can see.
         (all (append items overlay (if cursor (list cursor) nil))))
    (if (or origin-x origin-y clip)
        (let ((dx (- (round (* (or origin-x 0) scale))))
              (dy (- (round (* (or origin-y 0) scale)))))
          (dolist (item all) (offset-draw-item item dx dy))
          (if clip
              (remove-if-not (lambda (item)
                               (draw-item-intersects-rect-p item (first clip)
                                                           (second clip)
                                                           (third clip)
                                                           (fourth clip)))
                             all)
              all))
        all)))

;;; ---------------------------------------------------------------------------
;;; Damage: what changed since the last frame
;;; ---------------------------------------------------------------------------

(defun item-rect (item)
  "Return ITEM's device rectangle as (X Y WIDTH HEIGHT)."
  (list (draw-item-x item) (draw-item-y item)
        (draw-item-width item) (draw-item-height item)))

(defun same-rect-p (a b)
  (and (= (draw-item-x a) (draw-item-x b))
       (= (draw-item-y a) (draw-item-y b))
       (= (draw-item-width a) (draw-item-width b))
       (= (draw-item-height a) (draw-item-height b))))

(defun item-order (items)
  "Return the nodes of ITEMS in order: what has to be equal for stacking not to
change."
  (mapcar #'draw-item-node items))

(defvar *visible-damage-scratch* nil
  "One region for VISIBLE-CONTENT-DAMAGE, allocated on first use.

Damage is computed once per frame, on the compositor's thread, and the
rectangles are copied out before the next call -- the same discipline the clip
pool follows.")

(defvar *blur-damage-scratch* nil
  "Scratch region for EXPAND-DAMAGE-FOR-BLUR, allocated on first use.")

(defun expand-damage-for-blur (items into)
  "Grow INTO until it covers every blurred shape whose backdrop it touches.

A blurred rectangle draws pixels derived from what is under it, so a change behind it
invalidates the whole visible shape plus the kernel's reach around it.  The expansion
is to a fixed point because one blurred rectangle's expanded area can reach another,
and the extra rectangles are also what redraws the items underneath, so the blur reads
fresh pixels rather than the previous frame's blurred result.  Returns INTO."
  (let ((scratch (or *blur-damage-scratch*
                     (setf *blur-damage-scratch* (render:make-region)))))
    (loop
      (let ((before (render:region-area into))
            (changed nil))
        (dolist (item items)
          (when (and (eq (draw-item-kind item) :rect)
                     (plusp (draw-item-blur item)))
            (let* ((pad (render:blur-padding (draw-item-blur item)))
                   (x (- (draw-item-x item) pad))
                   (y (- (draw-item-y item) pad))
                   (w (+ (draw-item-width item) (* 2 pad)))
                   (h (+ (draw-item-height item) (* 2 pad))))
              (render:region-copy scratch into)
              (render:region-intersect-rect scratch scratch x y w h)
              (unless (render:region-empty-p scratch)
                (render:region-add-box into (list x y w h))
                (setf changed t)))))
        (when (or (not changed)
                  (= before (render:region-area into)))
          (return into))))))

(defun scene-damage-between (previous current into)
  "Union into INTO the pixels that differ between PREVIOUS and CURRENT; returns
INTO.

PREVIOUS and CURRENT are this frame's and the last frame's draw-item lists, and
INTO is a region in device pixels.

Returns :FULL instead when the whole output has to be repainted: a stacking
change (raising a window uncovers the pixels under it and covers the pixels over
it, and a rectangle diff cannot see either).  The first frame is the caller's
business -- an empty scene and a never-drawn scene have the same item list, and
only the compositor knows which it has.

Two sources of damage, and both are needed.  *Geometry* -- a node that is new,
gone or somewhere else -- is the difference between the two lists, which is why
moving a window, moving a popup or moving the pointer needs no bookkeeping at
all.  *Content* -- a client that repainted part of its window -- is the damage
the client itself reported at commit, carried on the item.

**A client's damage counts only where it can be seen.**  An animating window
under an opaque one repaints itself sixty times a second and none of it reaches
the screen: counting that as a change would make every frame a whole-window
composite of whatever sits on top, from a buffer that window may be painting in
place at the time -- and that is a flash of the window above, one refresh long.
So each item's damage is intersected with what nothing opaque above it covers,
the same subtraction that decides the item's clip, done in the same
back-to-front order."
  (cond
    ((not (equal (item-order previous) (item-order current))) :full)
    (t
     (let ((covered (render:make-region)))
       (unwind-protect
            (progn
              ;; Content, back to front, so "what is above this item" is known.
              (loop for index from (1- (length current)) downto 0
                    for item = (nth index current)
                    for old = (find (draw-item-node item) previous
                                    :key #'draw-item-node)
                    do (progn
                         (when old
                           (dolist (rect (visible-content-damage item covered))
                             (render:region-add-box into rect)))
                         (dolist (rect (draw-item-opaque item))
                           (render:region-add-box covered rect))))
              ;; Geometry, front to back, and not culled: a rect that is painted
              ;; where it cannot be seen costs a composite and is never wrong.
              ;; A stacking change is :FULL above, so order changes never reach
              ;; here.
              (dolist (item current)
                (let ((old (find (draw-item-node item) previous :key #'draw-item-node)))
                  (cond
                    ((null old)
                     (render:region-add-box into (item-rect item)))
                    (t
                     (unless (same-rect-p old item)
                       (render:region-add-box into (item-rect old))
                       (render:region-add-box into (item-rect item)))
                     (unless (equal (draw-item-signature old) (draw-item-signature item))
                       (render:region-add-box into (item-rect item)))))))
              (dolist (old previous)
                (unless (find (draw-item-node old) current :key #'draw-item-node)
                  (render:region-add-box into (item-rect old))))
              (expand-damage-for-blur current into)
              into)
         (render:destroy-region covered))))))

(defun visible-content-damage (item covered)
  "Return ITEM's own damage as rectangles, minus what COVERED, the opaque items
above it, hides.

A scratch region, reused per call: the caller adds the rectangles to the frame's
change immediately, so nothing outlives the call."
  (let ((region *visible-damage-scratch*))
    (unless region
      (setf region (setf *visible-damage-scratch* (render:make-region))))
    (render:region-clear region)
    (dolist (rect (draw-item-damage item))
      (render:region-add-box region rect))
    (render:region-intersect-rect region region (draw-item-x item) (draw-item-y item)
                                  (draw-item-width item) (draw-item-height item))
    (render:region-subtract region region covered)
    (render:region-rectangles region)))

(defun scene-consume-damage (items)
  "Clear the content damage ITEMS carried, after a frame has painted it; returns
NIL.

Called once per drawn frame, after every output has drawn -- not per built list and not
per output: a frame that could not be drawn (no buffer from the parent yet) must keep its
damage for the frame that can, and a surface that spans two outputs is painted on both
before its damage is paid."
  (dolist (item items)
    (let ((surface (draw-item-surface item)))
      (when surface
        (setf (surface-damage-since-frame surface) nil))))
  nil)

;;; ---------------------------------------------------------------------------
;;; The draw
;;; ---------------------------------------------------------------------------

(defun scene-background-region (scene items damage &key rect)
  "Return where the output's background is visible this frame as a region in
device pixels: DAMAGE minus everything opaque.

The background is the bottom layer of a frame, so it is needed exactly where no
item paints over it opaquely; painted anywhere else it is a full-screen write
that the next item overwrites.  On a 3840x2160 VT with a 1630x1631 client that
is the largest single piece of work in a frame and the half of it that never
reaches a pixel, because the client's own opaque region covered its whole
window.  ITEMS is the frame's draw-item list and DAMAGE is a region, or NIL for
the whole output, which is measured from SCENE's size and scale.

The answer belongs to SCENE and is valid until the next call, which is what lets
one scratch region serve it: the caller paints it and nothing else."
  (let ((region (scene-region scene 0))
        (box (scene-region scene 1)))
    (if damage
        (render:region-copy region damage)
        ;; Device pixels, not layout: a scale-2 output fills a target twice the
        ;; size of its coordinate space, and a clip in layout coordinates would
        ;; fill a quarter of it.  RECT, when given, is the one output's device
        ;; rectangle, which is what a compositor drawing a shared scene into
        ;; several targets has to fill instead of the scene's whole size.
        (if rect
            (render:region-set-rect region (first rect) (second rect)
                                    (third rect) (fourth rect))
            (render:region-set-rect region 0 0
                                    (* (scene-width scene) (scene-scale scene))
                                    (* (scene-height scene) (scene-scale scene)))))
    (dolist (item items)
      (dolist (rect (draw-item-opaque item))
        (render:region-set-rect box (first rect) (second rect)
                                (third rect) (fourth rect))
        (render:region-subtract region region box)))
    region))

(defun scene-clip-regions (scene items damage)
  "Return one clip per item: its rectangle minus everything opaque above it and
minus the damage.

ITEMS is a draw-item list and DAMAGE a device-pixel region, or NIL for the whole
output.  The walk is front to back, the only order in which \"what is above\" is
known without looking ahead: the region covered so far is the union of the
opaque rectangles already passed.  A NIL clip means \"draw the item as it is\",
which is the common frame, where nothing opaque is above the item and the whole
output is being repainted; :EMPTY means the item is not drawn at all."
  (let* ((count (length items))
         (clips (make-list count))
         ;; Region 0 is SCENE-BACKGROUND-REGION's answer for this frame, so the
         ;; clip arithmetic starts at 1 and never overwrites it while it is
         ;; being painted.  Region 1 doubles as that function's own scratch box,
         ;; which is free by then: the background is computed and painted before
         ;; any clip is worked out.
         (covered (scene-region scene 1))
         (visible (scene-region scene 2))
         (pool-index 3))
    (render:region-clear covered)
    (loop for index from (1- count) downto 0
          for item = (nth index items)
          do (if damage
                 (render:region-intersect-rect
                  visible damage
                  (draw-item-x item) (draw-item-y item)
                  (draw-item-width item) (draw-item-height item))
                 (render:region-set-rect
                  visible
                  (draw-item-x item) (draw-item-y item)
                  (draw-item-width item) (draw-item-height item)))
             (render:region-subtract visible visible covered)
             (when (draw-item-viewport-clip item)
               (destructuring-bind (x y width height)
                   (draw-item-viewport-clip item)
                 (render:region-intersect-rect visible visible x y width height)))
             (when (draw-item-user-clip item)
               (destructuring-bind (x y width height)
                   (draw-item-user-clip item)
                 (render:region-intersect-rect visible visible x y width height)))
             (setf (nth index clips)
                   (cond
                     ;; :empty is "not drawn at all"; NIL is "drawn unclipped".
                     ((render:region-empty-p visible) :empty)
                     ((and (null damage)
                           (null (draw-item-viewport-clip item))
                           (render:region-empty-p covered))
                      nil)
                     (t (let ((clip (scene-region scene pool-index)))
                          (incf pool-index)
                          (render:region-copy clip visible)))))
             (dolist (rect (draw-item-opaque item))
               (render:region-add-box covered rect)))
    clips))

(defun draw-item (target item)
  "Draw ITEM onto TARGET through its clip.

TARGET is a render target and ITEM's clip, when it is non-NIL, is set as the
TARGET's clip; otherwise the clip is cleared.  The item's kind picks the
operation: a buffer composite, a rectangle fill, a soft shadow or a bitmap
composite.  OPACITY and a rectangle's BLUR are passed to the renderer; a fully
transparent item draws nothing at all, which matters for a blurred rectangle: a
fade to zero must not leave the blur behind.  An item's EFFECT, when present, is
applied to its device rectangle through the same clip after the picture is drawn;
rect and shadow items carry no effect.  Returns whatever the renderer call returns."
  (let ((clip (draw-item-clip item))
        (opacity (draw-item-opacity item)))
    (if clip
        (render:target-set-clip target clip)
        (render:target-clear-clip target))
    (when (plusp opacity)
      (let ((drew (ecase (draw-item-kind item)
        (:buffer
         (render:composite-buffer target (draw-item-buffer item)
                                  :x (draw-item-x item)
                                  :y (draw-item-y item)
                                  :width (draw-item-width item)
                                  :height (draw-item-height item)
                                  :transform (draw-item-transform item)
                                  :filter (draw-item-filter item)
                                  :opacity opacity
                                  :clip-rounded (draw-item-clip-rounded item)
                                  :color-transform (draw-item-color-transform item)))
        (:rect
         (let ((mesh (draw-item-mesh item)))
           (when (plusp (draw-item-blur item))
             (render:blur-backdrop target
                                   (draw-item-x item) (draw-item-y item)
                                   (draw-item-width item) (draw-item-height item)
                                   (draw-item-radius item)
                                   (draw-item-blur item)))
           (if mesh
               (render:fill-rounded-rect-mesh
                target
                (mesh-columns mesh) (mesh-rows mesh) (mesh-points mesh)
                (draw-item-source-width item) (draw-item-source-height item)
                (draw-item-radius item) (draw-item-thickness item)
                (draw-item-colour item)
                :opacity opacity)
               (cond
                 ((plusp (draw-item-thickness item))
                  (render:stroke-rounded-rect target
                                              (draw-item-x item) (draw-item-y item)
                                              (draw-item-width item) (draw-item-height item)
                                              (draw-item-radius item)
                                              (draw-item-thickness item)
                                              (draw-item-colour item)
                                              :opacity opacity))
                 ((plusp (draw-item-radius item))
                  (render:fill-rounded-rect target
                                            (draw-item-x item) (draw-item-y item)
                                            (draw-item-width item) (draw-item-height item)
                                            (draw-item-radius item)
                                            (draw-item-colour item)
                                            :opacity opacity))
                 (t
                  (render:fill-rect target (draw-item-x item) (draw-item-y item)
                                    (draw-item-width item) (draw-item-height item)
                                    (draw-item-colour item)
                                    :opacity opacity))))))
        (:shadow
         (let ((mesh (draw-item-mesh item)))
           (if mesh
               (render:fill-shadow-mesh target
                                        (mesh-columns mesh) (mesh-rows mesh)
                                        (mesh-points mesh)
                                        (draw-item-source-width item)
                                        (draw-item-source-height item)
                                        (draw-item-radius item)
                                        (draw-item-blur item)
                                        (draw-item-colour item)
                                        :opacity opacity)
               (render:fill-shadow-rect target
                                        (draw-item-x item) (draw-item-y item)
                                        (draw-item-width item) (draw-item-height item)
                                        (draw-item-radius item)
                                        (draw-item-blur item)
                                        (draw-item-colour item)
                                        :opacity opacity))))
        (:image
         (let ((mesh (draw-item-mesh item)))
           (if mesh
               (render:composite-bitmap-mesh target
                                             (draw-item-octets item)
                                             (draw-item-source-width item)
                                             (draw-item-source-height item)
                                             (mesh-columns mesh) (mesh-rows mesh)
                                             (mesh-points mesh)
                                             :filter (draw-item-filter item)
                                             :opacity opacity)
               (render:composite-bitmap target (draw-item-octets item)
                                        (draw-item-source-width item)
                                        (draw-item-source-height item)
                                        :x (draw-item-x item) :y (draw-item-y item)
                                        :dest-width (draw-item-width item)
                                        :dest-height (draw-item-height item)
                                        :filter (draw-item-filter item)
                                        :opacity opacity)))))))
        (when (and (draw-item-effect item)
                   (plusp (draw-item-effect-progress item))
                   (not (eq (draw-item-effect item) :none))
                   (or (not (member (draw-item-kind item) '(:buffer :image)))
                       drew))
          (render:apply-effect target
                               (draw-item-effect item)
                               (draw-item-x item) (draw-item-y item)
                               (draw-item-width item) (draw-item-height item)
                               :progress (draw-item-effect-progress item)))))))

(defun scene-render-items (scene target &key items damage blank)
  "Draw ITEMS onto TARGET; return the surfaces to release and present.

ITEMS defaults to SCENE's draw list.  DAMAGE is a region in device pixels, or
NIL for \"the whole target\".  An item whose clip is empty after damage and
occlusion is not drawn at all, but its surface is still returned, because a
client whose window is hidden behind another still has to get its buffer back
and its frame callback.

BLANK is the compositor's statement that the screen is blank: every clip is empty, so
nothing is painted, and the surfaces come back exactly as an empty clip gives them
back.  What a blank frame is for is the buffer release and the callback, not pixels.

The cursor is drawn last and is not returned: the compositor holds a cursor
image until the client replaces it rather than releasing it per frame, which is
what cursor images expect."
  (let* ((items (or items (scene-draw-list scene)))
         (clips (if blank
                    (make-list (length items) :initial-element :empty)
                    (scene-clip-regions scene items damage)))
         (drawn '()))
    ;; The draw is about to start, so the renderer is told: this is where a
    ;; renderer that keeps textures between frames ages them, before anything
    ;; can have used them, so a bound on that cache can never give back
    ;; something visible.
    (render:renderer-begin-pass (render:target-renderer target))
    (loop for item in items
          for clip in clips
          do (setf (draw-item-clip item) (if (eq clip :empty) nil clip))
             (unless (eq clip :empty)
               (draw-item target item))
             (when (and (eq (draw-item-kind item) :buffer)
                        (not (draw-item-cursor-p item)))
               (push (draw-item-surface item) drawn)))
    (render:target-clear-clip target)
    (nreverse drawn)))

(defun scene-render (scene target &key (scale nil) damage items)
  "Draw SCENE onto TARGET; returns (values drawn-surfaces items).

SCALE overrides the scene's scale.  ITEMS defaults to the scene's draw list.
DAMAGE is a region in device pixels, or NIL for the whole target, which is what
a compositor that does not track damage passes: this is SCENE-DRAW-LIST plus
SCENE-RENDER-ITEMS with the whole target as the damage.  Returns the surfaces to
release and present, and the item list that was drawn."
  (let ((items (or items (scene-draw-list scene :scale scale))))
    (values (scene-render-items scene target :items items :damage damage)
            items)))
;;; ---------------------------------------------------------------------------
;;; The built-in cursor
;;; ---------------------------------------------------------------------------
;;
;; No theme, no libxcursor, no Xcursor files: one cursor that is visibly a
;; pointer and provably drawn last is enough, and a 16x16 arrow from a table is
;; both.  A theme lookup would replace the table; the node, the hotspot and the
;; composite-last rule stay.

(defparameter +cursor-shape+
  '("X..............."
    "XX.............."
    "XWX............."
    "XWWX............"
    "XWWWX..........."
    "XWWWWX.........."
    "XWWWWWX........."
    "XWWWWWWX........"
    "XWWWWWWWX......."
    "XWWWWWWWWX......"
    "XWWWWWWWWWX....."
    "XWWWWWXXXXX....."
    "XWWXWWX........."
    "XWX.XWWX........"
    "XX..XWWX........"
    "X....XX.........")
  "The arrow: X is an opaque black outline, W opaque white, . transparent.")

(defun make-cursor-image ()
  "Return the cursor as premultiplied ARGB8888 octets, row-major, 16 x 16.

Both colours are opaque, so premultiplied and straight are the same numbers,
which is why this table can be written by hand without lying about colour."
  (let ((octets (make-array (* 4 +cursor-width+ +cursor-height+)
                            :element-type '(unsigned-byte 8)
                            :initial-element 0)))
    (loop for row in +cursor-shape+
          for y from 0
          do (loop for character across row
                   for x from 0
                   do (let ((argb (case character
                                    (#\X #xFF000000)
                                    (#\W #xFFFFFFFF)
                                    (t 0)))
                            (offset (* 4 (+ x (* +cursor-width+ y)))))
                        (when (plusp argb)
                          (setf (aref octets offset)          (ldb (byte 8 0) argb)
                                (aref octets (+ offset 1))     (ldb (byte 8 8) argb)
                                (aref octets (+ offset 2))     (ldb (byte 8 16) argb)
                                (aref octets (+ offset 3))     (ldb (byte 8 24) argb))))))
    octets))
