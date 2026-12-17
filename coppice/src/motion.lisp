;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Window and session motion built on the animation clock (D252).
;;;;
;;;; Everything here is a consumer of ANIMATION.lisp: it captures a set of scene
;;;; nodes and their target geometry, starts an animation whose UPDATE applies a
;;;; transform to those nodes, and its FINISH restores the layout's own values.
;;;; The transforms use the scene's per-node scale, so a client buffer stretches
;;;; into an animating frame without the client being reconfigured, and a title
;;;; bar grows or shrinks with its frame.
;;;;
;;;; The per-event tables are read through EVENT-ANIMATION-TIMING, so a session
;;;; with the built-in zero durations takes the instant path everywhere.
;;;;
;;;; Drag physics is an elastic lattice of points attached to a floating window:
;;;; the pointer pins one point and loads the rest, the lattice integrates under
;;;; stiffness, damping and coupling, and the window's content is drawn as a grid
;;;; of snapshot tiles placed from the deformed lattice.  The tiles are removed
;;;; and the live client node shown again when the sheet settles.

(in-package #:cl-user)

(in-package #:coppice)

(defvar *animate-layout-changes* t
  "Whether APPLY-LAYOUT animates frames whose rectangles changed.

Bound to NIL while a pointer grab is moving or resizing a window, because the
grab's own motion is the animation and a second one would fight it.")

(defparameter +window-slide-distance+ 24
  "How far, in layout pixels, a window slides in or out for a :SLIDE transition.")

;;; ---------------------------------------------------------------------------
;;; Node capture and geometric transforms
;;; ---------------------------------------------------------------------------

(defun capture-node-states (nodes)
  "NODES as (NODE X Y SCALE-X SCALE-Y OPACITY EFFECT EFFECT-PROGRESS) records."
  (loop for node in nodes
        when node
          collect (list node
                        (scene:node-x node) (scene:node-y node)
                        (scene:node-scale-x node) (scene:node-scale-y node)
                        (scene:node-opacity node)
                        (scene:node-effect node)
                        (scene:node-effect-progress node))))

(defun restore-node-states (states)
  "Put every node in STATES back to the geometry, scale, opacity and effect captured."
  (dolist (state states)
    (destructuring-bind (node x y scale-x scale-y opacity effect effect-progress) state
      (scene:set-node-position node x y)
      (setf (scene:node-scale-x node) scale-x
            (scene:node-scale-y node) scale-y
            (scene:node-opacity node) opacity
            (scene:node-effect node) effect
            (scene:node-effect-progress node) effect-progress))))

(defun set-states-opacity (states alpha)
  "Set every node in STATES to its captured opacity multiplied by ALPHA."
  (let ((alpha (max 0d0 (min 1d0 (float alpha 1d0)))))
    (dolist (state states)
      (destructuring-bind (node x y scale-x scale-y opacity effect effect-progress) state
        (declare (ignore x y scale-x scale-y effect effect-progress))
        (setf (scene:node-opacity node) (max 0d0 (min 1d0 (* opacity alpha))))))))

(defun set-states-effect (states effect alpha)
  "Set every node in STATES to EFFECT at strength ALPHA 0..1, if EFFECT is non-NIL.

A transition that names an effect fades it toward identity as its progress reaches
one, so the settled window is drawn through no shader at all."
  (when (and effect (not (eq effect :none)))
    (let ((alpha (max 0d0 (min 1d0 (float alpha 1d0)))))
      (dolist (state states)
        (destructuring-bind (node x y scale-x scale-y opacity old-effect old-progress)
            state
          (declare (ignore x y scale-x scale-y opacity old-effect old-progress))
          (setf (scene:node-effect node) effect
                (scene:node-effect-progress node) alpha))))))

(defun apply-states-transform (states target-rect current-rect)
  "Place every node in STATES so its target position scales from TARGET-RECT to CURRENT-RECT.

TARGET-RECT is (X Y WIDTH HEIGHT) in the layout the nodes were captured for and
CURRENT-RECT is where that rectangle is being drawn during the animation.  A node's
scale becomes the rectangle's scale, so a client buffer, a title bar and a border all
stretch together; the node's own scale and opacity are left at their captured values."
  (destructuring-bind (fx fy fw fh) target-rect
    (destructuring-bind (tx ty tw th) current-rect
      (let* ((sx (/ (float tw 1d0) (max 1 fw)))
             (sy (/ (float th 1d0) (max 1 fh))))
        (dolist (state states)
          (destructuring-bind (node x y scale-x scale-y opacity effect effect-progress) state
            (declare (ignore opacity effect effect-progress))
            (scene:set-node-position node
                                     (+ tx (* (- x fx) sx))
                                     (+ ty (* (- y fy) sy)))
            (setf (scene:node-scale-x node) (* scale-x sx)
                  (scene:node-scale-y node) (* scale-y sy))))))))

(defun lerp (from to progress)
  "Linear interpolation from FROM to TO at PROGRESS."
  (+ from (* (- to from) progress)))

(defun lerp-rect (a b progress)
  "Interpolate rectangle A toward rectangle B at PROGRESS."
  (destructuring-bind (ax ay aw ah) a
    (destructuring-bind (bx by bw bh) b
      (list (round (lerp ax bx progress)) (round (lerp ay by progress))
            (max 1 (round (lerp aw bw progress))) (max 1 (round (lerp ah bh progress)))))))

(defun centred-scaled-rect (rect scale)
  "RECT scaled about its centre by SCALE, as a rectangle."
  (destructuring-bind (x y width height) rect
    (let* ((new-width (max 1 (round (* width scale))))
           (new-height (max 1 (round (* height scale)))))
      (list (+ x (floor (- width new-width) 2))
            (+ y (floor (- height new-height) 2))
            new-width new-height))))

(defun frame-decoration-node-list (frame)
  "The decoration nodes FRAME owns, or NIL before it has been drawn."
  (let ((nodes (frame-decoration-nodes frame)))
    (when nodes
      (append (list (frame-decoration-nodes-shadow nodes)
                    (frame-decoration-nodes-background nodes)
                    (frame-decoration-nodes-border nodes)
                    (frame-decoration-nodes-title nodes)
                    (frame-decoration-nodes-highlight nodes)
                    (frame-decoration-nodes-shade nodes))
              (mapcar #'cdr (frame-decoration-nodes-tabs nodes))))))

(defun frame-visual-nodes (frame)
  "Every scene node that draws FRAME's shown window and its chrome, once each."
  (let ((nodes '()))
    (flet ((add (node)
             (when (and node (not (member node nodes :test #'eq)))
               (push node nodes))))
      (let ((client (frame-shown-client frame)))
        (when client (add (cf:surface-scene-node client))))
      (dolist (node (frame-decoration-node-list frame)) (add node)))
    nodes))

(defun frame-visual-rect (frame compositor)
  "The rectangle FRAME is currently drawn at, as (X Y WIDTH HEIGHT), or NIL."
  (let ((nodes (frame-decoration-nodes frame)))
    (or (and nodes (frame-decoration-nodes-rect nodes))
        (let ((group (frame-workspace frame compositor)))
          (when group
            (let ((region (workspace-region group)))
              (when region
                (let ((entry (find frame
                                   (workspace-frame-rects group
                                                          (region-x region)
                                                          (region-y region)
                                                          (region-width region)
                                                          (region-height region))
                                   :key #'first :test #'eq)))
                  (when entry (rest entry))))))))))

;;; ---------------------------------------------------------------------------
;;; Colours
;;; ---------------------------------------------------------------------------

(defun blend-colour (from to progress)
  "Blend premultiplied colours FROM and TO at PROGRESS, channel by channel."
  (let ((p (max 0d0 (min 1d0 progress))))
    (flet ((channel (shift)
             (let ((a (ldb (byte 8 shift) from))
                   (b (ldb (byte 8 shift) to)))
               (round (lerp a b p)))))
      (logior (ash (channel 24) 24)
              (ash (channel 16) 16)
              (ash (channel 8) 8)
              (channel 0)))))

;;; ---------------------------------------------------------------------------
;;; Window open and close transitions
;;; ---------------------------------------------------------------------------

(defun window-style-frame (style target-rect progress enter-p start-scale &key slide-distance)
  "Return a window's visual rectangle and opacity for an open/close transition.

STYLE is :FADE, :SLIDE, :POPIN, :ZOOM or :NONE; TARGET-RECT is the final layout
rectangle; PROGRESS runs 0..1 from the start to the end of the transition.  ENTER-P
means progress 0 is hidden and 1 is the settled window; a close reverses it.
START-SCALE is the poppin/zoom scale at the hidden end.  Returns two values: the
rectangle and the opacity."
  (let* ((alpha (if enter-p progress (- 1d0 progress)))
         (rect (cond
                 ((eq style :slide)
                  (destructuring-bind (x y width height) target-rect
                    (let ((offset (or slide-distance 24)))
                      (list x
                            (if enter-p
                                (+ y (round (* offset (- 1d0 progress))))
                                (+ y (round (* offset progress))))
                            width height))))
                 ((member style '(:popin :zoom) :test #'eq)
                  (let ((scale (if enter-p
                                   (lerp start-scale 1d0 progress)
                                   (lerp 1d0 start-scale progress))))
                    (centred-scaled-rect target-rect scale)))
                 (t target-rect))))
    (values rect alpha)))

(defun animate-window-in (compositor frame &optional rect)
  "Start COMPOSITOR's opening transition for FRAME, if one is configured."
  (multiple-value-bind (active duration curve)
      (event-animation-timing compositor :windows-in)
    (when active
      (let ((style (event-style compositor :windows-in))
            (effect (event-effect compositor :windows-in))
            (rect (or rect (frame-visual-rect frame compositor))))
        (unless (or (null rect) (and (eq style :none) (null effect)))
          (let* ((nodes (frame-visual-nodes frame))
                 (states (capture-node-states nodes))
                 (scale (if (eq style :zoom) 0.8d0 (event-scale compositor :windows-in))))
            (when nodes
              (cancel-animation compositor (list :frame frame))
              (start-animation
               compositor
               :key (list :frame frame)
               :duration duration
               :curve curve
               :update (lambda (progress)
                         (multiple-value-bind (current alpha)
                             (window-style-frame style rect progress t scale
                                                 :slide-distance +window-slide-distance+)
                           (apply-states-transform states rect current)
                           (set-states-opacity states alpha))
                         (set-states-effect states effect (- 1d0 progress)))
               :finish (lambda ()
                         (restore-node-states states))))))))))

(defun maybe-animate-window-open (compositor surface)
  "Start the opening transition for SURFACE's frame when its first frame is shown.

A client that is placed before it draws (D246) has a frame and a node but no pixels;
the transition waits for the first mapped commit, which is the first frame the window
can actually be seen."
  (let ((frame (and surface (window-frame surface compositor))))
    (when (and frame
               (not (frame-entered-p frame))
               (eq (frame-shown-client frame) surface)
               (srv:surface-mapped-p surface)
               (srv:surface-current-buffer surface))
      (setf (frame-entered-p frame) t)
      (animate-window-in compositor frame))))

;;; ---------------------------------------------------------------------------
;;; Layout changes: moving and resizing frames
;;; ---------------------------------------------------------------------------

(defun capture-visible-frame-rects (compositor)
  "Every frame of each selected group with the rectangle it is drawn at."
  (let ((captured '()))
    (dolist (output (compositor-outputs compositor))
      (dolist (region (region-leaves (first (output-regions output))))
        (let ((group (region-selection region)))
          (when group
            (dolist (entry (workspace-frame-rects group
                                                  (region-x region) (region-y region)
                                                  (region-width region)
                                                  (region-height region)))
              (let* ((frame (first entry))
                     (nodes (frame-decoration-nodes frame))
                     (drawn (and nodes (frame-decoration-nodes-rect nodes))))
                ;; The drawn rectangle is where the frame is *now*; the
                ;; recomputed one is where the model will put it, which is the
                ;; target of this layout pass, not its starting point.
                (push (cons frame (or (and drawn (copy-list drawn))
                                      (rest entry)))
                      captured)))))))
    captured))

(defun cancel-layout-animations (compositor)
  "Finish every in-flight frame move/resize animation on COMPOSITOR."
  (dolist (animation (copy-list (compositor-animations compositor)))
    (let ((key (animation-key animation)))
      (when (and (consp key) (eq (first key) :layout-frame))
        (cancel-animation compositor key)))))

(defun animate-frame-layout (compositor frame old-rect new-rect)
  "Animate FRAME from OLD-RECT to NEW-RECT using the move and resize tables.

MOVE and RESIZE have independent timelines, so a slow move can still resize quickly.
Either style being disabled makes that component jump to its final value.  The frame's
chrome is scaled as before, but the client's own pixels are never stretched: its node
keeps its scale and is clipped to the animating content rectangle while it rides the
frame's origin.  A resize animation then reveals or hides a terminal's rows at their
native text size instead of scaling a stack window's glyphs up threefold and snapping
them back at the end (D253).  Returns the animation, or NIL when neither table is active."
  (multiple-value-bind (move-active move-duration move-curve)
      (event-animation-timing compositor :windows-move)
    (multiple-value-bind (resize-active resize-duration resize-curve)
        (event-animation-timing compositor :windows-resize)
      (when (and (or move-active resize-active)
                 (not (eq (event-style compositor :windows-move) :none)))
        (let ((nodes (frame-visual-nodes frame)))
          (when nodes
            (cancel-animation compositor (list :layout-frame frame))
            (let* ((client (frame-shown-client frame))
                   (client-node (and client (cf:surface-scene-node client)))
                   (chrome-nodes (remove client-node nodes :test #'eq))
                   (chrome-states (capture-node-states chrome-nodes))
                   (client-state (and client-node (first (capture-node-states
                                                         (list client-node)))))
                   (original-client-clip (and client-node
                                              (scene:node-clip-rect client-node)))
                   (total (max (if move-active move-duration 0d0)
                               (if resize-active resize-duration 0d0))))
              (start-animation
               compositor
               :key (list :layout-frame frame)
               :step (lambda (elapsed)
                       (let* ((move-progress (if move-active
                                                 (curve-value-at move-curve elapsed move-duration)
                                                 1d0))
                              (resize-progress (if resize-active
                                                   (curve-value-at resize-curve elapsed
                                                                   resize-duration)
                                                   1d0))
                              (current
                                (destructuring-bind (ox oy ow oh) old-rect
                                  (destructuring-bind (nx ny nw nh) new-rect
                                    (list (round (lerp ox nx move-progress))
                                          (round (lerp oy ny move-progress))
                                          (max 1 (round (lerp ow nw resize-progress)))
                                          (max 1 (round (lerp oh nh resize-progress))))))))
                         (apply-states-transform chrome-states new-rect current)
                         (when client-state
                           (destructuring-bind (node x y scale-x scale-y opacity
                                                effect effect-progress)
                               client-state
                             (declare (ignore opacity effect effect-progress))
                             (destructuring-bind (nx ny nw nh) new-rect
                               (declare (ignore nw nh))
                               (destructuring-bind (cx cy cw ch) current
                                 (scene:set-node-position
                                  node
                                  (+ x (- cx nx))
                                  (+ y (- cy ny)))
                                 (setf (scene:node-scale-x node) scale-x
                                       (scene:node-scale-y node) scale-y)
                                 (multiple-value-bind (content-x content-y
                                                       content-w content-h)
                                     (frame-content-rect
                                      (frame-drawing-decoration frame)
                                      cx cy cw ch)
                                   (setf (scene:node-clip-rect node)
                                         (list content-x content-y
                                               (max 1 content-w)
                                               (max 1 content-h))))))))
                         (>= elapsed total)))
               :finish (lambda ()
                         (apply-states-transform chrome-states new-rect new-rect)
                         (restore-node-states chrome-states)
                         (when client-state
                           (restore-node-states (list client-state))
                           (setf (scene:node-clip-rect (first client-state))
                                 original-client-clip)))))))))))

(defun animate-layout-changes (compositor before)
  "Start move/resize transitions for frames whose rectangles differ from BEFORE."
  (let ((after (capture-visible-frame-rects compositor)))
    (dolist (entry before)
      (let* ((frame (car entry))
             (old-rect (cdr entry))
             (new-rect (cdr (assoc frame after))))
        (when (and new-rect (not (equal old-rect new-rect)))
          ;; A frame that has just opened animates in rather than moving from
          ;; nowhere.
          (when (frame-entered-p frame)
            (animate-frame-layout compositor frame old-rect new-rect)))))))

;;; ---------------------------------------------------------------------------
;;; Focus transitions: border colour, rule opacity and unfocused dimming
;;; ---------------------------------------------------------------------------

(defun sync-frame-focus-animations (compositor frame old-active old-border-colour)
  "Start the focus transitions for FRAME after its decoration was synced.

OLD-ACTIVE is the active value the last drawing used and OLD-BORDER-COLOUR the
border colour the node held before this sync.  :BORDER transitions the ring,
:WINDOWS-OPACITY fades to the window rule's opacity, and :DIM-UNFOCUSED shades an
unfocused window.  A disabled table (or a disabled master switch) sets the target
at once, which is what keeps dim and blur visible without a fade."
  (let* ((nodes (frame-decoration-nodes frame))
         (client (frame-shown-client frame)))
    (when (and nodes client)
      (let* ((border (frame-decoration-nodes-border nodes))
             (shade (frame-decoration-nodes-shade nodes))
             (client-node (cf:surface-scene-node client))
             (new-colour (scene:rect-node-color border))
             (new-active (frame-decoration-nodes-active nodes)))
        ;; Border colour.
        (when (and border
                   (not (eq old-active new-active))
                   (plusp (decoration-border-width
                           (frame-decoration-nodes-decoration nodes))))
          (multiple-value-bind (active duration curve)
              (event-animation-timing compositor :border)
            (let ((from (or old-border-colour new-colour))
                  (to new-colour))
              (cancel-animation compositor (list :border frame))
              (if (and active (not (equal from to)))
                  (start-animation
                   compositor
                   :key (list :border frame)
                   :duration duration
                   :curve curve
                   :update (lambda (progress)
                             (setf (scene:rect-node-color border)
                                   (blend-colour from to progress)))
                   :finish (lambda ()
                             (setf (scene:rect-node-color border) to)))
                  (setf (scene:rect-node-color border) to)))))
        ;; Rule opacity: a window rule's :OPACITY is the settled value, and a focus
        ;; change or a rule reload fades to it.
        (let* ((target (window-rule-opacity client compositor))
               (previous (frame-decoration-nodes-opacity-target nodes)))
          (unless (= (float target 1d0) (float previous 1d0))
            (setf (frame-decoration-nodes-opacity-target nodes) (float target 1d0))
            (multiple-value-bind (active duration curve)
                (event-animation-timing compositor :windows-opacity)
              (cancel-animation compositor (list :opacity frame))
              (let* ((base-nodes (frame-visual-nodes frame))
                     (opacity-nodes (remove-if-not
                                     (lambda (node) (not (eq node shade)))
                                     (if client-node
                                         (cons client-node base-nodes)
                                         base-nodes)))
                     (starts (mapcar #'scene:node-opacity opacity-nodes)))
                (flet ((set-opacity (value)
                         (loop for node in opacity-nodes
                               do (setf (scene:node-opacity node)
                                        (max 0d0 (min 1d0 value))))))
                  (if active
                      (start-animation
                       compositor
                       :key (list :opacity frame)
                       :duration duration
                       :curve curve
                       :update (lambda (progress)
                                 (loop for node in opacity-nodes
                                       for start in starts
                                       do (setf (scene:node-opacity node)
                                                (max 0d0 (min 1d0
                                                              (lerp start target
                                                                    progress))))))
                       :finish (lambda () (set-opacity target)))
                      (set-opacity target)))))))
        ;; Unfocused dimming: the shade stays active with animation off.
        (let* ((dim (event-dim compositor :dim-unfocused))
               (wanted (if (and shade (not new-active) (plusp dim)) 1d0 0d0))
               (previous (frame-decoration-nodes-shade-target nodes)))
          (when (not (= wanted previous))
            (setf (frame-decoration-nodes-shade-target nodes) wanted)
            (when shade
              (multiple-value-bind (active duration curve)
                  (event-animation-timing compositor :dim-unfocused)
                (cancel-animation compositor (list :dim frame))
                (let ((from (scene:node-opacity shade)))
                  (if active
                      (start-animation
                       compositor
                       :key (list :dim frame)
                       :duration duration
                       :curve curve
                       :update (lambda (progress)
                                 (setf (scene:node-opacity shade)
                                       (max 0d0 (min 1d0 (lerp from wanted progress)))))
                       :finish (lambda ()
                                 (setf (scene:node-opacity shade) wanted)))
                      (setf (scene:node-opacity shade) wanted)))))))))))

;;; ---------------------------------------------------------------------------
;;; Window rules that ask for opacity
;;; ---------------------------------------------------------------------------

(defun window-rule-opacity (window &optional (compositor *compositor*))
  "WINDOW's rule opacity in COMPOSITOR, or 1.0 when no rule names one."
  (let* ((rule (and compositor window (matching-rule window compositor)))
         (value (and rule (getf rule :opacity))))
    (if (and (realp value) (<= 0 value 1))
        (float value 1d0)
        1d0)))

;;; ---------------------------------------------------------------------------
;;; Scratchpad backdrop
;;; ---------------------------------------------------------------------------

(defun scratchpad-backdrop-colour (compositor)
  "The scratchpad backdrop's premultiplied colour, black with the configured dim."
  (let ((alpha (round (* 255 (event-dim compositor :scratchpad)))))
    (ash (max 0 (min 255 alpha)) 24)))

(defun scratchpad-backdrop-blur (compositor)
  "The blur radius for the scratchpad backdrop, or 0 when blur is off."
  (if (event-blur compositor :scratchpad)
      (max 1 (or (decoration-blur (or (compositor-decoration compositor)
                                      +plain-decoration+))
                 12))
      0))

(defun show-scratchpad-backdrop (compositor window region)
  "Put the scratchpad's dim/blur backdrop behind WINDOW and fade it in."
  (let* ((scene (cf:compositor-scene compositor))
         (existing (compositor-scratchpad-dim compositor))
         (dim (event-dim compositor :scratchpad)))
    (when (plusp dim)
      (cancel-animation compositor :scratchpad-backdrop)
      (unless existing
        (setf existing (scene:make-rect-node (region-width region) (region-height region)
                                             (scratchpad-backdrop-colour compositor)
                                             :blur (scratchpad-backdrop-blur compositor)))
        (setf (scene:node-hit-test-p existing) nil))
      (setf (scene:rect-node-color existing) (scratchpad-backdrop-colour compositor)
            (scene:rect-node-blur existing) (scratchpad-backdrop-blur compositor))
      (let ((anchor (cf:surface-scene-node window)))
        (scene:scene-place-node-below scene existing :below anchor
                                      :x (region-x region) :y (region-y region))
        ;; A full-region shape, sized from the region every time it is shown.
        (scene:set-node-size existing (max 1 (region-width region))
                             (max 1 (region-height region))))
      (setf (compositor-scratchpad-dim compositor) existing)
      (setf (scene:node-visible-p existing) t)
      (multiple-value-bind (active duration curve)
          (event-animation-timing compositor :scratchpad)
        (if active
            (progn
              (setf (scene:node-opacity existing) 0d0)
              (start-animation
               compositor
               :key :scratchpad-backdrop
               :duration duration
               :curve curve
               :update (lambda (progress)
                         (setf (scene:node-opacity existing)
                               (max 0d0 (min 1d0 progress))))
               :finish (lambda ()
                         (setf (scene:node-opacity existing) 1d0))))
            (setf (scene:node-opacity existing) 1d0))))))

(defun hide-scratchpad-backdrop (compositor)
  "Fade out and remove COMPOSITOR's scratchpad backdrop, if it has one."
  (let ((node (compositor-scratchpad-dim compositor))
        (scene (cf:compositor-scene compositor)))
    (when node
      (cancel-animation compositor :scratchpad-backdrop)
      (flet ((remove-it ()
               (scene:scene-remove-node node)
               (when (eq node (compositor-scratchpad-dim compositor))
                 (setf (compositor-scratchpad-dim compositor) nil))))
        (multiple-value-bind (active duration curve)
            (event-animation-timing compositor :scratchpad)
          (if active
              (let ((from (scene:node-opacity node)))
                (start-animation
                 compositor
                 :key :scratchpad-backdrop
                 :duration duration
                 :curve curve
                 :update (lambda (progress)
                           (setf (scene:node-opacity node)
                                 (max 0d0 (min 1d0 (lerp from 0d0 progress)))))
                 :finish (lambda ()
                           (setf (scene:node-opacity node) 1d0)
                           (remove-it))))
              (remove-it)))))))

;;; ---------------------------------------------------------------------------
;;; Dialog shades
;;; ---------------------------------------------------------------------------

(defun toplevel-parent-window (surface)
  "SURFACE's parent toplevel's wl_surface, or NIL when it has no parent."
  (let* ((shell (and (typep surface 'srv:surface)
                     (srv:surface-shell-surface surface)))
         (toplevel (and shell (srv:xdg-surface-role shell)))
         (parent (and (typep toplevel 'srv:xdg-toplevel)
                      (srv:xdg-toplevel-parent toplevel)))
         (parent-shell (and parent (srv:xdg-toplevel-shell-surface parent))))
    (and parent-shell (srv:xdg-surface-surface parent-shell))))

(defun attach-dialog-shade (compositor surface)
  "Put the configured dialog shade over SURFACE's parent window, if it has one."
  (let* ((parent (toplevel-parent-window surface))
         (frame (and parent (window-frame parent compositor)))
         (nodes (and frame (frame-decoration-nodes frame)))
         (rect (and nodes (frame-decoration-nodes-rect nodes)))
         (dim (event-dim compositor :dialogs)))
    (when (and frame rect (plusp dim)
               (not (assoc surface (compositor-dialog-shades compositor) :test #'eq)))
      (destructuring-bind (x y width height) rect
        (let* ((decoration (frame-drawing-decoration frame))
               (scene (cf:compositor-scene compositor))
               (shade (scene:make-rect-node 1 1 (ash (round (* 255 dim)) 24))))
          (multiple-value-bind (cx cy cw ch)
              (frame-content-rect decoration x y width height)
            (scene:set-node-size shade (max 1 cw) (max 1 ch))
            (scene:scene-place-node-below scene shade :below (frame-decoration-nodes-border nodes)
                                          :x cx :y cy))
          (setf (scene:node-hit-test-p shade) nil
                (scene:node-opacity shade) 0d0)
          (push (cons surface shade) (compositor-dialog-shades compositor))
          (multiple-value-bind (active duration curve)
              (event-animation-timing compositor :dialogs)
            (if active
                (start-animation
                 compositor
                 :key (list :dialog-shade surface)
                 :duration duration
                 :curve curve
                 :update (lambda (progress)
                           (setf (scene:node-opacity shade)
                                 (max 0d0 (min 1d0 progress))))
                 :finish (lambda ()
                           (setf (scene:node-opacity shade) 1d0)))
                (setf (scene:node-opacity shade) 1d0))))))))

(defun detach-dialog-shade (compositor surface)
  "Remove SURFACE's dialog shade, if it has one."
  (let ((entry (assoc surface (compositor-dialog-shades compositor) :test #'eq)))
    (when entry
      (let ((shade (cdr entry)))
        (setf (compositor-dialog-shades compositor)
              (remove entry (compositor-dialog-shades compositor) :test #'eq))
        (cancel-animation compositor (list :dialog-shade surface))
        (multiple-value-bind (active duration curve)
            (event-animation-timing compositor :dialogs)
          (flet ((remove-it () (scene:scene-remove-node shade)))
            (if active
                (let ((from (scene:node-opacity shade)))
                  (start-animation
                   compositor
                   :key (list :dialog-shade surface)
                   :duration duration
                   :curve curve
                   :update (lambda (progress)
                             (setf (scene:node-opacity shade)
                                   (max 0d0 (min 1d0 (lerp from 0d0 progress)))))
                   :finish (lambda ()
                             (setf (scene:node-opacity shade) 1d0)
                             (remove-it))))
                (remove-it))))))))

(defun prune-dialog-shades (compositor)
  "Drop dialog shades whose dialog has gone or whose parent window vanished."
  (dolist (entry (copy-list (compositor-dialog-shades compositor)))
    (let ((dialog (car entry)))
      (unless (and (live-window-p dialog)
                   (frame-decoration-nodes (window-frame dialog compositor)))
        (detach-dialog-shade compositor dialog)))))

;;; ---------------------------------------------------------------------------
;;; Layer-shell fades
;;; ---------------------------------------------------------------------------

(defmethod cf:on-new-layer-surface :after ((compositor coppice-compositor) surface
                                           layer-surface)
  "Fade a newly mapped layer surface in when the :LAYERS table is active."
  (declare (ignore layer-surface))
  (let ((node (and surface (cf:surface-scene-node surface))))
    (when node
      (multiple-value-bind (active duration curve)
          (event-animation-timing compositor :layers)
        (when active
          (setf (scene:node-opacity node) 0d0)
          (start-animation
           compositor
           :key (list :layer surface)
           :duration duration
           :curve curve
           :update (lambda (progress)
                     (setf (scene:node-opacity node)
                           (max 0d0 (min 1d0 progress))))
           :finish (lambda ()
                     (setf (scene:node-opacity node) 1d0))))))))

;;; ---------------------------------------------------------------------------
;;; Minimize and restore
;;; ---------------------------------------------------------------------------

(defun minimized-target-rect (compositor window frame rect)
  "Where FRAME's window shrinks to while minimizing: bottom centre of its region.

RECT is the frame's rectangle before minimization, used for the width and height
scale.  Returns the target rectangle for the :WINDOWS-MINIMIZE transition."
  (let* ((group (frame-workspace frame compositor))
         (region (and group (workspace-region group)))
         (area-x (if region (region-x region) 0))
         (area-y (if region (region-y region) 0))
         (area-w (if region (region-width region) (first rect)))
         (area-h (if region (region-height region) (second rect)))
         (scale (event-scale compositor :windows-minimize))
         (width (max 1 (round (* (third rect) scale))))
         (height (max 1 (round (* (fourth rect) scale)))))
    (list (+ area-x (floor (- area-w width) 2))
          (+ area-y (- area-h height) (max 0 (floor (* area-h 0.15))))
          width height)))

(defun animate-window-minimize (compositor window frame frame-rect hiding-p)
  "Animate WINDOW between FRAME-RECT and its minimized place.

HIDING-P true plays the minimize timeline (window shrinks and fades toward the bottom
centre of its region); NIL plays it back on a restore.  The frame's chrome goes with
the window on a minimize and is redrawn by the layout on a restore."
  (when window
    (multiple-value-bind (active duration curve)
        (event-animation-timing compositor :windows-minimize)
      (when active
        (let* ((node (cf:surface-scene-node window))
               (effect (event-effect compositor :windows-minimize))
               (target (minimized-target-rect compositor window frame frame-rect)))
          (when node
            (cancel-animation compositor (list :minimize window))
            (let ((states (capture-node-states (list node))))
              (start-animation
               compositor
               :key (list :minimize window)
               :duration duration
               :curve curve
               :update (lambda (progress)
                         (let ((rect (if hiding-p
                                         (lerp-rect frame-rect target progress)
                                         (lerp-rect target frame-rect progress)))
                               (alpha (if hiding-p (- 1d0 progress) progress)))
                           (apply-states-transform states frame-rect rect)
                           (set-states-opacity states alpha)
                           (set-states-effect states effect (- 1d0 progress))))
               :finish (lambda ()
                         (restore-node-states states)
                         (when hiding-p
                           (setf (scene:node-visible-p node) nil)))))))))))

;;; ---------------------------------------------------------------------------
;;; Closing windows
;;; ---------------------------------------------------------------------------

(defun maybe-animate-window-out (compositor surface)
  "Keep a closing window on screen for its :WINDOWS-OUT transition, if configured.

Called before the framework removes SURFACE's node.  The client node and its frame's
chrome are taken over here, animated out, and removed when the transition finishes;
the framework's own removal is prevented by clearing the surface's node slot.  A
window in a tabbed frame whose other tabs remain is left to disappear immediately,
because the frame's chrome stays with the tabs."
  (when (and surface
             (cf:surface-scene-node surface)
             (let ((frame (window-frame surface compositor)))
               (and frame
                    (= 1 (frame-client-count frame))
                    (eq (frame-shown-client frame) surface))))
    (multiple-value-bind (active duration curve)
        (event-animation-timing compositor :windows-out)
      (when active
        (let* ((frame (window-frame surface compositor))
               (style (event-style compositor :windows-out))
               (effect (event-effect compositor :windows-out))
               (rect (frame-visual-rect frame compositor))
               (node (cf:surface-scene-node surface))
               (deco (frame-decoration-nodes frame))
               (nodes (remove-duplicates
                       (append (list node)
                               (frame-decoration-node-list frame))
                       :test #'eq)))
          (when (and rect nodes (not (and (eq style :none) (null effect)))
                     (scene:node-visible-p node))
            (cancel-animation compositor (list :window-out surface))
            ;; Take the nodes out of the framework's and the frame's hands: the
            ;; animation owns them until its FINISH removes them.
            (setf (cf:surface-scene-node surface) nil)
            (when deco
              (setf (frame-decoration-nodes frame) nil))
            (let* ((states (capture-node-states nodes))
                   (scale (if (eq style :zoom) 0.8d0 (event-scale compositor :windows-out))))
              (start-animation
               compositor
               :key (list :window-out surface)
               :duration duration
               :curve curve
               :update (lambda (progress)
                         (multiple-value-bind (current alpha)
                             (window-style-frame style rect (- 1d0 progress) t scale
                                                 :slide-distance +window-slide-distance+)
                           (apply-states-transform states rect current)
                           (set-states-opacity states alpha))
                         (set-states-effect states effect (- 1d0 progress)))
               :finish (lambda ()
                         (dolist (owned states)
                           (destructuring-bind (owned-node x y scale-x scale-y opacity
                                                old-effect old-progress)
                               owned
                             (declare (ignore x y scale-x scale-y opacity
                                              old-effect old-progress))
                             (scene:scene-remove-node owned-node)))
                         (restore-node-states states))))))))))

(defmethod cf:on-surface-pruned ((compositor coppice-compositor) surface)
  "A surface is about to leave the scene: give it its closing transition first."
  (maybe-animate-window-out compositor surface)
  (detach-dialog-shade compositor surface))

;;; ---------------------------------------------------------------------------
;;; Drag physics: an elastic lattice pinned under the pointer
;;; ---------------------------------------------------------------------------

(defparameter +physics-columns+ 5
  "Lattice points across a dragged window for the elastic-sheet simulation.")

(defparameter +physics-rows+ 4
  "Lattice points down a dragged window.")

(defstruct (physics-point (:constructor make-physics-point))
  "One lattice point: its displacement from rest and its velocity, in layout pixels."
  (dx 0d0 :type double-float)
  (dy 0d0 :type double-float)
  (vx 0d0 :type double-float)
  (vy 0d0 :type double-float))

(defstruct (physics-state
            (:constructor make-physics-state (&key compositor frame group region
                                                   target-rect columns rows points
                                                   snapshot-node shadow-node
                                                   shadow-original-mesh
                                                   chrome-original-meshes
                                                   client-node insets
                                                   pin-index last-time last-pointer-x
                                                   last-pointer-y pointer-x pointer-y
                                                   released-p original-visible
                                                   stiffness damping coupling
                                                   pointer-response max-displacement
                                                   settle-after-pause)))
  "The lattice, warped snapshot, shadow and chrome of one physics drag."
  compositor frame group region target-rect columns rows points snapshot-node shadow-node
  shadow-original-mesh chrome-original-meshes client-node insets pin-index last-time
  last-pointer-x last-pointer-y pointer-x pointer-y released-p original-visible
  stiffness damping coupling pointer-response max-displacement settle-after-pause)

(defun grid-rest-point (state column row)
  "The rest position of lattice point (COLUMN, ROW) in output layout coordinates."
  (destructuring-bind (tx ty tw th) (physics-state-target-rect state)
    (destructuring-bind (left top right bottom) (physics-state-insets state)
      (declare (ignore right bottom))
      (let* ((content-x (+ tx left))
             (content-y (+ ty top))
             (content-w (max 1 (- tw left (nth 2 (physics-state-insets state)))))
             (content-h (max 1 (- th top (nth 3 (physics-state-insets state)))))
             (cols (physics-state-columns state))
             (rows (physics-state-rows state)))
        (values (+ content-x (if (> cols 1) (/ (* content-w column) (1- cols)) 0))
                (+ content-y (if (> rows 1) (/ (* content-h row) (1- rows)) 0)))))))

(defun current-shadow-offset-x (state)
  "X offset of STATE's frame shadow from the frame origin, in layout pixels."
  (let* ((frame (physics-state-frame state))
         (deco (and frame (frame-decoration-nodes frame))))
    (if deco
        (decoration-shadow-x (or (frame-decoration-nodes-decoration deco)
                                 +plain-decoration+))
        0)))

(defun current-shadow-offset-y (state)
  "Y offset of STATE's frame shadow from the frame origin, in layout pixels."
  (let* ((frame (physics-state-frame state))
         (deco (and frame (frame-decoration-nodes frame))))
    (if deco
        (decoration-shadow-y (or (frame-decoration-nodes-decoration deco)
                                 +plain-decoration+))
        0)))

(defun physics-content-rect (state)
  "Return the content rectangle of STATE as five values: X, Y, WIDTH, HEIGHT, TARGET-RECT.

X and Y are the content origin, WIDTH and HEIGHT its size, and TARGET-RECT the
frame rectangle the drag is currently at."
  (destructuring-bind (fx fy fw fh) (physics-state-target-rect state)
    (destructuring-bind (left top right bottom) (physics-state-insets state)
      (declare (ignore right bottom))
      (values (+ fx left) (+ fy top)
              (max 1 (- fw left (nth 2 (physics-state-insets state))))
              (max 1 (- fh top (nth 3 (physics-state-insets state))))
              (list fx fy fw fh)))))

(defun physics-displacement-at (state content-x content-y)
  "Bilinear displacement of the lattice at content-local point (CONTENT-X, CONTENT-Y).

Points outside the content are clamped to its edge, so a shadow's blur margin
follows the nearest edge point instead of falling off the sheet."
  (multiple-value-bind (cx cy cw ch) (physics-content-rect state)
    (declare (ignore cx cy))
    (let* ((cols (physics-state-columns state))
           (rows (physics-state-rows state))
           (u (max 0d0 (min (float (1- cols) 1d0)
                            (* (/ (float content-x 1d0) (max 1 cw))
                               (1- cols)))))
           (v (max 0d0 (min (float (1- rows) 1d0)
                            (* (/ (float content-y 1d0) (max 1 ch))
                               (1- rows)))))
           (c0 (min (1- cols) (floor u)))
           (c1 (min (1- cols) (1+ c0)))
           (r0 (min (1- rows) (floor v)))
           (r1 (min (1- rows) (1+ r0)))
           (fu (- u c0))
           (fv (- v r0)))
      (flet ((point (c r)
               (aref (physics-state-points state)
                     (physics-point-index state c r))))
        (let ((p00 (point c0 r0)) (p10 (point c1 r0))
              (p01 (point c0 r1)) (p11 (point c1 r1)))
          (values
           (+ (* (- 1d0 fu) (- 1d0 fv) (physics-point-dx p00))
              (* fu (- 1d0 fv) (physics-point-dx p10))
              (* (- 1d0 fu) fv (physics-point-dx p01))
              (* fu fv (physics-point-dx p11)))
           (+ (* (- 1d0 fu) (- 1d0 fv) (physics-point-dy p00))
              (* fu (- 1d0 fv) (physics-point-dy p10))
              (* (- 1d0 fu) fv (physics-point-dy p01))
              (* fu fv (physics-point-dy p11)))))))))

(defun physics-update-chrome-meshes (state content-x content-y)
  "Bend STATE's frame chrome with the same lattice field as its client and shadow.

Every decoration node gets a mesh over its own local rest rectangle, with
displacement sampled at the node's position relative to the content rectangle
(clamped outside it by PHYSICS-DISPLACEMENT-AT).  Background, border, title,
tabs, highlight and shade therefore travel with the client's edges instead of
staying a rigid box around a deforming picture (D256)."
  (let ((cols (physics-state-columns state))
        (rows (physics-state-rows state)))
    (dolist (entry (physics-state-chrome-original-meshes state))
      (let* ((node (car entry))
             (width (scene:node-width node))
             (height (scene:node-height node)))
        (if (and (plusp width) (plusp height))
            (let ((points (make-array (* cols rows) :initial-element nil))
                  (node-x (scene:node-x node))
                  (node-y (scene:node-y node)))
              (loop for row below rows
                    for v = (/ (float row 1d0) (max 1 (1- rows)))
                    do (loop for col below cols
                             for u = (/ (float col 1d0) (max 1 (1- cols)))
                             for index = (+ (* row cols) col)
                             for rest-x = (* u width)
                             for rest-y = (* v height)
                             do (multiple-value-bind (dx dy)
                                    (physics-displacement-at
                                     state
                                     (- (+ node-x rest-x) content-x)
                                     (- (+ node-y rest-y) content-y))
                                  (setf (aref points index)
                                        (list (+ rest-x dx) (+ rest-y dy) u v)))))
              (setf (scene:node-mesh node) (scene:make-mesh cols rows points)))
            (setf (scene:node-mesh node) nil))))))

(defun physics-update-mesh (state)
  "Place STATE's warped content snapshot, shadow and frame chrome from the lattice.

The snapshot is one mesh over the whole picture, so adjacent cells share their
lattice points and there is no tile seam.  The shadow and the frame's chrome use
the same lattice field, sampled bilinearly at each of their own grid points, so
the soft edge and the frame bend with the window instead of staying a rigid
rectangle behind and around it."
  (multiple-value-bind (content-x content-y content-w content-h)
      (physics-content-rect state)
    (let* ((scene (cf:compositor-scene (physics-state-compositor state)))
           (anchor (physics-state-client-node state))
           (cols (physics-state-columns state))
           (rows (physics-state-rows state))
           (snapshot (physics-state-snapshot-node state))
           (points (make-array (* cols rows) :initial-element nil)))
      (loop for row below rows
            for v = (/ (float row 1d0) (max 1 (1- rows)))
            do (loop for col below cols
                     for u = (/ (float col 1d0) (max 1 (1- cols)))
                     for index = (+ (* row cols) col)
                     for rest-x = (* u content-w)
                     for rest-y = (* v content-h)
                     for d = (aref (physics-state-points state) index)
                     do (setf (aref points index)
                              (list (+ rest-x (physics-point-dx d))
                                    (+ rest-y (physics-point-dy d))
                                    u v))))
      (when snapshot
        ;; Every drag motion runs a layout pass, which re-places the frame's
        ;; decoration block directly below its client anchor; put the snapshot at
        ;; that same anchor again so the opaque background and title stay beneath
        ;; it instead of covering the dragged picture (D255).
        (if (and scene anchor)
            (scene:scene-place-node-below scene snapshot :below anchor
                                          :x content-x :y content-y)
            (scene:set-node-position snapshot content-x content-y))
        (setf (scene:node-mesh snapshot)
              (scene:make-mesh cols rows points)))
      (let ((shadow (physics-state-shadow-node state)))
        (when shadow
          (destructuring-bind (fx fy fw fh) (physics-state-target-rect state)
            (destructuring-bind (left top right bottom) (physics-state-insets state)
              (declare (ignore right bottom))
              (let* ((blur (max 0 (scene:shadow-node-blur shadow)))
                     ;; Current shadow node geometry is the frame's shape; the
                     ;; mesh's local coordinates start at the footprint corner.
                     (shadow-mesh-points
                       (make-array (* cols rows) :initial-element nil)))
                (loop for row below rows
                      for v = (/ (float row 1d0) (max 1 (1- rows)))
                      do (loop for col below cols
                               for u = (/ (float col 1d0) (max 1 (1- cols)))
                               for index = (+ (* row cols) col)
                               for rest-x = (- (* u (+ fw (* 2 blur))) blur)
                               for rest-y = (- (* v (+ fh (* 2 blur))) blur)
                               do (multiple-value-bind (dx dy)
                                      (physics-displacement-at
                                       state
                                       (- (+ (current-shadow-offset-x state) rest-x) left)
                                       (- (+ (current-shadow-offset-y state) rest-y) top))
                                    (setf (aref shadow-mesh-points index)
                                          (list (+ rest-x dx) (+ rest-y dy) u v))))
                (setf (scene:node-mesh shadow)
                      (scene:make-mesh cols rows shadow-mesh-points))))))))
      (physics-update-chrome-meshes state content-x content-y))))

(defun drag-physics-state (compositor frame group region rect x y)
  "Build an elastic-sheet state for FRAME, or NIL when physics is off or no picture.

RECT is the frame's rectangle at the press and X, Y the pointer in layout coordinates."
  (let ((event (animation-event-settings compositor :windows-drag)))
    (when (and (event-animation-enabled-p compositor :windows-drag)
               (animation-event-physics event))
      (let* ((client (frame-shown-client frame))
             (node (and client (cf:surface-scene-node client)))
             (decoration (frame-drawing-decoration frame))
             (scale (scene:scene-scale (cf:compositor-scene compositor))))
        (when (and client node (scene:node-visible-p node))
          (cancel-animation compositor (list :drag-physics frame))
          (destructuring-bind (fx fy fw fh) rect
            (multiple-value-bind (cx cy cw ch)
                (frame-content-rect decoration fx fy fw fh)
              (multiple-value-bind (octets pixel-width pixel-height)
                  (cf:snapshot-window client cw ch :scale scale
                                                       :renderer (cf:compositor-renderer compositor))
                (when (and octets (plusp pixel-width) (plusp pixel-height))
                  (let* ((columns +physics-columns+)
                         (rows +physics-rows+)
                         (points (make-array (* columns rows) :initial-element nil))
                         (deco (frame-decoration-nodes frame))
                         (shadow (and deco (frame-decoration-nodes-shadow deco)))
                         (chrome-nodes (remove-if
                                        (lambda (node)
                                          (or (null node) (eq node shadow)))
                                        (frame-decoration-node-list frame)))
                         (snapshot (scene:make-snapshot-node octets pixel-width
                                                             pixel-height cw ch)))
                    (dotimes (i (* columns rows))
                      (setf (aref points i) (make-physics-point)))
                    (setf (scene:node-hit-test-p snapshot) nil)
                    (let* ((state (make-physics-state
                                   :compositor compositor
                                   :frame frame :group group :region region
                                   :target-rect rect
                                   :columns columns :rows rows
                                   :points points
                                   :snapshot-node snapshot
                                   :shadow-node shadow
                                   :shadow-original-mesh (and shadow (scene:node-mesh shadow))
                                   :chrome-original-meshes
                                   (mapcar (lambda (chrome-node)
                                             (cons chrome-node
                                                   (scene:node-mesh chrome-node)))
                                           chrome-nodes)
                                   :client-node node
                                   :insets (multiple-value-list
                                            (frame-content-insets decoration))
                                   :last-time 0d0
                                   :last-pointer-x x :last-pointer-y y
                                   :pointer-x x :pointer-y y
                                   :released-p nil
                                   :original-visible (scene:node-visible-p node)
                                   :stiffness (animation-event-stiffness event)
                                   :damping (animation-event-damping event)
                                   :coupling (animation-event-coupling event)
                                   :pointer-response (animation-event-pointer-response event)
                                   :max-displacement (animation-event-max-displacement-px event)
                                   :settle-after-pause (animation-event-settle-after-pause-s
                                                        event))))
                      (let* ((content-x cx) (content-y cy)
                             (col (max 0 (min (1- columns)
                                              (round (* (/ (- x content-x) (max 1 cw))
                                                        (1- columns))))))
                             (row (max 0 (min (1- rows)
                                              (round (* (/ (- y content-y) (max 1 ch))
                                                        (1- rows)))))))
                        (setf (physics-state-pin-index state) (+ (* row columns) col)))
                      (physics-update-mesh state)
                      (setf (scene:node-visible-p node) nil)
                      (start-animation
                       compositor
                       :key (list :drag-physics frame)
                       :step (lambda (elapsed) (physics-step state elapsed))
                       :finish (lambda () (physics-cleanup state)))
                      state)))))))))))

(defun physics-point-index (state column row)
  (+ (* row (physics-state-columns state)) column))

(defun physics-neighbour-average (state column row)
  "Average displacement of the neighbours of (COLUMN, ROW), as two values."
  (let ((cols (physics-state-columns state))
        (rows (physics-state-rows state))
        (sum-x 0d0) (sum-y 0d0) (count 0))
    (flet ((add (c r)
             (when (and (<= 0 c (1- cols)) (<= 0 r (1- rows)))
               (let ((point (aref (physics-state-points state)
                                  (physics-point-index state c r))))
                 (incf sum-x (physics-point-dx point))
                 (incf sum-y (physics-point-dy point))
                 (incf count)))))
      (add (1- column) row)
      (add (1+ column) row)
      (add column (1- row))
      (add column (1+ row)))
    (if (plusp count)
        (values (/ sum-x count) (/ sum-y count))
        (values 0d0 0d0))))

(defun physics-integrate (state dt)
  "Integrate the lattice of STATE forward by DT seconds."
  (let* ((cols (physics-state-columns state))
         (rows (physics-state-rows state))
         (points (physics-state-points state))
         (pin (physics-state-pin-index state))
         (stiffness (physics-state-stiffness state))
         (damping (physics-state-damping state))
         (coupling (physics-state-coupling state))
         (max-displacement (physics-state-max-displacement state)))
    (dotimes (row rows)
      (dotimes (col cols)
        (let* ((index (physics-point-index state col row))
               (point (aref points index)))
          (if (= index pin)
              (setf (physics-point-dx point) 0d0
                    (physics-point-dy point) 0d0
                    (physics-point-vx point) 0d0
                    (physics-point-vy point) 0d0)
              (multiple-value-bind (neighbour-x neighbour-y)
                  (physics-neighbour-average state col row)
                (let* ((dx (physics-point-dx point))
                       (dy (physics-point-dy point))
                       (vx (physics-point-vx point))
                       (vy (physics-point-vy point))
                       (ax (- (+ (* stiffness dx)
                                 (* coupling (- dx neighbour-x)))))
                       (ay (- (+ (* stiffness dy)
                                 (* coupling (- dy neighbour-y)))))
                       (new-vx (+ vx (* ax dt)))
                       (new-vy (+ vy (* ay dt)))
                       (new-dx (+ dx (* new-vx dt)))
                       (new-dy (+ dy (* new-vy dt)))
                       (magnitude (sqrt (+ (* new-dx new-dx)
                                           (* new-dy new-dy)))))
                  (when (> magnitude max-displacement)
                    (let ((scale (/ max-displacement magnitude)))
                      (setf new-dx (* new-dx scale)
                            new-dy (* new-dy scale))))
                  (let ((decay (max 0d0 (- 1d0 (* damping dt)))))
                    (setf (physics-point-vx point)
                          (max -5000d0 (min 5000d0 (* new-vx decay)))
                          (physics-point-vy point)
                          (max -5000d0 (min 5000d0 (* new-vy decay)))))
                  (setf (physics-point-dx point) new-dx
                        (physics-point-dy point) new-dy)))))))
    (let ((pin-point (aref points pin)))
      (setf (physics-point-dx pin-point) 0d0
            (physics-point-dy pin-point) 0d0
            (physics-point-vx pin-point) 0d0
            (physics-point-vy pin-point) 0d0))))

(defun physics-max-motion (state)
  "The largest displacement magnitude and speed in STATE, as two values."
  (let ((max-displacement 0d0)
        (max-speed 0d0))
    (loop for point across (physics-state-points state)
          do (setf max-displacement
                   (max max-displacement
                        (sqrt (+ (expt (physics-point-dx point) 2)
                                 (expt (physics-point-dy point) 2))))
                   max-speed
                   (max max-speed
                        (sqrt (+ (expt (physics-point-vx point) 2)
                                 (expt (physics-point-vy point) 2))))))
    (values max-displacement max-speed)))

(defun physics-step (state elapsed)
  "Advance STATE's lattice to ELAPSED seconds; returns true when it has settled."
  (let* ((dt (- elapsed (physics-state-last-time state)))
         (client-node (physics-state-client-node state)))
    (when client-node (setf (scene:node-visible-p client-node) nil))
    (setf (physics-state-last-time state) elapsed)
    (cond
      ((<= dt 0d0) nil)
      ((> dt (physics-state-settle-after-pause state))
       ;; A rendering pause longer than the configured threshold snaps the sheet
       ;; back to rest rather than resuming an old oscillation.
       (loop for point across (physics-state-points state)
             do (setf (physics-point-dx point) 0d0
                      (physics-point-dy point) 0d0
                      (physics-point-vx point) 0d0
                      (physics-point-vy point) 0d0))
       (physics-update-mesh state)
       (and (physics-state-released-p state) t))
      (t
       ;; Sub-step so a still frame at sixty hertz is stable at the default
       ;; stiffness and coupling, and at the top of their ranges too.
       (let* ((substeps (max 1 (ceiling dt (/ 1d0 240d0))))
              (sub-dt (/ dt substeps)))
         (dotimes (i substeps)
           (declare (ignore i))
           (physics-integrate state sub-dt)))
       (physics-update-mesh state)
       (when (physics-state-released-p state)
         (multiple-value-bind (displacement speed) (physics-max-motion state)
           (and (< displacement 0.15d0) (< speed 0.5d0))))))))

(defun physics-pointer-move (state x y rect)
  "Tell STATE the pointer moved to (X, Y) and the frame now occupies RECT.

The pointer's movement loads the sheet: lattice points receive an impulse opposite to
the motion, weighted so the pinned point stays put and the far corners trail most."
  (let* ((dx (- x (physics-state-last-pointer-x state)))
         (dy (- y (physics-state-last-pointer-y state)))
         (response (physics-state-pointer-response state))
         (client-node (physics-state-client-node state)))
    (setf (physics-state-pointer-x state) x
          (physics-state-pointer-y state) y
          (physics-state-last-pointer-x state) x
          (physics-state-last-pointer-y state) y
          (physics-state-target-rect state) rect)
    (when client-node (setf (scene:node-visible-p client-node) nil))
    (physics-update-mesh state)
    (unless (and (zerop dx) (zerop dy))
      (let* ((cols (physics-state-columns state))
             (rows (physics-state-rows state))
             (pin (physics-state-pin-index state))
             (pin-col (mod (physics-state-pin-index state) cols))
             (pin-row (floor (physics-state-pin-index state) cols))
             (max-distance 0d0))
        (dotimes (r rows)
          (dotimes (c cols)
            (setf max-distance
                  (max max-distance (+ (abs (- c pin-col)) (abs (- r pin-row)))))))
        (loop for row below rows
              do (loop for col below cols
                       for index = (physics-point-index state col row)
                       for point = (aref (physics-state-points state) index)
                       do (unless (= index pin)
                            (let* ((distance (+ (abs (- col pin-col))
                                                (abs (- row pin-row))))
                                   (weight (if (plusp max-distance)
                                               (/ distance max-distance)
                                               1d0)))
                              (incf (physics-point-vx point) (* -1d0 dx response weight))
                              (incf (physics-point-vy point) (* -1d0 dy response weight))))))))))

(defun physics-release (state)
  "Mark STATE as no longer held by the pointer, so it settles to rest."
  (when state
    (setf (physics-state-released-p state) t)))

(defun physics-cleanup (state)
  "Remove STATE's warped snapshot, restore the shadow and chrome, and show the live client again."
  (when state
    (let ((compositor (physics-state-compositor state))
          (node (physics-state-client-node state))
          (snapshot (physics-state-snapshot-node state))
          (shadow (physics-state-shadow-node state)))
      (dolist (entry (physics-state-chrome-original-meshes state))
        (setf (scene:node-mesh (car entry)) (cdr entry)))
      (when snapshot
        (scene:scene-remove-node snapshot)
        (setf (physics-state-snapshot-node state) nil))
      (when shadow
        (setf (scene:node-mesh shadow) (physics-state-shadow-original-mesh state)))
      (when node
        (setf (scene:node-visible-p node) (physics-state-original-visible state)
              (scene:node-scale-x node) 1d0
              (scene:node-scale-y node) 1d0))
      (when compositor
        ;; Drop the animation record if FINISH was called from outside the clock.
        (setf (compositor-animations compositor)
              (remove-if (lambda (animation)
                           (equal (animation-key animation)
                                  (list :drag-physics (physics-state-frame state))))
                         (compositor-animations compositor)))))))
