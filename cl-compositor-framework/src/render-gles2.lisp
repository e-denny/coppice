;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The GPU renderer: an EGL context on the render node, GLES2, and the same
;;;; scene pixman draws (docs/memory-and-rendering.md §6-§7).
;;;;
;;;; This is the second implementation of the renderer seam, and the point of the
;;;; seam is that it draws the *same* scene: `cf.scene` hands a target items, and
;;;; this file turns them into textures, quads and scissor rectangles.  Nothing
;;;; above it knows which renderer it is talking to, so a golden-image comparison
;;;; between two frames of one scene is a loop rather than a second harness.
;;;;
;;;; The context is surfaceless (EGL_PLATFORM_SURFACELESS_MESA) rather than GBM.
;;;; Mesa imports a *libdrm dumb buffer* -- the scanout buffer this stack already
;;;; owns -- into a texture and renders into it through a framebuffer, which is
;;;; the whole path a scanout buffer needs, so libgbm's allocator buys nothing
;;;; here and costs an API and a dependency.  One import mechanism then serves this
;;;; renderer's own textures, a scanout buffer, and a client's linux-dmabuf buffer
;;;; alike.
;;;;
;;;; Creating any EGL context here makes Mesa dlopen libwayland-client.so even on
;;;; the surfaceless platform, before any Wayland-shaped call is made.  So the
;;;; purity rule -- no libwayland, no libwlroots -- can only mean what it was
;;;; written to mean: *this* code links and calls neither.
;;;; scripts/purity-check.sh is the check.

(in-package #:cl-user)

(in-package #:cf.render.gles2)

;;; ---------------------------------------------------------------------------
;;; The libraries
;;; ---------------------------------------------------------------------------
;;
;; libEGL and libGLESv2 are driver APIs, which is the case CFFI is allowed for
;; here.  Both are loaded on demand rather than at load time: a machine with no GPU
;; must be able to run the reference renderer, and the framework must not turn
;; into "needs a GPU to start".
;;
;; The GL entry points are taken from libGLESv2 rather than through
;; EGL-GET-PROC-ADDRESS even though both work with Mesa: the ES library is the one
;; the loader points at the current context, it is what every GL binding links
;; against, and a table of 40 hand-fetched pointers would be 40 chances to get a
;; signature wrong for no gain.  The *EGL extensions* do go through
;; EGL-GET-PROC-ADDRESS, because they are not exported by any library.

(cffi:define-foreign-library libegl
  (:unix (:or "libEGL.so.1" "libEGL.so")))

(cffi:define-foreign-library libglesv2
  (:unix (:or "libGLESv2.so.2" "libGLESv2.so")))

;;; ---------------------------------------------------------------------------
;;; EGL, by hand
;;; ---------------------------------------------------------------------------
;;
;; No header is compiled against for any library in this tree: the constants are
;; spelled out, and the shapes are simple enough that a wrong one is a compile
;; error at the call site rather than a silent misread.

(defconstant +egl-platform-surfaceless-mesa+ #x31DD)
(defconstant +egl-opengl-es-api+ #x30A0)
(defconstant +egl-context-client-version+ #x3098)
(defconstant +egl-vendor+ #x3053)
(defconstant +egl-version+ #x3054)
(defconstant +egl-extensions+ #x3055)
(defconstant +egl-success+ #x3000)
(defconstant +egl-none+ #x3038)
(defconstant +egl-width+ #x3057)
(defconstant +egl-height+ #x3056)

;; EGL_EXT_image_dma_buf_import, and the modifier half of it.
(defconstant +egl-linux-dma-buf-ext+ #x3270)
(defconstant +egl-linux-drm-fourcc-ext+ #x3271)
(defconstant +egl-dma-buf-plane0-fd-ext+ #x3272)
(defconstant +egl-dma-buf-plane0-offset-ext+ #x3273)
(defconstant +egl-dma-buf-plane0-pitch-ext+ #x3274)
(defconstant +egl-dma-buf-plane0-modifier-lo-ext+ #x3443)
(defconstant +egl-dma-buf-plane0-modifier-hi-ext+ #x3444)

(defparameter +egl-plane0-fd-key+ #x3272
  "EGL_DMA_BUF_PLANE0_FD_EXT.

The plane keys are not evenly spaced: planes 0, 1 and 2 run 0x3272, 0x3275, 0x3278, and
plane 3 is 0x3440, after the modifier keys (eglext.h).  Computing `plane0 + 2n' answers
EGL_BAD_PARAMETER for a later plane while the same attributes written by hand are
accepted, so the keys are a table.")
(defparameter +egl-plane-fd-keys+ '(#x3272 #x3275 #x3278 #x3440))

;; DRM_FORMAT_MOD_LINEAR: what a libdrm dumb buffer is, and the only modifier this
;; stack asks for by default.
(defconstant +drm-format-mod-linear+ 0)

(defconstant +drm-format-mod-invalid+ #x00FFFFFFFFFFFFFF
  "DRM_FORMAT_MOD_INVALID: the modifier is whatever the driver derives.

linux-dmabuf allows a client to send this in a plane's modifier, meaning the import
should leave the layout implicit.  The EGL attributes are omitted for it rather than a
modifier being sent that the driver would reject.")

;; Four character codes, spelled the way the kernel spells them:
;; DRM_FORMAT_ARGB8888 is little-endian A,R,G,B, which is the word #x34325241.
(defconstant +drm-format-argb8888+ #x34325241)   ; "AR24"
(defconstant +drm-format-xrgb8888+ #x34325258)   ; "XR24"

(defconstant +egl-no-config-khr+ (cffi:null-pointer)
  "EGL_NO_CONFIG_KHR: a context without a config, when the display allows it.

EGL_KHR_no_config_context is what a renderer with no window needs: the config
describes a surface, and there is no surface.")

(cffi:defcfun ("eglGetProcAddress" %egl-get-proc-address) :pointer
  (name :string))

(cffi:defcfun ("eglInitialize" %egl-initialize) :unsigned-int
  (display :pointer) (major :pointer) (minor :pointer))

(cffi:defcfun ("eglTerminate" %egl-terminate) :unsigned-int
  (display :pointer))

(cffi:defcfun ("eglQueryString" %egl-query-string) :string
  (display :pointer) (name :int))

(cffi:defcfun ("eglBindAPI" %egl-bind-api) :unsigned-int
  (api :unsigned-int))

(cffi:defcfun ("eglCreateContext" %egl-create-context) :pointer
  (display :pointer) (config :pointer) (share-context :pointer) (attribs :pointer))

(cffi:defcfun ("eglDestroyContext" %egl-destroy-context) :unsigned-int
  (display :pointer) (context :pointer))

(cffi:defcfun ("eglMakeCurrent" %egl-make-current) :unsigned-int
  (display :pointer) (draw :pointer) (read :pointer) (context :pointer))

(cffi:defcfun ("eglGetError" %egl-get-error) :int)

(defun egl-proc (name)
  "The extension entry point NAME, or an error naming it.

eglGetProcAddress answers NULL for a function the driver does not have, and calling a
null pointer is a crash rather than a diagnosis; every extension call goes through here
so that a missing extension is a sentence.  NAME is the entry point's EGL spelling, and
the value is a foreign pointer ready for CFFI:FOREIGN-FUNCALL-POINTER."
  (let ((pointer (%egl-get-proc-address name)))
    (when (cffi:null-pointer-p pointer)
      (error "EGL entry point ~S is not available on this driver" name))
    pointer))

(defun egl-error-string (code)
  "The EGL error name for CODE, for a message; an unknown code is spelled in hex."
  (case code
    (#x3000 "EGL_SUCCESS") (#x3001 "EGL_NOT_INITIALIZED") (#x3002 "EGL_BAD_ACCESS")
    (#x3003 "EGL_BAD_ALLOC") (#x3004 "EGL_BAD_ATTRIBUTE") (#x3005 "EGL_BAD_CONFIG")
    (#x3006 "EGL_BAD_CONTEXT") (#x3007 "EGL_BAD_CURRENT_SURFACE")
    (#x3008 "EGL_BAD_DISPLAY") (#x3009 "EGL_BAD_MATCH") (#x300A "EGL_BAD_NATIVE_PIXMAP")
    (#x300B "EGL_BAD_NATIVE_WINDOW") (#x300C "EGL_BAD_PARAMETER")
    (#x300D "EGL_BAD_SURFACE") (#x300E "EGL_CONTEXT_LOST")
    (otherwise (format nil "EGL error #x~X" code))))

(define-condition gles2-error (error)
  ((detail :initarg :detail :initform nil :reader gles2-error-detail))
  (:report (lambda (condition stream)
             (format stream "GLES2 renderer: ~A"
                     (or (gles2-error-detail condition) "failed"))))
  (:documentation "A GPU renderer failure.  DETAIL is the reason, either a sentence
written here or the driver's own log."))

;;; ---------------------------------------------------------------------------
;;; GLES2, by hand
;;; ---------------------------------------------------------------------------
;;
;; Only what a compositor draws with: shaders, the two programs they make,
;; textures, a framebuffer, a scissor and a readback.  No buffers and no vertex
;; array objects (the ES2 specification lets a vertex attribute read client
;; memory, and a compositor's quads are two arrays of eight floats), and no
;; extensions beyond the ones EGL reported at open time.

(defconstant +gl-false+ 0)
(defconstant +gl-true+ 1)

(defconstant +gl-no-error+ 0)
(defconstant +gl-triangle-strip+ #x0005)
(defconstant +gl-triangles+ #x0004)
(defconstant +gl-blend+ #x0BE2)
(defconstant +gl-scissor-test+ #x0C11)
(defconstant +gl-depth-test+ #x0B71)
(defconstant +gl-color-buffer-bit+ #x00004000)
(defconstant +gl-one+ 1)
(defconstant +gl-one-minus-src-alpha+ #x0303)
(defconstant +gl-texture-2d+ #x0DE1)
(defconstant +gl-texture0+ #x84C0)
(defconstant +gl-texture-min-filter+ #x2801)
(defconstant +gl-texture-mag-filter+ #x2800)
(defconstant +gl-texture-wrap-s+ #x2802)
(defconstant +gl-texture-wrap-t+ #x2803)
(defconstant +gl-clamp-to-edge+ #x812F)
(defconstant +gl-nearest+ #x2600)
(defconstant +gl-linear+ #x2601)
(defconstant +gl-rgb+ #x1907)
(defconstant +gl-rgba+ #x1908)
;; The format a *client's* pixel is already in.  A wl_shm ARGB8888 or XRGB8888
;; pixel is a little-endian 0xAARRGGBB word, so its first byte in memory is blue;
;; a GL_RGBA upload puts that blue in the red channel and the screen has red and
;; blue exchanged.  GL_BGRA is GLES3 core and GL_EXT_texture_format_BGRA8888 in
;; GLES2.
(defconstant +gl-bgra+ #x80E1)
(defconstant +gl-extensions+ #x1F03)
(defconstant +gl-unsigned-byte+ #x1401)
(defconstant +gl-float+ #x1406)
(defconstant +gl-framebuffer+ #x8D40)
(defconstant +gl-color-attachment0+ #x8CE0)
(defconstant +gl-framebuffer-complete+ #x8CD5)
(defconstant +gl-unpack-alignment+ #x0CF5)
(defconstant +gl-pack-alignment+ #x0D05)
(defconstant +gl-vertex-shader+ #x8B31)
(defconstant +gl-fragment-shader+ #x8B30)
(defconstant +gl-compile-status+ #x8B81)
(defconstant +gl-link-status+ #x8B82)
(defconstant +gl-info-log-length+ #x8B84)
;; GL_STRING queries, for what the context says about itself.
(defconstant +gl-version+ #x1F02)
(defconstant +gl-renderer+ #x1F01)

(cffi:defcfun ("glGetString" %gl-get-string) :pointer
  (name :unsigned-int))

(cffi:defcfun ("glGetError" %gl-get-error) :unsigned-int)

(cffi:defcfun ("glCreateShader" %gl-create-shader) :unsigned-int
  (type :unsigned-int))

(cffi:defcfun ("glShaderSource" %gl-shader-source) :void
  (shader :unsigned-int) (count :int) (string :pointer) (length :pointer))

(cffi:defcfun ("glCompileShader" %gl-compile-shader) :void
  (shader :unsigned-int))

(cffi:defcfun ("glGetShaderiv" %gl-get-shader-iv) :void
  (shader :unsigned-int) (pname :unsigned-int) (params :pointer))

(cffi:defcfun ("glGetShaderInfoLog" %gl-get-shader-info-log) :void
  (shader :unsigned-int) (buf-size :int) (length :pointer) (log :pointer))

(cffi:defcfun ("glDeleteShader" %gl-delete-shader) :void
  (shader :unsigned-int))

(cffi:defcfun ("glCreateProgram" %gl-create-program) :unsigned-int)

(cffi:defcfun ("glAttachShader" %gl-attach-shader) :void
  (program :unsigned-int) (shader :unsigned-int))

(cffi:defcfun ("glLinkProgram" %gl-link-program) :void
  (program :unsigned-int))

(cffi:defcfun ("glGetProgramiv" %gl-get-program-iv) :void
  (program :unsigned-int) (pname :unsigned-int) (params :pointer))

(cffi:defcfun ("glGetProgramInfoLog" %gl-get-program-info-log) :void
  (program :unsigned-int) (buf-size :int) (length :pointer) (log :pointer))

(cffi:defcfun ("glDeleteProgram" %gl-delete-program) :void
  (program :unsigned-int))

(cffi:defcfun ("glUseProgram" %gl-use-program) :void
  (program :unsigned-int))

(cffi:defcfun ("glGetAttribLocation" %gl-get-attrib-location) :int
  (program :unsigned-int) (name :string))

(cffi:defcfun ("glGetUniformLocation" %gl-get-uniform-location) :int
  (program :unsigned-int) (name :string))

(cffi:defcfun ("glUniform1i" %gl-uniform-1i) :void
  (location :int) (value :int))

(cffi:defcfun ("glUniform4f" %gl-uniform-4f) :void
  (location :int) (x :float) (y :float) (z :float) (w :float))

(cffi:defcfun ("glUniform1f" %gl-uniform-1f) :void
  (location :int) (value :float))

(cffi:defcfun ("glUniform2f" %gl-uniform-2f) :void
  (location :int) (x :float) (y :float))

(cffi:defcfun ("glUniformMatrix3fv" %gl-uniform-matrix-3fv) :void
  (location :int) (count :int) (transpose :unsigned-char) (value :pointer))

(cffi:defcfun ("glEnableVertexAttribArray" %gl-enable-vertex-attrib-array) :void
  (index :unsigned-int))

(cffi:defcfun ("glVertexAttribPointer" %gl-vertex-attrib-pointer) :void
  (index :unsigned-int) (size :int) (type :unsigned-int) (normalized :unsigned-char)
  (stride :int) (pointer :pointer))

(cffi:defcfun ("glGenTextures" %gl-gen-textures) :void
  (count :int) (textures :pointer))

(cffi:defcfun ("glBindTexture" %gl-bind-texture) :void
  (target :unsigned-int) (texture :unsigned-int))

(cffi:defcfun ("glDeleteTextures" %gl-delete-textures) :void
  (count :int) (textures :pointer))

(cffi:defcfun ("glTexImage2D" %gl-tex-image-2d) :void
  (target :unsigned-int) (level :int) (internal-format :int)
  (width :int) (height :int) (border :int)
  (format :unsigned-int) (type :unsigned-int) (pixels :pointer))

(cffi:defcfun ("glTexSubImage2D" %gl-tex-sub-image-2d) :void
  (target :unsigned-int) (level :int) (xoffset :int) (yoffset :int)
  (width :int) (height :int) (format :unsigned-int) (type :unsigned-int)
  (pixels :pointer))

(cffi:defcfun ("glTexParameteri" %gl-tex-parameter-i) :void
  (target :unsigned-int) (pname :unsigned-int) (param :int))

(cffi:defcfun ("glGenFramebuffers" %gl-gen-framebuffers) :void
  (count :int) (framebuffers :pointer))

(cffi:defcfun ("glBindFramebuffer" %gl-bind-framebuffer) :void
  (target :unsigned-int) (framebuffer :unsigned-int))

(cffi:defcfun ("glFramebufferTexture2D" %gl-framebuffer-texture-2d) :void
  (target :unsigned-int) (attachment :unsigned-int) (texture-target :unsigned-int)
  (texture :unsigned-int) (level :int))

(cffi:defcfun ("glDeleteFramebuffers" %gl-delete-framebuffers) :void
  (count :int) (framebuffers :pointer))

(cffi:defcfun ("glCheckFramebufferStatus" %gl-check-framebuffer-status) :unsigned-int
  (target :unsigned-int))

(cffi:defcfun ("glViewport" %gl-viewport) :void
  (x :int) (y :int) (width :int) (height :int))

(cffi:defcfun ("glScissor" %gl-scissor) :void
  (x :int) (y :int) (width :int) (height :int))

(cffi:defcfun ("glEnable" %gl-enable) :void (capability :unsigned-int))
(cffi:defcfun ("glDisable" %gl-disable) :void (capability :unsigned-int))

(cffi:defcfun ("glClear" %gl-clear) :void (mask :unsigned-int))

(cffi:defcfun ("glClearColor" %gl-clear-color) :void
  (red :float) (green :float) (blue :float) (alpha :float))

(cffi:defcfun ("glDrawArrays" %gl-draw-arrays) :void
  (mode :unsigned-int) (first :int) (count :int))

(cffi:defcfun ("glReadPixels" %gl-read-pixels) :void
  (x :int) (y :int) (width :int) (height :int)
  (format :unsigned-int) (type :unsigned-int) (pixels :pointer))

(cffi:defcfun ("glPixelStorei" %gl-pixel-store-i) :void
  (pname :unsigned-int) (param :int))

(cffi:defcfun ("glBlendFunc" %gl-blend-func) :void
  (source :unsigned-int) (destination :unsigned-int))

(cffi:defcfun ("glFinish" %gl-finish) :void)
(cffi:defcfun ("glFlush" %gl-flush) :void)

;;; ---------------------------------------------------------------------------
;;; Geometry: the same answers the pixman renderer gives, in another vocabulary
;;; ---------------------------------------------------------------------------
;;
;; These are the functions the golden comparison rests on, and they are pure: a
;; rectangle in device pixels becomes four positions in clip space, a source
;; rectangle becomes four texture coordinates through the seam's own transform
;; matrix, and a region becomes scissor rectangles.  A test can check all three
;; without a GPU, which is the point of separating them from the drawing.

(defun premultiplied-components (argb)
  "ARGB as four floats in 0..1, in the order a premultiplied GL colour wants.

ARGB is a 32-bit 0xAARRGGBB word whose colour channels are already premultiplied, as
cf.render requires, and GL's blending is configured for a premultiplied source (ONE,
ONE-MINUS-SRC-ALPHA).  So each component is divided by 255 and nothing else: no
unpremultiply happens here, which is how a translucent rectangle comes out the same
colour pixman's OVER produces.  Returns four values: red, green, blue, alpha."
  (values (/ (ldb (byte 8 16) argb) 255.0)
          (/ (ldb (byte 8 8) argb) 255.0)
          (/ (ldb (byte 8 0) argb) 255.0)
          (/ (ldb (byte 8 24) argb) 255.0)))

(defun quad-positions (x y width height target-width target-height &key (flip-y t))
  "Eight floats: the corners of a device rectangle in GL clip space, as a strip.

X and Y are the rectangle's top-left corner in device pixels, WIDTH and HEIGHT its
size, and TARGET-WIDTH and TARGET-HEIGHT the device size of the target it is drawn
into, which is what maps device pixels onto the -1..1 clip range.

GL's clip space has y up and the compositor's device space has y down, so the top-left
corner is the *first* pair and its y is flipped here, once, instead of in every draw.
The order is a triangle strip: (x,y) (x+w,y) (x,y+h) (x+w,y+h).

FLIP-Y is not a style choice: whether clip-space +1 is the frame's top or its bottom
depends on where the target's pixels *go next*.  A framebuffer object this renderer
owns is read back with glReadPixels, which hands back the bottom row first, so the
readback reverses it and clip +1 must be the frame's top.  A target over a dma-buf is
read by the CRTC (or a client) as memory, whose first row is the frame's top and which
GL calls window y = 0 -- so there clip -1 must be the frame's top.  Getting this
backwards draws a working frame upside down, which a golden comparison catches and
nothing in the frame itself does."
  (let ((left (- (* 2.0 (/ x target-width)) 1.0))
        (right (- (* 2.0 (/ (+ x width) target-width)) 1.0))
        (top (- 1.0 (* 2.0 (/ y target-height))))
        (bottom (- 1.0 (* 2.0 (/ (+ y height) target-height)))))
    (if flip-y
        (vector left top right top left bottom right bottom)
        ;; The other way up: the top of the device rectangle is clip space -1.
        (vector left (- top) right (- top) left (- bottom) right (- bottom)))))

(defun quad-texcoords (width height buffer-width buffer-height transform)
  "Eight floats: texture coordinates for a WIDTH x HEIGHT destination rectangle.

WIDTH and HEIGHT are the destination rectangle in device pixels, BUFFER-WIDTH and
BUFFER-HEIGHT the source buffer's pixels, and TRANSFORM one of the wl_output.transform
values the buffer is shown with.  Returns a vector of eight floats: four (u, v) pairs,
one per strip corner, in the order QUAD-POSITIONS emits them.

The source point for each corner comes from the seam's TRANSFORM-MATRIX -- the same
nine numbers pixman is given -- divided by the buffer's size to become a texture
coordinate in 0..1.  Sharing the matrix is what makes the eight transforms one table
rather than two implementations that agree by inspection.

A texture's row 0 is the buffer's first row, and the compositor's y axis is top-down,
so v needs no flip; the flip a reader might expect is in the positions."
  (let ((matrix (cf.render:transform-matrix buffer-width buffer-height width height transform)))
    (destructuring-bind (a b tx c d ty &rest _) matrix
      (declare (ignore _))
      (flet ((source (dx dy)
               ;; COERCE, not just divide: an exact division of two integers is an
               ;; integer in Lisp, and a texture coordinate of 0 is not a float.
               (let ((sx (coerce (+ (* a dx) (* b dy) tx) 'single-float))
                     (sy (coerce (+ (* c dx) (* d dy) ty) 'single-float)))
                 (values (/ sx (coerce buffer-width 'single-float))
                         (/ sy (coerce buffer-height 'single-float))))))
        (multiple-value-bind (u0 v0) (source 0 0)
          (multiple-value-bind (u1 v1) (source width 0)
            (multiple-value-bind (u2 v2) (source 0 height)
              (multiple-value-bind (u3 v3) (source width height)
                (vector u0 v0 u1 v1 u2 v2 u3 v3)))))))))

(defun scissor-rects (region target-width target-height &key (flip-y t))
  "REGION as (X Y WIDTH HEIGHT) rectangles clamped to the target, GL's y flipped.

REGION is a cf.render region, TARGET-WIDTH and TARGET-HEIGHT the target's device size.
FLIP-Y says the target is one this renderer reads back, so clip row 0 is the frame's
bottom and each rectangle's y is measured from there; NIL leaves y as the CRTC will
read it.

An empty clip answers an empty list, and the caller draws nothing: that is the same
answer pixman gives for an empty clip region, and the scene depends on it."
  (loop for (x y width height) in (region-rectangles region)
        for x1 = (max 0 x)
        for y1 = (max 0 y)
        for x2 = (min target-width (+ x width))
        for y2 = (min target-height (+ y height))
        when (and (< x1 x2) (< y1 y2))
          collect (list x1 (if flip-y (- target-height y2) y1)
                        (- x2 x1) (- y2 y1))))

;;; ---------------------------------------------------------------------------
;;; Readback: GL's RGBA rows, bottom-up, to the compositor's ARGB words, top-down
;;; ---------------------------------------------------------------------------
;;
;; A pixman target's pixels *are* the frame: a wl_shm mapping or a dumb buffer in
;; ARGB8888, premultiplied, little-endian, row 0 at the top.  A framebuffer
;; object's pixels are not addressable at all, so readback is glReadPixels --
;; which returns bytes R,G,B,A per pixel and starts at the *bottom* row.  Two
;; transformations happen here, and both are the kind of detail that silently
;; inverts an image: the rows are reversed and the R and B bytes are swapped, so
;; the result has the same meaning as TARGET-OCTETS-COPY on the other renderer.

(defun rgba-bytes-to-argb (pointer width height &key (bottom-up-p t))
  "Read WIDTH x HEIGHT RGBA bytes at POINTER as premultiplied ARGB words, top-down.

POINTER is foreign memory holding four bytes per pixel, R,G,B,A, and the value is a
fresh (UNSIGNED-BYTE 8) vector of WIDTH x HEIGHT x 4 octets holding 0xAARRGGBB words
with the frame's first row first, ready to be compared against a pixman target.

BOTTOM-UP-P says the bytes arrive with the frame's last row first, which is what
glReadPixels returns: GL's row 0 is the bottom of the window, so a target the renderer
reads back (TARGET-FLIP-Y true, frame row 0 at the top of the framebuffer) comes out
reversed and must be turned over.  A target over a dma-buf is the other way round --
the CRTC reads memory top-down and the renderer draws into it accordingly -- and a
readback of *that* is already top-down: turning it over is a screenshot upside down.
Getting this wrong is invisible where every other check lives, because the readback is
only used for screenshots and tests."
  (let* ((stride (* width 4))
         (octets (make-array (* stride height) :element-type '(unsigned-byte 8))))
    (dotimes (row height)
      (let ((source-row (if bottom-up-p (- height 1 row) row))
            (destination (* row stride)))
        (dotimes (column width)
          (let ((source (+ (* source-row stride) (* column 4)))
                (target (+ destination (* column 4))))
            (setf (aref octets target) (cffi:mem-aref pointer :unsigned-char (+ source 2))
                  (aref octets (+ target 1)) (cffi:mem-aref pointer :unsigned-char (+ source 1))
                  (aref octets (+ target 2)) (cffi:mem-aref pointer :unsigned-char source)
                  (aref octets (+ target 3)) (cffi:mem-aref pointer :unsigned-char (+ source 3)))))))
    octets))

;;; ---------------------------------------------------------------------------
;;; dma-buf formats
;;; ---------------------------------------------------------------------------
;;
;; What the driver can import, and with which modifiers, is the whole of
;; linux-dmabuf's format feedback.  It is asked here, once, at open time: the
;; answer is a property of the device and the driver, not of a frame, and a
;; client's params object needs it synchronously.

(defun fourcc-string (fourcc)
  "The four characters a DRM format code is spelled with, e.g. 0x34325241 -> \"AR24\".

FOURCC is the little-endian 32-bit code DRM and linux-dmabuf share; the value is the
name as a four-character string, which is what a log line or an error message wants."
  (let ((code fourcc))
    (coerce (loop repeat 4
                  collect (code-char (ldb (byte 8 0) code))
                  do (setf code (ash code -8)))
            'string)))

(defun query-dmabuf-formats (display)
  "A list of (FOURCC . MODIFIERS) for every format DISPLAY can import.

DISPLAY is the open EGL display.  MODIFIERS is a list of 64-bit modifier values; a
format with none importable is still listed with an empty list, which is the
difference between `the driver has never heard of this format' and `it can import it
but not with the tiling the client chose'."
  (let ((formats-fn (egl-proc "eglQueryDmaBufFormatsEXT"))
        (modifiers-fn (egl-proc "eglQueryDmaBufModifiersEXT")))
    (cffi:with-foreign-object (count :int)
      (cffi:foreign-funcall-pointer formats-fn ()
        :pointer display :int 0 :pointer (cffi:null-pointer) :pointer count)
      (let ((total (cffi:mem-ref count :int)))
        (if (zerop total)
            '()
            (cffi:with-foreign-object (array :int total)
              (cffi:foreign-funcall-pointer formats-fn ()
                :pointer display :int total :pointer array :pointer count)
              (loop for index below total
                    for format = (cffi:mem-aref array :int index)
                    collect (cons format (query-dmabuf-modifiers modifiers-fn display format)))))))))

(defconstant +modifier-capacity+ 64
  "How many modifiers to ask for per format.

Mesa's own lists run under ten for every format tried, and a format with more is a
format whose first 64 are as good as any: the list is a capability, not a contract,
and a modifier this renderer does not claim makes a client fall back -- which is the
safe direction.  One call with real arrays rather than two calls with NULL, because a
NULL array plus a count pointer is not accepted by every version of this extension and
a segfault is a poor way to learn that.")

(defun query-dmabuf-modifiers (modifiers-fn display format)
  "The modifiers FORMAT can be imported with, as a list of integers.

MODIFIERS-FN is the driver's eglQueryDmaBufModifiersEXT, passed in so the entry point
is looked up once per query rather than once per format; DISPLAY is the EGL display and
FORMAT a DRM fourcc.  At most +MODIFIER-CAPACITY+ modifiers are reported, which is a
capability answer rather than a complete one."
  (cffi:with-foreign-objects ((array :uint64 +modifier-capacity+)
                              (external :unsigned-char +modifier-capacity+)
                              (count :int))
    (setf (cffi:mem-ref count :int) 0)
    (cffi:foreign-funcall-pointer modifiers-fn ()
      :pointer display :int format :int +modifier-capacity+
      :pointer array :pointer external :pointer count)
    (loop for index below (min +modifier-capacity+ (cffi:mem-ref count :int))
          collect (cffi:mem-aref array :uint64 index))))

;;; ---------------------------------------------------------------------------
;;; Programs
;;; ---------------------------------------------------------------------------
;;
;; Two programs, because the two shapes of drawing are "a solid rectangle" (a
;; background, a border) and "an image" (a client's buffer, the cursor).  GLSL ES
;; 1.00: the shaders are the smallest thing that can express a premultiplied
;; texture drawn through a texture-coordinate transform, and a colour that is
;; already premultiplied.

(defparameter *vertex-shader* "
attribute vec2 position;
attribute vec2 texcoord;
varying vec2 v_texcoord;
void main() {
    v_texcoord = texcoord;
    gl_Position = vec4(position, 0.0, 1.0);
}
")

(defparameter *texture-fragment-shader* "
precision mediump float;
varying vec2 v_texcoord;
uniform sampler2D texture_sampler;
uniform int opaque_source;
uniform float opacity;
void main() {
    vec4 colour = texture2D(texture_sampler, v_texcoord);
    // An XRGB8888 buffer's fourth byte is undefined, so it is uploaded as RGBA like
    // everything else -- GLES2 has no UNPACK_ROW_LENGTH, and the stride is four bytes
    // whatever the format says -- and its alpha is forced to 1 here instead.
    gl_FragColor = (opaque_source == 1 ? vec4(colour.rgb, 1.0) : colour) * opacity;
}
")

(defparameter *clipped-vertex-shader* "
attribute vec2 position;
attribute vec2 texcoord;
attribute vec2 pixel_position;
varying vec2 v_texcoord;
varying vec2 v_pixel_position;
void main() {
    v_texcoord = texcoord;
    v_pixel_position = pixel_position;
    gl_Position = vec4(position, 0.0, 1.0);
}
")

(defparameter *clipped-texture-fragment-shader* "
#ifdef GL_FRAGMENT_PRECISION_HIGH
precision highp float;
#else
precision mediump float;
#endif
varying vec2 v_texcoord;
varying vec2 v_pixel_position;
uniform sampler2D texture_sampler;
uniform int opaque_source;
uniform float opacity;
uniform vec2 clip_size;
uniform vec4 clip_radii;
float rounded_clip_coverage(vec2 p) {
    if (p.x < 0.0 || p.y < 0.0 || p.x > clip_size.x || p.y > clip_size.y) {
        return 0.0;
    }
    float limit = floor(min(clip_size.x, clip_size.y) * 0.5);
    vec4 r = min(clip_radii, vec4(limit));
    if (p.x < r.x && p.y < r.x) {
        return clamp(0.5 + r.x - distance(p, vec2(r.x, r.x)), 0.0, 1.0);
    }
    if (p.x > clip_size.x - r.y && p.y < r.y) {
        return clamp(0.5 + r.y - distance(p, vec2(clip_size.x - r.y, r.y)), 0.0, 1.0);
    }
    if (p.x > clip_size.x - r.z && p.y > clip_size.y - r.z) {
        return clamp(0.5 + r.z
                     - distance(p, vec2(clip_size.x - r.z, clip_size.y - r.z)), 0.0, 1.0);
    }
    if (p.x < r.w && p.y > clip_size.y - r.w) {
        return clamp(0.5 + r.w - distance(p, vec2(r.w, clip_size.y - r.w)), 0.0, 1.0);
    }
    return 1.0;
}
void main() {
    vec4 colour = texture2D(texture_sampler, v_texcoord);
    float coverage = rounded_clip_coverage(v_pixel_position);
    gl_FragColor = (opaque_source == 1 ? vec4(colour.rgb, 1.0) : colour) * coverage * opacity;
}
")

(defparameter *color-texture-fragment-shader* "
#ifdef GL_FRAGMENT_PRECISION_HIGH
precision highp float;
#else
precision mediump float;
#endif
varying vec2 v_texcoord;
varying vec2 v_pixel_position;
uniform sampler2D texture_sampler;
uniform int opaque_source;
uniform float opacity;
uniform vec2 clip_size;
uniform vec4 clip_radii;
uniform int source_mode;
uniform int output_mode;
uniform float source_gamma;
uniform float output_gamma;
uniform float source_ref;
uniform float source_max;
uniform float output_ref;
uniform float output_max;
uniform mat3 source_to_output;

float rounded_clip_coverage(vec2 p) {
    if (p.x < 0.0 || p.y < 0.0 || p.x > clip_size.x || p.y > clip_size.y) {
        return 0.0;
    }
    float limit = floor(min(clip_size.x, clip_size.y) * 0.5);
    vec4 r = min(clip_radii, vec4(limit));
    if (p.x < r.x && p.y < r.x) {
        return clamp(0.5 + r.x - distance(p, vec2(r.x, r.x)), 0.0, 1.0);
    }
    if (p.x > clip_size.x - r.y && p.y < r.y) {
        return clamp(0.5 + r.y - distance(p, vec2(clip_size.x - r.y, r.y)), 0.0, 1.0);
    }
    if (p.x > clip_size.x - r.z && p.y > clip_size.y - r.z) {
        return clamp(0.5 + r.z
                     - distance(p, vec2(clip_size.x - r.z, clip_size.y - r.z)), 0.0, 1.0);
    }
    if (p.x < r.w && p.y > clip_size.y - r.w) {
        return clamp(0.5 + r.w - distance(p, vec2(r.w, clip_size.y - r.w)), 0.0, 1.0);
    }
    return 1.0;
}

float pq_eotf(float value) {
    float v = clamp(value, 0.0, 1.0);
    float p = pow(v, 1.0 / 78.84375);
    float numerator = max(p - 0.8359375, 0.0);
    float denominator = max(18.8515625 - 18.6875 * p, 1e-6);
    return pow(numerator / denominator, 1.0 / 0.1593017578125);
}

float pq_oetf(float luminance) {
    float y = max(luminance, 0.0);
    float p = pow(y, 0.1593017578125);
    return pow((0.8359375 + 18.8515625 * p) / (1.0 + 18.6875 * p), 78.84375);
}

float hlg_inverse(float value) {
    float v = clamp(value, 0.0, 1.0);
    if (v <= 0.5) {
        return v * v / 3.0;
    }
    return (exp((v - 0.55991073) / 0.17883277) + 0.28466892) / 12.0;
}

float hlg_forward(float linear) {
    float l = clamp(linear, 0.0, 1.0);
    if (l <= 1.0 / 12.0) {
        return sqrt(3.0 * l);
    }
    return 0.17883277 * log(12.0 * l - 0.28466892) + 0.55991073;
}

vec3 decode_color(vec3 c, int mode, float gamma, float ref_lum, float max_lum) {
    if (mode == 0) {
        vec3 v = clamp(c, 0.0, 1.0);
        vec3 lo = v / 12.92;
        vec3 hi = pow((v + 0.055) / 1.055, vec3(2.4));
        return mix(lo, hi, step(vec3(0.04045), v));
    }
    if (mode == 1) {
        return sign(c) * pow(abs(c), vec3(gamma));
    }
    if (mode == 2) {
        return c;
    }
    if (mode == 3) {
        vec3 v = clamp(c, 0.0, 1.0);
        return vec3(pq_eotf(v.r), pq_eotf(v.g), pq_eotf(v.b)) * 10000.0 / ref_lum;
    }
    if (mode == 4) {
        vec3 v = clamp(c, 0.0, 1.0);
        return vec3(hlg_inverse(v.r), hlg_inverse(v.g), hlg_inverse(v.b))
               * max_lum / ref_lum;
    }
    return c * 80.0 / ref_lum;
}

vec3 encode_color(vec3 c, int mode, float gamma, float ref_lum, float max_lum) {
    if (mode == 0) {
        vec3 v = max(c, vec3(0.0));
        vec3 lo = v * 12.92;
        vec3 hi = 1.055 * pow(v, vec3(1.0 / 2.4)) - 0.055;
        return mix(lo, hi, step(vec3(0.0031308), v));
    }
    if (mode == 1) {
        return sign(c) * pow(abs(c), vec3(1.0 / gamma));
    }
    if (mode == 2) {
        return c;
    }
    if (mode == 3) {
        vec3 n = clamp(c * ref_lum / 10000.0, 0.0, 1.0);
        return vec3(pq_oetf(n.r), pq_oetf(n.g), pq_oetf(n.b));
    }
    if (mode == 4) {
        vec3 l = clamp(c * ref_lum / max_lum, 0.0, 1.0);
        return vec3(hlg_forward(l.r), hlg_forward(l.g), hlg_forward(l.b));
    }
    return c * ref_lum / 80.0;
}

void main() {
    vec4 colour = texture2D(texture_sampler, v_texcoord);
    if (opaque_source == 1) {
        colour = vec4(colour.rgb, 1.0);
    }
    if (colour.a > 0.0) {
        vec3 straight = colour.rgb / colour.a;
        vec3 linear_in = decode_color(straight, source_mode, source_gamma,
                                      source_ref, source_max);
        vec3 linear_out = source_to_output * linear_in;
        float limit = output_max / output_ref;
        linear_out = clamp(linear_out, vec3(0.0), vec3(limit));
        vec3 straight_out = clamp(encode_color(linear_out, output_mode, output_gamma,
                                               output_ref, output_max), 0.0, 1.0);
        colour = vec4(straight_out * colour.a, colour.a);
    }
    float coverage = rounded_clip_coverage(v_pixel_position);
    gl_FragColor = colour * coverage * opacity;
}
")

(defparameter *solid-fragment-shader* "
precision mediump float;
uniform vec4 colour;
uniform float opacity;
void main() {
    gl_FragColor = colour * opacity;
}
")

(defparameter *rounded-fragment-shader* "
#ifdef GL_FRAGMENT_PRECISION_HIGH
precision highp float;
#else
precision mediump float;
#endif
varying vec2 v_texcoord;
uniform vec4 colour;
uniform vec2 size;
uniform float radius;
uniform float thickness;
uniform float opacity;
// The signed distance to a rounded rectangle, negative inside.  v_texcoord is the
// fragment's position in device pixels from the rectangle's top-left corner.
float rounded_distance(vec2 p, vec2 half_size, float r) {
    vec2 q = abs(p - half_size) - (half_size - vec2(r));
    return length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - r;
}
void main() {
    float r = min(max(radius, 0.0), min(size.x, size.y) * 0.5);
    float distance_inside = -rounded_distance(v_texcoord, size * 0.5, r);
    // Half a pixel of ramp either side of a boundary, and a band of THICKNESS for a
    // border: the same coverage the reference renderer's mask carries.
    float coverage = thickness > 0.0
        ? clamp(0.5 + min(distance_inside, thickness - distance_inside), 0.0, 1.0)
        : clamp(0.5 + distance_inside, 0.0, 1.0);
    gl_FragColor = colour * coverage * opacity;
}
")

(defparameter *textured-rounded-fragment-shader* "
#ifdef GL_FRAGMENT_PRECISION_HIGH
precision highp float;
#else
precision mediump float;
#endif
varying vec2 v_texcoord;
uniform sampler2D texture_sampler;
uniform vec2 size;
uniform float radius;
uniform float opacity;
uniform vec2 uv_origin;
uniform vec2 uv_scale;
float rounded_distance(vec2 p, vec2 half_size, float r) {
    vec2 q = abs(p - half_size) - (half_size - vec2(r));
    return length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - r;
}
void main() {
    vec2 uv = uv_origin + v_texcoord * uv_scale;
    vec4 colour = texture2D(texture_sampler, uv);
    float r = min(max(radius, 0.0), min(size.x, size.y) * 0.5);
    float distance_inside = -rounded_distance(v_texcoord, size * 0.5, r);
    float coverage = clamp(0.5 + distance_inside, 0.0, 1.0);
    gl_FragColor = colour * coverage * opacity;
}
")

(defparameter *blur-fragment-shader* "
precision mediump float;
varying vec2 v_texcoord;
uniform sampler2D texture_sampler;
uniform vec2 texel_size;
uniform vec2 direction;
uniform float blur_step;
uniform float opacity;
void main() {
    vec2 s = direction * texel_size * blur_step;
    vec4 c = texture2D(texture_sampler, v_texcoord) * (70.0 / 256.0);
    c += (texture2D(texture_sampler, v_texcoord + s)
          + texture2D(texture_sampler, v_texcoord - s)) * (56.0 / 256.0);
    c += (texture2D(texture_sampler, v_texcoord + 2.0 * s)
          + texture2D(texture_sampler, v_texcoord - 2.0 * s)) * (28.0 / 256.0);
    c += (texture2D(texture_sampler, v_texcoord + 3.0 * s)
          + texture2D(texture_sampler, v_texcoord - 3.0 * s)) * (8.0 / 256.0);
    c += (texture2D(texture_sampler, v_texcoord + 4.0 * s)
          + texture2D(texture_sampler, v_texcoord - 4.0 * s)) * (1.0 / 256.0);
    gl_FragColor = c * opacity;
}
")

(defparameter *shadow-fragment-shader* "
#ifdef GL_FRAGMENT_PRECISION_HIGH
precision highp float;
#else
precision mediump float;
#endif
varying vec2 v_texcoord;
uniform vec4 colour;
uniform vec2 size;
uniform float radius;
uniform float blur;
uniform float opacity;
float rounded_distance(vec2 p, vec2 half_size, float r) {
    vec2 q = abs(p - half_size) - (half_size - vec2(r));
    return length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - r;
}
void main() {
    float inset = max(blur, 0.0);
    vec2 shape_size = size - vec2(inset * 2.0);
    if (shape_size.x <= 0.0 || shape_size.y <= 0.0) {
        gl_FragColor = vec4(0.0);
        return;
    }
    vec2 p = v_texcoord - vec2(inset);
    float r = min(max(radius, 0.0), min(shape_size.x, shape_size.y) * 0.5);
    float d = rounded_distance(p, shape_size * 0.5, r);
    float coverage = blur > 0.0
        ? clamp(0.5 - d / (2.0 * blur), 0.0, 1.0)
        : clamp(0.5 - d, 0.0, 1.0);
    gl_FragColor = colour * coverage * opacity;
}
")

(defstruct (program (:constructor %make-program))
  (id 0 :type (unsigned-byte 32))
  (position -1 :type fixnum)
  (texcoord -1 :type fixnum)
  (texture-sampler -1 :type fixnum)
  (opaque-source -1 :type fixnum)
  (colour -1 :type fixnum)
  ;; The rounded program's geometry: the shape's size in device pixels, its corner
  ;; radius, and the border band's thickness (0 for a filled shape).
  (size -1 :type fixnum)
  (radius -1 :type fixnum)
  (thickness -1 :type fixnum)
  ;; The effect programs' uniforms: per-node opacity, the directional blur's texel
  ;; step, and the textured rounded shader's source-coordinate mapping and shape.
  (opacity -1 :type fixnum)
  (texel-size -1 :type fixnum)
  (direction -1 :type fixnum)
  (blur-step -1 :type fixnum)
  (uv-origin -1 :type fixnum)
  (uv-scale -1 :type fixnum)
  (blur -1 :type fixnum)
  ;; A named effect shader's 0..1 progress and the rectangle's logical size.
  (progress -1 :type fixnum)
  ;; The clipped texture program's destination local position attribute and rounded
  ;; clip uniforms: clip rectangle size and its (top-left top-right bottom-right
  ;; bottom-left) corner radii in device pixels.
  (pixel-position -1 :type fixnum)
  (clip-size -1 :type fixnum)
  (clip-radii -1 :type fixnum)
  ;; The colour-transform program's transfer modes, curve parameters, luminance
  ;; range and linear-RGB primaries matrix.
  (source-mode -1 :type fixnum)
  (output-mode -1 :type fixnum)
  (source-gamma -1 :type fixnum)
  (output-gamma -1 :type fixnum)
  (source-ref -1 :type fixnum)
  (source-max -1 :type fixnum)
  (output-ref -1 :type fixnum)
  (output-max -1 :type fixnum)
  (source-to-output -1 :type fixnum))

(defun compile-shader (type source what)
  "Compile one shader; signal GLES2-ERROR with the driver's own log if it fails.

TYPE is +GL-VERTEX-SHADER+ or +GL-FRAGMENT-SHADER+, SOURCE the GLSL text, and WHAT a
short name for the shader to open the message with.  The value is the GL shader id,
which the caller deletes.  A failed compile deletes the shader before signalling, so a
broken source leaks nothing."
  (let ((shader (%gl-create-shader type)))
    (cffi:with-foreign-string (text source)
      (cffi:with-foreign-object (pointer :pointer)
        (setf (cffi:mem-ref pointer :pointer) text)
        (%gl-shader-source shader 1 pointer (cffi:null-pointer))))
    (%gl-compile-shader shader)
    (cffi:with-foreign-object (status :int)
      (%gl-get-shader-iv shader +gl-compile-status+ status)
      (unless (= +gl-true+ (cffi:mem-ref status :int))
        (let ((log (shader-info-log shader)))
          (%gl-delete-shader shader)
          (error 'gles2-error
                 :detail (format nil "~A shader did not compile: ~A" what log)))))
    shader))

(defun shader-info-log (shader)
  (cffi:with-foreign-object (length :int)
    (%gl-get-shader-info-log shader 0 length (cffi:null-pointer))
    (let ((size (max 1 (1+ (cffi:mem-ref length :int)))))
      (cffi:with-foreign-object (buffer :char size)
        (%gl-get-shader-info-log shader size (cffi:null-pointer) buffer)
        (cffi:foreign-string-to-lisp buffer)))))

(defun program-info-log (program)
  (cffi:with-foreign-object (length :int)
    (%gl-get-program-info-log program 0 length (cffi:null-pointer))
    (let ((size (max 1 (1+ (cffi:mem-ref length :int)))))
      (cffi:with-foreign-object (buffer :char size)
        (%gl-get-program-info-log program size (cffi:null-pointer) buffer)
        (cffi:foreign-string-to-lisp buffer)))))

(defun make-program (fragment-source what &key textured rounded
                                                 (vertex-source *vertex-shader*))
  "Link VERTEX-SOURCE with FRAGMENT-SOURCE and look up its variables.

FRAGMENT-SOURCE is GLSL text and WHAT names the program in an error message.  TEXTURED
and ROUNDED are accepted for callers that name the kind of program, and every uniform
the seam's shaders use is looked up on every program anyway: a uniform a shader does not
declare answers -1, which the draw code reads as a variable the driver dropped.  That is
what lets the solid, textured, rounded, textured-rounded, shadow, blur and clipped
texture shaders share one table without a branch that can forget a variable.  The value
is a PROGRAM struct; a shader that does not compile or a program that does not link
signals GLES2-ERROR."
  (declare (ignore textured rounded))
  (let ((vertex (compile-shader +gl-vertex-shader+ vertex-source what))
        (fragment (compile-shader +gl-fragment-shader+ fragment-source what))
        (program (%gl-create-program)))
    (unwind-protect
         (progn
           (%gl-attach-shader program vertex)
           (%gl-attach-shader program fragment)
           (%gl-link-program program)
           (cffi:with-foreign-object (status :int)
             (%gl-get-program-iv program +gl-link-status+ status)
             (unless (= +gl-true+ (cffi:mem-ref status :int))
               (error 'gles2-error
                      :detail (format nil "~A program did not link: ~A" what
                                      (program-info-log program)))))
           (let ((result (%make-program :id program
                                        :position (%gl-get-attrib-location program "position"))))
             ;; Every location is looked up on every program: a uniform a shader does
             ;; not declare answers -1, which every draw path reads as "not there",
             ;; and one table serves the solid, textured, rounded, shadow and blur
             ;; shaders without a branch that can forget a program's variable.
             (setf (program-texcoord result) (%gl-get-attrib-location program "texcoord")
                   (program-texture-sampler result)
                   (%gl-get-uniform-location program "texture_sampler")
                   (program-opaque-source result)
                   (%gl-get-uniform-location program "opaque_source")
                   (program-colour result) (%gl-get-uniform-location program "colour")
                   (program-size result) (%gl-get-uniform-location program "size")
                   (program-radius result) (%gl-get-uniform-location program "radius")
                   (program-thickness result)
                   (%gl-get-uniform-location program "thickness")
                   (program-opacity result) (%gl-get-uniform-location program "opacity")
                   (program-texel-size result)
                   (%gl-get-uniform-location program "texel_size")
                   (program-direction result) (%gl-get-uniform-location program "direction")
                   (program-blur-step result) (%gl-get-uniform-location program "blur_step")
                   (program-uv-origin result) (%gl-get-uniform-location program "uv_origin")
                   (program-uv-scale result) (%gl-get-uniform-location program "uv_scale")
                   (program-blur result) (%gl-get-uniform-location program "blur")
                   (program-progress result)
                   (%gl-get-uniform-location program "progress")
                   (program-pixel-position result)
                   (%gl-get-attrib-location program "pixel_position")
                   (program-clip-size result)
                   (%gl-get-uniform-location program "clip_size")
                   (program-clip-radii result)
                   (%gl-get-uniform-location program "clip_radii")
                   (program-source-mode result)
                   (%gl-get-uniform-location program "source_mode")
                   (program-output-mode result)
                   (%gl-get-uniform-location program "output_mode")
                   (program-source-gamma result)
                   (%gl-get-uniform-location program "source_gamma")
                   (program-output-gamma result)
                   (%gl-get-uniform-location program "output_gamma")
                   (program-source-ref result)
                   (%gl-get-uniform-location program "source_ref")
                   (program-source-max result)
                   (%gl-get-uniform-location program "source_max")
                   (program-output-ref result)
                   (%gl-get-uniform-location program "output_ref")
                   (program-output-max result)
                   (%gl-get-uniform-location program "output_max")
                   (program-source-to-output result)
                   (%gl-get-uniform-location program "source_to_output"))
             result))
      (%gl-delete-shader vertex)
      (%gl-delete-shader fragment))))

(defparameter *shm-cache-budget* (* 64 1024 1024)
  "How many bytes of client pixels one GPU context may keep for buffers it is not drawing.

A texture is kept per client buffer per context so that a draw need not read the buffer
again.  Kept unconditionally that is a leak with a client's cooperation: a client that
allocates a buffer per frame -- a pool of a hundred, a resize that makes a new pool each
time -- grows the cache by a buffer of VRAM every time it draws.  The bound is a budget
because bytes are the cost; see SHM-CACHE-VICTIMS for what it does not bound (the
current pass's own working set), which is the only honest way to write it.

64 MiB is two 3840x2160 buffers: enough that a fullscreen window and its neighbour keep
their textures between frames, small enough that a pathological client is stopped long
before the machine is.")

(defclass gles2-renderer (renderer)
  ((display :initarg :display :reader gles2-renderer-display)
   (context :initarg :context :reader gles2-renderer-context)
   (egl-vendor :initarg :egl-vendor :reader gles2-renderer-egl-vendor)
   (egl-version :initarg :egl-version :reader gles2-renderer-egl-version)
   (egl-extensions :initarg :egl-extensions :reader gles2-renderer-egl-extensions)
   (gl-version :initarg :gl-version :reader gles2-renderer-gl-version)
   (gl-renderer :initarg :gl-renderer :reader gles2-renderer-gl-renderer)
   ;; True when this driver can take a client's pixels in the order they are in
   ;; (GL_EXT_texture_format_BGRA8888, or GLES3, where GL_BGRA is core).  The
   ;; renderer refuses to be made without it: a texture uploaded the other way
   ;; round draws the right shapes in the wrong colours, and nothing in a frame
   ;; would say so.
   (bgra-p :initarg :bgra-p :reader renderer-bgra-p)
   (dmabuf-formats :initarg :dmabuf-formats :reader gles2-renderer-dmabuf-formats)
   (solid-program :initarg :solid-program :reader renderer-solid-program)
   (texture-program :initarg :texture-program :reader renderer-texture-program)
   (clipped-texture-program :initarg :clipped-texture-program
                            :reader renderer-clipped-texture-program)
   (color-texture-program :initarg :color-texture-program
                          :reader renderer-color-texture-program)
   (rounded-program :initarg :rounded-program :reader renderer-rounded-program)
   (textured-rounded-program :initarg :textured-rounded-program
                             :reader renderer-textured-rounded-program)
   (blur-program :initarg :blur-program :reader renderer-blur-program)
   (shadow-program :initarg :shadow-program :reader renderer-shadow-program)
   ;; Two offscreen targets reused by BLUR-BACKDROP: the copy of the backdrop and
   ;; the intermediate horizontal pass.  Sized to the largest blur seen and kept
   ;; between frames so a frosted window does not allocate a framebuffer per draw.
   (blur-a :initform nil :accessor renderer-blur-a)
   (blur-b :initform nil :accessor renderer-blur-b)
   ;; One scratch target reused by APPLY-EFFECT: the rectangle is copied here before
   ;; the effect shader reads it, because a framebuffer cannot sample itself.
   (effect-target :initform nil :accessor renderer-effect-target)
   ;; (NAME . (SOURCE . PROGRAM-OR-:FAILED)) for every named effect this context has
   ;; compiled, so a redefined effect compiles again and a broken one is reported once.
   (effect-programs :initform (make-hash-table :test #'eq)
                    :accessor renderer-effect-programs)
   (scratch-texture :initform 0 :accessor renderer-scratch-texture)
   ;; (BUFFER . SHM-TEXTURE) for every client shared-memory buffer this context
   ;; has uploaded, so that closing the context can free what is still alive and a
   ;; draw can find the texture it already has.
   (shm-caches :initform nil :accessor renderer-shm-caches)
   ;; The number of drawing passes this context has been told about.  A cache
   ;; records the pass it was last used in, which is the age SHM-CACHE-VICTIMS
   ;; orders by.
   (shm-cache-pass :initform 0 :type integer :accessor gles2-renderer-shm-cache-pass)
   ;; What the cache may cost, in bytes of texture: see *SHM-CACHE-BUDGET*.
   (shm-cache-budget :initarg :shm-cache-budget :initform *shm-cache-budget*
                     :type integer :accessor gles2-renderer-shm-cache-budget)
   ;; How many textures the budget has made this context give back.  A count of the
   ;; work eviction did, so that "the bound held" can be told apart from "the
   ;; bound was never reached".
   (shm-cache-evictions :initform 0 :type integer
                        :accessor gles2-renderer-shm-cache-evictions)
   ;; How much client memory this context has read: calls and octets.  A cache is a
   ;; claim about *not* reading, so the claim has to be countable -- these two
   ;; numbers over a frame are its evidence, and the frame log's DRAW= is the time
   ;; they cost.
   (upload-count :initform 0 :type integer :accessor gles2-renderer-upload-count)
   (upload-bytes :initform 0 :type integer :accessor gles2-renderer-upload-bytes)
   ;; (BUFFER . IMPORT) for every client dma-buf this context has imported, so
   ;; that closing the context can free what a client never destroyed.
   (imports :initform nil :accessor renderer-imports)
   ;; What the card spends on a frame, when the driver can be asked.  NIL means
   ;; there is no timer query here, which is a fact the frame log prints as
   ;; *nothing* rather than as a zero.
   (gpu-timer :initarg :gpu-timer :initform nil :accessor gles2-renderer-gpu-timer))
  (:documentation
   "A GLES2 context on the machine's GPU, with its shader programs and capabilities.

DISPLAY and CONTEXT are the EGL objects, and EGL-VENDOR, EGL-VERSION, EGL-EXTENSIONS,
GL-VERSION and GL-RENDERER are what the driver said about itself at open time.  Those
capability slots do not change while the context lives, and asking them once is why a
client's format feedback can be answered without a round trip; BGRA-P is the one the
renderer cannot do without, and DMABUF-FORMATS the driver's import list.

SOLID-PROGRAM and TEXTURE-PROGRAM are the two linked programs, SCRATCH-TEXTURE a single
texture reused for transient sources, and SHM-CACHES the per-buffer textures of client
shared memory with SHM-CACHE-BUDGET, SHM-CACHE-PASS and SHM-CACHE-EVICTIONS describing
the policy that bounds them.  UPLOAD-COUNT and UPLOAD-BYTES count what the cache saved,
and GPU-TIMER is the timer query ring, or NIL when the driver has none.

DISPLAY, CONTEXT and the programs are freed by CLOSE-GLES2-RENDERER; a target holds its
own framebuffer and texture and is freed by DESTROY-TARGET."))

;;; ---------------------------------------------------------------------------
;;; What the card spends: GL_EXT_disjoint_timer_query
;;; ---------------------------------------------------------------------------
;;
;; The GPU time of a frame is the one cost this side of the driver cannot infer: a
;; frame can issue in 20 µs and take 12 ms on the card, and DRAW= would call it
;; free.  The query is a pair of commands -- one at the first draw, one after the
;; last -- and the driver reports the nanoseconds between them, measured on the
;; card.
;;
;; Three slots and no waiting.  A query's result is only read once the driver says
;; it is available, and a frame that finds all three busy simply measures nothing;
;; waiting for a query would stall the pipeline it is measuring, which changes the
;; number.  So the answer arrives one or two frames after the frame it is about,
;; and the frame log's `gpu=' is the most recent measurement rather than this
;; frame's.
;;
;; GL_GPU_DISJOINT_EXT is the driver saying the clock was disturbed (a power
;; event, a context switch): that sample is discarded rather than reported, and
;; the count of discards is kept -- a run with many of them is a run whose `gpu='
;; is not a rate.

(defconstant +gl-time-elapsed-ext+ #x88BF)
(defconstant +gl-gpu-disjoint-ext+ #x8FBB)
(defconstant +gl-query-result-ext+ #x8866)
(defconstant +gl-query-result-available-ext+ #x8867)
(defconstant +gpu-timer-slots+ 3)

(cffi:defcfun ("glGetIntegerv" %gl-get-integer-v) :void
  (pname :unsigned-int) (params :pointer))

(defstruct (gpu-timer (:constructor %make-gpu-timer))
  "The entry points and the query ring of one context's timer."
  gen delete begin end result
  (ids (cffi:null-pointer) :type cffi:foreign-pointer)
  ;; :FREE, :OPEN (this frame is being measured) or :BUSY (issued, not ready).
  (states (make-array +gpu-timer-slots+ :initial-element :free) :type simple-vector)
  (open-slot -1 :type fixnum)
  (next 0 :type fixnum)
  (seconds nil)
  (measurements 0 :type integer)
  (disjoints 0 :type integer))

(defun make-gpu-timer ()
  "A timer for this context, or NIL when the driver has no timer query.

The extension string is checked first, so a driver without GL_EXT_disjoint_timer_query
costs one string search at open time and no query objects."
  (unless (search "GL_EXT_disjoint_timer_query" (gl-string +gl-extensions+)
                  :test #'char-equal)
    (return-from make-gpu-timer nil))
  (let* ((ids (cffi:foreign-alloc :unsigned-int :count +gpu-timer-slots+))
         (timer (%make-gpu-timer
                 :gen (egl-proc "glGenQueriesEXT")
                 :delete (egl-proc "glDeleteQueriesEXT")
                 :begin (egl-proc "glBeginQueryEXT")
                 :end (egl-proc "glEndQueryEXT")
                 :result (egl-proc "glGetQueryObjectuivEXT")
                 :ids ids)))
    (dotimes (index +gpu-timer-slots+)
      (setf (cffi:mem-aref ids :unsigned-int index) 0))
    (cffi:foreign-funcall-pointer (gpu-timer-gen timer) ()
      :int +gpu-timer-slots+ :pointer ids :void)
    timer))

(defun free-gpu-timer (timer)
  "Delete TIMER's queries and its array; a second call is a no-op."
  (when timer
    (unless (cffi:null-pointer-p (gpu-timer-ids timer))
      (cffi:foreign-funcall-pointer (gpu-timer-delete timer) ()
        :int +gpu-timer-slots+ :pointer (gpu-timer-ids timer) :void)
      (cffi:foreign-free (gpu-timer-ids timer))
      (setf (gpu-timer-ids timer) (cffi:null-pointer)))
    nil))

(defun gpu-timer-harvest (timer)
  "Take every result the driver has finished; return the newest in seconds, or NIL.

The disjoint flag is read once per call, before any result: it is the driver saying the
whole interval is suspect, and a number taken beside it would be a rate nobody can use.
A sample taken while the flag is set is counted as a disjoint and dropped, so the value
returned is the newest measurement that can still be trusted."
  (let ((disjoint nil))
    (cffi:with-foreign-object (flag :int)
      (setf (cffi:mem-ref flag :int) 0)
      (%gl-get-integer-v +gl-gpu-disjoint-ext+ flag)
      (setf disjoint (not (zerop (cffi:mem-ref flag :int)))))
    (let ((newest nil))
      (cffi:with-foreign-object (value :unsigned-int)
        (dotimes (index +gpu-timer-slots+)
          (when (eq (aref (gpu-timer-states timer) index) :busy)
            (setf (cffi:mem-ref value :unsigned-int) 0)
            (cffi:foreign-funcall-pointer (gpu-timer-result timer) ()
              :unsigned-int (cffi:mem-aref (gpu-timer-ids timer) :unsigned-int index)
              :unsigned-int +gl-query-result-available-ext+
              :pointer value :void)
            (when (plusp (cffi:mem-ref value :unsigned-int))
              (setf (cffi:mem-ref value :unsigned-int) 0)
              (cffi:foreign-funcall-pointer (gpu-timer-result timer) ()
                :unsigned-int (cffi:mem-aref (gpu-timer-ids timer) :unsigned-int index)
                :unsigned-int +gl-query-result-ext+
                :pointer value :void)
              (let ((nanoseconds (cffi:mem-ref value :unsigned-int)))
                (if disjoint
                    (incf (gpu-timer-disjoints timer))
                    (progn
                      (setf newest (* 1.0e-9 nanoseconds)
                            (gpu-timer-seconds timer) newest)
                      (incf (gpu-timer-measurements timer)))))
              (setf (aref (gpu-timer-states timer) index) :free))))
        newest))))

(defmethod begin-gpu-timing ((renderer gles2-renderer))
  "Open a query for the frame about to be drawn, if a slot is free; returns the slot or NIL.

Finished results are harvested first, which is what keeps the three slots turning over
without ever waiting on one."
  (let ((timer (gles2-renderer-gpu-timer renderer)))
    (when timer
      ;; A frame that starts with all slots busy measures nothing, and says so by
      ;; not moving `gpu=': waiting here would stall the pipeline being measured.
      (gpu-timer-harvest timer)
      (let ((slot (position :free (gpu-timer-states timer))))
        (when slot
          (setf (aref (gpu-timer-states timer) slot) :open
                (gpu-timer-open-slot timer) slot)
          (cffi:foreign-funcall-pointer (gpu-timer-begin timer) ()
            :unsigned-int +gl-time-elapsed-ext+
            :unsigned-int (cffi:mem-aref (gpu-timer-ids timer) :unsigned-int slot)
            :void)
          slot)))))

(defmethod end-gpu-timing ((renderer gles2-renderer))
  "Close the open query and harvest whatever the driver has finished."
  (let ((timer (gles2-renderer-gpu-timer renderer)))
    (when timer
      (let ((slot (gpu-timer-open-slot timer)))
        (when (>= slot 0)
          (cffi:foreign-funcall-pointer (gpu-timer-end timer) ()
            :unsigned-int +gl-time-elapsed-ext+ :void)
          (setf (aref (gpu-timer-states timer) slot) :busy
                (gpu-timer-open-slot timer) -1)))
      (gpu-timer-harvest timer))))

(defmethod gpu-frame-seconds ((renderer gles2-renderer))
  (let ((timer (gles2-renderer-gpu-timer renderer)))
    (and timer (gpu-timer-seconds timer))))

(defmethod gpu-timing-available-p ((renderer gles2-renderer))
  (not (null (gles2-renderer-gpu-timer renderer))))

;;; ---------------------------------------------------------------------------
;;; Targets
;;; ---------------------------------------------------------------------------
;;
;; A target is a framebuffer object with a colour texture: the GPU's answer to a
;; pixman image over memory.  The size and stride are the seam's (RENDER-TARGET);
;; what is GL's is the framebuffer, the texture and the clip's region.
;;
;; The clip is *copied* into the target even though the scene sets it immediately
;; before drawing: the seam promises that a renderer copies it, pixman does, and a
;; renderer that kept the caller's region would be a use-after-free waiting for a
;; frame boundary.

(defun gles2-target-p (object)
  "True when OBJECT is a target this renderer made."
  (typep object 'gles2-target))

(defclass gles2-target (render-target)
  ((framebuffer :initform 0 :accessor target-framebuffer)
   (texture :initform 0 :accessor target-texture)
   (clip :initform nil :accessor target-clip)
   (clipped-p :initform nil :accessor target-clipped-p)
   ;; Set when the texture was made from a dma-buf (a scanout buffer, or a
   ;; client's linux-dmabuf buffer): the EGLImage is this target's to destroy.
   (image :initform nil :accessor target-image)
   (dmabuf-p :initform nil :accessor target-dmabuf-p)
   ;; True when clip +1 is the frame's top: a target this renderer reads back
   ;; itself.  False for a dma-buf target, whose memory the CRTC reads with its
   ;; first row on top.
   (flip-y :initform t :accessor target-flip-y))
  (:documentation
   "A framebuffer object with an RGBA8 colour texture, plus a copied clip region.

The texture is either allocated by this renderer, which is what a headless comparison
needs -- no device, no card, no screen -- or made from an imported dma-buf: the
scanout buffer, or a client's linux-dmabuf buffer.  FRAMEBUFFER and TEXTURE are the GL
names, freed by DESTROY-TARGET; IMAGE is the EGLImage when TEXTURE came from a dma-buf,
which is also this target's to destroy; CLIP holds a private copy of the region the seam
set, and CLIPPED-P says whether anything is being clipped at all.

FLIP-Y says which clip-space row is the frame's top: true for a target this renderer
reads back itself, NIL for a dma-buf target whose memory the CRTC reads with its first
row on top."))

(defun bind-target (target)
  "Make TARGET the draw destination and set the viewport to its whole size."
  (%gl-bind-framebuffer +gl-framebuffer+ (target-framebuffer target))
  (%gl-viewport 0 0 (target-width target) (target-height target))
  target)

(defun make-egl-image (renderer planes width height fourcc
                       &optional (modifier +drm-format-mod-linear+))
  "Import PLANES -- a list of (FD OFFSET STRIDE), plane 0 first -- as an EGLImage.

RENDERER supplies the EGL display.  WIDTH, HEIGHT and FOURCC describe the pixels;
MODIFIER says how they are laid out, and its default 0 is DRM_FORMAT_MOD_LINEAR -- which
is what a libdrm dumb buffer is, and why a scanout buffer needs no copy to become a GL
target.  A client's buffer passes the modifier its import was agreed on with, which is
what linux-dmabuf's format feedback is for.  The value is an EGLImage this context owns
and destroys with eglDestroyImageKHR.

The *number* of planes is the client's, not the format's: an AMD tiled buffer carries its
compression metadata as a second memory plane (offset 262144, stride 512 after a 256x256
XRGB colour plane in the measurement that found this), and weston-simple-dmabuf-egl adds
one `add` per plane GBM reports.  So the attributes are built for every plane handed over,
and a driver that only wants the first ignores the rest of them."
  (let ((create-image (egl-proc "eglCreateImageKHR")))
    ;; 3 general keys + 5 per plane, at most four planes, plus EGL_NONE.
    (cffi:with-foreign-object (attributes :int (+ 1 (* 2 (+ 3 (* 5 4)))))
      (let ((index 0))
        (macrolet ((put (key value)
                     `(progn (setf (cffi:mem-aref attributes :int index) ,key)
                             (incf index)
                             (setf (cffi:mem-aref attributes :int index) ,value)
                             (incf index))))
          (put +egl-width+ width)
          (put +egl-height+ height)
          (put +egl-linux-drm-fourcc-ext+ fourcc)
          (loop for plane in planes
                for plane-index from 0 below 4
                for base = (nth plane-index +egl-plane-fd-keys+)
                do (destructuring-bind (fd offset stride) plane
                     (put base fd)
                     (put (1+ base) offset)
                     (put (+ base 2) stride)
                     ;; MODIFIER NIL is `implicit': a client's
                     ;; DRM_FORMAT_MOD_INVALID. Leaving the attributes out is how
                     ;; that is said; sending a modifier the driver did not derive
                     ;; is a lie the import refuses.
                     (when (and modifier (gles2-renderer-dmabuf-import-modifiers-p renderer))
                       (put (+ +egl-dma-buf-plane0-modifier-lo-ext+ (* 2 plane-index))
                            (ldb (byte 32 0) modifier))
                       (put (+ +egl-dma-buf-plane0-modifier-hi-ext+ (* 2 plane-index))
                            (ldb (byte 32 32) modifier)))))
          (setf (cffi:mem-aref attributes :int index) +egl-none+)
          (incf index)
          (let ((image (cffi:foreign-funcall-pointer create-image ()
                         :pointer (gles2-renderer-display renderer)
                         :pointer (cffi:null-pointer)
                         :unsigned-int +egl-linux-dma-buf-ext+
                         :pointer (cffi:null-pointer)
                         :pointer attributes
                         :pointer)))
            (when (cffi:null-pointer-p image)
              (error 'gles2-error
                     :detail (format nil "eglCreateImageKHR(dma-buf ~Dx~D ~A, ~D plane~:P, modifier ~A) failed: ~A"
                                     width height (fourcc-string fourcc) (length planes)
                                     (if modifier (format nil "#x~X" modifier) "implicit")
                                     (egl-error-string (%egl-get-error)))))
            image))))))

(defun allocate-target (renderer width height &key image)
  "A framebuffer object with a colour texture: from IMAGE, or allocated empty.

RENDERER provides the context, WIDTH and HEIGHT are in device pixels, and IMAGE is an
EGLImage to sample from, or NIL for a texture the renderer owns.  The value is a
GLES2-TARGET, left bound as the current draw destination.

One function, two sources of pixels -- a texture the renderer owns, or a dma-buf that
became a texture through an EGLImage -- because everything after that point (attach,
completeness, clear, the clip, the readback) is identical, and two copies of it would
drift."
  (let* ((target (make-instance 'gles2-target
                                :renderer renderer
                                :width width :height height :stride (* width 4)))
         (imported-p (not (null image))))
    (setf (target-flip-y target) (not imported-p))
    (cffi:with-foreign-object (ids :unsigned-int 1)
      (%gl-gen-textures 1 ids)
      (setf (target-texture target) (cffi:mem-aref ids :unsigned-int 0)))
    (%gl-bind-texture +gl-texture-2d+ (target-texture target))
    (if imported-p
        (let ((bind-image (egl-proc "glEGLImageTargetTexture2DOES")))
          (setf (target-image target) image
                (target-dmabuf-p target) t)
          (cffi:foreign-funcall-pointer bind-image ()
            :unsigned-int +gl-texture-2d+ :pointer image :void)
          (when (plusp (%gl-get-error))
            (destroy-target target)
            (error 'gles2-error
                   :detail "glEGLImageTargetTexture2DOES failed on an imported dma-buf")))
        ;; RGBA8: GLES2 has no sized internal format, and GL_RGBA with unsigned
        ;; bytes is what every driver implements as RGBA8.
        (%gl-tex-image-2d +gl-texture-2d+ 0 +gl-rgba+ width height 0
                          +gl-rgba+ +gl-unsigned-byte+ (cffi:null-pointer)))
    (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-min-filter+ +gl-nearest+)
    (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-mag-filter+ +gl-nearest+)
    (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-wrap-s+ +gl-clamp-to-edge+)
    (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-wrap-t+ +gl-clamp-to-edge+)
    (cffi:with-foreign-object (ids :unsigned-int 1)
      (%gl-gen-framebuffers 1 ids)
      (setf (target-framebuffer target) (cffi:mem-aref ids :unsigned-int 0)))
    (%gl-bind-framebuffer +gl-framebuffer+ (target-framebuffer target))
    (%gl-framebuffer-texture-2d +gl-framebuffer+ +gl-color-attachment0+
                                +gl-texture-2d+ (target-texture target) 0)
    (unless (= +gl-framebuffer-complete+
               (%gl-check-framebuffer-status +gl-framebuffer+))
      (destroy-target target)
      (error 'gles2-error
             :detail (format nil "framebuffer ~Dx~D is not complete" width height)))
    (when (plusp (%gl-get-error))
      (destroy-target target)
      (error 'gles2-error :detail "a GL error was raised creating a target"))
    ;; An imported buffer holds the scanout's or the client's pixels: it is not
    ;; cleared, because clearing it would be drawing over somebody else's frame.
    (unless imported-p
      (bind-target target)
      (%gl-clear-color 0.0 0.0 0.0 0.0)
      (%gl-clear +gl-color-buffer-bit+))
    (bind-target target)
    target))

(defmethod make-render-target ((renderer gles2-renderer) width height)
  "A cleared WIDTH x HEIGHT target: a texture, a framebuffer, and a completeness check."
  (allocate-target renderer width height))

(defun make-target-from-dmabuf (renderer fd width height stride fourcc
                                &key (modifier +drm-format-mod-linear+))
  "A target over an imported dma-buf: the GPU draws straight into somebody's buffer.

RENDERER is the context, FD a descriptor on the dma-buf, WIDTH and HEIGHT its device
pixels, STRIDE its row pitch in bytes, FOURCC its DRM format code and MODIFIER its
layout, defaulting to DRM_FORMAT_MOD_LINEAR.  The value is a GLES2-TARGET whose texture
samples that memory.

This is the scanout path (a libdrm dumb buffer, linear) and the client path (a
linux-dmabuf buffer, with whatever modifier the import agreed on).  Nothing is copied:
the dma-buf becomes a texture through an EGLImage, and the framebuffer object points at
it.  The caller keeps FD open and the memory alive for the target's life; closing the
descriptor after import is safe, because EGL holds its own reference."
  (let ((image (make-egl-image renderer (list (list fd 0 stride))
                                width height fourcc modifier)))
    (allocate-target renderer width height :image image)))

(defmethod destroy-target ((target gles2-target))
  (unless (zerop (target-framebuffer target))
    (cffi:with-foreign-object (ids :unsigned-int 1)
      (setf (cffi:mem-aref ids :unsigned-int 0) (target-framebuffer target))
      (%gl-delete-framebuffers 1 ids))
    (setf (target-framebuffer target) 0))
  (unless (zerop (target-texture target))
    (cffi:with-foreign-object (ids :unsigned-int 1)
      (setf (cffi:mem-aref ids :unsigned-int 0) (target-texture target))
      (%gl-delete-textures 1 ids))
    (setf (target-texture target) 0))
  (when (target-clip target)
    (destroy-region (target-clip target))
    (setf (target-clip target) nil))
  (when (target-image target)
    (let ((destroy-image (egl-proc "eglDestroyImageKHR")))
      (cffi:foreign-funcall-pointer destroy-image ()
        :pointer (gles2-renderer-display (target-renderer target))
        :pointer (target-image target) :unsigned-int)
      (setf (target-image target) (cffi:null-pointer))))
  nil)

(defmethod flush-target ((target gles2-target))
  "Wait for the GPU to finish writing TARGET: glFinish, not glFlush.

glFlush only hands the commands to the driver, which is enough for another GL reader and
not enough for a CRTC.  A scanout buffer imported as a dma-buf is read by the display
engine, so `the frame is in memory' has to be true before the flip, and the cheapest
honest way to know it is to wait.  An explicit-sync fence the kernel waits on would
replace this without the wait; until then the frame's cost includes it."
  (%gl-finish)
  (when (plusp (%gl-get-error))
    (error 'gles2-error :detail "a GL error was raised drawing a frame"))
  nil)

(defmethod target-octets-copy ((target gles2-target))
  "The target's pixels as premultiplied ARGB words, top-down -- a GL readback.

The value is an (UNSIGNED-BYTE 8) vector of the target's width x height x 4 octets, each
pixel a little-endian 0xAARRGGBB word with the frame's first row first, which is what
TARGET-OCTETS-COPY answers on the pixman renderer.  TARGET-FLIP-Y decides whether the
rows need turning over.

Synchronous by construction (glReadPixels is), which is exactly right for a test and
exactly wrong for a frame: the render path never calls this."
  (let ((width (target-width target))
        (height (target-height target)))
    (bind-target target)
    (%gl-pixel-store-i +gl-pack-alignment+ 1)
    (cffi:with-foreign-object (pixels :unsigned-char (* width height 4))
      (%gl-read-pixels 0 0 width height +gl-rgba+ +gl-unsigned-byte+ pixels)
      (rgba-bytes-to-argb pixels width height :bottom-up-p (target-flip-y target)))))

(defmethod target-pixel ((target gles2-target) x y)
  "One pixel, read back from the framebuffer: correct, and not a render path.

X and Y are in device pixels from the frame's top-left corner, and the value is the
premultiplied 0xAARRGGBB word the pixman renderer would answer for the same point."
  (bind-target target)
  (%gl-pixel-store-i +gl-pack-alignment+ 1)
  (cffi:with-foreign-object (pixel :unsigned-char 4)
    (%gl-read-pixels x (if (target-flip-y target)
                           (- (target-height target) 1 y)
                           y)
                     1 1 +gl-rgba+ +gl-unsigned-byte+ pixel)
    ;; GL's rows are bottom-up and its bytes are R,G,B,A; the compositor's word is
    ;; 0xAARRGGBB, which little-endian stores as B,G,R,A.
    (logior (ash (cffi:mem-aref pixel :unsigned-char 0) 16)
            (ash (cffi:mem-aref pixel :unsigned-char 1) 8)
            (cffi:mem-aref pixel :unsigned-char 2)
            (ash (cffi:mem-aref pixel :unsigned-char 3) 24))))

(defmethod target-set-clip ((target gles2-target) region)
  "Copy REGION as the clip; NIL means everywhere.

The copy matters: the scene reuses its clip regions frame after frame, and the seam
promises a renderer copies.  pixman copies inside pixman_image_set_clip_region32; this
copies into a region the target owns and keeps for later draws.  Returns TARGET."
  (cond
    (region
     (let ((copy (or (target-clip target) (setf (target-clip target) (make-region)))))
       (region-copy copy region)
       (setf (target-clipped-p target) t)))
    (t
     (setf (target-clipped-p target) nil)))
  target)

(defmethod target-clear-clip ((target gles2-target))
  (setf (target-clipped-p target) nil)
  target)

(defun clip-rects (target)
  "TARGET's clip as scissor rectangles; the whole target when nothing is clipped.

Each rectangle is (X Y WIDTH HEIGHT) in GL's own coordinates, and an empty clip region
answers an empty list."
  (let ((flip-y (target-flip-y target)))
    (if (target-clipped-p target)
        (scissor-rects (target-clip target) (target-width target) (target-height target)
                       :flip-y flip-y)
        (list (list 0 (if flip-y 0 0) (target-width target) (target-height target))))))

(defun call-with-clip (target function)
  "Call FUNCTION once per scissor rectangle; draw nothing at all when the clip is empty.

pixman's clip is a region and GL's scissor is one rectangle, so a clip that is not a
single rectangle becomes one draw per rectangle -- which is also what a compositor
wants, since the rectangles are damage boxes.  Inside FUNCTION the scissor test is on,
so no draw can escape its clip.  The scissor is left covering the whole target, because
the next operation may be a clear, which honours it.  Returns TARGET."
  (let ((rects (clip-rects target)))
    (when rects
      (%gl-enable +gl-scissor-test+)
      (unwind-protect
           (dolist (rect rects)
             (destructuring-bind (x y width height) rect
               (%gl-scissor x y width height)
               (funcall function)))
        (%gl-disable +gl-scissor-test+)
        ;; Leave no scissor behind: the next draw may be a clear, which honours
        ;; it.
        (%gl-scissor 0 0 (target-width target) (target-height target))))
    target))

(defun draw-quad (program positions texcoords &optional pixel-positions)
  "Draw one triangle strip from arrays of eight floats, for PROGRAM.

POSITIONS is four (x, y) pairs in clip space and TEXCOORDS four (u, v) pairs, or NIL for
a program with no texture.  PIXEL-POSITIONS, when given, is four more (x, y) pairs that
the clipped-texture program reads as the fragment's destination-local position for its
rounded clip.  The arrays are handed to GL as client memory: ES2 allows a vertex
attribute to read it, so no vertex buffer is involved."
  (cffi:with-foreign-object (position-array :float 8)
    (loop for index below 8
          do (setf (cffi:mem-aref position-array :float index) (aref positions index)))
    (cffi:with-foreign-object (texcoord-array :float 8)
      (loop for index below 8
            do (setf (cffi:mem-aref texcoord-array :float index)
                     (if texcoords (aref texcoords index) 0.0)))
      (cffi:with-foreign-object (pixel-array :float 8)
        (loop for index below 8
              do (setf (cffi:mem-aref pixel-array :float index)
                       (if pixel-positions (aref pixel-positions index) 0.0)))
        (when (>= (program-position program) 0)
          (%gl-vertex-attrib-pointer (program-position program)
                                     2 +gl-float+ +gl-false+ 0 position-array)
          (%gl-enable-vertex-attrib-array (program-position program)))
        (when (and texcoords (>= (program-texcoord program) 0))
          (%gl-vertex-attrib-pointer (program-texcoord program)
                                     2 +gl-float+ +gl-false+ 0 texcoord-array)
          (%gl-enable-vertex-attrib-array (program-texcoord program)))
        (when (and pixel-positions (>= (program-pixel-position program) 0))
          (%gl-vertex-attrib-pointer (program-pixel-position program)
                                     2 +gl-float+ +gl-false+ 0 pixel-array)
          (%gl-enable-vertex-attrib-array (program-pixel-position program)))
        (%gl-draw-arrays +gl-triangle-strip+ 0 4)))))

(defun draw-solid (renderer target x y width height argb &optional (opacity 1.0))
  "A premultiplied solid rectangle, blended OVER what is beneath it.

X, Y, WIDTH and HEIGHT are device pixels already clamped to TARGET, and ARGB is a
premultiplied 0xAARRGGBB colour.  OPACITY, defaulting to one, fades the whole shape
for a node an animation is animating.  The caller owns the clip; this only enables
blending and gives it back off."
  (let ((program (renderer-solid-program renderer)))
    (%gl-use-program (program-id program))
    (multiple-value-bind (red green blue alpha) (premultiplied-components argb)
      (%gl-uniform-4f (program-colour program) red green blue alpha))
    (when (>= (program-opacity program) 0)
      (%gl-uniform-1f (program-opacity program) (coerce opacity 'single-float)))
    (%gl-enable +gl-blend+)
    (%gl-blend-func +gl-one+ +gl-one-minus-src-alpha+)
    (unwind-protect
         (draw-quad program
                    (quad-positions x y width height
                                    (target-width target) (target-height target)
                                    :flip-y (target-flip-y target))
                    nil)
      (%gl-disable +gl-blend+))))

(defun draw-rounded-rect (renderer target x y width height radius thickness argb
                          &optional (opacity 1.0))
  "A premultiplied rounded rectangle or its border band, blended OVER what is beneath.

X, Y, WIDTH and HEIGHT are device pixels, RADIUS the corner radius, THICKNESS 0 for a
filled shape or the band's width for a border, ARGB a premultiplied colour and OPACITY
the node's fade.  The shape's signed distance is computed per fragment in device
pixels, which is what makes the edge antialiased at any size and radius; the caller
owns the clip, and GL's scissor brings a rectangle that hangs off the target back
inside it."
  (let ((program (renderer-rounded-program renderer)))
    (%gl-use-program (program-id program))
    (multiple-value-bind (red green blue alpha) (premultiplied-components argb)
      (%gl-uniform-4f (program-colour program) red green blue alpha))
    (%gl-uniform-2f (program-size program) (coerce width 'single-float)
                    (coerce height 'single-float))
    (%gl-uniform-1f (program-radius program) (coerce radius 'single-float))
    (%gl-uniform-1f (program-thickness program) (coerce thickness 'single-float))
    (when (>= (program-opacity program) 0)
      (%gl-uniform-1f (program-opacity program) (coerce opacity 'single-float)))
    (%gl-enable +gl-blend+)
    (%gl-blend-func +gl-one+ +gl-one-minus-src-alpha+)
    (unwind-protect
         (draw-quad program
                    (quad-positions x y width height
                                    (target-width target) (target-height target)
                                    :flip-y (target-flip-y target))
                    ;; Position within the shape, in device pixels: the fragment shader
                    ;; needs it to know how far it is from the outline.
                    (vector 0.0 0.0
                            (coerce width 'single-float) 0.0
                            0.0 (coerce height 'single-float)
                            (coerce width 'single-float)
                            (coerce height 'single-float)))
      (%gl-disable +gl-blend+))))

(defun set-color-transform-uniforms (program transform)
  "Set PROGRAM's colour-transform uniforms from TRANSFORM."
  (when (>= (program-source-mode program) 0)
    (%gl-uniform-1i (program-source-mode program)
                    (color-mode-integer (color-transform-source-mode transform))))
  (when (>= (program-output-mode program) 0)
    (%gl-uniform-1i (program-output-mode program)
                    (color-mode-integer (color-transform-output-mode transform))))
  (when (>= (program-source-gamma program) 0)
    (%gl-uniform-1f (program-source-gamma program)
                    (coerce (or (color-transform-source-gamma transform) 1.0)
                            'single-float)))
  (when (>= (program-output-gamma program) 0)
    (%gl-uniform-1f (program-output-gamma program)
                    (coerce (or (color-transform-output-gamma transform) 1.0)
                            'single-float)))
  (when (>= (program-source-ref program) 0)
    (%gl-uniform-1f (program-source-ref program)
                    (coerce (color-transform-source-ref transform) 'single-float)))
  (when (>= (program-source-max program) 0)
    (%gl-uniform-1f (program-source-max program)
                    (coerce (color-transform-source-max transform) 'single-float)))
  (when (>= (program-output-ref program) 0)
    (%gl-uniform-1f (program-output-ref program)
                    (coerce (color-transform-output-ref transform) 'single-float)))
  (when (>= (program-output-max program) 0)
    (%gl-uniform-1f (program-output-max program)
                    (coerce (color-transform-output-max transform) 'single-float)))
  (when (>= (program-source-to-output program) 0)
    (let ((matrix (color-transform-matrix transform)))
      ;; Row-major Lisp list to column-major GL float array, transpose false.
      (cffi:with-foreign-object (array :float 9)
        (loop for index from 0
              for value in (list (nth 0 matrix) (nth 3 matrix) (nth 6 matrix)
                                 (nth 1 matrix) (nth 4 matrix) (nth 7 matrix)
                                 (nth 2 matrix) (nth 5 matrix) (nth 8 matrix))
              do (setf (cffi:mem-aref array :float index)
                       (coerce value 'single-float)))
        (%gl-uniform-matrix-3fv (program-source-to-output program) 1 0 array))))
  program)

(defun draw-texture (renderer target texture x y width height
                     buffer-width buffer-height transform filter opaque
                     &optional (opacity 1.0) clip-rounded color-transform)
  "Draw TEXTURE into a device rectangle through the seam's transform matrix.

X, Y, WIDTH and HEIGHT are the destination rectangle in device pixels, BUFFER-WIDTH and
BUFFER-HEIGHT the texture's own pixels, and TRANSFORM the wl_output.transform the buffer
is shown with.  FILTER is :NEAREST or anything else for the bilinear filter, OPAQUE
forces the sampled alpha to 1 for an XRGB8888 source and OPACITY fades the result for a
node an animation is animating.  The caller owns the clip and the blend mode.  CLIP-ROUNDED, when given, is a device
rounded clip rectangle (X Y WIDTH HEIGHT TL TR BR BL): the clipped-texture program blends
the buffer through that shape's antialiased coverage.  COLOR-TRANSFORM, when given, picks
the colour-transform program, which also accepts the same rounded-clip uniforms and
applies the same transfer and gamut conversion the CPU reference does."
  (%gl-bind-texture +gl-texture-2d+ texture)
  (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-min-filter+
                       (if (eq filter :nearest) +gl-nearest+ +gl-linear+))
  (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-mag-filter+
                       (if (eq filter :nearest) +gl-nearest+ +gl-linear+))
  (let ((program (cond
                   (color-transform (renderer-color-texture-program renderer))
                   (clip-rounded (renderer-clipped-texture-program renderer))
                   (t (renderer-texture-program renderer)))))
    (%gl-use-program (program-id program))
    (when (>= (program-texture-sampler program) 0)
      (%gl-uniform-1i (program-texture-sampler program) 0))
    (when (>= (program-opaque-source program) 0)
      (%gl-uniform-1i (program-opaque-source program) (if opaque 1 0)))
    (when (>= (program-opacity program) 0)
      (%gl-uniform-1f (program-opacity program) (coerce opacity 'single-float)))
    (when color-transform
      (set-color-transform-uniforms program color-transform))
    (let ((positions (quad-positions x y width height
                                     (target-width target) (target-height target)
                                     :flip-y (target-flip-y target)))
          (texcoords (quad-texcoords width height buffer-width buffer-height transform)))
      (if (or clip-rounded color-transform)
          (let* ((clip (or clip-rounded (list x y width height 0 0 0 0)))
                 (cx (first clip)) (cy (second clip))
                 (cw (third clip)) (ch (fourth clip))
                 (tl (fifth clip)) (tr (sixth clip))
                 (br (seventh clip)) (bl (eighth clip)))
            (when (>= (program-clip-size program) 0)
              (%gl-uniform-2f (program-clip-size program)
                              (coerce cw 'single-float) (coerce ch 'single-float)))
            (when (>= (program-clip-radii program) 0)
              (%gl-uniform-4f (program-clip-radii program)
                              (coerce tl 'single-float) (coerce tr 'single-float)
                              (coerce br 'single-float) (coerce bl 'single-float)))
            (draw-quad program positions texcoords
                       (vector (coerce (- x cx) 'single-float)
                               (coerce (- y cy) 'single-float)
                               (coerce (- (+ x width) cx) 'single-float)
                               (coerce (- y cy) 'single-float)
                               (coerce (- x cx) 'single-float)
                               (coerce (- (+ y height) cy) 'single-float)
                               (coerce (- (+ x width) cx) 'single-float)
                               (coerce (- (+ y height) cy) 'single-float))))
          (draw-quad program positions texcoords)))))

(defun draw-mesh-triangles (program target columns rows points texcoord-function)
  "Draw the triangles of the COLUMNS x ROWS mesh POINTS with PROGRAM.

POINTS are (X Y U V) in device pixels plus whatever TEXCOORD-FUNCTION maps to a
texture coordinate; TEXCOORD-FUNCTION is called with the point's U and V and
returns two values.  POSITIONS is converted from device pixels to clip space
with the target's own row order, exactly as QUAD-POSITIONS does for a quad.
The client memory is valid for the one draw call, which is all GLES2 needs."
  (let* ((triangles (cf.render:mesh-triangles columns rows))
         (count (* 3 (length triangles)))
         (point-vector (coerce points 'vector))
         (target-width (target-width target))
         (target-height (target-height target))
         (flip-y (target-flip-y target)))
    (when (plusp count)
      (cffi:with-foreign-objects ((positions :float (* 2 count))
                                  (texcoords :float (* 2 count)))
        (loop for vertex from 0
              for index in (loop for triangle in triangles append triangle)
              for point = (aref point-vector index)
              for x = (first point)
              for y = (second point)
              for px = (- (* 2.0 (/ x target-width)) 1.0)
              for py = (- 1.0 (* 2.0 (/ y target-height)))
              for clip-y = (if flip-y py (- py))
              do (setf (cffi:mem-aref positions :float (* 2 vertex)) px
                       (cffi:mem-aref positions :float (1+ (* 2 vertex))) clip-y)
                 (multiple-value-bind (u v)
                     (funcall texcoord-function (third point) (fourth point))
                   (setf (cffi:mem-aref texcoords :float (* 2 vertex))
                         (coerce u 'single-float)
                         (cffi:mem-aref texcoords :float (1+ (* 2 vertex)))
                         (coerce v 'single-float))))
        (when (>= (program-position program) 0)
          (%gl-vertex-attrib-pointer (program-position program)
                                     2 +gl-float+ +gl-false+ 0 positions)
          (%gl-enable-vertex-attrib-array (program-position program)))
        (when (>= (program-texcoord program) 0)
          (%gl-vertex-attrib-pointer (program-texcoord program)
                                     2 +gl-float+ +gl-false+ 0 texcoords)
          (%gl-enable-vertex-attrib-array (program-texcoord program)))
        (%gl-draw-arrays +gl-triangles+ 0 count))))
  target)

(defun upload-scratch (renderer pointer width height)
  "Upload POINTER into the renderer's scratch texture, replacing what it held.

POINTER is foreign memory holding WIDTH x HEIGHT premultiplied 0xAARRGGBB pixels.  One
texture is reused for every *transient* source: a bitmap this process built itself (the
cursor image, a switcher thumbnail), which is drawn from these octets and then never
again, so keeping a texture per image would only keep the pixels alive.  A client's
shared memory does not come through here: it has a texture of its own, and a draw uploads
only what the client damaged."
  (%gl-bind-texture +gl-texture-2d+ (renderer-scratch-texture renderer))
  (%gl-pixel-store-i +gl-unpack-alignment+ 1)
  ;; BGRA, because that is what the bytes are: a wl_shm ARGB8888 pixel is a
  ;; little-endian 0xAARRGGBB word, so its first byte in memory is blue.  Uploading
  ;; it as RGBA puts that blue in the red channel, and the frame that reaches the
  ;; screen has red and blue exchanged -- which is not a colour-space nicety, it
  ;; is the wrong picture, and no fixture that compares shapes, greys and a white
  ;; cursor can see it.
  (%gl-tex-image-2d +gl-texture-2d+ 0 +gl-bgra+ width height 0
                    +gl-bgra+ +gl-unsigned-byte+ pointer))

;;; ---------------------------------------------------------------------------
;;; A client's shared memory: one texture, uploaded where it changed
;;; ---------------------------------------------------------------------------
;;
;; The scratch texture is the wrong shape for a client's window.  The same buffer
;; is drawn many times -- every full repaint, every repair after a missed frame,
;; every frame of a drag where the *other* windows did not change -- and the bytes
;; that changed between two draws are usually a fraction of the buffer.  So a
;; wl_shm buffer gets a texture of its own that outlives the draw, and the draw
;; uploads the damage the client named and nothing else.
;;
;; Two facts make this safe rather than hopeful.  The damage is recorded by the
;; compositor at commit time, in *buffer* pixels, through the same transform table
;; the draw uses (NOTE-BUFFER-DAMAGE in cf.scene), and the uploader below reads
;; the client's mapping only through a rectangle it was given.  The region is
;; unioned until every context has caught up with it, so a copy that is behind --
;; one frame or ten -- is handed everything it missed; an upload it did not need
;; costs a copy, and an upload it skipped is a stale pixel on screen.

(defstruct (shm-texture (:constructor make-shm-texture (texture width height generation used)))
  (texture 0 :type fixnum)
  (width 0 :type fixnum)
  (height 0 :type fixnum)
  ;; The buffer's damage generation this texture has been brought up to.  Comparing
  ;; two integers is the whole test for "is this texture the picture or not".
  (generation 0 :type integer)
  ;; The drawing pass this texture was last drawn in, which is what its age means.
  ;; A texture that has just been made counts as used in the pass that made it, so
  ;; the eviction policy never has to special-case a new one.
  (used 0 :type integer))

(defun shm-texture-bytes (cache)
  "How much texture CACHE holds, in bytes: what the budget counts."
  (* 4 (shm-texture-width cache) (shm-texture-height cache)))

;;; ---------------------------------------------------------------------------
;;; What the cache may keep, and how it decides what to give back
;;; ---------------------------------------------------------------------------
;;
;; A cache with no bound is a leak that a client can drive: one texture per buffer
;; the client has *ever* drawn from, held until the buffer dies, and a client that
;; makes a buffer per frame (a pool of a hundred, a resize that allocates a new
;; pool each time, a video player rotating a handful of large buffers) never has
;; to destroy any of them.  A cache is only worth keeping if it is also given back.
;;
;; The policy is the smallest one that can be stated honestly.  Age is the pass a
;; cache was last drawn in; the oldest goes first; and what was drawn in this pass
;; or the one before it is never a candidate.  The last part is not a frill: a
;; frame draws what is on screen, so evicting a visible buffer would charge every
;; frame a whole-buffer upload forever -- the exact cost the cache exists to avoid
;; -- and a bound that makes the compositor slower than no cache is not a bound
;; worth having.  The consequence is stated rather than hidden: the budget bounds
;; what is kept for buffers *not* being drawn, and a frame whose visible set is
;; larger than the budget holds more than it.
;;
;; What makes eviction safe is the cache's own invariant, not a new one: a buffer
;; with no texture uploads whole.  Giving a texture back puts the buffer back in
;; exactly that state, so a client buffer that comes back after being given away
;; is re-read once in full and then tracked by damage again.  The case worth
;; testing is a client that cycles eight buffers under a three-buffer budget and
;; compares the final frame against the reference renderer's.

(defparameter *shm-cache-hot-passes* 2
  "How many passes keep a cache even when the budget says it could go.

The pass that is starting and the one before it: a buffer drawn last frame is on
screen, and re-reading it whole every frame is the cost caching exists to remove.")

(defun shm-cache-victims (entries budget pass &key (hot-passes *shm-cache-hot-passes*))
  "The entries of ENTRIES to give back so that the cache costs at most BUDGET bytes.

ENTRIES is the renderer's (BUFFER . SHM-TEXTURE) list; PASS is the pass that is
starting.  Returns (values VICTIMS TOTAL-BYTES-AFTER-EVICTION), where VICTIMS is in
the order they were chosen -- oldest use first -- and TOTAL-BYTES-AFTER-EVICTION is
what would be kept if the caller released every one of them.

Pure, so that the policy is a function of numbers rather than of a GL context, and can
be tested on a machine with no GPU: the arithmetic of which textures may go is where a
bound goes wrong, and it is the part a golden frame cannot see."
  (let* ((hot (max 1 hot-passes))
         (total (reduce (lambda (sum entry)
                          (+ sum (shm-texture-bytes (cdr entry))))
                        entries :initial-value 0)))
    (if (<= total budget)
        (values nil total)
        (let ((victims '())
              (candidates
                ;; Everything but the pass that is starting and the ones just
                ;; before it: those are the buffers a frame is likely to draw
                ;; again.
                (sort (remove-if (lambda (entry)
                                   (>= (shm-texture-used (cdr entry))
                                       (- pass (1- hot))))
                                 (copy-list entries))
                      #'< :key (lambda (entry) (shm-texture-used (cdr entry))))))
          (dolist (entry candidates)
            (when (> total budget)
              (push entry victims)
              (decf total (shm-texture-bytes (cdr entry)))))
          (values (nreverse victims) total)))))

(defun evict-shm-caches (renderer)
  "Give back the textures RENDERER does not need, until it is inside its budget.

Returns how many were given back.  RELEASE-BUFFER-TEXTURE takes the entry off both lists
and frees the texture, which is the same call a destroyed buffer gets, so there is one way
for a texture to die and not two."
  (multiple-value-bind (victims total)
      (shm-cache-victims (renderer-shm-caches renderer)
                         (gles2-renderer-shm-cache-budget renderer)
                         (gles2-renderer-shm-cache-pass renderer))
    (declare (ignore total))
    (dolist (entry victims)
      (incf (gles2-renderer-shm-cache-evictions renderer))
      (release-buffer-texture renderer (car entry)))
    (length victims)))

(defmethod renderer-begin-pass ((renderer gles2-renderer))
  "Age every cache by one pass, then give back what the budget no longer allows.

Called by the scene at the start of every pass of drawing, so nothing the pass is about
to draw can be evicted: it will be marked as used in this pass."
  (incf (gles2-renderer-shm-cache-pass renderer))
  (evict-shm-caches renderer))

(defun gles2-renderer-shm-cache-bytes (renderer)
  "How many bytes of texture RENDERER is holding for client buffers.

Asked of the list rather than kept in a counter: a total that is only ever updated in
two places drifts, and the number the budget is checked against is the one thing about
eviction no frame could show."
  (reduce (lambda (sum entry) (+ sum (shm-texture-bytes (cdr entry))))
          (renderer-shm-caches renderer) :initial-value 0))

(defun gles2-renderer-shm-cache-count (renderer)
  "How many client buffers RENDERER is holding a texture for."
  (length (renderer-shm-caches renderer)))

(defun allocate-shm-texture (width height &optional (used 0))
  "An empty BGRA texture of WIDTH x HEIGHT, with no pixels in it yet, used in pass USED.

USED defaults to 0, which is older than any pass, so an unmarked texture is the first to
be given back.  The texture is clamped and nearest-filtered: a client's buffer is drawn
at 1:1 unless the destination rectangle says otherwise."
  (cffi:with-foreign-object (ids :unsigned-int 1)
    (%gl-gen-textures 1 ids)
    (let ((texture (cffi:mem-aref ids :unsigned-int 0)))
      ;; Drain anything a previous call left behind: the check below has to be
      ;; about this allocation, and GL's error flag is a latch.
      (loop while (plusp (%gl-get-error)))
      (%gl-bind-texture +gl-texture-2d+ texture)
      ;; GLES2 takes no row length, so the rows of the image have to be adjacent
      ;; in memory; where they are not, the uploader below hands over one row at a
      ;; time.  Alignment 1 keeps a narrow row's byte count from mattering.
      (%gl-pixel-store-i +gl-unpack-alignment+ 1)
      (%gl-tex-image-2d +gl-texture-2d+ 0 +gl-bgra+ width height 0
                        +gl-bgra+ +gl-unsigned-byte+ (cffi:null-pointer))
      (dolist (parameter (list (cons +gl-texture-wrap-s+ +gl-clamp-to-edge+)
                               (cons +gl-texture-wrap-t+ +gl-clamp-to-edge+)
                               (cons +gl-texture-min-filter+ +gl-nearest+)
                               (cons +gl-texture-mag-filter+ +gl-nearest+)))
        (%gl-tex-parameter-i +gl-texture-2d+ (car parameter) (cdr parameter)))
      (when (plusp (%gl-get-error))
        (error 'gles2-error
               :detail (format nil "allocating a ~Dx~D texture for a client's buffer failed"
                               width height)))
      (make-shm-texture texture width height 0 used))))

(defun upload-shm-rows (renderer buffer cache x y width height)
  "Copy one rectangle of BUFFER's pixels into CACHE's texture.

X, Y, WIDTH and HEIGHT are in buffer pixels.  A row of a client's buffer is contiguous
for WIDTH pixels starting at (X, Y), and the next row is STRIDE bytes away.  Where a whole
width of the buffer is being copied out of a buffer whose stride is exactly its width,
the rows are adjacent and the driver can have them in one call; otherwise the rectangle
goes a row at a time.  That is not a slow path with a fast path bolted on -- it is the
upload GLES2 offers without GL_UNPACK_ROW_LENGTH, and it is also the one that draws a
buffer whose stride is padded correctly."
  (let* ((pointer (wayland.server:shm-buffer-pointer buffer))
         (stride (wayland.server:shm-buffer-stride buffer))
         (tight-p (= stride (* 4 (shm-texture-width cache)))))
    (%gl-bind-texture +gl-texture-2d+ (shm-texture-texture cache))
    (%gl-pixel-store-i +gl-unpack-alignment+ 1)
    (flet ((upload (offset y-offset rows)
             (%gl-tex-sub-image-2d +gl-texture-2d+ 0 x y-offset width rows
                                   +gl-bgra+ +gl-unsigned-byte+
                                   (wayland.ffi:pointer+ pointer offset))
             (incf (gles2-renderer-upload-count renderer))
             (incf (gles2-renderer-upload-bytes renderer) (* width rows 4))))
      (if (and (zerop x) (= width (shm-texture-width cache)) tight-p)
          (upload (* stride y) y height)
          (loop for row from y below (+ y height)
                do (upload (+ (* stride row) (* 4 x)) row 1))))
    cache))

(defun shm-texture-current (buffer cache)
  "Mark CACHE as having read BUFFER's damage, and forget it when every cache has.

The region lives on the buffer, not on the cache, because that is where the damage was
recorded; it can only be cleared once no renderer is still behind, or a second renderer
would find nothing to upload and draw the pixels from before."
  (setf (shm-texture-generation cache)
        (wayland.server:shm-buffer-damage-generation buffer))
  (let ((generation (shm-texture-generation cache)))
    (when (every (lambda (entry)
                   (= generation (shm-texture-generation (cdr entry))))
                 (wayland.server:shm-buffer-caches buffer))
      (let ((region (wayland.server:shm-buffer-damage buffer)))
        (when region
          (region-clear region)))))
  cache)

(defun ensure-shm-texture (renderer buffer)
  "RENDERER's texture for BUFFER, brought up to date with what the client damaged.

The value is the GL texture id.  The buffer's damage generation decides what is uploaded:
nothing when it matches the texture, the damaged rectangles when it does not, and the whole
buffer when there is no texture yet."
  (let ((generation (wayland.server:shm-buffer-damage-generation buffer))
        (pass (gles2-renderer-shm-cache-pass renderer))
        (entry (assoc renderer (wayland.server:shm-buffer-caches buffer))))
    ;; Whatever happens next, this pass has used the cache: that is what keeps a
    ;; visible buffer out of the eviction policy's reach.
    (when entry
      (setf (shm-texture-used (cdr entry)) pass))
    (cond
      ;; Nothing kept yet: a new texture has no pixels in it, so everything is
      ;; damaged whatever the client said.
      ((null entry)
       ;; The pass that made it has used it.
       (let ((cache (allocate-shm-texture (buffer-pixel-width buffer)
                                         (buffer-pixel-height buffer) pass)))
         (upload-shm-rows renderer buffer cache 0 0
                          (buffer-pixel-width buffer) (buffer-pixel-height buffer))
         (push (cons renderer cache) (wayland.server:shm-buffer-caches buffer))
         (push (cons buffer cache) (renderer-shm-caches renderer))
         (shm-texture-current buffer cache)
         (shm-texture-texture cache)))
      ;; The client has said nothing changed: the texture is the picture.
      ((= generation (shm-texture-generation (cdr entry)))
       (shm-texture-texture (cdr entry)))
      ;; Some pixels changed: upload exactly those.
      (t
       (let ((cache (cdr entry))
             (region (wayland.server:shm-buffer-damage buffer)))
         (when (and region (not (region-empty-p region)))
           (dolist (rect (region-rectangles region))
             (destructuring-bind (x y width height) rect
               (upload-shm-rows renderer buffer cache x y width height))))
         (shm-texture-current buffer cache)
         (shm-texture-texture cache))))))

;;; ---------------------------------------------------------------------------
;;; A client's dma-buf: imported once, drawn many times
;;; ---------------------------------------------------------------------------
;;
;; This is the other way a client hands over pixels.  The import is an EGLImage
;; over the client's plane plus a texture bound to it; both cost the driver a page
;; table, not a copy, and both are created the moment the buffer is created so
;; that "can this be drawn" is answered by the request that made it rather than
;; halfway through a frame.  A failed import is then a `failed' event, which is a
;; thing the protocol has a name for.
;;
;; The texture is *not* the scratch texture: the scratch texture is re-filled per
;; draw from shared memory, while this one points at memory the client owns and
;; keeps re-filling, and re-creating it per frame would throw away the whole point
;; of the dma-buf path.

(defstruct (gles2-dmabuf-import (:constructor make-gles2-dmabuf-import (image texture)))
  (image (cffi:null-pointer) :type cffi:foreign-pointer)
  (texture 0 :type fixnum))

(defun release-gles2-import (renderer import)
  "Delete IMPORT's texture and EGLImage, if this context can still be asked to.

A renderer whose context has already been destroyed has no GL or EGL left to call, so
the objects are forgotten without a call; the slots are cleared either way, which makes a
second release a no-op."
  (when (not (cffi:null-pointer-p (gles2-renderer-context renderer)))
    (when (plusp (gles2-dmabuf-import-texture import))
      (cffi:with-foreign-object (ids :unsigned-int 1)
        (setf (cffi:mem-aref ids :unsigned-int 0)
              (gles2-dmabuf-import-texture import))
        (%gl-delete-textures 1 ids)))
    (when (not (cffi:null-pointer-p (gles2-dmabuf-import-image import)))
      (let ((destroy-image (egl-proc "eglDestroyImageKHR")))
        (cffi:foreign-funcall-pointer destroy-image ()
          :pointer (gles2-renderer-display renderer)
          :pointer (gles2-dmabuf-import-image import) :unsigned-int))))
  (setf (gles2-dmabuf-import-texture import) 0
        (gles2-dmabuf-import-image import) (cffi:null-pointer))
  nil)

(defmethod dmabuf-buffer-import ((renderer gles2-renderer) (buffer dmabuf-buffer))
  "Import BUFFER into RENDERER's context, once; answer the cached import afterwards.

The value is a GLES2-DMABUF-IMPORT, and importing an already imported buffer costs an
association list lookup.  Every plane the client described is passed to
MAKE-EGL-IMAGE, and a DRM_FORMAT_MOD_INVALID modifier becomes NIL, which asks the driver
to derive the layout.

Signals GLES2-ERROR when the driver refuses: the caller (cf.dmabuf) turns that into
linux-dmabuf's own `failed' answer rather than a crash, because a client that asks for a
modifier this driver cannot import has not done anything wrong."
  (or (cdr (assoc renderer (dmabuf-buffer-imports buffer)))
      (let* ((modifier (dmabuf-buffer-modifier buffer))
             ;; Every plane the client described, in order.  A compressed buffer's
             ;; metadata plane is not optional: with plane 0 alone the import is
             ;; EGL_BAD_MATCH on this driver, and with both planes and the
             ;; modifier it succeeds.
             (image (make-egl-image renderer
                                    (mapcar (lambda (plane)
                                              (list (dmabuf-plane-fd plane)
                                                    (dmabuf-plane-offset plane)
                                                    (dmabuf-plane-stride plane)))
                                            (dmabuf-buffer-planes buffer))
                                    (buffer-pixel-width buffer)
                                    (buffer-pixel-height buffer)
                                    (dmabuf-buffer-fourcc buffer)
                                    (if (= modifier +drm-format-mod-invalid+)
                                        nil
                                        modifier)))
             (import (make-gles2-dmabuf-import image 0)))
        (cffi:with-foreign-object (ids :unsigned-int 1)
          (%gl-gen-textures 1 ids)
          (setf (gles2-dmabuf-import-texture import)
                (cffi:mem-aref ids :unsigned-int 0)))
        (handler-case
            (progn
              (%gl-bind-texture +gl-texture-2d+ (gles2-dmabuf-import-texture import))
              (let ((bind-image (egl-proc "glEGLImageTargetTexture2DOES")))
                (cffi:foreign-funcall-pointer bind-image ()
                  :unsigned-int +gl-texture-2d+ :pointer image :void))
              (when (plusp (%gl-get-error))
                (error 'gles2-error
                       :detail "glEGLImageTargetTexture2DOES failed on a client dma-buf"))
              (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-min-filter+ +gl-nearest+)
              (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-mag-filter+ +gl-nearest+)
              (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-wrap-s+ +gl-clamp-to-edge+)
              (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-wrap-t+ +gl-clamp-to-edge+))
          (error (condition)
            (release-gles2-import renderer import)
            (error condition)))
        (push (cons renderer import) (dmabuf-buffer-imports buffer))
        (push (cons buffer import) (renderer-imports renderer))
        import)))

(defmethod release-dmabuf-buffer-import ((renderer gles2-renderer)
                                         (buffer dmabuf-buffer))
  "Forget RENDERER's import of BUFFER and free the driver objects behind it."
  (let ((entry (assoc renderer (dmabuf-buffer-imports buffer))))
    (when entry
      (release-gles2-import renderer (cdr entry))
      (setf (dmabuf-buffer-imports buffer)
            (remove entry (dmabuf-buffer-imports buffer)))
      (setf (renderer-imports renderer)
            (remove (cdr entry) (renderer-imports renderer) :key #'cdr))
      t)))

(defmethod composite-buffer ((target gles2-target) (buffer dmabuf-buffer)
                             &key (x 0) (y 0) width height (transform 0) (filter :nearest)
                               (opacity 1.0) clip-rounded color-transform)
  "Draw a client's linux-dmabuf buffer, through the texture its import made.

X and Y default to 0, WIDTH and HEIGHT to the buffer's own pixel size, TRANSFORM to 0
(the untransformed case) and FILTER to :NEAREST; they mean what they mean for a wl_shm
buffer.  A buffer that cannot be drawn is skipped and the value is still T.

The channel order is the EGL import's job, not this file's: EGL_EXT_image_dma_buf_import
defines the texture's RGBA components from the DRM fourcc, so a BGRA-ordered buffer
samples as the same colour as an RGBA-ordered one.  That is the one place this path
differs from the wl_shm upload, where the byte order is this file's to get wrong."
  (let ((import (and (buffer-drawable-p buffer)
                     (dmabuf-buffer-import (target-renderer target) buffer))))
    (when import
      (bind-target target)
      (let* ((renderer (target-renderer target))
             (buffer-width (buffer-pixel-width buffer))
             (buffer-height (buffer-pixel-height buffer))
             (display-width (or width buffer-width))
             (display-height (or height buffer-height))
             (opaque (buffer-opaque-p buffer)))
        (if (and opaque (>= opacity 1) (null clip-rounded))
            (%gl-disable +gl-blend+)
            (progn (%gl-enable +gl-blend+)
                   (%gl-blend-func +gl-one+ +gl-one-minus-src-alpha+)))
        (unwind-protect
             (call-with-clip target
                             (lambda ()
                               (draw-texture renderer target
                                             (gles2-dmabuf-import-texture import)
                                             x y display-width display-height
                                             buffer-width buffer-height transform filter
                                             opaque opacity clip-rounded color-transform)))
          (%gl-disable +gl-blend+)))
      t)))

(defmethod copy-target-region ((source gles2-target) (target gles2-target) region)
  "Copy REGION of SOURCE into TARGET by drawing SOURCE's texture at 1:1.

REGION is in device pixels and the targets must be the same size.  The value is T when
the copy happened and NIL when the two targets disagree about which row is the frame's
top, which is the one case where a texture-row-to-texture-row blit would invert the
frame.

GLES2 has no glBlitFramebuffer (that arrived in GLES3), but a copy needs no new
machinery: the renderer already draws a texture into a rectangle through the seam's
transform, and with the two targets the same size an identity transform makes that draw
exactly a copy.  The target's clip does the restricting, so a debt with seven rectangles
is seven draws -- the same shape as every other draw in this file.

The flip check is not defensive padding: a dma-buf target is read by the CRTC with its
first row on top, and an owned target is read back with its last row first, so a pair that
disagreed would copy the frame upside down.  Both scanout targets are imports and always
agree; the check keeps a future mixed pair from being wrong in silence."
  (unless (eq (target-flip-y source) (target-flip-y target))
    (return-from copy-target-region nil))
  (let ((previous-clip (when (target-clipped-p target)
                         (let ((copy (make-region)))
                           (region-copy copy (target-clip target))
                           copy))))
    (unwind-protect
         (progn
           (bind-target target)
           ;; SRC, not OVER: a repair replaces what the buffer held, and a blended
           ;; copy of an opaque frame is the same pixels only by luck.
           (%gl-disable +gl-blend+)
           (target-set-clip target region)
           (call-with-clip
            target
            (lambda ()
              ;; Deliberately NOT DRAW-TEXTURE: that draws a *buffer*, whose first
              ;; row in memory is the frame's top, and a target's first row is not
              ;; (an owned target's row 0 is the frame's bottom, an imported one's
              ;; is its top -- TARGET-FLIP-Y).  A copy is texture row to texture
              ;; row, so the quad is built the other way up (:FLIP-Y NIL) and the
              ;; texcoords run 0 to 1: destination row R then samples source row R
              ;; for a pair that agrees about which row is first, which is the
              ;; check above.
              (let ((program (renderer-texture-program (target-renderer target))))
                (%gl-bind-texture +gl-texture-2d+ (target-texture source))
                (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-min-filter+ +gl-nearest+)
                (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-mag-filter+ +gl-nearest+)
                (%gl-use-program (program-id program))
                (when (>= (program-texture-sampler program) 0)
                  (%gl-uniform-1i (program-texture-sampler program) 0))
                ;; Not opaque: a copy keeps the alpha it found.
                (when (>= (program-opaque-source program) 0)
                  (%gl-uniform-1i (program-opaque-source program) 0))
                (when (>= (program-opacity program) 0)
                  (%gl-uniform-1f (program-opacity program) 1.0))
                (draw-quad program
                           (quad-positions 0 0 (target-width target) (target-height target)
                                           (target-width target) (target-height target)
                                           :flip-y nil)
                           (vector 0.0 0.0 1.0 0.0 0.0 1.0 1.0 1.0)))))
           t)
      (if previous-clip
          (target-set-clip target previous-clip)
          (target-clear-clip target))
      (when previous-clip
        (destroy-region previous-clip)))))

;;; ---------------------------------------------------------------------------
;;; Drawing
;;; ---------------------------------------------------------------------------

(defmethod fill-target ((target gles2-target) argb)
  "Fill the target through its clip, with a premultiplied colour.

ARGB is a premultiplied 0xAARRGGBB word.  A clear, not a quad: glClear honours the
scissor rectangle, so the clipped case is the same call and the undamaged pixels are not
written at all.  Returns TARGET."
  (bind-target target)
  (multiple-value-bind (red green blue alpha) (premultiplied-components argb)
    (call-with-clip
     target
     (lambda ()
       (%gl-clear-color red green blue alpha)
       (%gl-clear +gl-color-buffer-bit+))))
  target)

(defmethod fill-rect ((target gles2-target) x y width height argb &key (opacity 1.0))
  "Fill a device rectangle, clamped to the target exactly as the pixman renderer clamps.

X, Y, WIDTH and HEIGHT are device pixels, out of range or partly so, and ARGB is a
premultiplied 0xAARRGGBB colour.  Returns TARGET.

Clamping is not redundant: a rectangle entirely outside must draw nothing, and on a
scanout buffer the pixels past the edge are unmapped memory.  GL would clip it here, but
the contract is the seam's and two renderers must answer it the same way."
  (let ((x1 (max 0 x))
        (y1 (max 0 y))
        (x2 (min (target-width target) (+ x width)))
        (y2 (min (target-height target) (+ y height))))
    (when (and (< x1 x2) (< y1 y2))
      (bind-target target)
      (call-with-clip target
                      (lambda ()
                        (draw-solid (target-renderer target) target
                                    x1 y1 (- x2 x1) (- y2 y1) argb opacity)))))
  target)

(defmethod fill-rounded-rect ((target gles2-target) x y width height radius argb
                              &key (opacity 1.0))
  "Fill the X, Y, WIDTH x HEIGHT rectangle of TARGET with corners of RADIUS.

RADIUS 0 takes FILL-RECT's path, so a frame without rounding is the same pixels it
always was.  Otherwise the shape is drawn by the rounded shader, whose SDF is
antialiased per fragment, and GL's scissor keeps a rectangle that hangs off the target
inside it.  OPACITY fades the shape.  Returns TARGET."
  (if (<= radius 0)
      (fill-rect target x y width height argb :opacity opacity)
      (when (and (plusp width) (plusp height))
        (bind-target target)
        (call-with-clip target
                        (lambda ()
                          (draw-rounded-rect (target-renderer target) target
                                             x y width height radius 0 argb
                                             opacity)))))
  target)

(defmethod stroke-rounded-rect ((target gles2-target) x y width height radius thickness
                                argb &key (opacity 1.0))
  "Stroke the X, Y, WIDTH x HEIGHT rectangle of TARGET inside a band of THICKNESS.

The band follows the rounded outline and lies inside it -- a frame's border as one
shape, so its corners are round.  A thickness of zero draws nothing.  OPACITY fades
the border.  Returns TARGET."
  (when (and (plusp width) (plusp height) (plusp thickness))
    (bind-target target)
    (call-with-clip target
                    (lambda ()
                      (draw-rounded-rect (target-renderer target) target
                                         x y width height radius thickness argb
                                         opacity))))
  target)

(defmethod composite-buffer ((target gles2-target) buffer
                             &key (x 0) (y 0) width height (transform 0) (filter :nearest)
                               (opacity 1.0) clip-rounded color-transform)
  "Draw a client's wl_shm buffer from its own texture, in the rectangle the scene asks for.

X and Y default to 0, WIDTH and HEIGHT to the buffer's own pixel size, TRANSFORM to 0 (the
untransformed case) and FILTER to :NEAREST.  A buffer that cannot be drawn is skipped and
the value is still T, which is the same answer the reference renderer gives by answering
NIL from its image.

The texture is the buffer's, not the renderer's scratch: it survives the frame, and this
draw uploads only what the client said it changed since the last one."
  (when (buffer-drawable-p buffer)
    (bind-target target)
    (let* ((renderer (target-renderer target))
           (buffer-width (buffer-pixel-width buffer))
           (buffer-height (buffer-pixel-height buffer))
           (display-width (or width buffer-width))
           (display-height (or height buffer-height))
           (opaque (buffer-opaque-p buffer))
           (texture (ensure-shm-texture renderer buffer)))
      ;; wl_shm ARGB8888 is premultiplied bytes B,G,R,A, which is GL's RGBA;
      ;; XRGB8888 has an undefined fourth byte, so the shader forces its alpha to
      ;; 1 (the shader does it because GLES2 cannot upload a 3-byte pixel from a
      ;; 4-byte stride).
      (if (and opaque (>= opacity 1) (null clip-rounded))
          (%gl-disable +gl-blend+)
          (progn (%gl-enable +gl-blend+)
                 (%gl-blend-func +gl-one+ +gl-one-minus-src-alpha+)))
      (unwind-protect
           (call-with-clip target
                           (lambda ()
                             (draw-texture renderer target
                                           texture
                                           x y display-width display-height
                                           buffer-width buffer-height transform filter
                                           opaque opacity clip-rounded color-transform)))
        (%gl-disable +gl-blend+))))
  t)

(defmethod release-buffer-texture ((renderer gles2-renderer)
                                   (buffer wayland.server:shm-buffer))
  "Free RENDERER's texture for BUFFER and forget it on both sides of the list.

The value is T when there was a texture to free and NIL when BUFFER had none for this
context."
  (let ((entry (assoc renderer (wayland.server:shm-buffer-caches buffer))))
    (when entry
      (let ((cache (cdr entry)))
        (cffi:with-foreign-object (ids :unsigned-int 1)
          (setf (cffi:mem-aref ids :unsigned-int 0) (shm-texture-texture cache))
          (%gl-delete-textures 1 ids))
        (setf (shm-texture-texture cache) 0
              (wayland.server:shm-buffer-caches buffer)
              (remove entry (wayland.server:shm-buffer-caches buffer))
              (renderer-shm-caches renderer)
              (remove cache (renderer-shm-caches renderer) :key #'cdr))
        t))))

(defmethod composite-bitmap ((target gles2-target) octets width height
                             &key (x 0) (y 0) dest-width dest-height (filter :nearest)
                               (opacity 1.0))
  "Draw premultiplied ARGB8888 OCTETS over the target, scaled when asked.

OCTETS is an (UNSIGNED-BYTE 8) vector of WIDTH x HEIGHT pixels, each a little-endian
0xAARRGGBB word; X and Y default to 0, and DEST-WIDTH and DEST-HEIGHT default to WIDTH and
HEIGHT, so the bitmap is drawn at 1:1 unless a size is given.  FILTER is :NEAREST (the
default) or :BILINEAR, the same choice COMPOSITE-BUFFER takes.  The pixels go through the
scratch texture, which is right because a bitmap is drawn once.  Returns T."
  (when (and (plusp width) (plusp height))
    (bind-target target)
    (let* ((renderer (target-renderer target))
           (draw-width (or dest-width width))
           (draw-height (or dest-height height)))
      (cffi:with-pointer-to-vector-data (pointer octets)
        (upload-scratch renderer pointer width height))
      (%gl-enable +gl-blend+)
      (%gl-blend-func +gl-one+ +gl-one-minus-src-alpha+)
      (unwind-protect
           (call-with-clip target
                           (lambda ()
                             (draw-texture renderer target
                                           (renderer-scratch-texture renderer)
                                           x y draw-width draw-height
                                           width height 0 filter nil opacity)))
        (%gl-disable +gl-blend+))))
  t)

(defmethod composite-bitmap-mesh ((target gles2-target) octets source-width
                                  source-height columns rows points
                                  &key (filter :nearest) (opacity 1.0))
  "Draw OCTETS warped over the mesh by the texture program.

The bitmap is uploaded to the scratch texture exactly as COMPOSITE-BITMAP does,
then the grid's triangles sample it at the point UVs; FILTER and OPACITY are the
same uniforms COMPOSITE-BITMAP sets."
  (when (and (plusp source-width) (plusp source-height)
             (>= columns 2) (>= rows 2))
    (bind-target target)
    (let* ((renderer (target-renderer target))
           (program (renderer-texture-program renderer)))
      (cffi:with-pointer-to-vector-data (pointer octets)
        (upload-scratch renderer pointer source-width source-height))
      (%gl-bind-texture +gl-texture-2d+ (renderer-scratch-texture renderer))
      (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-min-filter+
                           (if (eq filter :nearest) +gl-nearest+ +gl-linear+))
      (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-mag-filter+
                           (if (eq filter :nearest) +gl-nearest+ +gl-linear+))
      (%gl-use-program (program-id program))
      (when (>= (program-texture-sampler program) 0)
        (%gl-uniform-1i (program-texture-sampler program) 0))
      (when (>= (program-opaque-source program) 0)
        (%gl-uniform-1i (program-opaque-source program) 0))
      (when (>= (program-opacity program) 0)
        (%gl-uniform-1f (program-opacity program) (coerce opacity 'single-float)))
      (%gl-enable +gl-blend+)
      (%gl-blend-func +gl-one+ +gl-one-minus-src-alpha+)
      (unwind-protect
           (call-with-clip
            target
            (lambda ()
              (draw-mesh-triangles
               program target columns rows points
               (lambda (u v) (values u v)))))
        (%gl-disable +gl-blend+))))
  t)

(defmethod fill-rounded-rect-mesh ((target gles2-target) columns rows points
                                   width height radius thickness argb
                                   &key (opacity 1.0))
  "Draw a rounded rectangle or border band through the mesh with the rounded shader.

The shader evaluates its signed distance from the interpolated rest-space position,
which draw-mesh-triangles feeds as U*WIDTH and V*HEIGHT, so the edge follows the
deforming lattice exactly as the reference renderer's mask does."
  (when (and (plusp width) (plusp height) (>= columns 2) (>= rows 2)
             (plusp (ldb (byte 8 24) (scale-colour-opacity argb opacity))))
    (bind-target target)
    (let* ((renderer (target-renderer target))
           (program (renderer-rounded-program renderer)))
      (%gl-use-program (program-id program))
      (multiple-value-bind (red green blue alpha) (premultiplied-components argb)
        (%gl-uniform-4f (program-colour program) red green blue alpha))
      (%gl-uniform-2f (program-size program) (coerce width 'single-float)
                      (coerce height 'single-float))
      (%gl-uniform-1f (program-radius program) (coerce radius 'single-float))
      (%gl-uniform-1f (program-thickness program) (coerce thickness 'single-float))
      (when (>= (program-opacity program) 0)
        (%gl-uniform-1f (program-opacity program) (coerce opacity 'single-float)))
      (%gl-enable +gl-blend+)
      (%gl-blend-func +gl-one+ +gl-one-minus-src-alpha+)
      (unwind-protect
           (call-with-clip
            target
            (lambda ()
              (draw-mesh-triangles
               program target columns rows points
               (lambda (u v) (values (* u width) (* v height))))))
        (%gl-disable +gl-blend+))))
  target)

(defmethod fill-shadow-mesh ((target gles2-target) columns rows points
                             width height radius blur argb &key (opacity 1.0))
  "Draw a soft shadow through the mesh with the shadow program's SDF.

WIDTH and HEIGHT are the undeformed footprint in device pixels; each point's UV
is its rest position across that footprint, so the interpolated UV is the
rest-space coordinate the shadow shader evaluates its rounded distance at.
The mesh bends the footprint while the falloff keeps following the same shape."
  (when (and (plusp width) (plusp height) (>= columns 2) (>= rows 2)
             (plusp (ldb (byte 8 24) (scale-colour-opacity argb opacity))))
    (bind-target target)
    (let* ((renderer (target-renderer target))
           (program (renderer-shadow-program renderer)))
      (%gl-use-program (program-id program))
      (multiple-value-bind (red green blue alpha) (premultiplied-components argb)
        (%gl-uniform-4f (program-colour program) red green blue alpha))
      (when (>= (program-size program) 0)
        (%gl-uniform-2f (program-size program)
                        (coerce width 'single-float) (coerce height 'single-float)))
      (when (>= (program-radius program) 0)
        (%gl-uniform-1f (program-radius program)
                        (coerce (or radius 0) 'single-float)))
      (when (>= (program-blur program) 0)
        (%gl-uniform-1f (program-blur program)
                        (coerce (or blur 0) 'single-float)))
      (when (>= (program-opacity program) 0)
        (%gl-uniform-1f (program-opacity program) (coerce opacity 'single-float)))
      (%gl-enable +gl-blend+)
      (%gl-blend-func +gl-one+ +gl-one-minus-src-alpha+)
      (unwind-protect
           (call-with-clip
            target
            (lambda ()
              (draw-mesh-triangles
               program target columns rows points
               (lambda (u v) (values (* u width) (* v height))))))
        (%gl-disable +gl-blend+))))
  target)

;;; ---------------------------------------------------------------------------
;;; Effects: offscreen blur and soft shadows
;;; ---------------------------------------------------------------------------
;;
;; A backdrop blur is the one effect that needs an offscreen pass: a framebuffer
;; cannot sample its own colour texture while drawing into it, so the backdrop is
;; copied into a scratch target, blurred horizontally into a second one, blurred
;; vertically back into the first, and composited into the destination through the
;; rounded shape's mask.  The kernel is the seam's nine-tap one, with integer texel
;; offsets, so the pixman renderer's CPU arithmetic and this shader agree about which
;; samples a blur averages.  A shadow needs no offscreen target: its falloff is the
;; signed distance to the inset rounded shape, computed per fragment.

(defun target-device-texcoords (target left top width height)
  "Eight floats mapping a device rectangle of TARGET to its texture coordinates.

LEFT, TOP, WIDTH and HEIGHT are in target device pixels, top-down.  The result is in
QUAD-POSITIONS' vertex order, so it can be handed to DRAW-QUAD with a quad whose
positions were built for the same rectangle in another target.  TARGET-FLIP-Y decides
whether the frame's top row is texture coordinate one or zero."
  (let* ((tw (coerce (target-width target) 'single-float))
         (th (coerce (target-height target) 'single-float))
         (u0 (/ left tw))
         (u1 (/ (+ left width) tw))
         (flip (target-flip-y target))
         (vtop (if flip (/ (- th top) th) (/ top th)))
         (vbottom (if flip (/ (- th (+ top height)) th)
                     (/ (+ top height) th))))
    (vector u0 vtop u1 vtop u0 vbottom u1 vbottom)))

(defun ensure-blur-targets (renderer width height)
  "Two scratch targets for RENDERER, each at least WIDTH x HEIGHT; two values.

The targets are reused until a larger blur needs them, and then rebuilt at the new
size; both belong to RENDERER and are freed by CLOSE-GLES2-RENDERER."
  (let ((a (renderer-blur-a renderer)))
    (if (and a
             (>= (target-width a) width)
             (>= (target-height a) height))
        (values a (renderer-blur-b renderer))
        (progn
          (when a (destroy-target a))
          (when (renderer-blur-b renderer)
            (destroy-target (renderer-blur-b renderer)))
          (let ((na (make-render-target renderer width height))
                (nb (make-render-target renderer width height)))
            (setf (renderer-blur-a renderer) na
                  (renderer-blur-b renderer) nb)
            (values na nb))))))

(defun copy-target-rect-to-target (renderer dest source left top width height dx dy)
  "Copy a rectangle of SOURCE into DEST at DX, DY, with no blend.

LEFT, TOP, WIDTH and HEIGHT are in SOURCE's device coordinates; the caller has already
made DEST current.  This is not COPY-TARGET-REGION: that copies between targets that
agree about row order, while a blur may run from a scanout target whose memory is
top-down into an owned target whose row zero is the frame's bottom."
  (let ((program (renderer-texture-program renderer)))
    (bind-target dest)
    (%gl-disable +gl-blend+)
    (%gl-use-program (program-id program))
    (%gl-bind-texture +gl-texture-2d+ (target-texture source))
    (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-min-filter+ +gl-nearest+)
    (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-mag-filter+ +gl-nearest+)
    (when (>= (program-texture-sampler program) 0)
      (%gl-uniform-1i (program-texture-sampler program) 0))
    (when (>= (program-opaque-source program) 0)
      (%gl-uniform-1i (program-opaque-source program) 0))
    (when (>= (program-opacity program) 0)
      (%gl-uniform-1f (program-opacity program) 1.0))
    (draw-quad program
               (quad-positions dx dy width height
                               (target-width dest) (target-height dest)
                               :flip-y (target-flip-y dest))
               (target-device-texcoords source left top width height))
    dest))

(defun draw-blur-pass (renderer dest source dx dy width height sx sy step dirx diry)
  "Run one separable blur direction from SOURCE into DEST.

DX, DY, WIDTH and HEIGHT place the destination in DEST's device space, SX and SY the
corresponding source rectangle, STEP the spacing between the nine taps and DIRX, DIRY
either horizontally or vertically one.  Both targets are the same size and row order,
so the source rectangle and destination rectangle usually share coordinates."
  (let ((program (renderer-blur-program renderer)))
    (bind-target dest)
    (%gl-disable +gl-blend+)
    (%gl-use-program (program-id program))
    (%gl-bind-texture +gl-texture-2d+ (target-texture source))
    (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-min-filter+ +gl-nearest+)
    (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-mag-filter+ +gl-nearest+)
    (when (>= (program-texture-sampler program) 0)
      (%gl-uniform-1i (program-texture-sampler program) 0))
    (when (>= (program-opacity program) 0)
      (%gl-uniform-1f (program-opacity program) 1.0))
    (when (>= (program-texel-size program) 0)
      (%gl-uniform-2f (program-texel-size program)
                      (/ 1.0 (coerce (target-width source) 'single-float))
                      (/ 1.0 (coerce (target-height source) 'single-float))))
    (when (>= (program-direction program) 0)
      (%gl-uniform-2f (program-direction program)
                      (coerce dirx 'single-float) (coerce diry 'single-float)))
    (when (>= (program-blur-step program) 0)
      (%gl-uniform-1f (program-blur-step program) (coerce step 'single-float)))
    (draw-quad program
               (quad-positions dx dy width height
                               (target-width dest) (target-height dest)
                               :flip-y (target-flip-y dest))
               (target-device-texcoords source sx sy width height))
    dest))

(defun draw-blurred-backdrop (renderer target source left top width height
                              dx dy radius)
  "Composite SOURCE's rectangle into TARGET through a rounded mask.

LEFT, TOP, WIDTH and HEIGHT are in SOURCE's device space, DX, DY the destination's
top-left in TARGET, and RADIUS the rounded corner radius (zero for a square).  The
mask multiplies the sampled texture's premultiplied colour, and the destination is
blended OVER so the antialiased edge keeps the pixels outside the shape."
  (let ((program (renderer-textured-rounded-program renderer))
        (tw (coerce (target-width source) 'single-float))
        (th (coerce (target-height source) 'single-float))
        (flip (target-flip-y source)))
    (bind-target target)
    (%gl-enable +gl-blend+)
    (%gl-blend-func +gl-one+ +gl-one-minus-src-alpha+)
    (%gl-use-program (program-id program))
    (%gl-bind-texture +gl-texture-2d+ (target-texture source))
    (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-min-filter+ +gl-nearest+)
    (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-mag-filter+ +gl-nearest+)
    (when (>= (program-texture-sampler program) 0)
      (%gl-uniform-1i (program-texture-sampler program) 0))
    (when (>= (program-opacity program) 0)
      (%gl-uniform-1f (program-opacity program) 1.0))
    (when (>= (program-size program) 0)
      (%gl-uniform-2f (program-size program)
                      (coerce width 'single-float) (coerce height 'single-float)))
    (when (>= (program-radius program) 0)
      (%gl-uniform-1f (program-radius program) (coerce (or radius 0) 'single-float)))
    (when (>= (program-uv-origin program) 0)
      (%gl-uniform-2f (program-uv-origin program)
                      (/ left tw)
                      (if flip (/ (- th top) th) (/ top th))))
    (when (>= (program-uv-scale program) 0)
      (%gl-uniform-2f (program-uv-scale program)
                      (/ 1.0 tw)
                      (if flip (- (/ 1.0 th)) (/ 1.0 th))))
    (unwind-protect
         (call-with-clip
          target
          (lambda ()
            (draw-quad program
                       (quad-positions dx dy width height
                                       (target-width target) (target-height target)
                                       :flip-y (target-flip-y target))
                       (vector 0.0 0.0
                               (coerce width 'single-float) 0.0
                               0.0 (coerce height 'single-float)
                               (coerce width 'single-float)
                               (coerce height 'single-float)))))
      (%gl-disable +gl-blend+))
    target))

(defmethod blur-backdrop ((target gles2-target) x y width height radius blur)
  "Blur TARGET's pixels under the rounded shape X, Y, WIDTH, HEIGHT with BLUR.

The backdrop is copied into an offscreen target, blurred horizontally and vertically
with the seam's nine-tap kernel, and blended back through the rounded mask, so only
the shape's pixels change and the caller's clip still bounds them.  Returns true when
it drew."
  (let ((step (blur-step blur)))
    (when (and (plusp step) (plusp width) (plusp height))
      (let* ((renderer (target-renderer target))
             (pad (* 4 step))
             (tw (target-width target))
             (th (target-height target))
             (left (max 0 (- x pad)))
             (top (max 0 (- y pad)))
             (right (min tw (+ x width pad)))
             (bottom (min th (+ y height pad)))
             (cw (- right left))
             (ch (- bottom top)))
        (when (and (plusp cw) (plusp ch))
          (let* ((ix (- x left))
                 (iy (- y top))
                 (out-x (max 0 ix))
                 (out-y (max 0 iy))
                 (out-x2 (min cw (+ ix width)))
                 (out-y2 (min ch (+ iy height)))
                 (h-x out-x)
                 (h-y (max 0 (- iy pad)))
                 (h-x2 out-x2)
                 (h-y2 (min ch (+ iy height pad))))
            (when (and (< out-x out-x2) (< out-y out-y2)
                       (< h-x h-x2) (< h-y h-y2))
              (multiple-value-bind (a b) (ensure-blur-targets renderer cw ch)
                (copy-target-rect-to-target renderer a target left top cw ch 0 0)
                (draw-blur-pass renderer b a h-x h-y (- h-x2 h-x) (- h-y2 h-y)
                                h-x h-y step 1.0 0.0)
                (draw-blur-pass renderer a b out-x out-y (- out-x2 out-x)
                                (- out-y2 out-y) out-x out-y step 0.0 1.0)
                (draw-blurred-backdrop renderer target a out-x out-y
                                       (- out-x2 out-x) (- out-y2 out-y)
                                       (+ left out-x) (+ top out-y)
                                       (or radius 0))
                t))))))))

(defmethod fill-shadow-rect ((target gles2-target) x y width height radius blur argb
                             &key (opacity 1.0))
  "Draw a soft shadow around the rounded rectangle inset by BLUR in TARGET.

X, Y, WIDTH and HEIGHT are the footprint including the falloff, RADIUS the shape's
corner radius, BLUR the falloff in device pixels, and ARGB the premultiplied shadow
colour.  The shader computes the rounded signed distance and maps it to coverage, so
the shadow is soft at any size without an offscreen target.  Returns TARGET."
  (when (and (plusp width) (plusp height)
             (plusp (ldb (byte 8 24) (scale-colour-opacity argb opacity))))
    (let* ((renderer (target-renderer target))
           (program (renderer-shadow-program renderer)))
      (bind-target target)
      (%gl-use-program (program-id program))
      (multiple-value-bind (red green blue alpha) (premultiplied-components argb)
        (%gl-uniform-4f (program-colour program) red green blue alpha))
      (when (>= (program-size program) 0)
        (%gl-uniform-2f (program-size program)
                        (coerce width 'single-float) (coerce height 'single-float)))
      (when (>= (program-radius program) 0)
        (%gl-uniform-1f (program-radius program) (coerce (or radius 0) 'single-float)))
      (when (>= (program-blur program) 0)
        (%gl-uniform-1f (program-blur program) (coerce (or blur 0) 'single-float)))
      (when (>= (program-opacity program) 0)
        (%gl-uniform-1f (program-opacity program) (coerce opacity 'single-float)))
      (%gl-enable +gl-blend+)
      (%gl-blend-func +gl-one+ +gl-one-minus-src-alpha+)
      (unwind-protect
           (call-with-clip
            target
            (lambda ()
              (draw-quad program
                         (quad-positions x y width height
                                         (target-width target) (target-height target)
                                         :flip-y (target-flip-y target))
                         (vector 0.0 0.0
                                 (coerce width 'single-float) 0.0
                                 0.0 (coerce height 'single-float)
                                 (coerce width 'single-float)
                                 (coerce height 'single-float)))))
        (%gl-disable +gl-blend+))))
  target)

;;; ---------------------------------------------------------------------------
;;; Named effects: one cached program and one offscreen copy
;;; ---------------------------------------------------------------------------
;;
;; An effect shader reads a copy of the rectangle already drawn into TARGET.  A
;; framebuffer cannot sample its own texture, so the rectangle is copied into one
;; reusable scratch target and drawn back through the effect's program with SRC
;; blending.  The program is compiled lazily by name the first time that effect is
;; asked for, cached on the renderer, and recompiled when the registry's GLSL changes;
;; a shader that fails to compile is logged once and leaves the picture unchanged
;; rather than taking a frame down.

(defun effect-program (renderer effect)
  "The GL program for EFFECT in RENDERER, compiling or caching it as needed.

Returns NIL when the effect's shader does not compile; the failure is remembered with
its source so a per-frame draw does not retry the compiler or repeat the log line."
  (let* ((table (renderer-effect-programs renderer))
         (name (effect-name effect))
         (source (or (effect-glsl effect) ""))
         (entry (gethash name table)))
    (cond
      ((and entry (equal (first entry) source))
       (let ((compiled (cdr entry)))
         (and (not (eq compiled :failed)) compiled)))
      (t
       (when (and entry (not (eq (cdr entry) :failed)))
         (%gl-delete-program (program-id (cdr entry))))
       (let ((compiled
               (handler-case
                   (make-program source (format nil "effect ~A" name) :textured t)
                 (gles2-error (condition)
                   (wayland.server:log-message
                    :warn "effect ~A: ~A" name (gles2-error-detail condition))
                   :failed))))
         (setf (gethash name table) (cons source compiled))
         (and (not (eq compiled :failed)) compiled))))))

(defun ensure-effect-target (renderer width height)
  "One scratch target for RENDERER at least WIDTH x HEIGHT, reused across effects.

The target is rebuilt only when a larger effect needs it, and is freed by
CLOSE-GLES2-RENDERER."
  (let ((target (renderer-effect-target renderer)))
    (if (and target
             (>= (target-width target) width)
             (>= (target-height target) height))
        target
        (progn
          (when target (destroy-target target))
          (setf (renderer-effect-target renderer)
                (make-render-target renderer width height))))))

(defmethod apply-effect ((target gles2-target) name x y width height
                         &key (progress 1.0))
  "Apply the named effect NAME to the X, Y, WIDTH x HEIGHT rectangle of TARGET.

PROGRESS runs 0..1, zero the identity.  The rectangle is copied into the renderer's
scratch target, then drawn back through the effect's cached GLSL program with the
seam's uniforms; the target's clip bounds the draw.  Returns true when it drew."
  (let* ((effect (find-effect name))
         (source (and effect (effect-glsl effect)))
         (progress (max 0d0 (min 1d0 (float (or progress 1d0) 1d0)))))
    (when (and effect source (plusp progress)
               (not (eq (effect-name effect) :none))
               (plusp width) (plusp height))
      (let* ((x1 (max 0 x))
             (y1 (max 0 y))
             (x2 (min (target-width target) (+ x width)))
             (y2 (min (target-height target) (+ y height)))
             (w (- x2 x1))
             (h (- y2 y1)))
        (when (and (plusp w) (plusp h))
          (let* ((renderer (target-renderer target))
                 (program (effect-program renderer effect)))
            (when program
              (let* ((scratch (ensure-effect-target renderer w h))
                     (texcoords (target-device-texcoords scratch 0 0 w h))
                     (u0 (aref texcoords 0))
                     (v0 (aref texcoords 1))
                     (u1 (aref texcoords 2))
                     (v2 (aref texcoords 5)))
                (copy-target-rect-to-target renderer scratch target x1 y1 w h 0 0)
                (bind-target target)
                (%gl-disable +gl-blend+)
                (%gl-use-program (program-id program))
                (%gl-bind-texture +gl-texture-2d+ (target-texture scratch))
                (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-min-filter+ +gl-nearest+)
                (%gl-tex-parameter-i +gl-texture-2d+ +gl-texture-mag-filter+ +gl-nearest+)
                (when (>= (program-texture-sampler program) 0)
                  (%gl-uniform-1i (program-texture-sampler program) 0))
                (when (>= (program-progress program) 0)
                  (%gl-uniform-1f (program-progress program)
                                  (coerce progress 'single-float)))
                (when (>= (program-opacity program) 0)
                  (%gl-uniform-1f (program-opacity program) 1.0))
                (when (>= (program-size program) 0)
                  (%gl-uniform-2f (program-size program)
                                  (coerce w 'single-float)
                                  (coerce h 'single-float)))
                (when (>= (program-texel-size program) 0)
                  (%gl-uniform-2f (program-texel-size program)
                                  (/ 1.0 (coerce w 'single-float))
                                  (/ 1.0 (coerce h 'single-float))))
                (when (>= (program-uv-origin program) 0)
                  (%gl-uniform-2f (program-uv-origin program) u0 v0))
                (when (>= (program-uv-scale program) 0)
                  (%gl-uniform-2f (program-uv-scale program)
                                  (- u1 u0) (- v2 v0)))
                (unwind-protect
                     (call-with-clip
                      target
                      (lambda ()
                        (draw-quad program
                                   (quad-positions x1 y1 w h
                                                   (target-width target)
                                                   (target-height target)
                                                   :flip-y (target-flip-y target))
                                   (vector 0.0 0.0 1.0 0.0
                                           0.0 1.0 1.0 1.0))))
                  (%gl-disable +gl-blend+))
                t))))))))

;;; ---------------------------------------------------------------------------
;;; The renderer
;;; ---------------------------------------------------------------------------

(defmethod print-object ((renderer gles2-renderer) stream)
  (print-unreadable-object (renderer stream :type t)
    (format stream "~A on ~A" (gles2-renderer-gl-version renderer)
            (gles2-renderer-gl-renderer renderer))))

(defun load-egl ()
  "Load libEGL and libGLESv2, or signal GLES2-ERROR saying the machine has none.

Loaded on demand rather than at load time: a machine with no GPU must be able to run the
reference renderer, and a compositor that cannot start without a GPU is not the
compositor this project is building."
  (handler-case
      (progn (cffi:load-foreign-library 'libegl)
             (cffi:load-foreign-library 'libglesv2))
    (error (condition)
      (error 'gles2-error
             :detail (format nil "EGL/GLES could not be loaded: ~A" condition)))))

(defun split-extensions (string)
  "STRING as a list of extension names; NIL for NIL or an empty string.

GL and EGL report their extensions as one space-separated string, and every caller wants
the names."
  (let ((extensions '())
        (start 0))
    (when (or (null string) (zerop (length string)))
      (return-from split-extensions '()))
    (loop for space = (position #\Space string :start start)
          do (push (subseq string start space) extensions)
          if space
            do (setf start (1+ space))
          else
            do (return (nreverse extensions)))))

(defun gl-string (name)
  "A GL string for NAME (GL_VERSION, GL_RENDERER), or an empty string.

An empty string rather than NIL keeps a renderer slot a string whatever the driver
answers, so a log line or a PRINT-OBJECT never has to test it."
  (let ((pointer (%gl-get-string name)))
    (if (cffi:null-pointer-p pointer)
        ""
        (cffi:foreign-string-to-lisp pointer))))

(defun gl-bgra-available-p ()
  "A true value when this context can upload bytes in the order a client already has them.

GL_BGRA is core in GLES3 and an extension in GLES2, and every driver that can run this
renderer has one or the other.  A driver with neither would draw every client's frame
with red and blue exchanged, so it is asked once, here, and refused rather than silently
mis-drawn."
  (or (not (null (search "GL_EXT_texture_format_BGRA8888"
                         (gl-string +gl-extensions+) :test #'char-equal)))
      (let ((version (gl-string +gl-version+)))
        (and (>= (length version) 11)
             (string= "OpenGL ES 3" version :end1 11 :end2 11)))))

(defun make-gles2-renderer (&key (client-version 2) (shm-cache-budget *shm-cache-budget*))
  "Open the GPU, make a GLES2 (or CLIENT-VERSION) context current, and compile the two
programs a frame draws with.

CLIENT-VERSION is the EGL_CONTEXT_CLIENT_VERSION the context is asked for, 2 by default
and 3 for a driver whose BGRA support is core.  SHM-CACHE-BUDGET is how many bytes of
client textures the context may keep; a test that wants to see the bound enforced sets it
small rather than allocating hundreds of buffers to reach 64 MiB.

The value is a GLES2-RENDERER, left as the current context.  Signals GLES2-ERROR when the
machine has no usable EGL, or when a step of the open fails, naming the step: a machine
without libEGL is a fact about the machine, not a compositor bug, and a driver that cannot
take a client's byte order is refused here rather than drawing wrong colours later."
  (load-egl)
  (let ((display (cffi:null-pointer))
        (context (cffi:null-pointer))
        (renderer nil))
    (unwind-protect
         (progn
           (let ((get-platform-display (egl-proc "eglGetPlatformDisplayEXT")))
             (setf display
                   (cffi:foreign-funcall-pointer get-platform-display ()
                     :unsigned-int +egl-platform-surfaceless-mesa+
                     :pointer (cffi:null-pointer) :pointer (cffi:null-pointer)
                     :pointer))
             (when (cffi:null-pointer-p display)
               (error 'gles2-error
                      :detail "eglGetPlatformDisplayEXT(EGL_PLATFORM_SURFACELESS_MESA) returned no display")))
           (cffi:with-foreign-objects ((major :int) (minor :int))
             (unless (plusp (%egl-initialize display major minor))
               (error 'gles2-error
                      :detail (format nil "eglInitialize failed: ~A"
                                      (egl-error-string (%egl-get-error)))))
             (unless (plusp (%egl-bind-api +egl-opengl-es-api+))
               (error 'gles2-error
                      :detail (format nil "eglBindAPI(EGL_OPENGL_ES_API) failed: ~A"
                                      (egl-error-string (%egl-get-error)))))
             (cffi:with-foreign-object (attribs :int 3)
               (setf (cffi:mem-aref attribs :int 0) +egl-context-client-version+
                     (cffi:mem-aref attribs :int 1) client-version
                     (cffi:mem-aref attribs :int 2) +egl-none+)
               (setf context (%egl-create-context display +egl-no-config-khr+
                                                  (cffi:null-pointer) attribs)))
             (when (cffi:null-pointer-p context)
               (error 'gles2-error
                      :detail (format nil "eglCreateContext (GLES ~D) failed: ~A"
                                      client-version (egl-error-string (%egl-get-error)))))
             (unless (plusp (%egl-make-current display (cffi:null-pointer)
                                               (cffi:null-pointer) context))
               (error 'gles2-error
                      :detail (format nil "eglMakeCurrent failed: ~A"
                                      (egl-error-string (%egl-get-error)))))
             (setf renderer
                   (make-instance 'gles2-renderer
                                  :gpu-timer (make-gpu-timer)
                                  :name "gles2"
                                  :description "EGL surfaceless, GLES2"
                                  :display display
                                  :context context
                                  :egl-vendor (or (%egl-query-string display +egl-vendor+) "")
                                  :egl-version (or (%egl-query-string display +egl-version+) "")
                                  :egl-extensions
                                  (split-extensions (%egl-query-string display +egl-extensions+))
                                  :gl-version (gl-string +gl-version+)
                                  :gl-renderer (gl-string +gl-renderer+)
                                  :bgra-p (gl-bgra-available-p)
                                  :dmabuf-formats (query-dmabuf-formats display)
                                  :shm-cache-budget shm-cache-budget
                                  :solid-program (make-program *solid-fragment-shader*
                                                               "solid" :textured nil)
                                  :texture-program (make-program *texture-fragment-shader*
                                                                 "texture" :textured t)
                                  :clipped-texture-program
                                  (make-program *clipped-texture-fragment-shader*
                                                "clipped-texture"
                                                :vertex-source *clipped-vertex-shader*)
                                  :color-texture-program
                                  (make-program *color-texture-fragment-shader*
                                                "color-texture"
                                                :vertex-source *clipped-vertex-shader*)
                                  :rounded-program (make-program *rounded-fragment-shader*
                                                                 "rounded" :rounded t)
                                  :textured-rounded-program
                                  (make-program *textured-rounded-fragment-shader*
                                                "textured-rounded" :textured nil)
                                  :blur-program (make-program *blur-fragment-shader*
                                                              "blur" :textured nil)
                                  :shadow-program (make-program *shadow-fragment-shader*
                                                                "shadow" :textured nil)))
             (unless (renderer-bgra-p renderer)
               (error 'gles2-error
                      :detail "this driver has neither GL_EXT_texture_format_BGRA8888 nor GLES3, so a client's pixels cannot be uploaded in their own byte order"))
             ;; One texture reused as the source of every draw; the first one is
             ;; allocated here so that a frame never pays for it.
             (cffi:with-foreign-object (ids :unsigned-int 1)
               (%gl-gen-textures 1 ids)
               (setf (renderer-scratch-texture renderer)
                     (cffi:mem-aref ids :unsigned-int 0)))
             renderer))
      (unless renderer
        (unless (cffi:null-pointer-p context)
          (%egl-destroy-context display context))
        (unless (cffi:null-pointer-p display)
          (%egl-terminate display))))))

(defun close-gles2-renderer (renderer)
  "Release the programs, the scratch texture, the client copies, the context and the display.

RENDERER's client imports and client shared-memory textures are freed here as well,
because they outlive the draw and would otherwise outlive the context.  The value is NIL,
and a second call is a no-op, which is the promise a compositor restart needs."
  (let ((display (gles2-renderer-display renderer))
        (context (gles2-renderer-context renderer)))
    (unless (cffi:null-pointer-p display)
      ;; A client's imports are this renderer's to free: a compositor that exits
      ;; with live buffers should not leave the driver's page tables to the
      ;; process teardown, and every entry knows which buffer's alist to clean
      ;; too.
      (dolist (entry (copy-list (renderer-imports renderer)))
        (release-dmabuf-buffer-import renderer (car entry)))
      (setf (renderer-imports renderer) nil)
      ;; A client's shared-memory textures outlive the draw, so they would outlive
      ;; the context too: every one of them is freed here.
      (dolist (entry (copy-list (renderer-shm-caches renderer)))
        (release-buffer-texture renderer (car entry)))
      (setf (renderer-shm-caches renderer) nil)
      (%egl-make-current display (cffi:null-pointer) (cffi:null-pointer)
                         (cffi:null-pointer))
      (dolist (target (remove nil (list (renderer-blur-a renderer)
                                        (renderer-blur-b renderer)
                                        (renderer-effect-target renderer))))
        (destroy-target target))
      (setf (renderer-blur-a renderer) nil
            (renderer-blur-b renderer) nil
            (renderer-effect-target renderer) nil)
      (maphash (lambda (name entry)
                 (declare (ignore name))
                 (when (and (consp entry) (not (eq (cdr entry) :failed)))
                   (%gl-delete-program (program-id (cdr entry)))))
               (renderer-effect-programs renderer))
      (clrhash (renderer-effect-programs renderer))
      (dolist (program (remove nil (list (renderer-solid-program renderer)
                                         (renderer-texture-program renderer)
                                         (renderer-clipped-texture-program renderer)
                                         (renderer-color-texture-program renderer)
                                         (renderer-rounded-program renderer)
                                         (renderer-textured-rounded-program renderer)
                                         (renderer-blur-program renderer)
                                         (renderer-shadow-program renderer))))
        (%gl-delete-program (program-id program)))
      (let ((scratch (renderer-scratch-texture renderer)))
        (unless (zerop scratch)
          (cffi:with-foreign-object (ids :unsigned-int 1)
            (setf (cffi:mem-aref ids :unsigned-int 0) scratch)
            (%gl-delete-textures 1 ids))
          (setf (renderer-scratch-texture renderer) 0)))
      (free-gpu-timer (gles2-renderer-gpu-timer renderer))
      (setf (gles2-renderer-gpu-timer renderer) nil)
      (unless (cffi:null-pointer-p context)
        (%egl-destroy-context display context))
      (%egl-terminate display))
    (setf (slot-value renderer 'display) (cffi:null-pointer)
          (slot-value renderer 'context) (cffi:null-pointer))
    nil))

;;; ---------------------------------------------------------------------------
;;; What the renderer reports
;;; ---------------------------------------------------------------------------

(defun gles2-renderer-dmabuf-import-p (renderer)
  "A true value when RENDERER's driver imports dma-bufs at all
(EGL_EXT_image_dma_buf_import)."
  (member "EGL_EXT_image_dma_buf_import"
          (gles2-renderer-egl-extensions renderer) :test #'string=))

(defun gles2-renderer-dmabuf-import-modifiers-p (renderer)
  "A true value when RENDERER's driver can import a specific modifier, not only the linear
case (EGL_EXT_image_dma_buf_import_modifiers)."
  (member "EGL_EXT_image_dma_buf_import_modifiers"
          (gles2-renderer-egl-extensions renderer) :test #'string=))

(defmethod renderer-dmabuf-p ((renderer gles2-renderer))
  "A GPU renderer serves a dma-buf client when it can import and has a format to offer.

CHECK-GLES2-RENDERER holds the three questions, asked here so that the protocol half
cannot promise an import the renderer cannot do."
  (check-gles2-renderer renderer))

(defmethod renderer-dmabuf-formats ((renderer gles2-renderer))
  "The driver's own answer, cached at open time by QUERY-DMABUF-FORMATS.

Each entry is (FOURCC . MODIFIERS), so a protocol layer can offer both the format and the
modifiers the driver actually imports."
  (gles2-renderer-dmabuf-formats renderer))

(defun check-gles2-renderer (renderer)
  "True when RENDERER is what a GPU renderer has to be to be useful.

Three things, each of them a dependency of the dma-buf path rather than of this file: a
context, a dma-buf import path, and at least one format to import.  A renderer that
answers no is still a valid renderer -- it just cannot serve a dma-buf client."
  (and (not (cffi:null-pointer-p (gles2-renderer-context renderer)))
       (gles2-renderer-dmabuf-import-p renderer)
       (plusp (length (gles2-renderer-dmabuf-formats renderer)))))
