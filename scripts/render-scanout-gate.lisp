;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; A gate for scanout: the GPU renders into a *scanout* buffer.
;;;;
;;;; Run by scripts/render-scanout-gate.sh.  A libdrm dumb buffer is the buffer this
;;;; stack already scans out; a pixman target draws into its mapping, and a GL target
;;;; draws into the same memory through a dma-buf import.  The same scene is drawn
;;;; both ways and the *mapping* is compared -- which is the only check that matters
;;;; for scanout: what reaches the screen is what the CRTC reads, not what a
;;;; renderer thinks it drew.
;;;;
;;;; No master, no mode, no screen: creating and mapping a dumb buffer is allowed on
;;;; a card another compositor owns, which is why this gate runs while the machine is
;;;; in use.  A machine with no card, no permission or no GPU answers 77 and the
;;;; clause skips.

(asdf:load-system "cl-compositor-framework")

(in-package #:cl-user)

(defparameter *card* (or (uiop:getenv "CL_SCANOUT_CARD") "/dev/dri/card1"))
(defparameter *failures* 0)
(defparameter *checks* 0)
(defparameter *background* #xFF101820)

;; Records one check.  VALUE decides PASS or FAIL, DESCRIPTION names the check and
;; DETAIL, when given, is appended to the line; *checks* counts every call and
;; *failures* the calls where VALUE was NIL.  Returns NIL, and the counters become the
;; exit status at the end of the run.
(defun check (value description &optional detail)
  (incf *checks*)
  (if value
      (format t "  ok   ~A~@[ — ~A~]~%" description detail)
      (progn (incf *failures*)
             (format t "  FAIL ~A~@[ — ~A~]~%" description detail))))

;; Returns the little-endian 32-bit word starting at byte offset INDEX in OCTETS.  The
;; four bytes are read without a bounds check, so INDEX has to leave room for all four.
(defun word-at (octets index)
  (logior (aref octets index) (ash (aref octets (1+ index)) 8)
          (ash (aref octets (+ index 2)) 16) (ash (aref octets (+ index 3)) 24)))

(defun draw-scene (target)
  "Draw one scene through the seam: a scene a scanout buffer can hold.

TARGET receives the background, two overlapping rectangles and a translucent veil over
both.  Returns TARGET, so calls can be chained."
  (cf.render:fill-target target *background*)
  (cf.render:fill-rect target 8 8 60 40 #xFF00FF00)
  (cf.render:fill-rect target 40 30 40 30 #xFF0000FF)
  ;; A translucent veil over both: the blend is where a renderer's arithmetic shows.
  (cf.render:fill-rect target 20 20 50 50 #x80808080)
  target)

(defun frame-octets (buffer)
  "Copy BUFFER's mapping into a Lisp octet vector, pitch and all.

The copy is pitch times height bytes of row-major memory, padding at the end of every
row included, so a caller indexes it with the buffer's pitch and not with its width."
  (let* ((length (* (cf.backend.drm:dumb-buffer-pitch buffer)
                    (cf.backend.drm:dumb-buffer-height buffer)))
         (octets (make-array length :element-type '(unsigned-byte 8)))
         (pointer (cf.backend.drm:dumb-buffer-mapping buffer)))
    (dotimes (index length octets)
      (setf (aref octets index) (cffi:mem-aref pointer :unsigned-char index)))))

(defun check-texture-channels (reference gpu reference-target gpu-target)
  "Draw one client-shaped bitmap through both renderers and check the channels.

A client's pixels are a premultiplied ARGB bitmap, and this is the path a *client*
takes: a texture, sampled and written.  Every other comparison in this gate draws
solids, which go to a uniform and cannot be swapped, so a renderer that exchanged red
and blue would pass them all; this is the comparison that catches it.  The bitmap's
first pixel is red and its second is blue, so the mapping says whether the CRTC reads
red where the client put red.

REFERENCE and GPU are the two dumb buffers, and REFERENCE-TARGET and GPU-TARGET the
targets drawn over them.  Returns NIL; both checks are recorded through CHECK."
  (let* ((bitmap (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0))
         (pitch (cf.backend.drm:dumb-buffer-pitch gpu)))
    (setf (aref bitmap 0) #x00 (aref bitmap 1) #x00
          (aref bitmap 2) #xFF (aref bitmap 3) #xFF)   ; #xFFFF0000, red
    (setf (aref bitmap 4) #xFF (aref bitmap 5) #x00
          (aref bitmap 6) #x00 (aref bitmap 7) #xFF)   ; #xFF0000FF, blue
    (cf.render:composite-bitmap reference-target bitmap 2 2
                                :x 0 :y 0 :dest-width 64 :dest-height 64)
    (cf.render:composite-bitmap gpu-target bitmap 2 2
                                :x 0 :y 0 :dest-width 64 :dest-height 64)
    (cf.render:flush-target gpu-target)
    (let* ((reference-octets (frame-octets reference))
           (gpu-octets (frame-octets gpu))
           (width-bytes (* 64 4))
           (difference
             (loop for row below 64
                   thereis (loop for column below width-bytes
                                 unless (or (= 3 (mod column 4))
                                            (= (aref gpu-octets
                                                     (+ (* row width-bytes) column))
                                               (aref reference-octets
                                                     (+ (* row width-bytes) column))))
                                   return (list row column)))))
      (check (null difference)
             "a client bitmap in a scanout buffer matches pixman's"
             (if difference
                 (format nil "first differs at row ~D byte ~D"
                         (first difference) (second difference))
                 (format nil "~D bytes over 64x64, all equal" (* 64 width-bytes))))
      (flet ((rgb (x y)
               (logand #xFFFFFF (word-at gpu-octets (+ (* y pitch) (* x 4))))))
        (check (= #xFF0000 (rgb 4 4))
               "and the client's red is red where the CRTC reads it"
               (format nil "#x~6,'0X" (rgb 4 4)))
        (check (= #x0000FF (rgb 40 4))
               "and its blue is blue"
               (format nil "#x~6,'0X" (rgb 40 4)))))))

(defun check-readback-is-the-mapping (gpu gpu-target)
  "A readback of an imported target must be its mapping, row for row.

A screenshot has no screencopy protocol to go through, so it is taken by reading a
target back -- and a dma-buf target is already top-down in memory, so a readback that
turns it over is a screenshot upside down, in a file, where nothing else here would see
it.

GPU is the dumb buffer and GPU-TARGET the dma-buf target imported over it.  Returns
NIL; the check is recorded through CHECK."
  (let* ((readback (cf.render:target-octets-copy gpu-target))
         (mapping (frame-octets gpu))
         (pitch (cf.backend.drm:dumb-buffer-pitch gpu))
         (row-bytes (* 120 4))
         (difference
           (loop for row below 90
                 thereis (loop for column below row-bytes
                               ;; The fourth byte is the XRGB padding: the CRTC
                               ;; ignores it and a readback reports the alpha GL
                               ;; invents for a format that has none.
                               unless (or (= 3 (mod column 4))
                                          (= (aref readback (+ (* row row-bytes) column))
                                             (aref mapping (+ (* row pitch) column))))
                                 return (list row column)))))
    (check (null difference)
           "and a readback of the target is the mapping, row for row"
           (if difference
               (format nil "first differs at row ~D byte ~D"
                       (first difference) (second difference))
               (format nil "~D bytes, all equal" (* 90 row-bytes))))))

;; Runs the gate and exits: 0 when at least one check ran and none failed, 1 otherwise,
;; and 77 when there is no card or no usable GL renderer, which the harness reads as a
;; skip.
(defun main ()
  (format t "render-scanout-gate: the GPU drawing into a scanout buffer (phase 5, D71)~%")
  (let ((device nil) (gl nil) (reference nil) (gpu nil))
    (handler-case
        (setf device (cf.backend.drm:open-drm-device *card*))
      (error (condition)
        (format t "  SKIP no card at ~A: ~A~%" *card* condition)
        (uiop:quit 77)))
    (handler-case
        (setf gl (cf.render.gles2:make-gles2-renderer))
      (cf.render.gles2:gles2-error (condition)
        (format t "  SKIP no GPU renderer: ~A~%"
                (cf.render.gles2:gles2-error-detail condition))
        (uiop:quit 77)))
    (unwind-protect
         (progn
           (setf reference (cf.backend.drm:drm-create-dumb device 120 90)
                 gpu (cf.backend.drm:drm-create-dumb device 120 90))
           (cf.backend.drm:drm-map-dumb device reference)
           (cf.backend.drm:drm-map-dumb device gpu)
           (check t "two scanout-sized dumb buffers exist and are mapped"
                  (format nil "pitch ~D" (cf.backend.drm:dumb-buffer-pitch gpu)))
           (let ((fd (cf.backend.drm:drm-export-dmabuf device gpu)))
             (check (and (integerp fd) (plusp fd))
                    "the buffer exports as a dma-buf descriptor" (format nil "fd ~D" fd))
             (check (= fd (cf.backend.drm:drm-export-dmabuf device gpu))
                    "and exporting it twice gives the same descriptor, not a leak"))
           ;; The reference renderer paints into its mapping; the GPU renders into the
           ;; imported dma-buf.  The same scene, the same size, the same pitch.
           (let* ((reference-target (cf.render:make-target-over-pointer
                                     (cf.backend.drm:dumb-buffer-mapping reference)
                                     (cf.backend.drm:dumb-buffer-width reference)
                                     (cf.backend.drm:dumb-buffer-height reference)
                                     :stride (cf.backend.drm:dumb-buffer-pitch reference)))
                  (gpu-target (cf.render.gles2:make-target-from-dmabuf
                               gl (cf.backend.drm:dumb-buffer-dmabuf-fd gpu)
                               120 90 (cf.backend.drm:dumb-buffer-pitch gpu)
                               (cf.backend.drm:dumb-buffer-fourcc gpu))))
             (unwind-protect
                  (progn
                    (check (cf.render.gles2:gles2-target-p gpu-target)
                           "the dma-buf imports as a render target")
                    (draw-scene reference-target)
                    (draw-scene gpu-target)
                    ;; The GPU's writes have to be in the buffer's memory before the
                    ;; mapping is read -- and, in a real session, before the flip.
                    (cf.render:flush-target gpu-target)
                    (let* ((a (frame-octets reference))
                           (b (frame-octets gpu))
                           ;; A dumb buffer is XRGB8888: the fourth byte is padding,
                           ;; and the two renderers are entitled to differ in it --
                           ;; pixman's ARGB target writes 255 there, the GPU's XRGB
                           ;; import leaves it undefined, and the CRTC ignores it.  So
                           ;; the comparison is of what a screen can show: RGB.
                           (masked (lambda (octets)
                                     (loop for index below (length octets)
                                           unless (= 3 (mod index 4))
                                             collect (aref octets index))))
                           (pixels-a (funcall masked a))
                           (pixels-b (funcall masked b))
                           (index (loop for i below (min (length pixels-a) (length pixels-b))
                                        when (/= (elt pixels-a i) (elt pixels-b i))
                                          return i)))
                      (check (null index)
                             "the GPU's frame in the scanout buffer equals pixman's (RGB)"
                             (if index
                                 (format nil "first RGB byte ~D differs: pixman #x~2,'0X, gl #x~2,'0X"
                                         index (elt pixels-a index) (elt pixels-b index))
                                 (format nil "~D pixels, all equal" (floor (length a) 4))))
                      ;; The scanout reads the mapping, so a correct frame in the
                      ;; mapping is the whole claim.  One sample makes the point
                      ;; concrete and would show the background on a copy that never
                      ;; landed.  (12,12) is inside the green rectangle and outside the
                      ;; veil.
                      (check (= #xFF00FF00
                                (logior #xFF000000
                                        (logand #x00FFFFFF
                                                (word-at b (+ (* 12 (cf.backend.drm:dumb-buffer-pitch gpu))
                                                              (* 12 4))))))
                             "and a pixel the scene painted reads back through the mapping"
                             (format nil "#x~8,'0X"
                                     (word-at b (+ (* 12 (cf.backend.drm:dumb-buffer-pitch gpu))
                                                   (* 12 4)))))))
                      (check-texture-channels reference gpu reference-target gpu-target)
                      (check-readback-is-the-mapping gpu gpu-target)
               (cf.render:destroy-target gpu-target)
               (cf.render:destroy-target reference-target))
           ;; The copy the VT backend makes on every second frame: one scanout target
           ;; into another.  The pair has to be two imports -- and a copy that disagreed
           ;; about which row is first would be a frame upside down in the buffer the
           ;; CRTC reads, which is exactly what this comparison would show.
           (let ((whole (cf.render:make-region :width 120 :height 90))
                 (copy-target nil))
             (unwind-protect
                  (let ((gpu-target (cf.render.gles2:make-target-from-dmabuf
                                     gl (cf.backend.drm:dumb-buffer-dmabuf-fd gpu)
                                     120 90 (cf.backend.drm:dumb-buffer-pitch gpu)
                                     (cf.backend.drm:dumb-buffer-fourcc gpu))))
                    (setf copy-target
                          (cf.render.gles2:make-target-from-dmabuf
                           gl (cf.backend.drm:drm-export-dmabuf device reference)
                           120 90 (cf.backend.drm:dumb-buffer-pitch reference)
                           (cf.backend.drm:dumb-buffer-fourcc reference)))
                    (unwind-protect
                         (progn
                           (draw-scene gpu-target)
                           (cf.render:flush-target gpu-target)
                           (check (cf.render:copy-target-region gpu-target copy-target whole)
                                  "one scanout target copies into another")
                           (cf.render:flush-target copy-target)
                           (let* ((a (frame-octets gpu))
                                  (b (frame-octets reference))
                                  (first (loop for index below (min (length a) (length b))
                                               unless (or (= 3 (mod index 4))
                                                          (= (aref a index) (aref b index)))
                                                 return index)))
                             (check (null first)
                                    "and the copied buffer holds the same frame (RGB)"
                                    (if first
                                        (format nil "first differing byte ~D: ~D vs ~D"
                                                first (aref a first) (aref b first))
                                        (format nil "~D pixels, all equal" (floor (length a) 4))))))
                      (cf.render:destroy-target gpu-target)))
               (when copy-target
                 (cf.render:destroy-target copy-target))
               (cf.render:destroy-region whole)))))
      ;; Teardown runs after a failed check as well, so the dumb buffers, the exported
      ;; descriptors and the GL context are released whatever happened above.
      (mapc (lambda (buffer)
              (when buffer
                (ignore-errors (cf.backend.drm:drm-destroy-dumb device buffer))))
            (list reference gpu))
      (when gl (cf.render.gles2:close-gles2-renderer gl))
      (when device (ignore-errors (cf.backend.drm:close-drm-device device))))
    (format t "  ---- ~D checks, ~D failed~%" *checks* *failures*)
    ;; A run that checked nothing is not a pass: status 0 needs one check and no
    ;; failure.
    (uiop:quit (if (and (zerop *failures*) (plusp *checks*)) 0 1))))

(main)
