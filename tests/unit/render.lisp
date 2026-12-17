;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Renderer tests: regions, transforms, scale, damage and opaque culling.
;;;;
;;;; Three levels, because three different things can be wrong:
;;;;
;;;;   * pixman arithmetic -- a region that does not subtract, a matrix whose
;;;;     rotation runs the wrong way -- checked against hand-written
;;;;     expectations rather than against the implementation, so that a shared
;;;;     mistake cannot make both sides agree;
;;;;   * the scene's geometry -- layout coordinates turned into device pixels,
;;;;     with a surface's buffer scale divided out -- checked on the draw items,
;;;;     where the numbers are visible;
;;;;   * whole frames -- a partial repaint, opaque culling included, must produce
;;;;     exactly the pixels a full repaint produces.  That is the one invariant
;;;;     that makes incremental drawing safe at all.
;;;;
;;;; The scaled *client* path -- a real buffer at buffer scale 2 on a scale-2
;;;; output -- needs a real client and lives in scripts/render-gate.lisp.

(in-package #:cl-user)

(defpackage #:wayland.test.render
  (:use #:cl #:rove)
  (:local-nicknames (#:scene #:cf.scene)
                    (#:srv #:wayland.server)
                    (#:render #:cf.render)
                    (#:pix #:cf.render.pixman)
                    (#:gles2 #:cf.render.gles2))
  (:documentation "Tests for the renderer's regions, transforms, scale and damage."))

(in-package #:wayland.test.render)

(defparameter +background+ #xFF000000
  "The pixel the headless compositor paints where no opaque item covers it, as 0xAARRGGBB.")

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)

(defun word-at (octets index)
  "Returns the little-endian 32-bit word that starts at byte INDEX of OCTETS.

INDEX is a byte offset, not a word index.  OCTETS holds 0xAARRGGBB pixels, which
little-endian stores as the bytes B, G, R, A, so reading a word here reassembles one
pixel of a readback."
  (logior (aref octets index)
          (ash (aref octets (+ index 1)) 8)
          (ash (aref octets (+ index 2)) 16)
          (ash (aref octets (+ index 3)) 24)))

(defun make-test-directory ()
  (let ((path (format nil "/tmp/cl-wayland-render-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (wayland.ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-compositor ((compositor &key (width 64) (height 64) (scale 1)) &body body)
  "Binds COMPOSITOR to a headless compositor on a private socket, inside a quiet server.

WIDTH and HEIGHT are the output's layout size and SCALE its integer scale.  The runtime
directory is private to this expansion and removed afterwards, along with the display,
so one test cannot see another's socket; the server logs at :WARN, which keeps a test's
own output readable."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width ,width :height ,height :scale ,scale
                                :display-name "render-0"
                                :runtime-dir ,directory)))
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (uiop:delete-empty-directory ,directory)
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun fake-surface (&key (width 10) (height 10) (buffer-scale 1) (transform 0) mapped-p)
  "Returns a wl_surface with a buffer of known size and the state a client committed.

WIDTH and HEIGHT are buffer pixels, BUFFER-SCALE the client's buffer scale and TRANSFORM
a wl_output.transform value.  MAPPED-P attaches the buffer and marks the surface mapped;
without it the surface has no current buffer.  The surface has no client and no
interface, so it carries only the geometry that the scene and the renderer read from it."
  (let ((surface (make-instance 'srv:surface
                                :client nil :id 9 :interface nil :version 1))
        (buffer (make-instance 'srv:shm-buffer
                               :pool nil :offset 0
                               :width width :height height
                               :stride (* 4 width) :format 0)))
    (when mapped-p
      (setf (srv:surface-current-buffer surface) buffer
            (srv:surface-mapped-p surface) t))
    (setf (srv:surface-buffer-scale surface) buffer-scale
          (srv:surface-buffer-transform surface) transform)
    surface))

;;; ---------------------------------------------------------------------------
;;; Regions
;;; ---------------------------------------------------------------------------

(deftest a-region-is-a-set-of-rectangles
  (let ((region (render:make-region)))
    (unwind-protect
         (progn
           (ok (render:region-empty-p region) "a new region covers nothing")
           (ok (null (render:region-bounds region)) "and has no bounds")
           (render:region-add region 10 20 30 40)
           (ok (equal '(10 20 30 40) (render:region-bounds region))
               "one rectangle has its own bounds")
           (render:region-add region 100 100 10 10)
           (ok (equal '(10 20 100 90) (render:region-bounds region))
               "the bounds are the smallest rectangle containing both")
           (ok (= 2 (length (render:region-rectangles region)))
               "two disjoint rectangles stay two")
           (render:region-clear region)
           (ok (render:region-empty-p region) "clearing empties it")
           (ok (null (render:region-rectangles region)) "and lists nothing"))
      (render:destroy-region region))))

(deftest a-region-unions-intersects-and-subtracts
  (let ((a (render:make-region))
        (b (render:make-region))
        (into (render:make-region)))
    (unwind-protect
         (progn
           (render:region-add a 0 0 10 10)
           (render:region-add b 5 5 10 10)
           (render:region-union into a b)
           (ok (equal '(0 0 15 15) (render:region-bounds into))
               "the union's bounds cover both")
           (render:region-intersect into a b)
           (ok (equal '(5 5 5 5) (render:region-bounds into))
               "the intersection is the overlap")
           (render:region-subtract into a b)
           (ok (equal 2 (length (render:region-rectangles into)))
               (format nil "a 10x10 square minus an overlapping 10x10 is two rectangles: ~S"
                       (render:region-rectangles into)))
           (ok (not (member '(0 0 10 10) (render:region-rectangles into) :test #'equal))
               "and not the rectangle it came from")
           (render:region-intersect-rect into a 20 20 5 5)
           (ok (render:region-empty-p into)
               "intersecting with a rectangle far away empties it")
           (render:region-set-rect into 3 4 5 6)
           (ok (equal '(3 4 5 6) (render:region-bounds into))
               "set-rect replaces the whole region")
           (render:region-translate into 10 -10)
           (ok (equal '(13 -6 5 6) (render:region-bounds into))
               "translate moves it"))
      (render:destroy-region a)
      (render:destroy-region b)
      (render:destroy-region into))))

(deftest an-empty-rectangle-adds-nothing
  (let ((region (render:make-region)))
    (unwind-protect
         (progn
           (render:region-add region 0 0 0 10)
           (render:region-add region 0 0 10 -5)
           (ok (render:region-empty-p region)
               "a client may damage zero pixels, and pixman need not hear about it"))
      (render:destroy-region region))))

;;; ---------------------------------------------------------------------------
;;; Transforms: the eight wl_output.transform values
;;; ---------------------------------------------------------------------------

(deftest a-quarter-turn-swaps-the-axes
  (dolist (transform '(0 2 4 6))
    (multiple-value-bind (width height)
        (render:buffer-display-size 64 32 transform)
      (ok (and (= 64 width) (= 32 height))
          (format nil "transform ~D keeps 64x32 as 64x32" transform))))
  (dolist (transform '(1 3 5 7))
    (multiple-value-bind (width height)
        (render:buffer-display-size 64 32 transform)
      (ok (and (= 32 width) (= 64 height))
          (format nil "transform ~D turns 64x32 into 32x64" transform)))))

(deftest a-transform-matrix-maps-destination-to-source
  "The matrices are checked against what the protocol says they mean.

sx = a*dx + b*dy + tx and sy = c*dx + d*dy + ty, mapping a point in the drawn
rectangle back to a pixel in the buffer.  The expectations below were derived from
the transform enum's own words -- \"90 degrees counter-clockwise\", and the flipped
family as \"an initial flip around a vertical axis followed by rotation\" -- and the
gate checks them again against rendered pixels, on a real client's buffer."
  (flet ((matrix (transform &key (buffer-width 64) (buffer-height 32)
                               (display-width 64) (display-height 32))
           (render:transform-matrix buffer-width buffer-height
                                    display-width display-height transform)))
    (ok (equal '(1 0 0 0 1 0 0 0 1) (matrix 0)) "normal is the identity")
    (ok (equal '(-1 0 64 0 1 0 0 0 1) (matrix 4))
        "flipped mirrors the vertical axis: sx = 64 - dx")
    (ok (equal '(1 0 0 0 -1 32 0 0 1) (matrix 6))
        "flipped-180 mirrors the horizontal axis: sy = 32 - dy")
    (ok (equal '(-1 0 64 0 -1 32 0 0 1) (matrix 2))
        "180 turns both axes around")
    ;; A quarter turn swaps the axes, so the display size passed is the swapped one.
    (ok (equal '(0 -1 64 1 0 0 0 0 1) (matrix 1 :display-width 32 :display-height 64))
        "90 is counter-clockwise: sx = 64 - dy, sy = dx")
    (ok (equal '(0 1 0 -1 0 32 0 0 1) (matrix 3 :display-width 32 :display-height 64))
        "270 is the other way: sx = dy, sy = 32 - dx")
    (ok (equal '(0 1 0 1 0 0 0 0 1) (matrix 5 :display-width 32 :display-height 64))
        "flipped-90 is the transpose: sx = dy, sy = dx")
    (ok (equal '(0 -1 64 -1 0 32 0 0 1) (matrix 7 :display-width 32 :display-height 64))
        "flipped-270: sx = 64 - dy, sy = 32 - dx")))

(deftest a-scaled-bitmap-is-drawn-at-its-destination-size
  "A 2x2 bitmap drawn into 4x4 becomes four 2x2 blocks, in order.

This is the renderer's own scale path (the one a client's buffer scale uses), with
no buffer, no surface and no protocol: just the transform and the pixels."
  (let* ((target (render:make-target 4 4))
         (octets (let ((octets (make-array 64 :element-type '(unsigned-byte 8)
                                              :initial-element 0)))
                   (loop for (index . argb) in '((0 . #xFFFF0000) (1 . #xFF00FF00)
                                                 (2 . #xFF0000FF) (3 . #xFFFFFFFF))
                         do (setf (aref octets (* 4 index)) (ldb (byte 8 0) argb)
                                  (aref octets (+ 1 (* 4 index))) (ldb (byte 8 8) argb)
                                  (aref octets (+ 2 (* 4 index))) (ldb (byte 8 16) argb)
                                  (aref octets (+ 3 (* 4 index))) (ldb (byte 8 24) argb)))
                   octets)))
    (unwind-protect
         (progn
           (render:composite-bitmap target octets 2 2
                                    :x 0 :y 0 :dest-width 4 :dest-height 4)
           (let ((pixels (loop for y below 4
                               collect (loop for x below 4
                                             collect (pix::target-pixel target x y)))))
             (ok (equal '((#xFFFF0000 #xFFFF0000 #xFF00FF00 #xFF00FF00)
                          (#xFFFF0000 #xFFFF0000 #xFF00FF00 #xFF00FF00)
                          (#xFF0000FF #xFF0000FF #xFFFFFFFF #xFFFFFFFF)
                          (#xFF0000FF #xFF0000FF #xFFFFFFFF #xFFFFFFFF))
                        pixels)
                 "each source pixel became a 2x2 block, nearest-neighbour")))
      (render:destroy-target target))))

;;; ---------------------------------------------------------------------------
;;; Scaling a pointer into its picture
;;; ---------------------------------------------------------------------------

(deftest a-pointer-image-is-scaled-into-a-buffer-and-not-onto-a-target
  ;; A cursor plane shows a picture whole, so a pointer that has to appear at a size
  ;; other than its image's is scaled into an octet vector, which is then copied into the
  ;; plane's buffer.  Two properties matter here that the target path never meets: the
  ;; whole destination is *replaced*, because the vector is reused between motions, and
  ;; rows are read through the source's stride, because a client's cursor image is a
  ;; subrectangle of a pool.
  (flet ((octets (&rest values)
           (let ((octets (make-array (* 4 (length values))
                                     :element-type '(unsigned-byte 8))))
             (loop for value in values
                   for index from 0
                   do (setf (aref octets (* 4 index)) (ldb (byte 8 0) value)
                            (aref octets (+ 1 (* 4 index))) (ldb (byte 8 8) value)
                            (aref octets (+ 2 (* 4 index))) (ldb (byte 8 16) value)
                            (aref octets (+ 3 (* 4 index))) (ldb (byte 8 24) value)))
             octets))
         (pixel (octets index)
           (logior (aref octets (* 4 index))
                   (ash (aref octets (+ 1 (* 4 index))) 8)
                   (ash (aref octets (+ 2 (* 4 index))) 16)
                   (ash (aref octets (+ 3 (* 4 index))) 24))))
    (let ((expected '(#xFFFF0000 #xFFFF0000 #xFF00FF00 #xFF00FF00
                      #xFFFF0000 #xFFFF0000 #xFF00FF00 #xFF00FF00
                      #xFF0000FF #xFF0000FF #xFFFFFFFF #xFFFFFFFF
                      #xFF0000FF #xFF0000FF #xFFFFFFFF #xFFFFFFFF)))
      (let ((dest (make-array 64 :element-type '(unsigned-byte 8) :initial-element #x55)))
        (pix:scale-premultiplied-bitmap
         (octets #xFFFF0000 #xFF00FF00 #xFF0000FF #xFFFFFFFF) 2 2 dest 4 4)
        (ok (equal expected (loop for index below 16 collect (pixel dest index)))
            "each source pixel became a 2x2 block, and the vector's old contents are gone"))
      ;; The same image with each row padded to 8 pixels.  The padding is not pixels, and
      ;; a scaler that read it as pixels would show the junk as a third column.
      (let ((padded (octets #xFFFF0000 #xFF00FF00 #xDEADBEEF #xDEADBEEF
                            #xFF0000FF #xFFFFFFFF #xDEADBEEF #xDEADBEEF))
            (dest (make-array 64 :element-type '(unsigned-byte 8) :initial-element 0)))
        (cffi:with-pointer-to-vector-data (pointer padded)
          (pix:scale-premultiplied-bitmap-rows pointer (* 4 4) 2 2 dest 4 4))
        (ok (equal expected (loop for index below 16 collect (pixel dest index)))
            "rows are read through the source's stride, so a padded image scales as itself")
        (ok (not (find #xDEADBEEF (loop for index below 16 collect (pixel dest index))))
            "and not one pixel of the padding reached the picture")))))

;;; ---------------------------------------------------------------------------
;;; Scale: layout coordinates, device pixels
;;; ---------------------------------------------------------------------------

(deftest a-surfaces-layout-size-divides-out-its-buffer-scale
  (multiple-value-bind (width height)
      (scene:surface-layout-size (fake-surface :width 64 :height 32 :buffer-scale 2
                                               :mapped-p t))
    (ok (and (= 32 width) (= 16 height))
        "a scale-2 buffer of 64x32 is a 32x16 surface"))
  (multiple-value-bind (width height)
      (scene:surface-layout-size (fake-surface :width 64 :height 32 :transform 1
                                               :mapped-p t))
    (ok (and (= 32 width) (= 64 height))
        "a rotated buffer is the swapped size"))
  (multiple-value-bind (width height)
      (scene:surface-layout-size (fake-surface :width 64 :height 32 :buffer-scale 2
                                               :transform 1 :mapped-p t))
    (ok (and (= 16 width) (= 32 height))
        "and both at once: 64x32 at scale 2, turned, is 16x32")))

(deftest a-buffer-node-is-hit-in-layout-coordinates
  (let* ((scene (scene:make-scene 100 100))
         (surface (fake-surface :width 64 :height 32 :buffer-scale 2 :mapped-p t))
         (node (scene:scene-add-node scene (scene:make-buffer-node surface)
                                     :x 10 :y 10)))
    (ok (= 32 (scene:node-width node)) "the node is as wide as the layout says")
    (ok (= 16 (scene:node-height node)))
    (ok (eq node (scene:scene-hit-test scene 11 11))
        "a click at the window's top-left hits it")
    (ok (eq node (scene:scene-hit-test scene 41 25))
        "and so does a click at its far corner")
    (ok (null (scene:scene-hit-test scene 43 11))
        "but not past its layout width, even though its buffer is 64 wide")))

(deftest the-draw-list-turns-layout-into-device-pixels
  (let* ((scene (scene:make-scene 100 100 :scale 2))
         (surface (fake-surface :width 64 :height 32 :mapped-p t)))
    (scene:scene-add-node scene (scene:make-buffer-node surface) :x 10 :y 10)
    (setf (scene:scene-cursor-visible-p scene) nil)
    (let ((item (first (scene:scene-draw-list scene))))
      (ok (equal (list 20 20 128 64)
                 (list (scene:draw-item-x item) (scene:draw-item-y item)
                       (scene:draw-item-width item) (scene:draw-item-height item)))
          "placed at (10,10) and 64x32 in layout, it is (20,20) and 128x64 in device")))
  (let* ((scene (scene:make-scene 100 100 :scale 2))
         (surface (fake-surface :width 64 :height 32 :buffer-scale 2 :mapped-p t)))
    (scene:scene-add-node scene (scene:make-buffer-node surface) :x 10 :y 10)
    (setf (scene:scene-cursor-visible-p scene) nil)
    (let ((item (first (scene:scene-draw-list scene))))
      (ok (equal (list 20 20 64 32)
                 (list (scene:draw-item-x item) (scene:draw-item-y item)
                       (scene:draw-item-width item) (scene:draw-item-height item)))
          "a scale-2 buffer on a scale-2 output is drawn 1:1, twice as big as layout"))))

(deftest a-scale-two-output-draws-at-twice-the-size
  (with-compositor (compositor :width 32 :height 32 :scale 2)
    (ok (= 64 (cf:compositor-device-width compositor))
        "the target is 64 device pixels wide")
    (let ((scene (cf:compositor-scene compositor)))
      (scene:scene-add-node scene (scene:make-rect-node 8 8 #xFF00FF00) :x 10 :y 10)
      (setf (cf:compositor-cursor-visible-p compositor) nil))
    (cf:render-frame compositor)
    (ok (= #xFF00FF00 (cf:frame-pixel compositor 11 11))
        "the rectangle covers layout (10,10), read as a layout coordinate")
    (ok (= #xFF00FF00 (cf:frame-pixel-device compositor 20 20))
        "and starts at device (20,20)")
    (ok (= +background+ (cf:frame-pixel-device compositor 19 19))
        "one device pixel earlier is background")))

;;; ---------------------------------------------------------------------------
;;; Damage
;;; ---------------------------------------------------------------------------

(deftest a-frame-with-nothing-to-draw-repaints-nothing
  (with-compositor (compositor :width 32 :height 32)
    (setf (cf:compositor-cursor-visible-p compositor) nil)
    (cf:render-frame compositor)
    (ok (eq :full (cf:output-damage-bounds compositor))
        "the first frame repaints the whole output")
    (cf:render-frame compositor)
    (ok (null (cf:output-damage-bounds compositor))
        "a second frame with nothing changed repaints nothing")
    (ok (= 1 (cf:compositor-partial-frame-count compositor))
        "and it counted as a partial frame")))

(deftest a-moved-node-damages-both-where-it-was-and-where-it-is
  (with-compositor (compositor :width 64 :height 64)
    (setf (cf:compositor-cursor-visible-p compositor) nil)
    (let* ((scene (cf:compositor-scene compositor))
           (node (scene:scene-add-node scene (scene:make-rect-node 10 10 #xFF00FF00)
                                       :x 5 :y 5)))
      (cf:render-frame compositor)
      (scene:set-node-position node 20 20)
      (cf:render-frame compositor)
      (let ((bounds (cf:output-damage-bounds compositor)))
        (ok (equal '(5 5 25 25) bounds)
            (format nil "the damage covers the old place and the new one: ~S" bounds)))
      (ok (= #xFF00FF00 (cf:frame-pixel compositor 22 22)) "drawn in the new place")
      (ok (= +background+ (cf:frame-pixel compositor 7 7))
          "and the old place is background again"))))

(deftest invalidate-output-repaints-everything-once
  (with-compositor (compositor :width 32 :height 32)
    (setf (cf:compositor-cursor-visible-p compositor) nil)
    (cf:render-frame compositor)
    (cf:invalidate-output compositor)
    (cf:render-frame compositor)
    (ok (eq :full (cf:output-damage-bounds compositor))
        "the frame after INVALIDATE-OUTPUT is whole")
    (cf:render-frame compositor)
    (ok (null (cf:output-damage-bounds compositor))
        "and the frame after that goes back to damage")))

(deftest an-opaque-window-uncovers-what-it-hid
  "Opaque culling must never be visible: what a window hid comes back when it goes.

The bottom rectangle is green, the top one blue and opaque.  Removing the top one
must repaint the green underneath -- which happens because the diff damages the
rectangle that disappeared, not because anything remembered the green."
  (with-compositor (compositor :width 40 :height 40)
    (setf (cf:compositor-cursor-visible-p compositor) nil)
    (let* ((scene (cf:compositor-scene compositor))
           (top (progn
                  (scene:scene-add-node scene (scene:make-rect-node 30 30 #xFF00FF00)
                                        :x 5 :y 5)
                  (scene:scene-add-node scene (scene:make-rect-node 10 10 #xFF0000FF)
                                        :x 10 :y 10))))
      (cf:render-frame compositor)
      (ok (= #xFF0000FF (cf:frame-pixel compositor 12 12)) "the top window covers the bottom")
      (scene:scene-remove-node top)
      (cf:render-frame compositor)
      (ok (= #xFF00FF00 (cf:frame-pixel compositor 12 12))
          "and the bottom window is visible again once it is gone")
      (ok (= +background+ (cf:frame-pixel compositor 2 2))
          "the area that never held anything stayed background"))))

(deftest a-destroyed-buffer-a-surface-still-shows-is-still-drawable
  "The scene and the renderer must answer the same question about a buffer's pixels.

A client may destroy its wl_buffer while a surface shows it -- a shell that has not
loaded its picture yet attaches a one-pixel buffer, commits it, and destroys it -- and
the protocol keeps the pixels for as long as the surface's current buffer is unreplaced.
The scene asks BUFFER-USABLE-P and builds a draw item for such a buffer, and an item's
opaque rectangle removes the background from everything it covers.  A renderer that asked
its own, stricter question painted nothing there, so the surface became a hole in the
screen that neither the item nor the background filled: every strip a window vacated kept
the pixels of the frame before it, until something hid the surface.

Asked with the server's rule, the two cannot disagree, which is what this checks -- a
picture is the same pixels whether or not the id that named them has gone."
  (let ((surface (make-drawable-surface :width 8 :height 8)))
    (let ((buffer (srv:surface-current-buffer surface)))
      (srv:retain-buffer buffer)
      (setf (srv:resource-destroyed-p buffer) t)
      (ok (render:buffer-drawable-p buffer)
          "a destroyed buffer that a surface still shows can be read")
      (srv:unretain-buffer buffer)
      (ok (not (render:buffer-drawable-p buffer))
          "and one no surface shows any more cannot"))))

(deftest a-translucent-rectangle-does-not-hide-what-is-under-it
  (with-compositor (compositor :width 32 :height 32)
    (setf (cf:compositor-cursor-visible-p compositor) nil)
    (let ((scene (cf:compositor-scene compositor)))
      (scene:scene-add-node scene (scene:make-rect-node 10 10 #xFF00FF00) :x 5 :y 5)
      ;; 50% white over the middle of the green.
      (scene:scene-add-node scene (scene:make-rect-node 4 4 #x80808080) :x 8 :y 8)
      (let ((items (scene:scene-draw-list scene)))
        ;; Back to front: the green rectangle first, the veil last.
        (ok (slot-value (first items) 'cf.scene::opaque)
            "the opaque rectangle below hides what is under it")
        (ok (null (slot-value (car (last items)) 'cf.scene::opaque))
            "the translucent rectangle claims no opacity, so nothing is culled for it")))
    (cf:render-frame compositor)
    (let ((pixel (cf:frame-pixel compositor 9 9)))
      ;; 50% white over opaque green, premultiplied: green stays saturated and the
      ;; red and blue channels come up to half.
      (ok (= #xFF80FF80 pixel)
          (format nil "the veil blended over the green: #x~8,'0X, expected #xFF80FF80" pixel)))))

(deftest a-partial-repaint-is-a-full-repaint
  "The invariant damage tracking rests on: incremental drawing is the same picture.

Two opaque rectangles and a translucent one over them, moved a little at a time so
that each frame's damage is a small part of the output; then the whole output is
repainted and compared pixel for pixel.  Opaque culling is exercised on the way --
the bottom rectangle's covered corner is not painted in the partial frames -- so a
culling bug shows up here as a difference, not as a story about performance."
  (with-compositor (compositor :width 40 :height 40)
    (setf (cf:compositor-cursor-visible-p compositor) nil)
    (let* ((scene (cf:compositor-scene compositor))
           (top (progn
                  (scene:scene-add-node scene (scene:make-rect-node 30 30 #xFF00FF00)
                                        :x 4 :y 4)
                  (scene:scene-add-node scene (scene:make-rect-node 16 16 #xFF0000FF)
                                        :x 8 :y 8)))
           (veil (scene:scene-add-node scene (scene:make-rect-node 10 10 #x80808080)
                                       :x 20 :y 4)))
      (cf:render-frame compositor)
      (dolist (step '((3 0) (0 5) (-2 3) (6 -4)))
        (incf (scene:node-x top) (first step))
        (incf (scene:node-y top) (second step))
        (incf (scene:node-x veil) (- (second step)))
        (cf:render-frame compositor))
      (let ((partial (cf:frame-octets compositor))
            (bounds (cf:output-damage-bounds compositor)))
        (ok (and bounds (< (third bounds) 40))
            (format nil "the last partial frame repainted less than the whole width: ~S"
                    bounds))
        (cf:invalidate-output compositor)
        (cf:render-frame compositor)
        (ok (equalp partial (cf:frame-octets compositor))
            "a partial repaint equals a full repaint, pixel for pixel")))))

(in-package #:wayland.test.render)


(defun make-drawable-surface (&key (width 20) (height 20))
  "A mapped CF-SURFACE whose shm buffer can be composited, so a frame really draws it.

FAKE-SURFACE has no pool behind its buffer, which is enough for the arithmetic tests
and not for one that renders: a buffer nobody can read is a surface a frame cannot
paint, and the question here is what happens to a surface the frame did not paint.  It
has to be a CF-SURFACE rather than a bare one because SURFACE-DAMAGE-SINCE-FRAME's
default method -- the protocol layer's -- stores nothing."
  (let* ((stride (* 4 width))
         (size (* stride height))
         (fd (wayland.ffi:memfd-create "cl-wayland-render-skip"))
         (mapping (progn (wayland.ffi:set-file-size fd size)
                         (wayland.ffi:map-file
                          fd size
                          :protection (logior wayland.ffi:+prot-read+
                                              wayland.ffi:+prot-write+))))
         (pool (make-instance 'srv:shm-pool :client nil :id 20 :interface nil
                                            :version 1 :fd fd :size size))
         (buffer (make-instance 'srv:shm-buffer :pool pool :offset 0
                                               :width width :height height
                                               :stride stride :format 0))
         (surface (make-instance 'cf:cf-surface :client nil :id 9
                                            :interface nil :version 1)))
    (setf (srv:shm-pool-mapping pool) mapping
          (srv::shm-pool-mapping-length pool) size
          (srv:surface-current-buffer surface) buffer
          (srv:surface-mapped-p surface) t)
    surface))

(defun fill-drawable-buffer (buffer argb)
  "Fill BUFFER's pixels with premultiplied ARGB, for a clipping test."
  (let ((pointer (srv:shm-buffer-pointer buffer))
        (stride (srv:shm-buffer-stride buffer))
        (width (srv:shm-buffer-width buffer))
        (height (srv:shm-buffer-height buffer)))
    (loop for y below height
          do (loop for x below width
                   for offset = (+ (* y stride) (* x 4))
                   do (setf (cffi:mem-aref pointer :unsigned-char offset)
                            (ldb (byte 8 0) argb)
                            (cffi:mem-aref pointer :unsigned-char (+ offset 1))
                            (ldb (byte 8 8) argb)
                            (cffi:mem-aref pointer :unsigned-char (+ offset 2))
                            (ldb (byte 8 16) argb)
                            (cffi:mem-aref pointer :unsigned-char (+ offset 3))
                            (ldb (byte 8 24) argb)))))
  buffer)

(deftest a-frame-that-could-not-be-drawn-keeps-the-clients-damage
  ;; A nested session whose parent has not released a buffer draws no frame at all:
  ;; render-output-frame answers NIL.  What the clients damaged in that window must
  ;; still be pending for the frame that can be drawn.  Consuming it wipes a client's
  ;; repaint that no later frame knows about, which is a stale patch on the screen that
  ;; a full repaint does not have.
  (with-compositor (compositor :width 64 :height 64)
    (setf (cf:compositor-cursor-visible-p compositor) nil)
    (let* ((scene (cf:compositor-scene compositor))
           (surface (make-drawable-surface :width 20 :height 20))
           (output (cf:compositor-primary-output compositor))
           (target (cf::output-target output))
           (refused nil))
      (scene:scene-add-node scene (scene:make-buffer-node surface) :x 10 :y 10)
      (setf (srv:surface-damage-since-frame surface) '((0 0 20 20)))
      (cf:render-frame compositor)
      (ok (null (srv:surface-damage-since-frame surface))
          "the first frame painted the surface's damage and cleared it")
      (setf (srv:surface-damage-since-frame surface) '((4 4 8 8)))
      (setf (cf.backend.headless:output-frame-preparer output)
            (lambda (compositor)
              (declare (ignore compositor))
              (if refused
                  (values target nil nil)
                  (progn (setf refused t) (values nil nil nil)))))
      (cf:render-frame compositor)                    ; the frame that cannot be drawn
      (ok (equal '((4 4 8 8)) (srv:surface-damage-since-frame surface))
          (format nil "a frame that could not be drawn keeps the damage for the frame that can, got ~S"
                  (srv:surface-damage-since-frame surface)))
      (setf (cf.backend.headless:output-frame-preparer output) nil
            (cf.backend.headless:output-frame-history-p output) nil)
      (cf:render-frame compositor)                    ; the frame that can
      (ok (null (srv:surface-damage-since-frame surface))
          "and the frame that can clears it, because it painted it"))))

(deftest a-scale-that-changes-after-the-session-was-made-reaches-the-scene
  ;; A nested session is born at scale 1 and adopts its parent's density afterwards
  ;; (ADOPT-PARENT-SCALE), which is a scale change the scene was never told about: it kept
  ;; converting layout to device pixels with the number it was made with, and only the
  ;; frame loop's own explicit SCALE argument hid it (D221).
  (with-compositor (compositor :width 100 :height 80)
    (ok (= 1 (cf:compositor-scale compositor)) "the session starts at scale 1")
    (ok (= 1 (scene:scene-scale (cf:compositor-scene compositor)))
        "and so does the scene")
    (setf (cf:compositor-scale compositor) 2)
    (ok (= 2 (cf:compositor-scale compositor)) "the output adopts scale 2")
    (ok (= 100 (cf:compositor-width compositor)) "its layout size is unchanged")
    (ok (= 200 (cf:compositor-device-width compositor)) "its target is twice as wide")
    (ok (= 2 (scene:scene-scale (cf:compositor-scene compositor)))
        "and the scene converts with the same number, so the density is not a lie")
    (setf (cf:compositor-cursor-visible-p compositor) nil)
    (scene:scene-add-node (cf:compositor-scene compositor)
                          (scene:make-rect-node 40 30 #xFF00FF00) :x 10 :y 10)
    (cf:render-frame compositor)
    (ok (= #xFF00FF00 (cf:frame-pixel-device compositor 20 20))
        "a rectangle at layout (10,10) starts at device (20,20)")
    (ok (= +background+ (cf:frame-pixel-device compositor 19 19))
        "and not one device pixel earlier")))

(deftest a-fractional-scale-is-one-number-from-layout-to-device
  ;; A 4K panel at 3/2 is the case this exists for: 2560x1440 layout by 3840x2160 device
  ;; pixels.  The scene converts with the ratio itself, not with its ceiling -- the
  ;; ceiling is a client's buffer scale and a protocol argument, not a drawing density
  ;; -- so a rectangle at an odd layout coordinate lands on the rounded device pixel
  ;; rather than every other one being drawn twice.
  (with-compositor (compositor :width 100 :height 80 :scale 3/2)
    (ok (= 3/2 (cf:compositor-scale compositor))
        "an output's scale may be a ratio")
    (ok (= 100 (cf:compositor-width compositor)) "its layout size is what was asked for")
    (ok (= 150 (cf:compositor-device-width compositor))
        "and its target is the layout size times 3/2")
    (ok (= 3/2 (scene:scene-scale (cf:compositor-scene compositor)))
        "the scene converts with the same ratio")
    (setf (cf:compositor-cursor-visible-p compositor) nil)
    (scene:scene-add-node (cf:compositor-scene compositor)
                          (scene:make-rect-node 41 30 #xFF00FF00) :x 10 :y 10)
    (cf:render-frame compositor)
    (ok (= #xFF00FF00 (cf:frame-pixel-device compositor 15 15))
        "layout (10,10) starts at device (15,15)")
    (ok (= +background+ (cf:frame-pixel-device compositor 14 14))
        "and not one device pixel earlier")))

(deftest a-scale-that-does-not-multiply-out-to-whole-pixels-is-rounded
  ;; 1001 layout pixels at 3/2 is 1501.5 device pixels, and a render target is a whole
  ;; number of them.  Rounding at the one place that converts is what keeps the target,
  ;; the damage rectangles and the output's announced mode agreeing.
  (with-compositor (compositor :width 1001 :height 667 :scale 3/2)
    (ok (= 1502 (cf:compositor-device-width compositor))
        "1501.5 device pixels is a 1502-pixel target")
    (ok (= 1001 (cf:compositor-width compositor))
        "and the layout size stays the one the caller asked for")
    (ok (= 1001 (cf:output-width (first (cf:compositor-outputs compositor))))
        "the output model agrees with the compositor")))

;;; ---------------------------------------------------------------------------
;;; Buffer age: the nested backend's two slots
;;; ---------------------------------------------------------------------------
;;
;; A slot owes the damage that accumulated while the parent was drawing into the other
;; slot.  Those numbers never reach the screen, so the tests drive the arithmetic through
;; the slots alone, with no parent, no socket and no frame.

(defun make-test-backend (&key (width 100) (height 80))
  "Returns a nested backend with no display, for the damage arithmetic alone.

WIDTH and HEIGHT are the backend's output size.  SLOT-REPAINT-REGION and
RECORD-FRAME-DAMAGE read only the slots, so the arithmetic can be checked without a
parent, a socket or a frame."
  (make-instance 'cf.backend.nested::nested-backend
                 :display nil :compositor nil :width width :height height))

(defun make-test-slot (backend frame)
  "Returns a slot that BACKEND tracks, holding the pixels drawn at frame FRAME.

FRAME is the frame number whose pixels the slot holds.  The slot is pushed onto the
backend's buffer list, which is how the alternation of a real nested backend's two slots
is reproduced by hand."
  (let ((slot (cf.backend.nested::make-buffer-slot :frame frame)))
    (push slot (cf.backend.nested::nested-buffers backend))
    slot))

(deftest a-buffer-nobody-has-seen-is-painted-whole
  (let ((backend (make-test-backend))
        (slot (cf.backend.nested::make-buffer-slot)))
    (ok (eq :full (cf.backend.nested::slot-repaint-region slot))
        "a buffer the parent has never seen has nothing to trust")))

(deftest a-buffer-owes-the-frames-it-missed
  ;; Two slots alternate: a slot drawn at frame 1 is used again at frame 3, so it
  ;; missed frame 2 -- and owes only frame 2's damage.
  (let* ((backend (make-test-backend))
         (a (make-test-slot backend 1))
         (b (make-test-slot backend 2))
         (damage (render:make-region)))
    (declare (ignore b))
    (render:region-add damage 10 10 5 5)
    (cf.backend.nested::record-frame-damage backend 2 damage)
    (let ((region (cf.backend.nested::slot-repaint-region a)))
      (ok (not (eq :full region)) "an age-2 buffer is repainted, not painted whole")
      (ok (equal '(10 10 5 5) (render:region-bounds region))
          (format nil "and the region is the damage of the frame it missed: ~S"
                  (render:region-bounds region))))
    (ok (null (render:region-bounds (cf.backend.nested::slot-repaint-region a)))
        "and answering it clears the debt")))

(deftest an-empty-frame-adds-nothing-to-a-slot-debt
  ;; A frame that painted nothing still takes a frame number and still enters the history.
  ;; If it evicted the entry that carried a real change, a slot that missed that change
  ;; would be repainted whole instead of repaired.
  (let* ((backend (make-test-backend))
         (a (make-test-slot backend 1))
         (damage (render:make-region))
         (empty (render:make-region)))
    (render:region-add damage 20 20 5 5)
    (cf.backend.nested::record-frame-damage backend 2 damage)
    (loop for frame from 3 to 9
          do (cf.backend.nested::record-frame-damage backend frame empty))
    (let ((region (cf.backend.nested::slot-repaint-region a)))
      (ok (not (eq :full region)) "seven empty frames do not make a slot whole")
      (ok (equal '(20 20 5 5) (render:region-bounds region))
          "and the damage it missed is still owed"))))

(deftest a-frame-that-painted-everything-makes-the-next-slot-whole
  ;; A resize paints everything.  A slot that missed it cannot be told which part of its
  ;; contents is stale, so it is repainted whole.
  (let* ((backend (make-test-backend))
         (a (make-test-slot backend 1)))
    (cf.backend.nested::record-frame-damage backend 2 nil)   ; :full, recorded as NIL
    (ok (eq :full (cf.backend.nested::slot-repaint-region a))
        "a missed full frame makes the buffer whole")
    (ok (null (render:region-bounds (cf.backend.nested::slot-repaint-region a)))
        "and answering it restarts the debt empty")))

(deftest a-slot-drawn-in-a-frame-owes-nothing-from-it
  (let* ((backend (make-test-backend))
         (a (make-test-slot backend 3))
         (b (make-test-slot backend 2))
         (damage (render:make-region)))
    (render:region-add damage 3 3 3 3)
    (cf.backend.nested::record-frame-damage backend 3 damage)
    (ok (null (render:region-bounds (cf.backend.nested::slot-repaint-region a)))
        "a change in the frame the slot holds is not a change it missed")
    (ok (equal '(3 3 3 3)
               (render:region-bounds (cf.backend.nested::slot-repaint-region b)))
        "while the slot that missed it owes it")))

(deftest scene-render-draws-the-whole-target
  "The convenience entry point: no damage argument means \"draw what is there\".

The compositor's own frame loop passes a damage region; this is the call a REPL or a
test makes, and it has to mean the same thing as a frame that damaged everything."
  (let ((target (render:make-target 20 20))
        (scene (scene:make-scene 20 20)))
    (unwind-protect
         (progn
           (scene:scene-add-node scene (scene:make-rect-node 4 4 #xFF00FF00) :x 2 :y 2)
           (setf (scene:scene-cursor-visible-p scene) nil)
           (multiple-value-bind (drawn items) (scene:scene-render scene target)
             (declare (ignore drawn))
             (ok (= 1 (length items)) "the scene has one item to draw")
             (ok (= #xFF00FF00 (pix::target-pixel target 3 3))
                 "and it was drawn into the target")
             (ok (= 0 (pix::target-pixel target 10 10))
                 "while the rest of the target was left alone")))
      (render:destroy-target target))))

;;; ---------------------------------------------------------------------------
;;; Rectangles that hang off the target
;;; ---------------------------------------------------------------------------
;;
;; A target is often a mapping -- a wl_shm pool, a dumb buffer -- and the memory in front
;; of it belongs to something else.  pixman's fill-boxes path with a box starting left of
;; the image writes before the first pixel (measured: a strip at x=-15 wrote 60 bytes at
;; mapping-4), so the clipping has to happen in FILL-RECT.  These tests map a guard page in
;; front of the target and check it afterwards, so a regression shows up as a dirty guard
;; page rather than as a dead test process.

(defun make-guarded-target (width height &key (stride (* width 4)))
  "Returns a target over a mapping with one untouched page in front of it.

WIDTH and HEIGHT are in pixels and STRIDE defaults to WIDTH * 4.  The mapping is a zeroed
memfd, and the target's pointer is the guard plus one page, so anything written before
its first pixel lands in memory these tests can read.  Returns (values TARGET GUARD
GUARD-LENGTH): GUARD names the page in front of the target and GUARD-LENGTH its size."
  (let* ((page 4096)
         (length (* stride height))
         (fd (wayland.ffi:memfd-create "guarded-target"))
         (base (progn (wayland.ffi:set-file-size fd (+ page length))
                      (wayland.ffi:map-file fd (+ page length)
                                            :protection (logior wayland.ffi:+prot-read+
                                                                wayland.ffi:+prot-write+)))))
    (cffi:foreign-funcall "memset" :pointer base :int 0 :size (+ page length) :pointer)
    (values (render:make-target-over-pointer (cffi:inc-pointer base page)
                                             width height :stride stride)
            base page)))

(deftest a-rectangle-past-the-left-edge-paints-only-inside-the-target
  (multiple-value-bind (target guard guard-length) (make-guarded-target 64 32)
    (unwind-protect
         (progn
           (render:fill-target target #xFF101820)
           (render:fill-rect target -15 0 140 32 #xFF00FF00)
           (ok (= #xFF00FF00 (pix::target-pixel target 0 0))
               "the visible part of the rectangle is painted, from column 0")
           (ok (= #xFF00FF00 (pix::target-pixel target 63 31))
               "and reaches the right edge, because the rectangle is 140 wide")
           (ok (= #xFF00FF00 (pix::target-pixel target 0 31))
               "the rectangle is 32 rows tall, so its last row reaches the bottom")
           (ok (zerop (cffi:mem-aref guard :uint8 (1- guard-length)))
               "and nothing was written before the target's first pixel"))
      (render:destroy-target target))))

(deftest a-rectangle-entirely-left-of-the-target-draws-nothing
  (multiple-value-bind (target guard guard-length) (make-guarded-target 64 32)
    (unwind-protect
         (progn
           (render:fill-target target #xFF101820)
           (render:fill-rect target -200 0 100 32 #xFF00FF00)
           (ok (= #xFF101820 (pix::target-pixel target 0 0))
               "the target is untouched")
           (ok (zerop (cffi:mem-aref guard :uint8 0)) "and so is the guard page"))
      (render:destroy-target target))))

(deftest a-rectangle-past-the-top-and-right-edges-is-clipped-the-same-way
  (multiple-value-bind (target guard guard-length) (make-guarded-target 64 32)
    (unwind-protect
         (progn
           (render:fill-target target #xFF101820)
           (render:fill-rect target 32 -8 200 200 #xFF00FF00)
           (ok (= #xFF00FF00 (pix::target-pixel target 32 0))
               "the top row is painted where the rectangle starts")
           (ok (= #xFF00FF00 (pix::target-pixel target 63 31))
               "and so is the bottom-right corner")
           (ok (= #xFF101820 (pix::target-pixel target 31 31))
               "while the columns before x=32 keep the background")
           (ok (zerop (cffi:mem-aref guard :uint8 0)) "and the guard page is clean"))
      (render:destroy-target target))))

;;; ---------------------------------------------------------------------------
;;; Rounded rectangles
;;; ---------------------------------------------------------------------------
;;
;; A radius of zero has to be the plain rectangle: the same pixels, through the same path,
;; so that a caller never has to know which of the two it is drawing.  A positive radius is
;; a shape, and the only honest test of a shape is where its pixels land.

(deftest a-radius-of-zero-is-the-square-rectangle
  (let ((rounded (render:make-target 20 20))
        (square (render:make-target 20 20)))
    (unwind-protect
         (progn
           (render:fill-target rounded #xFF101820)
           (render:fill-target square #xFF101820)
           (render:fill-rounded-rect rounded 2 3 12 9 0 #xFF00FF00)
           (render:fill-rect square 2 3 12 9 #xFF00FF00)
           (ok (loop for y below 20
                     always (loop for x below 20
                                  always (= (pix::target-pixel rounded x y)
                                            (pix::target-pixel square x y))))
               "radius 0 takes the rectangle path, pixel for pixel"))
      (render:destroy-target rounded)
      (render:destroy-target square))))

(deftest a-rounded-rectangle-rounds-its-corners
  (let ((target (render:make-target 40 40)))
    (unwind-protect
         (progn
           (render:fill-target target #xFF000000)
           (render:fill-rounded-rect target 4 4 32 32 8 #xFFFF0000)
           (ok (= #xFF000000 (pix::target-pixel target 4 4))
               "the corner itself is outside the shape")
           (ok (= #xFFFF0000 (pix::target-pixel target 20 4))
               "the middle of the top edge is inside it")
           (ok (= #xFFFF0000 (pix::target-pixel target 20 20))
               "and so is the centre")
           ;; The destination is opaque, so coverage shows in the colour rather than
           ;; the alpha: partial red blended over black is a red value between the two.
           (let ((red (ldb (byte 8 16) (pix::target-pixel target 6 6))))
             (ok (and (plusp red) (< red 255))
                 (format nil "a pixel on the arc is partly covered, got red ~D" red))))
      (render:destroy-target target))))

(deftest a-stroked-rounded-rectangle-paints-a-band-and-not-the-middle
  (let ((target (render:make-target 40 40)))
    (unwind-protect
         (progn
           (render:fill-target target #xFF000000)
           (render:stroke-rounded-rect target 4 4 32 32 8 4 #xFF00FF00)
           (ok (= #xFF00FF00 (pix::target-pixel target 20 4)) "the top band is painted")
           (ok (= #xFF00FF00 (pix::target-pixel target 4 20)) "and the left one")
           (ok (= #xFF000000 (pix::target-pixel target 20 20))
               "while the middle keeps what was under it")
           (ok (= #xFF000000 (pix::target-pixel target 4 4))
               "and a rounded corner is outside the band"))
      (render:destroy-target target))))

(deftest a-rounded-clip-cuts-a-clients-corners
  (let ((target (render:make-target 48 48))
        (surface (make-drawable-surface :width 32 :height 32)))
    (let ((buffer (srv:surface-current-buffer surface)))
      (fill-drawable-buffer buffer #xFFFFFFFF)
      (unwind-protect
           (progn
             (render:fill-target target #xFF000000)
             (render:composite-buffer target buffer
                                      :x 8 :y 8 :width 32 :height 32
                                      :clip-rounded (list 8 8 32 32 8 8 8 8))
             (ok (= #xFFFFFFFF (render:target-pixel target 24 24))
                 "the middle of the clipped buffer is drawn")
             (ok (= #xFFFFFFFF (render:target-pixel target 24 8))
                 "the middle of its top edge is drawn")
             (ok (= #xFF000000 (render:target-pixel target 8 8))
                 "the rounded corner shows the background instead of the buffer")
             (let ((red (ldb (byte 8 16) (render:target-pixel target 10 10))))
               (ok (and (plusp red) (< red 255))
                   (format nil "a pixel on the clip arc is partly covered, got red ~D" red)))
             (render:fill-target target #xFF000000)
             (render:composite-buffer target buffer
                                      :x 4 :y 4 :width 32 :height 32
                                      :clip-rounded (list 8 8 20 20 6 6 6 6))
             (ok (= #xFF000000 (render:target-pixel target 5 5))
                 "the buffer outside a smaller clip rectangle is not drawn")
             (ok (= #xFF000000 (render:target-pixel target 8 8))
                 "and that clip's rounded corner is transparent too")
             (ok (= #xFFFFFFFF (render:target-pixel target 18 18))
                 "while its centre is still the buffer"))
        (render:destroy-target target)))))

(deftest a-rounded-mask-is-built-once-per-shape
  (let* ((renderer (pix:make-pixman-renderer))
         (target (render:make-target 40 40 :renderer renderer)))
    (unwind-protect
         (progn
           (render:fill-rounded-rect target 0 0 32 32 6 #xFFFFFFFF)
           (render:fill-rounded-rect target 0 0 32 32 6 #xFFFFFFFF)
           (ok (= 1 (hash-table-count (pix::renderer-rounded-masks renderer)))
               "two draws of one shape share one mask")
           (render:stroke-rounded-rect target 0 0 32 32 6 3 #xFFFFFFFF)
           (ok (= 2 (hash-table-count (pix::renderer-rounded-masks renderer)))
               "a border of the same size is a second shape"))
      (render:destroy-target target))))

(deftest a-mask-is-the-coverage-of-every-pixel
  ;; A mask is built band by band rather than pixel by pixel, so the question is whether
  ;; the bands say what a scan of the whole shape says.  The reference here is
  ;; ROUNDED-COVERAGE and ROUNDED-RING-COVERAGE -- the statement of what a rounded
  ;; shape's coverage is at a point -- asked about every pixel of the shape, which is
  ;; the shape of the question the band construction answers once per band (D228).
  ;; The shapes are the ones the bands have to get right: no radius, a radius smaller
  ;; than the border, a border as thick as the radius, a border as thick as the shape, an
  ;; axis too short for two radii, and both odd and even extents.
  (dolist (shape '((40 40 0 0) (40 40 6 0) (40 40 6 3) (40 40 6 7)
                   (40 40 8 8) (31 13 6 0) (31 13 6 1) (31 13 6 6)
                   (12 12 6 4) (9 7 4 2) (9 7 0 2) (5 5 2 2) (3 17 3 1)
                   (17 3 3 1) (2 2 1 0) (1 1 0 0) (1 1 0 1) (7 5 3 0)))
    (destructuring-bind (width height radius thickness) shape
      (let ((mask (pix::make-rounded-mask width height radius thickness))
            (stride (pix::mask-stride width))
            (wrong '()))
        (dotimes (y height)
          (dotimes (x width)
            (let ((want (if (plusp thickness)
                            (pix::rounded-ring-coverage (+ x 0.5) (+ y 0.5)
                                                        width height radius thickness)
                            (pix::rounded-coverage (+ x 0.5) (+ y 0.5)
                                                   width height radius))))
              (unless (= want (aref mask (+ (* y stride) x)))
                (push (list x y want (aref mask (+ (* y stride) x))) wrong)))))
        (ok (null wrong)
            (format nil "~S: ~D pixel~:P differ from a scan of the shape, ~S"
                    shape (length wrong) (subseq wrong 0 (min 4 (length wrong)))))))))

(deftest a-flat-span-is-the-part-of-a-shape-beside-its-straight-edge
  ;; FLAT-SPAN is the whole reason a mask is fast, so it is asked the questions the
  ;; bands rely on: which pixels of an axis have zero distance to the outline, and where
  ;; a band's hole stops that being true.
  (multiple-value-bind (start end) (pix::flat-span 100 6 0)
    (ok (equal (list start end) '(6 94))
        "a radius takes its pixels off both ends"))
  (multiple-value-bind (start end) (pix::flat-span 100 0 0)
    (ok (equal (list start end) '(0 100)) "no radius is flat everywhere"))
  (multiple-value-bind (start end) (pix::flat-span 100 80 0)
    (ok (equal (list start end) '(50 50))
        "a radius is clamped to half the extent, as the coverage clamps it"))
  (multiple-value-bind (start end) (pix::flat-span 100 6 2)
    (ok (equal (list start end) '(6 94))
        "a border thinner than the radius stops where the border's own corners do"))
  (multiple-value-bind (start end) (pix::flat-span 100 6 10)
    (ok (equal (list start end) '(10 90))
        "a border thicker than the radius is flat only inside the hole"))
  (multiple-value-bind (start end) (pix::flat-span 100 6 50)
    (ok (equal (list start end) '(6 94))
        "a border as thick as the shape has no hole, so the outer radius decides")))

;;; ---------------------------------------------------------------------------
;;; The seam
;;; ---------------------------------------------------------------------------
;;
;; Every test above this point would still pass if the seam were a rename, because pixman
;; is the only renderer behind it.  What makes the seam an interface is a second renderer
;; that is not pixman at all: defined here, in a test, with nothing imported from the
;; pixman renderer -- which is what the GPU renderer is.  If adding it needed a line
;; changed in the seam, the seam was not one.

(defclass recording-renderer (render:renderer) ())

(defclass recording-target (render:render-target)
  ((calls :initarg :calls :accessor recording-target-calls)
   (clip :initform nil :accessor recording-target-clip)))

(defun make-recording-renderer ()
  (make-instance 'recording-renderer :name "recording" :description "a test renderer"))

(defmethod render:make-render-target ((renderer recording-renderer) width height)
  (make-instance 'recording-target
                 :renderer renderer :width width :height height :stride (* width 4)
                 :calls (list (list :make width height))))

(defmethod render:make-render-target-over-mapping ((renderer recording-renderer)
                                                   pointer width height
                                                   &key (stride (* width 4)))
  (declare (ignore pointer))
  (make-instance 'recording-target
                 :renderer renderer :width width :height height :stride stride
                 :calls (list (list :make-over-mapping width height stride))))

(defmethod render:destroy-target ((target recording-target))
  (push (list :destroy) (recording-target-calls target))
  nil)

(defmethod render:target-octets-copy ((target recording-target))
  (declare (ignore target))
  (make-array 0 :element-type '(unsigned-byte 8)))

(defmethod render:target-set-clip ((target recording-target) region)
  (setf (recording-target-clip target) region)
  (push (list :set-clip (and region (render:region-bounds region)))
        (recording-target-calls target))
  target)

(defmethod render:target-clear-clip ((target recording-target))
  (setf (recording-target-clip target) nil)
  (push (list :clear-clip) (recording-target-calls target))
  target)

(defmethod render:fill-target ((target recording-target) argb)
  (push (list :fill-target argb) (recording-target-calls target))
  target)

(defmethod render:fill-rect ((target recording-target) x y width height argb
                             &key opacity)
  (declare (ignore opacity))
  (push (list :fill-rect x y width height argb) (recording-target-calls target))
  target)

(defmethod render:composite-buffer ((target recording-target) buffer
                                    &key x y width height transform filter opacity
                                      clip-rounded color-transform)
  (declare (ignore buffer transform filter opacity clip-rounded color-transform))
  (push (list :composite-buffer x y width height) (recording-target-calls target))
  target)

(defmethod render:composite-bitmap ((target recording-target) octets width height
                                    &key x y dest-width dest-height filter opacity)
  (declare (ignore octets filter opacity))
  (push (list :composite-bitmap width height x y dest-width dest-height)
        (recording-target-calls target))
  target)

(defmethod render:copy-target-region ((source recording-target) (target recording-target)
                                      region)
  (declare (ignore source))
  (push (list :copy-target-region (render:region-area region))
        (recording-target-calls target))
  t)

(deftest a-rectangle-pixman-cannot-hold-is-dropped
  ;; pixman's boxes are 32-bit signed, and `x1 > x2' is what it logs as "Invalid
  ;; rectangle passed".  A rectangle whose far edge overflows that is not added, so a
  ;; client's INT_MAX damage -- nautilus emits one per whole-surface repaint -- cannot
  ;; reach the library at all.
  (let ((region (render:make-region)))
    (unwind-protect
         (progn
           (render:region-add region 0 0 (1- (expt 2 32)) (1- (expt 2 32)))
           (ok (render:region-empty-p region))
           (render:region-add region 0 0 (1- (expt 2 31)) 10)
           (ok (not (render:region-empty-p region))
               "a rectangle that just fits is still added")
           (render:region-clear region)
           (render:region-intersect-rect region region 0 0 (1- (expt 2 32)) 10)
           (ok (render:region-empty-p region)
               "and intersecting with one that does not fit clears the result"))
      (render:destroy-region region))))

(deftest the-reference-renderer-is-what-an-unnamed-target-is-made-from
  (let ((target (render:make-target 8 4)))
    (unwind-protect
         (progn
           (ok (typep (render:target-renderer target) 'render:renderer)
               "a target knows its renderer")
           (ok (string= "pixman" (render:renderer-name (render:target-renderer target)))
               "and the default one is the reference renderer")
           (ok (eq (render:target-renderer target) (render:reference-renderer))
               "the same object, so a session has one renderer, not one per target")
           (ok (equal '(8 4 32) (list (render:target-width target)
                                      (render:target-height target)
                                      (render:target-stride target)))
               "the geometry the seam promises: width, height and stride"))
      (render:destroy-target target))))

(deftest a-renderer-that-cannot-ask-for-the-card-s-time-says-so
  ;; The four GPU-timing generics are asked of every renderer by every frame, so a renderer
  ;; without a timer query must answer in a way a caller can tell apart from a free frame:
  ;; NIL rather than 0.0, and BEGIN/END-GPU-TIMING are no-ops that answer NIL.
  (let ((renderer (render:reference-renderer)))
    (ok (null (render:gpu-timing-available-p renderer))
        "the reference renderer has no card to ask")
    (ok (null (render:gpu-frame-seconds renderer))
        "so it reports no measurement, rather than 0.0 seconds")
    (ok (null (render:begin-gpu-timing renderer)) "opening a measurement is a no-op")
    (ok (null (render:end-gpu-timing renderer)) "and closing one is a no-op")))

(deftest a-second-renderer-needs-nothing-from-the-first
  (let* ((renderer (make-recording-renderer))
         (target (render:make-render-target renderer 20 10)))
    (ok (typep target 'recording-target)
        "make-render-target dispatches on the renderer it is given")
    (ok (eq renderer (render:target-renderer target))
        "and the target carries it back")
    (render:fill-target target #xFF112233)
    (render:fill-rect target 1 2 3 4 #xFF445566)
    (render:target-set-clip target (render:make-region :width 5 :height 5))
    (render:target-clear-clip target)
    (let ((other (render:make-render-target renderer 20 10)))
      (unwind-protect
           (render:copy-target-region other target (render:make-region :width 5 :height 4))
        (render:destroy-target other)))
    (ok (equal '((:copy-target-region 20) (:clear-clip) (:set-clip (0 0 5 5))
                 (:fill-rect 1 2 3 4 #xFF445566) (:fill-target #xFF112233)
                 (:make 20 10))
               (recording-target-calls target))
        "every drawing call reaches the renderer's own method, in order")))

(deftest copying-a-region-moves-exactly-those-pixels
  ;; The primitive a damaged region is repaired with: SRC, not OVER, so what was in the
  ;; destination is replaced, and only the rectangles in the region are touched.
  (let ((source (render:make-target 12 8))
        (target (render:make-target 12 8)))
    (unwind-protect
         (let ((copied (render:make-region)))
           (unwind-protect
                (progn
                  (render:fill-target source #xFF204060)
                  (render:fill-target target #xFF808080)
                  (render:region-add copied 2 1 4 3)
                  (render:region-add copied 8 5 2 2)
                  (ok (render:copy-target-region source target copied)
                      "the copy was made")
                  (ok (= #xFF204060 (render:target-pixel target 3 2))
                      "a pixel inside the region is the source's")
                  (ok (= #xFF204060 (render:target-pixel target 8 5))
                      "and so is the second rectangle's")
                  (ok (= #xFF808080 (render:target-pixel target 7 2))
                      "a pixel beside it keeps what it held -- replaced, not blended")
                  (ok (= #xFF808080 (render:target-pixel target 3 5))
                      "below the first rectangle, likewise"))
             (render:destroy-region copied)))
      (render:destroy-target source)
      (render:destroy-target target))))

(deftest a-target-over-someone-elses-memory-keeps-their-stride
  (let* ((renderer (make-recording-renderer))
         (memory (cffi:foreign-alloc :unsigned-char :count 640))
         (target (render:make-target-over-pointer memory 4 4 :stride 16
                                                  :renderer renderer)))
    (unwind-protect
         (progn
           (ok (eq renderer (render:target-renderer target))
               "the renderer that was named made it, not the reference one")
           (ok (= 16 (render:target-stride target))
               "a mapped target keeps the stride it was given, not width*4")
           (ok (equal '((:make-over-mapping 4 4 16))
                      (recording-target-calls target))
               "and it was a mapping target, not an allocated one"))
      (render:destroy-target target)
      (cffi:foreign-free memory))))

(deftest the-seam-owns-the-geometry-both-renderers-share
  (ok (equal '(32 64) (multiple-value-list (render:buffer-display-size 64 32 1)))
      "a quarter turn swaps the axes, and the seam answers for every renderer")
  (ok (equal '(1 0 0 0 1 0 0 0 1)
             (render:transform-matrix 4 4 4 4 0))
      "identity for an untransformed, unscaled buffer")
  (ok (equal '(0 -1 4 1 0 0 0 0 1)
             (render:transform-matrix 4 4 4 4 1))
      "and the same 90-degree matrix the pixman renderer applies"))

(deftest a-clients-damage-maps-back-onto-the-pixels-it-names
  ;; The other direction of the table above: a client states its damage in surface
  ;; coordinates and a renderer that keeps a copy of the pixels needs them in buffer
  ;; coordinates.  A wrong answer here is not a wrong number in a log -- it is a stale or
  ;; misplaced rectangle on screen for as long as the buffer lives, so the frame has to be
  ;; compared, not only the counters.
  (ok (equal '(8 6 10 6)
             (render:surface-rect-to-buffer-rect '(8 6 10 6) 64 48 64 48 0))
      "untransformed and unscaled, a rectangle is itself")
  (ok (equal '(16 12 20 12)
             (render:surface-rect-to-buffer-rect '(8 6 10 6) 32 24 64 48 0))
      "at buffer scale 2 the surface rect names twice the pixels")
  (ok (equal '(4 8 6 10)
             (render:surface-rect-to-buffer-rect '(8 6 10 6) 24 16 16 24 1))
      "a 90-degree turn passes the rectangle to the other buffer axis")
  (ok (equal '(46 36 10 6)
             (render:surface-rect-to-buffer-rect '(8 6 10 6) 64 48 64 48 2))
      "180 degrees mirrors it into the opposite corner")
  (ok (equal '(0 6 6 6)
             (render:surface-rect-to-buffer-rect '(-4 6 10 6) 64 48 64 48 0))
      "and a rectangle hanging off the surface is clipped, not wrapped")
  (ok (equal '(64 48 0 0)
             (render:surface-rect-to-buffer-rect '(100 100 10 10) 64 48 64 48 0))
      "one that is entirely outside names no pixels at all")
  ;; GTK damages (0, 0, INT_MAX, INT_MAX) for a whole-surface repaint, and scaling that is
  ;; what makes pixman log `Invalid rectangle passed` every frame of a nautilus session.
  ;; Here the rectangle is clipped to the buffer *before* anything can scale it.
  (ok (equal '(0 0 64 48)
             (render:surface-rect-to-buffer-rect (list 0 0 most-positive-fixnum most-positive-fixnum)
                                                 64 48 64 48 0))
      "a client that names more pixels than it has names the ones it has"))

;;; ---------------------------------------------------------------------------
;;; Effects: a blur kernel, a soft shadow and a node's opacity
;;; ---------------------------------------------------------------------------

(deftest the-blur-kernel-is-nine-symmetric-taps-that-sum-to-one
  (multiple-value-bind (offsets weights) (render:blur-kernel 8)
    (ok (= 9 (length offsets)) "nine taps")
    (ok (equal '(-8 -6 -4 -2 0 2 4 6 8) offsets)
        "symmetric, four steps either side of the centre at a radius-8 step of two")
    (ok (= 1 (reduce #'+ weights)) "the weights sum to one")
    (ok (= 8 (render:blur-padding 8))
        "and the kernel reaches its radius beyond the shape"))
  (ok (null (render:blur-kernel 0))
      "a radius of zero is no blur at all"))

(deftest a-blurred-backdrop-softens-an-edge-inside-the-shape
  (let ((target (render:make-target 40 16)))
    (unwind-protect
         (progn
           (render:fill-target target #xFF000000)
           (render:fill-rect target 0 0 24 16 #xFFFFFFFF)
           (ok (render:blur-backdrop target 8 0 24 16 0 8)
               "the blur drew")
           (ok (= #xFFFFFFFF (render:target-pixel target 2 8))
               "outside the shape the sharp edge is untouched")
           (ok (= #xFF000000 (render:target-pixel target 36 8))
               "and the other side of it is still black")
           (let ((transition (render:target-pixel target 24 8)))
             (ok (not (= transition #xFFFFFFFF))
                 "the edge pixel is no longer white")
             (ok (not (= transition #xFF000000))
                 "nor black: it has a value between the two"))
           (ok (= #xFFFFFFFF (render:target-pixel target 8 8))
               "a pixel inside the shape but away from the edge keeps its source"))
      (render:destroy-target target))))

(deftest a-blurred-backdrop-leaves-the-corners-outside-a-rounded-shape-alone
  (let ((target (render:make-target 24 24)))
    (unwind-protect
         (progn
           (render:fill-target target #xFFFFFFFF)
           (render:fill-rect target 8 0 4 24 #xFF000000)
           (ok (render:blur-backdrop target 4 4 16 16 6 4)
               "a rounded blur drew")
           (ok (= #xFFFFFFFF (render:target-pixel target 4 4))
               "the corner outside the rounded shape is not blurred")
           (ok (not (= #xFF000000 (render:target-pixel target 10 12)))
               "the black strip inside the shape is softened"))
      (render:destroy-target target))))

(deftest a-shadow-is-soft-outside-the-shape-and-fades-to-nothing
  (let ((target (render:make-target 64 64)))
    (unwind-protect
         (progn
           (render:fill-target target #xFF000000)
           (render:fill-shadow-rect target 8 8 48 48 4 8 #xFFFFFFFF)
           (let* ((inside (render:target-pixel target 32 32))
                  (near (ldb (byte 8 16) (render:target-pixel target 44 32)))
                  (farther (ldb (byte 8 16) (render:target-pixel target 47 32)))
                  (outside (render:target-pixel target 58 32)))
             (ok (= #xFFFFFFFF inside) "inside the shape the shadow is opaque")
             (ok (plusp near) "just outside it there is still some shadow")
             (ok (< farther near) "and it fades with distance")
             (ok (= #xFF000000 outside) "past the falloff there is no shadow"))
           (ok (let ((before (render:target-pixel target 44 32)))
                 (render:fill-shadow-rect target 8 8 48 48 4 8 #xFFFFFFFF :opacity 0.5)
                 (not (= before (render:target-pixel target 44 32))))
               "the shadow honours opacity"))
      (render:destroy-target target))))

(deftest a-node-s-opacity-fades-what-it-and-its-children-draw
  (let* ((scene (scene:make-scene 20 20))
         (target (render:make-target 20 20))
         (group (make-instance 'scene:tree-node))
         (child (scene:make-rect-node 10 10 #xFFFFFFFF)))
    (unwind-protect
         (progn
           (setf (scene:node-parent child) group
                 (scene:node-children group) (list child)
                 (scene:node-parent group) (scene:scene-root scene)
                 (scene:node-children (scene:scene-root scene)) (list group)
                 (scene:scene-cursor-visible-p scene) nil
                 (scene:node-opacity group) 0.5)
           (render:fill-target target #xFF000000)
           (scene:scene-render scene target)
           (let ((pixel (render:target-pixel target 3 3)))
             (ok (not (= pixel #xFFFFFFFF)) "the white rectangle is translucent")
             (ok (not (= pixel #xFF000000)) "and the black background shows through")
             (ok (<= 120 (ldb (byte 8 16) pixel) 136)
                 "at about half intensity")))
      (render:destroy-target target))))

;;; ---------------------------------------------------------------------------
;;; Named effects: a registry, a CPU reference and a scene node's effect
;;; ---------------------------------------------------------------------------

(deftest named-effects-are-registered-and-validated
  (ok (render:find-effect :pixelate) "a built-in preset resolves by keyword")
  (ok (render:find-effect "wave") "and by string, normalised to the same keyword")
  (ok (member :swirl (render:effect-names)) "the name list includes the presets")
  (ok (null (render:find-effect :no-such-effect)) "an unknown name resolves to NIL")
  (unwind-protect
       (progn
         (ok (eq :test-glow (render:define-effect :test-glow
                              :glsl "void main() {}" :description "test preset"))
             "a configuration can register a name")
         (let ((effect (render:find-effect :test-glow)))
           (ok effect "and find it again")
           (ok (string= "void main() {}" (render:effect-glsl effect)))
           (ok (string= "test preset" (render:effect-description effect))))
         (ok (signals (render:define-effect :bad :glsl 42))
             "a non-string shader is refused")
         (ok (signals (render:define-effect :bad :pixel 42))
             "a non-function pixel reference is refused"))
    (render:clear-custom-effects))
  (ok (null (render:find-effect :test-glow))
      "clearing custom effects forgets the configuration's names")
  (ok (render:find-effect :pixelate) "and leaves the shipped presets in place"))

(deftest an-effect-warps-the-rectangle-it-is-given
  (let ((target (render:make-target 32 32)))
    (unwind-protect
         (progn
           (render:fill-target target #xFF000000)
           (render:fill-rect target 0 0 12 32 #xFFFFFFFF)
           (let ((before (render:target-octets-copy target)))
             (ok (null (render:apply-effect target :pixelate 0 0 32 32 :progress 0d0))
                 "progress zero is the identity and draws nothing")
             (ok (equalp before (render:target-octets-copy target))
                 "leaving every pixel alone"))
           (ok (render:apply-effect target :pixelate 0 0 32 32 :progress 1d0)
               "the pixelate preset transforms the rectangle")
           (ok (= #xFF000000 (render:target-pixel target 11 0))
               "a block centre across the white edge samples black")
           (ok (= #xFFFFFFFF (render:target-pixel target 0 0))
               "a pixel well inside a block keeps its colour")
           ;; Wave moves the vertical edge somewhere, and leaves a black pixel far away.
           (render:fill-target target #xFF000000)
           (render:fill-rect target 0 0 16 32 #xFFFFFFFF)
           (let ((before (render:target-octets-copy target)))
             (ok (render:apply-effect target :wave 0 0 32 32 :progress 1d0)
                 "the wave preset draws")
             (ok (not (equalp before (render:target-octets-copy target)))
                 "and moves the edge"))
           ;; An effect with only a shader has no CPU half: the reference renderer
           ;; leaves the picture unchanged rather than refusing the frame.
           (render:fill-target target #xFF000000)
           (render:fill-rect target 0 0 12 32 #xFFFFFFFF)
           (let ((before (render:target-octets-copy target)))
             (render:define-effect :gpu-only :glsl "void main() {}")
             (ok (null (render:apply-effect target :gpu-only 0 0 32 32 :progress 1d0))
                 "a shader-only effect has no CPU reference")
             (ok (equalp before (render:target-octets-copy target))
                 "so pixman draws the picture unchanged")
             (render:clear-custom-effects)))
      (render:destroy-target target))))

(deftest a-clipped-effect-leaves-pixels-outside-its-clip-alone
  (let ((target (render:make-target 32 32))
        (region (render:make-region)))
    (unwind-protect
         (progn
           (render:fill-target target #xFF000000)
           (render:fill-rect target 0 0 12 32 #xFFFFFFFF)
           (render:region-add region 0 0 4 32)
           (render:target-set-clip target region)
           (render:apply-effect target :pixelate 0 0 32 32 :progress 1d0)
           (ok (= #xFFFFFFFF (render:target-pixel target 11 0))
               "the block that would change x=11 is outside the clip and untouched")
           (render:target-clear-clip target)
           (render:fill-rect target 0 0 4 32 #xFF0000FF)
           (render:target-set-clip target region)
           (render:apply-effect target :pixelate 0 0 32 32 :progress 1d0)
           (ok (= #xFF0000FF (render:target-pixel target 0 0))
               "and the clipped part is the part the effect writes"))
      (render:destroy-region region)
      (render:destroy-target target))))

(deftest a-scene-node-effect-reaches-its-picture-item
  (let* ((scene (scene:make-scene 16 16))
         (octets (make-array (* 4 16 16) :element-type '(unsigned-byte 8)
                                              :initial-element 0))
         (node (scene:make-image-node octets 16 16))
         (target (render:make-target 16 16))
         (group (make-instance 'scene:tree-node)))
    (unwind-protect
         (progn
           (setf (scene:node-parent node) group
                 (scene:node-children group) (list node))
           (scene:scene-add-node scene group)
           ;; Left seven columns white, the rest black.
           (dotimes (y 16)
             (dotimes (x 7)
               (let ((base (* 4 (+ x (* y 16)))))
                 (setf (aref octets base) 255
                       (aref octets (+ base 1)) 255
                       (aref octets (+ base 2)) 255
                       (aref octets (+ base 3)) 255))))
           (setf (scene:scene-cursor-visible-p scene) nil)
           (render:fill-target target #xFF000000)
           (scene:scene-render scene target)
           (ok (= #xFFFFFFFF (render:target-pixel target 6 0))
               "without an effect the picture is drawn as it is")
           (setf (scene:node-effect node) :pixelate
                 (scene:node-effect-progress node) 1d0)
           (let* ((items (scene:scene-draw-list scene))
                  (item (find node items :key #'scene:draw-item-node)))
             (ok (eq :pixelate (scene:draw-item-effect item))
                 "the node's effect reaches its draw item")
             (ok (= 1d0 (scene:draw-item-effect-progress item))))
           (render:fill-target target #xFF000000)
           (scene:scene-render scene target)
           (ok (= #xFF000000 (render:target-pixel target 6 0))
               "and the effect changes the rendered pixels")
           ;; An effect on a group is inherited by the leaves that draw a picture.
           (setf (scene:node-effect node) nil
                 (scene:node-effect group) :wave
                 (scene:node-effect-progress group) 0.5d0)
           (let ((items (scene:scene-draw-list scene)))
             (ok (eq :wave (scene:draw-item-effect
                            (find node items :key #'scene:draw-item-node))))
             (ok (= 0.5d0 (scene:draw-item-effect-progress
                           (find node items :key #'scene:draw-item-node))))))
      (render:destroy-target target))))

;;; ---------------------------------------------------------------------------
;;; Mesh warps: bitmaps and shadows bent over a grid
;;; ---------------------------------------------------------------------------

(deftest a-bitmap-mesh-warps-a-bitmap-over-a-grid
  (let* ((source (let ((octets (make-array 64 :element-type '(unsigned-byte 8)
                                               :initial-element 0)))
                   (loop for (index . argb) in '((0 . #xFFFF0000) (1 . #xFF00FF00)
                                                 (2 . #xFF0000FF) (3 . #xFFFFFFFF))
                         do (setf (aref octets (* 4 index)) (ldb (byte 8 0) argb)
                                  (aref octets (+ 1 (* 4 index))) (ldb (byte 8 8) argb)
                                  (aref octets (+ 2 (* 4 index))) (ldb (byte 8 16) argb)
                                  (aref octets (+ 3 (* 4 index))) (ldb (byte 8 24) argb)))
                   octets))
         (rest-points (vector '(0 0 0 0) '(8 0 1 0) '(0 8 0 1) '(8 8 1 1)))
         (shear-points (vector '(0 0 0 0) '(8 0 1 0) '(2 8 0 1) '(10 8 1 1)))
         (rest-target (render:make-target 10 10))
         (shear-target (render:make-target 10 10)))
    (unwind-protect
         (progn
           (render:fill-target rest-target #xFF000000)
           (render:fill-target shear-target #xFF000000)
           (ok (render:composite-bitmap-mesh rest-target source 2 2 2 2 rest-points)
               "the mesh drew the bitmap")
           (ok (= #xFFFF0000 (render:target-pixel rest-target 1 1))
               "the top-left source pixel fills the top-left of its cell")
           (ok (= #xFF00FF00 (render:target-pixel rest-target 6 1))
               "the top-right source pixel fills the top-right")
           (ok (= #xFF0000FF (render:target-pixel rest-target 1 6))
               "the bottom-left source pixel fills the bottom-left")
           (ok (= #xFFFFFFFF (render:target-pixel rest-target 6 6))
               "and the bottom-right is at the bottom-right")
           (render:composite-bitmap-mesh shear-target source 2 2 2 2 shear-points)
           (ok (not (= (render:target-pixel rest-target 1 6)
                       (render:target-pixel shear-target 1 6)))
               "moving one mesh corner deforms the picture, not its bounding box"))
      (render:destroy-target rest-target)
      (render:destroy-target shear-target))))

(deftest a-rounded-rect-mesh-warps-a-shape-over-its-grid
  (let ((flat (render:make-target 64 64))
        (moved (render:make-target 64 64))
        (border (render:make-target 64 64))
        (points (vector '(8 8 0 0) '(40 8 1 0) '(8 40 0 1) '(40 40 1 1))))
    (unwind-protect
         (progn
           (render:fill-target flat #xFF000000)
           (render:fill-target moved #xFF000000)
           (render:fill-target border #xFF000000)
           (render:fill-rounded-rect flat 8 8 32 32 4 #xFF00FF00)
           (render:fill-rounded-rect-mesh flat 2 2 points 32 32 4 0 #xFF00FF00)
           (ok (= #xFF00FF00 (render:target-pixel flat 24 24))
               "at rest the mesh fills the rounded rectangle")
           (ok (= #xFF000000 (render:target-pixel flat 8 8))
               "and leaves its rounded corner background")
           (let ((translated (vector '(28 18 0 0) '(60 18 1 0)
                                     '(28 50 0 1) '(60 50 1 1))))
             (render:fill-rounded-rect-mesh moved 2 2 translated 32 32 4 0 #xFF00FF00)
             (ok (= #xFF00FF00 (render:target-pixel moved 44 34))
                 "the deformed mesh moves the rectangle with its lattice")
             (ok (= #xFF000000 (render:target-pixel moved 24 24))
                 "leaving the old place background"))
           (render:fill-rounded-rect-mesh border 2 2 points 32 32 0 2 #xFF00FF00)
           (ok (= #xFF00FF00 (render:target-pixel border 8 24))
               "a mesh stroke keeps its border band on the edge")
           (ok (= #xFF000000 (render:target-pixel border 24 24))
               "and leaves the interior unfilled"))
      (render:destroy-target flat)
      (render:destroy-target moved)
      (render:destroy-target border))))

(deftest a-shadow-mesh-bends-its-footprint-and-falloff
  (let ((flat (render:make-target 64 64))
        (moved (render:make-target 64 64))
        (points (vector '(8 8 0 0) '(40 8 1 0) '(8 40 0 1) '(40 40 1 1))))
    (unwind-protect
         (progn
           (render:fill-target flat #xFF000000)
           (render:fill-target moved #xFF000000)
           (render:fill-shadow-rect flat 8 8 48 48 4 8 #xFFFFFFFF)
           (render:fill-shadow-mesh flat 2 2 points 32 32 4 8 #xFFFFFFFF)
           (ok (plusp (ldb (byte 8 16) (render:target-pixel flat 24 24)))
               "at rest the shadow covers its centre")
           (ok (= #xFF000000 (render:target-pixel flat 60 60))
               "and fades to nothing outside the footprint")
           (let ((translated (vector '(28 18 0 0) '(60 18 1 0)
                                     '(28 50 0 1) '(60 50 1 1))))
             (render:fill-shadow-mesh moved 2 2 translated 32 32 4 8 #xFFFFFFFF)
             (ok (plusp (ldb (byte 8 16) (render:target-pixel moved 44 34)))
                 "the deformed mesh moves the shadow with its lattice")
             (ok (= #xFF000000 (render:target-pixel moved 24 24))
                 "leaving the old place background")))
      (render:destroy-target flat)
      (render:destroy-target moved))))

;;; ---------------------------------------------------------------------------
;;; The GPU renderer's geometry, without a GPU
;;; ---------------------------------------------------------------------------
;;
;; The drawing half of cf.render.gles2 needs a driver, and its frames are compared
;; against pixman's by scripts/render-equivalence.lisp.  What a driver cannot answer is
;; whether the numbers fed to it are the right ones: clip space, texture coordinates
;; through the seam's transform table, scissor rectangles in GL's bottom-up space, and a
;; readback that has to be reversed and byte-swapped to mean the same thing the pixman
;; renderer's octets mean.  Those are pure functions, so they are tested here, on a
;; machine with no GPU at all.

(deftest the-cache-gives-back-what-it-has-not-drawn-recently
  ;; The texture cache lives until its buffer dies unless something bounds it, and what a
  ;; bound costs is one texture of a buffer that comes back: it is re-read whole.  Which
  ;; textures may go is the part no frame can show, so it is a pure function of (age, size,
  ;; budget, pass) and is tested here, without a GPU: a cache entry is a (BUFFER .
  ;; SHM-TEXTURE) pair, and only its size and its use age matter to the policy.
  (flet ((cache (used)
           ;; 10x25 pixels is 1000 bytes, so a budget can be stated in whole textures.
           (cons 'buffer (gles2:make-shm-texture 0 10 25 0 used))))
    (labels ((victims (entries budget pass)
               (gles2:shm-cache-victims entries budget pass))
             (ages (entries)
               (mapcar (lambda (entry) (gles2:shm-texture-used (cdr entry))) entries)))
      (multiple-value-bind (chosen total)
          (victims (list (cache 1) (cache 2) (cache 9) (cache 10)) 4000 10)
        (ok (null chosen) "a cache inside its budget gives nothing back")
        (ok (= 4000 total) "and costs what its four textures cost"))
      ;; 4000 bytes of cache, 2500 allowed: the two oldest go, in that order, and the
      ;; two used in this pass and the one before it stay.
      (multiple-value-bind (chosen total)
          (victims (list (cache 1) (cache 2) (cache 9) (cache 10)) 2500 10)
        (ok (equal '(1 2) (ages chosen)) "the oldest use goes first")
        (ok (= 2000 total) "until the cache fits the budget"))
      ;; The working set is never touched, however small the budget: a bound that
      ;; re-reads every visible buffer every frame costs more than it saves.
      (multiple-value-bind (chosen total)
          (victims (list (cache 10) (cache 10) (cache 10)) 1 10)
        (ok (null chosen) "a pass's own working set is not evicted, even over budget")
        (ok (= 3000 total) "so the total can be larger than the budget"))
      ;; The pass that is starting has used nothing yet, so an entry from two passes
      ;; back is the newest thing that may go.
      (multiple-value-bind (chosen total)
          (victims (list (cache 8) (cache 9) (cache 10)) 0 10)
        (ok (equal '(8) (ages chosen)) "only what is older than the last pass goes")
        (ok (= 2000 total) "and the two kept entries are the two recent ones"))
      ;; Degenerate budgets are answers, not errors: with nothing allowed, everything
      ;; outside the working set goes -- and the entry from the pass before this one is
      ;; part of the working set, whatever the budget says.
      (multiple-value-bind (chosen total)
          (victims (list (cache 1) (cache 3) (cache 5)) 0 6)
        (ok (equal '(1 3) (ages chosen)) "a budget of zero keeps only the last pass's use")
        (ok (= 1000 total) "and reports what the working set still costs"))
      (multiple-value-bind (chosen total)
          (victims nil 1024 1)
        (ok (and (null chosen) (zerop total)) "an empty cache is inside any budget")))))

(deftest a-device-rectangle-becomes-clip-space-corners-with-y-up
  (let ((positions (gles2:quad-positions 10 20 10 10 100 100)))
    (flet ((close-to (expected)   ; single floats, so compare within rounding
             (loop for i below 8
                   always (< (abs (- (aref positions i) (aref expected i))) 1e-5))))
      (ok (close-to #(-0.8 0.6 -0.6 0.6 -0.8 0.4 -0.6 0.4))
          "x maps to -1..1 left to right, y maps to 1..-1 top down")))
  (ok (equalp #(-1.0 1.0 1.0 1.0 -1.0 -1.0 1.0 -1.0)
              (gles2:quad-positions 0 0 100 100 100 100))
      "the whole target is the whole clip square, in triangle-strip order"))

(deftest texture-coordinates-come-from-the-seams-transform-table
  (ok (equalp #(0.0 0.0 1.0 0.0 0.0 1.0 1.0 1.0)
              (gles2:quad-texcoords 8 8 8 8 0))
      "an untransformed 1:1 draw uses the whole texture")
  (ok (equalp #(1.0 0.0 1.0 1.0 0.0 0.0 0.0 1.0)
              (gles2:quad-texcoords 8 8 8 8 1))
      "90 counter-clockwise: the top-left corner reads the buffer's top-right")
  (ok (equalp #(1.0 1.0 0.0 1.0 1.0 0.0 0.0 0.0)
              (gles2:quad-texcoords 8 8 8 8 2))
      "180: the first corner reads the buffer's last pixel")
  (ok (equalp #(1.0 0.0 0.0 0.0 1.0 1.0 0.0 1.0)
              (gles2:quad-texcoords 8 8 8 8 4))
      "flipped: the x axis is the one that reverses"))

(deftest a-clip-region-becomes-scissor-rectangles-bottom-up
  (let ((region (render:make-region)))
    (unwind-protect
         (progn
           (render:region-add region 10 40 20 20)     ; bottom half: inside
           (render:region-add region 90 0 20 10)      ; off the right edge: clamped
           (render:region-add region 200 200 5 5)     ; entirely outside: dropped
           (ok (equal '((90 40 10 10) (10 0 20 10))
                      (gles2:scissor-rects region 100 50))
               "GL's y origin is the bottom row, and outside rectangles are gone")
           (render:region-clear region)
           (ok (null (gles2:scissor-rects region 100 50))
               "an empty clip is no scissor rectangles at all, which means draw nothing"))
      (render:destroy-region region))))

(deftest a-readback-is-flipped-and-byte-swapped-to-mean-what-pixman-means
  ;; GL returns rows bottom-up and bytes R,G,B,A; the compositor's octets are
  ;; top-down 0xAARRGGBB words, which little-endian stores as B,G,R,A.
  (cffi:with-foreign-object (pixels :unsigned-char 16)
    ;; Two rows of two pixels: (1,2,3,4) and (5,6,7,8) in the top row,
    ;; (9,10,11,12) and (13,14,15,16) in the bottom one -- as GL would hand them
    ;; back, so the bottom row comes first in memory.
    (loop for index below 16
          do (setf (cffi:mem-aref pixels :unsigned-char index) (1+ index)))
    (let ((octets (gles2:rgba-bytes-to-argb pixels 2 2)))
      ;; GL's (R,G,B,A) = (9,10,11,12) is the compositor's 0xAARRGGBB = 0x0C090A0B.
      (ok (= #x0C090A0B (word-at octets 0))
          "the first output word is the top-left pixel, alpha from A, B and R swapped")
      (ok (= #x100D0E0F (word-at octets 4))
          "and the second is the top-right")
      (ok (= #x04010203 (word-at octets 8))
          "the row that GL sent first is the compositor's last: the bottom row")
      (ok (= #x08050607 (word-at octets 12))
          "and its last pixel")))
  (ok (equal '(0.5019608 0.2509804 0.1254902 1.0)
             (multiple-value-list (gles2:premultiplied-components #xFF804020)))
      "a premultiplied colour keeps its channels where GL wants them: no division"))

(deftest a-scanout-target-is-drawn-the-other-way-up
  ;; A framebuffer object this renderer owns is read back by GL (bottom row first) and the
  ;; readback reverses it, so clip +1 is the frame's top.  A target over a dma-buf is read
  ;; by the CRTC as memory, whose first row is the top and which GL calls window y = 0 --
  ;; so clip -1 is its top.  Getting this backwards draws a correct frame upside down.
  (ok (equalp #(-1.0 1.0 1.0 1.0 -1.0 -1.0 1.0 -1.0)
              (gles2:quad-positions 0 0 100 100 100 100 :flip-y t))
      "a target we read back ourselves puts the frame's top at clip +1")
  (ok (equalp #(-1.0 -1.0 1.0 -1.0 -1.0 1.0 1.0 1.0)
              (gles2:quad-positions 0 0 100 100 100 100 :flip-y nil))
      "a scanout target puts it at clip -1, because its memory runs the other way")
  (let ((region (render:make-region)))
    (unwind-protect
         (progn
           (render:region-add region 10 40 20 10)
           (ok (equal '((10 0 20 10)) (gles2:scissor-rects region 100 50 :flip-y t))
               "and its scissor rectangles are flipped to match")
           (ok (equal '((10 40 20 10)) (gles2:scissor-rects region 100 50 :flip-y nil))
               "while a scanout target's scissor is the device rectangle itself"))
      (render:destroy-region region))))

(deftest a-dumb-buffers-fourcc-is-what-its-depth-says
  ;; The kernel's dumb-buffer interface takes a depth and a bits-per-pixel and no
  ;; format; ADDFB turns the *pair* into one.  24/32 is XRGB8888, whose fourth byte
  ;; is padding -- a scanout buffer, where an alpha channel would be a lie -- and
  ;; 32/32 is ARGB8888, whose fourth byte is the pointer's transparency.  The second
  ;; half is what a cursor plane needs and what a "dumb buffers are XRGB8888" rule would
  ;; make impossible to get right.
  (flet ((fourcc-of (depth)
           (cf.backend.drm:dumb-buffer-fourcc
            (make-instance 'cf.backend.drm:dumb-buffer
                           :device nil :width 8 :height 8 :bits-per-pixel 32
                           :depth depth :handle 1 :pitch 32 :size 256))))
    (ok (= #x34325258 (fourcc-of 24))
        "a 24-bit-depth dumb buffer is XRGB8888: the alpha byte is padding")
    (ok (= #x34325241 (fourcc-of 32))
        "and a 32-bit-depth one is ARGB8888: the alpha byte means something")))

;;; ---------------------------------------------------------------------------
;;; Only visible change is damage
;;; ---------------------------------------------------------------------------
;;
;; A client that animates under an opaque window repaints itself sixty times a second and
;; none of it reaches the screen.  Counting that as the frame's change makes every frame a
;; whole-window composite of the window on top, taken from a buffer that window may be
;; painting in place at the time: a flash of the window above, one refresh long.  The frame
;; log showed it -- 220 frames painting a whole 806x563 window while the only client change
;; was a 216x216 box under it -- so these two tests are the rule.

(defun damage-of (previous current)
  (let ((region (render:make-region)))
    (unwind-protect
         (progn (scene:scene-damage-between previous current region)
                (render:region-rectangles region))
      (render:destroy-region region))))

(deftest a-clients-damage-under-an-opaque-window-is-not-a-change
  (let* ((lower-node (list :lower))
         (upper-node (list :upper))
         (lower (scene::%make-draw-item
                 :node lower-node :kind :rect :x 10 :y 10 :width 20 :height 20
                 :colour #xFF00FF00 :opaque '((10 10 20 20))
                 :damage '((10 10 20 20))))
         (upper (scene::%make-draw-item
                 :node upper-node :kind :rect :x 0 :y 0 :width 40 :height 40
                 :colour #xFF0000FF :opaque '((0 0 40 40)))))
    (ok (null (damage-of (list lower upper) (list lower upper)))
        "an animation nobody can see is not the frame's change")
    (ok (equal (damage-of (list upper) (list upper))
               nil)
        "and the window on top, which changed nothing, contributes nothing either")))

(deftest a-clients-damage-is-a-change-exactly-where-it-shows
  (let* ((lower-node (list :lower))
         (upper-node (list :upper))
         (lower (scene::%make-draw-item
                 :node lower-node :kind :rect :x 10 :y 10 :width 20 :height 20
                 :colour #xFF00FF00 :opaque '((10 10 20 20))
                 :damage '((10 10 20 20))))
         ;; The top window covers the left half of the animation, so its right half
         ;; is the part a person can see.
         (upper (scene::%make-draw-item
                 :node upper-node :kind :rect :x 0 :y 0 :width 20 :height 40
                 :colour #xFF0000FF :opaque '((0 0 20 40)))))
    (ok (equal '((20 10 10 20)) (damage-of (list lower upper) (list lower upper)))
        "the visible half is the change: x 20..30 of the 10..30 animation")))

;;; ---------------------------------------------------------------------------
;;; A screenshot of a padded target is a picture, not a shear
;;; ---------------------------------------------------------------------------
;;
;; A scanout buffer's pitch belongs to the driver, so TARGET-OCTETS-COPY has to return
;; width * 4 * height bytes: the PNG writer reads them as packed rows, and a stride-sized
;; copy would be a picture sheared by the padding -- four pixels a row for the sixteen
;; bytes the fake card pads with.  No card on this machine pads at 3840x2160, which is
;; exactly why a diagnostic that only works on packed memory is worth a test.

(deftest a-padded-targets-octets-are-packed-rows
  (let* ((width 4)
         (height 3)
         (stride (+ (* width 4) 16))          ; the fake card's padding, in bytes
         (size (* stride height))
         (memory (cffi:foreign-alloc :unsigned-char :count size)))
    (unwind-protect
         (let ((target (render:make-target-over-pointer memory width height :stride stride)))
           (unwind-protect
                (progn
                  ;; One recognisable value per pixel: (row * 10 + column).
                  (dotimes (row height)
                    (dotimes (column width)
                      (setf (render:target-pixel target column row)
                            (+ (* row 10) column))))
                  (let ((octets (render:target-octets-copy target)))
                    (ok (= (* width 4 height) (length octets))
                        "width * 4 * height bytes: the padding is not part of the picture")
                    (flet ((pixel (column row)
                             (let ((at (* 4 (+ (* row width) column))))
                               (logior (aref octets at) (ash (aref octets (+ at 1)) 8)
                                       (ash (aref octets (+ at 2)) 16)
                                       (ash (aref octets (+ at 3)) 24)))))
                      (ok (loop for row below height
                                always (loop for column below width
                                             always (= (+ (* row 10) column)
                                                       (pixel column row))))
                          "and every pixel is where it was drawn, not shifted by the pitch"))))
             (render:destroy-target target)))
      (cffi:foreign-free memory))))
