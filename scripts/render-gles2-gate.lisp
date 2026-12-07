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
                 (cf.render:destroy-target target))))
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
