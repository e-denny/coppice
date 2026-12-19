;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; zwp_linux_dmabuf_v1 on the server: a client's pixels without a copy.
;;;;
;;;; This is the protocol half of the dma-buf path.  The renderer half is
;;;; CF.RENDER.GLES2's import: an EGLImage over the client's plane, made once and
;;;; sampled every frame.  One rule holds the two halves together: a global is a
;;;; promise.  zwp_linux_dmabuf_v1 is advertised only when the renderer can import,
;;;; and the format and modifier list a client hears is the driver's own answer --
;;;; eglQueryDmaBufFormatsEXT and eglQueryDmaBufModifiersEXT -- so what this file
;;;; says and what the renderer can do cannot drift apart.
;;;;
;;;; The file carries three pieces of state.  The global holds the renderer and the
;;;; format lists, computed once when the global is registered because they are a
;;;; property of the device, not of a frame.  A feedback object carries one format
;;;; table, the sampling device and the preference tranches to a client of version 4
;;;; or later; a client below that hears the deprecated format and modifier events
;;;; instead.  A params object collects one buffer's planes, checks them, and hands
;;;; them to the renderer to import.  Only single-plane, 32-bit RGB formats are
;;;; offered, because a YUV or multi-plane buffer needs a conversion shader.
;;;;
;;;; The version is chosen per session, not per interface: feedback has to name a
;;;; device (`main_device', and a target device per tranche), so a session that cannot
;;;; name one -- a surfaceless renderer with no card behind it -- advertises version 3,
;;;; which promises nothing it does not have.  A session with a card names the render
;;;; node's dev_t for sampling and the card's for the scanout tranche.
;;;;
;;;; Every error code the XML names is a check in VALIDATE-PARAMETERS or
;;;; ZWP-LINUX-BUFFER-PARAMS-V1.ADD, because each one is a condition a client --
;;;; accidental or hostile -- could otherwise turn into a read of memory it does not
;;;; own: already_used, plane_idx, plane_set, incomplete, invalid_format,
;;;; invalid_dimensions, out_of_bounds, and invalid_wl_buffer as create_immed's
;;;; failure answer.

(in-package #:cf.dmabuf)

;;; ---------------------------------------------------------------------------
;;; What this stack can draw
;;; ---------------------------------------------------------------------------

(defparameter +dmabuf-version+ 5
  "The zwp_linux_dmabuf_v1 version advertised when the session can name a device.

Version 4 adds feedback objects with an fd-bearing format table, and version 5 requires
every plane of a buffer to name the same modifier, which VALIDATE-PARAMETERS checks.
Version 6 removes `main_device' and adds the sampling tranche flag and
`set_sampling_device'; this compositor has exactly one device to sample on, so a client
has nothing to choose and there is nothing to promise.")

(defparameter +dmabuf-legacy-version+ 3
  "The version advertised when no device can be named.

Version 3 is the `format' and `modifier' events and nothing after them: feedback needs a
dev_t, and a surfaceless session has no device to put in `main_device'.  A client that
binds 3 never asks for feedback, so no version of this protocol is advertised that the
session cannot keep -- the `a global is a promise' rule, applied to the device.")

(defparameter +dmabuf-format-table-entry-size+ 16
  "A format_table record: u32 fourcc, four unused octets, u64 modifier.

The four padding octets are what put the modifier at offset 8 of the record.")

(defparameter +dmabuf-dev-t-size+ 8
  "sizeof(dev_t) on Linux/glibc: the length of the array a `device' argument carries.")

(defparameter +dmabuf-tranche-flag-scanout+ 1
  "ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS_SCANOUT: a buffer in this tranche may be
scanned straight to a plane.")

(defparameter +dmabuf-max-dimension+ 16384
  "Largest buffer side: 16384 pixels, the same limit wl_shm uses.")

(defparameter +dmabuf-max-planes+ 4
  "How many plane indices the protocol numbers: 0 through 3.

No supported format has more than one plane, but a client may send any index up to 3
before it says which format it means.  PLANE_IDX is the answer to anything larger, so an
out-of-range index is a protocol error rather than a crash on an array reference.")

(defparameter +drm-format-mod-invalid+ #x00FFFFFFFFFFFFFF
  "DRM_FORMAT_MOD_INVALID: the client's way of saying that the layout is implicit.")

(defparameter *format-table*
  ;; (FOURCC NAME . OPAQUE-P), for the single-plane 32-bit formats a texture program
  ;; can sample.  EGL derives the texture's RGBA components from the fourcc, so all
  ;; eight formats share one shader; OPAQUE-P only says whether the fourth byte means
  ;; anything, which decides blending.
  (list (cons #x34325241 (cons "AR24" nil))    ; DRM_FORMAT_ARGB8888
        (cons #x34325258 (cons "XR24" t))      ; DRM_FORMAT_XRGB8888
        (cons #x34324241 (cons "AB24" nil))    ; DRM_FORMAT_ABGR8888
        (cons #x34324258 (cons "XB24" t))      ; DRM_FORMAT_XBGR8888
        (cons #x34324152 (cons "RA24" nil))    ; DRM_FORMAT_RGBA8888
        (cons #x34325852 (cons "RX24" t))      ; DRM_FORMAT_RGBX8888
        (cons #x34324742 (cons "BG24" nil))    ; DRM_FORMAT_BGRA8888
        (cons #x34325842 (cons "BX24" t)))     ; DRM_FORMAT_BGRX8888
  "Every format this module will advertise, if the driver can import it.

The list is a filter, not the advertisement: the advertisement is the intersection of
this list and the driver's own, because the format codes alone say what this stack can
draw and the driver alone says what it can import.  Each entry is (FOURCC NAME
. OPAQUE-P).")

(defun format-entry (fourcc)
  (assoc fourcc *format-table*))

(defun format-name (fourcc)
  "Return the printed name of the DRM format code FOURCC.

For a code in *FORMAT-TABLE* that is the four characters the code is spelled with, such
as AR24; any other code is printed as hexadecimal."
  (let ((entry (format-entry fourcc)))
    (if entry
        (cadr entry)
        (format nil "#x~8,'0X" fourcc))))

(defun format-opaque-p (fourcc)
  (let ((entry (format-entry fourcc)))
    (and entry (cddr entry) t)))

(defun supported-formats (renderer)
  "Return the (FOURCC . MODIFIERS) pairs to advertise: the driver's list, filtered.

RENDERER supplies the driver's list through RENDERER-DMABUF-FORMATS.  A format that
*FORMAT-TABLE* does not know is dropped, because this stack cannot draw it.  A pair whose
MODIFIERS list is empty is still a format the driver can import; it is offered with
DRM_FORMAT_MOD_INVALID, the implicit layout, rather than dropped -- the difference
between `never heard of it' and `can import it, whatever the tiling'.  Returns the pairs
in the driver's order, and every modifier list in the answer is non-empty."
  (let ((answer '()))
    (dolist (entry (render:renderer-dmabuf-formats renderer) (nreverse answer))
      (let ((fourcc (car entry))
            (modifiers (cdr entry)))
        (when (format-entry fourcc)
          (push (cons fourcc (or modifiers (list +drm-format-mod-invalid+)))
                answer))))))

;;; ---------------------------------------------------------------------------
;;; The global
;;; ---------------------------------------------------------------------------

(defclass dmabuf (srv:resource)
  ((renderer :initform nil :accessor dmabuf-renderer)
   (formats :initform nil :accessor dmabuf-formats)
   (scanout-formats :initform nil :accessor dmabuf-scanout-formats)
   (table :initform nil :accessor dmabuf-table)
   (table-octets :initform nil :accessor dmabuf-table-octets)
   (tranches :initform nil :accessor dmabuf-tranches)
   (main-device :initform nil :accessor dmabuf-main-device)
   (scanout-device :initform nil :accessor dmabuf-scanout-device))
  (:documentation
   "zwp_linux_dmabuf_v1: the global, its renderer and the lists it advertises.

The lists are computed once, when the global is registered, for the same reason the
renderer's capability list is: they are a property of the device and the driver, not of
a frame.

RENDERER is the renderer whose import the global promises.  FORMATS is every
(FOURCC . MODIFIERS) pair a client may hand back -- the union of the scanout tranche's
list and the renderer's wider one -- because `invalid_format' means `not advertised
anywhere', not `not preferred'.  SCANOUT-FORMATS is the narrower list the primary plane
will scan, and it is the one a version 3 client hears in the deprecated events, because
a client picks from what it is told.  It falls back to FORMATS when the plane honours
none of it, and TRANCHES then carries no scanout flag.

TABLE is the ordered (FOURCC . MODIFIER) pair list a feedback object's format_table
carries, TABLE-OCTETS the same in the table's own 16-octet records, and TRANCHES the
ordered preference groups of (:DEVICE :FLAGS :INDICES).  The indices point into TABLE,
which is why the two are computed together.  MAIN-DEVICE is the dev_t of the sampling
device and SCANOUT-DEVICE the dev_t of the card whose plane scans; both are NIL in a
session that can name no device."))

(defclass feedback (srv:resource)
  ((owner :initform nil :accessor feedback-owner)
   (surface :initform nil :accessor feedback-surface)
   (sent :initform 0 :accessor feedback-sent))
  (:documentation
   "zwp_linux_dmabuf_feedback_v1: the parameters a client allocates by.

OWNER is the global the object answers from, SURFACE the wl_surface it was requested for
(or NIL for the default feedback), and SENT the number of answers sent, which is one for
the life of the object.

The surface is recorded, never used: the protocol makes a feedback object for a surface
inert when the surface dies, and an object that reads nothing cannot outlive something it
reads.  One table serves every surface in this stack, because there is one plane per
output and one device behind it."))

(defclass buffer-params (srv:resource)
  ((owner :initform nil :accessor buffer-params-owner)
   ;; (PLANE-INDEX . DMABUF-PLANE), in arrival order.  A list, not a vector,
   ;; because the interesting question is whether an index is already set, and a
   ;; list of at most four answers it without a bounds check.
   (planes :initform nil :accessor buffer-params-planes)
   (used-p :initform nil :accessor buffer-params-used-p))
  (:documentation
   "zwp_linux_buffer_params_v1: the planes of one wl_buffer, used at most once.

OWNER is the global the params were created from.  PLANES is an association list of
(PLANE-INDEX . DMABUF-PLANE) in the order the planes arrived.  USED-P is set by the first
create or create_immed, whatever its outcome: the protocol says a params object can
create one buffer in its lifetime, and `destroy' is the only request legal afterwards."))

(defparameter +drm-format-mod-vendor-amd+ #x02
  "The value of the vendor byte AMD's modifiers carry in bits 63:56 (drm_fourcc.h).")

(defun dmabuf-modifier-planes (modifier)
  "Return how many planes the layout MODIFIER describes, as far as this project can tell.

DRM_FORMAT_MOD_LINEAR and DRM_FORMAT_MOD_INVALID describe one plane.  An AMD modifier
says so itself, in its own bits: DCC needs a second, displayable surface and DCC_RETILE a
third, pipe-aligned one (drm_fourcc.h's AMD_FMT_MOD block, measured on card1's Vulkan
client -- its DCC-RETILED XRGB8888 buffer is three planes, and AddFB2 refused it while
this path named only the first).

A modifier from any other vendor is taken to describe one plane.  That is the answer that
changes nothing: a card that disagrees refuses the framebuffer, and the frame composites
with the card's own words in the log."
  (if (/= +drm-format-mod-vendor-amd+ (ldb (byte 8 56) modifier))
      1
      (cond ((logbitp 14 modifier) 3)   ; DCC_RETILE: main, displayable DCC, pipe-aligned
            ((logbitp 13 modifier) 2)   ; DCC: main and its metadata surface
            (t 1))))

(defun scannable-formats (importable scanout)
  "Return the (FOURCC . MODIFIERS) pairs the primary plane will scan, and whether the
plane honoured the renderer's list.

IMPORTABLE is SUPPORTED-FORMATS's answer: the renderer's list, filtered.  SCANOUT is the
screen's primary plane in the same shape, or NIL when nothing described a plane -- the
nested and headless backends, where no buffer is ever scanned and the renderer's list is
the only true one.

With a plane, the answer is the intersection, format by format and modifier by modifier,
and the second value is true.  An empty intersection falls back to IMPORTABLE with a NIL
second value: a client told nothing is a client that cannot draw, and the NIL is what
keeps the scanout flag off a tranche that cannot keep its promise.

With a plane, the answer is also filtered to the layouts this scanout can name: the
framebuffer path fills one plane (DRM-ADD-FRAMEBUFFER2), so a modifier whose layout needs
more than one is not offered until that path can carry them (DMABUF-MODIFIER-PLANES).  A
client chooses from what it is told: measured on card1, the Vulkan client picked an AMD
DCC modifier this compositor had offered it -- importable, listed by the plane, and three
planes deep -- and AddFB2 refused it with EINVAL.

Returns two values: the pairs, and true when SCANOUT was consulted and the whole answer
came from it."
  (if (null scanout)
      (values importable nil)
      (let ((answer (loop for (fourcc . modifiers) in importable
                          for scannable = (cdr (assoc fourcc scanout))
                          ;; MOD_INVALID is the renderer saying `this format, whatever
                          ;; the tiling' (SUPPORTED-FORMATS), so the plane's own
                          ;; modifiers are the ones to name.  A client never picks
                          ;; MOD_INVALID, and dropping the format instead would take
                          ;; away something both sides can handle.
                          for candidates = (and scannable
                                                (if (equal modifiers
                                                           (list +drm-format-mod-invalid+))
                                                    scannable
                                                    ;; Keep the driver's order: a
                                                    ;; client's list and a test's
                                                    ;; expectation both read better
                                                    ;; when the same driver answers
                                                    ;; the same way twice, and
                                                    ;; INTERSECTION makes no promise.
                                                    (remove-if-not
                                                     (lambda (modifier)
                                                       (member modifier scannable :test #'=))
                                                     modifiers)))
                          for keep = (remove-if-not
                                      (lambda (modifier)
                                        (= 1 (dmabuf-modifier-planes modifier)))
                                      candidates)
                          when keep collect (cons fourcc keep))))
        (if answer
            (values answer t)
            (progn
              (srv:log-message
               :info
               "cf: no layout this renderer imports is scannable; offering the importable ~
list, so direct scanout will decline (D118)")
              (values importable nil))))))

;;; ---------------------------------------------------------------------------
;;; The format table and the tranches
;;; ---------------------------------------------------------------------------

(defun format-pairs (formats)
  "Return every (FOURCC . MODIFIER) pair in FORMATS, in order, one modifier at a time.

FORMATS is a list of (FOURCC . MODIFIERS), as SUPPORTED-FORMATS returns it.  The
protocol's unit is the pair, not the format: a tranche lists pairs by index and a client
chooses a pair.  Flattening here is what lets the table carry the same order the tranches
index into."
  (loop for (fourcc . modifiers) in formats
        append (loop for modifier in modifiers collect (cons fourcc modifier))))

(defun pairs->formats (pairs)
  "Return PAIRS in the (FOURCC . MODIFIERS) shape SUPPORTED-FORMATS answers with.

PAIRS is a list of (FOURCC . MODIFIER).  First appearance wins, and each format's
modifiers keep the order in which they appear, so a table built with the scanout's pairs
first gives a client's error message the preferred layouts first."
  (let ((answer '()))
    (dolist (pair pairs (nreverse answer))
      (let ((entry (assoc (car pair) answer)))
        (if entry
            (unless (member (cdr pair) (cdr entry))
              (setf (cdr entry) (append (cdr entry) (list (cdr pair)))))
            (push (cons (car pair) (list (cdr pair))) answer))))))

(defun format-table-octets (pairs)
  "Return the format_table octets for PAIRS.

PAIRS is a list of (FOURCC . MODIFIER), as FORMAT-PAIRS returns it.  The answer is an
(unsigned-byte 8) vector of 16-octet records -- u32 fourcc, four padding octets, u64
modifier -- in PAIRS' order, because a tranche selects a record by its position."
  (let ((octets (make-array (* (length pairs) +dmabuf-format-table-entry-size+)
                            :element-type '(unsigned-byte 8))))
    (loop for pair in pairs
          for index from 0
          for offset = (* index +dmabuf-format-table-entry-size+)
          do (wire:store-u32-at octets offset (car pair))
             (wire:store-u64-at octets (+ offset 8) (cdr pair)))
    octets))

(defun dev-t-octets (device)
  "Return DEVICE as a `device' argument: sizeof(dev_t) octets of the native value.

DEVICE is a dev_t, as WAYLAND.FFI:DEVICE-NUMBER returns it.  libwayland calls the client
back with (size_t size, void *data) and the client copies sizeof(dev_t) bytes, so the
array has to be exactly that long and hold exactly that value.  The bytes are the native,
little-endian spelling of the number."
  (let ((octets (make-array +dmabuf-dev-t-size+ :element-type '(unsigned-byte 8))))
    (wire:store-u64-at octets 0 device)
    octets))

(defun u16-octets (numbers)
  "Return NUMBERS as a tranche_formats array: 16-bit indices in native byte order."
  (let ((octets (make-array (* 2 (length numbers)) :element-type '(unsigned-byte 8))))
    (loop for number in numbers
          for offset from 0 by 2
          do (setf (aref octets offset) (ldb (byte 8 0) number)
                   (aref octets (1+ offset)) (ldb (byte 8 8) number)))
    octets))

(defun dmabuf-advertisement (importable scanout scanout-device main-device)
  "Return what a session can honestly offer: the formats, the table and its tranches.

IMPORTABLE is SUPPORTED-FORMATS's answer and SCANOUT the primary plane's list, or NIL
when no plane was described.  SCANOUT-DEVICE is that plane's dev_t and MAIN-DEVICE the
sampling device's; either may be NIL.

Returns six values: FORMATS, the (FOURCC . MODIFIERS) pairs a client may hand back;
SCANOUT-FORMATS, the narrower list the plane will scan; TABLE, the ordered
(FOURCC . MODIFIER) pairs; TABLE-OCTETS, the same as format_table records; TRANCHES, the
ordered preference groups of (:DEVICE :FLAGS :INDICES); and the dev_t chosen for
`main_device'.

The first tranche is the one a client should prefer, and it is the plain promise of
direct scanout: the plane's device, the scanout flag, and the pairs this plane will scan.
A second, unflagged tranche names the sampling device and the renderer's wider list, so a
client whose window is composited is not limited to the layouts a fullscreen frame needs;
carrying no scanout flag, it promises only importability.  With one device, or nothing to
add, there is one tranche.

TRANCHES is empty when no device can be named, and ADD-DMABUF-GLOBAL then advertises
version 3: `main_device' is not optional before v6, and this protocol has no room for a
made-up dev_t."
  (multiple-value-bind (scannable honoured-p) (scannable-formats importable scanout)
    (let* ((scannable-pairs (format-pairs scannable))
           (importable-pairs (format-pairs importable))
           (extra-pairs (remove-if (lambda (pair)
                                     (member pair scannable-pairs :test #'equal))
                                   importable-pairs))
           (table (append scannable-pairs extra-pairs))
           (scannable-indices (loop for pair in table
                                    for index from 0
                                    when (member pair scannable-pairs :test #'equal)
                                      collect index))
           (extra-indices (loop for pair in table
                                for index from 0
                                unless (member pair scannable-pairs :test #'equal)
                                  collect index))
           (device (or main-device scanout-device))
           (tranches
             (cond
               ((null device) '())
               ((and honoured-p scanout scanout-device)
                (append
                 (list (list :device scanout-device
                             :flags +dmabuf-tranche-flag-scanout+
                             :indices scannable-indices))
                 (when (consp extra-indices)
                   (list (list :device device :flags 0 :indices extra-indices)))))
               (t
                (list (list :device device :flags 0
                            :indices (loop for index below (length table) collect index)))))))
      (values (pairs->formats table) scannable table
              (format-table-octets table) tranches device))))

(defun add-dmabuf-global (display renderer &key scanout-formats main-device scanout-device)
  "Offer zwp_linux_dmabuf_v1 on DISPLAY when RENDERER can import a dma-buf.

DISPLAY is the server display that carries the global.  SCANOUT-FORMATS is the primary
plane's (FOURCC . MODIFIERS) table, when there is one.  SCANOUT-DEVICE is that screen's
dev_t and MAIN-DEVICE the sampling device's (the render node), both from
WAYLAND.FFI:DEVICE-NUMBER.  With no device at all the global is advertised at version 3:
feedback has to name one, and a session that cannot is a session whose clients hear the
deprecated events instead of a lie.

Returns the global, or NIL when the renderer cannot import.  A global is a promise, and
that is why a pixman session has no such global to bind."
  (when (render:renderer-dmabuf-p renderer)
    (multiple-value-bind (formats scannable table octets tranches device)
        (dmabuf-advertisement (supported-formats renderer) scanout-formats
                              scanout-device main-device)
      (when formats
        (srv:add-global display
                        :interface "zwp_linux_dmabuf_v1"
                        :version (if tranches +dmabuf-version+ +dmabuf-legacy-version+)
                        :resource-class 'dmabuf
                        :bind (lambda (resource)
                                (setf (dmabuf-renderer resource) renderer
                                      (dmabuf-formats resource) formats
                                      (dmabuf-scanout-formats resource) scannable
                                      (dmabuf-table resource) table
                                      (dmabuf-table-octets resource) octets
                                      (dmabuf-tranches resource) tranches
                                      (dmabuf-main-device resource) device
                                      (dmabuf-scanout-device resource) scanout-device)
                                ;; Version 4 deprecated the two events this client
                                ;; would otherwise be sent; a client that can ask for
                                ;; feedback is not told anything twice.
                                (when (< (srv:resource-version resource) 4)
                                  (send-dmabuf-formats resource))
                                resource))))))

(defun send-dmabuf-formats (dmabuf)
  "Send DMABUF's client the format and modifier events a version 3 client gets on bind.

One `format' event per format, then one `modifier' event per (format, modifier) pair,
all from DMABUF's scanout list.  At version 3 these events are the only thing a client
hears, and the promise they make is that the plane will scan this.  Returns DMABUF."
  (dolist (entry (or (dmabuf-scanout-formats dmabuf) (dmabuf-formats dmabuf)))
    (let ((fourcc (car entry)))
      (zwp-linux-dmabuf-v1.format dmabuf fourcc)
      (dolist (modifier (cdr entry))
        (zwp-linux-dmabuf-v1.modifier dmabuf fourcc
                                      (ldb (byte 32 32) modifier)
                                      (ldb (byte 32 0) modifier)))))
  dmabuf)

;;; ---------------------------------------------------------------------------
;;; Feedback objects
;;; ---------------------------------------------------------------------------

(defun table-memfd (octets)
  "Return OCTETS in a fresh memfd, ready to be mapped read-only by a client.

One descriptor per feedback object, from one shared answer: the table cannot change for
the life of the global, because the device and the plane's formats are read when the
global is made, and the client's copy is its own after SCM_RIGHTS.  FLUSH-CLIENT closes
ours once it has travelled.  Returns the memfd."
  (let ((fd (wayland.ffi:memfd-create "cl-wayland-dmabuf-formats")))
    (wayland.ffi:set-file-size fd (length octets))
    (let ((mapping (wayland.ffi:map-file
                    fd (length octets)
                    :protection (logior wayland.ffi:+prot-read+ wayland.ffi:+prot-write+))))
      (unwind-protect
           (wayland.ffi:write-mapped-octets mapping 0 octets)
        (wayland.ffi:unmap-file mapping (length octets))))
    fd))

(defun send-feedback (feedback)
  "Send FEEDBACK the whole parameter set, once: table, main device, tranches, done.

The order is the XML's: format_table before any tranche, because a tranche indexes it;
main_device before the tranches, because each names a device; and `done' after
everything, so a client can apply the set atomically.  One table serves every surface and
every client, because there is one plane and one device per output, and the surface is
recorded rather than consulted -- which is also why a feedback object cannot outlive what
it would read.  Returns FEEDBACK."
  (let ((dmabuf (feedback-owner feedback)))
    (let ((fd (table-memfd (dmabuf-table-octets dmabuf))))
      (zwp-linux-dmabuf-feedback-v1.format-table
       feedback fd (length (dmabuf-table-octets dmabuf))))
    (zwp-linux-dmabuf-feedback-v1.main-device
     feedback (dev-t-octets (dmabuf-main-device dmabuf)))
    (dolist (tranche (dmabuf-tranches dmabuf))
      (zwp-linux-dmabuf-feedback-v1.tranche-target-device
       feedback (dev-t-octets (getf tranche :device)))
      (zwp-linux-dmabuf-feedback-v1.tranche-flags feedback (getf tranche :flags))
      (zwp-linux-dmabuf-feedback-v1.tranche-formats
       feedback (u16-octets (getf tranche :indices)))
      (zwp-linux-dmabuf-feedback-v1.tranche-done feedback))
    (zwp-linux-dmabuf-feedback-v1.done feedback)
    (incf (feedback-sent feedback))
    feedback))

;;; ---------------------------------------------------------------------------
;;; Events
;;; ---------------------------------------------------------------------------

(defmethod zwp-linux-dmabuf-v1.format ((dmabuf dmabuf) format)
  (srv:send-event dmabuf +zwp-linux-dmabuf-v1-format+ format))

(defmethod zwp-linux-dmabuf-v1.modifier ((dmabuf dmabuf) format modifier-hi modifier-lo)
  (srv:send-event dmabuf +zwp-linux-dmabuf-v1-modifier+
                  format modifier-hi modifier-lo))

(defmethod zwp-linux-buffer-params-v1.created ((params buffer-params) buffer)
  (srv:send-event params +zwp-linux-buffer-params-v1-created+ buffer))

(defmethod zwp-linux-buffer-params-v1.failed ((params buffer-params))
  (srv:send-event params +zwp-linux-buffer-params-v1-failed+))

;;; ---------------------------------------------------------------------------
;;; Feedback events
;;; ---------------------------------------------------------------------------

(defmethod zwp-linux-dmabuf-feedback-v1.format-table ((feedback feedback) fd size)
  (srv:send-event feedback +zwp-linux-dmabuf-feedback-v1-format-table+ fd size))

(defmethod zwp-linux-dmabuf-feedback-v1.main-device ((feedback feedback) device)
  (srv:send-event feedback +zwp-linux-dmabuf-feedback-v1-main-device+ device))

(defmethod zwp-linux-dmabuf-feedback-v1.tranche-target-device ((feedback feedback) device)
  (srv:send-event feedback +zwp-linux-dmabuf-feedback-v1-tranche-target-device+ device))

(defmethod zwp-linux-dmabuf-feedback-v1.tranche-flags ((feedback feedback) flags)
  (srv:send-event feedback +zwp-linux-dmabuf-feedback-v1-tranche-flags+ flags))

(defmethod zwp-linux-dmabuf-feedback-v1.tranche-formats ((feedback feedback) indices)
  (srv:send-event feedback +zwp-linux-dmabuf-feedback-v1-tranche-formats+ indices))

(defmethod zwp-linux-dmabuf-feedback-v1.tranche-done ((feedback feedback))
  (srv:send-event feedback +zwp-linux-dmabuf-feedback-v1-tranche-done+))

(defmethod zwp-linux-dmabuf-feedback-v1.done ((feedback feedback))
  (srv:send-event feedback +zwp-linux-dmabuf-feedback-v1-done+))

;;; ---------------------------------------------------------------------------
;;; Requests
;;; ---------------------------------------------------------------------------

(defmethod zwp-linux-dmabuf-v1.destroy ((dmabuf dmabuf))
  (srv:destroy-resource dmabuf))

(defmethod zwp-linux-dmabuf-v1.create-params ((dmabuf dmabuf))
  (let ((params (srv:allocate-resource
                 (srv:resource-client dmabuf)
                 (wayland.protocol:resolve-interface "zwp_linux_buffer_params_v1")
                 :version (srv:resource-version dmabuf)
                 :class 'buffer-params
                 :destroy-function #'destroy-buffer-params)))
    (setf (buffer-params-owner params) dmabuf)
    params))

(defun make-feedback (dmabuf surface)
  "Return a feedback object for DMABUF, bound to SURFACE or to no surface, already answered.

The object is created at the factory's version, because the parameters it carries are the
events of the version the client bound; the XML gives it no version of its own.  SURFACE
may be NIL, which gives the default feedback.  The first answer is sent here rather than
from a dispatch callback: the protocol says a client is told the parameters once when the
object is created, so the answer costs no roundtrip.  Returns the feedback object."
  (let ((feedback (srv:allocate-resource
                   (srv:resource-client dmabuf)
                   (wayland.protocol:resolve-interface "zwp_linux_dmabuf_feedback_v1")
                   :version (srv:resource-version dmabuf)
                   :class 'feedback)))
    (setf (feedback-owner feedback) dmabuf
          (feedback-surface feedback) surface)
    (send-feedback feedback)))

(defmethod zwp-linux-dmabuf-v1.get-default-feedback ((dmabuf dmabuf))
  (make-feedback dmabuf nil))

(defmethod zwp-linux-dmabuf-v1.get-surface-feedback ((dmabuf dmabuf) surface)
  "Send SURFACE its feedback object.  One table serves every surface this session has.

The surface is not consulted -- the object records it and nothing more -- because every
surface in this stack has the same plane behind it.  A multi-output session is where that
stops being true, and the protocol's per-surface request is the shape that will carry it.
Returns the new feedback object."
  (make-feedback dmabuf surface))

(defmethod zwp-linux-dmabuf-feedback-v1.destroy ((feedback feedback))
  (srv:destroy-resource feedback))

;;; ---------------------------------------------------------------------------
;;; Descriptors
;;; ---------------------------------------------------------------------------

(defun close-plane-fds (planes)
  "Close every descriptor in PLANES that is still open, and mark it closed.

PLANES is a list of render:dmabuf-plane.  The descriptor arrives with the `add' request
and belongs to this compositor from then on, so every failure path has to close it: the
kernel's copy is nobody else's to close.

The success path does not call this.  An imported buffer keeps its descriptors for its
whole life, because the memory has two consumers -- the renderer, and the plane that may
scan it straight to the screen -- and DRM-IMPORT-DMABUF names it with the original
descriptor (DESTROY-DMABUF-BUFFER closes it).  EGL needs no descriptor after the import;
the scanout does, and closing it here turns a covering dma-buf client into
`drmPrimeFDToHandle: Bad file descriptor' and a dead compositor.  Returns NIL."
  (dolist (plane planes)
    (when (and plane (>= (render:dmabuf-plane-fd plane) 0))
      (wayland.ffi:close-fd (render:dmabuf-plane-fd plane))
      (setf (render:dmabuf-plane-fd plane) -1)))
  nil)

(defun destroy-buffer-params (params)
  "Close the planes of a params object that is going away.

Nothing imported those planes, so their descriptors are still ours to close."
  (close-plane-fds (mapcar #'cdr (buffer-params-planes params)))
  (setf (buffer-params-planes params) nil))

(defun finish-dmabuf-buffer (buffer)
  "Finish destroying BUFFER once neither the client nor a surface needs it.

The wl_buffer resource may go while a surface still shows the pixels: a client is
allowed to destroy a dma-buf buffer after attaching it, and the picture must stay on
screen -- Xwayland destroys each window buffer once it has committed it.  So the
resource's destroy is only a note, and the real work -- releasing the renderer's
imports and closing the plane descriptors -- happens when RETAINED reaches zero.
Idempotent, because the resource and the last surface can arrive in either order.
Returns BUFFER."
  (when (and (srv:resource-destroyed-p buffer)
             (not (render:dmabuf-buffer-finished-p buffer))
             (zerop (render:dmabuf-buffer-retained buffer)))
    (setf (render:dmabuf-buffer-finished-p buffer) t)
    ;; The imports go first: a cached EGL image over memory whose descriptor is gone
    ;; is a dangling reference, not a leak.
    (render:release-buffer-caches buffer)
    (close-plane-fds (render:dmabuf-buffer-planes buffer))
    (setf (render:dmabuf-buffer-planes buffer) nil))
  buffer)

(defun destroy-dmabuf-buffer (buffer)
  "BUFFER's id is gone; finish it unless a surface still shows its pixels."
  (let ((client (srv:resource-client buffer)))
    (when client
      (srv:log-message :debug "client ~D: dma-buf buffer ~D destroyed~:[~;, still shown~]"
                       (srv:client-id client) (srv:resource-id buffer)
                       (plusp (render:dmabuf-buffer-retained buffer)))))
  (finish-dmabuf-buffer buffer))

(defun retain-dmabuf-buffer (buffer)
  "A surface is showing BUFFER: keep its planes and imports alive; returns BUFFER."
  (incf (render:dmabuf-buffer-retained buffer))
  buffer)

(defun unretain-dmabuf-buffer (buffer)
  "A surface stopped showing BUFFER: finish it if its id is already gone."
  (when (plusp (render:dmabuf-buffer-retained buffer))
    (decf (render:dmabuf-buffer-retained buffer)))
  (finish-dmabuf-buffer buffer))

(defun dmabuf-buffer-usable-p (buffer)
  "A destroyed buffer is still readable while a surface retains it."
  (and (not (render:dmabuf-buffer-finished-p buffer))
       (not (render:dmabuf-buffer-failed-p buffer))))

(defmethod srv:retain-buffer ((buffer render:dmabuf-buffer))
  (retain-dmabuf-buffer buffer))

(defmethod srv:unretain-buffer ((buffer render:dmabuf-buffer))
  (unretain-dmabuf-buffer buffer))

(defmethod srv:buffer-usable-p ((buffer render:dmabuf-buffer))
  (dmabuf-buffer-usable-p buffer))

(defmethod wl-buffer.destroy ((buffer render:dmabuf-buffer))
  (srv:destroy-resource buffer))

(defmethod wl-buffer.release ((buffer render:dmabuf-buffer))
  "Send the wl_buffer.release event for BUFFER.

This is the event emitter; SRV:RELEASE-BUFFER decides when the event is due."
  (srv:send-event buffer +wl-buffer-release+))

(defmethod srv:claim-buffer ((buffer render:dmabuf-buffer))
  (unless (srv:resource-destroyed-p buffer)
    (setf (render:dmabuf-buffer-released-p buffer) nil
          (render:dmabuf-buffer-in-use-p buffer) t))
  buffer)

(defmethod srv:release-buffer ((buffer render:dmabuf-buffer))
  "Tell BUFFER's client that it may reuse BUFFER, and return BUFFER.

The event is sent once per claim: a buffer that is already released is not told twice, and
a destroyed resource is silent."
  (unless (srv:resource-destroyed-p buffer)
    (unless (render:dmabuf-buffer-released-p buffer)
      (setf (render:dmabuf-buffer-released-p buffer) t
            (render:dmabuf-buffer-in-use-p buffer) nil)
      (wl-buffer.release buffer)))
  buffer)

;;; ---------------------------------------------------------------------------
;;; Building a buffer
;;; ---------------------------------------------------------------------------

(defun dmabuf-size (fd)
  "Return the dma-buf's size in octets, or NIL when the kernel will not say.

FD is an open dma-buf descriptor.  lseek(SEEK_END) is how the size is asked for; a driver
that implements no llseek answers with an error, and then the out-of-bounds check is
skipped rather than the buffer refused -- refusing every buffer from such a driver is a
worse answer than the one the import itself gives."
  (handler-case (wayland.ffi:file-size fd)
    (error () nil)))

(defun validate-parameters (params width height format flags)
  "Check a buffer description and return NIL when the buffer may be made.

PARAMS is the params resource, so the client is known and the error can be signalled on
it.  WIDTH, HEIGHT, FORMAT and FLAGS are the arguments of the create or create_immed
request being served.  Every argument error is signalled through SRV:PROTOCOL-ERROR with
the XML's error code, in the XML's order: the codes are the protocol's own checklist,
and each one is a condition a client could otherwise turn into a read of memory this
process does not own.

Returns NIL when the parameters are worth importing, or a string describing the refusal
when the request is legal but this compositor cannot honour it; the caller answers that
case with `failed'.  Whether the driver will accept the modifier is not checked here:
that is not an argument error, and the answer to it is `failed' or a failed wl_buffer
rather than a disconnected client."
  (let ((client (srv:resource-client params))
        (id (srv:resource-id params)))
    (flet ((reject (code control &rest arguments)
             (apply #'srv:protocol-error client id code control arguments)))
      (unless (and (integerp width) (integerp height)
                   (plusp width) (plusp height)
                   (<= width +dmabuf-max-dimension+)
                   (<= height +dmabuf-max-dimension+))
        (reject +zwp-linux-buffer-params-v1-error-invalid-dimensions+
                "buffer dimensions ~Sx~S are not in 1..~D"
                width height +dmabuf-max-dimension+))
      (unless (format-entry format)
        (reject +zwp-linux-buffer-params-v1-error-invalid-format+
                "format ~S (~A) is not one this compositor advertised (~{~A~^, ~})"
                format (format-name format)
                (mapcar (lambda (entry) (format-name (car entry)))
                        (dmabuf-formats (buffer-params-owner params)))))
      ;; The checks below cover a buffer's memory planes, not the format's components.  An
      ;; uncompressed XRGB8888 buffer has one plane; an AMD tiled buffer keeps its
      ;; compression metadata in a second plane at a later offset, and
      ;; weston-simple-dmabuf-egl adds one `add' request per plane GBM reports, so
      ;; requiring the fourcc's plane count would disconnect a correct client.  What must
      ;; hold is what the protocol says: the indices are consecutive from zero, and they
      ;; all describe one modifier.
      (let ((planes (sort (copy-list (buffer-params-planes params)) #'< :key #'car)))
        (unless (plusp (length planes))
          (reject +zwp-linux-buffer-params-v1-error-incomplete+
                  "format ~A needs its planes added; none were" (format-name format)))
        (let ((indices (mapcar #'car planes)))
          (unless (equal indices (loop for index below (length planes) collect index))
            (reject +zwp-linux-buffer-params-v1-error-incomplete+
                    "plane indices ~{~D~^, ~} are not 0..~D with no gap"
                    indices (1- (length planes)))))
        (let ((modifier (render:dmabuf-plane-modifier (cdr (first planes)))))
          (unless (every (lambda (entry)
                           (= modifier (render:dmabuf-plane-modifier (cdr entry))))
                         planes)
            (reject +zwp-linux-buffer-params-v1-error-invalid-format+
                    "all planes of ~A must use the same modifier"
                    (format-name format)))
          ;; Since version 4 the pair, not just the format, is the promise: `add' says
          ;; invalid_format is raised for a pair that was never advertised.  A client
          ;; below 4 never saw a table, so it is judged by the format alone, and
          ;; MOD_INVALID (`derive the layout from the memory') is always accepted --
          ;; the comment above SUPPORTED-FORMATS is the reason it cannot be looked up.
          (when (>= (srv:resource-version params) 4)
            (let ((advertised (cdr (assoc format (dmabuf-formats
                                                  (buffer-params-owner params))))))
              (unless (or (= modifier +drm-format-mod-invalid+)
                          (member modifier advertised :test #'=))
                (reject +zwp-linux-buffer-params-v1-error-invalid-format+
                        "~A with modifier #x~X was not advertised; this compositor ~
listed ~{0x~X~^, ~}"
                        (format-name format) modifier advertised))))))
      (let ((minimum (* width 4)))
        (dolist (entry (sort (copy-list (buffer-params-planes params)) #'< :key #'car))
          (let* ((plane (cdr entry))
                 (index (car entry))
                 (offset (render:dmabuf-plane-offset plane))
                 (stride (render:dmabuf-plane-stride plane)))
            ;; Plane 0 is the colour plane and must describe the pixels; a plane after it
            ;; is the format's own business.  Compression metadata has a stride of a few
            ;; bytes per block, so applying the colour rule to it would refuse a buffer
            ;; the driver can import -- measured with weston's client.
            (when (zerop index)
              (unless (>= stride minimum)
                (reject +zwp-linux-buffer-params-v1-error-out-of-bounds+
                        "stride ~D is less than ~D, the width ~D of ~A pixels"
                        stride minimum width (format-name format))))
            (unless (and (integerp stride) (plusp stride))
              (reject +zwp-linux-buffer-params-v1-error-out-of-bounds+
                      "plane ~D: stride ~S is not positive" index stride))
            (unless (and (integerp offset) (not (minusp offset)))
              (reject +zwp-linux-buffer-params-v1-error-out-of-bounds+
                      "plane ~D: offset ~S is negative" index offset))
            (let* ((size (dmabuf-size (render:dmabuf-plane-fd plane)))
                   (end (if (zerop index)
                            ;; The colour plane's extent: last row start plus its pixels.
                            (+ offset (* stride (1- height)) minimum)
                            ;; A metadata plane's extent is not derivable from the
                            ;; fourcc (the DCC plane here is 65536 bytes: 512 across
                            ;; 128 block rows, not 256), so the check is that its first
                            ;; row is inside the buffer.  The driver's import is the
                            ;; check that the layout is one it can map.
                            (+ offset stride))))
              (when (and size (> end size))
                (reject +zwp-linux-buffer-params-v1-error-out-of-bounds+
                        "plane ~D needs ~D octets from offset ~D, but its dma-buf is ~D"
                        index end offset size)))))
        ;; From here on the answer is `this buffer cannot be made', and the caller
        ;; sends `failed'; NIL means the parameters are worth importing.
        (when (plusp flags)
          ;; A y-inverted or interlaced buffer is not a bad request; it is a shape this
          ;; renderer does not draw, and the honest answer is that it cannot.
          (return-from validate-parameters
            "flags: only progressive, top-down buffers are supported"))
        nil))))

(defun populate-buffer (buffer width height format flags planes)
  "Describe BUFFER: size, format, modifier, flags, opacity and the planes it will import.

PLANES is the sorted list of (PLANE-INDEX . DMABUF-PLANE) that VALIDATE-PARAMETERS
accepted.  Returns BUFFER."
  (setf (render:dmabuf-buffer-width buffer) width
        (render:dmabuf-buffer-height buffer) height
        (render:dmabuf-buffer-fourcc buffer) format
        (render:dmabuf-buffer-modifier buffer) (render:dmabuf-plane-modifier (cdr (first planes)))
        (render:dmabuf-buffer-flags buffer) flags
        (render:dmabuf-buffer-opaque-p buffer) (format-opaque-p format)
        (render:dmabuf-buffer-planes buffer) (mapcar #'cdr planes))
  buffer)

(defun import-buffer (params buffer)
  "Import BUFFER through PARAMS' renderer; answer true when it can be drawn.

An import failure is not a protocol error: it is the driver declining a modifier or a
memory the process cannot see, which is exactly what `failed' exists for.  The reason is
logged at debug level, because a client that falls back to wl_shm gives nobody else a
chance to read it.  Returns true on success and NIL on refusal or error."
  (let* ((dmabuf (buffer-params-owner params))
         (renderer (dmabuf-renderer dmabuf)))
    (handler-case
        (let ((import (render:dmabuf-buffer-import renderer buffer)))
          (if import
              ;; The descriptors stay open until the buffer dies: EGL is done with them --
              ;; its import holds the memory through the driver's own object -- and the
              ;; scanout path is not, because naming this memory to a plane is
              ;; DRM-IMPORT-DMABUF on the same descriptor.
              t
              (progn
                (srv:log-message :debug "client ~D: a dma-buf import was refused"
                                 (srv:client-id (srv:resource-client params)))
                nil)))
      (error (condition)
        (srv:log-message :debug "client ~D: a dma-buf import failed: ~A"
                         (srv:client-id (srv:resource-client params)) condition)
        nil))))

(defun finish-create (params width height format flags buffer)
  "Validate, populate and import BUFFER, the resource the caller already allocated.

PARAMS is the params resource, and WIDTH, HEIGHT, FORMAT and FLAGS are the request's
arguments.  The caller allocates the resource first because `create' and `create_immed'
differ in exactly one thing: whose id the buffer carries.

Returns two values: the buffer and NIL when it can be drawn, or NIL and a description of
the failure.  The pair is never (NIL NIL), because the caller has to say why it sent
`failed'."
  (let ((reason (validate-parameters params width height format flags))
        (planes (sort (copy-list (buffer-params-planes params)) #'< :key #'car)))
    (cond
      (reason
       ;; The parameters are unusable.  The fds are ours and die with the params.
       (values nil reason))
      (t
       (populate-buffer buffer width height format flags planes)
       ;; Ownership of the descriptors moves to the buffer: it may need to close
       ;; them if the import declines, and it is the resource that outlives the
       ;; params object (which the client should destroy now).
       (setf (buffer-params-planes params) nil)
       (if (import-buffer params buffer)
           (values buffer nil)
           (values nil (format nil "the driver refused ~A (~Dx~D, modifier #x~X)"
                               (format-name format) width height
                               (render:dmabuf-buffer-modifier buffer))))))))

;;; ---------------------------------------------------------------------------
;;; add
;;; ---------------------------------------------------------------------------

(defmethod zwp-linux-buffer-params-v1.add ((params buffer-params) fd plane-idx
                                           offset stride modifier-hi modifier-lo)
  "Collect one plane of the buffer's memory.

FD is the client's descriptor for the plane, PLANE-IDX its index, OFFSET and STRIDE its
placement, and MODIFIER-HI with MODIFIER-LO the two halves of its modifier.  The
descriptor belongs to this compositor from the moment the request arrives, so every
rejection closes it before signalling.  Returns PARAMS."
  (let ((client (srv:resource-client params))
        (id (srv:resource-id params)))
    (flet ((reject (code control &rest arguments)
             ;; The descriptor arrived with the request, and a refused plane still owns
             ;; it until it is closed here.
             (wayland.ffi:close-fd fd)
             (apply #'srv:protocol-error client id code control arguments)))
      (when (buffer-params-used-p params)
        (reject +zwp-linux-buffer-params-v1-error-already-used+
                "this params object already created a buffer"))
      (unless (and (integerp plane-idx) (<= 0 plane-idx)
                   (< plane-idx +dmabuf-max-planes+))
        (reject +zwp-linux-buffer-params-v1-error-plane-idx+
                "plane index ~S is outside 0..~D" plane-idx (1- +dmabuf-max-planes+)))
      (when (assoc plane-idx (buffer-params-planes params))
        (reject +zwp-linux-buffer-params-v1-error-plane-set+
                "plane ~D was already set" plane-idx)))
    (push (cons plane-idx (render:make-dmabuf-plane
                           fd offset stride (logior (ash modifier-hi 32) modifier-lo)))
          (buffer-params-planes params))
    params))

;;; ---------------------------------------------------------------------------
;;; create and create_immed
;;; ---------------------------------------------------------------------------

(defmethod zwp-linux-buffer-params-v1.create ((params buffer-params)
                                              width height format flags)
  "Make the buffer and tell the client its id with `created', or say `failed'.

WIDTH, HEIGHT, FORMAT and FLAGS are the request's arguments.  The id is the server's,
because this request names none: the `created' event carries a new_id and the client
registers it.  A buffer that cannot be drawn never reaches the client -- the server id is
given straight back -- so a client that hears `failed' has no wl_buffer to destroy.
Returns the buffer, or NIL when it could not be made."
  (let ((client (srv:resource-client params)))
    (when (buffer-params-used-p params)
      (srv:protocol-error client (srv:resource-id params)
                          +zwp-linux-buffer-params-v1-error-already-used+
                          "this params object already created a buffer"))
    (setf (buffer-params-used-p params) t)
    (let* ((id (wayland.object:allocate-server-id (srv:client-objects client)))
           (buffer (srv:make-resource
                    client id
                    (wayland.protocol:resolve-interface "wl_buffer")
                    :version 1
                    :class 'render:dmabuf-buffer
                    :destroy-function #'destroy-dmabuf-buffer)))
      (multiple-value-bind (drawn reason)
          (finish-create params width height format flags buffer)
        (cond
          (drawn
           (zwp-linux-buffer-params-v1.created params drawn)
           (srv:log-message :debug
                            "client ~D: dma-buf buffer ~D is ~A ~Dx~D, plane stride ~D"
                            (srv:client-id client) id (format-name format)
                            width height
                            (render:dmabuf-plane-stride
                             (first (render:dmabuf-buffer-planes drawn))))
           drawn)
          (t
           ;; Nobody heard of this id: the resource goes, and with it the server id.
           (srv:destroy-resource buffer)
           (srv:log-message :debug "client ~D: dma-buf create failed: ~A"
                            (srv:client-id client) reason)
           (zwp-linux-buffer-params-v1.failed params)
           nil))))))

(defmethod zwp-linux-buffer-params-v1.create-immed ((params buffer-params) width height
                                                    format flags)
  "Make the buffer on the client's id; on failure, hand back a wl_buffer that says so.

WIDTH, HEIGHT, FORMAT and FLAGS are the request's arguments.  The protocol allows either a
fatal INVALID_WL_BUFFER or a failed wl_buffer plus a `failed' event, and the second is the
one a client can recover from without losing its connection -- so an import this driver
declines becomes a buffer that cannot be drawn (BUFFER-DRAWABLE-P answers NIL) and a
`failed' event.  Returns the buffer either way; its FAILED-P flag says which case it is."
  (let ((client (srv:resource-client params)))
    (when (buffer-params-used-p params)
      (srv:protocol-error client (srv:resource-id params)
                          +zwp-linux-buffer-params-v1-error-already-used+
                          "this params object already created a buffer"))
    (setf (buffer-params-used-p params) t)
    ;; The id is the client's, so the resource is claimed before the parameters can be
    ;; judged: a protocol error below still leaves a request that created its id, which
    ;; is the dispatch layer's rule.
    (let ((buffer (srv:allocate-resource
                   client
                   (wayland.protocol:resolve-interface "wl_buffer")
                   :version 1
                   :class 'render:dmabuf-buffer
                   :destroy-function #'destroy-dmabuf-buffer)))
      (multiple-value-bind (drawn reason)
          (finish-create params width height format flags buffer)
        (cond
          (drawn
           (srv:log-message :debug
                            "client ~D: dma-buf buffer ~D is ~A ~Dx~D"
                            (srv:client-id client) (srv:resource-id buffer)
                            (format-name format) width height)
           drawn)
          (t
           (setf (render:dmabuf-buffer-failed-p buffer) t)
           (srv:log-message :debug "client ~D: dma-buf create_immed failed: ~A"
                            (srv:client-id client) reason)
           (zwp-linux-buffer-params-v1.failed params)
           buffer))))))

(defmethod zwp-linux-buffer-params-v1.destroy ((params buffer-params))
  (srv:destroy-resource params))
