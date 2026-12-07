;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; A linux-dmabuf client in Lisp: a dumb buffer's memory, a descriptor, a wl_buffer.
;;;;
;;;; This is the self-test client for the dma-buf gate.  It is deliberately the smallest
;;;; thing that exercises the whole protocol path: bind zwp_linux_dmabuf_v1, read the
;;;; format and modifier events, describe one plane of a *real* dma-buf, ask for a
;;;; wl_buffer, attach it and wait for the frame callback.  The pixels come from a
;;;; libdrm dumb buffer, exported with drmPrimeHandleToFD -- the same memory the
;;;; compositor will import -- so "did the client's pixels reach the frame" is
;;;; answerable pixel by pixel, which is the question a gate must ask.
;;;;
;;;; RUN takes a PUMP function rather than driving a reactor itself.  That is what
;;;; makes the same code work in two places: scripts/render-dmabuf-gate.lisp runs the
;;;; compositor in this process and pumps both ends, and MAIN below runs alone against
;;;; whatever compositor is in WAYLAND_DISPLAY.
;;;;
;;;; Modes:
;;;;
;;;;   :immed            create_immed, the client's id (the ordinary path)
;;;;   :create           create, the server's id, delivered in the `created' event
;;;;   :plane-gap        planes 0 and 2, so index 1 is missing; INCOMPLETE (code 3)
;;;;   :bad-format       NV12, which this compositor does not advertise; INVALID_FORMAT (4)
;;;;   :bad-plane-index  plane index 9; PLANE_IDX (1)
;;;;   :duplicate-plane  plane 0 twice; PLANE_SET (2)
;;;;   :bad-stride       a stride narrower than the width; OUT_OF_BOUNDS (6)
;;;;   :bad-dimensions   a zero width; INVALID_DIMENSIONS (5)
;;;;   :twice            a second create on the same params object; ALREADY_USED (0)

(asdf:load-system "cl-compositor-framework")

(defpackage #:dmabuf-client
  (:use #:cl)
  (:local-nicknames (#:wc #:wayland.client)
                    (#:drm #:cf.backend.drm)
                    (#:ffi #:wayland.ffi))
  (:export #:run
          #:main
          #:fill-pattern
          #:pattern-quadrants
          #:+pattern-width+
          #:+pattern-height+
          #:+attach-x+
          #:+attach-y+
          #:+format-xrgb8888+
          #:+format-nv12+
          #:+modifier-linear+
          #:+modifier-invalid+))

(in-package #:dmabuf-client)

;;; ---------------------------------------------------------------------------
;;; The picture
;;; ---------------------------------------------------------------------------
;;
;; Four quadrants, and each one earns its place:
;;
;;   red   top left      a channel swap turns it blue
;;   blue  top right     a channel swap turns it red
;;   white bottom left   a row-order flip puts it top left
;;   green bottom right  a flip moves it to top right
;;
;; So one comparison catches both a channel swap and a row-order flip at once, and
;; neither colour can hide behind the other.  XRGB8888's fourth byte is padding: it is
;; written but the reference comparison ignores it.
;;
;; The pattern is 64 by 48, the size of the dumb buffer, and the client attaches it at
;; (10, 10) on a larger surface, so the rest of the frame is background.  The gate takes
;; the size, the offset and the quadrant list from here rather than repeating them, so
;; the reference frame and the client cannot drift apart.

(defparameter +pattern-width+ 64)
(defparameter +pattern-height+ 48)
(defparameter +attach-x+ 10)
(defparameter +attach-y+ 10)

(defparameter +format-xrgb8888+ #x34325258)     ; "XR24", what a dumb buffer is
(defparameter +format-nv12+ #x3231564E)         ; "NV12", which a client must refuse
(defparameter +modifier-linear+ 0)              ; DRM_FORMAT_MOD_LINEAR
(defparameter +modifier-invalid+ #x00FFFFFFFFFFFFFF)  ; DRM_FORMAT_MOD_INVALID

(defun pattern-quadrants ()
  "Return the test pattern as four (X Y WIDTH HEIGHT ARGB) quadrants.

Coordinates are in buffer space, row 0 at the top, and the four 32 by 24 quadrants tile
the 64 by 48 pattern.  The gate draws this same list at its attach offset into its
reference frame, so neither side keeps a private copy of the picture."
  (list (list 0 0 32 24 #xFFFF0000)             ; red
        (list 32 0 32 24 #xFF0000FF)            ; blue
        (list 0 24 32 24 #xFFFFFFFF)            ; white
        (list 32 24 32 24 #xFF00FF00)))         ; green

(defun fill-pattern (buffer)
  "Write the pattern into BUFFER's mapping and return BUFFER.

BUFFER is a libdrm dumb buffer that has already been mapped.  Each row starts at the
pitch the driver reported rather than at four bytes per pattern pixel, because a dumb
buffer may pad its rows; the byte offset is shifted right by two because the mapping is
indexed in 32-bit words."
  (let* ((pitch (drm:dumb-buffer-pitch buffer))
         (pointer (drm:dumb-buffer-mapping buffer)))
    (dolist (quadrant (pattern-quadrants))
      (destructuring-bind (x0 y0 width height argb) quadrant
        (dotimes (row height)
          (dotimes (column width)
            (setf (cffi:mem-aref pointer :uint32
                                 (ash (+ (* pitch (+ y0 row))
                                         (* 4 (+ x0 column)))
                                      -2))
                  argb)))))
    buffer))

;;; ---------------------------------------------------------------------------
;;; Waiting, through the caller's pump
;;; ---------------------------------------------------------------------------

(defun wait-for (pump predicate what &key (seconds 20))
  "Pump both ends until PREDICATE returns true, or signal an error after SECONDS.

PUMP is the caller's function of (PREDICATE &KEY SECONDS), and returns true once it has
seen PREDICATE come true.  WHAT names the event being waited for and appears in the
error.  A timeout is an error rather than a shrug: a gate that proceeds after one
compares whatever happened to be on screen, which is how two empty frames come to
compare equal."
  (unless (funcall pump predicate :seconds seconds)
    (error "timed out after ~Ds waiting for ~A" seconds what)))

(defun roundtrip (display pump)
  "Synchronise DISPLAY with one wl_display.sync, pumping with PUMP, and return DISPLAY.

Pumping through the caller is what lets this answer when the compositor shares this
process and only runs while the client gives it a turn."
  (let* ((callback (wc:wl-display.sync display))
         (done nil))
    (push (lambda (event &rest arguments)
            (declare (ignore arguments))
            (when (eq event :done)
              (setf done t)))
          (wc:proxy-hooks callback))
    (wc:flush display)
    (wait-for pump (lambda () done) "wl_display.sync"))
  display)

;;; ---------------------------------------------------------------------------
;;; The global and its format list
;;; ---------------------------------------------------------------------------

(defun collect-globals (display pump)
  "Collect the globals the first roundtrip reports, as (NAME INTERFACE VERSION) lists.

Returns two values: the registry proxy and the globals in the order the compositor
reported them."
  (let* ((registry (wc:wl-display.get-registry display))
         (globals '()))
    (push (lambda (event &rest arguments)
            (when (eq event :global)
              (destructuring-bind (name interface version) arguments
                (push (list name interface version) globals))))
          (wc:proxy-hooks registry))
    (roundtrip display pump)
    (values registry (nreverse globals))))

;; Return the (NAME INTERFACE VERSION) entry of GLOBALS for INTERFACE, or NIL.  The
;; interface name is the second element of each entry.
(defun find-global (globals interface)
  (find interface globals :key #'second :test #'string=))

(defun choose-format (dmabuf)
  "Choose a format and a modifier from DMABUF's advertised format list.

Returns two values, the format fourcc and one of that format's modifiers.  XRGB8888
with the linear modifier is preferred when it is on offer, else the first pair, because
the dumb buffer is XR24 and linear: anything else means the advertisement and the
import would disagree, which is the thing this chooses in order not to hide."
  (let* ((formats (wc:dmabuf-formats dmabuf))
         (entry (or (assoc +format-xrgb8888+ formats) (first formats))))
    (unless entry
      (error "the compositor advertised zwp_linux_dmabuf_v1 but no formats"))
    (let ((modifiers (cdr entry)))
      (unless modifiers
        (error "format ~A was advertised with no modifier at all"
               (format nil "#x~8,'0X" (car entry))))
      (values (car entry)
              (or (find +modifier-linear+ modifiers)
                  (find +modifier-invalid+ modifiers)
                  (first modifiers))))))

;;; ---------------------------------------------------------------------------
;;; One run
;;; ---------------------------------------------------------------------------

(defun run (display &key (mode :immed) pump
                            (card (or (uiop:getenv "CL_DMABUF_CARD") "/dev/dri/card1")))
  "Draw one dumb buffer through linux-dmabuf and wait for the frame callback.

DISPLAY is a connected wl_display, PUMP is the caller's pump as for WAIT-FOR, MODE is
one of the protocol paths listed at the top of the file, and CARD names the DRM node
whose dumb buffer is exported.  PUMP is required, because RUN cannot know whether a
compositor shares this process.

Returns six values -- FORMAT, MODIFIER, WIDTH, HEIGHT, PITCH and the wl_buffer proxy --
the numbers the gate needs to build the same picture in pixman.  Every :BAD-* mode lets
the compositor's protocol error propagate as WC:DISPLAY-ERROR instead of drawing
anything."
  (unless pump
    (error "RUN needs a PUMP function: it cannot know whether a compositor shares this process"))
  (multiple-value-bind (registry globals) (collect-globals display pump)
    (let* ((compositor-entry (find-global globals "wl_compositor"))
           (dmabuf-entry (find-global globals "zwp_linux_dmabuf_v1")))
      (unless compositor-entry
        (error "the compositor has no wl_compositor global"))
      (unless dmabuf-entry
        (error "the compositor has no zwp_linux_dmabuf_v1 global -- it cannot import a dma-buf"))
      (let* ((compositor (wc:wl-registry.bind registry (first compositor-entry)
                                              "wl_compositor"
                                              (min 3 (third compositor-entry))))
             (dmabuf (wc:wl-registry.bind registry (first dmabuf-entry)
                                          "zwp_linux_dmabuf_v1"
                                          (min 3 (third dmabuf-entry))))
             (version (wc:proxy-version dmabuf)))
        (roundtrip display pump)
        (multiple-value-bind (format modifier) (choose-format dmabuf)
          (let* ((device (drm:open-drm-device card))
                 (dumb (drm:drm-create-dumb device +pattern-width+ +pattern-height+)))
            (unwind-protect
                 (progn
                   (drm:drm-map-dumb device dumb)
                   (fill-pattern dumb)
                   (draw-once display pump compositor dmabuf device dumb format modifier
                              version mode))
              (drm:drm-destroy-dumb device dumb)
              (drm:close-drm-device device))))))))

(defun wait-for-error (display pump what)
  "Pump until the compositor's protocol error arrives and is raised.

WHAT names the request that should have been refused and appears in the timeout error.
The predicate is never true: the only way out is the WC:DISPLAY-ERROR the client's
dispatch raises, and a timeout means the compositor accepted something it should have
refused -- which the caller turns into a failed check."
  (wc:flush display)
  (wait-for pump (lambda () nil) what :seconds 5))

(defun draw-once (display pump compositor dmabuf device dumb format modifier version mode)
  "Describe a plane, make a wl_buffer, attach it, and present one frame.

DISPLAY and PUMP talk to the compositor; COMPOSITOR and DMABUF are the bound globals,
DEVICE is the open card and DUMB the dumb buffer whose memory is exported; FORMAT and
MODIFIER are what CHOOSE-FORMAT picked, and MODE is what the caller asked for.  VERSION
is accepted to match the caller and is not used.

Each :BAD-* mode sends one specific thing the protocol forbids and then pumps until the
compositor disconnects with the matching error code; those modes never attach anything,
so a compositor that *accepts* the request is the only way past WAIT-FOR-ERROR.

The drawing modes return six values: FORMAT, MODIFIER, WIDTH, HEIGHT, PITCH and the
wl_buffer that was presented."
  (declare (ignore version))
  (let* ((fd (drm:drm-export-dmabuf device dumb))
         (pitch (drm:dumb-buffer-pitch dumb))
         (width +pattern-width+)
         (height +pattern-height+)
         (hi (ldb (byte 32 32) modifier))
         (lo (ldb (byte 32 0) modifier))
         (params (wc:zwp-linux-dmabuf-v1.create-params dmabuf)))
    (flet ((die-unless-rejected (what)
             (wait-for-error display pump what)
             ;; Reached only through the timeout, which means the compositor took the
             ;; request.
             (error "the compositor accepted ~A instead of refusing it" what)))
      (cond
        ;; A compressed buffer may have more memory planes than its fourcc has
        ;; components, so a *second* plane is legal; a *gap* is not.  Plane 2 without
        ;; plane 1 is INCOMPLETE.
        ((eq mode :plane-gap)
         (wc:zwp-linux-buffer-params-v1.add params fd 0 0 pitch hi lo)
         (wc:zwp-linux-buffer-params-v1.add params fd 2 0 pitch hi lo)
         (wc:zwp-linux-buffer-params-v1.create params width height format 0)
         (die-unless-rejected "plane 2 without plane 1"))
        ;; PLANE_SET: the same plane index twice.
        ((eq mode :duplicate-plane)
         (wc:zwp-linux-buffer-params-v1.add params fd 0 0 pitch hi lo)
         (wc:zwp-linux-buffer-params-v1.add params fd 0 0 pitch hi lo)
         (die-unless-rejected "plane 0 given twice"))
        ;; PLANE_IDX: an index outside 0..3, before any format is even known.
        ((eq mode :bad-plane-index)
         (wc:zwp-linux-buffer-params-v1.add params fd 9 0 pitch hi lo)
         (die-unless-rejected "plane index 9"))
        ;; OUT_OF_BOUNDS: a stride narrower than the width it describes.
        ((eq mode :bad-stride)
         (wc:zwp-linux-buffer-params-v1.add params fd 0 0 4 hi lo)
         (wc:zwp-linux-buffer-params-v1.create-immed params width height format 0)
         (die-unless-rejected "a stride of 4 for a 64-pixel-wide plane"))
        ;; INVALID_DIMENSIONS: a zero width.
        ((eq mode :bad-dimensions)
         (wc:zwp-linux-buffer-params-v1.add params fd 0 0 pitch hi lo)
         (wc:zwp-linux-buffer-params-v1.create-immed params 0 height format 0)
         (die-unless-rejected "a zero-width buffer"))
        ;; ALREADY_USED: a second create on a params object that made a buffer.
        ((eq mode :twice)
         (wc:zwp-linux-buffer-params-v1.add params fd 0 0 pitch hi lo)
         (wc:zwp-linux-buffer-params-v1.create-immed params width height format 0)
         (wc:zwp-linux-buffer-params-v1.create params width height format 0)
         (die-unless-rejected "a second create on the same params object"))
        (t
         (wc:zwp-linux-buffer-params-v1.add params fd 0 0 pitch hi lo)
         (let ((buffer
                 (ecase mode
                   ((:immed :bad-format)
                    (wc:zwp-linux-buffer-params-v1.create-immed
                     params width height
                     (if (eq mode :bad-format) +format-nv12+ format)
                     0))
                   (:create
                    (wc:zwp-linux-buffer-params-v1.create params width height format 0)
                    (wc:flush display)
                    (wait-for pump
                              (lambda ()
                                (or (wc:buffer-params-created-buffer params)
                                    (wc:buffer-params-failed-p params)))
                              "created or failed")
                    (wc:buffer-params-created-buffer params)))))
           (unless buffer
             (error "the compositor answered `failed' for a linear XR24 dumb buffer"))
           (let ((surface (wc:wl-compositor.create-surface compositor))
                 (presented nil))
             (wc:wl-surface.attach surface buffer +attach-x+ +attach-y+)
             (wc:wl-surface.damage surface 0 0 width height)
             (let ((frame (wc:wl-surface.frame surface)))
               (push (lambda (event &rest arguments)
                       (declare (ignore arguments))
                       (when (eq event :done)
                         (setf presented t)))
                     (wc:proxy-hooks frame)))
             (wc:wl-surface.commit surface)
             (wc:flush display)
             (wait-for pump (lambda () presented) "the frame callback")
             (values format modifier width height pitch buffer))))))))

;;; ---------------------------------------------------------------------------
;;; Alone, against whatever compositor is in WAYLAND_DISPLAY
;;; ---------------------------------------------------------------------------

;; Alone: one :immed session against whatever compositor is in WAYLAND_DISPLAY, with a
;; poll loop over WC:DISPATCH standing in for the caller's pump, and a summary line
;; naming the format, the modifier, the size, the pitch and the wl_buffer's id.
(defun main ()
  (let* ((display (wc:connect))
         (pump (lambda (predicate &key (seconds 20))
                 (let ((deadline (+ (get-internal-real-time)
                                    (* seconds internal-time-units-per-second))))
                   (loop
                     (when (funcall predicate) (return t))
                     (when (> (get-internal-real-time) deadline) (return nil))
                     ;; A short timeout keeps the predicate checked often enough that a
                     ;; frame callback is not noticed late.
                     (wc:dispatch display :timeout 0.01))))))
    (unwind-protect
         (multiple-value-bind (format modifier width height pitch buffer)
             (run display :mode :immed :pump pump)
           (format t "dmabuf-client: drew ~A~@[ (modifier #x~X)~] ~Dx~D, pitch ~D, buffer ~A~%"
                   (format nil "#x~8,'0X" format) modifier width height pitch
                   (and buffer (wc:proxy-id buffer))))
      (wc:disconnect display))))
