;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; wlr-screencopy version 3 on the server side: zwlr_screencopy_manager_v1 and
;;;; zwlr_screencopy_frame_v1.
;;;;
;;;; The protocol copies pixels out of the compositor and into a buffer the
;;;; client allocated for that purpose, and it does so in one shot.  A frame
;;;; object is created for an output or a region of it, announces the buffer
;;;; shape it needs, takes exactly one copy request, and answers with ready or
;;;; failed.  There is no persistent capture state and no second frame from one
;;;; object: a client that wants the next frame makes the next frame object.
;;;;
;;;; The compositor's half is two questions this layer cannot answer: how large
;;;; an output's frame is (in layout coordinates, with the output's scale), and
;;;; what its pixels currently are.  SCREENCOPY-OUTPUT-GEOMETRY and
;;;; SCREENCOPY-FRAME-OCTETS are those questions, with defaults that describe an
;;;; output instead of pretending to have one.
;;;;
;;;; Three limits are deliberate and worth stating here rather than discovered by
;;;; a client:
;;;;
;;;;   - The capture is the compositor's presented frame.  The pointer is in it
;;;;     exactly when the compositor draws the pointer, so overlay_cursor is
;;;;     honoured only in the sense that the frame is what the screen shows.
;;;;   - Only wl_shm buffers are offered, so no linux_dmabuf event is sent and a
;;;;     client must supply shared memory.  The format offered is ARGB8888.
;;;;   - copy_with_damage answers at once, with the whole captured rectangle as
;;;;     damage.  The compositor has no per-manager damage log to consult, so
;;;;     saying "everything changed" is true and costs the client a full copy
;;;;     rather than a partial one.
;;;;
;;;; Timestamps are in the presentation clock, the one presentation-time
;;;; announces: CLOCK_MONOTONIC.  A headless compositor has no vertical retrace,
;;;; so the moment the copy was made is the moment the pixels became readable.

(in-package #:wayland.server)

(defconstant +screencopy-version+ 3
  "The newest zwlr_screencopy_manager_v1 version implemented.

Version 2 added copy_with_damage and the damage event, version 3 added the
linux_dmabuf buffer type and the buffer_done terminator.  The first two are
implemented; version 3 is advertised because its buffer_done is, and because a
client that reads the buffer events needs a terminator to know the list ended.
No linux_dmabuf event is sent, which is the protocol's own answer for a
compositor that cannot copy from one.")

(defparameter *screencopy-formats*
  (list +wl-shm-format-argb8888+ +wl-shm-format-xrgb8888+)
  "The wl_shm formats a captured frame accepts.

ARGB8888 is the one announced, because a frame may have transparent pixels when
a compositor clears its output with a transparent colour; XRGB8888 is accepted
too since the bytes are the same four channels and only the alpha byte's meaning
differs.")

;;; ---------------------------------------------------------------------------
;;; What the compositor knows and the server does not
;;; ---------------------------------------------------------------------------

(defgeneric screencopy-output-geometry (output)
  (:documentation
   "How OUTPUT's frame is laid out: WIDTH, HEIGHT and SCALE, or NIL.

WIDTH and HEIGHT are in layout coordinates and SCALE is device pixels per layout
coordinate, which may be fractional, so the buffer a capture needs is WIDTH times
SCALE by HEIGHT times SCALE, rounded to whole pixels.  NIL means this output
cannot be captured, which a compositor answers for an output it describes but does
not render.

The default reads the properties wl_output and xdg-output already carry on the
resource, and answers NIL when they were never set: a server with no compositor
behind it has no frame to describe.")
  (:method ((output output))
    (let ((width (output-logical-width output))
          (height (output-logical-height output)))
      (when (and (plusp width) (plusp height))
        (values width height (max 1 (output-scale output)))))))

(defgeneric screencopy-frame-octets (output &key overlay-cursor)
  (:documentation
   "OUTPUT's current frame as ARGB8888 octets, or NIL when it has none.

Returns four values: the pixels, their width and height in device pixels, and
the distance in octets from one row to the next.  The rows are the compositor's
own top row first, so the ready event's flags are zero.  A compositor renders a
frame that is due before answering, so a capture taken between a commit and the
next frame reports the newer pixels rather than the older ones.

OVERLAY-CURSOR is the capture request's hint: true when the client asked for the
pointer to be part of the frame, NIL when it asked for it not to be.  A
compositor whose frame is one composited image answers what it has and says so;
one that can render without its pointer may honour the hint.

The default answers NIL, which the caller turns into a failed event: a transport
without pixels has nothing to copy.")
  (:method ((output output) &key overlay-cursor)
    (declare (ignore output overlay-cursor))
    nil))

;;; ---------------------------------------------------------------------------
;;; The global
;;; ---------------------------------------------------------------------------

(defun add-screencopy-manager-global (display &key (version +screencopy-version+))
  "Register zwlr_screencopy_manager_v1 on DISPLAY and return the GLOBAL.

VERSION is advertised to every client and inherited by the frames it makes."
  (add-global display
              :interface "zwlr_screencopy_manager_v1"
              :version version
              :resource-class 'zwlr-screencopy-manager-v1))

;;; ---------------------------------------------------------------------------
;;; The manager
;;; ---------------------------------------------------------------------------

(defmethod zwlr-screencopy-manager-v1.capture-output ((manager zwlr-screencopy-manager-v1)
                                                     overlay-cursor output)
  "Capture the next frame of the whole of OUTPUT and return the frame object.

OVERLAY-CURSOR is the request's hint about the pointer and is recorded on the
frame; what a frame contains is the compositor's answer.  OUTPUT must be a
wl_output from MANAGER's connection."
  (create-screencopy-frame manager output nil overlay-cursor))

(defmethod zwlr-screencopy-manager-v1.capture-output-region
    ((manager zwlr-screencopy-manager-v1) overlay-cursor output x y width height)
  "Capture the region at (X, Y), WIDTH by HEIGHT, of OUTPUT and return the frame.

The rectangle is in the output's layout coordinates, as xdg-output's logical size
describes them, and is clipped to the output's extents before anything is
announced.  A region that clips away is answered with failed rather than with a
zero-sized buffer."
  (create-screencopy-frame manager output (list x y width height) overlay-cursor))

(defmethod zwlr-screencopy-manager-v1.destroy ((manager zwlr-screencopy-manager-v1))
  "Destroy MANAGER; the frames it made stay valid, as the protocol says."
  (destroy-resource manager))

;;; ---------------------------------------------------------------------------
;;; Making a frame
;;; ---------------------------------------------------------------------------

(defun create-screencopy-frame (manager output region overlay-cursor)
  "Create a frame for OUTPUT, announce its buffer shape, and return it.

MANAGER is the zwlr_screencopy_manager_v1 the request arrived on, OUTPUT the
wl_output to capture, REGION the requested rectangle as (X Y WIDTH HEIGHT) in
layout coordinates or NIL for the whole output, and OVERLAY-CURSOR the request's
integer hint about the pointer.

The buffer event goes out as soon as the frame exists, followed by buffer_done at
version 3; that is the client's cue to allocate the buffer and ask for the copy.
An output that cannot be captured, or a region that clips to nothing, is answered
with failed at once.  Returns the frame."
  (let* ((client (resource-client manager))
         (frame (allocate-resource client
                                   (resolve-interface "zwlr_screencopy_frame_v1")
                                   :version (min +screencopy-version+
                                                 (resource-version manager))
                                   :class 'zwlr-screencopy-frame-v1)))
    (unless (and (typep output 'output)
                 (eq client (resource-client output)))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "capture needs a wl_output from this connection"))
    (setf (zwlr-screencopy-frame-v1-output frame) output
          (zwlr-screencopy-frame-v1-overlay-cursor-p frame)
          (and (plusp overlay-cursor) t))
    (multiple-value-bind (width height scale) (screencopy-output-geometry output)
      (cond
        ((or (null width) (null height) (not (plusp width)) (not (plusp height)))
         (fail-screencopy-frame frame))
        (t
         (let* ((scale (max 1 (or scale 1)))
                (x (if region (first region) 0))
                (y (if region (second region) 0))
                (region-width (if region (third region) width))
                (region-height (if region (fourth region) height))
                (left (max 0 x))
                (top (max 0 y))
                (right (min width (+ x region-width)))
                (bottom (min height (+ y region-height))))
           (if (or (<= right left) (<= bottom top))
               (fail-screencopy-frame frame)
               (progn
                 ;; A fractional scale means a layout edge lands between device
                 ;; pixels.  Rounding the two edges and subtracting keeps the
                 ;; buffer's size and the region's origin in one coordinate
                 ;; space; multiplying the width alone would leave a sliver at
                 ;; the right and bottom edges of every capture.
                 (setf (zwlr-screencopy-frame-v1-region frame)
                       (list left top (- right left) (- bottom top))
                       (zwlr-screencopy-frame-v1-scale frame) scale
                       (zwlr-screencopy-frame-v1-buffer-width frame)
                       (- (round (* right scale)) (round (* left scale)))
                       (zwlr-screencopy-frame-v1-buffer-height frame)
                       (- (round (* bottom scale)) (round (* top scale))))
                 (send-screencopy-buffer-events frame)
                 frame))))))))

(defun send-screencopy-buffer-events (frame)
  "Tell FRAME's client the wl_shm buffer shape it must allocate, then buffer_done.

The shape is the frame's device-pixel size, one buffer event for the format the
capture produces, and for a version-3 frame the terminator that says the list of
supported buffer types has ended.  Returns FRAME."
  (let ((width (zwlr-screencopy-frame-v1-buffer-width frame))
        (height (zwlr-screencopy-frame-v1-buffer-height frame)))
    (zwlr-screencopy-frame-v1.buffer frame +wl-shm-format-argb8888+
                                     width height (* 4 width))
    (when (>= (resource-version frame) 3)
      (zwlr-screencopy-frame-v1.buffer-done frame)))
  frame)

(defun fail-screencopy-frame (frame)
  "Answer FRAME with failed and return it.

Used when there is nothing to copy: an output this compositor does not render, a
region that clips away, or a buffer the client's file will not let us write.  A
client destroys the object after this event, and the frame keeps its id until it
does."
  (setf (zwlr-screencopy-frame-v1-state frame) :failed)
  (zwlr-screencopy-frame-v1.failed frame)
  frame)

;;; ---------------------------------------------------------------------------
;;; Copying the pixels
;;; ---------------------------------------------------------------------------

(defmethod zwlr-screencopy-frame-v1.copy ((frame zwlr-screencopy-frame-v1) buffer)
  "Fill BUFFER with the frame's pixels and answer with ready.

BUFFER is the wl_shm buffer the client allocated from the frame's buffer event.
One copy per frame is the protocol's rule, so a second request is
already_used, and a buffer of the wrong size, stride or format is invalid_buffer.
Both are protocol errors on the frame, which disconnect the client: a buffer that
does not match the frame would either read past its end or write past the
client's, and neither is a state any request can repair.  Returns the frame."
  (copy-screencopy-frame frame buffer nil))

(defmethod zwlr-screencopy-frame-v1.copy-with-damage ((frame zwlr-screencopy-frame-v1)
                                                     buffer)
  "Fill BUFFER and answer with damage, flags and ready; the copy_with_damage request.

The damage event carries the whole captured rectangle: this server keeps no
per-manager log of what changed since the previous frame, so the honest answer is
that everything must be copied.  Returns the frame."
  (copy-screencopy-frame frame buffer t))

(defmethod zwlr-screencopy-frame-v1.destroy ((frame zwlr-screencopy-frame-v1))
  "Destroy FRAME, used or not."
  (destroy-resource frame))

(defun copy-screencopy-frame (frame buffer damage-p)
  "Write FRAME's pixels into BUFFER and send the events that answer the request.

FRAME is the frame object and BUFFER the client's wl_shm buffer; DAMAGE-P is true
for copy_with_damage, which adds a damage event before ready.  The frame's state
decides what may happen: a frame that already answered is already_used, and one
that failed answers failed again rather than pretending to have pixels.

The copy is a row-by-row write into a writable mapping of the client's pool, so a
file that refuses one is a failed capture rather than an error in this image.
Returns FRAME."
  (let ((client (resource-client frame))
        (state (zwlr-screencopy-frame-v1-state frame)))
    (when (eq state :done)
      (protocol-error client (resource-id frame)
                      +zwlr-screencopy-frame-v1-error-already-used+
                      "this frame has already been used to copy a buffer"))
    (when (eq state :failed)
      (return-from copy-screencopy-frame (fail-screencopy-frame frame)))
    (unless (and (typep buffer 'shm-buffer)
                 (eq client (resource-client buffer)))
      (protocol-error client (resource-id frame)
                      +zwlr-screencopy-frame-v1-error-invalid-buffer+
                      "copy needs a wl_shm buffer from this connection"))
    (let* ((width (zwlr-screencopy-frame-v1-buffer-width frame))
           (height (zwlr-screencopy-frame-v1-buffer-height frame))
           (stride (shm-buffer-stride buffer)))
      (unless (and (= (shm-buffer-width buffer) width)
                   (= (shm-buffer-height buffer) height)
                   (member (shm-buffer-format buffer) *screencopy-formats*)
                   (>= stride (* 4 width)))
        (protocol-error client (resource-id frame)
                        +zwlr-screencopy-frame-v1-error-invalid-buffer+
                        "buffer is ~Dx~D stride ~D format ~D; the frame needs ~Dx~D ARGB8888 with stride at least ~D"
                        (shm-buffer-width buffer) (shm-buffer-height buffer)
                        stride (shm-buffer-format buffer)
                        width height (* 4 width)))
      (let ((destination (handler-case (shm-buffer-writable-pointer buffer)
                           (io-error () nil))))
        (unless destination
          (return-from copy-screencopy-frame (fail-screencopy-frame frame)))
        (multiple-value-bind (octets source-width source-height source-stride)
            (screencopy-frame-octets
             (zwlr-screencopy-frame-v1-output frame)
             :overlay-cursor (zwlr-screencopy-frame-v1-overlay-cursor-p frame))
          (let* ((region (zwlr-screencopy-frame-v1-region frame))
                 (scale (max 1 (zwlr-screencopy-frame-v1-scale frame)))
                 ;; The same edge rounding the buffer size used, so a capture of a
                 ;; region on a fractional output starts where its buffer says it
                 ;; does rather than a half pixel away.
                 (source-x (round (* (first region) scale)))
                 (source-y (round (* (second region) scale))))
            (unless (and octets
                         (>= source-width (+ source-x width))
                         (>= source-height (+ source-y height))
                         (>= source-stride (* 4 source-width)))
              (return-from copy-screencopy-frame (fail-screencopy-frame frame)))
            (copy-screencopy-rows octets source-stride source-x source-y
                                  destination stride width height)
            (setf (zwlr-screencopy-frame-v1-state frame) :done)
            (zwlr-screencopy-frame-v1.flags frame 0)
            (when damage-p
              (zwlr-screencopy-frame-v1.damage frame 0 0 width height))
            (multiple-value-bind (seconds nanoseconds) (presentation-timestamp)
              (zwlr-screencopy-frame-v1.ready frame
                                              (ldb (byte 32 32) seconds)
                                              (ldb (byte 32 0) seconds)
                                              nanoseconds))
            frame))))))

(defun copy-screencopy-rows (octets source-stride source-x source-y
                             destination destination-stride width height)
  "Copy WIDTH by HEIGHT pixels from OCTETS into the memory at DESTINATION.

OCTETS hold rows SOURCE-STRIDE octets apart, the first pixel wanted at
(SOURCE-X, SOURCE-Y) in device pixels, and DESTINATION is a foreign pointer whose
rows are DESTINATION-STRIDE octets apart.  One copy per row rather than one per
pixel: a 4K frame is eight million pixels, and a byte loop over them is the
difference between a screenshot and a stall.  Returns DESTINATION."
  (let ((row-bytes (* 4 width)))
    (dotimes (row height destination)
      (wayland.ffi:copy-octets-to-pointer
       octets
       (+ (* (+ source-y row) source-stride) (* source-x 4))
       (wayland.ffi:pointer+ destination (* row destination-stride))
       row-bytes))))
