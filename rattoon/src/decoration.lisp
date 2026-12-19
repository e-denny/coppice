;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Frame decorations: the border and the bar a frame draws around its clients.
;;;;
;;;; A frame is the unit of arrangement and therefore the unit of drawing: one client is
;;;; a window, several are tabs, and the frame's own rectangle is what a border belongs
;;;; around.  The layout divides the space into frame rectangles; decoration does not
;;;; change that division.  FRAME-CONTENT-RECT insets a frame's rectangle by the border
;;;; and the bar, and that inner rectangle is what the shown client is configured to, so
;;;; a border is part of where a window is rather than something painted over it.
;;;;
;;;; A DECORATION is the set of values that say how: widths and radii, the colours of an
;;;; active and an inactive frame, and the bar's height, font and colours.  The values
;;;; come from SET-DECORATION, which a rule's :decoration plist may
;;;; override per window.  A frame resolves its decoration from the client it is showing,
;;;; so a tab group wears the decoration of its shown tab, and drawing reads the frame.
;;;;
;;;; The scene nodes are the frame's too.  A frame owns one background shape, one border
;;;; shape and one text node for the bar, created when the frame is first drawn and reused
;;;; afterwards.  The background is a rounded rectangle and the border is that rectangle
;;;; stroked, so a corner is round rather than four rectangles meeting.  They sit directly
;;;; beneath the frame's shown client in the scene's stacking order, so a window covers
;;;; its own bar's remainder and never the neighbour's border.

(in-package #:cl-user)

(in-package #:rattoon)

;;; ---------------------------------------------------------------------------
;;; Colours
;;; ---------------------------------------------------------------------------

(defun premultiply-colour (red green blue alpha)
  "The four channels RED, GREEN, BLUE and ALPHA as premultiplied 0xAARRGGBB.

The channels are 0 to 255.  The renderer's rectangles and images are premultiplied, so
a translucent colour is scaled before it is stored; an opaque colour is unchanged,
which is why every colour a user writes without an alpha keeps its exact value."
  (flet ((scale (channel) (round (* channel alpha) 255)))
    (logior (ash alpha 24)
            (ash (scale red) 16)
            (ash (scale green) 8)
            (scale blue))))

(defun parse-colour (string)
  "STRING, a CSS-order colour, as premultiplied 0xAARRGGBB, or NIL when it is not one.

The spelling is #RRGGBB or #RRGGBBAA, the order a person writing CSS already knows, and
the alpha last so a six-digit colour is the common case and needs no alpha.  Values are
hexadecimal and case-insensitive.  NIL means the text is not a colour, which is what
lets the configuration checker report it with the line it came from."
  (when (and (stringp string)
             (plusp (length string))
             (char= (char string 0) #\#))
    (let* ((digits (subseq string 1))
           (length (length digits)))
      (when (member length '(6 8) :test #'=)
        (let ((value (handler-case (parse-integer digits :radix 16)
                       (error () nil))))
          (when (and value (not (minusp value)))
            (if (= length 6)
                (premultiply-colour (ldb (byte 8 16) value)
                                    (ldb (byte 8 8) value)
                                    (ldb (byte 8 0) value)
                                    255)
                (premultiply-colour (ldb (byte 8 24) value)
                                    (ldb (byte 8 16) value)
                                    (ldb (byte 8 8) value)
                                    (ldb (byte 8 0) value)))))))))

;;; ---------------------------------------------------------------------------
;;; The values
;;; ---------------------------------------------------------------------------

(defstruct (decoration (:constructor %make-decoration))
  "How a frame draws itself: its border, its background and its bar.

BORDER-WIDTH is the thickness in layout pixels, all four sides alike, and RADIUS the
corner rounding of the background and the border -- a value the rectangle drawing does
not consume, and that a rounded-rectangle renderer reads.  BORDER-ACTIVE, BORDER-INACTIVE,
BACKGROUND-ACTIVE and BACKGROUND-INACTIVE are premultiplied 0xAARRGGBB, chosen by
whether the frame holds the keyboard.  BAR says whether a bar is drawn -- :AUTO,
:ALWAYS or :NEVER -- and BAR-HEIGHT its height in layout pixels; BAR-FONT is the font
description a shaped-text renderer reads, and the bitmap font draws the bar until one
is present.  TITLE-COLOUR-ACTIVE and TITLE-COLOUR-INACTIVE colour the text.
TAB-MAX-WIDTH and TAB-GAP are the widths a tab strip uses, and BAR-POSITION is :TOP or
:BOTTOM."
  (border-width 2)
  (border-active #xFF4A90D9)
  (border-inactive #xFF2A2A2A)
  (radius 0)
  ;; Backdrop blur radius in layout pixels, for a frosted frame background.  Zero
  ;; leaves the backdrop sharp, which is the built-in default.
  (blur 0)
  ;; A soft shadow under the frame: its blur radius (zero hides it), colour, and
  ;; offset from the frame rectangle.  The shadow follows the frame's corner radius.
  (shadow-blur 0)
  (shadow-colour #x80000000)
  (shadow-x 0)
  (shadow-y 4)
  (background-active #xFF1E1E1E)
  (background-inactive #xFF181818)
  (bar :auto)
  (bar-height 26)
  (bar-font "Inter 10")
  (title-colour-active #xFFFFFFFF)
  (title-colour-inactive #xFFA0A0A0)
  (tab-max-width 220)
  (tab-gap 2)
  (bar-position :top))

;; A DEFSTRUCT has no per-slot documentation, and SBCL keeps a function's documentation with
;; the name -- so the accessors' docstrings are attached here, where a REPL asking
;; (documentation 'decoration-bar 'function) finds them.
(setf (documentation 'decoration-border-width 'function)
      "The border's thickness in layout pixels, all four sides alike."
      (documentation 'decoration-border-active 'function)
      "The border colour of the frame holding the keyboard, premultiplied 0xAARRGGBB."
      (documentation 'decoration-border-inactive 'function)
      "The border colour of a frame without the keyboard."
      (documentation 'decoration-radius 'function)
      "Corner rounding of the border and background, in layout pixels; 0 is a plain rectangle."
      (documentation 'decoration-blur 'function)
      "Backdrop blur radius for the frame background, in layout pixels; 0 leaves it sharp."
      (documentation 'decoration-shadow-blur 'function)
      "Soft shadow falloff in layout pixels; 0 draws no shadow."
      (documentation 'decoration-shadow-colour 'function)
      "The shadow colour, premultiplied 0xAARRGGBB."
      (documentation 'decoration-shadow-x 'function)
      "Horizontal offset of the frame's shadow, in layout pixels."
      (documentation 'decoration-shadow-y 'function)
      "Vertical offset of the frame's shadow, in layout pixels."
      (documentation 'decoration-background-active 'function)
      "The background of the frame holding the keyboard, premultiplied 0xAARRGGBB."
      (documentation 'decoration-background-inactive 'function)
      "The background of a frame without the keyboard."
      (documentation 'decoration-bar 'function)
      "Whether a frame draws a title bar: :AUTO obeys the client's answer, :ALWAYS and :NEVER decide."
      (documentation 'decoration-bar-height 'function)
      "The title bar's height in layout pixels."
      (documentation 'decoration-bar-font 'function)
      "The font description shaped text draws a bar's title with; the bitmap font is the fallback."
      (documentation 'decoration-title-colour-active 'function)
      "The title text colour of the frame holding the keyboard."
      (documentation 'decoration-title-colour-inactive 'function)
      "The title text colour of a frame without the keyboard."
      (documentation 'decoration-tab-max-width 'function)
      "The widest a tab grows, in layout pixels, before its title is shortened with an ellipsis."
      (documentation 'decoration-tab-gap 'function)
      "The space between neighbouring tabs, in layout pixels."
      (documentation 'decoration-bar-position 'function)
      "Where the bar sits: :TOP above the content or :BOTTOM below it.")

(defun make-decoration (&rest plist)
  "A DECORATION with every value, those in PLIST replacing the defaults.

PLIST is keyword/value pairs, the same keys SET-DECORATION takes; the
configuration has already checked them, so this only fills in what it was not told.
Returns the decoration."
  (apply #'%make-decoration plist))

(defun decoration-plist (decoration)
  "DECORATION as a property list of the values a configuration may set.

The keys are the configuration's own, so a decoration and SET-DECORATION
say the same things in the same order; that is what lets a rule's overrides be merged
into a base without a second vocabulary.  Returns the list."
  (list :border-width (decoration-border-width decoration)
        :border-active (decoration-border-active decoration)
        :border-inactive (decoration-border-inactive decoration)
        :radius (decoration-radius decoration)
        :blur (decoration-blur decoration)
        :shadow-blur (decoration-shadow-blur decoration)
        :shadow-colour (decoration-shadow-colour decoration)
        :shadow-x (decoration-shadow-x decoration)
        :shadow-y (decoration-shadow-y decoration)
        :background-active (decoration-background-active decoration)
        :background-inactive (decoration-background-inactive decoration)
        :bar (decoration-bar decoration)
        :bar-height (decoration-bar-height decoration)
        :bar-font (decoration-bar-font decoration)
        :title-colour-active (decoration-title-colour-active decoration)
        :title-colour-inactive (decoration-title-colour-inactive decoration)
        :tab-max-width (decoration-tab-max-width decoration)
        :tab-gap (decoration-tab-gap decoration)
        :bar-position (decoration-bar-position decoration)))

(defun decoration-over (base overrides)
  "The decoration BASE is, with every key in OVERRIDES replaced by its value.

OVERRIDES is a property list as a rule's :decoration writes it, so a rule that names
one key changes that key and leaves the rest of the frame's chrome as the (decoration
...) section or the built-in default said.  Returns a new DECORATION."
  (apply #'make-decoration
         (loop for (key value) on (decoration-plist base) by #'cddr
               append (list key (if (member key overrides) (getf overrides key) value)))))

(defparameter +plain-decoration+
  (%make-decoration :border-width 0 :bar :never
                    :background-active #x00000000
                    :background-inactive #x00000000)
  "The decoration a frame has when the configuration says nothing about decorations.

No border, no bar and nothing behind the client: a session that has not asked for chrome
draws only its clients' rectangles and leaves the rest of the output as it was, which
makes a border something a configuration asks for rather than a built-in.  Every value
is still present, so a section that sets one key keeps the rest.")

(defparameter +bar-text-padding+ 4
  "Space between a bar's edge and its text, in layout pixels.")

(defun decoration-bar-drawn-p (decoration)
  "True when DECORATION draws a bar for a frame.

:AUTO and :ALWAYS draw one and :NEVER does not.  A client that has not asked for
server-side decoration is a client with no preference, so :AUTO draws the bar for it: a
frame with no title at all is worse than a frame whose title is doubled."
  (and (plusp (decoration-bar-height decoration))
       (not (eq (decoration-bar decoration) :never))))

;;; ---------------------------------------------------------------------------
;;; Geometry
;;; ---------------------------------------------------------------------------

(defun frame-content-insets (decoration)
  "Four values: the space DECORATION takes on the left, top, right and bottom of a frame.

The border is on every side and the bar on the top or the bottom, whichever
BAR-POSITION says.  This is the one statement of the division between a frame's chrome
and its content: FRAME-CONTENT-RECT subtracts these to place a client, and a caller that
has a content rectangle and wants the frame's own adds them back (a drag writing its
result into the model)."
  (let* ((border (max 0 (decoration-border-width decoration)))
         (bar (if (decoration-bar-drawn-p decoration)
                  (max 0 (decoration-bar-height decoration))
                  0))
         (top (if (eq (decoration-bar-position decoration) :bottom) 0 bar))
         (bottom (if (eq (decoration-bar-position decoration) :bottom) bar 0)))
    (values border (+ border top) border (+ border bottom))))

(defun frame-content-rect (decoration x y width height)
  "Four values: the rectangle inside DECORATION's border and bar in X, Y, WIDTH, HEIGHT.

X, Y, WIDTH and HEIGHT are a frame's outer rectangle, as its layout gives it.  The
border is taken from all four sides and the bar from the top or the bottom, whichever
BAR-POSITION says.  That inner rectangle is what the frame's shown client is configured
to, so dragging, hit testing and the client's own pixels all agree with the chrome.  A
frame too small to hold its chrome still answers a rectangle at least one pixel wide and
high, because a client is asked for a size and zero is not one."
  (multiple-value-bind (left top right bottom) (frame-content-insets decoration)
    (values (+ x left)
            (+ y top)
            (max 1 (- width left right))
            (max 1 (- height top bottom)))))

(defun frame-bar-rect (decoration x y width height)
  "The bar's rectangle inside DECORATION in X, Y, WIDTH, HEIGHT, or NIL.

Answers (X Y WIDTH HEIGHT) inside the frame's border, at the top or the bottom as
BAR-POSITION says, or NIL when DECORATION draws no bar.  The bar spans the frame's inner
width: the border is beside it, not over it."
  (when (decoration-bar-drawn-p decoration)
    (let* ((border (max 0 (decoration-border-width decoration)))
           (bar-height (max 0 (decoration-bar-height decoration)))
           (inner-x (+ x border))
           (inner-width (max 1 (- width (* 2 border))))
           (bar-y (if (eq (decoration-bar-position decoration) :bottom)
                      (- (+ y height) border bar-height)
                      (+ y border))))
      (list inner-x bar-y inner-width bar-height))))

(defun client-decoration-title (client)
  "CLIENT's title, else its application id, else the empty string.

The title is what a person reads, and the application id is the honest second choice: a
client that sets no title still says what it is."
  (or (and client (cf:window-title client)) ""))

(defun frame-title-text (frame)
  "The text FRAME's bar shows for its shown client.

An empty frame answers the empty string, which is a bar with no text rather than a bar
with nothing to say."
  (client-decoration-title (frame-shown-client frame)))

(defun client-prefers-client-side-decoration-p (client)
  "True when CLIENT draws its own window decorations.

The answer is the mode the compositor configured, which is not always the mode the client
asked for: a session that expects client-side decorations answers :CLIENT-SIDE to every
request, and the frame has to follow the answer or it draws a second title bar.  A
toplevel nothing has configured yet falls back to the mode it asked for, which is what a
client with a decoration object that has not been answered is.  A client that never bound
zxdg_decoration_manager_v1 has no preference at all and answers NIL: the compositor's
default applies."
  (let* ((shell (and client (srv:surface-shell-surface client)))
         (toplevel (and shell (srv:xdg-surface-role shell))))
    (and (typep toplevel 'srv:xdg-toplevel)
         (eq (or (srv:xdg-toplevel-decoration-mode-in-force toplevel)
                 (srv:xdg-toplevel-decoration-mode toplevel))
             :client-side))))

(defun frame-drawing-decoration (frame)
  "The decoration FRAME draws with: its own, unless its shown client draws its own chrome.

A frame whose bar mode is :AUTO consults the client's decoration negotiation: a client
that asked for client-side decorations draws its own title bar, so the frame draws the
border and no bar, and the client gets the whole frame content.  A client that never
asked has no preference, and a bar with a title is the better default.  :ALWAYS and
:NEVER do not consult the client at all.  The answer changes the content inset as well as
the drawing, which is why the layout asks this and not only the bar."
  (let ((decoration (or (frame-decoration frame) +plain-decoration+)))
    (if (and (eq (decoration-bar decoration) :auto)
             (client-prefers-client-side-decoration-p (frame-shown-client frame)))
        (decoration-over decoration (list :bar :never))
        decoration)))

(defun frame-tab-clients (frame)
  "The clients FRAME shows as tabs: its stack when it holds more than one, else NIL.

One client is a title, several are a tab strip (D163); a frame with none is an empty slot
with a bar and no text."
  (let ((stack (frame-stack frame)))
    (and (> (length stack) 1) (copy-list stack))))

(defun decoration-text-font (decoration)
  "The Pango font description DECORATION's bar text is shaped with, or NIL.

NIL means the built-in 5x7 bitmap font: an empty or missing font is not a shaped
font, and CF.TEXT falls back to the bitmap anyway when Pango is unavailable."
  (let ((font (decoration-bar-font decoration)))
    (and font (plusp (length (string-trim " " font))) font)))

(defun frame-tab-layout (frame decoration x y width height)
  "The tabs FRAME's bar shows, as a list of (CLIENT X Y WIDTH HEIGHT TEXT).

X, Y, WIDTH and HEIGHT are the frame's outer rectangle and DECORATION its values.  A
frame with fewer than two clients answers NIL: its bar is a title, not a strip.  The tabs
share the bar's inner width -- each as wide as its natural text size, capped by
TAB-MAX-WIDTH, or equally narrowed when they would not all fit -- separated by TAB-GAP.
TEXT is the client's title; the tab node bounds it to the space inside the tab and
ellipsises it when it is drawn.  The same list is what is drawn and what a press is
tested against, so a tab cannot look one width and be clicked at another."
  (let ((clients (frame-tab-clients frame)))
    (when (and clients (decoration-bar-drawn-p decoration))
      (let* ((bar (frame-bar-rect decoration x y width height))
             (gap (max 0 (decoration-tab-gap decoration)))
             (max-width (max 1 (decoration-tab-max-width decoration)))
             (count (length clients))
             (room (- (third bar) (* 2 +bar-text-padding+)
                      (* gap (1- count))))
             (natural (floor (max 0 room) count))
             (tab-width (max 1 (min max-width natural)))
             (bar-y (second bar))
             (bar-height (fourth bar)))
        (loop for client in clients
              for index from 0
              for tab-x = (+ (first bar) +bar-text-padding+
                             (* index (+ tab-width gap)))
              collect (list client tab-x bar-y tab-width bar-height
                            (client-decoration-title client)))))))

;;; ---------------------------------------------------------------------------
;;; The nodes a frame draws
;;; ---------------------------------------------------------------------------

(defstruct (frame-decoration-nodes (:constructor %make-frame-decoration-nodes))
  "The scene nodes one frame draws its decoration with.

SHADOW is the soft shadow behind the frame, hidden when the decoration draws none;
BACKGROUND is the rounded rectangle behind the frame's contents; BORDER is the same
rectangle stroked, the frame's visible edge; TITLE is the text node a one-client bar
draws; TABS is an alist from client to that client's text node, used when the frame holds
several; HIGHLIGHT is the accent under the shown tab.  ANCHOR is the client node the
block is placed beneath, so the block follows the tab the frame shows.  RECT, ACTIVE,
VISIBLE and DECORATION are the values the last drawing used, which is what lets a commit
redraw a bar without being told the frame's geometry again.  SCENE is the scene the nodes
belong to."
  (scene nil)
  (shadow nil)
  (background nil)
  (border nil)
  (title nil)
  (tabs nil)
  (highlight nil)
  ;; The unfocused-window shade and the rule-opacity target the animation
  ;; layer reads and writes; the shade is a rect node drawn between a client
  ;; and its border, hidden when its opacity is zero.
  (shade nil)
  (shade-target 0d0)
  (opacity-target 1d0)
  (anchor nil)
  (rect nil)
  (active nil)
  (visible nil)
  (decoration nil))

(defun make-frame-decoration-nodes (scene)
  "The nodes a frame draws with in SCENE, created but not yet placed.

One background shape, one border shape, one text node for a title and one accent for the
shown tab, all one pixel square until the first drawing sizes them.  Tab text nodes are
created as the frame's stack grows.  None of them is hit-testable: the chrome is drawn
for its frame, not for the pointer, and the border is drawn above its client, so a node
that took the pointer would swallow every press on the window it surrounds.  Returns the
node record."
  (let ((nodes
          (%make-frame-decoration-nodes
           :scene scene
           :shadow (scene:make-shadow-node 1 1 0)
           :background (scene:make-rect-node 1 1 0)
           :border (scene:make-rect-node 1 1 0 :thickness 1)
           :title (scene:make-text-node "")
           :highlight (scene:make-rect-node 1 1 0)
           :shade (scene:make-rect-node 1 1 0))))
    (dolist (node (list (frame-decoration-nodes-shadow nodes)
                        (frame-decoration-nodes-background nodes)
                        (frame-decoration-nodes-border nodes)
                        (frame-decoration-nodes-title nodes)
                        (frame-decoration-nodes-highlight nodes)
                        (frame-decoration-nodes-shade nodes)))
      (setf (scene:node-hit-test-p node) nil))
    (setf (scene:node-visible-p (frame-decoration-nodes-shadow nodes)) nil
          (scene:node-visible-p (frame-decoration-nodes-shade nodes)) nil
          (scene:node-opacity (frame-decoration-nodes-shade nodes)) 0d0)
    nodes))

(defun decoration-nodes (frame scene)
  "FRAME's decoration nodes in SCENE, creating them on first use."
  (or (frame-decoration-nodes frame)
      (setf (frame-decoration-nodes frame) (make-frame-decoration-nodes scene))))

(defun place-decoration-nodes (nodes anchor)
  "Put NODES' rectangles and text around ANCHOR in NODES' scene.

ANCHOR is the frame's shown client node, or NIL for a frame with no visible client, in
which case the block goes to the bottom of the stack.  The background, the title and
the tabs go beneath the client, which is what makes a decoration belong to the window it
surrounds: a client raised by a click takes them with it only as far as the block's own
place in the stack allows, and a tab that is not shown has no decoration of its own.
The border is the exception and goes directly above the client: its rounded corners are
part of the ring, and the content rectangle is square at its corners, so a border drawn
underneath would be covered there by the client's own pixels -- square corners over a
rounded frame.  Above the client, the ring rounds the corner and the frame's outline is
what the person sees.  Returns NODES."
  (let* ((scene (frame-decoration-nodes-scene nodes))
         (shadow (frame-decoration-nodes-shadow nodes))
         (background (frame-decoration-nodes-background nodes))
         (border (frame-decoration-nodes-border nodes))
         (title (frame-decoration-nodes-title nodes))
         (tabs (mapcar #'cdr (frame-decoration-nodes-tabs nodes)))
         (highlight (frame-decoration-nodes-highlight nodes)))
    (cond
      (anchor
       ;; Beneath a node is inserted immediately before it, so the order of insertion is
       ;; the order of drawing; the border is placed separately, above the client.
       (dolist (node (append (list shadow background title) tabs (list highlight)))
         (scene:scene-place-node-below scene node :below anchor))
       (scene:scene-place-node-above scene border :above anchor))
      (t
       ;; No client to hang the chrome on: the whole block sits at the bottom of the
       ;; stack, and each insertion there goes beneath the last, so it is placed in
       ;; reverse.
       (dolist (node (reverse (append (list shadow background border title) tabs
                                      (list highlight))))
         (scene:scene-place-node-below scene node))))
    (setf (frame-decoration-nodes-anchor nodes) anchor))
  nodes)

(defun set-decoration-rect (node x y width height colour visible &key (radius 0)
                                                                      (thickness 0)
                                                                      (blur 0))
  "Draw NODE as a shape at X, Y, WIDTH, HEIGHT in COLOUR, or hide it.

RADIUS rounds the corners, THICKNESS strokes the outline rather than filling it, and
BLUR frosts the backdrop under the shape before it is filled.  The same function draws
a frame's background and its border.  WIDTH and HEIGHT are at least one pixel, because
a node with no size has nothing to draw.  Returns NODE."
  (scene:set-node-position node x y)
  (scene:set-node-size node (max 1 width) (max 1 height))
  (setf (scene:rect-node-color node) colour
        (scene:rect-node-radius node) radius
        (scene:rect-node-thickness node) thickness
        (scene:rect-node-blur node) blur
        (scene:node-visible-p node) (and visible t))
  node)

(defun ensure-tab-node (nodes client)
  "NODES' text node for CLIENT, creating it when the frame's stack grew.

Returns two values: the node, and true when it was made now.  A node is kept for each
client so that rotating tabs reuses the rasters instead of allocating one per drawing."
  (let ((entry (assoc client (frame-decoration-nodes-tabs nodes) :test #'eq)))
    (if entry
        (values (cdr entry) nil)
        (let ((node (scene:make-text-node "")))
          (setf (scene:node-hit-test-p node) nil)
          (push (cons client node) (frame-decoration-nodes-tabs nodes))
          (values node t)))))

(defun prune-tab-nodes (nodes clients)
  "Drop NODES' text nodes for clients CLIENTS no longer holds.

Returns true when one was removed, which means the block has to be placed again."
  (let ((kept '())
        (removed nil))
    (dolist (entry (frame-decoration-nodes-tabs nodes))
      (if (member (car entry) clients :test #'eq)
          (push entry kept)
          (progn (scene:scene-remove-node (cdr entry))
                 (setf removed t))))
    (setf (frame-decoration-nodes-tabs nodes) (nreverse kept))
    removed))

(defun sync-frame-decoration (scene frame x y width height
                              &key (decoration (or (frame-decoration frame)
                                                   +plain-decoration+))
                                   (active nil)
                                   (visible t)
                                   (dim 0.0d0))
  "Draw FRAME's decoration in SCENE for the rectangle X, Y, WIDTH, HEIGHT.

DECORATION is the frame's values, ACTIVE says whether the frame holds the keyboard and
therefore which colours are used, and VISIBLE says whether the frame is on screen.  A
frame whose shown window has not drawn its first buffer is not on screen, whatever the
caller says: chrome around an empty rectangle is a flash, not a frame (D246).  The
frame's background, border, bar text and tab accent are created on first use and then
moved, resized, recoloured or hidden, so the nodes outlive a layout change and the
scene's own diff repaints only what changed.  The block is re-placed around the shown
client on every sync so that a raised client carries its chrome with it.  A frame with several clients draws one tab
per client, the shown one accented and the rest in the inactive title colour.  Returns
FRAME."
  (let* ((nodes (decoration-nodes frame scene))
         (background (frame-decoration-nodes-background nodes))
         (border-node (frame-decoration-nodes-border nodes))
         (title (frame-decoration-nodes-title nodes))
         (highlight (frame-decoration-nodes-highlight nodes))
         (anchor (let ((client (frame-shown-client frame)))
                   (and client (cf:surface-scene-node client))))
         ;; A frame whose window has been given its slot but has not drawn yet is not
         ;; on the screen: the chrome would be a box around nothing for the round trip
         ;; between the configure and the client's first buffer, which is exactly the
         ;; flash a window opening used to be (D246).  VISIBLE itself stays the caller's
         ;; answer -- that is what the nodes remember, so the sync that follows the
         ;; first buffer draws the frame -- and ON-SCREEN-P is what gets drawn now.
         (on-screen-p (and visible
                           (let ((shown (frame-shown-client frame)))
                             (or (null shown)
                                 (and (srv:surface-mapped-p shown)
                                      (srv:surface-current-buffer shown) t)))))
         (border (max 0 (decoration-border-width decoration)))
         (border-colour (if active
                            (decoration-border-active decoration)
                            (decoration-border-inactive decoration)))
         (background-colour (if active
                                (decoration-background-active decoration)
                                (decoration-background-inactive decoration)))
         (radius (max 0 (decoration-radius decoration)))
         (bar (frame-bar-rect decoration x y width height))
         (tabs (frame-tab-layout frame decoration x y width height))
         (shown (frame-shown-client frame)))
    (setf (frame-decoration-nodes-scene nodes) scene
          (frame-decoration-nodes-decoration nodes) decoration
          (frame-decoration-nodes-rect nodes) (list x y width height)
          (frame-decoration-nodes-active nodes) active
          (frame-decoration-nodes-visible nodes) visible)
    (prune-tab-nodes nodes (mapcar #'first tabs))
    ;; The text nodes have to exist before the block is placed, and the block has to be
    ;; placed before anything is positioned: placing it puts its nodes at the anchor,
    ;; which is the origin until the drawing below moves them.  So the placement comes
    ;; first and the rectangles after it -- the other order leaves the background and the
    ;; border of a frame that is drawn for the first time at the output's origin, at the
    ;; right size, until the next layout moves them (D217).
    (dolist (tab tabs)
      (destructuring-bind (client tab-x tab-y tab-width tab-height text) tab
        (declare (ignore tab-x tab-y tab-width tab-height text))
        (ensure-tab-node nodes client)))
    ;; The block is placed around its client on every sync, not only when the nodes are
    ;; made: a window that is focused, clicked or mapped has its client node raised to
    ;; the top of the stack, and its background, title, tab accent and border must
    ;; travel with it.  Left behind, the chrome stays under the other windows while the
    ;; client is over them, so overlapping windows show one frame's border around
    ;; another frame's pixels (D249).  Re-placing puts the background, title, tabs and
    ;; accent directly beneath the anchor and the border directly above it, wherever the
    ;; client now is; when nothing moved the order is the same and the scene's diff sees
    ;; no change.
    (place-decoration-nodes nodes anchor)
    (let ((shadow-node (frame-decoration-nodes-shadow nodes))
          (shadow-blur (max 0 (decoration-shadow-blur decoration)))
          (shadow-colour (decoration-shadow-colour decoration)))
      (when shadow-node
        (scene:set-node-position shadow-node
                                 (+ x (decoration-shadow-x decoration))
                                 (+ y (decoration-shadow-y decoration)))
        (scene:set-node-size shadow-node (max 1 width) (max 1 height))
        (setf (scene:shadow-node-radius shadow-node) radius
              (scene:shadow-node-blur shadow-node) shadow-blur
              (scene:shadow-node-colour shadow-node) shadow-colour
              (scene:node-visible-p shadow-node)
              (and on-screen-p shown (plusp shadow-blur)
                   (plusp (ldb (byte 8 24) shadow-colour))))))
    (set-decoration-rect background x y width height background-colour on-screen-p
                         :radius radius
                         :blur (if shown (max 0 (decoration-blur decoration)) 0))
    (set-decoration-rect border-node x y width height border-colour
                         (and on-screen-p (plusp border))
                         :radius radius :thickness border)
    (let ((shade-node (frame-decoration-nodes-shade nodes)))
      (when shade-node
        (multiple-value-bind (content-x content-y content-width content-height)
            (frame-content-rect decoration x y width height)
          (if (and on-screen-p shown anchor (plusp dim))
              (progn
                ;; The shade sits directly above the client so it darkens content
                ;; without darkening the border, with the border above it.
                (scene:scene-place-node-above scene shade-node :above anchor)
                (scene:scene-place-node-above scene border-node :above shade-node)
                (set-decoration-rect shade-node content-x content-y
                                     content-width content-height
                                     (logior (ash (round (* 255 (max 0d0 (min 1d0 dim)))) 24)
                                             0)
                                     t :radius 0))
              (progn
                (scene:scene-remove-node shade-node)
                (set-decoration-rect shade-node content-x content-y content-width
                                     content-height 0 nil :radius 0))))))
    (dolist (tab tabs)
      (destructuring-bind (client tab-x tab-y tab-width tab-height text) tab
        (multiple-value-bind (node made) (ensure-tab-node nodes client)
          (declare (ignore made))
          (setf (scene:text-node-text node) text
                (scene:text-node-font node) (decoration-text-font decoration)
                (scene:text-node-max-width node)
                (max 0 (- tab-width (* 2 +bar-text-padding+)))
                (scene:text-node-colour node)
                (if (and active (eq client shown))
                    (decoration-title-colour-active decoration)
                    (decoration-title-colour-inactive decoration)))
          (scene:set-node-position node (+ tab-x +bar-text-padding+)
                                   (+ tab-y (max 0 (floor (- tab-height
                                                             (scene:node-height node))
                                                          2))))
          (setf (scene:node-visible-p node) (and on-screen-p (plusp (length text)))))))
    (let ((shown-tab (find shown tabs :key #'first :test #'eq)))
      (if (and on-screen-p bar shown-tab)
          (destructuring-bind (client tab-x tab-y tab-width tab-height text) shown-tab
            (declare (ignore client text))
            (set-decoration-rect highlight tab-x
                                  (if (eq (decoration-bar-position decoration) :bottom)
                                      tab-y
                                      (- (+ tab-y tab-height) 2))
                                  tab-width 2 border-colour t))
          (setf (scene:node-visible-p highlight) nil)))
    (if tabs
        (setf (scene:node-visible-p title) nil)
        (if (and on-screen-p bar)
            (let* ((padding +bar-text-padding+)
                   (room (max 0 (- (third bar) (* 2 padding))))
                   (colour (if active
                               (decoration-title-colour-active decoration)
                               (decoration-title-colour-inactive decoration))))
              (setf (scene:text-node-text title) (frame-title-text frame)
                    (scene:text-node-font title) (decoration-text-font decoration)
                    (scene:text-node-max-width title) room
                    (scene:text-node-colour title) colour)
              (scene:set-node-position
               title
               (+ (first bar) padding)
               (+ (second bar) (max 0 (floor (- (fourth bar)
                                                (scene:node-height title))
                                             2))))
              (setf (scene:node-visible-p title)
                    (and (plusp (length (frame-title-text frame))) t)))
            (progn
              (setf (scene:text-node-text title) ""
                    (scene:node-visible-p title) nil))))
    ;; The bar's own rectangle is not a node: the frame's background is already the
    ;; colour behind it, and the text is drawn on that.  A frame with a bar and no
    ;; client therefore still shows the bar's colour and border, which is what makes an
    ;; empty slot visible before it is filled.
    frame))

(defun frame-tab-at (frame x y)
  "The client whose tab in FRAME contains the point X, Y, or NIL.

The bars that can be pressed are the ones that were drawn, so the answer is computed from
the rectangle and decoration the last drawing used: an undrawn frame has no tabs to hit."
  (let* ((nodes (frame-decoration-nodes frame))
         (rect (and nodes (frame-decoration-nodes-rect nodes)))
         (decoration (and nodes (frame-decoration-nodes-decoration nodes))))
    (when (and nodes rect decoration (frame-decoration-nodes-visible nodes))
      (destructuring-bind (rx ry rw rh) rect
        (dolist (tab (frame-tab-layout frame decoration rx ry rw rh))
          (destructuring-bind (client tx ty tw th text) tab
            (declare (ignore text))
            (when (and (<= tx x) (< x (+ tx tw)) (<= ty y) (< y (+ ty th)))
              (return-from frame-tab-at client))))))))

(defun frame-decoration-title (frame)
  "The text node FRAME's bar draws, or NIL before the frame has been drawn.

The node is the frame's own and outlives a title change, so a caller that wants to read
or check what the bar says asks the frame rather than searching the scene."
  (let ((nodes (frame-decoration-nodes frame)))
    (and nodes (frame-decoration-nodes-title nodes))))

(defun hide-frame-decoration (frame)
  "Take FRAME's decoration off the screen without forgetting its geometry.

Hiding is a frame that a hidden group owns: the nodes keep their place and size so that
showing the group again draws them where they were.  The node record's VISIBLE is set to
NIL as well, because that slot is what the *last drawing* left on the screen -- and a
hidden block is not on the screen.  Without it, a title change in a hidden group redraws
the bar (RESYNC-FRAME-DECORATION, from a client's commit) with the recorded visibility,
which is still true from before the group was hidden: the frame's background, border and
old title reappear over whatever the shown group is drawing (D216).  A hidden frame's
tabs also stop being pressable, since FRAME-TAB-AT answers from the same slot.  Returns
FRAME."
  (let ((nodes (frame-decoration-nodes frame)))
    (when nodes
      (dolist (node (append (list (frame-decoration-nodes-shadow nodes)
                                  (frame-decoration-nodes-background nodes)
                                  (frame-decoration-nodes-border nodes)
                                  (frame-decoration-nodes-title nodes)
                                  (frame-decoration-nodes-highlight nodes)
                                  (frame-decoration-nodes-shade nodes))
                            (mapcar #'cdr (frame-decoration-nodes-tabs nodes))))
        (when node
          (setf (scene:node-visible-p node) nil)))
      (setf (frame-decoration-nodes-visible nodes) nil))
    frame))

(defun remove-frame-decoration (frame)
  "Take FRAME's decoration nodes out of the scene.

A frame that is thrown away takes its chrome with it.  Hiding would be enough for the
picture and not for the scene: an invisible node stays in the draw list, so a session
that closes and reopens windows would collect them.  Idempotent.  Returns FRAME."
  (let ((nodes (frame-decoration-nodes frame)))
    (when nodes
      (dolist (node (append (list (frame-decoration-nodes-shadow nodes)
                                  (frame-decoration-nodes-background nodes)
                                  (frame-decoration-nodes-border nodes)
                                  (frame-decoration-nodes-title nodes)
                                  (frame-decoration-nodes-highlight nodes)
                                  (frame-decoration-nodes-shade nodes))
                            (mapcar #'cdr (frame-decoration-nodes-tabs nodes))))
        (when node (scene:scene-remove-node node)))
      (setf (frame-decoration-nodes-tabs nodes) nil)
      (setf (frame-decoration-nodes frame) nil)))
  frame)

(defun resync-frame-decoration (frame)
  "Draw FRAME's decoration again with the values the last drawing used.

A frame whose block is hidden stays hidden: HIDE-FRAME-DECORATION records that in the
values this reads, so a client committing in a group nobody is looking at updates a title
node that is not drawn rather than bringing the frame back (D216).

A client's title or application id can change without a layout: the client sets a new
title and commits, and the bar is the only thing that owes a different picture.  The
nodes remember the rectangle, the focus and the visibility, so the drawing is repeated
with them and only the changed text is new.  Does nothing for a frame that has never
been drawn.  Returns FRAME."
  (let* ((nodes (frame-decoration-nodes frame))
         (rect (and nodes (frame-decoration-nodes-rect nodes))))
    (when (and nodes rect)
      (destructuring-bind (x y width height) rect
        (sync-frame-decoration (frame-decoration-nodes-scene nodes) frame x y width height
                               :decoration (frame-decoration-nodes-decoration nodes)
                               :active (frame-decoration-nodes-active nodes)
                               :visible (frame-decoration-nodes-visible nodes))))
    frame))

;;; ---------------------------------------------------------------------------
;;; Configuring the chrome
;;; ---------------------------------------------------------------------------

(defun set-decoration (&rest options)
  "Set the chrome every frame starts from and return the plist it used.

OPTIONS are the keys MAKE-DECORATION takes -- :border-width, :radius, colours such as
\"#4c7899\", :bar, :bar-height and the rest -- and :client-side asks the session to
expect its clients to draw their own decorations.  A colour string is converted to the
renderer's premultiplied value here."
  (let* ((compositor (config-compositor))
         (client-side (getf options :client-side))
         (plist (config-decoration-plist
                 (plist-without-keys options '(:client-side)))))
    (setf (compositor-decoration compositor) (apply #'make-decoration plist)
          (compositor-client-side-decorations compositor) (and client-side t))
    (answer-decoration-modes compositor)
    (sync-decorations compositor)
    (apply-layout compositor)
    plist))
