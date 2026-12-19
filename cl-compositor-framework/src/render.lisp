;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The renderer seam: the interface between a scene and whatever draws it.
;;;;
;;;; A compositor draws a scene into a target.  This package defines both sides of
;;;; that call: a renderer owns what it takes to draw (a device and a GL context
;;;; for the GPU renderer, nothing for the reference pixman one), and a target is
;;;; one drawable surface with a renderer behind it, a size and a stride in device
;;;; pixels, and whatever the renderer keeps to write into it.
;;;;
;;;; Two renderers implement the seam.  The pixman renderer is the reference and
;;;; defines correct output for the test suite; the GLES2 renderer draws the same
;;;; scene through textures and framebuffers.  Everything the two must agree about
;;;; is decided here, once: the geometry of a scaled or rotated buffer, the meaning
;;;; of a clip, the colour of a fill, and which buffer kinds can be drawn.  A
;;;; drawing bug is then either a renderer's own bug or a disagreement this file
;;;; failed to prevent.
;;;;
;;;; Regions live here as well.  A region is a set of rectangles, and it is the
;;;; currency of where to draw: the damage a frame owes, the clip an item is drawn
;;;; through, and the area an opaque surface hides.  Both renderers consume those
;;;; rectangles, so the set algebra has one implementation and libpixman is this
;;;; package's only dependency.

(in-package #:cl-user)

(in-package #:cf.render)

;;; ---------------------------------------------------------------------------
;;; The library
;;; ---------------------------------------------------------------------------
;;
;; libpixman is loaded here and nowhere else.  The reference renderer uses it to
;; draw and the seam uses it for regions, so one load serves both.

(cffi:define-foreign-library libpixman
  (:unix (:or "libpixman-1.so.0" "libpixman-1.so")))

(cffi:use-foreign-library libpixman)

;;; ---------------------------------------------------------------------------
;;; Regions: damage and clip
;;; ---------------------------------------------------------------------------
;;
;; A pixman region is a set of rectangles that pixman keeps normalised (unioned,
;; sorted, merged, emptied), and it is the currency of everything that decides where
;; to draw: the damage a frame has to repaint, the clip an item is drawn through, and
;; the area an opaque surface hides from the surfaces under it.
;;
;; pixman_region32_t is a box (four int32s) and a pointer to its rectangle array, so
;; the Lisp side holds one address and pixman owns everything behind it.  The
;; accessors below are the whole interface; the struct is never read field by field.

(cffi:defcstruct pixman-region32
  (x1 :int32) (y1 :int32) (x2 :int32) (y2 :int32)
  (data :pointer))

(cffi:defcfun ("pixman_region32_init" %region-init) :void
  (region :pointer))

(cffi:defcfun ("pixman_region32_init_rect" %region-init-rect) :void
  (region :pointer) (x :int) (y :int) (width :unsigned-int) (height :unsigned-int))

(cffi:defcfun ("pixman_region32_fini" %region-fini) :void
  (region :pointer))

(cffi:defcfun ("pixman_region32_clear" %region-clear-foreign) :void
  (region :pointer))

(cffi:defcfun ("pixman_region32_union" %region-union-foreign) :pointer
  (destination :pointer) (a :pointer) (b :pointer))

(cffi:defcfun ("pixman_region32_union_rect" %region-union-rect-foreign) :pointer
  (destination :pointer) (source :pointer)
  (x :int) (y :int) (width :unsigned-int) (height :unsigned-int))

(cffi:defcfun ("pixman_region32_intersect" %region-intersect-foreign) :pointer
  (destination :pointer) (a :pointer) (b :pointer))

(cffi:defcfun ("pixman_region32_intersect_rect" %region-intersect-rect-foreign) :pointer
  (destination :pointer) (source :pointer)
  (x :int) (y :int) (width :unsigned-int) (height :unsigned-int))

(cffi:defcfun ("pixman_region32_subtract" %region-subtract-foreign) :pointer
  (destination :pointer) (a :pointer) (b :pointer))

(cffi:defcfun ("pixman_region32_copy" %region-copy-foreign) :pointer
  (destination :pointer) (source :pointer))

(cffi:defcfun ("pixman_region32_translate" %region-translate-foreign) :void
  (region :pointer) (x :int) (y :int))

(cffi:defcfun ("pixman_region32_not_empty" %region-not-empty) :int
  (region :pointer))

(cffi:defcfun ("pixman_region32_n_rects" %region-n-rects) :int
  (region :pointer))

(cffi:defcfun ("pixman_region32_rectangles" %region-rectangles-foreign) :pointer
  (region :pointer) (n :pointer))

(cffi:defcfun ("pixman_region32_extents" %region-extents-foreign) :pointer
  (region :pointer))

(defstruct (region (:constructor %make-region (pointer)))
  ;; A region is one allocation that pixman may resize behind it; the Lisp object
  ;; is the address and nothing else.  Every function below takes regions, never
  ;; bare pointers, so the address never leaks into the scene.
  (pointer (cffi:null-pointer) :type cffi:foreign-pointer))

(defun make-region (&key (x 0) (y 0) (width 0) (height 0))
  "Make a region: the empty region, or the single WIDTH x HEIGHT rectangle at X, Y.

X and Y default to 0, and a zero WIDTH or HEIGHT produces the empty region.  The
rectangle is set with INIT-RECT, which initialises the region as well as setting it;
calling INIT first would allocate a rectangle block that INIT-RECT replaces and
leaks.  Returns the new region."
  (let* ((pointer (cffi:foreign-alloc '(:struct pixman-region32)))
         (region (%make-region pointer)))
    (if (and (plusp width) (plusp height))
        (%region-init-rect pointer x y width height)
        (%region-init pointer))
    region))

(defun destroy-region (region)
  "Free REGION's rectangles and the region structure, and return NIL.

A second call is a no-op, so releasing a region twice is safe."
  (let ((pointer (region-pointer region)))
    (unless (cffi:null-pointer-p pointer)
      (%region-fini pointer)
      (cffi:foreign-free pointer)
      (setf (region-pointer region) (cffi:null-pointer))))
  nil)

(declaim (inline region-pointer-or-nil))
(defun region-pointer-or-nil (region)
  (and region (region-pointer region)))

(defun region-clear (region)
  "Remove every rectangle from REGION and return it."
  (%region-clear-foreign (region-pointer region))
  region)

(defun region-empty-p (region)
  "True when REGION is NIL or covers no pixels."
  (or (null region)
      (zerop (%region-not-empty (region-pointer region)))))

(defconstant +region-int-max+ (1- (expt 2 31))
  "The largest coordinate a pixman box can hold: 32-bit signed.")

(defconstant +region-int-min+ (- (expt 2 31)))

(defun region-add (region x y width height)
  "Add a WIDTH x HEIGHT rectangle at X, Y to REGION and return REGION.

A rectangle with zero width or height adds nothing, which is the right answer for a
client that damages no pixels.  A rectangle outside pixman's signed 32-bit range adds
nothing either: a pixman box is two 32-bit signed corners, and a reversed or wrapped
box is what pixman logs as `Invalid rectangle passed'.  Callers clip to their surface
or target first; this is the one place that guarantees every rectangle reaching pixman
can be represented."
  (when (and (plusp width) (plusp height)
             (<= +region-int-min+ x +region-int-max+)
             (<= +region-int-min+ y +region-int-max+)
             (<= (+ x width) +region-int-max+)
             (<= (+ y height) +region-int-max+))
    (%region-union-rect-foreign (region-pointer region) (region-pointer region)
                                x y width height))
  region)

(defun region-add-box (region box)
  "Add BOX, a (X Y WIDTH HEIGHT) list, to REGION and return REGION."
  (region-add region (first box) (second box) (third box) (fourth box)))

(defun region-union (into a b)
  "Set INTO to the union of A and B and return INTO.  INTO may be A or B."
  (%region-union-foreign (region-pointer into) (region-pointer a) (region-pointer b))
  into)

(defun region-intersect (into a b)
  "Set INTO to A intersected with B and return INTO.  INTO may be A or B."
  (%region-intersect-foreign (region-pointer into) (region-pointer a) (region-pointer b))
  into)

(defun region-subtract (into a b)
  "Set INTO to A minus B and return INTO.  INTO may be A or B; pixman handles the alias."
  (%region-subtract-foreign (region-pointer into) (region-pointer a) (region-pointer b))
  into)

(defun region-copy (into from)
  "Set INTO to a copy of FROM and return INTO."
  (%region-copy-foreign (region-pointer into) (region-pointer from))
  into)

(defun region-intersect-rect (into from x y width height)
  "Set INTO to FROM intersected with the WIDTH x HEIGHT rectangle at X, Y, and return
INTO.

The same representability rule as REGION-ADD applies: a rectangle pixman cannot hold
leaves INTO empty."
  (if (and (plusp width) (plusp height)
           (<= +region-int-min+ x +region-int-max+)
           (<= +region-int-min+ y +region-int-max+)
           (<= (+ x width) +region-int-max+)
           (<= (+ y height) +region-int-max+))
      (%region-intersect-rect-foreign (region-pointer into) (region-pointer from)
                                      x y width height)
      (region-clear into))
  into)

(defun region-set-rect (region x y width height)
  "Set REGION to the single WIDTH x HEIGHT rectangle at X, Y and return REGION."
  (region-clear region)
  (region-add region x y width height))

(defun region-translate (region dx dy)
  "Move every rectangle of REGION by DX, DY and return it."
  (%region-translate-foreign (region-pointer region) dx dy)
  region)

(defun region-rectangles (region)
  "REGION as a list of (X Y WIDTH HEIGHT) rectangles, or NIL when it is empty.

The rectangles are read straight out of pixman's array, four int32 per box, so no box
structure has to be declared: each box holds x1, y1, x2 and y2, and the rectangle's
width and height are derived from those corners."
  (if (region-empty-p region)
      '()
      (cffi:with-foreign-object (count :int)
        (let ((pointer (%region-rectangles-foreign (region-pointer region) count))
              (n (cffi:mem-ref count :int)))
          (loop for index below n
                for base = (* index 4)
                collect (list (cffi:mem-aref pointer :int32 base)
                              (cffi:mem-aref pointer :int32 (+ base 1))
                              (- (cffi:mem-aref pointer :int32 (+ base 2))
                                 (cffi:mem-aref pointer :int32 base))
                              (- (cffi:mem-aref pointer :int32 (+ base 3))
                                 (cffi:mem-aref pointer :int32 (+ base 1)))))))))

(defun region-area (region)
  "The pixel area REGION covers, and the number of rectangles it is made of.

Returns two values.  The area is the sum of the rectangles, which distinguishes a
whole-output repaint from a small update; REGION-BOUNDS answers a different question,
the smallest single rectangle that contains the region.  The frame log prints the
area for that reason."
  (let ((area 0) (count 0))
    (dolist (rect (region-rectangles region))
      (destructuring-bind (x y width height) rect
        (declare (ignore x y))
        (incf area (* width height))
        (incf count)))
    (values area count)))

(defun region-bounds (region)
  "The smallest rectangle containing REGION, as (X Y WIDTH HEIGHT), or NIL when the
region is empty."
  (unless (region-empty-p region)
    (let ((extents (%region-extents-foreign (region-pointer region))))
      (let ((x1 (cffi:mem-aref extents :int32 0))
            (y1 (cffi:mem-aref extents :int32 1))
            (x2 (cffi:mem-aref extents :int32 2))
            (y2 (cffi:mem-aref extents :int32 3)))
        (list x1 y1 (- x2 x1) (- y2 y1))))))

;;; ---------------------------------------------------------------------------
;;; Transforms: buffer scale, and the eight buffer transforms
;;; ---------------------------------------------------------------------------
;;
;; A surface's buffer is drawn into a rectangle whose size the scene decides: a
;; client that drew at buffer scale 2 supplies twice the pixels of its surface, and
;; an output at scale 2 wants twice the pixels of a layout coordinate.  The ratio
;; between the two is what a renderer has to apply; how it applies it is its own
;; business.  Pixman calls the result a transform and maps *destination* to *source*,
;; so the matrices below read backwards at first glance; a GL renderer calls the same
;; numbers a scale and a texture-coordinate flip.
;;
;; The eight wl_output.transform values are the protocol's: 90, 180 and 270 are
;; counter-clockwise rotations of the buffer contents, and the `flipped' family is a
;; flip around a vertical axis followed by the rotation
;; (protocols/wayland/wayland.xml, wl_output.transform).  The unit suite asserts all
;; eight matrices against the protocol's words, and the render gate checks them again
;; against rendered pixels on a real client's buffer, so the table is checked against
;; both the specification and the screen and serves both renderers.

(defun buffer-display-size (buffer-width buffer-height transform)
  "The size a BUFFER-WIDTH x BUFFER-HEIGHT buffer occupies once TRANSFORM is applied.

Returns width and height as two values.  A quarter turn (an odd TRANSFORM) swaps the
axes; every other transform keeps them."
  (if (oddp transform)
      (values buffer-height buffer-width)
      (values buffer-width buffer-height)))

(defun transform-matrix (buffer-width buffer-height display-width display-height transform)
  "Nine numbers, row-major, mapping a destination point to a source point.

BUFFER-WIDTH and BUFFER-HEIGHT are the buffer's pixels, DISPLAY-WIDTH and
DISPLAY-HEIGHT the rectangle the buffer is drawn into, and TRANSFORM one of the eight
wl_output.transform values.  Returns the matrix as a list of nine numbers: the first
six satisfy sx = a*dx + b*dy + tx and sy = c*dx + d*dy + ty, and the last three
complete the third row so that pixman can take the list unchanged.

For a rotated transform the buffer and the display rectangle disagree by a swap,
which is why both sizes are arguments rather than one being derived from the other."
  (let ((w buffer-width) (h buffer-height)
        (dw (max 1 display-width)) (dh (max 1 display-height)))
    (multiple-value-bind (a b tx c d ty)
        (ecase transform
          ;; Each case is sx = a*dx + b*dy + tx, sy = c*dx + d*dy + ty.
          (0 (values (/ w dw) 0 0 0 (/ h dh) 0))
          (1 (values 0 (- (/ w dh)) w (/ h dw) 0 0))          ; 90 CCW
          (2 (values (- (/ w dw)) 0 w 0 (- (/ h dh)) h))     ; 180
          (3 (values 0 (/ w dh) 0 (- (/ h dw)) 0 h))         ; 270 CCW
          (4 (values (- (/ w dw)) 0 w 0 (/ h dh) 0))         ; flipped
          (5 (values 0 (/ w dh) 0 (/ h dw) 0 0))             ; flipped 90
          (6 (values (/ w dw) 0 0 0 (- (/ h dh)) h))         ; flipped 180
          (7 (values 0 (- (/ w dh)) w (- (/ h dw)) 0 h)))    ; flipped 270
      (list a b tx c d ty 0 0 1))))

;;; ---------------------------------------------------------------------------
;;; Client buffers: the facts both renderers must agree about
;;; ---------------------------------------------------------------------------
;;
;; A client hands us its pixels in one of two forms: bytes in a wl_shm pool, which the
;; renderer reads in place or uploads, or a dma-buf, which the GPU imports as an
;; EGLImage.  Everything above the renderer -- the scene's placement, the opaque
;; optimisation, the damage arithmetic -- needs the same three facts from either form:
;; how big it is, whether it has alpha, and whether it can be drawn right now.  Those
;; questions are generics because the answer is a property of the buffer's kind; a
;; `typecase' in the scene would have to learn every future kind.

(defgeneric buffer-pixel-width (buffer)
  (:documentation "BUFFER's width in its own pixels, as opposed to layout coordinates."))

(defgeneric buffer-pixel-height (buffer)
  (:documentation "BUFFER's height in its own pixels."))

(defgeneric buffer-opaque-p (buffer)
  (:documentation
   "True when BUFFER has no alpha channel whose values mean anything.

An XRGB buffer's fourth byte is undefined, so it is drawn with blending off: its
pixels hide whatever is beneath them, and blending an alpha the client never wrote
would produce a colour nobody asked for."))

(defgeneric buffer-drawable-p (buffer)
  (:documentation
   "True when BUFFER's pixels can be read right now.

A buffer is drawable when it has not been destroyed, has a positive size, and its
pixels are still addressable: a pool still mapped for wl_shm, a successful import for
a dma-buf.  The protocol's state machine refuses every other state, but a buffer can
outlive the mapping that gave it a pointer for a moment, and a snapshot must not be
the thing that follows it there."))

(defmethod buffer-pixel-width ((buffer wayland.server:shm-buffer))
  (wayland.server:shm-buffer-width buffer))

(defmethod buffer-pixel-height ((buffer wayland.server:shm-buffer))
  (wayland.server:shm-buffer-height buffer))

(defmethod buffer-opaque-p ((buffer wayland.server:shm-buffer))
  "True for XRGB8888, whose fourth byte is undefined.  ARGB8888 is premultiplied and
so has alpha."
  (= (wayland.server:shm-buffer-format buffer) 1))

(defmethod buffer-drawable-p ((buffer wayland.server:shm-buffer))
  "Whether BUFFER's shared-memory pixels can be read right now.

A destroyed wl_buffer is still drawable while a surface shows it: the protocol keeps
the pixels alive for as long as the surface's current buffer is unreplaced, and the
pool stays mapped while any buffer points into it.  The question is therefore the
server's own -- BUFFER-USABLE-P, which shm answers with the buffer's retained state --
and not the resource id's.

Asking the resource instead is not a narrower answer, it is a *hole* in the screen: the
scene builds a draw item for anything usable, and that item's opaque rectangle removes
the background from everything it covers, so a buffer the scene believes in and the
renderer refuses leaves the pixels neither painted nor repaired.  A wallpaper surface
that attached a one-pixel buffer to learn its configure and then destroyed it, which is
what a shell that has not loaded its picture yet sends, covers the whole output that
way; every strip vacated by a window moving kept the pixels of the frame before it,
until a lock screen hid the surface and the background was painted there again."
  (and buffer
       (wayland.server:buffer-usable-p buffer)
       (plusp (buffer-pixel-width buffer))
       (plusp (buffer-pixel-height buffer))
       (let ((pool (wayland.server:shm-buffer-pool buffer)))
         (and pool (wayland.server:shm-pool-mapping pool) t))))

;;; ---------------------------------------------------------------------------
;;; A client's dma-buf
;;; ---------------------------------------------------------------------------
;;
;; The buffer type linux-dmabuf creates.  It is a wl_buffer like a shm buffer, with
;; the same release and lifetime rules; its pixels live in GPU memory that belongs to
;; somebody else and have to be imported once per renderer.  Only a GPU can make that
;; import, so the renderer owns it; this file stores it as an opaque object and
;; creates it through a generic the renderer implements.

(defstruct (dmabuf-plane (:constructor make-dmabuf-plane (fd offset stride modifier)))
  (fd -1 :type fixnum)
  (offset 0 :type integer)
  (stride 0 :type integer)
  (modifier 0 :type integer))

(defclass dmabuf-buffer (wayland.server:resource)
  ((width :initarg :width :initform 0 :accessor dmabuf-buffer-width)
   (height :initarg :height :initform 0 :accessor dmabuf-buffer-height)
   (fourcc :initarg :fourcc :initform 0 :accessor dmabuf-buffer-fourcc)
   (modifier :initarg :modifier :initform 0 :accessor dmabuf-buffer-modifier)
   (flags :initarg :flags :initform 0 :accessor dmabuf-buffer-flags)
   ;; One per plane, in plane order.  This stack supports the single-plane 32-bit
   ;; formats, so the list has one entry; multi-plane and YUV formats wait for a
   ;; conversion shader and are not advertised.
   (planes :initarg :planes :initform nil :accessor dmabuf-buffer-planes)
   (opaque-p :initarg :opaque-p :initform nil :accessor dmabuf-buffer-opaque-p)
   ;; (RENDERER . IMPORT), one entry per renderer that has imported the buffer.  A
   ;; buffer is imported once and drawn many times, and the alist shape allows a
   ;; compositor that swaps renderers.
   (imports :initform nil :accessor dmabuf-buffer-imports)
   ;; Set by a create_immed whose import failed: the client then holds a wl_buffer
   ;; that cannot be drawn, which the protocol allows the server to hand back with a
   ;; `failed' event instead of disconnecting a client that merely guessed wrong.
   (failed-p :initform nil :accessor dmabuf-buffer-failed-p)
   (in-use-p :initform nil :accessor dmabuf-buffer-in-use-p)
   (released-p :initform t :accessor dmabuf-buffer-released-p)
   ;; How many surfaces show these pixels.  A client may destroy its wl_buffer
   ;; resource while the surface still shows the picture; the planes and the
   ;; renderer's import must stay alive until the last surface moves on.  FINISHED-P
   ;; says the resources have really been released, so finish runs once.
   (retained :initform 0 :type integer :accessor dmabuf-buffer-retained)
   (finished-p :initform nil :accessor dmabuf-buffer-finished-p))
  (:documentation
   "A wl_buffer whose pixels are dma-buf planes rather than shared memory.

WIDTH, HEIGHT, FOURCC and MODIFIER describe the pixels, and PLANES says where they
are.  OPAQUE-P is the format's answer: an XRGB-style format has no usable alpha.
IMPORTS is where each renderer stores its own opaque import object, made once and
reused."))

(defmethod buffer-pixel-width ((buffer dmabuf-buffer))
  (dmabuf-buffer-width buffer))

(defmethod buffer-pixel-height ((buffer dmabuf-buffer))
  (dmabuf-buffer-height buffer))

(defmethod wayland.server:buffer-pixel-size ((buffer dmabuf-buffer))
  "A dma-buf's dimensions, for protocol code that checks a viewport source."
  (values (dmabuf-buffer-width buffer) (dmabuf-buffer-height buffer)))

(defmethod buffer-opaque-p ((buffer dmabuf-buffer))
  (dmabuf-buffer-opaque-p buffer))

(defmethod buffer-drawable-p ((buffer dmabuf-buffer))
  (and buffer
       (wayland.server:buffer-usable-p buffer)
       (plusp (dmabuf-buffer-width buffer))
       (plusp (dmabuf-buffer-height buffer))
       (plusp (length (dmabuf-buffer-imports buffer)))))

;;; ---------------------------------------------------------------------------
;;; The other direction: a surface rectangle in the buffer's own pixels
;;; ---------------------------------------------------------------------------
;;
;; TRANSFORM-MATRIX maps a point of the rectangle a buffer is drawn into back onto the
;; buffer's pixels, which is what both renderers need in order to draw.  A client's
;; damage is stated in surface-local coordinates, which are layout coordinates, so the
;; same table also answers which buffer rectangle a damaged surface rectangle covers.
;; One table gives both answers, which is what lets damage update a renderer's copy of
;; the pixels without the two disagreeing.

(defun surface-rect-to-buffer-rect (rect layout-width layout-height
                                    buffer-width buffer-height transform)
  "RECT, in surface-local coordinates, as a rectangle in the buffer's pixels.

RECT is (X Y WIDTH HEIGHT).  LAYOUT-WIDTH and LAYOUT-HEIGHT are the surface's size in
layout coordinates (its buffer's size after the transform, divided by the buffer
scale), which is the space a client's damage is stated in.  BUFFER-WIDTH and
BUFFER-HEIGHT are the buffer's own pixels, and TRANSFORM is one of the eight
wl_output.transform values.  Returns (X Y WIDTH HEIGHT) clipped to the buffer; the
width is 0 for a rectangle that falls entirely outside it.

A quarter turn maps a rectangle to a rectangle, so mapping two corners is enough.
They are rounded *outwards*: covering a pixel too many costs a texel of upload, while
missing one leaves a stale pixel on screen for as long as the buffer lives."
  (destructuring-bind (x y width height) rect
    (let ((matrix (transform-matrix buffer-width buffer-height
                                    layout-width layout-height transform)))
      (destructuring-bind (a b tx c d ty &rest _) matrix
        (declare (ignore _))
        (flet ((source-x (dx dy) (+ (* a dx) (* b dy) tx))
               (source-y (dx dy) (+ (* c dx) (* d dy) ty)))
          (let* ((far-x (source-x (+ x width) (+ y height)))
                 (far-y (source-y (+ x width) (+ y height)))
                 (near-x (source-x x y))
                 (near-y (source-y x y))
                 (left (min buffer-width (max 0 (floor (min near-x far-x)))))
                 (top (min buffer-height (max 0 (floor (min near-y far-y)))))
                 (right (min buffer-width (ceiling (max near-x far-x))))
                 (bottom (min buffer-height (ceiling (max near-y far-y)))))
            (list left top (max 0 (- right left)) (max 0 (- bottom top)))))))))

(defun buffer-rect-to-surface-rect (rect layout-width layout-height
                                    buffer-width buffer-height transform)
  "RECT, in the buffer's own pixels, as a rectangle in surface-local coordinates.

RECT is (X Y WIDTH HEIGHT) in the buffer's coordinate system, which is what
wl_surface.damage_buffer carries: unaffected by the buffer scale and the buffer
transform.  LAYOUT-WIDTH and LAYOUT-HEIGHT are the rectangle the buffer is drawn
into -- the surface's layout size, or the viewport destination -- and TRANSFORM one
of the eight wl_output.transform values.  Returns (X Y WIDTH HEIGHT) in surface-local
coordinates, rounded outwards and clipped to the layout rectangle.

This is SURFACE-RECT-TO-BUFFER-RECT's inverse, built from the same table and by
inverting the affine map, so the two directions cannot disagree about a buffer scale
or a transform.  The translation matters as much as the rotation: a quarter turn puts
the buffer's origin in a corner rather than at the surface's origin, and a damage
rectangle that ignored that would repaint the wrong part of the window."
  (destructuring-bind (x y width height) rect
    (let ((matrix (transform-matrix buffer-width buffer-height
                                    layout-width layout-height transform)))
      (destructuring-bind (a b tx c d ty &rest _) matrix
        (declare (ignore _))
        (let ((det (- (* a d) (* b c))))
          (when (zerop det)
            (return-from buffer-rect-to-surface-rect (list 0 0 0 0)))
          (flet ((surface-x (sx sy) (/ (- (* d (- sx tx)) (* b (- sy ty))) det))
                 (surface-y (sx sy) (/ (- (* a (- sy ty)) (* c (- sx tx))) det)))
            (let* ((far-x (surface-x (+ x width) (+ y height)))
                   (far-y (surface-y (+ x width) (+ y height)))
                   (near-x (surface-x x y))
                   (near-y (surface-y x y))
                   (left (min layout-width (max 0 (floor (min near-x far-x)))))
                   (top (min layout-height (max 0 (floor (min near-y far-y)))))
                   (right (min layout-width (ceiling (max near-x far-x))))
                   (bottom (min layout-height (ceiling (max near-y far-y)))))
              (list left top (max 0 (- right left)) (max 0 (- bottom top))))))))))

(defgeneric note-buffer-damage (buffer surface damage)
  (:documentation
   "Tell BUFFER that DAMAGE, a list of surface-local rectangles, has changed.

A compositor calls this when a surface commits.  The damage a client reports is the
only statement anyone makes about its pixels between two draws, so a renderer that has
copied those pixels somewhere else has no other way to learn what to re-read.  The
default method does nothing, which is correct for a renderer that reads the client's
mapping fresh every frame.")
  (:method (buffer surface damage)
    (declare (ignore buffer surface damage))
    nil))

;;; ---------------------------------------------------------------------------
;;; Renderers
;;; ---------------------------------------------------------------------------
;;
;; A renderer is the object a target is made from, and a class rather than a symbol
;; because it is a resource: the reference renderer owns nothing, while a GPU renderer
;; owns a device and a context that have to be given back.  A caller that holds the
;; object can ask it to release them.

(defclass renderer ()
  ((name :initarg :name :initform "renderer" :reader renderer-name)
   (description :initarg :description :initform nil :reader renderer-description))
  (:documentation
   "Something that turns a target and a scene into pixels.

NAME is a short string for logs and tests (`pixman', `gles2').  DESCRIPTION is one
sentence for a person.  A renderer that holds device resources owns their teardown;
the reference renderer holds none."))

(defvar *reference-renderer* nil
  "The renderer a caller means when it does not name one.

The reference renderer installs itself here when it loads, because this package cannot
instantiate a renderer it does not know about.  A session with a GPU renderer passes
that renderer explicitly; every other session draws through this one.")

(defun reference-renderer ()
  "Return the reference renderer.

Signals an error when no reference renderer has been loaded."
  (or *reference-renderer*
      (error "no reference renderer is loaded (load cf.render.pixman)")))

(defgeneric dmabuf-buffer-import (renderer buffer)
  (:documentation
   "RENDERER's import of BUFFER, created on first use, or NIL when there is none.

An import is the renderer's own object: an EGLImage and a texture for the GPU
renderer, nothing for a renderer that cannot sample a dma-buf.  The default method
returns NIL, and ADVERTISE-DMABUF-P asks the same question before offering the
global.")
  (:method ((renderer renderer) (buffer dmabuf-buffer))
    (declare (ignore renderer buffer))
    nil))

(defgeneric release-dmabuf-buffer-import (renderer buffer)
  (:documentation
   "Free RENDERER's import of BUFFER.

The default method does nothing, so a second call, or a renderer that never imported
the buffer, is a no-op.")
  (:method ((renderer renderer) (buffer dmabuf-buffer))
    (declare (ignore renderer buffer))
    nil))

(defgeneric release-buffer-texture (renderer buffer)
  (:documentation
   "Free RENDERER's copy of BUFFER's pixels, if it keeps one.

A GPU renderer keeps a texture per buffer; the reference renderer composites straight
out of the client's mapping and keeps none.  RELEASE-BUFFER-CACHES walks the buffer's
list of renderer entries and calls this for each of them.")
  (:method ((renderer renderer) buffer)
    (declare (ignore renderer buffer))
    nil))

(defgeneric release-buffer-caches (buffer)
  (:documentation
   "Free every renderer's copy of BUFFER's pixels.

For a dma-buf that is one EGLImage and one texture per renderer; for a shared-memory
buffer it is a texture.  Two kinds of copy share one lifetime, and this is the only
moment at which either can be given back.")
  (:method ((buffer dmabuf-buffer))
    (dolist (entry (copy-list (dmabuf-buffer-imports buffer)))
      (release-dmabuf-buffer-import (car entry) buffer))
    (setf (dmabuf-buffer-imports buffer) nil)
    nil)
  (:method ((buffer wayland.server:shm-buffer))
    (dolist (entry (copy-list (wayland.server:shm-buffer-caches buffer)))
      (release-buffer-texture (car entry) buffer))
    (setf (wayland.server:shm-buffer-caches buffer) nil)
    nil)
  (:method (buffer)
    (declare (ignore buffer))
    nil))

(defgeneric renderer-dmabuf-p (renderer)
  (:documentation
   "True when RENDERER can import a client's dma-buf and draw it.

ADVERTISE-DMABUF-P asks this before offering zwp_linux_dmabuf_v1: a pixman session
that offered the global would promise an import it cannot perform.")
  (:method ((renderer renderer)) nil))

(defgeneric renderer-dmabuf-formats (renderer)
  (:documentation
   "The (FOURCC . MODIFIERS) pairs RENDERER can import, as the driver answered.

A format with no importable modifier is a pair whose MODIFIERS is empty, which
linux-dmabuf's feedback reports with DRM_FORMAT_MOD_INVALID; that is a different
statement from not offering the format at all.  A renderer with no import path
returns NIL, so the protocol layer cannot advertise a format the renderer would
refuse.")
  (:method ((renderer renderer)) nil))


;;; ---------------------------------------------------------------------------
;;; Targets
;;; ---------------------------------------------------------------------------
;;
;; A target is a rectangle of device pixels plus the renderer's own way of writing
;; into it.  The size and stride belong to the seam because damage arithmetic, cursor
;; placement and readback all need them and must not depend on which renderer made the
;; target.  The pixels belong to the renderer: a pixman target is memory, and a GL
;; target is a framebuffer object.

(defclass render-target ()
  ((renderer :initarg :renderer :reader target-renderer)
   (width :initarg :width :reader target-width)
   (height :initarg :height :reader target-height)
   (stride :initarg :stride :reader target-stride))
  (:documentation
   "A drawable rectangle: WIDTH x HEIGHT device pixels, STRIDE bytes per row.

The renderer that made it is part of it, because every drawing call dispatches on the
target.  There is one way to draw into a target, and it is the way its own renderer
knows."))

(defgeneric make-render-target (renderer width height)
  (:documentation
   "A cleared WIDTH x HEIGHT target whose pixels RENDERER owns and will free.

Returns the new target.  This is the primitive; MAKE-TARGET is the convenience that
names the reference renderer for you."))

(defgeneric make-render-target-over-mapping (renderer pointer width height &key stride)
  (:documentation
   "A target over memory somebody else owns and keeps alive.

POINTER is a foreign pointer to STRIDE x HEIGHT bytes, WIDTH and HEIGHT are the
target's size in device pixels, and RENDERER draws into it.  The pixels are neither
copied nor freed: DESTROY-TARGET releases only the renderer's view of them, and the
caller keeps POINTER valid for as long as the target is drawn into."))

(defun make-target (width height &key (renderer (reference-renderer)))
  "A cleared WIDTH x HEIGHT target, drawn by RENDERER, which defaults to the reference
renderer.  Returns the new target."
  (make-render-target renderer width height))

(defun make-target-over-pointer (pointer width height &key (stride (* width 4))
                                                        (renderer (reference-renderer)))
  "A target over POINTER, WIDTH x HEIGHT device pixels, with STRIDE bytes per row
(4 x WIDTH by default).

RENDERER draws into it and defaults to the reference renderer.  Returns the new
target."
  (make-render-target-over-mapping renderer pointer width height :stride stride))

(defgeneric flush-target (target)
  (:documentation
   "Make everything drawn into TARGET visible to whatever reads it next.

For a pixman target this is nothing, because the pixels are memory and a fill wrote
them.  For a GPU target it is a fence: the driver may still be executing the frame
when the call returns, and a scanout buffer is read by the *CRTC*, so a frame that has
not reached memory is a torn or stale screen.  A frame that is only read back through
the renderer needs no flush; a frame that is flipped does."))

;;; ---------------------------------------------------------------------------
;;; What a frame cost the *card*
;;; ---------------------------------------------------------------------------
;;
;; A frame has two costs, measured by different clocks.  The compositor's own is CPU
;; time, which DRAW-MS counts and a frame log's DRAW= reports.  The other is the GPU's:
;; the microseconds between the first and the last command the card executes for that
;; frame, which no number on this side of the driver can infer.  The renderer asks for
;; it with a timer query when the driver has one (GL_EXT_disjoint_timer_query in
;; GLES2), and the answer arrives one or two frames late, because waiting for a query
;; would stall the pipeline it is measuring.  A frame line therefore reports the most
;; recent *completed* measurement.  A renderer that cannot ask returns NIL and nothing
;; is printed: a measured absence is honest, while a made-up GPU time is worse than
;; none.

(defgeneric begin-gpu-timing (renderer)
  (:documentation
   "Start measuring the GPU time of the frame about to be drawn.

A frame calls this before its first draw and END-GPU-TIMING afterwards.  The default
method does nothing, which is correct for a renderer whose driver has no timer query.")
  (:method ((renderer renderer)) nil))

(defgeneric end-gpu-timing (renderer)
  (:documentation
   "Stop measuring this frame's GPU time and harvest any completed older query.

Returns the number of seconds of the most recently completed measurement, or NIL when
none has completed yet; the caller of a fresh measurement therefore gets the previous
frame's number.")
  (:method ((renderer renderer)) nil))

(defgeneric gpu-frame-seconds (renderer)
  (:documentation
   "The most recent completed GPU measurement, in seconds, or NIL when there is none.

The one-frame lag is the price of BEGIN-GPU-TIMING not stalling the pipeline.")
  (:method ((renderer renderer)) nil))

(defgeneric gpu-timing-available-p (renderer)
  (:documentation
   "True when RENDERER can measure the card's time, as opposed to only the CPU's.

A startup line uses this to explain a frame log with no `gpu=': either the driver has
no timer query or the compositor never asked it, and the two are different diagnoses.")
  (:method ((renderer renderer)) nil))

(defgeneric destroy-target (target)
  (:documentation "Give TARGET's resources back and return NIL.  A second call is a no-op."))

(defgeneric target-octets-copy (target)
  (:documentation
   "TARGET's pixels as a Lisp octet vector.

Screenshots, thumbnails and tests use this; the render path draws into the target's
own memory instead."))

(defgeneric target-pixel (target x y)
  (:documentation
   "The premultiplied 0xAARRGGBB pixel at X, Y of TARGET, and its SETF.

A debugging and test accessor rather than a render path: pixman reads the word out of
memory, and a GPU target answers with a one-pixel readback at that cost.  It exists
because a frame's correctness is judged in pixels, and `ask the target' is the same
question of either renderer."))

(defgeneric (setf target-pixel) (argb target x y)
  (:documentation "Set one pixel of TARGET; see TARGET-PIXEL."))

(defgeneric target-set-clip (target region)
  (:documentation
   "Draw only inside REGION until the clip is cleared; NIL means everywhere.

The renderer copies the region, so the caller may reuse its own as soon as this
returns.  The scene's per-item clips rely on that copy; a renderer that kept the
pointer would be a use-after-free waiting for a frame boundary."))

(defgeneric target-clear-clip (target)
  (:documentation "Remove TARGET's clip so that drawing covers the whole target again."))

(defgeneric copy-target-region (source target region)
  (:documentation
   "Copy REGION of SOURCE into the same place in TARGET, pixel for pixel.

This is the primitive a two-buffer backend uses to repair the frames one buffer
missed: the other buffer holds exactly that frame, with pixels that were committed
when whoever painted them said so.  It is a copy and not a composite: nothing is read
out of a client's buffer, which is the point, because a client that paints in place
(Emacs uses one shm buffer for thousands of frames) would otherwise be read at a
moment it did not choose, and a sample taken mid-paint is a one-refresh flash of that
window.

SOURCE and TARGET must be the same size and must agree about which row is first,
because REGION is the source and destination rectangle at once; a renderer whose pair
disagrees returns NIL instead of drawing the frame upside down.  The copy ignores
TARGET's clip and takes REGION as its own, because its caller repairs a region rather
than drawing an item."))

(defparameter +blur-kernel-weights+
  (vector 1/256 8/256 28/256 56/256 70/256 56/256 28/256 8/256 1/256)
  "The nine taps of the separable blur both renderers apply, summing to one.

The weights are Pascal's row eight, which is four passes of a three-tap box blur: smooth
enough to read as a blur at any radius and cheap enough that the GLES2 shader can unroll
it without a texture-heavy Gaussian.")

(defun blur-step (radius)
  "The pixel spacing between two taps of a blur whose RADIUS is RADIUS device pixels.

Zero or less is zero, which means no blur.  Otherwise the four steps either side of the
centre span the radius, rounded to whole pixels so the two renderers sample the same
texels."
  (if (<= radius 0)
      0
      (max 1 (round radius 4))))

(defun blur-kernel (radius)
  "Return the offsets and weights of the blur kernel for RADIUS device pixels.

Two values: a list of nine integer offsets in pixels, symmetric about zero, and the
weight vector in +BLUR-KERNEL-WEIGHTS+ order.  The offsets are STEP times -4..4, and
STEP is BLUR-STEP.  A radius of zero answers NIL offsets, which a caller reads as "no
blur"."
  (let ((step (blur-step radius)))
    (if (zerop step)
        (values nil nil)
        (values (loop for k from -4 to 4 collect (* k step))
                +blur-kernel-weights+))))

(defun blur-padding (radius)
  "How many device pixels a blur of RADIUS reaches beyond the shape it samples."
  (let ((step (blur-step radius)))
    (* 4 step)))

(defun scale-colour-opacity (argb opacity)
  "ARGB premultiplied by OPACITY, a number from 0 to 1.

The colour is already premultiplied, so every channel is scaled alike and the result
stays premultiplied.  An opacity of one leaves the value as it was, which keeps the
common path allocation-free and exact."
  (if (or (not (realp opacity)) (>= opacity 1))
      argb
      (let ((clamped (max 0.0 (min 1.0 opacity))))
        (flet ((channel (shift)
                 (round (* (ldb (byte 8 shift) argb) clamped))))
          (logior (ash (channel 24) 24)
                  (ash (channel 16) 16)
                  (ash (channel 8) 8)
                  (channel 0))))))

(defgeneric fill-target (target argb)
  (:documentation
   "Fill TARGET with a premultiplied 0xAARRGGBB colour, through its clip.

An opaque colour is written exactly rather than blended.  A partial repaint sets the
clip to its damage and calls this, so only the damaged rectangles change."))

(defgeneric fill-rect (target x y width height argb &key opacity)
  (:documentation
   "Fill the WIDTH x HEIGHT rectangle at X, Y of TARGET with a premultiplied 0xAARRGGBB
colour.

A rectangle hanging off the edge is drawn as much as fits, and a degenerate one draws
nothing.  Both are the seam's contract rather than one renderer's detail: a window
dragged past the edge goes through exactly this call.  OPACITY, defaulting to one,
multiplies the colour and alpha together for a node whose animation fades it."))

(defgeneric fill-rounded-rect (target x y width height radius argb &key opacity)
  (:documentation
   "Fill the WIDTH x HEIGHT rectangle at X, Y of TARGET with rounded corners of RADIUS.

RADIUS is in device pixels and is clamped to half the rectangle's shorter side, so a
radius larger than the shape is a capsule rather than an error.  A radius of zero is the
square rectangle FILL-RECT draws, and both renderers take that path, so a frame with no
corner rounding is pixel-for-pixel what it was before rounding existed.  A rectangle
hanging off the edge is drawn as much as fits.  OPACITY is as for FILL-RECT.

The default method draws the square: a renderer that has no rounded primitive answers
the seam's contract as closely as it can rather than refusing to draw.")
  (:method (target x y width height radius argb &key (opacity 1.0))
    (declare (ignore radius))
    (fill-rect target x y width height argb :opacity opacity)))

(defgeneric stroke-rounded-rect (target x y width height radius thickness argb
                                &key opacity)
  (:documentation
   "Stroke the WIDTH x HEIGHT rectangle at X, Y of TARGET inside a band of THICKNESS.

The band follows the rounded rectangle's outline, RADIUS device pixels, and lies inside
it: the outer boundary is the rounded rectangle itself and the inner boundary is the same
shape inset by THICKNESS.  A thickness of zero draws nothing and one at least half the
shorter side fills the shape.  This is the border of a frame, drawn as one shape rather
than four rectangles, because four rectangles cannot round a corner.  OPACITY is as for
FILL-RECT.

The default method draws four rectangles, which is the same border with square corners;
a renderer without a rounded primitive keeps a visible border rather than none.")
  (:method (target x y width height radius thickness argb &key (opacity 1.0))
    (when (plusp thickness)
      (let* ((limit (floor (min width height) 2))
             (opacity opacity)
             (argb argb))
        (if (>= thickness limit)
            (fill-rect target x y width height argb :opacity opacity)
            (progn
              (fill-rect target x y width thickness argb :opacity opacity)
              (fill-rect target x (- (+ y height) thickness) width thickness argb
                         :opacity opacity)
              (fill-rect target x (+ y thickness) thickness
                         (- height (* 2 thickness)) argb :opacity opacity)
              (fill-rect target (- (+ x width) thickness) (+ y thickness) thickness
                         (- height (* 2 thickness)) argb :opacity opacity)))))))

(defgeneric composite-buffer (target buffer &key x y width height transform filter opacity
                                                   clip-rounded color-transform)
  (:documentation
   "Draw a client's wl_shm BUFFER into the WIDTH x HEIGHT rectangle at X, Y.

X and Y default to 0.  WIDTH and HEIGHT default to the buffer's own size, the 1:1
case, so the ratio between them and the buffer is the client's buffer scale.
TRANSFORM is a wl_output.transform value and FILTER is :NEAREST or :BILINEAR.  OPACITY,
defaulting to one, multiplies the result for a node an animation is fading.
CLIP-ROUNDED, when non-NIL, is a device-space rounded clip (X Y WIDTH HEIGHT TL TR BR BL)
whose corner radii are in device pixels; the buffer is drawn only inside that shape, with
the corners antialiased against the target, and parts outside its bounding rectangle are
not drawn.  COLOR-TRANSFORM, when non-NIL, is a COLOR-TRANSFORM mapping the buffer's
image description to the output's; both renderers apply the same transfer and gamut
conversion and tone-map into the output's luminance range.  Returns true when it drew,
and NIL for a buffer format the renderer cannot draw."))

(defgeneric composite-bitmap (target octets width height &key x y dest-width dest-height
                                                     filter opacity)
  (:documentation
   "Draw premultiplied ARGB8888 OCTETS over TARGET at X, Y.

The bitmap is composited OVER rather than copied with SRC, because it has transparent
pixels and what lies underneath must survive them; that is what a cursor needs.
WIDTH and HEIGHT are the bitmap's own size, and DEST-WIDTH and DEST-HEIGHT scale it.
FILTER is :NEAREST (the default) or :BILINEAR: a whole-number ratio is a pixel copy,
and a fractional one -- a 16-pixel arrow drawn into 24 on a 3/2 output, or the bitmap
font rastered at 2x and shown at 1.5x -- needs interpolation to stay even.  OPACITY is
as for FILL-RECT.
Returns true when it drew."))

(defgeneric blur-backdrop (target x y width height radius blur)
  (:documentation
   "Blur what is already drawn under the shape X, Y, WIDTH, HEIGHT of TARGET.

RADIUS is the shape's rounded-corner radius and BLUR the blur radius, both in device
pixels.  The pixels inside the rounded shape are replaced by a blurred copy of the
target as it stood before the call, and pixels outside it are left alone.  The caller
has already set TARGET's clip, so a damaged or covered region is not written outside its
clip.  A renderer without an offscreen pass does nothing, which leaves the backdrop sharp
rather than refusing to draw the window on top of it.")
  (:method (target x y width height radius blur)
    (declare (ignore target x y width height radius blur))
    nil))

(defgeneric fill-shadow-rect (target x y width height radius blur argb &key opacity)
  (:documentation
   "Draw a soft shadow around the rounded rectangle inset by BLUR in X, Y, WIDTH, HEIGHT.

X, Y, WIDTH and HEIGHT are the outer footprint including the blur; the shape itself is
that rectangle inset by BLUR on every side, with corner RADIUS, and its alpha falls off
over BLUR device pixels outside the outline.  ARGB is the premultiplied shadow colour and
OPACITY scales it as for FILL-RECT.  A blur of zero is the plain rounded rectangle.  The
default method draws the inner shape without the soft falloff, so a renderer with no
shadow primitive still shows a shadow rather than nothing.")
  (:method (target x y width height radius blur argb &key (opacity 1.0))
    (let ((inset (max 0 blur)))
      (fill-rounded-rect target (+ x inset) (+ y inset)
                         (- width (* 2 inset)) (- height (* 2 inset))
                         radius argb :opacity opacity))))

(defun mesh-triangles (columns rows)
  "Return the triangle index triples of a COLUMNS x ROWS grid of points.

Points are row-major, so the point at (col, row) is (+ (* row columns) col).
Each cell is split into two triangles by its diagonal; the result is a list of
(A B C) triples into the point sequence.  This is the one triangulation every mesh
renderer shares, so two renderers cannot disagree about which half of a cell a
pixel belongs to."
  (loop for row below (1- rows)
        append (loop for col below (1- columns)
                     for a = (+ (* row columns) col)
                     for b = (1+ a)
                     for c = (+ a columns)
                     for d = (1+ c)
                     collect (list a b c)
                     collect (list b d c))))

(defun mesh-bounds (points)
  "Return the device bounding box of POINTS as four values: X, Y, WIDTH, HEIGHT.

POINTS is the mesh's point sequence, each point a list (X Y U V).  A degenerate or
empty sequence answers zero sizes; callers drop those rather than drawing them."
  (if (null points)
      (values 0 0 0 0)
      (let ((min-x nil) (min-y nil) (max-x nil) (max-y nil))
        (loop for point across (if (vectorp points) points (coerce points 'vector))
              for x = (first point)
              for y = (second point)
              do (setf min-x (if min-x (min min-x x) x)
                       max-x (if max-x (max max-x x) x)
                       min-y (if min-y (min min-y y) y)
                       max-y (if max-y (max max-y y) y)))
        (let ((bx (floor min-x)) (by (floor min-y)))
          (values bx by (max 1 (ceiling (- max-x bx)))
                  (max 1 (ceiling (- max-y by))))))))

(defgeneric composite-bitmap-mesh (target octets source-width source-height
                                   columns rows points &key filter opacity)
  (:documentation
   "Draw premultiplied ARGB8888 OCTETS warped over the COLUMNS x ROWS mesh POINTS.

POINTS is row-major, one (X Y U V) per point: X and Y are destination device pixels and
U and V are source texture coordinates from 0 at the bitmap's top-left to 1 at its
bottom-right.  Each grid cell is two textured triangles, so the bitmap bends with the
mesh instead of being scaled into a bounding box.  FILTER is :NEAREST or :BILINEAR and
OPACITY multiplies the result as for COMPOSITE-BITMAP.  The renderer's target clip
bounds the draw, exactly as it does every other primitive.

The default method draws the unwarped bounding box through COMPOSITE-BITMAP, which is
the best a renderer with no mesh path can do without refusing the picture.")
  (:method (target octets source-width source-height columns rows points
            &key (filter :nearest) (opacity 1.0))
    (declare (ignore columns rows))
    (multiple-value-bind (x y width height) (mesh-bounds points)
      (and (plusp width) (plusp height)
           (composite-bitmap target octets source-width source-height
                             :x x :y y :dest-width width :dest-height height
                             :filter filter :opacity opacity)))))

(defgeneric fill-rounded-rect-mesh (target columns rows points width height
                                   radius thickness argb &key opacity)
  (:documentation
   "Draw a rounded rectangle or its border band through the COLUMNS x ROWS mesh POINTS.

WIDTH and HEIGHT are the undeformed shape's device size, RADIUS its corner radius and
THICKNESS zero for a filled shape or the band's width for a border; ARGB is the
premultiplied colour and OPACITY scales it as for FILL-RECT.  POINTS are row-major,
one (X Y U V) per point: X and Y are destination device pixels and U and V are the
point's rest position across the shape from 0 to 1, so the same rounded coverage a
flat shape computes is sampled while the lattice bends it.  The target's clip bounds
the draw.  The default method draws the unwarped bounding box through
STROKE-ROUNDED-RECT or FILL-ROUNDED-RECT, the best a renderer with no mesh path can
do without refusing the shape.")
  (:method (target columns rows points width height radius thickness argb
            &key (opacity 1.0))
    (declare (ignore columns rows))
    (multiple-value-bind (x y box-width box-height) (mesh-bounds points)
      (if (plusp thickness)
          (stroke-rounded-rect target x y box-width box-height radius thickness argb
                               :opacity opacity)
          (fill-rounded-rect target x y box-width box-height radius argb
                             :opacity opacity)))))

(defgeneric fill-shadow-mesh (target columns rows points width height radius blur argb
                             &key opacity)
  (:documentation
   "Draw a soft shadow through the COLUMNS x ROWS mesh POINTS.

POINTS is row-major, one (X Y U V) per point: X and Y are destination device pixels
of the deformed shadow footprint, and U and V are the point's rest position across
the footprint from 0 to 1.  WIDTH and HEIGHT are the undeformed footprint's device
size, RADIUS its corner radius and BLUR its falloff, as for FILL-SHADOW-RECT; the
shadow's signed-distance falloff is evaluated in rest space while the mesh bends
the footprint, so the soft edge follows the lattice instead of staying rectangular.

The default method draws the unwarped bounding box through FILL-SHADOW-RECT.")
  (:method (target columns rows points width height radius blur argb
            &key (opacity 1.0))
    (declare (ignore columns rows))
    (multiple-value-bind (x y box-width box-height) (mesh-bounds points)
      (fill-shadow-rect target x y box-width box-height radius blur argb
                        :opacity opacity))))

;;; ---------------------------------------------------------------------------
;;; Named effects: a shader and a CPU reference behind one name
;;; ---------------------------------------------------------------------------
;;
;; An effect is a named post-processing pass over a rectangle a frame has just drawn:
;; it reads the pixels already on the target, moves each one to a new place (or colours
;; it differently), and replaces the rectangle through the target's clip.  The seam owns
;; the registry because the same name must mean the same thing to the reference pixman
;; renderer and to GLES2; a compositor asks for `:wave` by name and never writes a shader.
;;
;; Each entry carries a GLSL ES 1.00 fragment shader and, for the reference renderer, a
;; Lisp function of the same UV warp.  A configuration may register a GLSL-only effect;
;; pixman has no shader compiler and leaves the picture unchanged for it, the same choice
;; blur makes for a renderer without an offscreen pass.  The built-in presets carry both
;; halves so the reference renderer and the GPU agree on what each name draws.
;;
;; The shader contract is deliberately small: `v_texcoord` runs from (0,0) at the
;; rectangle's top-left to (1,1) at its bottom-right; `uv_origin` and `uv_scale` map that
;; logical square to the sampler's actual texture coordinates; `progress` runs 0..1, with
;; 0 the identity and 1 the effect at full strength; `size` is the rectangle in device
;; pixels; `texel_size` is its reciprocal; and `texture_sampler` holds the pixels as they
;; were before the pass.  A fragment shader samples
;; `texture2D(texture_sampler, uv_origin + uv * uv_scale)` and writes a premultiplied
;; colour.

(defstruct (effect (:constructor %make-effect (name description glsl pixel-function)))
  "One named effect: what it is called, its shader and its CPU reference."
  name
  description
  glsl
  pixel-function)

(defvar *effect-registry* (make-hash-table :test #'eq)
  "Named effects, keyed by their normalised keyword name.")

(defun normalize-effect-name (name)
  "NAME -- a symbol or string -- as the keyword the registry keys on."
  (and name (intern (string-upcase (string name)) :keyword)))

(defun define-effect (name &key glsl pixel description)
  "Register the effect NAME with GLSL source and/or a CPU pixel function.

NAME is a symbol or string, normalised to a keyword.  GLSL, when given, is a GLSL ES
1.00 fragment shader following the contract at the top of this section; PIXEL, when
given, is a function of (U V PROGRESS WIDTH HEIGHT) returning the source UV to sample,
as two values.  A renderer uses PIXEL when it has no shader compiler and GLSL when it
does, so
an entry with both draws the same shape on both renderers.  DESCRIPTION is optional
prose for a configuration's help.  Defining an existing name replaces it and returns the
normalised keyword."
  (let ((key (normalize-effect-name name)))
    (unless key
      (error "an effect needs a name, not ~S" name))
    (when (and glsl (not (stringp glsl)))
      (error "effect ~S: :glsl must be a string or NIL, not ~S" name glsl))
    (when (and pixel (not (functionp pixel)))
      (error "effect ~S: :pixel must be a function or NIL, not ~S" name pixel))
    (setf (gethash key *effect-registry*)
          (%make-effect key (or description "") glsl pixel))
    key))

(defun find-effect (name)
  "The EFFECT called NAME, or NIL when no effect has that name."
  (let ((key (normalize-effect-name name)))
    (and key (gethash key *effect-registry*))))

(defun effect-names ()
  "Every registered effect name, sorted, as a list of keywords."
  (sort (loop for key being the hash-keys of *effect-registry* collect key)
        #'string< :key #'symbol-name))

(defun identity-effect-pixel (u v progress width height)
  "The identity warp: PROGRESS does not move (U, V)."
  (declare (ignore progress width height))
  (values u v))

(defun pixelate-effect-pixel (u v progress width height)
  "Block-quantise the picture by an amount that grows with PROGRESS."
  (let* ((cells (max 1d0 (floor (+ 1d0 (* progress (min width height) (/ 1d0 4d0))))))
         (cell-u (/ (+ (floor (* u cells)) 0.5d0) cells))
         (cell-v (/ (+ (floor (* v cells)) 0.5d0) cells)))
    (values (+ u (* progress (- cell-u u)))
            (+ v (* progress (- cell-v v))))))

(defun wave-effect-pixel (u v progress width height)
  "Slide each row horizontally by a sine wave whose amplitude grows with PROGRESS."
  (declare (ignore width height))
  (let ((shift (* progress 0.06d0 (sin (* v 6.2831853d0 3.0d0)))))
    (values (max 0d0 (min 1d0 (+ u shift))) v)))

(defun ripple-effect-pixel (u v progress width height)
  "Push pixels toward or away from the centre by a radial sine, scaled by PROGRESS."
  (declare (ignore width height))
  (let* ((du (- u 0.5d0))
         (dv (- v 0.5d0))
         (radius (sqrt (+ (* du du) (* dv dv))))
         (scale (+ 1d0 (* progress 0.18d0 (sin (* radius 36.0d0))))))
    (values (max 0d0 (min 1d0 (+ 0.5d0 (* du scale))))
            (max 0d0 (min 1d0 (+ 0.5d0 (* dv scale)))))))

(defun swirl-effect-pixel (u v progress width height)
  "Rotate pixels around the centre by an angle that falls off with radius."
  (declare (ignore width height))
  (let* ((du (- u 0.5d0))
         (dv (- v 0.5d0))
         (radius (sqrt (+ (* du du) (* dv dv))))
         (angle (* progress 3.0d0 (max 0d0 (- 1d0 (* radius 1.6d0)))))
         (cosine (cos angle))
         (sine (sin angle)))
    (values (max 0d0 (min 1d0 (+ 0.5d0 (- (* du cosine) (* dv sine)))))
            (max 0d0 (min 1d0 (+ 0.5d0 (+ (* du sine) (* dv cosine))))))))

(defparameter *none-effect-shader* "
precision mediump float;
varying vec2 v_texcoord;
uniform sampler2D texture_sampler;
uniform vec2 uv_origin;
uniform vec2 uv_scale;
void main() {
    gl_FragColor = texture2D(texture_sampler, uv_origin + v_texcoord * uv_scale);
}
")

(defparameter *pixelate-effect-shader* "
precision mediump float;
varying vec2 v_texcoord;
uniform sampler2D texture_sampler;
uniform vec2 uv_origin;
uniform vec2 uv_scale;
uniform vec2 size;
uniform float progress;
void main() {
    float cells = max(floor(1.0 + progress * min(size.x, size.y) / 4.0), 1.0);
    vec2 cell = (floor(v_texcoord * cells) + 0.5) / cells;
    vec2 uv = mix(v_texcoord, cell, progress);
    gl_FragColor = texture2D(texture_sampler, uv_origin + uv * uv_scale);
}
")

(defparameter *wave-effect-shader* "
precision mediump float;
varying vec2 v_texcoord;
uniform sampler2D texture_sampler;
uniform vec2 uv_origin;
uniform vec2 uv_scale;
uniform float progress;
void main() {
    float shift = progress * 0.06 * sin(v_texcoord.y * 6.2831853 * 3.0);
    vec2 uv = vec2(clamp(v_texcoord.x + shift, 0.0, 1.0), v_texcoord.y);
    gl_FragColor = texture2D(texture_sampler, uv_origin + uv * uv_scale);
}
")

(defparameter *ripple-effect-shader* "
precision mediump float;
varying vec2 v_texcoord;
uniform sampler2D texture_sampler;
uniform vec2 uv_origin;
uniform vec2 uv_scale;
uniform float progress;
void main() {
    vec2 d = v_texcoord - vec2(0.5);
    float r = length(d);
    float k = 1.0 + progress * 0.18 * sin(r * 36.0);
    vec2 uv = clamp(vec2(0.5) + d * k, 0.0, 1.0);
    gl_FragColor = texture2D(texture_sampler, uv_origin + uv * uv_scale);
}
")

(defparameter *swirl-effect-shader* "
precision mediump float;
varying vec2 v_texcoord;
uniform sampler2D texture_sampler;
uniform vec2 uv_origin;
uniform vec2 uv_scale;
uniform float progress;
void main() {
    vec2 d = v_texcoord - vec2(0.5);
    float r = length(d);
    float angle = progress * 3.0 * max(0.0, 1.0 - r * 1.6);
    float c = cos(angle);
    float s = sin(angle);
    vec2 uv = clamp(vec2(0.5) + vec2(d.x * c - d.y * s, d.x * s + d.y * c),
                    0.0, 1.0);
    gl_FragColor = texture2D(texture_sampler, uv_origin + uv * uv_scale);
}
")

(defparameter *builtin-effect-specs*
  (list (list :none "the identity pass" *none-effect-shader*
              #'identity-effect-pixel)
        (list :pixelate "quantise the picture into growing blocks"
              *pixelate-effect-shader* #'pixelate-effect-pixel)
        (list :wave "slide rows with a sine wave" *wave-effect-shader*
              #'wave-effect-pixel)
        (list :ripple "push pixels radially with a sine ripple"
              *ripple-effect-shader* #'ripple-effect-pixel)
        (list :swirl "twist the picture around its centre" *swirl-effect-shader*
              #'swirl-effect-pixel))
  "The effects the framework ships, as (NAME DESCRIPTION SHADER PIXEL-FUNCTION).")

(defun register-builtin-effects ()
  "Put the shipped effects back into the registry."
  (dolist (spec *builtin-effect-specs*)
    (destructuring-bind (name description shader pixel) spec
      (define-effect name :description description :glsl shader :pixel pixel)))
  nil)

(defun clear-custom-effects ()
  "Forget every effect a configuration registered, leaving the built-ins.

A reload resets the registry to the same shipped names rather than dropping them, so a
configuration file sees the presets it started with and its own DEFINE-EFFECT forms
register again as the file is read."
  (setf *effect-registry* (make-hash-table :test #'eq))
  (register-builtin-effects))

(register-builtin-effects)

(defgeneric apply-effect (target name x y width height &key progress)
  (:documentation
   "Apply the named effect NAME to the WIDTH x HEIGHT rectangle at X, Y of TARGET.

TARGET already holds the pixels the effect transforms; they are read as they stood
before the call and written back through TARGET's clip, so a damaged or covered region
is not written outside its clip.  PROGRESS runs 0..1: zero is the identity and one is
the effect at full strength.  The effect is resolved by name in the seam's registry; an
unknown name, an effect with no implementation for this renderer, or zero progress leaves
the pixels alone and returns NIL.  Returns true when the region was transformed.")
  (:method (target name x y width height &key (progress 1.0))
    (declare (ignore target name x y width height progress))
    nil))


;;; ---------------------------------------------------------------------------
;;; Colour transformation and tone mapping
;;; ---------------------------------------------------------------------------
;;
;; A client may attach a wp_image_description_v1 to its surface: the encoding the
;; pixels in its buffer are in.  An output has a description of its own, and the
;; renderer maps one to the other.  The common case -- sRGB on both sides -- is
;; the identity and takes none of this path.  When descriptions differ the seam
;; computes one COLOR-TRANSFORM: a 3x3 linear-light matrix from the source
;; primaries to the output primaries, both transfer curves, and the two luminance
;; ranges.  The CPU reference and the GLES2 shader implement the same equations,
;; so a frame drawn by either renderer agrees.
;;
;; The transfer functions are electrical-to-optical decoded to linear light
;; relative to each description's reference white.  Reference white is the
;; anchor: signal level reference_lum in the source maps to reference_lum in the
;; output, regardless of the two descriptions' different reference luminances.
;; For an SDR output whose maximum luminance equals its reference white this
;; leaves no headroom above reference white, so HDR content above it clips at
;; white; an HDR output with max_lum > reference_lum keeps that headroom and is
;; encoded through its own transfer function.  Gamut conversion is the
;; primaries matrix, computed from the protocol's CIE 1931 xy coordinates.

(defstruct (color-transform
            (:constructor %make-color-transform
                (source output matrix source-mode output-mode
                        source-gamma output-gamma source-ref source-max
                        output-ref output-max)))
  "How to map pixels from SOURCE's description to OUTPUT's description."
  source
  output
  ;; Row-major 3x3 linear-RGB matrix from source primaries to output primaries.
  matrix
  source-mode
  output-mode
  source-gamma
  output-gamma
  source-ref
  source-max
  output-ref
  output-max)

(defun color-mode-for-description (description)
  "Return (values MODE GAMMA) for transferring DESCRIPTION's signal values.

MODE is one of :SRGB, :POWER, :LINEAR, :PQ, :HLG or :WINDOWS-SCRGB.  GAMMA is the
exponent for :POWER and NIL otherwise."
  (let ((kind (wayland.server:color-description-kind description))
        (name (wayland.server:color-description-transfer-name description))
        (power (wayland.server:color-description-transfer-power description)))
    (cond
      ((eq kind :windows-scrgb) (values :windows-scrgb nil))
      ((eq name :compound-power-2-4) (values :srgb nil))
      ((eq name :ext-linear) (values :linear nil))
      ((eq name :gamma22) (values :power 2.2d0))
      ((eq name :gamma28) (values :power 2.8d0))
      ((eq name :bt1886) (values :power 2.4d0))
      ((eq name :st2084-pq) (values :pq nil))
      ((eq name :hlg) (values :hlg nil))
      ((and power (plusp power))
       (values :power (/ (coerce power 'double-float) 10000d0)))
      (t (values :linear nil)))))

(defun color-mode-integer (mode)
  "The shader's integer code for colour transfer MODE."
  (ecase mode
    (:srgb 0)
    (:power 1)
    (:linear 2)
    (:pq 3)
    (:hlg 4)
    (:windows-scrgb 5)))

(defun mat3-multiply (a b)
  "Multiply two row-major 3x3 matrices, returning a row-major list of nine doubles."
  (flet ((at (m r c) (nth (+ (* r 3) c) m)))
    (loop for r below 3 append
          (loop for c below 3 collect
                (+ (* (at a r 0) (at b 0 c))
                   (* (at a r 1) (at b 1 c))
                   (* (at a r 2) (at b 2 c)))))))

(defun mat3-inverse (m)
  "The inverse of row-major 3x3 matrix M, or NIL when M is singular."
  (flet ((at (r c) (nth (+ (* r 3) c) m)))
    (let* ((a (at 0 0)) (b (at 0 1)) (c (at 0 2))
           (d (at 1 0)) (e (at 1 1)) (f (at 1 2))
           (g (at 2 0)) (h (at 2 1)) (i (at 2 2))
           (det (+ (* a (- (* e i) (* f h)))
                   (* b (- (* f g) (* d i)))
                   (* c (- (* d h) (* e g))))))
      (when (zerop det)
        (return-from mat3-inverse nil))
      (let ((inv (/ 1d0 det)))
        (list (* inv (- (* e i) (* f h)))
              (* inv (- (* c h) (* b i)))
              (* inv (- (* b f) (* c e)))
              (* inv (- (* f g) (* d i)))
              (* inv (- (* a i) (* c g)))
              (* inv (- (* c d) (* a f)))
              (* inv (- (* d h) (* e g)))
              (* inv (- (* b g) (* a h)))
              (* inv (- (* a e) (* b d))))))))

(defun primaries-rgb-to-xyz (primaries)
  "The 3x3 row-major matrix taking linear RGB in PRIMARIES to CIE 1931 XYZ.

PRIMARIES is eight protocol integers: red x/y, green x/y, blue x/y, white x/y,
each multiplied by one million."
  ;; CIE 1931 XYZ primaries have y = 0 for two primaries, so the RGB-to-XYZ
  ;; matrix is the identity by definition rather than a ratio to compute.
  (when (equal primaries '(1000000 0 0 1000000 0 0 333333 333333))
    (return-from primaries-rgb-to-xyz
      (list 1d0 0d0 0d0 0d0 1d0 0d0 0d0 0d0 1d0)))
  (destructuring-bind (rx ry gx gy bx by wx wy) primaries
    (flet ((coord (value) (/ (coerce value 'double-float) 1000000d0)))
      (let* ((rx (coord rx)) (ry (coord ry))
             (gx (coord gx)) (gy (coord gy))
             (bx (coord bx)) (by (coord by))
             (wx (coord wx)) (wy (coord wy))
             ;; Normalised XYZ of each primary, with Y = 1.
             (xr (/ rx ry)) (yr 1d0) (zr (/ (- 1d0 rx ry) ry))
             (xg (/ gx gy)) (yg 1d0) (zg (/ (- 1d0 gx gy) gy))
             (xb (/ bx by)) (yb 1d0) (zb (/ (- 1d0 bx by) by))
             (white (list (/ wx wy) 1d0 (/ (- 1d0 wx wy) wy)))
             (p (list xr xg xb yr yg yb zr zg zb))
             (pinv (mat3-inverse p)))
        (unless pinv
          (error "colour primaries are singular: ~S" primaries))
        (let* ((sr (+ (* (nth 0 pinv) (first white))
                      (* (nth 1 pinv) (second white))
                      (* (nth 2 pinv) (third white))))
               (sg (+ (* (nth 3 pinv) (first white))
                      (* (nth 4 pinv) (second white))
                      (* (nth 5 pinv) (third white))))
               (sb (+ (* (nth 6 pinv) (first white))
                      (* (nth 7 pinv) (second white))
                      (* (nth 8 pinv) (third white)))))
          (list (* sr xr) (* sg xg) (* sb xb)
                (* sr yr) (* sg yg) (* sb yb)
                (* sr zr) (* sg zg) (* sb zb)))))))

(defun primaries-color-matrix (source-primaries output-primaries)
  "The row-major linear-RGB matrix from SOURCE-PRIMARIES to OUTPUT-PRIMARIES."
  (let ((source (primaries-rgb-to-xyz source-primaries))
        (output-inverse (mat3-inverse (primaries-rgb-to-xyz output-primaries))))
    (unless output-inverse
      (error "output colour primaries are singular: ~S" output-primaries))
    (mat3-multiply output-inverse source)))

(defun color-transform-for (source output)
  "The COLOR-TRANSFORM from SOURCE's description to OUTPUT's, or NIL if identical.

SOURCE and OUTPUT are COLOR-DESCRIPTION values, or NIL for the sRGB default.  Two
equal descriptions need no transform and answer NIL, which keeps every ordinary
frame on the renderer's fast path with byte-identical pixels."
  (let ((source (or source (wayland.server:color-description-srgb)))
        (output (or output (wayland.server:color-description-srgb))))
    (when (wayland.server:color-description-equal-p source output)
      (return-from color-transform-for nil))
    (multiple-value-bind (source-mode source-gamma) (color-mode-for-description source)
      (multiple-value-bind (output-mode output-gamma) (color-mode-for-description output)
        (let ((source-primaries (wayland.server:color-description-primaries source))
              (output-primaries (wayland.server:color-description-primaries output)))
          (%make-color-transform
           source output
           (primaries-color-matrix source-primaries output-primaries)
           source-mode output-mode
           source-gamma output-gamma
           (coerce (wayland.server:color-description-reference-lum source) 'double-float)
           (coerce (wayland.server:color-description-max-lum source) 'double-float)
           (coerce (wayland.server:color-description-reference-lum output) 'double-float)
           (coerce (wayland.server:color-description-max-lum output) 'double-float)))))))

(defun st2084-eotf (value)
  "SMPTE ST 2084 EOTF for a normalised signal VALUE in 0..1.

Returns relative luminance where 1 is 10000 cd/m2; the result is clamped to the
defined domain so an out-of-range code value has a finite answer."
  (let* ((v (max 0d0 (min 1d0 value)))
         (m1 (/ 2610d0 16384d0))
         (m2 (/ (* 2523d0 128d0) 4096d0))
         (c1 (/ 3424d0 4096d0))
         (c2 (/ (* 2413d0 32d0) 4096d0))
         (c3 (/ (* 2392d0 32d0) 4096d0))
         (p (expt v (/ 1d0 m2)))
         (numerator (max 0d0 (- p c1)))
         (denominator (max 1d-9 (- c2 (* c3 p)))))
    (expt (/ numerator denominator) (/ 1d0 m1))))

(defun st2084-oetf (luminance)
  "SMPTE ST 2084 inverse EOTF for normalised LUMINANCE (1 = 10000 cd/m2)."
  (let* ((y (max 0d0 luminance))
         (m1 (/ 2610d0 16384d0))
         (m2 (/ (* 2523d0 128d0) 4096d0))
         (c1 (/ 3424d0 4096d0))
         (c2 (/ (* 2413d0 32d0) 4096d0))
         (c3 (/ (* 2392d0 32d0) 4096d0))
         (p (expt y m1)))
    (expt (/ (+ c1 (* c2 p)) (+ 1d0 (* c3 p))) m2)))

(defun hlg-inverse-oetf (value)
  "ARIB STD-B67 / BT.2100 HLG inverse OETF for a signal VALUE in 0..1."
  (let ((v (max 0d0 (min 1d0 value))))
    (if (<= v 0.5d0)
        (/ (* v v) 3d0)
        (let ((a 0.17883277d0) (b 0.28466892d0) (c 0.55991073d0))
          (/ (+ (exp (/ (- v c) a)) b) 12d0)))))

(defun hlg-oetf (linear)
  "ARIB STD-B67 / BT.2100 HLG OETF for scene LINEAR in 0..1."
  (let ((l (max 0d0 (min 1d0 linear))))
    (if (<= l (/ 1d0 12d0))
        (sqrt (* 3d0 l))
        (let ((a 0.17883277d0) (b 0.28466892d0) (c 0.55991073d0))
          (+ (* a (log (- (* 12d0 l) b))) c)))))

(defun decode-color-transfer (value mode gamma reference-lum max-lum)
  "Decode signal VALUE through MODE to linear light relative to REFERENCE-LUM.

GAMMA is the power exponent for :POWER, REFERENCE-LUM the description's reference
white in cd/m2 and MAX-LUM its peak.  Returns a double-float."
  (let ((v (max 0d0 (min 1d0 (coerce value 'double-float)))))
    (case mode
      (:srgb
       (if (<= v 0.04045d0)
           (/ v 12.92d0)
           (expt (/ (+ v 0.055d0) 1.055d0) 2.4d0)))
      (:power (if (< value 0d0)
                  (- (expt (- v) gamma))
                  (expt v gamma)))
      (:linear v)
      (:pq (/ (* 10000d0 (st2084-eotf v)) reference-lum))
      (:hlg (/ (* max-lum (hlg-inverse-oetf v)) reference-lum))
      (:windows-scrgb (/ (* 80d0 v) reference-lum)))))

(defun encode-color-transfer (value mode gamma reference-lum max-lum)
  "Encode linear VALUE (relative to REFERENCE-LUM) through MODE to a signal 0..1."
  (let* ((v (coerce value 'double-float))
         (positive (max 0d0 v)))
    (case mode
      (:srgb
       (if (<= positive 0.0031308d0)
           (* positive 12.92d0)
           (- (* 1.055d0 (expt positive (/ 1d0 2.4d0))) 0.055d0)))
      (:power
       (if (< v 0d0)
           (- (expt (- v) (/ 1d0 gamma)))
           (expt positive (/ 1d0 gamma))))
      (:linear v)
      (:pq
       (let ((normalised (/ (* positive reference-lum) 10000d0)))
         (st2084-oetf (max 0d0 (min 1d0 normalised)))))
      (:hlg
       (hlg-oetf (max 0d0 (min 1d0 (/ (* positive reference-lum) max-lum)))))
      (:windows-scrgb (/ (* positive reference-lum) 80d0)))))

(defun transform-linear-colour (transform r g b)
  "Map linear RGB relative to the source reference white through TRANSFORM.

Returns three values: linear RGB relative to the output reference white, clamped
to the output's representable range."
  (let* ((m (color-transform-matrix transform))
         (rr (+ (* (nth 0 m) r) (* (nth 1 m) g) (* (nth 2 m) b)))
         (gg (+ (* (nth 3 m) r) (* (nth 4 m) g) (* (nth 5 m) b)))
         (bb (+ (* (nth 6 m) r) (* (nth 7 m) g) (* (nth 8 m) b)))
         (limit (/ (color-transform-output-max transform)
                   (color-transform-output-ref transform))))
    (flet ((clamp (v) (max 0d0 (min limit v))))
      (values (clamp rr) (clamp gg) (clamp bb)))))

(defun color-transform-signature (transform)
  "A value EQUAL can compare for TRANSFORM, or NIL when there is none."
  (when transform
    (list (color-transform-matrix transform)
          (color-transform-source-mode transform)
          (color-transform-output-mode transform)
          (color-transform-source-gamma transform)
          (color-transform-output-gamma transform)
          (color-transform-source-ref transform)
          (color-transform-source-max transform)
          (color-transform-output-ref transform)
          (color-transform-output-max transform))))

(defun transform-colour-tuple (r g b transform)
  "Transform straight linear RGB (R G B) through TRANSFORM; return three values."
  (let* ((source-mode (color-transform-source-mode transform))
         (source-gamma (color-transform-source-gamma transform))
         (output-mode (color-transform-output-mode transform))
         (output-gamma (color-transform-output-gamma transform))
         (sr (color-transform-source-ref transform))
         (sm (color-transform-source-max transform))
         (or-ref (color-transform-output-ref transform))
         (om (color-transform-output-max transform)))
    (let* ((lr (decode-color-transfer r source-mode source-gamma sr sm))
           (lg (decode-color-transfer g source-mode source-gamma sr sm))
           (lb (decode-color-transfer b source-mode source-gamma sr sm)))
      (multiple-value-bind (mr mg mb)
          (transform-linear-colour transform lr lg lb)
        (values (encode-color-transfer mr output-mode output-gamma or-ref om)
                (encode-color-transfer mg output-mode output-gamma or-ref om)
                (encode-color-transfer mb output-mode output-gamma or-ref om))))))

(defun transform-argb-pixel (argb transform)
  "Map one premultiplied 0xAARRGGBB pixel through TRANSFORM and return the result.

Transparent pixels stay transparent; the alpha channel is preserved and the
colour channels are un-premultiplied for the transfer functions and re-premultiplied
afterwards, rounded to the nearest 8-bit value."
  (let* ((alpha (ldb (byte 8 24) argb)))
    (if (zerop alpha)
        argb
        (let* ((a (/ (coerce alpha 'double-float) 255d0))
               (ri (/ (coerce (ldb (byte 8 16) argb) 'double-float) (* 255d0 a)))
               (gi (/ (coerce (ldb (byte 8 8) argb) 'double-float) (* 255d0 a)))
               (bi (/ (coerce (ldb (byte 8 0) argb) 'double-float) (* 255d0 a))))
          (multiple-value-bind (ro go bo)
              (transform-colour-tuple ri gi bi transform)
            (flet ((channel (v)
                     (max 0 (min 255 (round (* 255d0 a
                                              (max 0d0 (min 1d0 v))))))))
              (logior (ash alpha 24)
                      (ash (channel ro) 16)
                      (ash (channel go) 8)
                      (channel bo))))))))

(defun transform-colour-pixel (argb transform)
  "Alias for TRANSFORM-ARGB-PIXEL, for readers who spell colour with a u."
  (transform-argb-pixel argb transform))

(defgeneric renderer-begin-pass (renderer)
  (:documentation
   "Tell RENDERER that a pass of drawing is about to start on one of its targets.

This is the seam's one statement about *when*: the scene calls it exactly once per
call to SCENE-RENDER-ITEMS, so no backend can forget it.  A renderer that keeps
something between draws, such as a texture of a client's pixels, ages it here:
nothing the new pass draws can be older than the pass itself, which is the safety
property an eviction policy needs.

The default method does nothing, which is the truth for a renderer that keeps
nothing.  A caller never depends on the answer, so a renderer that ignores this is
correct, just unbounded.")
  (:method ((renderer renderer))
    (declare (ignore renderer))
    nil))
