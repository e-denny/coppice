;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; wl_shm, wl_shm_pool and wl_buffer: client pixels in our address space.
;;;;
;;;; The client passes a file descriptor and a size.  This file maps the file
;;;; read-only and shared, because the client keeps writing into it, and treats
;;;; a buffer as a subrange of that mapping rather than a copy, so the renderer
;;;; reads the client's pixels in place.  The pool keeps the descriptor for a
;;;; later resize and for the writable view a capture writes into; the pool
;;;; object dying ends neither, because a buffer keeps the pool's pixels alive --
;;;; "it is valid to destroy the pool immediately after creating a buffer from
;;;; it" -- and a client that does exactly that (grim does, in one flush) still
;;;; expects its buffer filled.  The mapping and the descriptor both go with the
;;;; last buffer.
;;;;
;;;; A second, writable mapping is made on demand, and only for the one request
;;;; that needs to write into a client's pixels: a screen capture fills a buffer
;;;; the client allocated for that purpose.  Making the first mapping writable
;;;; would give every client's pool a write path the compositor never uses, so
;;;; the write side is a separate mapping that exists only once something asked
;;;; for it, and it is dropped when the pool is resized or released.
;;;;
;;;; This is the boundary where a client could otherwise read our memory or
;;;; crash us, so every number is checked in unbounded (bignum) arithmetic
;;;; before a pointer is formed (docs/memory-and-rendering.md §3):
;;;;
;;;;   stride   >= width * 4 and a multiple of 4
;;;;   offset   a multiple of 4
;;;;   offset + stride * (height - 1) + width * 4  <=  pool size
;;;;   width, height > 0 and within a fixed maximum
;;;;   format   one we advertised
;;;;
;;;; A violation is reported as the interface's own error code in
;;;; wl_display.error, which is how libwayland does it (wl_resource_post_error
;;;; carries the interface code), and the client is disconnected.

(in-package #:wayland.server)

;;; ---------------------------------------------------------------------------
;;; Formats
;;; ---------------------------------------------------------------------------

(defconstant +wl-shm-format-argb8888+ 0
  "ARGB8888: 32 bits per pixel with premultiplied alpha, the format toolkits
default to.")

(defconstant +wl-shm-format-xrgb8888+ 1
  "XRGB8888: 32 bits per pixel with the alpha byte ignored, what terminals and
video players usually send.")

(defparameter *shm-formats*
  (list +wl-shm-format-argb8888+ +wl-shm-format-xrgb8888+)
  "The format codes advertised on bind, in this order, as libwayland does
(docs/memory-and-rendering.md §5).

The list holds the two 32-bit formats the renderer consumes.  It grows only when
a renderer can sample a new format: advertising one nothing can draw would be a
lie to the client.")

(defparameter *shm-max-pool-size* (* 512 1024 1024)
  "Largest pool this server maps, in octets.  A client asking for more is not
rendering a screen.")

(defparameter *shm-max-dimension* 16384
  "Largest buffer side, in pixels.  16384 is well past the 3840-pixel width of a
4K display, and it keeps a client from asking for dimensions no renderer could
draw.")

(defun shm-format-supported-p (format)
  (and (integerp format) (member format *shm-formats*) t))

(defun shm-format-bytes-per-pixel (format)
  (ecase format
    ((0 1) 4)))

(defun send-shm-formats (shm)
  "Send one wl_shm.format event per advertised format to SHM, in order.

A client learns the legal format codes from these events, which go out as soon
as the client binds wl_shm.  Returns SHM."
  (dolist (format *shm-formats*)
    (wl-shm.format shm format))
  shm)

;;; ---------------------------------------------------------------------------
;;; Buffers as pixel memory
;;; ---------------------------------------------------------------------------

(defun shm-buffer-pointer (buffer)
  "Return the address of BUFFER's first pixel inside its pool's mapping.

The pointer is valid only while the pool is mapped.  A pool unmaps after its
last buffer is destroyed, so a buffer that is still usable has a mapping; if the
mapping is missing anyway, this signals INTERNAL-ERROR rather than returning a
pointer into nothing."
  (let* ((pool (shm-buffer-pool buffer))
         (mapping (shm-pool-mapping pool)))
    (unless mapping
      (error 'internal-error
             :client (resource-client buffer)
             :detail "buffer points into a pool that is not mapped"))
    (wayland.ffi:pointer+ mapping (shm-buffer-offset buffer))))

(defun shm-buffer-byte-length (buffer)
  "Return the octets BUFFER's pixels span, from its offset to its last row.

The count is STRIDE * (HEIGHT - 1) + WIDTH * 4, so it leaves out any padding
after the final row."
  (let ((stride (shm-buffer-stride buffer))
        (width (shm-buffer-width buffer))
        (height (shm-buffer-height buffer)))
    (+ (* stride (1- height)) (* width 4))))

(defun release-shm-buffer (buffer)
  "Tell the client it may reuse BUFFER's pixels, at most once per attachment.

RELEASED-P starts true, because a buffer nobody attached is the client's.
Attaching a buffer to a surface claims it (CLAIM-SHM-BUFFER clears the flag),
and this function is the one place that gives it back: it sets RELEASED-P,
clears IN-USE-P and sends wl_buffer.release.  A destroyed buffer is skipped.
Returns BUFFER."
  (unless (resource-destroyed-p buffer)
    (unless (shm-buffer-released-p buffer)
      (setf (shm-buffer-released-p buffer) t)
      (setf (shm-buffer-in-use-p buffer) nil)
      (wl-buffer.release buffer)))
  buffer)

(defun claim-shm-buffer (buffer)
  "Mark BUFFER as attached: until RELEASE-SHM-BUFFER it is the compositor's.

The flag pair makes the release happen exactly once.  Without clearing
RELEASED-P here the compositor would never release anything: the flag would
still say the client owns a buffer the compositor is drawing from, the release
would be a no-op, and a double-buffered client would wait forever for a
wl_buffer.release it can never receive.  A destroyed buffer is left alone.
Returns BUFFER."
  (unless (resource-destroyed-p buffer)
    (setf (shm-buffer-released-p buffer) nil
          (shm-buffer-in-use-p buffer) t))
  buffer)

;;; ---------------------------------------------------------------------------
;;; A writable view, for the one request that writes into a client's pixels
;;; ---------------------------------------------------------------------------

(defun shm-pool-writable-mapping (pool)
  "Return POOL's file mapped read-write, mapping it the first time it is asked for.

The mapping is the pool's whole length, shared, so writes reach the client that
allocated the buffer.  It is cached on the pool and dropped by a resize or by
RELEASE-SHM-POOL-MAPPING, because a stale mapping would be shorter than the pool
and a buffer created after a resize could point past its end.  Signals IO-ERROR
when the file refuses a writable mapping."
  (or (shm-pool-write-mapping pool)
      (setf (shm-pool-write-mapping pool)
            (wayland.ffi:map-file (shm-pool-fd pool) (shm-pool-size pool)
                                  :protection (logior wayland.ffi:+prot-read+
                                                      wayland.ffi:+prot-write+)))))

(defun shm-buffer-writable-pointer (buffer)
  "Return the address of BUFFER's first pixel in a writable view of its pool.

The pointer is valid only while the pool is mapped for writing, which is what
SHM-POOL-WRITABLE-MAPPING arranges.  A client's file can refuse a writable
mapping -- one sealed after the fact, or opened read-only -- and that failure
arrives as IO-ERROR from here rather than as a pointer nobody may write to.
Signals INTERNAL-ERROR when the pool has no writable mapping at all."
  (let* ((pool (shm-buffer-pool buffer))
         (mapping (shm-pool-writable-mapping pool)))
    (unless mapping
      (error 'internal-error
             :client (resource-client buffer)
             :detail "buffer points into a pool that cannot be mapped for writing"))
    (wayland.ffi:pointer+ mapping (shm-buffer-offset buffer))))

;;; ---------------------------------------------------------------------------
;;; Destruction
;;; ---------------------------------------------------------------------------

(defun release-shm-pool-mapping (pool)
  "Unmap POOL's pixels and close its file descriptor, once nothing needs them.

Idempotent: the mapping slots are cleared and the descriptor set to -1, so a
second call does nothing.  Returns POOL."
  (when (shm-pool-write-mapping pool)
    (wayland.ffi:unmap-file (shm-pool-write-mapping pool) (shm-pool-size pool))
    (setf (shm-pool-write-mapping pool) nil))
  (when (shm-pool-mapping pool)
    (wayland.ffi:unmap-file (shm-pool-mapping pool)
                            (shm-pool-mapping-length pool))
    (setf (shm-pool-mapping pool) nil
          (shm-pool-mapping-length pool) 0))
  (when (>= (shm-pool-fd pool) 0)
    (close-fd (shm-pool-fd pool))
    (setf (shm-pool-fd pool) -1))
  pool)

(defgeneric buffer-destroyed (buffer)
  (:documentation
   "BUFFER's resource is gone: whatever a renderer made of its pixels is garbage now.

A shared-memory buffer is created by this library, with a destroy function this
library owns, so this is the only moment at which a compositor can be told.  A
renderer that copied the pixels somewhere it trusts -- a GPU texture, in the
renderer that keeps one -- would otherwise hold both the copy and the driver's
page tables for a buffer that no longer exists.  The default does nothing, which
is the truth for the reference renderer: it reads the mapping and keeps no
copy.")
  (:method (buffer)
    (declare (ignore buffer))
    nil))

(defun finish-shm-buffer (buffer)
  "Finish destroying BUFFER once neither the client nor a surface needs it.

The wl_buffer resource may go while a surface still shows the pixels: a client is
allowed to destroy a released buffer, and the picture it put on screen must not
vanish with it.  So the resource's destroy is a note, and the real work -- releasing
a renderer's copy, unmapping the pool if the pool object is gone too -- happens when
RETAINED reaches zero.  Idempotent, because both the resource and the last surface
can arrive in either order.  Returns BUFFER."
  (when (and (resource-destroyed-p buffer)
             (not (shm-buffer-finished-p buffer))
             (zerop (shm-buffer-retained buffer)))
    (setf (shm-buffer-finished-p buffer) t)
    ;; While the buffer is still whole: a renderer's cache of these pixels is
    ;; released by a method on BUFFER-DESTROYED, which reads the buffer's size,
    ;; format and cache list.  The mapping outlives every buffer in its pool, so
    ;; even a method that looked at the pixels would read live ones.
    (buffer-destroyed buffer)
    (let ((pool (shm-buffer-pool buffer)))
      (setf (shm-pool-buffers pool)
            (remove buffer (shm-pool-buffers pool)))
      (when (and (resource-destroyed-p pool)
                 (null (shm-pool-buffers pool)))
        (release-shm-pool-mapping pool))))
  buffer)

(defun destroy-shm-buffer (buffer)
  "BUFFER's id is gone; finish it unless a surface still shows its pixels.

wl_shm_pool.destroy may arrive immediately after create_buffer, since the protocol
says a buffer keeps its pool alive; in practice the mapping belongs to the buffers,
and the last one out turns off the lights.  A buffer a surface is still showing is
only marked here, and FINISH-SHM-BUFFER completes it when the surface moves on."
  (log-message :debug "client ~D: buffer ~D destroyed~:[~;, still shown~]"
               (client-id (resource-client buffer)) (resource-id buffer)
               (plusp (shm-buffer-retained buffer)))
  (finish-shm-buffer buffer))

;; The three retention functions are plain functions here and methods in SURFACE.LISP,
;; beside the other buffer methods: this file loads first, so specialising the
;; generics before they exist would make every start redefine them.

(defun retain-shm-buffer (buffer)
  "A surface is showing BUFFER: keep its pixels mapped; returns BUFFER."
  (incf (shm-buffer-retained buffer))
  buffer)

(defun unretain-shm-buffer (buffer)
  "A surface stopped showing BUFFER: finish it if its id is already gone."
  (when (plusp (shm-buffer-retained buffer))
    (decf (shm-buffer-retained buffer)))
  (finish-shm-buffer buffer))

(defun shm-buffer-usable-p (buffer)
  "A destroyed buffer is still readable while a surface retains it."
  (not (shm-buffer-finished-p buffer)))

(defun destroy-shm-pool (pool)
  "Release POOL's mapping and descriptor when no buffer is left to point into it.

This runs as POOL's destroy function, after the id is unusable.  The protocol says a
buffer keeps its pool's pixels alive, and clients take that at its word: grim sends
create_pool, create_buffer and destroy_pool in one flush, long before the copy that
needs the pixels.  The writable view a screenshot writes into is made lazily from
this descriptor, so the descriptor cannot leave with the pool's id -- one buffer
still pointing into the pool needs it -- and it goes instead with the last buffer,
which is where RELEASE-SHM-POOL-MAPPING closes it."
  (log-message :debug "client ~D: pool ~D destroyed with ~D buffer~:P"
               (client-id (resource-client pool)) (resource-id pool)
               (length (shm-pool-buffers pool)))
  (when (null (shm-pool-buffers pool))
    (release-shm-pool-mapping pool)))

;;; ---------------------------------------------------------------------------
;;; Requests
;;; ---------------------------------------------------------------------------

(defmethod wl-shm.create-pool ((shm shm) fd size)
  "Map the client's file read-only and hold it for the pool's life.

FD arrives as ancillary data on the request and is the server's from here on:
every failure path closes it, because the kernel's duplicate is nobody else's to
close.  SIZE is the number of octets of the file the pool will use and must be
between 1 and *SHM-MAX-POOL-SIZE*.  Returns the new pool, whose mapping is
shared and read-only.

A SIZE out of range, or a file that cannot be mapped, disconnects the client
with wl_shm.error.invalid_fd."
  (let* ((client (resource-client shm))
         (object-id (resource-id shm))
         (size-ok (and (integerp size) (<= 1 size *shm-max-pool-size*))))
    (unless size-ok
      (close-fd fd)
      (protocol-error client object-id +wl-shm-error-invalid-fd+
                      "pool size ~S is not between 1 and ~D octets"
                      size *shm-max-pool-size*))
    (let ((mapping (handler-case (wayland.ffi:map-file fd size)
                     (wayland.ffi:io-error (condition)
                       (declare (ignore condition))
                       (close-fd fd)
                       (protocol-error client object-id +wl-shm-error-invalid-fd+
                                       "cannot map ~D octets for the pool" size)))))
      (let ((pool (allocate-resource client
                                     (resolve-interface "wl_shm_pool")
                                     :version (resource-version shm)
                                     :class 'shm-pool
                                     :destroy-function #'destroy-shm-pool)))
        (setf (shm-pool-fd pool) fd
              (shm-pool-size pool) size
              (shm-pool-mapping pool) mapping
              (shm-pool-mapping-length pool) size)
        pool))))

(defmethod wl-shm-pool.create-buffer ((pool shm-pool) offset width height stride format)
  "Validate the subrange, then create a wl_buffer that points into POOL.

OFFSET, WIDTH, HEIGHT, STRIDE and FORMAT describe the client's pixels inside the
pool: OFFSET is a multiple of 4, WIDTH and HEIGHT are positive and at most
*SHM-MAX-DIMENSION*, STRIDE is at least WIDTH times the format's bytes per pixel
and a multiple of 4, and OFFSET plus the last row must end inside the pool.
FORMAT must be one this server advertised on wl_shm.

Returns the new buffer, which keeps POOL alive even after wl_shm_pool.destroy.
Every check rejects the request with a wl_shm_pool error code and disconnects
the client: each one would otherwise become a read of the server's address space
or a crash, so they all run before a pointer exists."
  (let ((client (resource-client pool))
        (object-id (resource-id pool)))
    (flet ((reject (code control &rest arguments)
             (apply #'protocol-error client object-id code control arguments)))
      (unless (shm-format-supported-p format)
        (reject +wl-shm-pool-error-invalid-format+
                "buffer format ~S is not one we advertised (~{~D~^, ~})"
                format *shm-formats*))
      (unless (and (integerp width) (integerp height)
                   (plusp width) (plusp height)
                   (<= width *shm-max-dimension*)
                   (<= height *shm-max-dimension*))
        (reject +wl-shm-pool-error-invalid-stride+
                "buffer dimensions ~Sx~S are not in 1..~D"
                width height *shm-max-dimension*))
      (unless (and (integerp stride)
                   (>= stride (* width (shm-format-bytes-per-pixel format)))
                   (zerop (mod stride 4)))
        (reject +wl-shm-pool-error-invalid-stride+
                "stride ~S is too small for width ~D or not a multiple of 4"
                stride width))
      (unless (and (integerp offset) (not (minusp offset)) (zerop (mod offset 4)))
        (reject +wl-shm-pool-error-invalid-stride+
                "offset ~S is negative or not a multiple of 4" offset))
      (let ((needed (+ offset (* stride (1- height)) (* width 4))))
        (unless (<= needed (shm-pool-size pool))
          (reject +wl-shm-pool-error-invalid-stride+
                  "buffer needs ~D octets from offset ~D, but the pool is ~D"
                  needed offset (shm-pool-size pool)))))
    (let ((buffer (allocate-resource client
                                     (resolve-interface "wl_buffer")
                                     :version 1
                                     :class 'shm-buffer
                                     :destroy-function #'destroy-shm-buffer)))
      (setf (shm-buffer-pool buffer) pool
            (shm-buffer-offset buffer) offset
            (shm-buffer-width buffer) width
            (shm-buffer-height buffer) height
            (shm-buffer-stride buffer) stride
            (shm-buffer-format buffer) format)
      (log-message :debug "client ~D: buffer ~D in pool ~D, ~Dx~D"
                   (client-id client) (resource-id buffer) (resource-id pool)
                   width height)
      (push buffer (shm-pool-buffers pool))
      buffer)))

(defmethod wl-shm-pool.resize ((pool shm-pool) size)
  "Grow the pool's mapping to SIZE octets.

Three rules come from the protocol: a pool can only grow, the new size must be
mappable, and the client must have grown the file first.  The file check matters
because mmap succeeds past the end of a file and the mistake surfaces later as
SIGBUS in the renderer; an lseek here turns that into a protocol error at the
request that caused it.  The new mapping is in place before the old one is
dropped, so a failure leaves the pool exactly as it was.  Buffers keep their
offsets and are resolved against the new mapping by SHM-BUFFER-POINTER.

SIZE must be between 1 and *SHM-MAX-POOL-SIZE* octets and larger than the
current size; anything else rejects the request with wl_shm.error.invalid_fd and
disconnects the client.  Returns POOL."
  (let ((client (resource-client pool)))
    (flet ((reject (control &rest arguments)
             (apply #'protocol-error client (resource-id pool)
                    +wl-shm-error-invalid-fd+ control arguments)))
      (unless (and (integerp size) (plusp size) (<= size *shm-max-pool-size*))
        (reject "resize to ~S octets is not between 1 and ~D"
                size *shm-max-pool-size*))
      (unless (> size (shm-pool-size pool))
        (reject "resize from ~D to ~D octets: a pool can only grow"
                (shm-pool-size pool) size))
      (let ((file-size (wayland.ffi:file-size (shm-pool-fd pool))))
        (when (< file-size size)
          (reject "the pool's file is ~D octets, but ~D were requested"
                  file-size size))))
    (let ((mapping (wayland.ffi:map-file (shm-pool-fd pool) size))
          (old (shm-pool-mapping pool))
          (old-length (shm-pool-mapping-length pool)))
      ;; The writable mapping, if one exists, is the old length; the next capture
      ;; that writes into this pool maps the grown file instead.
      (when (shm-pool-write-mapping pool)
        (wayland.ffi:unmap-file (shm-pool-write-mapping pool) (shm-pool-size pool))
        (setf (shm-pool-write-mapping pool) nil))
      (wayland.ffi:unmap-file old old-length)
      (setf (shm-pool-mapping pool) mapping
            (shm-pool-mapping-length pool) size
            (shm-pool-size pool) size))
    (log-message :debug "client ~D: pool ~D grown to ~D octets"
                 (client-id client) (resource-id pool) size)
    pool))

(defmethod wl-shm-pool.destroy ((pool shm-pool))
  (destroy-resource pool))

(defmethod wl-buffer.destroy ((buffer shm-buffer))
  (destroy-resource buffer))
