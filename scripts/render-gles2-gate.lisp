;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The GPU renderer gate (clause 26): a GPU renderer is openable, and what it can do
;;;; is asked rather than assumed.
;;;;
;;;; Run by scripts/render-gles2-gate.sh.  Three things are checked, and they fail
;;;; for different reasons:
;;;;
;;;;   * a context -- EGL surfaceless, GLES2, on whatever GPU the driver picks;
;;;;   * its dma-buf capability -- the import extension, the modifier extension, and
;;;;     the formats themselves, because linux-dmabuf's format feedback is this
;;;;     answer and a compositor that guesses it will hand a client a modifier it
;;;;     cannot import;
;;;;   * its teardown -- close, reopen, close, because a compositor restarts and a
;;;;     context that cannot be made twice is a context that leaks once.
;;;;
;;;; It also records where libwayland comes from: none of it is mapped before the
;;;; first context, and creating one maps the driver's own copy.  A gate is a better
;;;; place to see that than a design note, because the mapping is a fact about the
;;;; running process rather than an intention.

(asdf:load-system "cl-compositor-framework")

(in-package #:cl-user)

(defparameter *failures* 0)
(defparameter *checks* 0)

(defun check (value description &optional (detail ""))
  "Count and report one check.

VALUE is the assertion's outcome, DESCRIPTION names the check, and DETAIL is evidence
appended to the line when it is a non-empty string.  A failed check increments
*FAILURES*."
  (incf *checks*)
  (if value
      (format t "  ok   ~A~@[ — ~A~]~%" description (and (plusp (length detail)) detail))
      (progn
        (incf *failures*)
        (format t "  FAIL ~A~@[ — ~A~]~%" description (and (plusp (length detail)) detail)))))

(defun wayland-mappings ()
  "Return the number of /proc/self/maps lines that name libwayland."
  (let ((count 0))
    (with-open-file (maps "/proc/self/maps" :external-format :ascii)
      (loop for line = (read-line maps nil nil)
            while line
            when (search "libwayland" line) do (incf count)))
    count))

(defun non-empty-string-p (value)
  (and (stringp value) (plusp (length value))))

(defun formats-for (formats fourcc)
  (cdr (assoc fourcc formats)))

(defun make-gate-shm-buffer (width height fill)
  "Return a real wl_shm buffer of WIDTH x HEIGHT filled with premultiplied FILL."
  (let* ((stride (* 4 width))
         (size (* stride height))
         (fd (wayland.ffi:memfd-create "render-gles2-gate"))
         (mapping (progn (wayland.ffi:set-file-size fd size)
                         (wayland.ffi:map-file
                          fd size
                          :protection (logior wayland.ffi:+prot-read+
                                              wayland.ffi:+prot-write+))))
         (pool (make-instance 'wayland.server:shm-pool :client nil :id 20
                                                            :interface nil :version 1
                                                            :fd fd :size size))
         (buffer (make-instance 'wayland.server:shm-buffer :pool pool :offset 0
                                                             :width width :height height
                                                             :stride stride :format 0)))
    (setf (wayland.server:shm-pool-mapping pool) mapping)
    (loop for y below height
          do (loop for x below width
                   for offset = (+ (* y stride) (* x 4))
                   do (setf (cffi:mem-aref mapping :unsigned-char offset)
                            (ldb (byte 8 0) fill)
                            (cffi:mem-aref mapping :unsigned-char (+ offset 1))
                            (ldb (byte 8 8) fill)
                            (cffi:mem-aref mapping :unsigned-char (+ offset 2))
                            (ldb (byte 8 16) fill)
                            (cffi:mem-aref mapping :unsigned-char (+ offset 3))
                            (ldb (byte 8 24) fill))))
    buffer))

(defun channel-distance (a b)
  "The largest per-channel 8-bit difference between two 0xAARRGGBB words."
  (let ((max 0))
    (dolist (shift '(0 8 16 24) max)
      (setf max (max max (abs (- (ldb (byte 8 shift) a)
                                 (ldb (byte 8 shift) b))))))))

(defun main ()
  (let ((before (wayland-mappings)))
    (format t "render-gles2-gate: the GPU renderer's context (phase 5, D69)~%")
    (check (zerop before)
           "the image before any GPU context maps no libwayland"
           (format nil "~D mappings" before))
    (let ((renderer nil))
      (handler-case
          (setf renderer (cf.render.gles2:make-gles2-renderer))
        (cf.render.gles2:gles2-error (condition)
          (format t "  SKIP no GPU renderer on this machine: ~A~%"
                  (cf.render.gles2:gles2-error-detail condition))
          (uiop:quit 77))
        (error (condition)
          (format t "  FAIL opening the GPU renderer signalled ~A: ~A~%"
                  (type-of condition) condition)
          (uiop:quit 1)))
      (unwind-protect
           (progn
             (format t "  ---- EGL ~A, ~A; ~A on ~A~%"
                     (cf.render.gles2:gles2-renderer-egl-version renderer)
                     (cf.render.gles2:gles2-renderer-egl-vendor renderer)
                     (cf.render.gles2:gles2-renderer-gl-version renderer)
                     (cf.render.gles2:gles2-renderer-gl-renderer renderer))
             (check (non-empty-string-p
                     (cf.render.gles2:gles2-renderer-gl-version renderer))
                    "GL_VERSION is reported by the context")
             (check (search "OpenGL ES" (cf.render.gles2:gles2-renderer-gl-version renderer))
                    "the context is GLES, not desktop GL"
                    (cf.render.gles2:gles2-renderer-gl-version renderer))
             ;; A client's pixel is a little-endian 0xAARRGGBB word, so its first byte
             ;; in memory is blue.  Without a way to upload it as BGRA, every frame would
             ;; reach the screen with red and blue exchanged.  The renderer refuses to be
             ;; created without that, so this check also answers whether it could be
             ;; created at all.
             (check (cf.render.gles2:renderer-bgra-p renderer)
                    "the driver takes a client's pixel order (GL_BGRA, or GLES3)"
                    (if (cf.render.gles2:renderer-bgra-p renderer)
                        "GL_EXT_texture_format_BGRA8888 or a GLES3 context"
                        "neither: the GPU renderer would swap red and blue"))
             (check (cf.render.gles2:gles2-renderer-dmabuf-import-p renderer)
                    "EGL_EXT_image_dma_buf_import is offered")
             (check (cf.render.gles2:gles2-renderer-dmabuf-import-modifiers-p renderer)
                    "EGL_EXT_image_dma_buf_import_modifiers is offered")
             (let* ((formats (cf.render.gles2:gles2-renderer-dmabuf-formats renderer))
                    (xrgb (formats-for formats #x34325258))   ; DRM_FORMAT_XRGB8888
                    (argb (formats-for formats #x34325241)))  ; DRM_FORMAT_ARGB8888
               (check (plusp (length formats))
                      "the driver lists dma-buf formats"
                      (format nil "~D formats" (length formats)))
               (check (plusp (length (or xrgb '())))
                      "XRGB8888 is importable, which is every shm buffer we serve"
                      (format nil "~D modifiers" (length xrgb)))
               (check (plusp (length (or argb '())))
                      "ARGB8888 is importable, which is a client with alpha"
                      (format nil "~D modifiers" (length argb)))
               (format t "  ---- XR24 ~S, AR24 ~S~%"
                       (cf.render.gles2:fourcc-string #x34325258)
                       (cf.render.gles2:fourcc-string #x34325241)))
             (check (cf.render.gles2:check-gles2-renderer renderer)
                    "the renderer answers yes to the three things phase 5 needs")
             ;; The card's own cost of a frame.  A driver without a timer query is not a
             ;; failure -- the frame log then has no `gpu=' and the startup line says why
             ;; -- but a driver that has one must produce a positive number, and it must
             ;; be positive *after* a frame rather than on the first ask.
             (when (cf.render:gpu-timing-available-p renderer)
               (check (not (cf.render:gpu-frame-seconds renderer))
                      "no GPU measurement exists before a frame has been drawn")
               (let ((target (cf.render:make-target 256 128 :renderer renderer)))
                 (unwind-protect
                      (dotimes (index 4)
                        (declare (ignore index))
                        (cf.render:begin-gpu-timing renderer)
                        (cf.render:fill-target target #xFF204060)
                        (cf.render:flush-target target)
                        (cf.render:end-gpu-timing renderer))
                   (cf.render:destroy-target target)))
               (let ((seconds (cf.render:gpu-frame-seconds renderer)))
                 (check (and seconds (plusp seconds))
                        "and a drawn frame has one, measured on the card"
                        (format nil "~,3F ms" (* 1000.0 (or seconds 0))))))
             ;; Rounded rectangles are the GPU's own shader, not a path shared with
             ;; pixman, so their pixels are checked by construction rather than compared
             ;; against the reference renderer: a corner outside the shape, an edge inside
             ;; it, and a border band with a hole.
             (let ((target (cf.render:make-target 80 80 :renderer renderer)))
               (unwind-protect
                    (progn
                      (cf.render:fill-target target #xFF000000)
                      (cf.render:fill-rounded-rect target 8 8 64 64 16 #xFFFF0000)
                      (cf.render:flush-target target)
                      (check (= #xFF000000 (cf.render:target-pixel target 8 8))
                             "a rounded fill's corner is outside the shape"
                             (format nil "#x~8,'0X" (cf.render:target-pixel target 8 8)))
                      (check (= #xFFFF0000 (cf.render:target-pixel target 40 8))
                             "its top edge is painted"
                             (format nil "#x~8,'0X" (cf.render:target-pixel target 40 8)))
                      (check (= #xFFFF0000 (cf.render:target-pixel target 40 40))
                             "and its middle")
                      (let ((red (ldb (byte 8 16) (cf.render:target-pixel target 12 12))))
                        (check (and (plusp red) (< red 255))
                               "a pixel on the arc is partly covered"
                               (format nil "red ~D" red)))
                      (cf.render:fill-target target #xFF000000)
                      (cf.render:stroke-rounded-rect target 8 8 64 64 16 6 #xFF00FF00)
                      (cf.render:flush-target target)
                      (check (= #xFF00FF00 (cf.render:target-pixel target 40 8))
                             "a rounded border's top band is painted")
                      (check (= #xFF000000 (cf.render:target-pixel target 40 40))
                             "and its middle is left alone")
                      (check (= #xFF000000 (cf.render:target-pixel target 8 8))
                             "as is a corner outside the band"))
                 (cf.render:destroy-target target)))
             ;; Named effects: the rectangle is copied offscreen and drawn back through
             ;; the effect's shader.  Progress zero is the identity, a built-in preset
             ;; moves the edge the way the reference renderer defines it, and a
             ;; configuration's custom GLSL compiles and draws.
             (let ((target (cf.render:make-target 32 32 :renderer renderer)))
               (unwind-protect
                    (progn
                      (cf.render:fill-target target #xFF000000)
                      (cf.render:fill-rect target 0 0 12 32 #xFFFFFFFF)
                      (cf.render:flush-target target)
                      (let ((baseline (cf.render:target-octets-copy target)))
                        (check (null (cf.render:apply-effect target :pixelate 0 0 32 32
                                                             :progress 0.0))
                               "an effect at progress zero draws nothing")
                        (check (equalp baseline (cf.render:target-octets-copy target))
                               "and leaves every pixel alone")
                        (check (cf.render:apply-effect target :pixelate 0 0 32 32
                                                       :progress 1.0)
                               "a built-in effect draws")
                        (cf.render:flush-target target)
                        (check (not (equalp baseline
                                            (cf.render:target-octets-copy target)))
                               "and changes the rectangle at full strength")
                        (check (= #xFF000000 (cf.render:target-pixel target 11 0))
                               "its block quantiser agrees with pixman's reference"
                               (format nil "#x~8,'0X"
                                       (cf.render:target-pixel target 11 0))))
                      (cf.render:fill-target target #xFF000000)
                      (cf.render:fill-rect target 0 0 12 32 #xFFFFFFFF)
                      (cf.render:define-effect
                       :gate-mirror
                       :glsl "precision mediump float;
 varying vec2 v_texcoord;
 uniform sampler2D texture_sampler;
 uniform vec2 uv_origin;
 uniform vec2 uv_scale;
 void main() {
     vec2 uv = vec2(1.0 - v_texcoord.x, v_texcoord.y);
     gl_FragColor = texture2D(texture_sampler, uv_origin + uv * uv_scale);
 }")
                      (check (cf.render:apply-effect target :gate-mirror 0 0 32 32
                                                     :progress 1.0)
                             "a custom GLSL effect compiles and draws")
                      (cf.render:flush-target target)
                      (check (= #xFFFFFFFF (cf.render:target-pixel target 31 0))
                             "and its shader moves the white edge to the other side"))
                 (cf.render:clear-custom-effects)
                 (cf.render:destroy-target target))))
             ;; Colour management: a PQ/BT.2020 buffer drawn through the GPU's
             ;; colour-transform shader must agree with the seam's CPU reference.
             (let* ((target (cf.render:make-target 8 8 :renderer renderer))
                    (buffer (make-gate-shm-buffer 8 8 #xFF405060))
                    (hdr (wayland.server:color-description-windows-bt2100))
                    (srgb (wayland.server:color-description-srgb))
                    (transform (cf.render:color-transform-for hdr srgb))
                    (expected (cf.render:transform-argb-pixel #xFF405060 transform)))
               (unwind-protect
                    (progn
                      (cf.render:fill-target target #xFF000000)
                      (check (cf.render:composite-buffer target buffer :x 0 :y 0
                                                                  :width 8 :height 8
                                                                  :color-transform transform)
                             "the GPU colour-transform shader draws a client buffer")
                      (cf.render:flush-target target)
                      (let ((got (cf.render:target-pixel target 4 4)))
                        (check (<= (channel-distance got expected) 2)
                               "its PQ/BT.2020 to sRGB pixel agrees with the CPU reference"
                               (format nil "GPU #x~8,'0X, CPU #x~8,'0X" got expected))))
                 (cf.render:destroy-target target)))
        (cf.render.gles2:close-gles2-renderer renderer))
      ;; A compositor restarts; opening twice must work and closing twice must be
      ;; harmless, or the second session starts on a dead driver.
      (let ((second nil))
        (setf second (cf.render.gles2:make-gles2-renderer))
        (check (cf.render.gles2:check-gles2-renderer second)
               "a second context can be opened after the first was closed")
        (cf.render.gles2:close-gles2-renderer second)
        (cf.render.gles2:close-gles2-renderer second)
        (check t "closing a closed renderer is a no-op"))
      (let ((after (wayland-mappings)))
        (check (plusp after)
               "the driver maps its own libwayland once a context exists"
               (format nil "~D mappings, none of them ours (D69)" after))))
    (format t "  ~D checks, ~D failed~%" *checks* *failures*)
    (uiop:quit (if (zerop *failures*) 0 1))))

(main)
