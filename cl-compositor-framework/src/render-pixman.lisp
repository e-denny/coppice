;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The pixman renderer: CPU compositing through libpixman, and the reference
;;;; for what a frame is supposed to look like (docs/memory-and-rendering.md
;;;; §6-§7).
;;;;
;;;; Everything here is libpixman through CFFI: no EGL, no GPU.  A target is a
;;;; pixman image over foreign memory, never over a Lisp vector; a source is a
;;;; pixman image over a client's wl_shm buffer, read in place, so a frame of
;;;; shared-memory content copies nothing.  Drawing goes through pixman's own
;;;; fill and composite calls, which is what makes the target's clip region and
;;;; its edges pixman's business.
;;;;
;;;; This file implements `cf.render' for pixman, and that implementation is the
;;;; definition of correct: a golden test comparing a GPU frame against this one
;;;; is comparing the GPU against the renderer that settles what right means.
;;;; The file also holds the nearest-neighbour scaler the pointer uses to write
;;;; an image into a cursor picture at the size that picture is shown at.

(in-package #:cl-user)

(in-package #:cf.render.pixman)

;; The library is loaded by the seam, which needs it for regions.  The DEFCFUNs
;; below refer to that same loaded libpixman, so the seam and the renderer share
;; one library and one loader.

;;; ---------------------------------------------------------------------------
;;; pixman, by hand
;;; ---------------------------------------------------------------------------
;;
;; The format codes are pixman's `PIXMAN_FORMAT(bpp, type, a, r, g, b)' macro,
;; spelled out so the arithmetic can be checked against the header:
;;
;;   0x20028888 = (32 << 24) | (ARGB << 16) | (8 << 12) | (8 << 8) | (8 << 4) | 8
;;
;; a8r8g8b8 is what wl_shm calls ARGB8888 in memory: the 32-bit word is
;; 0xAARRGGBB, which little-endian stores as B, G, R, A.  Dropping the alpha byte
;; leaves x8r8g8b8, the opaque format whose x bits are undefined.

(defconstant +format-a8r8g8b8+ #x20028888)
(defconstant +format-x8r8g8b8+ #x20020888)
(defconstant +format-a8+ #x08018000)

(defconstant +op-src+ 1)
(defconstant +op-over+ 3)

(cffi:defcfun ("pixman_image_create_bits" %create-bits) :pointer
  (format :unsigned-int) (width :int) (height :int) (bits :pointer) (stride :int))

(cffi:defcfun ("pixman_image_unref" %image-unref) :int
  (image :pointer))

(cffi:defcfun ("pixman_image_composite32" %composite32) :void
  (op :unsigned-int)
  (source :pointer) (mask :pointer) (destination :pointer)
  (source-x :int) (source-y :int)
  (mask-x :int) (mask-y :int)
  (destination-x :int) (destination-y :int)
  (width :int) (height :int))

(defun pixman-format-for-shm (shm-format)
  "The pixman format code for a wl_shm format, or NIL for a format not drawn.

SHM-FORMAT is the wl_shm format enum: 0 is argb8888, whose pixels are
premultiplied, and 1 is xrgb8888, whose x bits are undefined.  Returns that
format code, and NIL for any other format."
  (declare (type integer shm-format))
  (cond ((= shm-format 0) +format-a8r8g8b8+)   ; argb8888, premultiplied
        ((= shm-format 1) +format-x8r8g8b8+)   ; xrgb8888, opaque
        (t nil)))

(defun op-for-shm-format (shm-format)
  "The pixman operator to draw a wl_shm format with.

SHM-FORMAT is the wl_shm format enum, where 1 is xrgb8888.  Returns +OP-SRC+ for
that opaque format and +OP-OVER+ for everything else, alpha included: SRC replaces
what is underneath, which an opaque source can do and a translucent one cannot.

Getting this the other way round is both slower and, for XRGB sources, wrong: the
x bits are undefined and OVER would blend them."
  (if (= shm-format 1) +op-src+ +op-over+))


;;; ---------------------------------------------------------------------------
;;; The renderer
;;; ---------------------------------------------------------------------------

(defclass pixman-renderer (renderer)
  ((rounded-masks :initform (make-hash-table :test #'equal)
                  :accessor renderer-rounded-masks)
   ;; Soft shadow masks, keyed by footprint size, radius and blur.  Separate from
   ;; the hard-edged rounded masks because a shadow's coverage is a falloff rather
   ;; than a boolean, and only the geometry decides it -- the colour is composited
   ;; through the mask exactly as a rounded rectangle's is.
   (shadow-masks :initform (make-hash-table :test #'equal)
                 :accessor renderer-shadow-masks)
   ;; Rounded client clip masks, keyed by the draw rectangle and the clip shape in
   ;; its coordinates, so moving a window reuses the mask it already has.
   (clip-masks :initform (make-hash-table :test #'equal)
               :accessor renderer-clip-masks))
  (:documentation
   "The reference renderer: libpixman over whatever memory it is handed.

It owns no device, no context and no pixels of its own, so there is nothing to
destroy when an instance goes away.  That is what lets it be the default a caller
does not have to name."))

(defun make-pixman-renderer ()
  "Make the reference renderer.

Returns a PIXMAN-RENDERER named \"pixman\" and described as \"libpixman, CPU
compositing\".  Targets made from it composite on the CPU, and it holds no device
or context that would need closing."
  (make-instance 'pixman-renderer
                 :name "pixman"
                 :description "libpixman, CPU compositing"))

;;; ---------------------------------------------------------------------------
;;; Targets
;;; ---------------------------------------------------------------------------
;;
;; The pixels live in foreign memory, never in a Lisp vector.  pixman keeps the
;; address for the image's whole life, and SBCL's GC may move a vector that has
;; been handed out as a SAP: a full GC between creating the target and drawing
;; turned every frame into background, silently.  A wl_shm mapping and a headless
;; target are therefore the same shape -- someone else's memory that nothing in
;; Lisp moves -- and readback copies.
;;
;; The size and the stride belong to the seam's RENDER-TARGET.  What belongs to
;; pixman is the image, the address, and whether this target is the one that has
;; to free it.

(defclass pixman-target (render-target)
  ((pointer :initarg :pointer :accessor target-pointer)
   (image :initarg :image :accessor target-image)
   ;; A copy of the clip region, for the CPU mesh path: pixman keeps its own copy,
   ;; but the mesh rasteriser walks pixels itself and needs the rectangles.
   (clip :initform nil :accessor target-clip)
   (clipped-p :initform nil :accessor target-clipped-p)
   ;; True only for a target that allocated its own pixels, so DESTROY-TARGET
   ;; knows whether freeing the pointer would free someone else's mapping.
   (owned-p :initarg :owned-p :initform nil :accessor target-owned-p))
  (:documentation
   "A pixman image over foreign memory, with the address it was made from.

WIDTH, HEIGHT and STRIDE are the seam's, in device pixels and bytes.  IMAGE is
the pixman image every draw goes through and POINTER the memory underneath it,
whose layout pixman takes over.  OWNED-P is true only for a target that allocated
POINTER itself, so a target over a mapping and a target that owns its pixels
destroy differently."))

;;; ---------------------------------------------------------------------------
;;; Solid colours and boxes
;;; ---------------------------------------------------------------------------
;;
;; Two things every fill needs: a pixman colour and the boxes pixman fills.  The
;; colour is straight rather than premultiplied, because pixman_image_fill_boxes
;; premultiplies it itself, so a translucent colour has to be divided back out
;; exactly once.  The declarations sit here because the target fill and the
;; scene's rectangles both use them.

(cffi:defcstruct pixman-color
  (red :uint16) (green :uint16) (blue :uint16) (alpha :uint16))

(cffi:defcstruct pixman-box32
  (x1 :int32) (y1 :int32) (x2 :int32) (y2 :int32))

(cffi:defcfun ("pixman_image_fill_boxes" %pixman-fill-boxes) :int
  (op :unsigned-int) (destination :pointer) (color :pointer)
  (n-boxes :int) (boxes :pointer))

(cffi:defcfun ("pixman_image_set_repeat" %set-repeat) :void
  (image :pointer) (repeat :int))

(defconstant +repeat-normal+ 1)

(defun fill-box-premultiplied (target x y width height argb)
  "Fill one X, Y, WIDTH x HEIGHT rectangle of TARGET with premultiplied ARGB.

A one-pixel premultiplied image, repeated, is composited OVER the target: the
only shape of a translucent fill this pixman gets right (see FILL-BOXES-WITH).
Returns true when it drew, and NIL for a degenerate rectangle or a refused
pixman image."
  (when (and (plusp width) (plusp height))
    (let ((pixel (cffi:foreign-alloc :uint32 :count 1 :initial-element argb)))
      (unwind-protect
           (let ((image (%create-bits +format-a8r8g8b8+ 1 1 pixel 4)))
             (when (cffi:null-pointer-p image)
               (return-from fill-box-premultiplied nil))
             (unwind-protect
                  (progn
                    (%set-repeat image +repeat-normal+)
                    (%composite32 +op-over+ image (cffi:null-pointer)
                                  (target-image target)
                                  0 0 0 0 x y width height)
                    t)
               (%image-unref image)))
        (cffi:foreign-free pixel)))))

;;; ---------------------------------------------------------------------------
;;; Rounded rectangles
;;; ---------------------------------------------------------------------------
;;
;; A rounded rectangle is drawn through a coverage mask: one byte of alpha per pixel,
;; computed once per shape and cached on the renderer, then composited with the same
;; one-pixel solid source a translucent fill uses.  The mask is the expensive part and
;; depends only on the geometry, so a window that is resized pays for the masks its
;; sizes need and a frame that merely repaints pays for none.

(defun rounded-coverage (px py width height radius)
  "Coverage of the point PX, PY inside a rounded rectangle, from 0 to 255.

PX and PY are pixel coordinates with the shape's corner at (0, 0), and the point is
the centre of a pixel.  The shape is WIDTH x HEIGHT with corners of RADIUS, clamped to
half the shorter side.  A point well inside is 255, one well outside is 0, and one on
the boundary is a fraction: coverage is the signed distance to the outline with half a
pixel of ramp, which is how a shape is drawn without a staircase.  RADIUS 0 is the
square case, answered exactly."
  (when (and (plusp width) (plusp height))
    (let* ((limit (floor (min width height) 2))
           (radius (max 0 (min radius limit))))
      (if (zerop radius)
          (if (and (<= 0 px width) (<= 0 py height)) 255 0)
          (let* ((centre-x (max radius (min px (- width radius))))
                 (centre-y (max radius (min py (- height radius))))
                 (dx (- px centre-x))
                 (dy (- py centre-y))
                 (distance-squared (+ (* dx dx) (* dy dy)))
                 (inner (- radius 0.5))
                 (outer (+ radius 0.5)))
            (cond ((<= distance-squared (* inner inner)) 255)
                  ((>= distance-squared (* outer outer)) 0)
                  (t (round (* 255
                               (+ 0.5 (- radius (sqrt distance-squared))))))))))))

(defun rounded-ring-coverage (px py width height radius thickness)
  "Coverage of the point PX, PY inside a border band of THICKNESS, from 0 to 255.

The band is the area inside the rounded rectangle and outside the same shape inset by
THICKNESS, so it is the shape's outline with width -- a frame's border.  Arguments are
in the same coordinates and have the same meaning as ROUNDED-COVERAGE's.  A thickness
that leaves no hole answers 255 everywhere inside."
  (let* ((inner-width (- width (* 2 thickness)))
         (inner-height (- height (* 2 thickness)))
         (outer (rounded-coverage px py width height radius))
         (inner (if (and (plusp inner-width) (plusp inner-height))
                    (rounded-coverage (- px thickness) (- py thickness)
                                      inner-width inner-height
                                      (max 0 (- radius thickness)))
                    0)))
    (max 0 (- outer inner))))

(defun mask-stride (width)
  "The bytes per row of a WIDTH-wide alpha mask: WIDTH rounded up to four.

pixman refuses an image whose stride is not a multiple of four, which a mask's own
width often is not -- 550 fails and 100 does not -- so the rows are padded rather than
the shape being rejected."
  (logand (+ width 3) (lognot 3)))

(defun coverage-at (x y width height radius thickness)
  "The coverage of the pixel whose top-left corner is X, Y in a WIDTH x HEIGHT shape.

THICKNESS 0 is a filled shape and a positive value the border band of that width, and
RADIUS rounds the corners.  Answers 0 to 255.  One function so that a mask's every pixel
is the same question asked of the same place, whether it is asked about one pixel or
about a band of them, and so a mask can be checked against the coverage statement
instead of against itself."
  (or (if (plusp thickness)
          (rounded-ring-coverage (+ x 0.5) (+ y 0.5) width height radius thickness)
          (rounded-coverage (+ x 0.5) (+ y 0.5) width height radius))
      0))

(defun flat-span (extent radius thickness)
  "Two values: the pixels of EXTENT whose coverage does not depend on that axis.

A pixel whose centre is at least RADIUS from both ends of a shape is beside the shape's
straight edge: its distance to the outline has no component along this axis, so every
pixel of that row (or column) inside this span has the coverage the others have.  RADIUS
is clamped to half the extent, as ROUNDED-COVERAGE clamps it, and a shape thin enough to
have no flat part answers an empty range.

A shape with a THICKNESS is a band, and a band's hole ends the span before the outer
shape's corner does: inside the hole the coverage is zero for a reason the outer shape
does not explain.  So the span is where the outer shape and the band's inner shape are
both flat -- and when the band is thick enough to have no hole, there is nothing the
inner shape stops and the outer one decides alone.  Returns the start and end of a
half-open range."
  (let* ((outer-start (max 0 (min radius (floor extent 2))))
         (outer-end (- extent outer-start))
         (inner-extent (- extent (* 2 thickness))))
    (if (or (not (plusp thickness)) (not (plusp inner-extent)))
        (values outer-start outer-end)
        (let* ((inner-start (max 0 (min (- radius thickness)
                                        (floor inner-extent 2))))
               (start (max outer-start (+ thickness inner-start)))
               (end (min outer-end (- extent thickness inner-start))))
          (values start (max start end))))))

(defun make-rounded-mask (width height radius thickness)
  "The coverage mask of a WIDTH x HEIGHT shape: a row-major octet vector.

THICKNESS 0 is a filled shape and a positive value is the border band of that width.
The vector has one byte per pixel plus the padding MASK-STRIDE describes, and is what
ROUNDED-MASK caches.

Built band by band, because the coverage of a pixel depends on the shape only through
its distance to the outline, and that distance is zero for every pixel between the
corners: FLAT-SPAN names the rows and the columns beside the straight edges, where a
whole row or column has one coverage, and what is left of the shape after those bands is
the four corner squares.  A frame's background at 1920x1080 is therefore six hundred
coverage computations and a row fill per line rather than two million -- and it is built
on the first frame at a new size, which is exactly the moment a person is waiting: the
first maximize of a window was measurably slower than the second because the second
found the shape's mask already cached (D228)."
  (let* ((stride (mask-stride width))
         (octets (make-array (* stride height) :element-type '(unsigned-byte 8)
                                                 :initial-element 0)))
    (multiple-value-bind (flat-left flat-right) (flat-span width radius thickness)
      (multiple-value-bind (flat-top flat-bottom) (flat-span height radius thickness)
        ;; Between the two flat bands every pixel has the same coverage: a filled shape
        ;; is solid there and a border band is its hole there.
        (let ((inside (coverage-at flat-left flat-top width height radius thickness)))
          (loop for y from flat-top below flat-bottom
                do (fill octets inside
                         :start (+ (* y stride) flat-left)
                         :end (+ (* y stride) flat-right))))
        ;; A column outside the flat band crosses the flat rows, where the coverage
        ;; depends on this axis alone, so one answer fills the column.
        (loop for x below width
              unless (<= flat-left x (1- flat-right))
                do (let ((value (coverage-at x flat-top width height radius thickness)))
                     (loop for y from flat-top below flat-bottom
                           do (setf (aref octets (+ (* y stride) x)) value))))
        ;; A row outside the flat band has one coverage between the flat columns and a
        ;; corner at each end, which is the only place a pixel is asked on its own.
        (loop for y below height
              unless (<= flat-top y (1- flat-bottom))
                do (let ((row (* y stride)))
                     (fill octets (coverage-at flat-left y width height radius thickness)
                           :start (+ row flat-left)
                           :end (+ row flat-right))
                     (loop for x below flat-left
                           do (setf (aref octets (+ row x))
                                    (coverage-at x y width height radius thickness)))
                     (loop for x from flat-right below width
                           do (setf (aref octets (+ row x))
                                    (coverage-at x y width height radius thickness)))))))
    octets))

(defparameter +rounded-mask-cache-size+ 256
  "How many rounded masks one renderer keeps.

A mask is a few bytes per pixel, so a bound is a bound in megabytes: 256 entries of a
1500x900 frame's background would be too many, which is why the table is cleared rather
than grown.  A frame is drawn at one or two sizes at a time, so a clear costs the next
frame its masks once and then settles.")

(defun rounded-mask (renderer width height radius thickness)
  "The cached coverage mask of WIDTH x HEIGHT with RADIUS and THICKNESS in RENDERER.

Creates it on first use and answers the same vector afterwards, so a repaint of a frame
that has not changed size allocates nothing."
  (let* ((table (renderer-rounded-masks renderer))
         (key (list width height radius thickness))
         (mask (gethash key table)))
    (unless mask
      (when (>= (hash-table-count table) +rounded-mask-cache-size+)
        (clrhash table))
      (setf mask (make-rounded-mask width height radius thickness)
            (gethash key table) mask))
    mask))

(defun rounded-corner-coverage (px py centre-x centre-y radius)
  "Coverage of point PX, PY inside a quarter circle of RADIUS around CENTRE.

PX and PY are pixel coordinates, and the result is 0 to 255 with the same half-pixel
ramp ROUNDED-COVERAGE uses, so a clipped client corner blends against the frame's
rounded background with the same edge as the border's own corner."
  (let ((distance (sqrt (+ (expt (- px centre-x) 2)
                           (expt (- py centre-y) 2)))))
    (cond
      ((<= distance (max 0d0 (- radius 0.5d0))) 255)
      ((>= distance (+ radius 0.5d0)) 0)
      (t (round (* 255 (+ 0.5 (- radius distance))))))))

(defun make-clip-rounded-mask (draw-width draw-height clip-x clip-y clip-width clip-height
                               tl tr br bl)
  "The A8 coverage mask for a rounded clip inside a DRAW-WIDTH x DRAW-HEIGHT draw.

CLIP-X, CLIP-Y, CLIP-WIDTH and CLIP-HEIGHT are the clip rectangle in the draw's
coordinates; TL, TR, BR and BL its corner radii, in pixels.  The mask covers the whole
draw, so the destination's source transform is left untouched, and only the clip
rectangle's corner squares need per-pixel coverage: the rest of the rectangle is solid
and outside it is transparent."
  (let* ((stride (mask-stride draw-width))
         (octets (make-array (* stride draw-height)
                             :element-type '(unsigned-byte 8) :initial-element 0))
         (limit (max 0 (floor (min clip-width clip-height) 2)))
         (tl (max 0 (min tl limit)))
         (tr (max 0 (min tr limit)))
         (br (max 0 (min br limit)))
         (bl (max 0 (min bl limit))))
    (let ((x1 (max 0 clip-x)) (y1 (max 0 clip-y))
          (x2 (min draw-width (+ clip-x clip-width)))
          (y2 (min draw-height (+ clip-y clip-height))))
      (loop for y from y1 below y2
            do (fill octets 255 :start (+ (* y stride) x1) :end (+ (* y stride) x2))))
    (flet ((write-pixel (x y coverage)
             (when (and (<= 0 x (1- draw-width)) (<= 0 y (1- draw-height)))
               (setf (aref octets (+ (* y stride) x)) coverage))))
      (loop for dy below tl
            do (loop for dx below tl
                     do (write-pixel
                         (+ clip-x dx) (+ clip-y dy)
                         (rounded-corner-coverage (+ dx 0.5d0) (+ dy 0.5d0)
                                                  (float tl 1d0) (float tl 1d0)
                                                  (float tl 1d0)))))
      (loop for dy below tr
            do (loop for dx below tr
                     for lx = (- clip-width 1 dx)
                     do (write-pixel
                         (+ clip-x lx) (+ clip-y dy)
                         (rounded-corner-coverage (+ lx 0.5d0) (+ dy 0.5d0)
                                                  (float (- clip-width tr) 1d0)
                                                  (float tr 1d0) (float tr 1d0)))))
      (loop for dy below br
            for ly = (- clip-height 1 dy)
            do (loop for dx below br
                     for lx = (- clip-width 1 dx)
                     do (write-pixel
                         (+ clip-x lx) (+ clip-y ly)
                         (rounded-corner-coverage (+ lx 0.5d0) (+ ly 0.5d0)
                                                  (float (- clip-width br) 1d0)
                                                  (float (- clip-height br) 1d0)
                                                  (float br 1d0)))))
      (loop for dy below bl
            for ly = (- clip-height 1 dy)
            do (loop for dx below bl
                     for lx = dx
                     do (write-pixel
                         (+ clip-x lx) (+ clip-y ly)
                         (rounded-corner-coverage (+ lx 0.5d0) (+ ly 0.5d0)
                                                  (float bl 1d0)
                                                  (float (- clip-height bl) 1d0)
                                                  (float bl 1d0))))))
    octets))

(defun clip-rounded-mask (renderer draw-width draw-height clip-x clip-y
                          clip-width clip-height tl tr br bl)
  "The cached rounded clip mask of RENDERER for one draw's geometry.

Creates the mask on first use; the coordinates are relative to the draw, so a window
that moves keeps the same mask for as long as its size and corner shape are unchanged."
  (let* ((table (renderer-clip-masks renderer))
         (key (list draw-width draw-height clip-x clip-y clip-width clip-height
                    tl tr br bl))
         (mask (gethash key table)))
    (unless mask
      (when (>= (hash-table-count table) +rounded-mask-cache-size+)
        (clrhash table))
      (setf mask (make-clip-rounded-mask draw-width draw-height clip-x clip-y
                                         clip-width clip-height tl tr br bl)
            (gethash key table) mask))
    mask))

(defun composite-buffer-with-clip-mask (source mask width height target x y opacity)
  "Composite SOURCE through rounded MASK over TARGET at X, Y.

WIDTH and HEIGHT are the draw's device size; MASK covers exactly that rectangle.  OPACITY
scales the mask's coverage before the OVER composite, so a fading rounded window keeps its
corners transparent instead of painting its square buffer over the frame."
  (let* ((stride (mask-stride width))
         (octets (if (and (realp opacity) (< opacity 1))
                     (let ((scaled (copy-seq mask))
                           (scale (max 0d0 (min 1d0 (float opacity 1d0)))))
                       (loop for index below (length scaled)
                             do (setf (aref scaled index)
                                      (round (* (aref scaled index) scale))))
                       scaled)
                     mask)))
    (cffi:with-pointer-to-vector-data (pointer octets)
      (let ((mask-image (%create-bits +format-a8+ width height pointer stride)))
        (when (cffi:null-pointer-p mask-image)
          (return-from composite-buffer-with-clip-mask nil))
        (unwind-protect
             (progn
               (%composite32 +op-over+ source mask-image (target-image target)
                             0 0 0 0 x y width height)
               t)
          (%image-unref mask-image))))))

(defun composite-mask-colour (target mask width height x y argb)
  "Composite ARGB through the coverage MASK of WIDTH x HEIGHT at X, Y of TARGET.

MASK is a row-major octet vector as ROUNDED-MASK answers, and ARGB a premultiplied
colour.  The mask multiplies the colour's alpha, so a translucent border keeps its
translucency.  The vector is pinned for the call and the pixman image created over it
is released before the pin ends, because pixman reads it during the composite rather
than copying it.  Returns true when it drew."
  (when (and (plusp width) (plusp height))
    (let ((pixel (cffi:foreign-alloc :uint32 :count 1 :initial-element argb)))
      (unwind-protect
           (let ((source (%create-bits +format-a8r8g8b8+ 1 1 pixel 4)))
             (when (cffi:null-pointer-p source)
               (return-from composite-mask-colour nil))
             (unwind-protect
                  (cffi:with-pointer-to-vector-data (pointer mask)
                    (let ((mask-image (%create-bits +format-a8+ width height
                                                   pointer (mask-stride width))))
                      (when (cffi:null-pointer-p mask-image)
                        (return-from composite-mask-colour nil))
                      (unwind-protect
                           (progn
                             (%set-repeat source +repeat-normal+)
                             (%composite32 +op-over+ source mask-image
                                           (target-image target)
                                           0 0 0 0 x y width height)
                             t)
                        (%image-unref mask-image))))
               (%image-unref source)))
        (cffi:foreign-free pixel)))))

(defun straight-channel (premultiplied alpha shift)
  "One 8-bit straight channel of a premultiplied pixel.

PREMULTIPLIED is a 0xAARRGGBB word, ALPHA its alpha byte, and SHIFT 16, 8 or 0
for red, green or blue.  Returns the channel divided back out of the alpha and
clamped to 255, or 0 when ALPHA is 0.

A pixman_color_t is straight rather than premultiplied and pixman multiplies it
itself, while the targets and buffers here are premultiplied, so a translucent
rectangle has to be divided back out.  An opaque colour passes through
unchanged."
  (if (zerop alpha)
      0
      (min 255 (round (* 255 (ldb (byte 8 shift) premultiplied)) alpha))))

(defun fill-boxes-with (target boxes count argb)
  "Fill COUNT consecutive pixman boxes at BOXES of TARGET with premultiplied ARGB.

BOXES is a foreign pointer to an array of COUNT pixman-box32 structs, COUNT how
many of them to fill, and ARGB the premultiplied 0xAARRGGBB colour.  Returns
true when pixman reports that it filled them.

An *opaque* colour goes through pixman_image_fill_boxes, which writes it exactly
and honours the target's clip region.  That is the common case, a background or
a window border, and the reason a partial repaint costs what it damages.

A translucent colour cannot take that path: pixman 0.46's fill_boxes turns a
pixman_color_t into a *straight* alpha pixel and then composites it as if it
were premultiplied, so a 50% white rectangle comes out opaque white.  Measured
rather than assumed: over a green destination the call yields #xFFFFFFFF where
#xFF80FF80 is right.  A one-pixel premultiplied image, repeated, is correct,
because it is the same call COMPOSITE-BITMAP makes and pixman blends it
exactly.  Translucent rectangles are rare (a border, a veil), so the extra image
per fill stays off any hot path, and a wrong pixel would be on the screen."
  (when (plusp count)
    (let ((alpha (ldb (byte 8 24) argb)))
      (cffi:with-foreign-object (color '(:struct pixman-color))
        (flet ((set-slot (name value)
                 (setf (cffi:foreign-slot-value color '(:struct pixman-color) name)
                       (* 257 value))))
          (set-slot 'red (straight-channel argb alpha 16))
          (set-slot 'green (straight-channel argb alpha 8))
          (set-slot 'blue (straight-channel argb alpha 0))
          (set-slot 'alpha alpha))
        (cond
          ((= alpha 255)
           (plusp (%pixman-fill-boxes +op-over+ (target-image target) color count boxes)))
          (t
           (loop for index below count
                 for box = (cffi:mem-aptr boxes '(:struct pixman-box32) index)
                 do (fill-box-premultiplied
                     target
                     (cffi:foreign-slot-value box '(:struct pixman-box32) 'x1)
                     (cffi:foreign-slot-value box '(:struct pixman-box32) 'y1)
                     (- (cffi:foreign-slot-value box '(:struct pixman-box32) 'x2)
                        (cffi:foreign-slot-value box '(:struct pixman-box32) 'x1))
                     (- (cffi:foreign-slot-value box '(:struct pixman-box32) 'y2)
                        (cffi:foreign-slot-value box '(:struct pixman-box32) 'y1))
                     argb))
           t))))))


(defmethod make-render-target ((renderer pixman-renderer) width height)
  "Make a cleared ARGB8888 target of WIDTH x HEIGHT in allocated foreign memory.

Returns a PIXMAN-TARGET whose stride is WIDTH * 4 and whose pixels are zeroed,
so an opaque surface can be drawn into it with SRC.  Signals an error when
pixman cannot make the image."
  (let* ((stride (* width 4))
         (size (* stride height))
         (pointer (cffi:foreign-alloc :unsigned-char :count size :initial-element 0))
         (image (%create-bits +format-a8r8g8b8+ width height pointer stride)))
    (when (cffi:null-pointer-p image)
      (cffi:foreign-free pointer)
      (error "pixman_image_create_bits failed for ~Dx~D" width height))
    (make-instance 'pixman-target
                   :renderer renderer
                   :width width :height height :stride stride
                   :pointer pointer :image image :owned-p t)))

(defmethod make-render-target-over-mapping ((renderer pixman-renderer)
                                            pointer width height
                                            &key (stride (* width 4)))
  "An ARGB8888 target over memory someone else owns (a wl_shm mapping).

POINTER is the first byte of the memory, WIDTH and HEIGHT its size in pixels, and
STRIDE its row size in bytes (WIDTH * 4 by default).  The caller keeps that
memory alive and of the stated stride for as long as the target is drawn into:
nothing is copied, and nothing is unmapped or freed here.  Returns a
PIXMAN-TARGET that owns no pixels.  Signals an error for a non-positive WIDTH, or
when pixman cannot make the image."
  (unless (plusp width)
    (error "a target needs a positive width, got ~S" width))
  (let ((image (%create-bits +format-a8r8g8b8+ width height pointer stride)))
    (when (cffi:null-pointer-p image)
      (error "pixman_image_create_bits failed for ~Dx~D over a mapping" width height))
    (make-instance 'pixman-target
                   :renderer renderer
                   :width width :height height :stride stride
                   :pointer pointer :image image)))

(defmethod destroy-target ((target pixman-target))
  "Unref the pixman image, and free the pixels when this target allocated them.

A target made over a mapping (a nested session's parent buffer, a scanout buffer)
releases only its pixman image, because the mapping belongs to whoever owns it.
A second call is a no-op.  Returns NIL."
  (unless (cffi:null-pointer-p (target-image target))
    (%image-unref (target-image target))
    (setf (target-image target) (cffi:null-pointer)))
  (when (and (target-owned-p target)
             (not (cffi:null-pointer-p (target-pointer target))))
    (cffi:foreign-free (target-pointer target))
    (setf (target-pointer target) (cffi:null-pointer)))
  nil)

(defmethod flush-target ((target pixman-target))
  "Do nothing: pixman wrote the pixels directly into the target's memory.

Returns NIL."
  (declare (ignore target))
  nil)

(defmethod target-octets-copy ((target pixman-target))
  "The target's pixels as a Lisp octet vector, row by row and *packed*.

Returns an (UNSIGNED-BYTE 8) vector of WIDTH * 4 * HEIGHT octets.  For
screenshots and tests: the render path never calls this, since it draws through
pixman straight into the memory the target's POINTER names.

The rows are copied one at a time through the target's stride, because a scanout
buffer's pitch belongs to the driver, and a caller that writes WIDTH x HEIGHT out
of a stride x HEIGHT copy gets a picture sheared by the padding: four pixels a
row for the sixteen bytes a padded pitch adds here.  Packed rows are what a PNG
encoder and a pixel comparison both expect."
  (let* ((row-bytes (* (target-width target) 4))
         (stride (target-stride target))
         (height (target-height target))
         (octets (make-array (* row-bytes height) :element-type '(unsigned-byte 8)))
         (pointer (target-pointer target)))
    (dotimes (row height octets)
      (dotimes (index row-bytes)
        (setf (aref octets (+ (* row row-bytes) index))
              (cffi:mem-aref pointer :unsigned-char (+ (* row stride) index)))))))

(cffi:defcfun ("pixman_image_set_clip_region32" %set-clip-region) :int
  (image :pointer) (region :pointer))

(defmethod target-set-clip ((target pixman-target) region)
  "Draw only inside REGION from now on; a NIL REGION removes the clip.

pixman copies the region into the image, so the caller may free or reuse REGION
as soon as this returns, which is what the scene's per-item clips rely on.  The
target also keeps a Lisp copy for the CPU mesh rasteriser.  Returns TARGET."
  (%set-clip-region (target-image target) (region-pointer-or-nil region))
  (if region
      (let ((copy (or (target-clip target) (setf (target-clip target) (make-region)))))
        (region-copy copy region)
        (setf (target-clipped-p target) t))
      (setf (target-clipped-p target) nil))
  target)

(defmethod target-clear-clip ((target pixman-target))
  "Remove TARGET's clip region, so drawing covers the whole target again.

Returns TARGET."
  (%set-clip-region (target-image target) (cffi:null-pointer))
  (setf (target-clipped-p target) nil)
  target)

(defmethod copy-target-region ((source pixman-target) (target pixman-target) region)
  "Copy REGION of SOURCE into TARGET with pixman's SRC operator, one rectangle at
a time.

SRC rather than OVER: a copy replaces the pixels underneath, and leaving them
would be wrong on exactly the frame where the frame debt shrank.  Each rectangle
is one call because a pixman composite takes a box rather than a region, which is
also why a many-rectangle region costs one call per rectangle.  Returns true."
  (let ((target-image (target-image target))
        (source-image (target-image source)))
    (dolist (rect (region-rectangles region))
      (destructuring-bind (x y width height) rect
        (when (and (plusp width) (plusp height))
          (%composite32 +op-src+ source-image (cffi:null-pointer) target-image
                        x y 0 0 x y width height))))
    t))

(defmethod fill-target ((target pixman-target) argb)
  "Fill TARGET with the premultiplied 0xAARRGGBB colour ARGB, and return TARGET.

The fill goes through pixman, so the target's clip region applies: a partial
repaint sets the clip to its damage and calls this, and only the damaged
rectangles are painted.  An opaque colour is written exactly (OVER with alpha
255), so nothing underneath shows through."
  (cffi:with-foreign-object (box '(:struct pixman-box32))
    (setf (cffi:foreign-slot-value box '(:struct pixman-box32) 'x1) 0
          (cffi:foreign-slot-value box '(:struct pixman-box32) 'y1) 0
          (cffi:foreign-slot-value box '(:struct pixman-box32) 'x2) (target-width target)
          (cffi:foreign-slot-value box '(:struct pixman-box32) 'y2) (target-height target))
    (fill-boxes-with target box 1 argb))
  target)

(defmethod target-pixel ((target pixman-target) x y)
  "The premultiplied 0xAARRGGBB pixel at X, Y, read straight from the target.

A pixman target's pixels are memory, so reading one word needs no composite and
no flush, which is what makes the pixel-level assertions in the suites cheap.  A
GPU target answers the same question with a framebuffer readback."
  (cffi:mem-aref (target-pointer target) :uint32
                 (ash (+ (* y (target-stride target)) (* x 4)) -2)))

(defmethod (setf target-pixel) (argb (target pixman-target) x y)
  (setf (cffi:mem-aref (target-pointer target) :uint32
                       (ash (+ (* y (target-stride target)) (* x 4)) -2))
        argb)
  argb)

;;; ---------------------------------------------------------------------------
;;; Sources: wl_shm buffers, read in place
;;; ---------------------------------------------------------------------------

(defun buffer-image (buffer)
  "A pixman image over a wl_shm buffer's pixels, or NIL for a format not drawn.

The image borrows the pool's mapping, so it must be unref'd before the buffer
dies.  COMPOSITE-BUFFER is the only caller and does that in its own
unwind-protect."
  (let ((format (pixman-format-for-shm (wayland.server:shm-buffer-format buffer))))
    (and format
         (%create-bits format
                       (wayland.server:shm-buffer-width buffer)
                       (wayland.server:shm-buffer-height buffer)
                       (wayland.server:shm-buffer-pointer buffer)
                       (wayland.server:shm-buffer-stride buffer)))))

;;; ---------------------------------------------------------------------------
;;; Transforms: buffer scale, and the eight buffer transforms
;;; ---------------------------------------------------------------------------
;;
;; A surface's buffer is drawn into a rectangle whose size the scene decides: a
;; client that drew at buffer scale 2 supplies twice the pixels of its surface,
;; and an output at scale 2 wants twice the pixels of the layout coordinate.  The
;; ratio between the two is a pixman transform, and pixman's transform maps
;; *destination* to *source*, which is why the matrices below read backwards at
;; first glance (docs/memory-and-rendering.md §7).
;;
;; The eight wl_output.transform values are the protocol's: 90/180/270 are
;; counter-clockwise rotations of the buffer contents, and the `flipped' family is
;; a flip around a vertical axis followed by the rotation
;; (protocols/wayland/wayland.xml, wl_output.transform).  Each matrix is checked
;; against the rectangle that wording describes, so the table is evidence rather
;; than an interpretation.

(cffi:defcstruct pixman-transform32
  (matrix :int32 :count 9))

(cffi:defcfun ("pixman_image_set_transform" %set-transform) :int
  (image :pointer) (transform :pointer))

(cffi:defcfun ("pixman_image_set_filter" %set-filter) :void
  (image :pointer) (filter :int) (filter-params :pointer) (n-filter-params :int))

(defconstant +filter-nearest+ 0)
(defconstant +filter-bilinear+ 1)

(defvar *transform-scratch* nil
  "One pixman_transform32, allocated once and rewritten per draw.

Compositing is single-threaded and pixman copies nothing out of the transform,
so a frame that scales ten surfaces writes this ten times rather than allocating
ten of them (docs/memory-and-rendering.md §11).")

(defun %set-image-transform (image buffer-width buffer-height display-width display-height transform)
  "Make IMAGE read its pixels through the scale and rotation it is drawn with.

BUFFER-WIDTH and BUFFER-HEIGHT are the image's own pixel size, DISPLAY-WIDTH and
DISPLAY-HEIGHT the rectangle it is drawn into, and TRANSFORM one of the eight
wl_output.transform values.  The filter is nearest, because an integer ratio
should be copied pixel for pixel rather than blurred.  Returns IMAGE."
  (let ((scratch (or *transform-scratch*
                     (setf *transform-scratch*
                           (cffi:foreign-alloc '(:struct pixman-transform32)))))
        (index 0))
    (dolist (value (transform-matrix buffer-width buffer-height
                                     display-width display-height transform))
      (setf (cffi:mem-aref scratch :int32 index) (round (* value 65536)))
      (incf index))
    ;; Nearest is faster *and* sharper for an integer ratio: a client that drew at
    ;; the output's scale should be copied pixel for pixel rather than blurred.
    (%set-filter image +filter-nearest+ (cffi:null-pointer) 0)
    (%set-transform image scratch)
    image))

(defun composite-with-opacity-mask (op source target dest-x dest-y width height opacity)
  "Composite SOURCE over TARGET once through a mask that scales every pixel by OPACITY.

SOURCE and TARGET are pixman images; OP is the pixman operator; DEST-X, DEST-Y, WIDTH
and HEIGHT place the destination rectangle; OPACITY is a number from 0 to 1.  The mask
is a one-pixel A8 image repeated everywhere, which pixman blends as a per-pixel alpha:
a client's window faded by a workspace transition goes through exactly the same image
composite as one that is not faded, rather than a second blend that could round
differently across its opaque and translucent pixels."
  (let* ((alpha (round (* 255 (max 0.0 (min 1.0 opacity)))))
         (pointer (cffi:foreign-alloc :unsigned-char :count 4 :initial-element 0)))
    (setf (cffi:mem-aref pointer :unsigned-char 0) alpha)
    (unwind-protect
         (let ((mask (%create-bits +format-a8+ 1 1 pointer 4)))
           (when (cffi:null-pointer-p mask)
             (return-from composite-with-opacity-mask nil))
           (unwind-protect
                (progn
                  (%set-repeat mask +repeat-normal+)
                  (%composite32 op source mask target
                               0 0 0 0 dest-x dest-y width height)
                  t)
             (%image-unref mask)))
      (cffi:foreign-free pointer))))

(defmethod composite-buffer ((target pixman-target) buffer &key (x 0) (y 0) width height
                                                             (transform 0) (filter :nearest)
                                                             (opacity 1.0) clip-rounded
                                                             color-transform)
  "Draw BUFFER into the WIDTH x HEIGHT rectangle at X, Y of TARGET.

X and Y are the destination's top-left corner and default to 0.  WIDTH and
HEIGHT default to the buffer's own pixel size, the 1:1 case; a surface drawn at a
buffer scale that differs from the output's passes the device size and is scaled
to fit it.  TRANSFORM is one of the eight wl_output.transform values, as the
client set it with wl_surface.set_buffer_transform, applied on top of the scale.
FILTER is :NEAREST by default, and any other value selects bilinear sampling.
COLOR-TRANSFORM, when given, is a COLOR-TRANSFORM mapping the buffer's image
description to the output's: the source is first drawn at destination size into
a scratch image, each pixel is mapped by the seam's CPU reference, and the mapped
image is then composited with the requested opacity and rounded clip.  Returns
true when it drew, and NIL for a format this renderer cannot draw.

Clipping is the target's job: pixman clips to the destination image and to its
clip region, so a window hanging off the edge loses the part outside.  CLIP-ROUNDED, when
given, composites the buffer through a cached rounded coverage mask in the draw's own
coordinates, so the corners stay round whatever the buffer scale or transform."
  (let ((image (buffer-image buffer)))
    (unless image
      (return-from composite-buffer nil))
    (let ((scratch-image nil)
          (scratch-pointer nil))
      (unwind-protect
           (let* ((buffer-width (wayland.server:shm-buffer-width buffer))
                  (buffer-height (wayland.server:shm-buffer-height buffer))
                  (display-width (or width buffer-width))
                  (display-height (or height buffer-height))
                  (opaque (buffer-opaque-p buffer))
                  (draw-image image))
             (unless (and (= transform 0)
                          (= display-width buffer-width)
                          (= display-height buffer-height))
               (%set-image-transform image buffer-width buffer-height
                                     display-width display-height transform)
               (unless (eq filter :nearest)
                 (%set-filter image +filter-bilinear+ (cffi:null-pointer) 0)))
             (when color-transform
               (setf scratch-pointer
                     (cffi:foreign-alloc :uint32 :count (* display-width display-height)
                                         :initial-element 0))
               (setf scratch-image (%create-bits +format-a8r8g8b8+
                                                 display-width display-height
                                                 scratch-pointer
                                                 (* 4 display-width)))
               (when (cffi:null-pointer-p scratch-image)
                 (return-from composite-buffer nil))
               (%composite32 +op-over+ image (cffi:null-pointer) scratch-image
                             0 0 0 0 0 0 display-width display-height)
               (dotimes (index (* display-width display-height))
                 (let* ((pixel (cffi:mem-aref scratch-pointer :uint32 index))
                        (pixel (if (and opaque (zerop (ldb (byte 8 24) pixel)))
                                   (logior #xFF000000 pixel)
                                   pixel)))
                   (setf (cffi:mem-aref scratch-pointer :uint32 index)
                         (transform-argb-pixel pixel color-transform))))
               (setf draw-image scratch-image))
             (cond
               (clip-rounded
                (destructuring-bind (cx cy cw ch tl tr br bl) clip-rounded
                  (let ((mask (clip-rounded-mask
                               (target-renderer target)
                               display-width display-height
                               (- cx x) (- cy y) cw ch
                               (round tl) (round tr) (round br) (round bl))))
                    (composite-buffer-with-clip-mask
                     draw-image mask display-width display-height target
                     x y opacity))))
               ((and (realp opacity) (< opacity 1))
                (composite-with-opacity-mask
                 +op-over+ draw-image (target-image target)
                 x y display-width display-height opacity))
               (color-transform
                (%composite32 +op-over+ draw-image (cffi:null-pointer)
                              (target-image target)
                              0 0 0 0 x y display-width display-height))
               (t
                (%composite32 (op-for-shm-format (wayland.server:shm-buffer-format buffer))
                              image (cffi:null-pointer) (target-image target)
                              0 0 0 0 x y display-width display-height)))
             t)
        (when scratch-image
          (%image-unref scratch-image))
        (when scratch-pointer
          (cffi:foreign-free scratch-pointer))
        (%image-unref image)))))

;;; ---------------------------------------------------------------------------
;;; A dma-buf, which this renderer cannot draw
;;; ---------------------------------------------------------------------------

(defmethod composite-buffer ((target pixman-target) (buffer dmabuf-buffer)
                           &key (x 0) (y 0) width height (transform 0) (filter :nearest)
                             (opacity 1.0) clip-rounded color-transform)
  "Signal an error: a client dma-buf never reaches the reference renderer.

The protocol half advertises zwp_linux_dmabuf_v1 only when the renderer can
import, so a pixman session offers no dmabuf global and no client can make such a
buffer.  This method exists so that the impossible case names itself instead of
failing inside a pixman call written for shared memory.  X, Y, WIDTH, HEIGHT,
TRANSFORM, FILTER, OPACITY, CLIP-ROUNDED and COLOR-TRANSFORM are ignored."
  (declare (ignore x y width height transform filter opacity clip-rounded color-transform))
  (error "cf.render.pixman cannot draw a client dma-buf (~Dx~D, fourcc #x~8,'0X); ~
this session must not advertise zwp_linux_dmabuf_v1"
         (buffer-pixel-width buffer) (buffer-pixel-height buffer)
         (dmabuf-buffer-fourcc buffer)))

;;; ---------------------------------------------------------------------------
;;; Solid rectangles and bitmaps the compositor owns
;;; ---------------------------------------------------------------------------
;;
;; The scene needs two things the shm path does not offer: a solid rectangle (a
;; background, a border) and a bitmap that belongs to the compositor rather than
;; to a client (the cursor).  FILL-RECT and COMPOSITE-BITMAP are those two, and
;; both go through pixman, so a clip region is honoured without a Lisp pixel loop
;; anywhere.

(defmethod fill-rect ((target pixman-target) x y width height argb &key (opacity 1.0))
  "Fill the X, Y, WIDTH x HEIGHT rectangle of TARGET with premultiplied ARGB.

A rectangle hanging off the edge is drawn as much as fits; a degenerate one
draws nothing.  The intersection with the target is computed *here* rather than
left to pixman: `pixman_image_fill_boxes' with a box that starts left of the
image writes before the first pixel, and a target over a wl_shm or dumb-buffer
mapping has unmapped memory there, which is a fault rather than a wrong pixel.
Measured: a strip at x=-15 on a 1024-wide memfd target wrote 60 bytes at
mapping-4 and killed the process.  The scene draws a window dragged past the left
edge through exactly this call.

Returns the value of FILL-BOXES-WITH: true when pixman reports a fill."
  (let ((argb (scale-colour-opacity argb opacity)))
    (when (and (plusp width) (plusp height))
      (let ((x1 (max 0 x))
          (y1 (max 0 y))
          (x2 (min (target-width target) (+ x width)))
          (y2 (min (target-height target) (+ y height))))
      (when (and (< x1 x2) (< y1 y2))
        (cffi:with-foreign-object (box '(:struct pixman-box32))
          (setf (cffi:foreign-slot-value box '(:struct pixman-box32) 'x1) x1
                (cffi:foreign-slot-value box '(:struct pixman-box32) 'y1) y1
                (cffi:foreign-slot-value box '(:struct pixman-box32) 'x2) x2
                (cffi:foreign-slot-value box '(:struct pixman-box32) 'y2) y2)
            (fill-boxes-with target box 1 argb)))))))

(defmethod fill-rounded-rect ((target pixman-target) x y width height radius argb
                              &key (opacity 1.0))
  "Fill the X, Y, WIDTH x HEIGHT rectangle of TARGET with corners of RADIUS.

RADIUS 0 is FILL-RECT, the exact square, which is why a frame without rounding keeps
its pixels.  Otherwise the shape is composited through a cached coverage mask, so a
repaint of the same frame costs one composite.  Returns true when it drew."
  (if (<= radius 0)
      (fill-rect target x y width height argb :opacity opacity)
      (let ((argb (scale-colour-opacity argb opacity)))
        (when (and (plusp width) (plusp height))
          (composite-mask-colour target
                                 (rounded-mask (target-renderer target)
                                               width height radius 0)
                                 width height x y argb)))))

(defmethod stroke-rounded-rect ((target pixman-target) x y width height radius thickness
                                argb &key (opacity 1.0))
  "Stroke the X, Y, WIDTH x HEIGHT rectangle of TARGET inside a band of THICKNESS.

The band is the rounded rectangle's outline, drawn through a cached mask of the ring
between the shape and the shape inset by THICKNESS -- a frame's border as one shape,
which is what rounds its corners.  Returns true when it drew, and NIL for a thickness
of zero."
  (let ((argb (scale-colour-opacity argb opacity)))
    (when (and (plusp width) (plusp height) (plusp thickness))
      (composite-mask-colour target
                             (rounded-mask (target-renderer target)
                                           width height radius thickness)
                             width height x y argb))))

(defmethod composite-bitmap ((target pixman-target) octets width height &key (x 0) (y 0)
                                                                         dest-width dest-height
                                                                         (filter :nearest)
                                                                         (opacity 1.0))
  "Draw premultiplied ARGB8888 OCTETS of WIDTH x HEIGHT over TARGET at X, Y.

OCTETS is a Lisp octet vector, pinned for the duration of the call so pixman
never reads a moved vector.  X and Y are the destination's top-left corner and
default to 0.  DEST-WIDTH and DEST-HEIGHT scale the bitmap, both defaulting to its
own size; the cursor is 16x16 pixels and an output at scale 2 draws it 32x32,
nearest-neighbour so it stays an arrow.  FILTER is :NEAREST or :BILINEAR; the
scene picks bilinear for a fractional ratio, where nearest would leave a comb.
Returns true when it drew, and NIL for a degenerate size or a refused pixman image.

OVER rather than SRC: a bitmap has transparent pixels and what lies underneath
must survive them, which is exactly what the cursor needs."
  (when (and (plusp width) (plusp height))
    (cffi:with-pointer-to-vector-data (pointer octets)
      (let* ((image (%create-bits +format-a8r8g8b8+ width height pointer (* 4 width)))
             (draw-width (or dest-width width))
             (draw-height (or dest-height height)))
        (when (cffi:null-pointer-p image)
          (return-from composite-bitmap nil))
        (unwind-protect
             (progn
               (unless (and (= draw-width width) (= draw-height height))
                 (%set-image-transform image width height draw-width draw-height 0)
                 (unless (eq filter :nearest)
                   (%set-filter image +filter-bilinear+ (cffi:null-pointer) 0)))
               (if (and (realp opacity) (< opacity 1))
                   (composite-with-opacity-mask +op-over+ image (target-image target)
                                                x y draw-width draw-height opacity)
                   (%composite32 +op-over+ image (cffi:null-pointer)
                                 (target-image target)
                                 0 0 0 0 x y draw-width draw-height))
               t)
          (%image-unref image))))))

;;; ---------------------------------------------------------------------------
;;; Mesh warp: a bitmap or a shadow bent over a grid of points
;;; ---------------------------------------------------------------------------
;;
;; The reference renderer is the definition of correct for the warp, so the
;; triangulation, the barycentric interpolation and the OVER blend are written
;; out here in ordinary Lisp.  The target's clip is a region of rectangles the
;; scene already chose, so each triangle is visited once per clip rectangle it
;; touches; a pixel centre belongs to exactly one triangle of a shared edge by
;; the top-left rule, which is what keeps a seam from being blended twice.

(defun target-word-at (target x y)
  "The premultiplied 0xAARRGGBB pixel at device X, Y of pixman TARGET."
  (cffi:mem-aref (target-pointer target) :uint32
                 (ash (+ (* y (target-stride target)) (* x 4)) -2)))

(defun (setf target-word-at) (argb target x y)
  "Write the premultiplied 0xAARRGGBB pixel ARGB at device X, Y of TARGET."
  (setf (cffi:mem-aref (target-pointer target) :uint32
                       (ash (+ (* y (target-stride target)) (* x 4)) -2))
        argb))

(defun blend-over-word (source destination)
  "Premultiplied SOURCE composited OVER premultiplied DESTINATION, as one word."
  (let ((sa (ldb (byte 8 24) source)))
    (cond
      ((zerop sa) destination)
      ((>= sa 255) source)
      (t
       (let ((keep (- 255 sa)))
         (flet ((channel (shift)
                  (let ((s (ldb (byte 8 shift) source))
                        (d (ldb (byte 8 shift) destination)))
                    (min 255 (+ s (round (* d keep) 255))))))
           (logior (ash (channel 24) 24)
                   (ash (channel 16) 16)
                   (ash (channel 8) 8)
                   (channel 0))))))))

(defun bitmap-octet-argb (octets width x y)
  "The premultiplied 0xAARRGGBB word at pixel X, Y of OCTETS."
  (let ((base (* 4 (+ (* y width) x))))
    (logior (aref octets base)
            (ash (aref octets (+ base 1)) 8)
            (ash (aref octets (+ base 2)) 16)
            (ash (aref octets (+ base 3)) 24))))

(defun blend-argb-words (a b weight)
  "The channel-wise blend of words A and B with B's WEIGHT in 0..1."
  (when (<= weight 0d0) (return-from blend-argb-words a))
  (when (>= weight 1d0) (return-from blend-argb-words b))
  (let ((other (- 1d0 weight)))
    (flet ((channel (shift)
             (min 255 (round (+ (* (ldb (byte 8 shift) a) other)
                                (* (ldb (byte 8 shift) b) weight))))))
      (logior (ash (channel 24) 24)
              (ash (channel 16) 16)
              (ash (channel 8) 8)
              (channel 0)))))

(defun sample-bitmap-argb (octets width height sx sy filter)
  "Sample OCTETS at source coordinate (SX, SY) in pixel-edge units.

FILTER is :NEAREST or anything else for bilinear.  Coordinates are clamped to
the bitmap's edge, so a mesh point on the boundary never samples past it."
  (if (eq filter :nearest)
      (let ((x (max 0 (min (1- width) (floor sx))))
            (y (max 0 (min (1- height) (floor sy)))))
        (bitmap-octet-argb octets width x y))
      (let* ((tx (- (float sx 1d0) 0.5d0))
             (ty (- (float sy 1d0) 0.5d0))
             (x0 (floor tx)) (y0 (floor ty))
             (fx (- tx x0)) (fy (- ty y0))
             (cx0 (max 0 (min (1- width) x0)))
             (cx1 (max 0 (min (1- width) (1+ x0))))
             (cy0 (max 0 (min (1- height) y0)))
             (cy1 (max 0 (min (1- height) (1+ y0)))))
        (flet ((at (x y) (bitmap-octet-argb octets width x y)))
          (let* ((top (blend-argb-words (at cx0 cy0) (at cx1 cy0) fx))
                 (bottom (blend-argb-words (at cx0 cy1) (at cx1 cy1) fx)))
            (blend-argb-words top bottom fy))))))

(defun mesh-edge (ax ay bx by px py)
  "The signed edge value of edge A->B at point P."
  (- (* (- bx ax) (- py ay))
     (* (- by ay) (- px ax))))

(defun mesh-top-left-edge-p (ax ay bx by)
  "Whether edge A->B is a top or left edge for the y-down top-left fill rule."
  (let ((dx (- bx ax)) (dy (- by ay)))
    (or (< dy 0d0) (and (= dy 0d0) (> dx 0d0)))))

(defun mesh-edge-accepts-p (value top-left-p)
  "Whether an edge VALUE includes a pixel centre, with the top-left rule."
  (or (> value 1d-9)
      (and (< value -1d-9) nil)
      (and (<= (abs value) 1d-9) top-left-p)))

(defun pixman-clip-rects (target)
  "TARGET's clip as device rectangles, or one rectangle for the whole target."
  (if (target-clipped-p target)
      (loop for (x y width height) in (region-rectangles (target-clip target))
            for x1 = (max 0 x)
            for y1 = (max 0 y)
            for x2 = (min (target-width target) (+ x width))
            for y2 = (min (target-height target) (+ y height))
            when (and (< x1 x2) (< y1 y2))
              collect (list x1 y1 (- x2 x1) (- y2 y1)))
      (list (list 0 0 (target-width target) (target-height target)))))

(defun rasterize-mesh (target columns rows points pixel-function)
  "Call PIXEL-FUNCTION for every device pixel covered by the mesh.

COLUMNS and ROWS size the point grid; POINTS are (X Y U V) in device pixels and
source coordinates.  PIXEL-FUNCTION receives (PX PY U V), with U and V
interpolated in the triangle.  Clip rectangles and the target's edge bound the
rasteriser, and the top-left rule assigns a shared edge to one triangle only."
  (let ((point-vector (coerce points 'vector)))
    (dolist (rect (pixman-clip-rects target))
      (destructuring-bind (clip-x clip-y clip-w clip-h) rect
        (let ((clip-x2 (+ clip-x clip-w)) (clip-y2 (+ clip-y clip-h)))
          (dolist (triangle (cf.render:mesh-triangles columns rows))
            (destructuring-bind (i0 i1 i2) triangle
              (destructuring-bind (x0 y0 u0 v0) (aref point-vector i0)
                (destructuring-bind (x1 y1 u1 v1) (aref point-vector i1)
                  (destructuring-bind (x2 y2 u2 v2) (aref point-vector i2)
                    (let* ((x0 (float x0 1d0)) (y0 (float y0 1d0))
                           (x1 (float x1 1d0)) (y1 (float y1 1d0))
                           (x2 (float x2 1d0)) (y2 (float y2 1d0)))
                      (let ((area (mesh-edge x0 y0 x1 y1 x2 y2)))
                        (when (< area 0d0)
                          (rotatef x1 x2) (rotatef y1 y2)
                          (rotatef u1 u2) (rotatef v1 v2)
                          (setf area (- area)))
                        (when (> area 1d-9)
                          (let* ((min-x (max clip-x (floor (min x0 x1 x2))))
                                 (max-x (min clip-x2 (ceiling (max x0 x1 x2))))
                                 (min-y (max clip-y (floor (min y0 y1 y2))))
                                 (max-y (min clip-y2 (ceiling (max y0 y1 y2))))
                                 (tl0 (mesh-top-left-edge-p x1 y1 x2 y2))
                                 (tl1 (mesh-top-left-edge-p x2 y2 x0 y0))
                                 (tl2 (mesh-top-left-edge-p x0 y0 x1 y1)))
                            (loop for py from min-y below max-y
                                  for cy = (+ py 0.5d0)
                                  do (loop for px from min-x below max-x
                                           for cx = (+ px 0.5d0)
                                           do (let ((w0 (mesh-edge x1 y1 x2 y2 cx cy))
                                                    (w1 (mesh-edge x2 y2 x0 y0 cx cy))
                                                    (w2 (mesh-edge x0 y0 x1 y1 cx cy)))
                                                (when (and (mesh-edge-accepts-p w0 tl0)
                                                           (mesh-edge-accepts-p w1 tl1)
                                                           (mesh-edge-accepts-p w2 tl2))
                                                  (funcall pixel-function
                                                           px py
                                                           (/ (+ (* w0 u0) (* w1 u1) (* w2 u2))
                                                              area)
                                                           (/ (+ (* w0 v0) (* w1 v1)
                                                                 (* w2 v2))
                                                              area))))))))))))))))))
    target))

(defun blend-mesh-pixel (target px py argb)
  "Blend premultiplied ARGB over TARGET at device PX, PY."
  (when (plusp (ldb (byte 8 24) argb))
    (setf (target-word-at target px py)
          (blend-over-word argb (target-word-at target px py))))
  nil)

(defmethod composite-bitmap-mesh ((target pixman-target) octets source-width
                                  source-height columns rows points
                                  &key (filter :nearest) (opacity 1.0))
  "Draw OCTETS warped over the mesh by sampling it in each covered pixel.

The triangle rasteriser is the CPU reference; FILTER chooses nearest or bilinear
sampling and OPACITY scales each pixel before its OVER blend."
  (when (and (plusp source-width) (plusp source-height)
             (>= (length octets) (* 4 source-width source-height))
             (>= columns 2) (>= rows 2))
    (let ((opacity (float opacity 1d0)))
      (when (plusp opacity)
        (rasterize-mesh
         target columns rows points
         (lambda (px py u v)
           (let* ((argb (sample-bitmap-argb octets source-width source-height
                                            (* u source-width) (* v source-height)
                                            filter))
                  (scaled (scale-colour-opacity argb opacity)))
             (blend-mesh-pixel target px py scaled)))))))
  t)

(defmethod fill-rounded-rect-mesh ((target pixman-target) columns rows points
                                   width height radius thickness argb
                                   &key (opacity 1.0))
  "Draw a rounded rectangle or border band through the mesh by sampling its coverage mask.

WIDTH and HEIGHT are the shape's rest device size, RADIUS its corner radius and
THICKNESS zero for a fill or the band width for a border.  POINTS carry deformed
device positions with rest-space U and V, so the cached mask is sampled in rest
coordinates and its edge bends with the shape, matching the GLES2 rounded shader."
  (when (and (plusp width) (plusp height) (>= columns 2) (>= rows 2)
             (plusp (ldb (byte 8 24) (scale-colour-opacity argb opacity))))
    (let* ((mask (rounded-mask (target-renderer target) width height radius thickness))
           (stride (mask-stride width))
           (opacity (float opacity 1d0)))
      (rasterize-mesh
       target columns rows points
       (lambda (px py u v)
         (let* ((mx (max 0 (min (1- width) (floor (* u width)))))
                (my (max 0 (min (1- height) (floor (* v height)))))
                (coverage (/ (aref mask (+ (* my stride) mx)) 255d0)))
           (when (plusp coverage)
             (blend-mesh-pixel
              target px py
              (scale-colour-opacity argb (* opacity coverage)))))))))
  target)

(defmethod fill-shadow-mesh ((target pixman-target) columns rows points
                             width height radius blur argb &key (opacity 1.0))
  "Draw a soft shadow through the mesh, sampling its rest-space coverage mask.

WIDTH and HEIGHT are the footprint in device pixels, RADIUS and BLUR its shape
parameters, and POINTS carry the deformed device position with the rest
footprint coordinate as U and V.  The cached mask is the same arithmetic the
unwarped shadow uses, so the soft edge and the mesh warp agree with the shader."
  (when (and (plusp width) (plusp height) (>= columns 2) (>= rows 2)
             (plusp (ldb (byte 8 24) (scale-colour-opacity argb opacity))))
    (let* ((renderer (target-renderer target))
           (key (list width height radius blur))
           (table (renderer-shadow-masks renderer))
           (mask (gethash key table)))
      (unless mask
        (when (>= (hash-table-count table) +rounded-mask-cache-size+)
          (clrhash table))
        (setf mask (make-shadow-mask width height radius blur)
              (gethash key table) mask))
      (let ((stride (mask-stride width))
            (opacity (float opacity 1d0)))
        (rasterize-mesh
         target columns rows points
         (lambda (px py u v)
           (let* ((mx (max 0 (min (1- width) (floor (* u width)))))
                  (my (max 0 (min (1- height) (floor (* v height)))))
                  (coverage (/ (aref mask (+ (* my stride) mx)) 255d0)))
             (when (plusp coverage)
               (blend-mesh-pixel
                target px py
                (scale-colour-opacity argb (* opacity coverage))))))))))
  target)

;;; ---------------------------------------------------------------------------
;;; Effects: soft shadows and a blurred backdrop
;;; ---------------------------------------------------------------------------
;;
;; The reference renderer computes both in Lisp, which is slower than the GPU path
;; and is what makes the pixels the definition of correct.  A shadow is a cached
;; coverage mask composited with the shadow colour; a blur reads the target's own
;; pixels, applies the same nine-tap separable kernel the GLES2 shader applies, and
;; composites the result back through the rounded shape's mask.  The target's clip is
;; the image's own, so a damaged or covered region is never written outside its clip.

(defun make-shadow-mask (width height radius blur)
  "Build the coverage mask FILL-SHADOW-RECT caches: WIDTH x HEIGHT, RADIUS, BLUR.

The shape is the rectangle (BLUR, BLUR, WIDTH-2*BLUR, HEIGHT-2*BLUR) with corner
RADIUS, and a pixel's coverage is CLAMP(0.5 - D / (2*BLUR), 0, 1) where D is the
signed distance to that shape; BLUR zero is the hard rounded rectangle's boolean
coverage.  The same arithmetic the GLES2 shadow shader computes per fragment, done
once per geometry here and reused while the frame keeps its size."
  (let* ((stride (mask-stride width))
         (octets (make-array (* stride height)
                             :element-type '(unsigned-byte 8) :initial-element 0))
         (inset (max 0 blur))
         (shape-width (max 0 (- width (* 2 inset))))
         (shape-height (max 0 (- height (* 2 inset))))
         (r (max 0 (min radius (floor (min shape-width shape-height) 2)))))
    (when (and (plusp shape-width) (plusp shape-height))
      (let ((half-width (/ shape-width 2.0))
            (half-height (/ shape-height 2.0))
            (radius (float r 1.0)))
        (dotimes (y height)
          (let ((py (+ (- y inset) 0.5)))
            (dotimes (x width)
              (let* ((px (+ (- x inset) 0.5))
                     (qx (- (abs (- px half-width))
                            (- half-width radius)))
                     (qy (- (abs (- py half-height))
                            (- half-height radius)))
                     (mx (max qx 0.0))
                     (my (max qy 0.0))
                     (distance (+ (sqrt (+ (* mx mx) (* my my)))
                                  (min (max qx qy) 0.0)
                                  (- radius)))
                     (coverage (if (plusp blur)
                                   (max 0.0 (min 1.0 (- 0.5 (/ distance
                                                              (* 2.0 blur)))))
                                   (max 0.0 (min 1.0 (- 0.5 distance))))))
                (setf (aref octets (+ (* y stride) x))
                      (round (* 255.0 coverage))))))))
    octets)))

(defmethod fill-shadow-rect ((target pixman-target) x y width height radius blur argb
                             &key (opacity 1.0))
  "Draw a soft shadow into TARGET: the footprint at X, Y, WIDTH x HEIGHT.

The shape is inset by BLUR, its corners RADIUS, and its alpha falls off over BLUR
pixels outside the outline.  Returns true when it drew."
  (let ((argb (scale-colour-opacity argb opacity)))
    (when (and (plusp width) (plusp height) (plusp (ldb (byte 8 24) argb)))
      (let* ((renderer (target-renderer target))
             (key (list width height radius blur))
             (table (renderer-shadow-masks renderer))
             (mask (gethash key table)))
        (unless mask
          (when (>= (hash-table-count table) +rounded-mask-cache-size+)
            (clrhash table))
          (setf mask (make-shadow-mask width height radius blur)
                (gethash key table) mask))
        (composite-mask-colour target mask width height x y argb)))))

(defun target-word (target x y)
  "The premultiplied 0xAARRGGBB pixel at device X, Y of pixman TARGET."
  (cffi:mem-aref (target-pointer target) :uint32
                 (ash (+ (* y (target-stride target)) (* x 4)) -2)))

(defun blur-channel (word shift)
  "The 8-bit channel at SHIFT of premultiplied ARGB WORD."
  (ldb (byte 8 shift) word))

(defun blend-weighted-words (words weights divisor)
  "The channel-wise weighted average of WORDS with integer WEIGHTS over DIVISOR."
  (loop with red = 0 with green = 0 with blue = 0 with alpha = 0
        for word in words for weight in weights
        do (incf red (* weight (blur-channel word 16)))
           (incf green (* weight (blur-channel word 8)))
           (incf blue (* weight (blur-channel word 0)))
           (incf alpha (* weight (blur-channel word 24)))
        finally (return (logior (ash (round alpha divisor) 24)
                                (ash (round red divisor) 16)
                                (ash (round green divisor) 8)
                                (round blue divisor)))))

(defmethod blur-backdrop ((target pixman-target) x y width height radius blur)
  "Blur the pixels already in TARGET under the shape X, Y, WIDTH, HEIGHT.

The shape's rounded corners follow RADIUS and the blur follows BLUR, both in device
pixels.  The kernel is the seam's nine-tap separable one, so a frosted frame computes
the same shadow and blur the GPU renderer does.  The result is composited through the
shape's mask with OVER, which replaces opaque screen pixels exactly and keeps the
target's clip.  Returns true when it drew."
  (let ((step (blur-step blur)))
    (when (and (plusp step) (plusp width) (plusp height))
      (let* ((pad (* 4 step))
             (offsets (loop for k from -4 to 4 collect (* k step)))
             (weights '(1 8 28 56 70 56 28 8 1))
             (target-width (target-width target))
             (target-height (target-height target))
             ;; Horizontal results need one row per output row plus the padding on
             ;; either side, because the vertical pass reads across it.
             (horizontal (make-array (* width (+ height (* 2 pad)))
                                     :element-type '(unsigned-byte 32)
                                     :initial-element 0))
             (result (make-array (* 4 width height)
                                 :element-type '(unsigned-byte 8)
                                 :initial-element 0))
             )
        (flet ((clamp-x (xx) (max 0 (min (1- target-width) xx)))
               (clamp-y (yy) (max 0 (min (1- target-height) yy))))
          (loop for row from 0 below (+ height (* 2 pad))
                for sy = (clamp-y (+ y (- row pad)))
                do (loop for px from 0 below width
                         for sx = (clamp-x (+ px x))
                         do (setf (aref horizontal (+ (* row width) px))
                                  (blend-weighted-words
                                   (loop for offset in offsets
                                         collect (target-word target
                                                              (clamp-x (+ sx offset)) sy))
                                   weights 256))))
          (loop for row from 0 below height
                do (loop for px from 0 below width
                         for word = (blend-weighted-words
                                     (loop for offset in offsets
                                           collect (aref horizontal
                                                         (+ (* (+ row offset pad) width)
                                                            px)))
                                     weights 256)
                         for base = (* 4 (+ (* row width) px))
                         do (setf (aref result base) (blur-channel word 0)
                                  (aref result (+ base 1)) (blur-channel word 8)
                                  (aref result (+ base 2)) (blur-channel word 16)
                                  (aref result (+ base 3)) (blur-channel word 24)))))
        (cffi:with-pointer-to-vector-data (blurred result)
          (let ((source (%create-bits +format-a8r8g8b8+ width height blurred
                                      (* 4 width))))
            (when (cffi:null-pointer-p source)
              (return-from blur-backdrop nil))
            (unwind-protect
                 (if (and radius (plusp radius))
                     (cffi:with-pointer-to-vector-data (mask-octets
                                                        (rounded-mask
                                                         (target-renderer target)
                                                         width height radius 0))
                       (let ((mask (%create-bits +format-a8+ width height mask-octets
                                                 (mask-stride width))))
                         (when (cffi:null-pointer-p mask)
                           (return-from blur-backdrop nil))
                         (unwind-protect
                              (%composite32 +op-over+ source mask
                                            (target-image target)
                                            0 0 0 0 x y width height)
                           (%image-unref mask))))
                     (%composite32 +op-over+ source (cffi:null-pointer)
                                   (target-image target)
                                   0 0 0 0 x y width height))
              (%image-unref source))))
        t))))

;;; ---------------------------------------------------------------------------
;;; Named effects: a UV warp computed in Lisp
;;; ---------------------------------------------------------------------------
;;
;; The reference renderer runs an effect's PIXEL-FUNCTION over the rectangle the frame
;; has just drawn: the source pixels are copied out first, each destination pixel asks
;; the function where its sample lives, and the result replaces the target through the
;; target's clip.  A GLSL-only effect has no CPU half, so the picture is left alone --
;; the same honest fallback a renderer without an offscreen blur pass makes.

(defmethod apply-effect ((target pixman-target) name x y width height
                         &key (progress 1.0))
  "Apply the named effect NAME to the X, Y, WIDTH x HEIGHT rectangle of TARGET.

PROGRESS runs from zero (the identity) to one (the effect at full strength).  The
source pixels are copied before any write, so a warp that samples across the rectangle
reads the picture as it was rather than a half-written result.  The target's clip
bounds the writes and a non-positive progress or an effect without a pixel function
leaves the target untouched.  Returns true when pixels were transformed."
  (let* ((effect (find-effect name))
         (pixel (and effect (effect-pixel-function effect)))
         (progress (max 0d0 (min 1d0 (float (or progress 1d0) 1d0)))))
    (when (and effect pixel (plusp progress)
               (not (eq (effect-name effect) :none))
               (plusp width) (plusp height))
      (let* ((x1 (max 0 x))
             (y1 (max 0 y))
             (x2 (min (target-width target) (+ x width)))
             (y2 (min (target-height target) (+ y height)))
             (w (- x2 x1))
             (h (- y2 y1)))
        (when (and (plusp w) (plusp h))
          (let ((source (make-array (* w h)
                                    :element-type '(unsigned-byte 32)
                                    :initial-element 0)))
            (dotimes (row h)
              (dotimes (column w)
                (setf (aref source (+ (* row w) column))
                      (target-word-at target (+ x1 column) (+ y1 row)))))
            (dolist (rect (pixman-clip-rects target))
              (destructuring-bind (clip-x clip-y clip-w clip-h) rect
                (let ((cx1 (max clip-x x1))
                      (cy1 (max clip-y y1))
                      (cx2 (min (+ clip-x clip-w) x2))
                      (cy2 (min (+ clip-y clip-h) y2)))
                  (when (and (< cx1 cx2) (< cy1 cy2))
                    (loop for py from cy1 below cy2
                          for v = (/ (+ (- py y1) 0.5d0) h)
                          do (loop for px from cx1 below cx2
                                   for u = (/ (+ (- px x1) 0.5d0) w)
                                   do (multiple-value-bind (source-u source-v)
                                          (funcall pixel u v progress w h)
                                        (let* ((su (max 0d0 (min 1d0
                                                                 (float source-u 1d0))))
                                               (sv (max 0d0 (min 1d0
                                                                 (float source-v 1d0))))
                                               (sx (max 0 (min (1- w)
                                                               (floor (* su w)))))
                                               (sy (max 0 (min (1- h)
                                                               (floor (* sv h))))))
                                          (setf (target-word-at target px py)
                                                (aref source (+ (* sy w) sx)))))))))))
            t))))))

;;; ---------------------------------------------------------------------------
;;; Scaling a bitmap the compositor owns: the pointer at display size
;;; ---------------------------------------------------------------------------
;;
;; A cursor plane shows a picture whole, at the picture's own pixel size: it takes
;; 64x64 and up, so a 16x16 arrow is written into a 64x64 transparent picture
;; rather than cropped out of one.  A pointer that has to appear at a size other
;; than its image's -- an output at scale 2, a client whose cursor is buffer-scale
;; 2 -- is the other half of the same rule: the image is scaled here, once, into
;; the picture, so the commit stays one buffer pixel to one device pixel.
;;
;; The scaling lives inside the seam's own implementation rather than behind a
;; generic, because it needs no second implementation: the one image pixman cannot
;; read, a dma-buf pointer, answers :SCENE and leaves the drawing to the scene.

(defun %scale-premultiplied (source source-stride width height
                             dest dest-width dest-height)
  "Scale the WIDTH x HEIGHT premultiplied ARGB8888 image at SOURCE into DEST.

SOURCE is a foreign pointer to the image's first pixel and SOURCE-STRIDE its row
size in bytes.  DEST is a Lisp octet vector that receives DEST-WIDTH x
DEST-HEIGHT pixels; it must already hold that many octets, because the caller
keeps it between frames and a function that allocated would cons on the
pointer's path.  Returns DEST.  Signals an error for a DEST that is too short or
a size that is not positive.

The operator is SRC rather than OVER: the vector may still hold the previous
pointer, and a smaller image over a larger one has to replace it rather than
blend with it, which is the same reason the plane's buffer is cleared when the
picture shrinks.  Nearest neighbour, for COMPOSITE-BITMAP's reason: the ratio a
pointer meets is an integer scale, and an arrow should stay an arrow."
  (let ((needed (* 4 dest-width dest-height)))
    (unless (>= (length dest) needed)
      (error "the destination holds ~D octets; ~Dx~D needs ~D"
             (length dest) dest-width dest-height needed)))
  (unless (and (plusp width) (plusp height) (plusp dest-width) (plusp dest-height))
    (error "a bitmap needs positive sizes, got ~Dx~D into ~Dx~D"
           width height dest-width dest-height))
  (let ((source-image (%create-bits +format-a8r8g8b8+ width height source source-stride)))
    (when (cffi:null-pointer-p source-image)
      (error "pixman_image_create_bits failed for a ~Dx~D source" width height))
    (unwind-protect
         (cffi:with-pointer-to-vector-data (dest-pointer dest)
           (let ((dest-image (%create-bits +format-a8r8g8b8+ dest-width dest-height
                                           dest-pointer (* 4 dest-width))))
             (when (cffi:null-pointer-p dest-image)
               (error "pixman_image_create_bits failed for a ~Dx~D destination"
                      dest-width dest-height))
             (unwind-protect
                  (progn
                    (%set-image-transform source-image width height dest-width dest-height 0)
                    (%composite32 +op-src+ source-image (cffi:null-pointer) dest-image
                                  0 0 0 0 0 0 dest-width dest-height))
               (%image-unref dest-image))))
      (%image-unref source-image)))
  dest)

(defun scale-premultiplied-bitmap (source width height dest dest-width dest-height)
  "Scale the premultiplied ARGB8888 bitmap SOURCE into DEST octets; returns DEST.

SOURCE is a Lisp octet vector holding WIDTH x HEIGHT pixels.  DEST is an octet
vector that receives DEST-WIDTH x DEST-HEIGHT pixels and must already hold that
many.  Signals an error when SOURCE is too short for WIDTH x HEIGHT or a size is
not positive.

This is what the built-in arrow needs: its pixels are an octet vector already,
and an output at scale 2 shows the 16x16 arrow at 32x32."
  (unless (>= (length source) (* 4 width height))
    (error "the source holds ~D octets; ~Dx~D needs ~D"
           (length source) width height (* 4 width height)))
  (cffi:with-pointer-to-vector-data (pointer source)
    (%scale-premultiplied pointer (* 4 width) width height dest dest-width dest-height)))

(defun scale-premultiplied-bitmap-rows (source stride width height
                                        dest dest-width dest-height)
  "Scale the premultiplied ARGB8888 rows at SOURCE into DEST octets; returns DEST.

SOURCE is a foreign pointer to the image's first pixel, STRIDE its row size in
bytes, and WIDTH x HEIGHT the part of it to read.  DEST, DEST-WIDTH and
DEST-HEIGHT are as for SCALE-PREMULTIPLIED-BITMAP: a Lisp octet vector that
receives DEST-WIDTH x DEST-HEIGHT packed pixels and must already hold them.

This is what a client's shared-memory cursor needs: its image is a subrectangle
of a pool with the driver's stride, so the rows are read through STRIDE and
written packed."
  (%scale-premultiplied source stride width height dest dest-width dest-height))

;;; ---------------------------------------------------------------------------
;;; Installing the reference renderer
;;; ---------------------------------------------------------------------------
;;
;; The seam cannot instantiate a renderer it does not know, so the reference one
;; announces itself here, once, when its own file loads.  MAKE-TARGET draws
;; through it whenever a caller does not name a renderer.

(setf cf.render:*reference-renderer* (make-pixman-renderer))
