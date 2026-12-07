;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Multi-output tests: one scene, several targets.
;;;;
;;;; The compositor keeps one tree in a shared layout space, and each output draws the
;;;; part of it inside its own rectangle at its own scale.  These tests cover the seam
;;;; that makes that true: the translated and clipped draw list, the per-output damage,
;;;; the per-output exclusive zones and usable area, and where a window on a second
;;;; output ends up.  Pixels are read from each output's own target, which is what makes
;;;; "it is on that output" a claim about a picture and not a bookkeeping note.

(in-package #:cl-user)

(defpackage #:wayland.test.multi-output
  (:use #:cl #:rove)
  (:import-from #:wayland.protocol #:resolve-interface)
  (:local-nicknames (#:scene #:cf.scene)
                    (#:render #:cf.render)
                    (#:srv #:wayland.server))
  (:documentation
   "Tests for several outputs sharing one scene: draw lists, damage, zones, placement."))

(in-package #:wayland.test.multi-output)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;;
;;; Every test builds its own compositor and its own fake objects, because the
;;; bookkeeping the tests read -- the surface list, the scene, the per-output resource
;;; table -- hangs off the compositor.  No real client is involved: the fakes carry ids,
;;; committed states and buffers, which is all the output-side code inspects.
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)
(defvar *fake-id* 900)

(defun next-id () (incf *fake-id*))

(defun make-test-directory ()
  (let ((path (format nil "/tmp/cl-wayland-multi-output-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (wayland.ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-outputs ((compositor &key (width 32) (height 16)) &body body)
  "Run BODY against a headless compositor of WIDTH by HEIGHT on a private socket.

COMPOSITOR is bound to the compositor inside BODY.  The server logs at the warning level,
which keeps the transcript to the test's own assertions.  The runtime directory is removed
when BODY finishes, whether it returns or unwinds.  Returns the value of BODY."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width ,width :height ,height
                                :display-name "multi-output-test-0"
                                :runtime-dir ,directory)))
              ;; The pointer arrow would be the first pixel several tests read, so it is
              ;; switched off before the body runs.
              (setf (cf:compositor-cursor-visible-p ,compositor) nil)
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun second-output (compositor &key (x 32) (y 0) (width 20) (height 10) (scale 1))
  "Add a second output to COMPOSITOR and return it.

X and Y are its layout origin, WIDTH and HEIGHT its size in logical pixels, and SCALE its
integer scale factor.  The defaults put a 20x10 output at (32, 0), small enough that every
pixel of its target is easy to account for."
  (cf:make-headless-output compositor
                           :name "SECOND-1"
                           :x x :y y :width width :height height :scale scale))

(defun fake-client (compositor)
  (make-instance 'srv:client :id (next-id)
                             :display (cf:compositor-display compositor)
                             :fd -1))

(defun fake-surface (compositor &key (width 8) (height 8) (mapped t) client interface)
  "A cf-surface with a buffer of WIDTH by HEIGHT, owned by COMPOSITOR, mapped by default.

CLIENT and INTERFACE are passed through for a test that needs a particular client or a
named wl_interface.  A mapped surface joins COMPOSITOR's surface list; an unmapped one is
left out of it.  Returns the surface."
  (let* ((client (or client (fake-client compositor)))
         (surface (make-instance 'cf:cf-surface :client client :id (next-id)
                                                :interface interface :version 1)))
    (setf (srv:surface-owner surface)
          (make-instance 'cf:cf-compositor :client client :id (next-id)
                                           :interface nil :version 1
                                           :headless compositor)
          (srv:surface-current-buffer surface)
          (make-instance 'srv:shm-buffer
                         :pool nil :offset 0 :width width :height height
                         :stride (* 4 width) :format 0)
          (srv:surface-mapped-p surface) mapped
          (srv:surface-committed-p surface) t)
    (when mapped
      (setf (cf:compositor-surfaces compositor)
            (append (cf:compositor-surfaces compositor) (list surface))))
    surface))

(defun add-node (compositor surface x y)
  "Put SURFACE's buffer in COMPOSITOR's shared scene at layout (X, Y), and return the node.

The node is also stored on the surface, so a move through the node is the move that
surface-reaches-output-p sees."
  (let ((node (scene:scene-add-node (cf:compositor-scene compositor)
                                    (scene:make-buffer-node surface)
                                    :x x :y y)))
    (setf (cf:surface-scene-node surface) node)
    node))

(defun rect-node (compositor x y width height &key (colour #xFF20C040))
  "Put a WIDTH by HEIGHT rectangle of COLOUR in the shared scene at layout (X, Y).

No client's buffer is involved, so a rectangle gives a known pixel without a surface
record.  Returns the node."
  (scene:scene-add-node (cf:compositor-scene compositor)
                        (scene:make-rect-node width height colour)
                        :x x :y y))

(defun root-children (compositor)
  (scene:node-children (scene:scene-root (cf:compositor-scene compositor))))

(defun fake-layer-surface (compositor &key (layer :top) (anchor 13)
                                        (width 0) (height 0) (zone 0)
                                        (margins '(0 0 0 0))
                                        (interactivity :none))
  "A layer surface with a committed state and a mapped node, added to COMPOSITOR.

LAYER is the layer, ANCHOR the anchor bitmask, WIDTH and HEIGHT the committed size, ZONE
the exclusive zone, MARGINS the top, right, bottom and left margins, and INTERACTIVITY the
keyboard-interactivity mode.

The output it is on is the one the surface record says, so a zone lands on one output."
  (let* ((client (fake-client compositor))
         (surface (fake-surface compositor :mapped nil :client client))
         (layer-surface (make-instance 'srv:zwlr-layer-surface-v1
                                       :client client :id (next-id)
                                       :interface nil :version 4))
         (state (srv:make-layer-surface-state)))
    (setf (srv:layer-surface-state-layer state) layer
          (srv:layer-surface-state-width state) width
          (srv:layer-surface-state-height state) height
          (srv:layer-surface-state-anchor state) anchor
          (srv:layer-surface-state-exclusive-zone state) zone
          (srv:layer-surface-state-margin-top state) (first margins)
          (srv:layer-surface-state-margin-right state) (second margins)
          (srv:layer-surface-state-margin-bottom state) (third margins)
          (srv:layer-surface-state-margin-left state) (fourth margins)
          (srv:layer-surface-state-keyboard-interactivity state) interactivity)
    (setf (cf:compositor-surfaces compositor)
          (append (cf:compositor-surfaces compositor) (list surface)))
    (setf (srv:zwlr-layer-surface-v1-state layer-surface) state
          (srv:zwlr-layer-surface-v1-pending layer-surface) state
          (srv:surface-shell-surface surface) layer-surface
          (srv:zwlr-layer-surface-v1-surface layer-surface) surface
          (srv:zwlr-layer-surface-v1-mapped-p layer-surface) t)
    (setf (srv:surface-mapped-p surface) t)
    (add-node compositor surface 0 0)
    layer-surface))

(defun target-pixel (output x y)
  "The pixel at device (X, Y) of OUTPUT's own target.

X and Y index the target, so they are layout coordinates less OUTPUT's origin and then
multiplied by its scale.  Returns the premultiplied 0xAARRGGBB pixel the target holds
there."
  (render:target-pixel (cf:output-target output) x y))

;;; ---------------------------------------------------------------------------
;;; The draw list: one scene, one output's view of it
;;;
;;; The scene is in layout coordinates, while a draw item is in its own target's device
;;; coordinates, translated by the output's origin and clipped to its rectangle.  The
;;; translation and the clip live in one place, so these tests fix that place rather than
;;; the renderer.
;;; ---------------------------------------------------------------------------

(deftest an-output-s-draw-list-is-translated-and-clipped
  (with-outputs (compositor)
    (second-output compositor)
    (let* ((scene (cf:compositor-scene compositor))
           (near (rect-node compositor 4 4 4 4 :colour #xFF102030))
           (far (rect-node compositor 34 4 4 4 :colour #xFF405060))
           (items (scene:scene-draw-list scene :origin-x 32 :clip '(0 0 20 10))))
      (ok (= 1 (length items)) "only the item on this output is in its list")
      (ok (eq far (scene:draw-item-node (first items))))
      (ok (= 2 (scene:draw-item-x (first items)))
          "the second output's origin is its own zero")
      (ok (= 4 (scene:draw-item-y (first items)))
          "and its vertical position is unchanged")
      (ok (find near (scene:scene-draw-list scene :origin-x 0 :clip '(0 0 32 16))
                :key #'scene:draw-item-node)
          "the first output's list has the item that is on it"))))

(deftest an-output-draws-only-its-own-part-of-the-scene
  (with-outputs (compositor)
    (let ((second (second-output compositor))
          (primary (cf:compositor-primary-output compositor)))
      (rect-node compositor 4 4 4 4 :colour #xFF102030)
      (rect-node compositor 34 4 4 4 :colour #xFF405060)
      (cf:render-frame compositor)
      (ok (= #xFF102030 (target-pixel primary 5 5))
          "the first output draws the item that is on it")
      (ok (= #xFF000000 (target-pixel primary 30 5))
          "and leaves the space beside it as the background")
      (ok (= #xFF405060 (target-pixel second 3 5))
          "the second output draws the item that is on it, at its own coordinates")
      (ok (= #xFF000000 (target-pixel second 0 0))
          "and nothing from the first output leaks into it"))))

(deftest an-output-with-a-scale-draws-at-its-own-scale
  (with-outputs (compositor)
    (let ((second (second-output compositor :scale 2)))
      (rect-node compositor 34 4 4 4 :colour #xFF405060)
      (cf:render-frame compositor)
      (ok (= 40 (render:target-width (cf:output-target second)))
          "a scale-2 20x10 output has a 40x20 target")
      ;; Layout (34, 4) less origin (32, 0) is (2, 4); twice that is (4, 8), so the item
      ;; covers device (4, 8) to (11, 15) and the pixel at (5, 9) is inside it.
      (ok (= #xFF405060 (target-pixel second 5 9))
          "the item is drawn twice as large, from the output's own origin")
      (ok (= #xFF000000 (target-pixel second 0 0))
          "and not at the output's top-left corner"))))

(deftest a-frame-on-one-output-is-that-output-s-damage
  (with-outputs (compositor)
    (let ((second (second-output compositor)))
      (rect-node compositor 4 4 4 4 :colour #xFF102030)
      (let ((moving (rect-node compositor 34 4 4 4 :colour #xFF405060)))
        (cf:render-frame compositor)
        (let ((primary-before (cf:frame-octets compositor))
              (second-before (render:target-octets-copy (cf:output-target second))))
          ;; Move the item on the second output; nothing on the first output changed.
          (scene:set-node-position moving 36 4)
          (cf:render-frame compositor)
          (ok (equalp primary-before (cf:frame-octets compositor))
              "the first output repainted nothing")
          (ok (not (equalp second-before
                           (render:target-octets-copy (cf:output-target second))))
              "the second output repainted what moved"))))))

;;; ---------------------------------------------------------------------------
;;; Outputs and what belongs to one
;;;
;;; The model decides which output a surface's pixels are on and which outputs it reaches;
;;; clients learn the same fact through wl_surface.enter and leave.  These tests read both
;;; sides, and the operations that rest on them: exclusive zones, fullscreen, placement
;;; under the pointer, and removal of an output.
;;; ---------------------------------------------------------------------------

(deftest a-surface-reaches-the-output-its-pixels-are-on
  (with-outputs (compositor)
    (let* ((second (second-output compositor))
           (surface (fake-surface compositor))
           (node (add-node compositor surface 34 2)))
      (ok (cf:surface-reaches-output-p surface second))
      (ok (not (cf:surface-reaches-output-p surface
                                            (cf:compositor-primary-output compositor))))
      (scene:set-node-position node 4 2)
      (ok (not (cf:surface-reaches-output-p surface second))
          "a surface that moved off the output no longer reaches it")
      (ok (cf:surface-reaches-output-p surface
                                       (cf:compositor-primary-output compositor))))))

(deftest a-surface-is-told-which-outputs-it-is-on
  (with-outputs (compositor)
    (let* ((second (second-output compositor))
           (surface (fake-surface compositor))
           (node (add-node compositor surface 34 2)))
      (ok (equal (list second) (cf:surface-outputs compositor surface))
          "the enter would name the output the pixels are on")
      (ok (equal (list (cf:compositor-primary-output compositor))
                 (progn
                   (scene:set-node-position node 4 2)
                   (cf:surface-outputs compositor surface)))
          "a surface that moved is on the other output now")
      ;; A client that bound no wl_output hears nothing, and nothing is recorded.
      (cf:enter-surface compositor surface)
      (ok (null (cf:surface-entered-outputs surface))
          "with no resource to name, no enter is recorded"))))

;;; ---------------------------------------------------------------------------
;;; wl_surface.enter and leave
;;;
;;; A client learns that its pixels moved between outputs from these two events, so each
;;; needs a resource to name.  These tests record what a fake output resource would have
;;; received rather than writing to a socket; the event still goes through the protocol's
;;; generic function, which is what catches a package that forgot to import it.
;;; ---------------------------------------------------------------------------

;; The recorder the methods below push onto; a test binds it to a fresh list.
(defvar *output-events* nil)

;; A resource that records instead of sending, so an event can be observed with no
;; socket behind the client.
(defclass recorded-output-resource (srv:resource) ())

(defmethod wayland:wl-surface.enter ((surface cf:cf-surface)
                                     (resource recorded-output-resource))
  (declare (ignore resource))
  (push :enter *output-events*)
  surface)

(defmethod wayland:wl-surface.leave ((surface cf:cf-surface)
                                     (resource recorded-output-resource))
  (declare (ignore resource))
  (push :leave *output-events*)
  surface)

(deftest a-surface-that-moves-to-another-output-hears-enter-and-leave
  (with-outputs (compositor)
    (let* ((primary (cf:compositor-primary-output compositor))
           (second (second-output compositor))
           (client (fake-client compositor))
           (surface (fake-surface compositor :client client))
           (node (add-node compositor surface 34 1))
           (*output-events* nil))
      (flet ((bind (output)
               (setf (gethash client (cf:output-resources output))
                     (make-instance 'recorded-output-resource
                                    :client client :id (next-id)
                                    :interface nil :version 1))))
        (bind primary)
        (bind second))
      (setf (cf:surface-output surface) second)
      (cf:enter-surface compositor surface)
      (ok (equal '(:enter) *output-events*)
          "a surface on the second output is told it entered it")
      (cf:enter-surface compositor surface)
      (ok (equal '(:enter) *output-events*)
          "and is not told again while it stays")
      (setf *output-events* nil
            (cf:surface-output surface) primary)
      (scene:set-node-position node 4 1)
      (cf:enter-surface compositor surface)
      (ok (member :enter *output-events*)
          "moving to the primary output enters it")
      (ok (member :leave *output-events*)
          "and leaves the second, so the client knows the pixels moved")
      (ok (equal (list primary) (cf:surface-entered-outputs surface))
          "with the primary the only output it is recorded on"))))

(deftest an-exclusive-zone-is-one-output-s
  (with-outputs (compositor)
    (let ((second (second-output compositor)))
      (fake-layer-surface compositor :layer :top :anchor 13
                          :width 0 :height 4 :zone 4)
      (multiple-value-bind (x y width height)
          (cf:layer-usable-area compositor
                                :output (cf:compositor-primary-output compositor))
        (ok (= 0 x))
        (ok (= 4 y) "the bar reserves its height on the output it is on")
        (ok (= 32 width))
        (ok (= 12 height)))
      (multiple-value-bind (x y width height)
          (cf:layer-usable-area compositor :output second)
        (ok (= 32 x) "the second output's area starts at its own origin")
        (ok (= 0 y) "and its top is untouched by a bar on the first output")
        (ok (= 20 width))
        (ok (= 10 height))))))

(deftest fullscreen-fills-the-output-it-names
  (with-outputs (compositor)
    (let* ((second (second-output compositor))
           (client (fake-client compositor))
           (surface (fake-surface compositor :client client
                                          :interface (resolve-interface "wl_surface")))
           (shell (make-instance 'srv:xdg-surface :client client :id (next-id)
                                                   :interface (resolve-interface "xdg_surface")
                                                   :version 1))
           (toplevel (make-instance 'srv:xdg-toplevel :client client :id (next-id)
                                                      :interface (resolve-interface "xdg_toplevel")
                                                      :version 1))
           (node (add-node compositor surface 34 2))
           (resource (make-instance 'cf:cf-output :client client :id (next-id)
                                                  :interface nil :version 4
                                                  :state second)))
      (setf (srv:xdg-surface-role shell) toplevel
            (srv:xdg-surface-role-name shell) :toplevel
            (srv:xdg-surface-surface shell) surface
            (srv:xdg-toplevel-shell-surface toplevel) shell
            (srv:surface-shell-surface surface) shell)
      (ok (srv:toplevel-fullscreen-requested surface toplevel resource))
      (multiple-value-bind (x y) (scene:node-position node)
        (ok (= 32 x) "the fullscreen window sits at the named output's origin")
        (ok (= 0 y)))
      (ok (= 20 (srv:xdg-toplevel-configure-width toplevel))
          "and is configured for that output's usable width")
      (ok (= 10 (srv:xdg-toplevel-configure-height toplevel)))
      (ok (srv:xdg-toplevel-fullscreen-p toplevel)))))

(deftest a-window-maps-on-the-output-under-the-pointer
  (with-outputs (compositor)
    (second-output compositor)
    (let ((surface (fake-surface compositor)))
      (cf:inject-pointer-motion compositor 40 5)
      (let ((node (cf:on-new-toplevel compositor surface)))
        (ok (eq (cf:surface-output surface)
                (second (cf:compositor-outputs compositor)))
            "the window belongs to the output the pointer is on")
        (ok (<= 32 (scene:node-x node) 51)
            "and is placed inside that output")))))

(deftest removing-an-output-moves-its-windows-to-the-primary
  (with-outputs (compositor)
    (let* ((second (second-output compositor))
           (surface (fake-surface compositor)))
      (add-node compositor surface 34 2)
      (setf (cf:surface-output surface) second)
      (cf:remove-output-global compositor (cf:output-global second))
      (ok (= 1 (length (cf:compositor-outputs compositor)))
          "the model keeps the primary output and drops the other")
      (ok (eq (cf:surface-output surface)
              (cf:compositor-primary-output compositor))
          "the window is on the output that is left"))))

;;; ---------------------------------------------------------------------------
;;; A backend's frame seam, per output
;;;
;;; A card with two connectors has two scanouts, two debts and two flips, so the seam
;;; belongs to the output rather than to the compositor.  These tests are the framework
;;; half of that: which seam a frame asks for, and the two hooks that are not about
;;; pixels -- the signal switch a blank uses, and a resize of one output at a time.
;;; ---------------------------------------------------------------------------

(deftest a-second-output-can-prepare-and-present-its-own-frame
  (with-outputs (compositor)
    (let* ((second (second-output compositor))
           (target (render:make-render-target (cf.backend.headless:compositor-renderer compositor)
                                                     20 10))
           (prepared 0)
           (presented '()))
      (rect-node compositor 34 4 4 4 :colour #xFF405060)
      (setf (cf.backend.headless:output-frame-preparer second)
            (lambda (compositor)
              (declare (ignore compositor))
              (incf prepared)
              (values target :full nil))
            (cf.backend.headless:output-frame-presenter second)
            (lambda (compositor frame-target damage)
              (declare (ignore compositor damage))
              (push frame-target presented)))
      (cf:render-frame compositor)
      (ok (= 1 prepared) "the second output asked its own preparer")
      (ok (eq target (cf:output-target second))
          "and draws into the target the preparer answered")
      (ok (= #xFF405060 (render:target-pixel target 3 5))
          "the item on the second output is in that target")
      (ok (equal (list target) presented)
          "the presenter was told about that frame, once")
      (ok (null (cf.backend.headless:compositor-frame-preparer compositor))
          "the compositor's own seam was not borrowed for a second output")
      (ok (= #xFF000000 (cf:frame-pixel compositor 5 5))
          "and the first output still draws into its own target"))))

(deftest a-blank-switches-every-output-s-signal
  (with-outputs (compositor)
    (let ((second (second-output compositor))
          (calls '()))
      (setf (cf.backend.headless:output-power-hook
             (cf:compositor-primary-output compositor))
            (lambda (compositor on-p)
              (declare (ignore compositor))
              (push (list :primary on-p) calls)
              t)
            (cf.backend.headless:output-power-hook second)
            (lambda (compositor on-p)
              (declare (ignore compositor))
              (push (list :second on-p) calls)
              t))
      (ok (eq t (cf:call-output-power compositor nil)))
      (ok (equal '((:second nil) (:primary nil)) calls)
          "both signals were asked off, one per output")
      (setf calls '())
      (ok (eq t (cf:call-output-power compositor t)))
      (ok (equal '((:second t) (:primary t)) calls)
          "and both were asked back on"))))

(deftest a-one-output-backend-s-power-hook-is-the-primary-s
  (with-outputs (compositor)
    (let ((calls '()))
      (setf (cf:compositor-output-power compositor)
            (lambda (compositor on-p)
              (declare (ignore compositor))
              (push on-p calls)
              t))
      (ok (cf:call-output-power compositor nil))
      (ok (equal '(nil) calls)
          "the compositor slot still serves the primary, as a VT session installs it"))))

(deftest an-output-can-be-resized-on-its-own
  (with-outputs (compositor)
    (let ((second (second-output compositor))
          (primary (cf:compositor-primary-output compositor)))
      (rect-node compositor 34 4 4 4 :colour #xFF405060)
      (cf:render-frame compositor)
      (cf:resize-output second 40 20)
      (ok (= 40 (cf:output-width second)))
      (ok (= 20 (cf:output-height second)))
      (ok (= 40 (render:target-width (cf:output-target second)))
          "its target is rebuilt at the new size")
      (ok (= 32 (render:target-width (cf:output-target primary)))
          "and the other output's target is untouched")
      (ok (null (cf:output-frame-history-p second))
          "its next frame repaints from nothing, because the target holds nothing"))))
