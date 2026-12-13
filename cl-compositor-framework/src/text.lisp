;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; cf.text: shaped single-line text as a cached premultiplied ARGB8888 image
;;;; (docs/framework.md §4, docs/memory-and-rendering.md §11).
;;;;
;;;; The pieces each have one job: fontconfig answers which font, HarfBuzz
;;;; answers which glyphs and where, FreeType answers which pixels, and Pango
;;;; answers the question that is expensive to write and easy to get wrong --
;;;; in what order, with what fallback, and how to ellipsise at a pixel width.
;;;; PangoCairo is the shortest path from that answer to pixels: render into an
;;;; ARGB32 cairo image surface, copy the rows out, and let the scene composite
;;;; the result like any other image it owns.
;;;;
;;;; Three facts shape the module.
;;;;
;;;;   1. The result is an image, not a per-frame drawing.  Text changes when a
;;;;      title changes, not when a frame is drawn, so one raster is made and
;;;;      cached on (text, font, colour, scale, maximum width); a frame that
;;;;      redraws the same title allocates nothing for it.
;;;;
;;;;   2. Pango is optional.  The foreign libraries are loaded on first use and a
;;;;      machine without them is a machine whose titles use the 5x7 bitmap font
;;;;      (cf.font), not a compositor that refuses to start.  Every public
;;;;      function answers NIL when Pango is unavailable or a font cannot be
;;;;      shaped, and the caller falls back.
;;;;
;;;;   3. Plain text only.  A window title is a client's string; laying it out as
;;;;      Pango markup would let a title change the compositor's own drawing.
;;;;      There is no markup, no styled runs and no rich text here.

(in-package #:cl-user)

(in-package #:cf.text)

;;; ---------------------------------------------------------------------------
;;; The libraries
;;; ---------------------------------------------------------------------------
;;
;; Pango, PangoCairo, cairo and GObject are loaded together: PangoCairo and Pango
;; share GLib's type system, and cairo supplies the surface the layout is drawn
;; into.  Loading is deferred to the first AVAILABLE-P so a headless test that
;; never asks for shaped text never loads a font stack.

(cffi:define-foreign-library libpango
  (:unix (:or "libpango-1.0.so.0" "libpango-1.0.so")))

(cffi:define-foreign-library libpangocairo
  (:unix (:or "libpangocairo-1.0.so.0" "libpangocairo-1.0.so")))

(cffi:define-foreign-library libcairo
  (:unix (:or "libcairo.so.2" "libcairo.so")))

(cffi:define-foreign-library libgobject
  (:unix (:or "libgobject-2.0.so.0" "libgobject-2.0.so")))

;;; ---------------------------------------------------------------------------
;;; Constants and types
;;; ---------------------------------------------------------------------------

(defconstant +pango-scale+ 1024
  "Pango's unit per device pixel: a layout width is a multiple of this.")

(defconstant +default-dpi+ 96.0d0
  "The resolution a point size is measured at at scale 1.

Pango's default, and the number a 10-point font becomes 13.3 device pixels at.
The output's scale multiplies it, so a scale-2 title is shaped at 192 dpi and is
sharp rather than a scale-1 picture resampled.")
(defconstant +ellipsize-end+ 3
  "PANGO_ELLIPSIZE_END: cut the overlong end and replace it with an ellipsis.")

(defconstant +cairo-format-argb32+ 0
  "CAIRO_FORMAT_ARGB32: premultiplied 0xAARRGGBB per pixel, native byte order.

On a little-endian machine a pixel is stored blue, green, red, alpha -- exactly
the byte order CF.FONT writes and the renderer's image nodes expect, which is
what makes the copy out of cairo a row copy rather than a conversion.")

(defconstant +cairo-status-success+ 0
  "CAIRO_STATUS_SUCCESS: a surface that exists and whose pixels can be read.")

(cffi:defcstruct pango-rectangle
  (x :int)
  (y :int)
  (width :int)
  (height :int))

;;; ---------------------------------------------------------------------------
;;; The calls
;;; ---------------------------------------------------------------------------
;;
;; Only the calls this module makes are declared.  The font description is
;; created here, set on the layout, and freed here: Pango copies what it needs
;; from it.  The layout and its context are GObjects, and both are unreferenced
;; when the call is done.

(cffi:defcfun ("pango_font_description_from_string" %font-description-from-string)
    :pointer
  (description :string))

(cffi:defcfun ("pango_font_description_free" %font-description-free) :void
  (description :pointer))

(cffi:defcfun ("pango_context_set_font_description" %context-set-font-description) :void
  (context :pointer) (description :pointer))

(cffi:defcfun ("pango_cairo_create_context" %pango-cairo-create-context) :pointer
  (cr :pointer))

(cffi:defcfun ("pango_cairo_context_set_resolution" %pango-cairo-context-set-resolution)
    :void
  (context :pointer) (dpi :double))

(cffi:defcfun ("pango_layout_new" %layout-new) :pointer
  (context :pointer))

(cffi:defcfun ("pango_layout_set_text" %layout-set-text) :void
  (layout :pointer) (text :string) (length :int))

(cffi:defcfun ("pango_layout_set_font_description" %layout-set-font-description) :void
  (layout :pointer) (description :pointer))

(cffi:defcfun ("pango_layout_set_width" %layout-set-width) :void
  (layout :pointer) (width :int))

(cffi:defcfun ("pango_layout_set_ellipsize" %layout-set-ellipsize) :void
  (layout :pointer) (mode :int))

(cffi:defcfun ("pango_layout_set_single_paragraph_mode"
               %layout-set-single-paragraph-mode) :void
  (layout :pointer) (mode :int))

(cffi:defcfun ("pango_layout_get_pixel_extents" %layout-get-pixel-extents) :void
  (layout :pointer) (ink :pointer) (logical :pointer))

(cffi:defcfun ("pango_cairo_update_layout" %pango-cairo-update-layout) :void
  (cr :pointer) (layout :pointer))

(cffi:defcfun ("pango_cairo_show_layout" %pango-cairo-show-layout) :void
  (cr :pointer) (layout :pointer))

(cffi:defcfun ("g_object_unref" %object-unref) :void
  (object :pointer))

(cffi:defcfun ("cairo_image_surface_create" %cairo-image-surface-create) :pointer
  (format :int) (width :int) (height :int))

(cffi:defcfun ("cairo_create" %cairo-create) :pointer
  (surface :pointer))

(cffi:defcfun ("cairo_destroy" %cairo-destroy) :void
  (cr :pointer))

(cffi:defcfun ("cairo_surface_destroy" %cairo-surface-destroy) :void
  (surface :pointer))

(cffi:defcfun ("cairo_surface_flush" %cairo-surface-flush) :void
  (surface :pointer))

(cffi:defcfun ("cairo_surface_status" %cairo-surface-status) :int
  (surface :pointer))

(cffi:defcfun ("cairo_image_surface_get_data" %cairo-image-surface-get-data) :pointer
  (surface :pointer))

(cffi:defcfun ("cairo_image_surface_get_stride" %cairo-image-surface-get-stride) :int
  (surface :pointer))

(cffi:defcfun ("cairo_set_source_rgba" %cairo-set-source-rgba) :void
  (cr :pointer) (red :double) (green :double) (blue :double) (alpha :double))

;;; ---------------------------------------------------------------------------
;;; Availability
;;; ---------------------------------------------------------------------------

(defvar *pango-enabled* t
  "Whether shaped text may use Pango when it is present.

True by default.  NIL forces the 5x7 bitmap font everywhere, which is what the
headless tests bind so their pixels do not depend on the fonts installed on the
machine running them.")

(defvar *loaded* :unknown
  "T when the foreign libraries are loaded, NIL when loading failed, :UNKNOWN
before the first attempt.")

(defun available-p ()
  "Is shaped text available?

True when the Pango, PangoCairo, cairo and GObject libraries load and
*PANGO-ENABLED* is true.  The libraries are loaded on the first call and the
answer is remembered; a failure is logged once and then answered with NIL, so a
compositor without Pango draws its titles in the bitmap font instead of
failing.  Returns a boolean."
  (and *pango-enabled*
       (progn
         (when (eq *loaded* :unknown)
           (setf *loaded*
                 (handler-case
                     (progn
                       (cffi:use-foreign-library libpango)
                       (cffi:use-foreign-library libpangocairo)
                       (cffi:use-foreign-library libcairo)
                       (cffi:use-foreign-library libgobject)
                       t)
                   (error (condition)
                     (srv:log-message
                      :warn "text: Pango is not available (~A); titles use the 5x7 bitmap font"
                      condition)
                     nil))))
         (and *loaded* t))))

;;; ---------------------------------------------------------------------------
;;; Laying out
;;; ---------------------------------------------------------------------------

(defun call-with-layout (cr text font scale maximum-width function)
  "Call FUNCTION with a Pango layout for TEXT and the cairo context CR.

CR is a context on any surface; only its font options affect the layout.  FONT is
a Pango font description, SCALE the output scale -- a whole number or a fraction
such as 3/2, which Pango takes as a resolution -- and MAXIMUM-WIDTH the width in
layout pixels at which the text is ellipsised, or NIL for no limit.  A
maximum width is a single line cut at the end, never a wrap: a bar line is one
line.  FUNCTION receives the layout and CR and its values are returned.  The
layout, its context and the font description are released before returning."
  (let* ((context (%pango-cairo-create-context cr))
         (description (%font-description-from-string font))
         (layout (%layout-new context)))
    (unwind-protect
         (progn
           ;; A fractional scale is a fractional resolution, which is exactly what
           ;; Pango wants: 1.5x glyph sizes are metrically real rather than a 2x
           ;; raster squeezed back down, so text stays crisp on a 3/2 output.
           (%pango-cairo-context-set-resolution context
                                                (float (* +default-dpi+ scale) 1.0d0))
           (%context-set-font-description context description)
           (%layout-set-font-description layout description)
           (%layout-set-text layout text -1)
           (when (and maximum-width (plusp maximum-width))
             (%layout-set-width layout
                                (round (* maximum-width scale +pango-scale+)))
             (%layout-set-ellipsize layout +ellipsize-end+)
             (%layout-set-single-paragraph-mode layout 1))
           (funcall function layout cr))
      (%object-unref layout)
      (%object-unref context)
      (%font-description-free description))))

(defun layout-extents (text font scale maximum-width)
  "The logical width and height of TEXT in device pixels at SCALE.
Returns (values WIDTH HEIGHT)."
  (let ((surface (%cairo-image-surface-create +cairo-format-argb32+ 1 1))
        (cr nil))
    (unwind-protect
         (progn
           (setf cr (%cairo-create surface))
           (call-with-layout
            cr text font scale maximum-width
            (lambda (layout cr)
              (declare (ignore cr))
              (cffi:with-foreign-objects ((ink '(:struct pango-rectangle))
                                          (logical '(:struct pango-rectangle)))
                (%layout-get-pixel-extents layout ink logical)
                (values (cffi:foreign-slot-value
                         logical '(:struct pango-rectangle) 'width)
                        (cffi:foreign-slot-value
                         logical '(:struct pango-rectangle) 'height))))))
      (when cr (%cairo-destroy cr))
      (%cairo-surface-destroy surface))))

;;; ---------------------------------------------------------------------------
;;; The caches
;;; ---------------------------------------------------------------------------
;;
;; Two tables: measurements, which answer in device pixels at scale 1, and
;; images, which answer at the scale and colour they were drawn with.  Both are
;; memos keyed by the values that change the answer, both are bounded, and a hit
;; allocates nothing but the key list.  Eviction is wholesale -- this is a memo,
;; not a policy -- and CLEAR-CACHE is what a configuration change or a stopped
;; session calls.

(defparameter +maximum-cache-entries+ 512
  "How many entries each cache keeps before it is emptied.

A bounded cache is the point; which entries survive is not.  A desktop has far
fewer titles and tab strips than this, so the limit is a guard against a title
that changes every frame, not a working set.")

(defvar *measurements* (make-hash-table :test #'equal)
  "Measurement cache: (TEXT FONT MAXIMUM-WIDTH) to (WIDTH . HEIGHT).")

(defvar *images* (make-hash-table :test #'equal)
  "Image cache: (TEXT FONT COLOUR SCALE MAXIMUM-WIDTH) to (OCTETS WIDTH HEIGHT).

OCTETS is the vector a draw item holds, so a hit hands back the same vector and a
frame that redraws the same title allocates nothing for it.")

(defvar *failed-fonts* (make-hash-table :test #'equal)
  "Font descriptions Pango could not shape with, so a failure is reported once.")

(defun clear-cache ()
  "Empty the measurement and image caches, and forget failed fonts.

Called when the configuration's font may have changed and when a session stops,
so one compositor's titles do not outlive it.  A font is part of every cache key,
so this is memory rather than correctness."
  (clrhash *measurements*)
  (clrhash *images*)
  (clrhash *failed-fonts*)
  (values))

(defun cache-size ()
  "How many cached measurements and images there are now.  Returns an integer."
  (+ (hash-table-count *measurements*) (hash-table-count *images*)))

(defun trim-cache (table)
  "Empty TABLE when it has grown past +MAXIMUM-CACHE-ENTRIES+."
  (when (> (hash-table-count table) +maximum-cache-entries+)
    (clrhash table)))

(defun fail-font (font condition)
  "Record FONT as unshapeable, report CONDITION once, and answer NIL.

The caller draws the bitmap font instead.  A font that fails once is not tried
again, so a title that cannot be shaped does not log a warning every frame."
  (unless (gethash font *failed-fonts*)
    (setf (gethash font *failed-fonts*) t)
    (srv:log-message :warn
                     "text: Pango could not shape with font ~S (~A); it uses the bitmap font"
                     font condition))
  nil)

;;; ---------------------------------------------------------------------------
;;; Measuring and drawing
;;; ---------------------------------------------------------------------------

(defun measure-text (text &key font maximum-width)
  "TEXT's width and height in layout pixels when shaped with FONT.

TEXT is a plain string.  FONT is a Pango font description such as \"Inter 10\",
or NIL for no measurement.  MAXIMUM-WIDTH, when given, is the width in layout
pixels the text is ellipsised to; the answer is then at most that wide.  The
answer is cached on the three values.

Returns two values: WIDTH and HEIGHT in layout pixels, both zero for empty text
or no font, or NIL and zero when Pango is unavailable or cannot shape the text,
which tells the caller to measure the bitmap font instead."
  (let ((maximum-width (and maximum-width (max 0 (round maximum-width)))))
    (cond
      ((or (null font) (zerop (length text)) (null (available-p)))
       (values (if (and font (zerop (length text))) 0 nil) 0))
      ((gethash font *failed-fonts*)
       (values nil 0))
      ((and maximum-width (zerop maximum-width))
       (values 0 0))
      (t
       (let ((key (list text font maximum-width)))
         (multiple-value-bind (cached present-p) (gethash key *measurements*)
           (if present-p
               (values (car cached) (cdr cached))
               (handler-case
                   (multiple-value-bind (width height)
                       (layout-extents text font 1 maximum-width)
                     (setf (gethash key *measurements*) (cons width height))
                     (trim-cache *measurements*)
                     (values width height))
                 (error (condition)
                   (fail-font font condition)
                   (values nil 0))))))))))

(defun set-source-colour (cr argb)
  "Make ARGB, a premultiplied 0xAARRGGBB colour, CR's source.

Cairo takes straight-alpha components and premultiplies them itself, so a
premultiplied channel is divided by the alpha first.  That makes a translucent
title colour come out the same as the bitmap font writes it; an opaque colour,
which is what a title should be, is unchanged."
  (let ((alpha (ldb (byte 8 24) argb)))
    (if (zerop alpha)
        (%cairo-set-source-rgba cr 0.0d0 0.0d0 0.0d0 0.0d0)
        (%cairo-set-source-rgba cr
                                (/ (float (ldb (byte 8 16) argb) 1.0d0) alpha)
                                (/ (float (ldb (byte 8 8) argb) 1.0d0) alpha)
                                (/ (float (ldb (byte 8 0) argb) 1.0d0) alpha)
                                (/ alpha 255.0d0)))))

(defun copy-surface (surface width height)
  "SURFACE's WIDTH x HEIGHT pixels as a fresh premultiplied ARGB8888 vector.

Cairo pads rows to a four-byte boundary and this copies row by row, so the
result is tightly packed whatever the stride.  The surface is flushed first,
which is what makes the pixels visible to a reader on a deferred backend.
Returns an (UNSIGNED-BYTE 8) vector of 4 * WIDTH * HEIGHT bytes."
  (%cairo-surface-flush surface)
  (let ((data (%cairo-image-surface-get-data surface))
        (stride (%cairo-image-surface-get-stride surface))
        (octets (make-array (* 4 width height)
                            :element-type '(unsigned-byte 8))))
    (cffi:with-pointer-to-vector-data (target octets)
      (loop for row from 0 below height
            do (cffi:foreign-funcall "memcpy"
                                     :pointer (cffi:inc-pointer target (* row 4 width))
                                     :pointer (cffi:inc-pointer data (* row stride))
                                     :size (* 4 width))))
    octets))

(defun render-text (text &key font colour (scale 1) maximum-width)
  "TEXT shaped with FONT and drawn in COLOUR as a cached ARGB8888 image.

TEXT is plain text, FONT a Pango description, COLOUR a premultiplied 0xAARRGGBB
value and SCALE the output scale: a whole number or a fraction such as 3/2.  A
fractional scale is a fractional Pango resolution, so a 3/2 title is drawn as real
1.5x glyphs rather than resampled.  MAXIMUM-WIDTH, when given, is the width in
layout pixels the text is ellipsised to.  The image is cached on all five values.

Returns three values: OCTETS, WIDTH and HEIGHT in device pixels.  Empty text
gives an empty vector and zero size; NIL, zero and zero mean Pango is unavailable
or could not shape the text, and the caller should draw the bitmap font."
  (let* ((scale (max 1 scale))
         (maximum-width (and maximum-width (max 0 (round maximum-width))))
         (key (list text font colour scale maximum-width)))
    (cond
      ((or (null font) (zerop (length text)) (null (available-p)))
       (values (if (and font (zerop (length text)))
                   (make-array 0 :element-type '(unsigned-byte 8))
                   nil)
               0 0))
      ((gethash font *failed-fonts*)
       (values nil 0 0))
      ((and maximum-width (zerop maximum-width))
       (values (make-array 0 :element-type '(unsigned-byte 8)) 0 0))
      (t
       (multiple-value-bind (cached present-p) (gethash key *images*)
         (if present-p
             (values (first cached) (second cached) (third cached))
             (multiple-value-bind (width height)
                 (layout-extents text font scale maximum-width)
               (if (or (zerop width) (zerop height))
                   (let ((octets (make-array 0 :element-type '(unsigned-byte 8))))
                     (setf (gethash key *images*) (list octets 0 0))
                     (trim-cache *images*)
                     (values octets 0 0))
                   (let ((surface (%cairo-image-surface-create
                                   +cairo-format-argb32+ width height))
                         (cr nil))
                     (unwind-protect
                          (progn
                            (setf cr (%cairo-create surface))
                            (call-with-layout
                             cr text font scale maximum-width
                             (lambda (layout cr)
                               (%pango-cairo-update-layout cr layout)
                               (set-source-colour cr colour)
                               (%pango-cairo-show-layout cr layout)))
                            (if (/= +cairo-status-success+
                                    (%cairo-surface-status surface))
                                (progn
                                  (fail-font font
                                             "cairo could not make an image surface")
                                  (values nil 0 0))
                                (let ((octets (copy-surface surface width height)))
                                  (setf (gethash key *images*)
                                        (list octets width height))
                                  (trim-cache *images*)
                                  (values octets width height))))
                       (when cr (%cairo-destroy cr))
                       (%cairo-surface-destroy surface))))))))))
)
