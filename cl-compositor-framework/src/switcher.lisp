;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; cf.switcher: the visible Alt+Tab switcher, an overlay view of the focus
;;;; stack (docs/framework.md §5).
;;;;
;;;; Rotating the focus stack changes the world, but a rotation with nothing
;;;; on screen leaves the person guessing what was chosen, and with more than
;;;; two windows guessing again after the fact.  This file supplies the view,
;;;; and three rules keep it small:
;;;;
;;;;   1. The overlay is not a window.  It lives in the scene's overlay root,
;;;;      above every window, below the cursor, never hit-tested (cf.scene), so
;;;;      it cannot be clicked, focused, raised, cycled or clamped, and no
;;;;      window policy has to learn about it.
;;;;   2. Nothing is decided until the key comes up.  The switcher reads the
;;;;      focus stack and paints it, leaving the stack, the keyboard and the
;;;;      stacking order alone while it is open.  Releasing the modifier makes
;;;;      one call -- focus and raise the row the highlight was on -- which is
;;;;      what FOCUS-STACK-CYCLE already does, so the visible and invisible
;;;;      cycles agree.
;;;;   3. The list is the cycle, drawn.  Rows run from the tail of the stack
;;;;      to its front, the order a tap of Tab visits it: row 0 is where one
;;;;      tap lands, row 1 where two taps land.  Holding Tab walks down the
;;;;      overlay, and letting go takes the row the highlight is on.
;;;;
;;;; Each row holds a snapshot of its window, downscaled once when the overlay
;;;; opens at the resolution it will be drawn at.  A live thumbnail is the
;;;; obvious alternative and the wrong one: a client repaints when it likes, so
;;;; a live picture is either a panel that repaints with it or a picture whose
;;;; freshness depends on what else was damaged, and only a snapshot survives
;;;; the client going away mid-choice.
;;;;
;;;; The switcher is not an animation, a search box or a window list.  Each row
;;;; is a picture of the window and its title, one row is highlighted, and the
;;;; keys drive it.  A compositor that wants something else drives
;;;; ADVANCE-SWITCHER from its own policy: the overlay is drawn from the
;;;; state, so the state machine does not care who moves the selection.

(in-package #:cf.switcher)

;;; ---------------------------------------------------------------------------
;;; What it looks like
;;; ---------------------------------------------------------------------------
;;
;; Four colours, all opaque.  An opaque panel is a panel that culls: the
;; windows under it are clipped out of the frame rather than drawn and painted
;; over.  An opaque colour is also the same number premultiplied as straight,
;; which is the only kind of colour to write without checking; a translucent
;; fill is the trap, because its premultiplied and straight forms differ.

(defparameter +switcher-panel-colour+ #xFF202020
  "The panel's background: near-black and opaque.

The windows under it are culled out of the frame rather than painted over.")
(defparameter +switcher-border-colour+ #xFF707070
  "A one-pixel outline, so the panel reads as a thing rather than a hole.")
(defparameter +switcher-highlight-colour+ #xFF3A5F8A
  "The selected row's bar: the one colour that says where the keys will land.")
(defparameter +switcher-text-colour+ #xFFE8E8E8
  "Titles, in one colour for every row, selected or not.

The bar does the selecting, so a Tab moves one rectangle instead of rasterizing two
titles.")

(defparameter +switcher-fallback-title+ "window"
  "What a window with no title and no app id is called.

A row with no text in it is a row a person cannot identify, and a client that sets
neither a title nor an app id -- most example clients -- would otherwise be the one
unreadable row.")

(defparameter +switcher-padding+ 10
  "Layout pixels between the panel's edge and its content.")
(defparameter +switcher-row-height+ 16
  "Layout pixels of a title-only row: the seven-pixel font plus room around it.")

(defparameter +switcher-thumbnail-width+ 72
  "The box a row's picture is fitted inside, in layout pixels.")
(defparameter +switcher-thumbnail-height+ 48
  "The other side of that box.

A window is fitted inside the box rather than stretched to it (THUMBNAIL-SIZE),
so the picture keeps the window's aspect ratio and the box is a limit, not a shape.")
(defparameter +switcher-thumbnail-gap+ 8
  "Layout pixels between a picture and the title beside it.")
(defparameter +switcher-thumbnail-padding+ 2
  "Layout pixels above and below a picture inside its row.

A row is as tall as the tallest thing in it (SWITCHER-LAYOUT), and a picture
touching the highlight bar's edge reads as cropped rather than as placed.")

;;; ---------------------------------------------------------------------------
;;; The state
;;; ---------------------------------------------------------------------------

(defclass switcher ()
  ((compositor :initarg :compositor :reader switcher-compositor)
   ;; The windows on offer, in visit order: least recently focused first, which is
   ;; the tail of the focus stack and the order a tap of Alt+Tab visits.
   (entries :initarg :entries :initform '() :accessor switcher-entries)
   ;; Titles in the same order, cut to fit the row they are drawn in.
   (titles :initform '() :accessor switcher-titles)
   ;; One picture per entry, in the same order: a plist of :OCTETS (premultiplied
   ;; ARGB8888, already at the output's resolution), :PIXEL-WIDTH and :PIXEL-HEIGHT
   ;; (the picture's own size), and :WIDTH and :HEIGHT (the layout box it is drawn
   ;; into), or NIL for a window that had no pixels to take.  Taken once, when the
   ;; overlay opens: what is on offer does not change while a person is choosing
   ;; between it.
   (snapshots :initform '() :accessor switcher-snapshots)
   (index :initform 0 :accessor switcher-index)
   ;; The modifier that opened it, and whose release commits.  Alt by default, because
   ;; a switcher is opened by holding a modifier and tapping Tab, but the value is
   ;; whatever the opener passed: a compositor that opens one with Super says so.
   (modifier :initarg :modifier :initform input:+modifier-mod1+
             :accessor switcher-modifier)
   ;; The highlight bar: the one overlay node this object keeps a handle on, so that
   ;; following the selection is two geometry changes (MOVE-HIGHLIGHT).  The panel,
   ;; border, pictures and titles are placed from the layout and stay put.
   (highlight :initform nil :accessor switcher-highlight)
   (open-p :initform t :accessor switcher-open-p))
  (:documentation
   "One opening of the switcher: the windows on offer, the selection, and the overlay
nodes it owns.

It exists only while it is open, and closing it removes the nodes it added.  A
compositor holds it in COMPOSITOR-SWITCHER and nothing else does.

The live state is ENTRIES (the windows in visit order), TITLES and SNAPSHOTS (one per
entry, in the same order), and INDEX (the highlighted row); SWITCHER-SELECTED answers
the window under the highlight.  OPEN-P is true until the overlay is closed."))

(defun switcher-windows (compositor)
  "The windows a switcher may visit, in visit order: least recently focused first.

The focus stack is history, most recent first, so its tail is what one tap of Tab
chooses.  Reading it backwards makes the overlay's first row the window a tap would
take, the second row what two taps would take, and so on; holding Tab then walks the
same cycle tapping walks, and the key means the same thing whether or not the overlay
is up.  Windows that are gone or no longer mapped are dropped here rather than at
commit, so every row the person can see is a row that still exists."
  (reverse (remove-if-not #'headless:focusable-window-p
                          (headless:compositor-focus-stack compositor))))

(defun switcher-selected (switcher)
  "The window under SWITCHER's highlight, or NIL.

SWITCHER is a switcher object.  The answer is an element of SWITCHER-ENTRIES, or NIL
when the index falls outside that list, which the opener never builds."
  (and switcher (nth (switcher-index switcher) (switcher-entries switcher))))

;;; ---------------------------------------------------------------------------
;;; Pictures
;;; ---------------------------------------------------------------------------

(defun thumbnail-size (width height)
  "The largest box with WIDTH:HEIGHT's shape that fits the thumbnail limits.

WIDTH and HEIGHT are the window's size in layout pixels.  The answer is fitted inside
+SWITCHER-THUMBNAIL-WIDTH+ by +SWITCHER-THUMBNAIL-HEIGHT+ and is never larger than the
window itself, so a small window is shown at its own size instead of blown up into a
blur.  Fitting rather than filling keeps the window's shape in a row of differently
shaped windows, so a person recognizes the window and not just a rectangle.

Returns two values, the layout width and height in pixels, each at least 1."
  (let ((fit (min 1.0
                  (/ +switcher-thumbnail-width+ (max 1 width))
                  (/ +switcher-thumbnail-height+ (max 1 height)))))
    (values (max 1 (round (* width fit)))
            (max 1 (round (* height fit))))))

(defun snapshot-window (compositor surface)
  "A snapshot of SURFACE for COMPOSITOR's switcher, or NIL when it has no pixels.

The result is a plist shaped as SWITCHER-SNAPSHOTS documents, or NIL for a surface
whose layout size is empty in either direction.  The layout size comes from the
surface, with its buffer scale and transform already divided out; the pixel size comes
from the output's scale; and the downscale happens here, once, when the overlay
opens."
  (multiple-value-bind (window-width window-height)
      (scene:surface-layout-size surface)
    (when (and (plusp window-width) (plusp window-height))
      (multiple-value-bind (width height) (thumbnail-size window-width window-height)
        (multiple-value-bind (octets pixel-width pixel-height)
            ;; The window's surface tree, not its toplevel buffer: a client that
            ;; paints its page into a sub-surface has a toplevel buffer that is
            ;; chrome with a hole in it (D245).
            (headless:snapshot-window
             surface width height
             :scale (scene:scene-scale (headless:compositor-scene compositor))
             ;; The renderer that imported the client's buffer: a dma-buf has no
             ;; picture under the reference renderer, and a switcher row that is
             ;; all titles is not what a picture is for.
             :renderer (headless:compositor-renderer compositor))
          (when octets
            (list :octets octets :pixel-width pixel-width :pixel-height pixel-height
                  :width width :height height)))))))

;;; ---------------------------------------------------------------------------
;;; Layout
;;; ---------------------------------------------------------------------------

(defun switcher-layout (switcher)
  "Where SWITCHER's panel, rows, pictures and titles go, in layout pixels.

SWITCHER is the switcher object.  Returns a plist:

  :x, :y, :width, :height   the panel.
  :padding                  the gap between the panel's edge and its content.
  :text-x                   where every title starts.
  :texts                    the titles as they will be drawn.
  :rows                     one y per entry, the top of that row.
  :row-heights              how tall each row is.
  :text-rows                the top of each title inside its row.
  :thumbnails               one (X Y WIDTH HEIGHT) per entry, or NIL for a row with
                            no picture.

Every value is in layout pixels: the scene scales them once, on the way to device
pixels, so the arithmetic is the same at scale 1 and scale 2.

A row is as tall as the tallest thing in it, and the title is centred against the
picture rather than pinned to its top, because rows with pictures and rows without
have different heights and a bar of constant height would sometimes be taller than
its row.  A title is cut to what the output can show rather than allowed to widen the
panel past the screen: a 300-character title is unreadable anyway, and a panel that
hangs off the edge is a bug."
  (let* ((compositor (switcher-compositor switcher))
         (output-width (headless:compositor-width compositor))
         (output-height (headless:compositor-height compositor))
         (snapshots (switcher-snapshots switcher))
         ;; The picture column exists only if some row has a picture: a switcher over
         ;; windows with no buffers is a title-only switcher, gutter and all.
         (column (if (some #'identity snapshots) +switcher-thumbnail-width+ 0))
         (gap (if (plusp column) +switcher-thumbnail-gap+ 0))
         (available (max 1 (- output-width (* 2 (+ +switcher-padding+ 1)))))
         (text-available (max 1 (- available column gap)))
         (texts (mapcar (lambda (title) (font:truncate-text title text-available))
                        (switcher-titles switcher)))
         ;; The row is as wide as the widest thing drawn in it: a highlight wider
         ;; than every title would look like a mistake.
         (text-width (reduce #'max texts :key #'font:text-width :initial-value 0))
         (content (max 1 (min available (+ column gap text-width))))
         (width (+ content (* 2 +switcher-padding+)))
         (row-heights (mapcar (lambda (snapshot)
                                (max +switcher-row-height+
                                     (if snapshot
                                         (+ (getf snapshot :height)
                                            (* 2 +switcher-thumbnail-padding+))
                                         +switcher-row-height+)))
                              snapshots))
         (height (+ (reduce #'+ row-heights :initial-value 0)
                    (* 2 +switcher-padding+)))
         (x (max 0 (floor (- output-width width) 2)))
         (y (max 0 (floor (- output-height height) 2)))
         (thumbnail-x (+ x +switcher-padding+))
         (text-x (+ thumbnail-x column gap))
         (rows '())
         (text-rows '())
         (thumbnails '()))
    (loop with row-y = (+ y +switcher-padding+)
          for row-height in row-heights
          for snapshot in snapshots
          do (push row-y rows)
             (push (+ row-y (floor (- row-height (font:text-height)) 2)) text-rows)
             (push (when snapshot
                     (let* ((thumbnail-height (getf snapshot :height))
                            (thumbnail-width (getf snapshot :width)))
                       (list thumbnail-x
                             (+ row-y (floor (- row-height thumbnail-height) 2))
                             thumbnail-width thumbnail-height)))
                   thumbnails)
             (incf row-y row-height))
    (list :x x :y y :width width :height height
          :padding +switcher-padding+
          :text-x text-x
          :texts texts
          :rows (nreverse rows)
          :row-heights row-heights
          :text-rows (nreverse text-rows)
          :thumbnails (nreverse thumbnails))))

(defun build-switcher-overlay (switcher)
  "Create SWITCHER's overlay nodes: a border, a panel, a highlight, pictures, titles.

Built once per opening and then only moved: the highlight is the one node that
follows the selection.  Rebuilding the list on every Tab would change the draw list's
order, and a changed order is a full repaint by definition -- the damage diff cannot
tell a reordered scene from a different one, and it is right not to.  Returns
SWITCHER."
  (let* ((compositor (switcher-compositor switcher))
         (scene (headless:compositor-scene compositor))
         (layout (switcher-layout switcher))
         (x (getf layout :x))
         (y (getf layout :y))
         (width (getf layout :width))
         (height (getf layout :height))
         (padding (getf layout :padding))
         ;; The outline sits one pixel outside the panel, and stops at the output's
         ;; edge rather than drawing a negative coordinate (a clipped rectangle is
         ;; drawn as much as fits, so the edge case is a missing line, not a fault).
         (border-x (max 0 (1- x)))
         (border-y (max 0 (1- y))))
    (scene:scene-clear-overlay scene)
    (scene:scene-add-overlay-node
     scene (scene:make-rect-node (+ (- x border-x) width 1)
                                 (+ (- y border-y) height 1)
                                 +switcher-border-colour+)
     :x border-x :y border-y)
    (scene:scene-add-overlay-node
     scene (scene:make-rect-node width height +switcher-panel-colour+) :x x :y y)
    ;; The bar is inset by two pixels, so the border stays visible all the way round
    ;; even when the bar is on the first or the last row.  Its height is the first
    ;; row's until the selection moves; MOVE-HIGHLIGHT sets both.
    (setf (switcher-highlight switcher)
          (scene:scene-add-overlay-node
           scene (scene:make-rect-node (- width 4) (or (first (getf layout :row-heights)) 0)
                                       +switcher-highlight-colour+)
           :x (+ x 2) :y (or (first (getf layout :rows)) (+ y padding))))
    ;; Pictures before titles, both after the bar: a row's content is drawn over its
    ;; own background, and the two never overlap each other.
    (loop for snapshot in (switcher-snapshots switcher)
          for rect in (getf layout :thumbnails)
          when (and snapshot rect)
            do (scene:scene-add-overlay-node
                scene (scene:make-snapshot-node (getf snapshot :octets)
                                                (getf snapshot :pixel-width)
                                                (getf snapshot :pixel-height)
                                                (getf snapshot :width)
                                                (getf snapshot :height))
                :x (first rect) :y (second rect)))
    (loop for title in (getf layout :texts)
          for row in (getf layout :text-rows)
          do (scene:scene-add-overlay-node
              scene (scene:make-text-node title :colour +switcher-text-colour+)
              :x (getf layout :text-x) :y row))
    (setf (switcher-titles switcher) (getf layout :texts))
    switcher))

(defun move-highlight (switcher)
  "Put SWITCHER's highlight on its selected row: two geometry changes, no rebuild.

Returns SWITCHER."
  (let* ((layout (switcher-layout switcher))
         (highlight (switcher-highlight switcher))
         (index (switcher-index switcher)))
    (when highlight
      (scene:set-node-position highlight
                               (+ (getf layout :x) 2)
                               (or (nth index (getf layout :rows)) (getf layout :y)))
      (scene:set-node-size highlight
                           (- (getf layout :width) 4)
                           (or (nth index (getf layout :row-heights)) 0)))
    switcher))

;;; ---------------------------------------------------------------------------
;;; Opening, walking, committing
;;; ---------------------------------------------------------------------------

(defun start-switcher (compositor &key (step 0) (modifier input:+modifier-mod1+))
  "Open COMPOSITOR's switcher, or walk an open one forward by one row.

COMPOSITOR is the compositor that owns the switcher, which is held in
COMPOSITOR-SWITCHER while the overlay is up.  With a switcher already open, this
advances it by one row and STEP is not used.  STEP moves the selection once the
overlay is newly up, which is how Shift+Tab opens it backwards: from the first row to
the last, the window that has the keys now.  MODIFIER is the modifier whose release
commits the choice; it defaults to Alt, and a compositor that opens a switcher with
Super passes (:modifier input:+modifier-mod4+) and gets the same behaviour.

Selection 0 is the window FOCUS-STACK-CYCLE would choose, so a tap of Alt+Tab lands
exactly where it did without the overlay: the overlay changes what the person sees,
not what one tap does.

Returns the switcher, or NIL when there is nothing to choose between.  One window is
no choice, so nothing opens and no overlay node is created; a keybinding for this
function still consumes the key, because a binding that ran consumed it.

Side effects: takes one snapshot per window, builds the overlay, and requests a
frame."
  (let ((existing (headless:compositor-switcher compositor)))
    (if (and existing (switcher-open-p existing))
        (advance-switcher compositor 1)
        (let ((entries (switcher-windows compositor)))
          (when (>= (length entries) 2)
            (let ((switcher (make-instance 'switcher
                                           :compositor compositor :entries entries
                                           :modifier modifier)))
              (setf (switcher-titles switcher)
                    (mapcar (lambda (surface)
                              (or (headless:window-title surface)
                                  +switcher-fallback-title+))
                            entries))
              ;; Pictures before the overlay exists, because the layout needs to know
              ;; how tall a row is before it can place anything.
              (setf (switcher-snapshots switcher)
                    (mapcar (lambda (surface) (snapshot-window compositor surface))
                            entries))
              (setf (headless:compositor-switcher compositor) switcher)
              (build-switcher-overlay switcher)
              (unless (zerop step)
                (advance-switcher compositor step))
              (headless:request-frame compositor)
              switcher))))))

(defun advance-switcher (compositor step)
  "Move COMPOSITOR's switcher STEP rows, wrapping, and redraw the highlight.

COMPOSITOR owns the switcher, and STEP counts rows: positive for forwards, negative
for backwards.  The index is taken modulo the number of entries, so after one full
turn the person is back where they started, which is the property the focus-stack
rotation was chosen for.  The highlight moves without rebuilding the overlay.

Returns the switcher, or NIL when no switcher is open.  Requests a frame so the new
highlight is drawn."
  (let ((switcher (headless:compositor-switcher compositor)))
    (when (and switcher (switcher-open-p switcher))
      (let ((count (length (switcher-entries switcher))))
        (setf (switcher-index switcher)
              (mod (+ (switcher-index switcher) step) count))
        (move-highlight switcher)
        (headless:request-frame compositor))
      switcher)))

(defun close-switcher (switcher)
  "Take SWITCHER's overlay down and forget it; returns SWITCHER.

Clears the scene's overlay root, marks SWITCHER closed, drops the highlight, and
clears COMPOSITOR-SWITCHER when that still holds SWITCHER."
  (let ((compositor (switcher-compositor switcher)))
    (scene:scene-clear-overlay (headless:compositor-scene compositor))
    (setf (switcher-open-p switcher) nil
          (switcher-highlight switcher) nil)
    (when (eq switcher (headless:compositor-switcher compositor))
      (setf (headless:compositor-switcher compositor) nil))
    switcher))

(defun commit-switcher (compositor)
  "Take the switcher down and give the keyboard and the front of the stack to its row.

Returns the chosen window, or NIL when no switcher was open or the row's window is no
longer focusable.  Focus, stack and raise move through the same calls
FOCUS-STACK-CYCLE makes -- focus the surface, then raise it with its popups -- because
a cycle that does not show what it chose is invisible.

A window that closed while the overlay was open is not chosen: the overlay showed what
was there when it opened, and focusing a tombstone is worse than doing nothing, so the
answer is NIL and the keys stay where they were.  Requests a frame whenever a switcher
was open."
  (let ((switcher (headless:compositor-switcher compositor)))
    (when (and switcher (switcher-open-p switcher))
      (let ((surface (switcher-selected switcher)))
        (close-switcher switcher)
        (headless:request-frame compositor)
        (when (headless:focusable-window-p surface)
          (headless:focus-surface compositor surface)
          (let ((node (headless:surface-scene-node surface)))
            (when node (headless:raise-window-with-popups compositor node)))
          surface)))))

(defun cancel-switcher (compositor &key (reason :cancelled))
  "Take COMPOSITOR's switcher down without changing the focus; returns it or NIL.

REASON labels the cancel for the log and for whoever calls this -- :escape,
:other-key, :pointer, or the default :cancelled -- and nothing in the switcher's
behaviour depends on it: cancelling is cancelling.  Requests a frame so the overlay
disappears, and returns NIL when no switcher was open."
  (let ((switcher (headless:compositor-switcher compositor)))
    (when (and switcher (switcher-open-p switcher))
      (srv:log-message :debug "switcher cancelled: ~A" reason)
      (close-switcher switcher)
      (headless:request-frame compositor)
      switcher)))

;;; ---------------------------------------------------------------------------
;;; Keys
;;; ---------------------------------------------------------------------------
;
;; The seams are headless:SWITCHER-KEY and headless:SWITCHER-POINTER-PRESS: the key
;; path and the pointer path ask, and this file answers.  None of it is in the
;; framework's hot path, and a compositor that never binds START-SWITCHER never has a
;; switcher to answer about.

(defun modifier-hold-p (compositor mask)
  "Is any of MASK down, according to the modifier state the key path maintains?"
  (logtest mask (input:modifiers-depressed
                 (headless:compositor-modifiers compositor))))

(defun shift-held-p (compositor)
  "Is Shift down?  The one direction control the switcher has."
  (modifier-hold-p compositor input:+modifier-shift+))

(defmethod headless:switcher-key ((compositor headless:headless-compositor)
                                  name state)
  "Hold Tab to walk the list, release the modifier to take the row, Escape cancels.

Returns true when the key was consumed, so the focused client never sees it.  Four
rules, each of them a decision:

* **A modifier is not a choice.**  Pressing Shift, or the opener again, neither cancels
  the switcher nor is consumed: Shift picks the direction of the next Tab, and a
  modifier whose press is swallowed while its partner's was not is a key the client
  believes is stuck down.
* **Tab walks.**  Forwards, or backwards with Shift held.  The direction is read from
  the modifier state rather than from a binding table, because a switcher is one key
  held down and a table matches pairs.
* **Escape cancels and is consumed.**  Alt is still down, and Alt+Escape is `quit' in
  most compositors including this one (cl-tinywl): a cancel that also ended the session
  would be a spectacular way to lose a choice.  Pressing Escape twice reaches whatever
  is underneath, which is the usual cascade.
* **Any other press cancels and is not consumed**, so typing still reaches the window:
  cancelling a switcher is not a claim on the keyboard.

A release commits when the modifier that opened the switcher is no longer down -- the
moment the person stopped choosing -- and is not consumed either.  The client saw that
modifier go down, so it must see it come up, or it spends the rest of the session
believing it is held.  Tab's own release is consumed, because Tab's press was: the
pair means one thing, and the client saw neither of them."
  (let ((switcher (headless:compositor-switcher compositor)))
    (when (and switcher (switcher-open-p switcher))
      (if (eq state :pressed)
          (cond
            ((plusp (input:key-modifier-mask name))
             nil)
            ((string-equal name "Tab")
             (advance-switcher compositor (if (shift-held-p compositor) -1 1)))
            ((string-equal name "Escape")
             (cancel-switcher compositor :reason :escape))
            (t
             (cancel-switcher compositor :reason :other-key)
             nil))
          (progn
            (unless (modifier-hold-p compositor (switcher-modifier switcher))
              (commit-switcher compositor))
            (string-equal name "Tab"))))))

(defmethod headless:switcher-pointer-press ((compositor headless:headless-compositor))
  "A click means the overlay was not what was wanted: cancel it, then click.

The press still reaches whatever is under the pointer -- a click that dismissed the
switcher goes on to do what a click does -- and cancelling changes no focus, so the
click lands where it was meant to.  Returns the cancelled switcher, or NIL when none
was open."
  (cancel-switcher compositor :reason :pointer))
