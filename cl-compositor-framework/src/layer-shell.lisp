;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Placement policy for layer surfaces: where a panel, a wallpaper and a
;;;; notification go, and how much of the output each reserves.
;;;;
;;;; The protocol state machine is cl-wayland-server's LAYER-SHELL.LISP.  The one
;;;; thing it cannot answer is a size: "0 means the compositor assigns it" is a
;;;; question only the compositor can answer, because it knows the output and the
;;;; other surfaces' exclusive zones.  This file is that answer, and the stacking
;;;; and focusing that go with it:
;;;;
;;;;   * a layer surface is placed inside the output rectangle by its anchors and
;;;;     margins, with both opposite anchors spanning the space between them;
;;;;   * a positive exclusive zone reserves its distance plus the margin on that
;;;;     edge, and a zero zone places the surface inside the usable area instead;
;;;;   * the four layers stack below and above ordinary windows, background at the
;;;;     bottom and overlay at the top;
;;;;   * keyboard interactivity decides whether a surface can take the keyboard,
;;;;     and an `exclusive' surface on the top or overlay layer keeps it.
;;;;
;;;; One compositor may drive several outputs, and an exclusive zone is one output's:
;;;; a bar on the laptop panel does not shrink the television beside it.  Every
;;;; arrangement therefore works on one output's box, which is why the arithmetic takes
;;;; an output rather than reading the compositor everywhere.

(in-package #:cf.backend.headless)

;;; ---------------------------------------------------------------------------
;;; The state the protocol exposes
;;; ---------------------------------------------------------------------------

(defun layer-surface-exclusive-edge (layer-surface)
  "The one edge LAYER-SURFACE's positive exclusive zone applies to, or NIL.

The protocol makes a positive zone meaningful only when the surface is anchored to
one edge, or to one edge and both perpendicular ones (a bar).  A corner anchor, two
parallel anchors, all four anchors or none make the zone meaningless, and the spec
says such a zone is treated as zero -- which is what NIL means here."
  (let ((anchor (srv:layer-surface-anchor layer-surface)))
    (when (plusp (srv:layer-surface-exclusive-zone layer-surface))
      (let ((top (logtest anchor +zwlr-layer-surface-v1-anchor-top+))
            (bottom (logtest anchor +zwlr-layer-surface-v1-anchor-bottom+))
            (left (logtest anchor +zwlr-layer-surface-v1-anchor-left+))
            (right (logtest anchor +zwlr-layer-surface-v1-anchor-right+)))
        (cond
          ;; Exactly one edge: a wallpaper, a side dock, a notification column.
          ((and top (not bottom) (not left) (not right)) :top)
          ((and bottom (not top) (not left) (not right)) :bottom)
          ((and left (not right) (not top) (not bottom)) :left)
          ((and right (not left) (not top) (not bottom)) :right)
          ;; One edge and both perpendicular ones: a bar.
          ((and top (not bottom) left right) :top)
          ((and bottom (not top) left right) :bottom)
          ((and left (not right) top bottom) :left)
          ((and right (not left) top bottom) :right)
          (t nil))))))

(defun layer-surface-mapped-p (surface)
  "Whether SURFACE is a live, mapped layer surface the compositor should arrange."
  (let ((shell (and (srv:surface-mapped-p surface)
                    (srv:surface-shell-surface surface))))
    (and (typep shell 'srv:zwlr-layer-surface-v1)
         (srv:zwlr-layer-surface-v1-live-p shell)
         (not (srv:zwlr-layer-surface-v1-closed-p shell))
         t)))

;;; ---------------------------------------------------------------------------
;;; The usable area
;;; ---------------------------------------------------------------------------

(defun layer-surface-output-state (compositor layer-surface)
  "The output LAYER-SURFACE belongs to, defaulting to its compositor's primary one."
  (let ((surface (srv:zwlr-layer-surface-v1-surface layer-surface)))
    (or (and surface (surface-output surface))
        (compositor-primary-output compositor))))

(defun layer-usable-area (compositor &key exclude output)
  "What is left of OUTPUT after every mapped positive exclusive zone.

Returns four values: X, Y, WIDTH and HEIGHT in the compositor's layout space, so an
output at (1280, 0) answers a rectangle starting at 1280 rather than at 0.  OUTPUT
defaults to the primary output.  EXCLUDE is a layer surface to leave out, which is the
surface being arranged: a bar does not reserve space from itself.  A zone's margin
counts as part of the reservation, as the protocol says.

Only a zone with an edge (LAYER-SURFACE-EXCLUSIVE-EDGE) reserves anything; the same
surface that is treated as zero for placement because it is corner-anchored therefore
reserves nothing.  A mapped surface with zone -1 reserves nothing either: it asked to
stretch below the others.  A surface on another output reserves nothing from this one."
  (let ((output (or output (compositor-primary-output compositor)))
        (left 0) (top 0) (right 0) (bottom 0))
    (dolist (surface (compositor-surfaces compositor))
      (let ((shell (and (layer-surface-mapped-p surface)
                        (srv:surface-shell-surface surface))))
        (when (and shell
                   (not (eq shell exclude))
                   (eq (surface-output surface) output))
          (let ((edge (layer-surface-exclusive-edge shell)))
            (when edge
              (let ((zone (effective-exclusive-zone compositor shell)))
                (multiple-value-bind (margin-top margin-right margin-bottom margin-left)
                    (srv:layer-surface-margins shell)
                  (ecase edge
                    (:top (setf top (max top (+ zone margin-top))))
                    (:bottom (setf bottom (max bottom (+ zone margin-bottom))))
                    (:left (setf left (max left (+ zone margin-left))))
                    (:right (setf right (max right (+ zone margin-right))))))))))))
    (let ((width (output-width output))
          (height (output-height output)))
      (values (+ (output-x output) left)
              (+ (output-y output) top)
              (max 0 (- width left right))
              (max 0 (- height top bottom))))))

;;; ---------------------------------------------------------------------------
;;; One surface's rectangle
;;; ---------------------------------------------------------------------------

(defun layer-surface-placement (compositor layer-surface &optional output)
  "Where LAYER-SURFACE belongs on OUTPUT, as X, Y, WIDTH and HEIGHT.

The rectangle is in the compositor's layout space, so an output at (1280, 0) places
its bar at 1280 rather than at 0.  OUTPUT defaults to the surface's own output.  A zero
requested dimension is the span between the two opposite anchors, margins and any
exclusive zones included; the protocol has already refused a zero dimension without
opposite anchors.  A zero exclusive zone places the surface inside the usable area, so
it moves out of the way of bars; a positive zone or -1 places it against the output's
own edges."
  (let ((output (or output (layer-surface-output-state compositor layer-surface))))
    (multiple-value-bind (usable-x usable-y usable-width usable-height)
        (layer-usable-area compositor :exclude layer-surface :output output)
      (let* ((zone (effective-exclusive-zone compositor layer-surface))
             (relative (zerop zone))
             (bounds-x (if relative usable-x (output-x output)))
             (bounds-y (if relative usable-y (output-y output)))
             (bounds-width (if relative usable-width (output-width output)))
             (bounds-height (if relative usable-height (output-height output)))
             (anchor (srv:layer-surface-anchor layer-surface))
             (left-anchored (logtest anchor +zwlr-layer-surface-v1-anchor-left+))
             (right-anchored (logtest anchor +zwlr-layer-surface-v1-anchor-right+))
             (top-anchored (logtest anchor +zwlr-layer-surface-v1-anchor-top+))
             (bottom-anchored (logtest anchor +zwlr-layer-surface-v1-anchor-bottom+)))
        (multiple-value-bind (margin-top margin-right margin-bottom margin-left)
            (srv:layer-surface-margins layer-surface)
          (multiple-value-bind (requested-width requested-height)
              (srv:layer-surface-size layer-surface)
            (let* ((width (cond ((plusp requested-width) requested-width)
                                ((and left-anchored right-anchored)
                                 (max 0 (- bounds-width margin-left margin-right)))
                                (t 0)))
                   (height (cond ((plusp requested-height) requested-height)
                                 ((and top-anchored bottom-anchored)
                                  (max 0 (- bounds-height margin-top margin-bottom)))
                                 (t 0)))
                   (x (cond ((and left-anchored right-anchored)
                             (+ bounds-x margin-left))
                            (left-anchored (+ bounds-x margin-left))
                            (right-anchored
                             (- (+ bounds-x bounds-width) width margin-right))
                            (t (+ bounds-x (floor (- bounds-width width) 2)))))
                   (y (cond ((and top-anchored bottom-anchored)
                             (+ bounds-y margin-top))
                            (top-anchored (+ bounds-y margin-top))
                            (bottom-anchored
                             (- (+ bounds-y bounds-height) height margin-bottom))
                            (t (+ bounds-y (floor (- bounds-height height) 2))))))
              (values x y width height))))))))

;;; ---------------------------------------------------------------------------
;;; Stacking
;;; ---------------------------------------------------------------------------

(defgeneric effective-layer (compositor layer-surface)
  (:documentation
   "The layer LAYER-SURFACE is drawn in on COMPOSITOR, one of the protocol's keywords.

The default is the layer the client asked for.  A compositor that configures layers by
namespace -- a rule that puts the bar in the top layer whatever it asked for -- answers
with its rule's layer here, and stacking, the usable area and keyboard interactivity all
follow the answer.")
  (:method ((compositor headless-compositor) (layer-surface srv:zwlr-layer-surface-v1))
    (declare (ignore compositor))
    (srv:layer-surface-layer layer-surface)))

(defgeneric effective-exclusive-zone (compositor layer-surface)
  (:documentation
   "The exclusive zone LAYER-SURFACE reserves on COMPOSITOR, as a number.

The default is the protocol value the client set.  A compositor that configures a
surface by namespace answers differently: a panel it draws over the layout rather than
beside it reserves nothing, and a bar hidden for a fullscreen window must not reserve the
space it is not using.  The usable area and the surface's own placement both read this,
so one answer keeps them consistent.")
  (:method ((compositor headless-compositor)
            (layer-surface srv:zwlr-layer-surface-v1))
    (declare (ignore compositor))
    (srv:layer-surface-exclusive-zone layer-surface)))

(defgeneric layer-surface-hidden-p (compositor layer-surface)
  (:documentation
   "Whether COMPOSITOR hides LAYER-SURFACE, whatever the client asked for.

The default is NIL.  A compositor with a smart-hide policy answers true when the surface
should not be drawn -- a bar that gets out of the way of a fullscreen window -- and the
arrangement hides its node and asks EFFECTIVE-EXCLUSIVE-ZONE for the space it may use.
The client is not told: the protocol has no hidden state, and its configure still owes
it the size it would have.")
  (:method ((compositor headless-compositor)
            (layer-surface srv:zwlr-layer-surface-v1))
    (declare (ignore compositor layer-surface))
    nil))

(defgeneric usable-area-changed (compositor output x y width height)
  (:documentation
   "OUTPUT's usable area -- the rectangle its exclusive zones leave -- is now X, Y,
WIDTH and HEIGHT.

Called when an arrangement finds it different from the last one, which is how a window
policy learns that a bar appeared, grew, shrank or went away: the zones are layer-shell
state, and nothing else in the tree changes when one does.  The default does nothing.")
  (:method ((compositor headless-compositor) output x y width height)
    (declare (ignore output x y width height))
    nil))

(defun layer-rank (layer)
  "The draw-order rank of a layer: background, bottom, windows, top, overlay.

Windows and everything with no layer rank sit between bottom and top, which is what
the protocol's own description of the layers says."
  (case layer
    (:background 0)
    (:bottom 1)
    (:top 3)
    (:overlay 4)
    (t 2)))

(defun layer-node-rank (compositor node)
  "The rank of NODE in COMPOSITOR's draw order: its effective layer, or a window's 2."
  (let* ((surface (and (typep node 'scene:buffer-node)
                       (scene:buffer-node-surface node)))
         (shell (and surface (srv:surface-shell-surface surface))))
    (if (typep shell 'srv:zwlr-layer-surface-v1)
        (layer-rank (effective-layer compositor shell))
        2)))

(defun stack-layer-surface (compositor node layer)
  "Put NODE in COMPOSITOR's root at the boundary its LAYER names, and return NODE.

A node goes directly below the first sibling of a higher layer; the top layer has no
higher sibling and is raised.  Nodes of the same layer keep whatever order they had,
which the protocol leaves undefined, and the function never moves a non-layer node."
  (let* ((scene (compositor-scene compositor))
         (root (scene:scene-root scene))
         (rank (layer-rank layer))
         (children (scene:node-children root))
         (higher (find-if (lambda (sibling)
                            (and (not (eq sibling node))
                                 (> (layer-node-rank compositor sibling) rank)))
                          children))
         (x (scene:node-x node))
         (y (scene:node-y node)))
    (if higher
        (scene:scene-place-node-below scene node :below higher :x x :y y)
        (progn
          (scene:set-node-position node x y)
          (scene:node-raised node)))
    node))

;;; ---------------------------------------------------------------------------
;;; Arranging
;;; ---------------------------------------------------------------------------

(defun arrange-layer-surfaces (compositor)
  "Place every mapped layer surface of COMPOSITOR and configure a changed size.

Each surface is stacked by layer and moved to its rectangle on its own output; one
whose decided size differs from the size it was last configured with is sent a
configure, and the CONFIGURE-LAYER-SURFACE call is what decides that, so a commit that
changed only a buffer costs no protocol traffic.  Returns true when any node moved."
  (let ((moved nil))
    (dolist (surface (compositor-surfaces compositor))
      (let ((layer-surface (srv:surface-shell-surface surface)))
        (when (and (typep layer-surface 'srv:zwlr-layer-surface-v1)
                   (srv:zwlr-layer-surface-v1-live-p layer-surface)
                   (not (srv:zwlr-layer-surface-v1-closed-p layer-surface))
                   (srv:surface-committed-p surface))
          (multiple-value-bind (x y width height)
              (layer-surface-placement compositor layer-surface)
            ;; A surface that has not mapped has no node yet; its configure is
            ;; still owed, because the size is what lets it attach a buffer.
            (let ((node (and (srv:surface-mapped-p surface)
                             (surface-scene-node surface)))
                  (hidden (layer-surface-hidden-p compositor layer-surface)))
              (when node
                (cond
                  (hidden
                   (when (scene:node-visible-p node)
                     (setf (scene:node-visible-p node) nil)
                     (setf moved t)))
                  (t
                   (unless (scene:node-visible-p node)
                     (setf (scene:node-visible-p node) t)
                     (setf moved t))
                   (unless (and (= x (scene:node-x node))
                                (= y (scene:node-y node)))
                     (scene:set-node-position node x y)
                     (setf moved t))
                   (stack-layer-surface compositor node
                                        (effective-layer compositor layer-surface))))))
            (srv:configure-layer-surface layer-surface width height)))))
    ;; The zones are layer-shell state, so an arrangement is the only place that can
    ;; notice the area a window policy is allowed to use changing -- per output, because
    ;; a bar on one output is not a bar on another.
    (dolist (output (compositor-outputs compositor))
      (multiple-value-bind (x y width height)
          (layer-usable-area compositor :output output)
        (unless (equal (list x y width height) (output-usable-area output))
          (setf (output-usable-area output) (list x y width height))
          (usable-area-changed compositor output x y width height))))
    moved))

;;; ---------------------------------------------------------------------------
;;; The hooks the server calls
;;; ---------------------------------------------------------------------------

(defmethod srv:layer-surface-committed ((surface cf-surface)
                                        (layer-surface srv:zwlr-layer-surface-v1))
  "Arrange every layer surface after SURFACE's commit made its state current.

Arranging all of them, rather than only the one that committed, is what makes an
exclusive zone take effect on its neighbours: a bar that grows by eight pixels moves
the notification below it without the notification's client doing anything.  A
compositor with no layer surfaces pays one walk of its surface list per commit."
  (let* ((owner (srv:surface-owner surface))
         (compositor (and owner (cf-compositor-headless owner))))
    (when compositor
      ;; The commit path adds SURFACE to the list only after this hook, so the
      ;; first configure would otherwise be arranged without the surface that
      ;; asked for it.
      (unless (member surface (compositor-surfaces compositor))
        (setf (compositor-surfaces compositor)
              (append (compositor-surfaces compositor) (list surface))))
      (arrange-layer-surfaces compositor)))
  nil)

(defmethod srv:layer-surface-closed ((surface cf-surface)
                                     (layer-surface srv:zwlr-layer-surface-v1))
  "Take a closed layer surface off the screen; its client may still destroy it."
  (declare (ignore layer-surface))
  (let* ((owner (srv:surface-owner surface))
         (compositor (and owner (cf-compositor-headless owner))))
    (when compositor
      (forget-surface compositor surface)))
  nil)

(defmethod on-new-layer-surface ((compositor headless-compositor) surface
                                 (layer-surface srv:zwlr-layer-surface-v1))
  "Give a mapped layer surface its node, then place and stack it.

CALL-NEXT-METHOD creates the node and records it on the surface; the arrangement that
follows reads the state the commit just applied."
  (declare (ignore layer-surface))
  (prog1 (call-next-method)
    (arrange-layer-surfaces compositor)))

;;; ---------------------------------------------------------------------------
;;; Keyboard interactivity
;;; ---------------------------------------------------------------------------

(defmethod shell-takes-keyboard-focus ((compositor headless-compositor)
                                       (shell srv:zwlr-layer-surface-v1))
  "Whether a layer surface may take the keyboard, from its interactivity and layer.

`exclusive' means the top and overlay layers keep the keyboard, and the protocol
leaves the bottom and background layers to normal focus semantics.  `on-demand' is a
normal focusable surface, which the map path does not focus by itself: the user's
click does.  While the session is locked no layer surface takes the keyboard either:
it is hidden, and the lock client owns the session."
  (if (compositor-locked-p compositor)
      nil
      (case (srv:layer-surface-keyboard-interactivity shell)
        (:exclusive (and (member (effective-layer compositor shell) '(:top :overlay)) t))
        (:on-demand t)
        (t nil))))

(defmethod layer-exclusive-focus-held-p ((compositor headless-compositor))
  "Whether a mapped exclusive layer surface on the top or overlay layer exists."
  (loop for surface in (compositor-surfaces compositor)
        thereis (let ((shell (and (layer-surface-mapped-p surface)
                                  (srv:surface-shell-surface surface))))
                  (and shell
                       (member (srv:layer-surface-layer shell) '(:top :overlay))
                       (eq (srv:layer-surface-keyboard-interactivity shell)
                           :exclusive)))))
