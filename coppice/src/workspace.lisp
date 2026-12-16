;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; A group: an ordered arrangement of frames, and which client has focus.
;;;;
;;;; A group is policy state, not protocol state.  It names the clients a region has
;;;; chosen to show together and keeps the frame tree that arranges them.  The same
;;;; client can be in more than one group (a tag) or in exactly one (a desktop); that
;;;; choice is the region's, and the group itself is the same object either way.  A
;;;; group can also be empty, and it can hold a frame with no client in it: a slot
;;;; made on purpose, waiting for a launch.
;;;;
;;;; APPLY-WORKSPACE-LAYOUT is the bridge to the scene: it turns the layout's
;;;; rectangles into node positions and asks each client for its slot's size.  A
;;;; layout computes the rectangles for the frames; the frame decides which of its
;;;; tabbed clients is displayed.

(in-package #:cl-user)

(in-package #:coppice)

(defclass workspace ()
  ((name :initarg :name :reader workspace-name)
   (layout :initarg :layout :initform nil :accessor workspace-layout)
   (frames :initform (make-frame) :accessor workspace-frames)
   (floating :initform nil :accessor workspace-floating-frames)
   (focused :initform nil :accessor workspace-focused)
   (target-frame :initform nil :accessor workspace-target-frame)
   (layout-state :initform nil :accessor workspace-layout-state)
   (region :initform nil :accessor workspace-region)
   ;; Clients that were minimized out of the arrangement: still mapped, hidden, and
   ;; remembered so they can be put back.  They are not in any frame while here, which
   ;; is what makes them leave the layout rather than occupy a slot.
   (minimized :initform nil :accessor workspace-minimized))
  (:documentation
   "One named set of clients arranged together in one region.

NAME is what the group is called in bindings and queries, as a string.  LAYOUT is
this group's own rule for dividing the region, or NIL to use the region's.
FRAMES is the tree of containers: its leaves are frames, and a frame holds 0..n
clients with one shown.  FLOATING is the frames that are not in that tree: a floating
frame keeps its own rectangle and is laid over the tiles rather than given a share of
the area, so a group can hold a file manager and its dialogs at once.  FOCUSED is the
client that had the keyboard when the group was last shown, or NIL.  TARGET-FRAME is
the frame a new client should join, set by focusing an empty frame, or NIL to let the
layout decide.  LAYOUT-STATE is a plist a layout may keep per-group settings in -- a
scrolling group's column width, for instance -- because a region's layout object is
shared by its groups and a policy's per-group state cannot live on it.  REGION is the
region this group belongs to, or NIL for a group that has not been given one."))

;; The two questions a group asks about the region it lives in.  They are declared
;; here because this file asks them, and answered by REGION.lisp, which is where a
;; region and its group set are built.
(defgeneric region-rect (region)
  (:documentation
   "The rectangle REGION occupies, as (X Y WIDTH HEIGHT)."))

(defgeneric region-layout (region)
  (:documentation
   "REGION's own layout, or NIL when it has none and each group brings its own."))

(defun make-workspace (&key name layout)
  "A group named NAME using LAYOUT, which defaults to the region's own.

NAME defaults to the empty string and is stored as given.  The group starts with one
empty frame, so a client that arrives has somewhere to go.  Returns the group."
  (make-instance 'workspace :name (or name "") :layout layout))

(defun workspace-region-rect (workspace)
  "The rectangle of WORKSPACE's region, or a stand-in for a group without one.

The stand-in is 1280 by 800 at the origin, the size the built-in defaults use, so a
group built on its own (in a test, or before a region claims it) still has geometry to
cascade a floating frame into."
  (let ((region (workspace-region workspace)))
    (or (and region (region-rect region))
        (list 0 0 1280 800))))

(defun workspace-effective-layout (workspace)
  "The layout that actually divides WORKSPACE's region.

The group's own LAYOUT when it has one, else the region's, else a master-and-stack
layout made for the occasion, so a caller that asks twice gets two objects but the
same geometry."
  (or (workspace-layout workspace)
      (let ((region (workspace-region workspace)))
        (and region (region-layout region)))
      (make-master-stack-layout)))

(defun workspace-layout-setting (workspace key &optional default)
  "WORKSPACE's per-group setting called KEY, or DEFAULT.

A layout's own slots are shared by every group of a region, because a region has one
layout object; a policy's per-group state -- a scrolling group's column width, the
frame a stack was last scrolled to -- goes here instead, under the keyword the policy
names."
  (getf (workspace-layout-state workspace) key default))

(defun (setf workspace-layout-setting) (value workspace key)
  "Store VALUE as WORKSPACE's per-group setting KEY and return VALUE."
  (setf (getf (workspace-layout-state workspace) key) value))

;;; ---------------------------------------------------------------------------
;;; The clients of a group
;;; ---------------------------------------------------------------------------

(defun workspace-tiled-frames (workspace)
  "The frames the layout arranges: the leaves of WORKSPACE's tree, in layout order."
  (container-frames (workspace-frames workspace)))

(defun workspace-floating-frame-p (workspace frame)
  "True when FRAME is one WORKSPACE's layout does not tile.

A frame in WORKSPACE-FLOATING-FRAMES was made outside the arrangement for a client that
asked to float.  A frame of a group whose layout floats -- the :floating layout -- is also
its own even though it stays a leaf of the tree, because that layout keeps each frame at
its FRAME-RECT rather than dividing the space.  A drag that moves a window and a nudge
that moves it by key both ask this question, so the two gestures agree about which
windows are free."
  (and frame workspace
       (or (member frame (workspace-floating-frames workspace) :test #'eq)
           (layout-floats-p (workspace-effective-layout workspace)))))

(defun workspace-floating-shown (workspace)
  "The displayed client of each floating frame of WORKSPACE, in the order they arrived."
  (mapcar #'frame-shown-client (workspace-floating-frames workspace)))

(defun workspace-windows (workspace)
  "Every client of WORKSPACE, in layout order: the tiled frames, then the floating ones.

An empty frame contributes nothing.  A floating frame is not in the tree the layout
divides, so its clients come after every tiled client.  Returns a fresh list, so a
caller may walk it while removing clients."
  (append (container-clients (workspace-frames workspace))
          (loop for frame in (workspace-floating-frames workspace)
                append (frame-stack frame))))

(defun workspace-shown-windows (workspace)
  "The displayed client of each frame of WORKSPACE, in layout order.

This is what a group actually puts on the screen: one client per frame, the frame's
tab, the tiled frames first and the floating ones after them.  A frame that is empty
contributes NIL, so the tiled part stays aligned with CONTAINER-FRAMES and an empty
slot is still visible as a position."
  (append (mapcar #'frame-shown-client (container-frames (workspace-frames workspace)))
          (workspace-floating-shown workspace)))

(defun workspace-frame-of (workspace client)
  "The frame of WORKSPACE holding CLIENT, tiled or floating, or NIL when none does."
  (or (container-frame-of (workspace-frames workspace) client)
      (find-if (lambda (frame) (member client (frame-stack frame) :test #'eq))
               (workspace-floating-frames workspace))))

(defun workspace-note-focus (workspace window)
  "Make WINDOW the focused client of WORKSPACE and note where a launch belongs.

A tiled window also becomes the slot the next client joins.  A floating window takes
the keyboard but not the slot: the next client that belongs in the tiling goes where
the user was working, rather than into the floating frame's place on the screen, and a
DISPLAY of :SINGLE keeps showing the tiled frame the user was in."
  (let ((frame (workspace-frame-of workspace window)))
    (setf (workspace-focused workspace) window)
    (when (and frame
               (not (member frame (workspace-floating-frames workspace) :test #'eq)))
      (setf (workspace-target-frame workspace) frame))
    window))

(defun workspace-window-index (workspace window)
  "The position of WINDOW in WORKSPACE's layout order, or NIL when it is not there."
  (position window (workspace-windows workspace) :test #'eq))

;;; ---------------------------------------------------------------------------
;;; Clients joining and leaving
;;; ---------------------------------------------------------------------------

(defun workspace-insert-frame (workspace frame &key target direction)
  "Put FRAME into WORKSPACE beside TARGET and return FRAME.

TARGET defaults to the last frame, which appends the new one in layout order.
DIRECTION defaults to :ROW and only a layout that reads the tree (DWINDLE) cares."
  (let* ((tree (workspace-frames workspace))
         (target (or target (container-last-frame tree))))
    (setf (workspace-frames workspace)
          (if (eq tree target)
              (make-frame-split tree frame :direction (or direction :row))
              (container-insert-frame tree frame
                                      :target target
                                      :direction (or direction :row))))
    frame))

(defparameter +floating-cascade-offset+ 32
  "How far each new floating frame is offset from the last, in pixels.

A floating window would otherwise arrive exactly where the last one is, which makes the
second one look as if it never appeared.")

(defun window-size-hints (window)
  "WINDOW's xdg_toplevel minimum and maximum size hints.

Returns four values, the minimum width and height and the maximum width and height.  A
zero maximum means the client set no limit, which is what the protocol says.  A window
with no toplevel role answers zeroes, so a caller can treat the hints as absent."
  (let* ((shell (and (typep window 'srv:surface)
                     (srv:surface-shell-surface window)))
         (toplevel (and shell (srv:xdg-surface-role shell))))
    (if (typep toplevel 'srv:xdg-toplevel)
        (values (srv:xdg-toplevel-min-width toplevel)
                (srv:xdg-toplevel-min-height toplevel)
                (srv:xdg-toplevel-max-width toplevel)
                (srv:xdg-toplevel-max-height toplevel))
        (values 0 0 0 0))))

(defun window-preferred-size (window)
  "The size WINDOW's client chose for itself, as (WIDTH HEIGHT), or NIL.

The surface's current buffer is the client's own idea of its size -- what it picked
before the compositor asked for anything -- which is the honest first rectangle for a
window that floats, where nothing else decides a size.  The xdg_toplevel's minimum and
maximum hints bound it, because a client that states a range means it.  A surface with
no buffer yet -- or something that is not a surface at all, which is what a test's
pseudo-client is -- answers NIL, and the caller falls back to its own geometry."
  (let* ((buffer (and (typep window 'srv:surface)
                      (srv:surface-current-buffer window)))
         (width (and buffer (cf.render:buffer-pixel-width buffer)))
         (height (and buffer (cf.render:buffer-pixel-height buffer))))
    (when (and width height (plusp width) (plusp height))
      (multiple-value-bind (minimum-width minimum-height maximum-width maximum-height)
          (window-size-hints window)
        (list (max (or minimum-width 0)
                   (if (and maximum-width (plusp maximum-width))
                       (min maximum-width width)
                       width))
              (max (or minimum-height 0)
                   (if (and maximum-height (plusp maximum-height))
                       (min maximum-height height)
                       height)))))))

(defun workspace-add-floating-window (workspace window)
  "Put WINDOW in a new floating frame of WORKSPACE and return the frame.

The frame is made outside the group's tiled tree, so no layout divides the space for it.
It is centred in the group's region -- a window floats to be seen, and a column of
windows is what it floated out of -- and sized to what the client asked for, the surface's
buffer bounded by its size hints, because a floating window's size is the client's, not the
compositor's; a client with no buffer yet gets two thirds of the region.  A second and
third floating window step down and right from that middle rather than landing on the
first.  The client joins the frame as its tab, which is what makes a dialog with a
floating window of its own fit the model.  Returns the frame."
  (let* ((frames (workspace-floating-frames workspace))
         (rect (workspace-region-rect workspace))
         (region-width (third rect))
         (region-height (fourth rect))
         (size (or (window-preferred-size window)
                   (list (floor (* 2 region-width) 3) (floor (* 2 region-height) 3))))
         (placement (centred-window-rect (length frames)
                                         (first rect) (second rect)
                                         region-width region-height
                                         (first size) (second size)
                                         :offset +floating-cascade-offset+))
         (frame (make-frame
                 :rect (clamp-frame-rect placement
                                         (first rect) (second rect)
                                         region-width region-height))))
    (frame-add-client frame window)
    (setf (workspace-floating-frames workspace) (append frames (list frame)))
    frame))

(defun workspace-float-window (workspace window)
  "Move WINDOW out of WORKSPACE's arrangement and into a floating frame of its own.

WORKSPACE-ADD-WINDOW floats a window that is new to the group; this is the other request,
the one a rule with :REAPPLY makes about a window that is already tiled: the client keeps
its membership and leaves the tile it was sharing, its frame is forgotten when that leaves
nothing in it, and it is given a rectangle of its own.  A window that already floats is
left where it is, and one that is not in this group at all is not this function's
business.  Returns the floating frame, or NIL."
  (let ((frame (workspace-frame-of workspace window)))
    (cond
      ((null frame) nil)
      ((member frame (workspace-floating-frames workspace) :test #'eq) frame)
      (t
       (frame-remove-client frame window)
       (workspace-forget-empty-frame workspace frame)
       (workspace-add-floating-window workspace window)))))

(defun workspace-forget-empty-frame (workspace frame)
  "Drop FRAME from WORKSPACE if it is empty, and return true when it went.

A floating frame is made for its client, so it goes when it is empty.  A tiled frame
goes unless it is the group's only one, because a group always keeps a frame to put the
next client in (D144).  A removed frame also stops being the slot a launch fills.
Callers check that FRAME is empty; this only decides whether to keep it."
  (when (and (frame-empty-p frame)
             (cond
               ((member frame (workspace-floating-frames workspace) :test #'eq)
                (setf (workspace-floating-frames workspace)
                      (remove frame (workspace-floating-frames workspace) :test #'eq))
                t)
               ((> (container-frame-count (workspace-frames workspace)) 1)
                (setf (workspace-frames workspace)
                      (container-without-frame (workspace-frames workspace) frame))
                t)))
    (when (eq (workspace-target-frame workspace) frame)
      (setf (workspace-target-frame workspace) nil))
    (unless (or (member frame (workspace-floating-frames workspace) :test #'eq)
                (member frame (container-frames (workspace-frames workspace))
                        :test #'eq))
      (remove-frame-decoration frame))
    t))

(defun workspace-add-window (workspace window &key frame (focus t) float)
  "Add WINDOW to WORKSPACE and return WINDOW.

WINDOW is a mapped toplevel client.  FRAME, when given, is the frame the client joins
as a tab and shown; that is the explicit 'move this into that group' case.  Otherwise
the client goes where the group is set up to put it:

- a new floating frame, when FLOAT is true, so a rule can give a window the rectangle
  it asked for instead of a tile (WORKSPACE-ADD-FLOATING-WINDOW);
- the target frame, when the user focused an empty one, so a launch fills the slot
  that was chosen;
- the group's only frame, when it is still empty, so the first client fills the group
  rather than sitting beside an empty slot;
- a new frame, by the layout's insertion rule: appended for MASTER-STACK, split off
  the focused frame for DWINDLE, cascaded for FLOATING.

A client already in the group keeps its place, and a client added to a second frame of
the same group is moved there.  FLOAT applies only to a client that is not in the group
yet, because moving one out of the arrangement it was tiled in is a different request.
FOCUS defaults to true and makes WINDOW the group's focused client; pass NIL to add
without taking the keyboard."
  (let ((existing (workspace-frame-of workspace window)))
    (cond
      (frame (frame-add-client frame window))
      (existing (frame-show-client existing window))
      (float (workspace-add-floating-window workspace window))
      (t
       (let* ((tree (workspace-frames workspace))
              (frames (container-frames tree))
              (target (workspace-target-frame workspace))
              (layout (workspace-effective-layout workspace)))
         (cond
           ((and target (member target frames :test #'eq) (frame-empty-p target))
            (frame-add-client target window))
           ((and (= 1 (length frames)) (frame-empty-p (first frames)))
            (frame-add-client (first frames) window))
           (t
            (let* ((anchor (or (and target (member target frames :test #'eq) target)
                               (and (workspace-focused workspace)
                                    (workspace-frame-of workspace
                                                        (workspace-focused workspace)))
                               (container-last-frame tree)))
                   (new-frame (make-frame)))
              (ecase (layout-insertion layout)
                (:column
                 (workspace-insert-frame workspace new-frame
                                         :target (container-last-frame tree)
                                         :direction :row))
                (:scroll
                 ;; A scrolling strip takes the newcomer as a column at the right, which
                 ;; is a :ROW split with the whole existing strip on one side; the
                 ;; layout flattens nested row splits, so it reads as one more column.
                 (setf (workspace-frames workspace)
                       (make-frame-split tree new-frame :direction :row)))
                (:split
                 (workspace-insert-frame
                  workspace new-frame
                  :target anchor
                  :direction (dwindle-split-direction tree anchor)))
                (:float
                 (let ((rect (workspace-region-rect workspace)))
                   (setf (frame-rect new-frame)
                         (cascade-rect (length frames)
                                       (first rect) (second rect)
                                       (third rect) (fourth rect)
                                       :offset (max 1 (layout-gap layout)))))
                 (workspace-insert-frame workspace new-frame
                                         :target (container-last-frame tree)
                                         :direction :row)))
              (frame-add-client new-frame window)))))))
    (when focus
      (workspace-note-focus workspace window))
    window))

(defun workspace-remove-window (workspace window)
  "Remove WINDOW from WORKSPACE and return WINDOW, or NIL when it was not there.

When the removed window had the focus, the window that takes its place in layout order
gets the focus; at the end of the list that is the previous window, and an empty group
has no focused window.  A tiled frame left empty is removed from the tree unless it is
the group's only frame, so closing a window gives its space back but a group always has
a frame to put the next one in; a floating frame left empty is removed altogether,
because it was made for that client and has no slot to keep.  This is the answer to the
keyboard question a closing window raises, made where the layout order is known."
  (setf (workspace-minimized workspace)
        (remove window (workspace-minimized workspace) :test #'eq))
  (let* ((frame (workspace-frame-of workspace window)))
    (when frame
      (let ((before (workspace-windows workspace))
            (was-focused (eq window (workspace-focused workspace))))
        (frame-remove-client frame window)
        (workspace-forget-empty-frame workspace frame)
        (when was-focused
          (let* ((index (or (position window before :test #'eq) 0))
                 (after (remove window before :test #'eq)))
            (setf (workspace-focused workspace)
                  (if (< index (length after))
                      (nth index after)
                      (car (last after)))
                  (workspace-target-frame workspace)
                  (let ((focus (workspace-focused workspace)))
                    (and focus (workspace-frame-of workspace focus)))))))
      window)))

(defun workspace-focus-window (workspace window)
  "Make WINDOW the focused window of WORKSPACE and return it.

WINDOW must already be in the group; a window that is not there is refused with NIL
rather than silently focused, because a focused window that the layout does not
contain cannot be drawn or typed at.  Focusing a client that lives in a frame with
several shows its tab, so cycling windows and cycling tabs are the same key."
  (let ((frame (workspace-frame-of workspace window)))
    (when frame
      (frame-show-client frame window)
      (workspace-note-focus workspace window))))

(defun workspace-focus-frame (workspace frame)
  "Make FRAME the slot the next client joins, and show and focus its client.

FRAME must be one of the group's frames.  An empty frame has no client to focus, so
the group's focused client is left alone; the frame is remembered as the target, which
is the point of focusing an empty slot: the next launch fills it.  Returns FRAME, or
NIL when it is not in the group."
  (when (member frame (container-frames (workspace-frames workspace)) :test #'eq)
    (setf (workspace-target-frame workspace) frame)
    (let ((client (frame-shown-client frame)))
      (when client
        (setf (workspace-focused workspace) client)))
    frame))

;;; ---------------------------------------------------------------------------
;;; Frames and tabs
;;; ---------------------------------------------------------------------------

(defun workspace-split-frame (workspace &key frame (direction :row))
  "Split the selected frame of WORKSPACE in two and return the new tree.

FRAME defaults to the target frame, else the focused client's frame, else the group's
only frame.  An empty frame splits into two empty frames, which is how a user lays out
slots before launching anything; a frame with a client keeps it and gains an empty
neighbour.  DIRECTION is :ROW or :COLUMN.  The target becomes the frame the next
client joins, so the user chooses which of the two to fill."
  (let* ((tree (workspace-frames workspace))
         (frames (container-frames tree))
         (target (workspace-target-frame workspace))
         (focused (and (workspace-focused workspace)
                       (workspace-frame-of workspace (workspace-focused workspace))))
         (frame (or (and frame (member frame frames :test #'eq) frame)
                    (and target (member target frames :test #'eq) target)
                    (and focused (member focused frames :test #'eq) focused)
                    (container-first-frame tree))))
    (setf (workspace-frames workspace)
          (container-split-frame tree frame :direction direction))
    (workspace-frames workspace)))

(defun workspace-rotate-frame (workspace &key frame (direction :next))
  "Show the next (:NEXT) or previous (:PREVIOUS) tab of FRAME and return the client.

FRAME defaults to the frame of the focused client; a client that is not in a frame of
this group is refused with NIL.  The newly shown client takes the focus, so rotating a
frame also moves the keyboard into it, which is what makes a tab click and a tab key
do the same thing."
  (let* ((frame (or frame
                    (and (workspace-focused workspace)
                         (workspace-frame-of workspace (workspace-focused workspace)))))
         (client (and frame (frame-rotate frame :direction direction))))
    (when client
      (workspace-note-focus workspace client))
    client))

(defun workspace-tab-count (workspace)
  "How many frames, empty ones included, WORKSPACE has: the tiled ones, then the floating."
  (+ (container-frame-count (workspace-frames workspace))
     (length (workspace-floating-frames workspace))))

;;; ---------------------------------------------------------------------------
;;; Applying the geometry
;;; ---------------------------------------------------------------------------

(defun window-geometry-offset (window)
  "Two values: where WINDOW's buffer starts before its window geometry.

A client with client-side decorations draws a shadow around its window and declares the
visible part with xdg_surface.set_window_geometry, so its buffer -- which is what the
scene node draws -- begins OFFSET-X and OFFSET-Y before the window the person sees.  A
surface that set no geometry is its own buffer, and both offsets are zero; so is
anything that is not a surface.  WINDOW is a mapped client."
  (let* ((shell (and (typep window 'srv:surface)
                     (srv:surface-shell-surface window)))
         (geometry (and shell (srv:xdg-surface-window-geometry shell))))
    (if geometry
        (values (first geometry) (second geometry))
        (values 0 0))))

(defun client-visible-position (window)
  "Two values: where WINDOW's window geometry starts, in output space.

This is the position of the window the person sees, which is what a floating frame's
rectangle is in: a buffer drawn with client-side decorations starts one shadow before
it."
  (let ((node (cf:surface-scene-node window)))
    (if node
        (multiple-value-bind (offset-x offset-y) (window-geometry-offset window)
          (values (+ (scene:node-x node) offset-x)
                  (+ (scene:node-y node) offset-y)))
        (values 0 0))))

(defun window-geometry-clip (window)
  "The rectangle of WINDOW's buffer that is the window, or NIL when it is all of it.

A client with client-side decorations declares the window with
xdg_surface.set_window_geometry and draws a shadow around it.  The frame draws the
chrome, so the shadow is not part of the window and is not drawn: the node is clipped
to this rectangle, which is the one the layout placed.  A surface with no geometry is
its own window, and answering NIL leaves its whole buffer drawn."
  (let* ((shell (and (typep window 'srv:surface)
                     (srv:surface-shell-surface window)))
         (geometry (and shell (srv:xdg-surface-window-geometry shell))))
    (and geometry (copy-list geometry))))

(defun window-clip-radii (frame)
  "Four corner radii for FRAME's client clip, as (TL TR BR BL) in layout pixels, or NIL.

The frame's background and border are rounded by DECORATION-RADIUS, and the client's
inner rectangle meets the frame's inner border radius, MAX(0 RADIUS - BORDER-WIDTH).
A bar takes the top or bottom corners out of the client's outline -- the bar's own
background is square there -- so only the corners the content rectangle actually shares
with the frame are rounded.  A square decoration answers NIL, leaving the old square
clip and its pixels untouched (D257)."
  (let* ((decoration (frame-drawing-decoration frame))
         (border (max 0 (decoration-border-width decoration)))
         (radius (max 0 (- (decoration-radius decoration) border))))
    (when (plusp radius)
      (cond
        ((not (decoration-bar-drawn-p decoration))
         (list radius radius radius radius))
        ((eq (decoration-bar-position decoration) :bottom)
         (list radius radius 0 0))
        (t (list 0 0 radius radius))))))

(defun sync-window-geometry-clip (window &optional frame)
  "Put WINDOW's scene-node clip and rounded corners back to its current shape.

A client's window geometry is its own declaration and can change on any commit; it is
separate from the node's position, which a layout animation owns until it settles.
Calling this without placing the node keeps the visible window clipped to the right
rectangle during a resize animation (D254).  When FRAME is given its decoration decides
the rounded corner radii tagged on the buffer node, so the client's corners follow the
frame's inner border radius (D257).  A window with no node yet is left alone."
  (let ((node (cf:surface-scene-node window)))
    (when node
      (setf (scene:buffer-node-clip node) (window-geometry-clip window)
            (scene:buffer-node-clip-radii node) (and frame (window-clip-radii frame)))))
  window)

(defun place-client-node (window x y &optional frame)
  "Put WINDOW's window geometry at X, Y, and return WINDOW.

The node draws the client's buffer, and a client with client-side decorations draws a
shadow outside the window it declared: placing the node at X, Y would draw the visible
window one shadow down and to the right of its slot, and its shadow over the frame's
chrome.  The offset is taken out here and the shadow is clipped away, so every layout,
maximize and overview path inherits the rule.  A surface with no geometry goes exactly
to X, Y with its whole buffer drawn.  FRAME, when given, also supplies the rounded
corner radii of the frame's inner border (D257).  A window with no node yet is left
alone."
  (let ((node (cf:surface-scene-node window)))
    (when node
      (multiple-value-bind (offset-x offset-y) (window-geometry-offset window)
        (scene:set-node-position node (- x offset-x) (- y offset-y)))
      (sync-window-geometry-clip window frame)))
  window)

(defun place-window (window x y width height &key visible frame)
  "Put WINDOW's window geometry at X, Y and ask its client to be WIDTH by HEIGHT.

X and Y are where the window the person sees begins -- its window geometry, which a
client-side decoration sets inside its buffer -- and PLACE-CLIENT-NODE takes the
shadow out, so a client with no decorations and one with a header bar both land in the
same slot.  The position is the compositor's to set, so the node moves at once.  The
size belongs to the client's window, so the compositor asks for it with a configure and
the client answers by committing a buffer around it.  A window whose toplevel already
knows this size is not asked again, which keeps a group switch from sending a configure
per window when nothing about the slot changed.  VISIBLE, when given, also sets the
node's visibility, which is how a hidden tab and a hidden group are both expressed.
Returns WINDOW."
  (place-client-node window x y frame)
  (let ((node (cf:surface-scene-node window)))
    (when (and node visible)
      (setf (scene:node-visible-p node) t)))
  (let* ((shell (and window (srv:surface-shell-surface window)))
         (toplevel (and shell (srv:xdg-surface-role shell))))
    (when (typep toplevel 'srv:xdg-toplevel)
      (unless (and (= width (srv:xdg-toplevel-configure-width toplevel))
                   (= height (srv:xdg-toplevel-configure-height toplevel)))
        (srv:request-toplevel-size toplevel width height))))
  window)

(defun window-content-size (window)
  "WINDOW's own size in layout pixels, as two values, or NIL when it has none.

A client with client-side decorations declares the window inside a buffer that also
holds its shadow, so the declaration is the answer; one that declares nothing is its
whole buffer, which the node already carries."
  (let ((clip (window-geometry-clip window)))
    (cond
      (clip (values (third clip) (fourth clip)))
      ((cf:surface-scene-node window)
       (let ((node (cf:surface-scene-node window)))
         (values (scene:node-width node) (scene:node-height node))))
      (t nil))))

(defun retry-toplevel-size (window frame)
  "Ask WINDOW's client once more for the size its frame gave it, and return true when it
was asked.

A client that maps with a size of its own may drop or clamp the configure that arrives
with the map: Firefox, given one that is nearly the output's width, keeps the window it
started with, and nothing about the window changes again until a person touches it, so
the window sits smaller than its frame and the frame's own fill shows beside it (D241).
The last configure is what was asked for, so the client's own size against it is the
whole question, and asking again is the answer to a disagreement.

The repeat is bounded by the size that was asked: a frame remembers the last size it
repeated a configure for, so a client that cannot take the size at all -- one clamped by
its own maximum, or one holding a fixed size -- is asked once and then left alone. A
commit that disagrees with a *different* size is a different question and is asked
again, because that means the slot has moved and the client has not followed it."
  (let* ((toplevel (window-toplevel window))
         (asked (and toplevel
                     (list (srv:xdg-toplevel-configure-width toplevel)
                           (srv:xdg-toplevel-configure-height toplevel)))))
    (when (and asked (plusp (first asked)) (plusp (second asked)))
      (multiple-value-bind (width height) (window-content-size window)
        (when (and width height
                   (or (/= width (first asked)) (/= height (second asked)))
                   (not (equal asked (frame-configure-retried frame))))
          (setf (frame-configure-retried frame) asked)
          (srv:request-toplevel-size toplevel (first asked) (second asked))
          (srv:log-message
           :debug
           "client ~D: surface ~D took ~Dx~D of the ~Dx~D it was given; asking again"
           (srv:client-id (srv:resource-client window))
           (srv:resource-id window) width height (first asked) (second asked))
          t)))))

(defun window-grabbed-p (node compositor)
  "True when COMPOSITOR's live grab owns NODE.

A grab places the node itself while it runs, by the geometry the client declares now,
so anything that would also move the node has to keep out of its way until it ends."
  (let ((grab (and compositor (cf:compositor-grab compositor))))
    (and grab (eq (cf.grab:grab-node grab) node))))

(defun resync-window-position (window frame compositor)
  "Put WINDOW's node back where FRAME's content was last placed, and return WINDOW.

A client may change its window geometry after it mapped: GTK allocates its shadow a
commit or two late, and a client that set a geometry and then a different one would
otherwise stay drawn by the old offset and clip.  The frame remembers its content
origin, so the node is placed there again with the current offset -- still the same
visible window -- rather than left one shadow away from its slot.  A commit during a
grab is left to the grab, which owns the node's position until it ends.  Does nothing
for a frame that has not been laid out yet."
  (let ((origin (frame-content-origin frame))
        (node (cf:surface-scene-node window)))
    (when (and origin node (not (window-grabbed-p node compositor)))
      (place-client-node window (first origin) (second origin) frame)))
  window)

(defun workspace-visible-clients (workspace)
  "The clients WORKSPACE's layout puts on the screen, in layout order, floating last.

The layout decides how many tiled clients: :FRAME shows one client per frame (the
frame's tab), :STACK shows every client of every frame, and :SINGLE shows only the
focused frame's tab.  A group whose focused client is gone falls back to its first
frame, because a monocle with nothing to monocle has to show something.  A floating
frame is outside the layout, so its tab is shown whatever the layout says -- a window
that floats above the tiles does not disappear because a monocle is in force.  Returns
the clients, and may return duplicates only if a client is in two frames of one group,
which the model does not allow."
  (let* ((layout (workspace-effective-layout workspace))
         (frames (container-frames (workspace-frames workspace)))
         (maximized (find-if #'frame-maximized-p
                             (append frames (workspace-floating-frames workspace))))
         (tiled (if maximized
                    (remove nil (list (frame-shown-client maximized)))
                    (case (layout-display layout)
                      (:stack (container-clients (workspace-frames workspace)))
                      (:single
                       (let* ((focus (workspace-focused workspace))
                              (frame (or (and focus
                                              (find (workspace-frame-of workspace focus)
                                                    frames))
                                         (find (workspace-target-frame workspace) frames)
                                         (container-first-frame (workspace-frames workspace)))))
                         (remove nil (list (and frame (frame-shown-client frame))))))
                      (t (remove nil (mapcar #'frame-shown-client
                                             (container-frames
                                              (workspace-frames workspace)))))))))
    (if maximized
        tiled
        (remove nil (append tiled (workspace-floating-shown workspace))))))

(defun workspace-frame-rects (workspace x y width height)
  "The rectangle every frame of WORKSPACE gets inside X, Y, WIDTH, HEIGHT.

Returns a list of (FRAME FRAME-X FRAME-Y FRAME-WIDTH FRAME-HEIGHT), the tiled frames in
layout order and the floating ones after them.  A floating frame is not in the tree, so
no policy divides the space for it: it keeps its own rectangle, clamped inside the
region, or is cascaded when it has none yet.  A maximized frame takes the region inside
the layout's margin, and no policy is asked.  Empty frames are included, which is what
lets one function draw the screen and another draw an overview of groups that are not
on screen."
  (let* ((layout (workspace-effective-layout workspace))
         (rects (layout-frame-rects layout workspace x y width height))
         (tiled (length rects))
         (floating (loop for frame in (workspace-floating-frames workspace)
                         for index from tiled
                         collect (list* frame
                                        (or (clamp-frame-rect (frame-rect frame)
                                                              x y width height)
                                            (cascade-rect index x y width height
                                                          :offset +floating-cascade-offset+))))))
    ;; A maximized frame is the group's area; the others keep the rectangles the
    ;; layout gave them, because restoring maximized must be a recomputation and not a
    ;; remembered geometry.  They are hidden until it is.  The group's area is the
    ;; region inside the layout's margin, exactly as every other arrangement of the
    ;; same group is: a maximum that filled the region to the edge would be the one
    ;; frame with no gap around it, which reads as a different window rather than the
    ;; same window larger (D227).
    (multiple-value-bind (area-x area-y area-width area-height)
        (inset-rect x y width height (layout-margin layout))
      (loop for rect in (append rects floating)
            collect (if (frame-maximized-p (first rect))
                        (list (first rect) area-x area-y area-width area-height)
                        rect)))))

(defun window-toplevel (window)
  "WINDOW's xdg_toplevel role, or NIL for a surface that has none."
  (let* ((shell (and (typep window 'srv:surface)
                     (srv:surface-shell-surface window)))
         (toplevel (and shell (srv:xdg-surface-role shell))))
    (and (typep toplevel 'srv:xdg-toplevel) toplevel)))

(defun sync-frame-maximized-state (frame width height)
  "Make each client's xdg maximized flag agree with FRAME's, configuring a change.

The frame is the layout's unit, so its tabs are maximized together: a client that joins
a maximized frame is told so, and every client of a restored frame is told that the
state has gone.  WIDTH and HEIGHT are the content rectangle the layout just gave the
frame, so the state change and the size the client must occupy arrive together.  A
client whose flag already agrees is left alone, which keeps a layout pass that changed
nothing from sending a configure per window.  Returns FRAME."
  (let ((maximized (frame-maximized-p frame)))
    (dolist (client (frame-stack frame))
      (let ((toplevel (window-toplevel client)))
        (when toplevel
          (cond
            ((and maximized (not (srv:xdg-toplevel-maximized-p toplevel)))
             (srv:set-toplevel-maximized toplevel width height))
            ((and (not maximized) (srv:xdg-toplevel-maximized-p toplevel))
             (srv:unset-toplevel-maximized toplevel width height)))))))
  frame)

(defun apply-workspace-layout (workspace x y width height)
  "Place WORKSPACE's frames in X, Y, WIDTH, HEIGHT and return the rectangles.

Every client moves inside its frame's own decoration -- the border and the bar are not
the client's space -- and is asked for that inner size; whether it is shown is the
layout's answer (WORKSPACE-VISIBLE-CLIENTS), so a tabbed frame shows one client, a
stacking layout shows the pile, and a monocle shows the focused frame.  Empty frames
place nothing and still take their share of the space.  Returns the frame rectangles,
as WORKSPACE-FRAME-RECTS gives them, so a caller that draws the chrome has the outer
rectangle the frame was given."
  (let ((rects (workspace-frame-rects workspace x y width height))
        (visible (workspace-visible-clients workspace)))
    (dolist (rect rects)
      (destructuring-bind (frame frame-x frame-y frame-width frame-height) rect
        (multiple-value-bind (content-x content-y content-width content-height)
            (frame-content-rect (frame-drawing-decoration frame)
                                frame-x frame-y frame-width frame-height)
          (setf (frame-content-origin frame) (list content-x content-y))
          (sync-frame-maximized-state frame content-width content-height)
          (dolist (client (frame-stack frame))
            ;; Every client of the frame keeps its slot's geometry, so a tab that is
            ;; shown later is already right; what the layout decides is which of them
            ;; is on screen, and that is a hide as well as a show -- a maximized frame
            ;; has to make its neighbours invisible, not merely leave them alone.
            (if (member client visible :test #'eq)
                (place-window client content-x content-y content-width content-height
                              :visible t :frame frame)
                (progn
                  (place-window client content-x content-y content-width content-height
                                :frame frame)
                  (let ((node (cf:surface-scene-node client)))
                    (when node (setf (scene:node-visible-p node) nil)))))))))
    rects))
