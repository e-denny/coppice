;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The DRM backend: a card, what is plugged into it, a mode, dumb buffers,
;;;; and the screen (docs/framework.md §2).
;;;;
;;;; Two halves, cut where the kernel cuts them.
;;;;
;;;; The first half describes the card and changes nothing on it: enumerating
;;;; resources, connectors, encoders and CRTCs, picking a mode, creating, mapping
;;;; and exporting a scanout-sized dumb buffer, and adding and removing a
;;;; framebuffer.  All of that works on a card another process is presenting on,
;;;; because none of it scans anything out, which is what makes it safe to run as
;;;; a probe.
;;;;
;;;; The second half owns the screen: SET MASTER, SETCRTC, PAGE FLIP, atomic
;;;; commits and planes, and the events the kernel reports when a flip is
;;;; retired.  Taking master is a decision rather than a side effect of a probe:
;;;; a card somebody else is presenting on answers EBUSY, so the caller has to
;;;; have decided to take the display and to have kept the state needed to give it
;;;; back (DRM-OPEN-SCANOUT saves it, DRM-CLOSE-SCANOUT restores it).  Which cards
;;;; a program is willing to do that to is that program's policy, not this
;;;; module's; the gate and the demo only touch a virtual card unless a person
;;;; names a real one.
;;;;
;;;; The shape is libdrm's, but the memory belongs to Lisp.  Every drmMode* call
;;;; hands back C memory that the caller has to free, so each one is freed before
;;;; the next and what survives is a Lisp struct holding numbers and strings: C
;;;; never keeps a pointer into a Lisp object, and Lisp never keeps a pointer into
;;;; C memory.  The one exception is stated where it happens: a mapped dumb
;;;; buffer is a mapping owned by this module for as long as the buffer exists.
;;;;
;;;; What is pure is separate from what is a syscall.  Mode selection, refresh
;;;; arithmetic, connector naming and status, dumb-buffer geometry, and the
;;;; kernel's own view of the card through sysfs are ordinary functions over
;;;; ordinary values, which is why those are the ones with unit tests
;;;; (tests/unit/drm.lisp).  The kernel calls are a protocol of generic
;;;; functions, and the contract above them is plain functions, so a test can
;;;; stand in a recording device and see the arguments and the teardown order a
;;;; real card would have been given.

(in-package #:cl-user)

(in-package #:cf.backend.drm)

;;; ---------------------------------------------------------------------------
;;; The library
;;; ---------------------------------------------------------------------------
;;
;; libdrm is a leaf dependency of the hardware path, loaded here and nowhere else;
;; CFFI exists for kernel and driver APIs only.  Nothing compiles against
;; libdrm's headers: the structs below are written out and then checked against
;; the ABI at load time, because a wrong offset is a silent misread of kernel
;; memory rather than a link error (the same reason wayland.ffi asserts its socket
;; structs).

(cffi:define-foreign-library libdrm
  (:unix (:or "libdrm.so.2" "libdrm.so")))

(cffi:use-foreign-library libdrm)

;;; ---------------------------------------------------------------------------
;;; The kernel's structs
;;; ---------------------------------------------------------------------------
;;
;; Transcribed from xf86drm.h, xf86drmMode.h and libdrm/drm_mode.h.  The field
;; order is the ABI; the names are local.  Only the fields this module reads are
;; listed, with the tail of each struct kept where a further field is needed, so
;; that adding a field is adding a line rather than re-deriving the layout.

(cffi:defcstruct drm-version
  (major :int)
  (minor :int)
  (patchlevel :int)
  (name-length :int)
  (name :pointer)
  (date-length :int)
  (date :pointer)
  (description-length :int)
  (description :pointer))

(cffi:defcstruct drm-mode-info
  (clock :uint32)
  (hdisplay :uint16) (hsync-start :uint16) (hsync-end :uint16) (htotal :uint16)
  (hskew :uint16)
  (vdisplay :uint16) (vsync-start :uint16) (vsync-end :uint16) (vtotal :uint16)
  (vscan :uint16)
  (vrefresh :uint32)
  (flags :uint32)
  (type :uint32)
  (name :char :count 32))

(cffi:defcstruct drm-mode-res
  (count-framebuffers :int) (framebuffers :pointer)
  (count-crtcs :int) (crtcs :pointer)
  (count-connectors :int) (connectors :pointer)
  (count-encoders :int) (encoders :pointer)
  (min-width :uint32) (max-width :uint32)
  (min-height :uint32) (max-height :uint32))

(cffi:defcstruct drm-mode-connector
  (id :uint32)
  (encoder-id :uint32)
  (type :uint32)
  (type-id :uint32)
  (connection :int)
  (mm-width :uint32)
  (mm-height :uint32)
  (subpixel :int)
  (count-modes :int)
  (modes :pointer)
  (count-properties :int)
  (properties :pointer)
  (property-values :pointer)
  (count-encoders :int)
  (encoders :pointer))

(cffi:defcstruct drm-mode-encoder
  (id :uint32)
  (type :uint32)
  (crtc-id :uint32)
  (possible-crtcs :uint32)
  (possible-clones :uint32))

(cffi:defcstruct drm-mode-crtc
  (id :uint32)
  (buffer-id :uint32)
  (x :uint32)
  (y :uint32)
  (width :uint32)
  (height :uint32)
  (mode-valid :int)
  (mode (:struct drm-mode-info))
  (gamma-size :int))

;; What read(2) on a DRM descriptor answers after a page flip.  The kernel writes
;; a stream of these, each one a fixed-size record whose LENGTH says how big it
;; is; a flip completion carries the same payload as a vblank (the vblank struct
;; is a drm_event with four more words on the end).
(cffi:defcstruct drm-event
  (type :uint32)
  (length :uint32))

(cffi:defcstruct drm-event-vblank
  (type :uint32)
  (length :uint32)
  (user-data :uint64)
  (tv-sec :uint32)
  (tv-usec :uint32)
  (sequence :uint32)
  (crtc-id :uint32))

(cffi:defcstruct drm-mode-object-properties
  (count-props :uint32)
  (props :pointer)
  (prop-values :pointer))

(cffi:defcstruct drm-mode-property
  (prop-id :uint32)
  (flags :uint32)
  (name :char :count 32)
  (count-values :int)
  (values :pointer)
  (count-enums :int)
  (enums :pointer)
  (count-blobs :int)
  (blob-ids :pointer))

(cffi:defcstruct drm-mode-property-enum
  (value :uint64)
  (name :char :count 32))

(cffi:defcstruct drm-mode-plane
  (count-formats :uint32)
  (formats :pointer)
  (plane-id :uint32)
  (crtc-id :uint32)
  (fb-id :uint32)
  (crtc-x :uint32)
  (crtc-y :uint32)
  (x :uint32)
  (y :uint32)
  (possible-crtcs :uint32)
  (gamma-size :uint32))

(cffi:defcstruct drm-mode-plane-res
  (count-planes :uint32)
  (planes :pointer))

(cffi:defcstruct drm-mode-property-blob
  (id :uint32)
  (length :uint32)
  (data :pointer))

(defun check-layouts ()
  "Signal an error unless every transcribed struct matches this libdrm's ABI.

The sizes and offsets below were measured against the headers on a 64-bit machine
(drm_version 56, drm_mode_res 80, drm_mode_connector 88, drm_mode_encoder 20,
drm_mode_info 68, drm_mode_crtc 100, drm_event 8, drm_event_vblank 32;
mode_info.name at 36, connector.modes at 40, crtc.mode at 28,
event_vblank.user_data at 8, event_vblank.sequence at 24).  Those are 64-bit
sizes, the same assumption wayland.ffi's socket check already makes.  A mismatch
is refused at load time because reading a struct at the wrong offset misreads
kernel memory silently instead of failing to link."
  (flet ((size (type) (cffi:foreign-type-size type))
         (offset (type slot)
           (cffi:foreign-slot-offset type slot)))
    (unless (and (= 56 (size '(:struct drm-version)))
                 (= 80 (size '(:struct drm-mode-res)))
                 (= 88 (size '(:struct drm-mode-connector)))
                 (= 20 (size '(:struct drm-mode-encoder)))
                 (= 68 (size '(:struct drm-mode-info)))
                 (= 100 (size '(:struct drm-mode-crtc)))
                 (= 8 (size '(:struct drm-event)))
                 (= 32 (size '(:struct drm-event-vblank)))
                 (= 36 (offset '(:struct drm-mode-info) 'name))
                 (= 40 (offset '(:struct drm-mode-connector) 'modes))
                 (= 28 (offset '(:struct drm-mode-crtc) 'mode))
                 (= 8 (offset '(:struct drm-event-vblank) 'user-data))
                 (= 24 (offset '(:struct drm-event-vblank) 'sequence))
                 ;; libdrm's own structs, read by the atomic path (measured against
                 ;; xf86drmMode.h on this machine: property 88 with its name at 8 and
                 ;; its enum table at 64, plane 56 with its format list at 8, the
                 ;; object-property list 24 with its two arrays at 8 and 16).
                 (= 24 (size '(:struct drm-mode-object-properties)))
                 (= 8 (offset '(:struct drm-mode-object-properties) 'props))
                 (= 16 (offset '(:struct drm-mode-object-properties) 'prop-values))
                 (= 88 (size '(:struct drm-mode-property)))
                 (= 8 (offset '(:struct drm-mode-property) 'name))
                 (= 64 (offset '(:struct drm-mode-property) 'enums))
                 (= 40 (size '(:struct drm-mode-property-enum)))
                 (= 8 (offset '(:struct drm-mode-property-enum) 'name))
                 (= 56 (size '(:struct drm-mode-plane)))
                 (= 8 (offset '(:struct drm-mode-plane) 'formats))
                 (= 16 (offset '(:struct drm-mode-plane) 'plane-id))
                 (= 16 (size '(:struct drm-mode-plane-res)))
                 (= 8 (offset '(:struct drm-mode-plane-res) 'planes))
                 (= 16 (size '(:struct drm-mode-property-blob)))
                 (= 8 (offset '(:struct drm-mode-property-blob) 'data)))
      (error "cf.backend.drm: the transcribed DRM structs do not match this libdrm; check them against xf86drm.h, xf86drmMode.h and libdrm/drm_mode.h"))))

(eval-when (:load-toplevel :execute)
  (check-layouts))

;;; ---------------------------------------------------------------------------
;;; Constants the kernel defines
;;; ---------------------------------------------------------------------------

(defconstant +mode-type-preferred+ #x8
  "DRM_MODE_TYPE_PREFERRED: the mode the monitor says it wants (usually its EDID
preferred timing, and the one that is native rather than scaled).")

(defconstant +cap-dumb-buffer+ 1)
(defconstant +cap-prime+ 2)

(defconstant +dumb-buffer-bits-per-pixel+ 32
  "Dumb buffers are 32 bits per pixel: one ARGB8888 pixel per word, which is what
the pixman target already composites into.")

(defconstant +dumb-buffer-depth+ 24
  "The depth of an ARGB8888 framebuffer: 24 colour bits and 8 that XRGB8888
ignores.  The kernel wants depth and bits-per-pixel separately and rejects 32/32
on some drivers.")

;; drm_event types as read(2) reports them.
(defconstant +event-vblank+ #x01)
(defconstant +event-flip-complete+ #x02)

;; Page-flip flags.  The event bit is required for the completion this module waits
;; on; the async bit asks the driver to flip without waiting for vblank, which is the
;; only way a tearing-control client gets lower latency.  Async flips are opt-in:
;; an ordinary frame never sets the bit.
(defconstant +page-flip-event+ #x01)
(defconstant +page-flip-async+ #x02)

;; One read(2) on a DRM descriptor is given this much room: a vblank record is 32
;; bytes and a busy display retires a frame every 16 ms, so a kibibyte is dozens
;; of events and one syscall per frame-flush instead of one per event.
(defconstant +event-buffer-size+ 1024)

;;; ---------------------------------------------------------------------------
;;; The atomic path's constants
;;; ---------------------------------------------------------------------------
;;
;; Atomic KMS is less a different API than the same objects set by *name*: a
;; request is a list of (object, property, value) triples, and the kernel either
;; applies all of them or none.  That is why the properties have to be discovered
;; rather than assumed -- no header says that a CRTC has an ACTIVE, and a driver
;; may not have one -- and why the enum values below are read out of the kernel's
;; own property tables rather than written down here.

;; drmSetClientCap
(defconstant +client-cap-universal-planes+ 2
  "DRM_CLIENT_CAP_UNIVERSAL_PLANES: list every plane, not just the primary ones.")
(defconstant +client-cap-atomic+ 3
  "DRM_CLIENT_CAP_ATOMIC: the answer is whether this driver has atomic modesetting.

The capability is not a GET_CAP: the only way to ask is to set the client cap, and
libdrm/kernel have always spelled that as a request that fails cleanly on a driver
without atomic commits.")

;; drmModeAtomicCommit flags (the page-flip bit above is part of the same word)
(defconstant +atomic-test-only+ #x0100)
(defconstant +atomic-nonblock+ #x0200)
(defconstant +atomic-allow-modeset+ #x0400)

;; A plane's "type" property values.
(defconstant +plane-type-overlay+ 0)
(defconstant +plane-type-primary+ 1)
(defconstant +plane-type-cursor+ 2)

;; The object types a property list is asked for (DRM_MODE_OBJECT_*).
(defconstant +drm-mode-object-crtc+ #xcccccccc)
(defconstant +drm-mode-object-connector+ #xc0c0c0c0)
(defconstant +drm-mode-object-encoder+ #xe0e0e0e0)
(defconstant +drm-mode-object-plane+ #xeeeeeeee)

;; drmGetCap numbers for the cursor's size, and for the two asynchronous page-flip
;; capabilities: the legacy ioctl and the atomic commit path have separate answers.
(defconstant +cap-cursor-width+ 8)
(defconstant +cap-cursor-height+ 9)
(defconstant +cap-async-page-flip+ 7)
(defconstant +cap-atomic-async-page-flip+ #x15)
;; DRM_CAP_SYNCOBJ and DRM_CAP_SYNCOBJ_TIMELINE: explicit synchronization needs
;; the second, because timeline points are what linux-drm-syncobj names.
(defconstant +cap-syncobj+ #x13)
(defconstant +cap-syncobj-timeline+ #x14)
(defconstant +drm-etimedout+ 110
  "ETIMEDOUT: what DRM_IOCTL_SYNCOBJ_TIMELINE_WAIT returns when the deadline passes.")

(defconstant +property-immutable+ 1
  "DRM_MODE_PROP_IMMUTABLE: a property the kernel owns, which an atomic request must
not set.  It is how a plane's `type' is read and also why it must never be written.")

;;; ---------------------------------------------------------------------------
;;; Conditions
;;; ---------------------------------------------------------------------------
;;
;; One condition for the whole module, with the three things a caller needs to
;; act on: the operation that failed, what the kernel said, and which device.  The
;; errno is not decoration: EACCES means this user was not given the card, ENOENT
;; means there is no card, and ENOSPC means the dumb buffer was too big -- three
;; different answers a probe must not merge into "DRM failed".

(define-condition drm-error (error)
  ((operation :initarg :operation :reader drm-error-operation)
   (errno :initarg :errno :initform nil :reader drm-error-errno)
   (path :initarg :path :initform nil :reader drm-error-path))
  (:report (lambda (condition stream)
             (format stream "~A~@[ on ~A~] failed~@[: ~A (errno ~D)~]"
                     (drm-error-operation condition)
                     (drm-error-path condition)
                     (and (drm-error-errno condition)
                          (ffi:strerror (drm-error-errno condition)))
                     (drm-error-errno condition)))))

(defun drm-error-not-master-p (condition)
  "Does CONDITION report that this descriptor is not the card's DRM master?

A commit, a restore or a drop answers EACCES when the kernel does not consider this
descriptor the master, and at runtime one thing takes master away from a running
session: a VT switch.  The kernel does it *before* the seat tells userspace -- logind's
pause arrives after the switch has already happened -- so there is a window in which
the screen belongs to somebody else and this process has not been told.  An EACCES in
that window is not a fault in the request; it is the state of the card.

The predicate is asked of the *condition* rather than of the errno a caller reads for
itself so that `the card left us' has one definition.  EINVAL is deliberately not
included: a drop-master answers it when nobody holds the master either, and a caller
can only explain it with other evidence, which DRM-CLOSE-SCANOUT supplies."
  (and (typep condition 'drm-error)
       (eql (drm-error-errno condition) ffi:+eacces+)))

(defun drm-failed (operation &key (errno nil errno-supplied-p) path)
  "Signal a DRM-ERROR.  ERRNO defaults to the current errno, read at the call.

`No errno' has to be askable: a missing property and a request that was never sent
to the kernel fail for reasons the kernel did not name, and reporting whatever
errno a previous call left behind would be a lie a log would repeat."
  (error 'drm-error :operation operation
                     :errno (if errno-supplied-p errno (ffi:errno))
                     :path path))

(defun result-errno (result)
  "The errno behind a libdrm call that returns 0 on success.

libdrm's mode helpers document `negative errno' on failure, and the ones that
wrap ioctl(2) directly return -1 with errno set.  Both spellings mean the same
thing to a caller, so both are turned into a number here rather than at each
call site."
  (let ((error-number (- result)))
    (if (= error-number 1) (ffi:errno) error-number)))

;;; ---------------------------------------------------------------------------
;;; libdrm
;;; ---------------------------------------------------------------------------
;;
;; The mode helpers are used rather than raw ioctls: they are the documented,
;; version-tolerant spelling of the same ioctls, and libdrm.so.2 is the stable
;; ABI.  Every pointer returned by a Get is freed by the matching Free in this
;; file, in the shortest possible scope.

(cffi:defcfun ("drmGetVersion" %drm-get-version) :pointer
  (fd :int))

(cffi:defcfun ("drmFreeVersion" %drm-free-version) :void
  (version :pointer))

(cffi:defcfun ("drmIsMaster" %drm-is-master) :int
  (fd :int))

(cffi:defcfun ("drmGetCap" %drm-get-cap) :int
  (fd :int) (capability :uint64) (value :pointer))

(cffi:defcfun ("drmModeGetResources" %drm-mode-get-resources) :pointer
  (fd :int))

(cffi:defcfun ("drmModeFreeResources" %drm-mode-free-resources) :void
  (resources :pointer))

(cffi:defcfun ("drmModeGetConnector" %drm-mode-get-connector) :pointer
  (fd :int) (connector-id :uint32))

;; The same question without the probe.  `drmModeGetConnector' forces the kernel
;; to re-read the monitor's EDID over I2C, which on one card here takes up to 185
;; ms -- a stall in the compositor's own loop, once per poll, in the middle of a
;; drag.  `drmModeGetConnectorCurrent' answers from the state the kernel already
;; has.
(cffi:defcfun ("drmModeGetConnectorCurrent" %drm-mode-get-connector-current) :pointer
  (fd :int) (connector-id :uint32))

(cffi:defcfun ("drmModeFreeConnector" %drm-mode-free-connector) :void
  (connector :pointer))

(cffi:defcfun ("drmModeGetEncoder" %drm-mode-get-encoder) :pointer
  (fd :int) (encoder-id :uint32))

(cffi:defcfun ("drmModeFreeEncoder" %drm-mode-free-encoder) :void
  (encoder :pointer))

(cffi:defcfun ("drmModeGetCrtc" %drm-mode-get-crtc) :pointer
  (fd :int) (crtc-id :uint32))

(cffi:defcfun ("drmModeFreeCrtc" %drm-mode-free-crtc) :void
  (crtc :pointer))

;; libdrm 2.4.111 and later.  Earlier versions had no such helper and every
;; compositor carried the table; requiring the helper is one dependency fewer
;; than carrying a copy of the kernel's enum.
(cffi:defcfun ("drmModeGetConnectorTypeName" %drm-connector-type-name) :string
  (connector-type :uint32))

(cffi:defcfun ("drmPrimeFDToHandle" %drm-prime-fd-to-handle) :int
  (fd :int) (prime-fd :int) (handle :pointer))

(cffi:defcfun ("drmCloseBufferHandle" %drm-close-buffer-handle) :int
  (fd :int) (handle :uint32))

(cffi:defcfun ("drmModeCreateDumbBuffer" %drm-mode-create-dumb-buffer) :int
  (fd :int) (width :uint32) (height :uint32) (bits-per-pixel :uint32)
  (flags :uint32) (handle :pointer) (pitch :pointer) (size :pointer))

;; A dma-buf is a GEM handle with a file descriptor attached: libdrm asks the
;; kernel for the descriptor, and the descriptor is a reference in its own right, so
;; the handle and the dma-buf can be released independently.
(cffi:defcfun ("drmPrimeHandleToFD" %drm-prime-handle-to-fd) :int
  (fd :int) (handle :uint32) (flags :uint32) (prime-fd :pointer))

;; DRM synchronization objects.  A syncobj is a kernel object, an fd is the way
;; another process names it, and a timeline point is a 64-bit value on it.  The
;; libdrm helpers are plain C ABI calls with no struct layout to transcribe, which
;; is why explicit sync needs no Rust shim (D261): the fd import, wait and signal
;; calls go straight through these CFFI stubs.
(cffi:defcfun ("drmSyncobjCreate" %drm-syncobj-create) :int
  (fd :int) (flags :uint32) (handle :pointer))

(cffi:defcfun ("drmSyncobjDestroy" %drm-syncobj-destroy) :int
  (fd :int) (handle :uint32))

(cffi:defcfun ("drmSyncobjHandleToFD" %drm-syncobj-handle-to-fd) :int
  (fd :int) (handle :uint32) (obj-fd :pointer))

(cffi:defcfun ("drmSyncobjFDToHandle" %drm-syncobj-fd-to-handle) :int
  (fd :int) (obj-fd :int) (handle :pointer))

(cffi:defcfun ("drmSyncobjTimelineWait" %drm-syncobj-timeline-wait) :int
  (fd :int) (handles :pointer) (points :pointer) (num-handles :uint)
  (timeout-nsec :int64) (flags :uint) (first-signaled :pointer))

(cffi:defcfun ("drmSyncobjTimelineSignal" %drm-syncobj-timeline-signal) :int
  (fd :int) (handles :pointer) (points :pointer) (num-handles :uint))

(cffi:defcfun ("drmModeDestroyDumbBuffer" %drm-mode-destroy-dumb-buffer) :int
  (fd :int) (handle :uint32))

(cffi:defcfun ("drmModeMapDumbBuffer" %drm-mode-map-dumb-buffer) :int
  (fd :int) (handle :uint32) (offset :pointer))

(cffi:defcfun ("drmModeAddFB" %drm-mode-add-fb) :int
  (fd :int) (width :uint32) (height :uint32) (depth :uint8) (bits-per-pixel :uint8)
  (pitch :uint32) (handle :uint32) (id :pointer))

;; ADDFB2 is the one that takes a format instead of a depth: it names a fourcc and
;; per-plane handles, pitches and offsets, and with the modifier variant a layout the
;; driver and the producer agreed on.  That is what a client's dma-buf needs, because
;; its memory is tiled or compressed in a way only its modifier describes -- asking
;; for it as if it were packed XRGB is a correct-looking picture made of the wrong
;; bytes.
(cffi:defcfun ("drmModeAddFB2" %drm-mode-add-fb2) :int
  (fd :int) (width :uint32) (height :uint32) (pixel-format :uint32)
  (handles :pointer) (pitches :pointer) (offsets :pointer) (id :pointer)
  (flags :uint32))

(cffi:defcfun ("drmModeAddFB2WithModifiers" %drm-mode-add-fb2-with-modifiers) :int
  (fd :int) (width :uint32) (height :uint32) (pixel-format :uint32)
  (handles :pointer) (pitches :pointer) (offsets :pointer) (modifiers :pointer)
  (id :pointer) (flags :uint32))

;; DRM_FORMAT_MOD_LINEAR: the layout every dumb buffer has, and the one a dma-buf
;; import may still have to name explicitly.
(defconstant +drm-format-mod-linear+ 0)
;; ADDFB2's flags: FB_DAMAGE_CLIPS would let the kernel skip a full repaint from a
;; damage report.  This module does not request it, so the word is zero.
(defconstant +drm-mode-fb2-flags-none+ 0)
;; DRM_MODE_FB_MODIFIERS: (1 << 1), and it is not optional.
;; drmModeAddFB2WithModifiers' modifier array only means something when this is set.
;; Measured on card1 with a real client buffer: the same tiled framebuffer is refused
;; with EINVAL when the flag is absent and accepted when it is present.  A driver that
;; accepted it without the flag would scan tiled memory as linear -- a mosaic rather
;; than an error.
(defconstant +drm-mode-fb-modifiers+ (ash 1 1))

(defun drm-fb2-flags (modifier)
  "The flags drmModeAddFB2WithModifiers is called with for MODIFIER.

DRM_MODE_FB_MODIFIERS when there is a modifier, nothing when there is not: the two are
separate kernel paths, and a modifier without the flag is a request the kernel refuses
(measured, card1) or, on a driver that accepted it, a mosaic."
  (if modifier +drm-mode-fb-modifiers+ +drm-mode-fb2-flags-none+))

(cffi:defcfun ("drmModeRmFB" %drm-mode-remove-fb) :int
  (fd :int) (id :uint32))

;; The four calls that change the screen, and the master bit that allows them.
(cffi:defcfun ("drmSetMaster" %drm-set-master) :int
  (fd :int))

(cffi:defcfun ("drmDropMaster" %drm-drop-master) :int
  (fd :int))

(cffi:defcfun ("drmModeSetCrtc" %drm-mode-set-crtc) :int
  (fd :int) (crtc-id :uint32) (buffer-id :uint32)
  (x :uint32) (y :uint32)
  (connectors :pointer) (count :int) (mode :pointer))

(cffi:defcfun ("drmModePageFlip" %drm-mode-page-flip) :int
  (fd :int) (crtc-id :uint32) (framebuffer-id :uint32)
  (flags :uint32) (user-data :pointer))

;; The legacy cursor ioctls, which are the asynchronous pair.
;;
;; They exist for exactly one reason: a pointer that follows a hand cannot wait for a
;; vblank in the ioctl that moves it.  The kernel translates both into the same plane
;; update the atomic request makes, with `legacy_cursor_update' set, so the driver is
;; allowed to apply them without the synchronous tail a blocking atomic commit has.
;; A handle of 0 turns the plane off.
(cffi:defcfun ("drmModeSetCursor" %drm-mode-set-cursor) :int
  (fd :int) (crtc-id :uint32) (handle :uint32)
  (width :uint32) (height :uint32))

(cffi:defcfun ("drmModeMoveCursor" %drm-mode-move-cursor) :int
  (fd :int) (crtc-id :uint32) (x :int) (y :int))

;;; ---------------------------------------------------------------------------
;;; The atomic path's entry points
;;; ---------------------------------------------------------------------------
;;
;; All of them are libdrm helpers rather than raw ioctls, for the reason the mode
;; helpers are: they are the documented spelling of the same ioctls and they own
;; the marshalling of a request whose arrays are 64-bit on a 64-bit kernel.  The
;; two structs above are the ones libdrm *fills*, so their layout is libdrm's
;; (xf86drmMode.h), not the kernel's (libdrm/drm_mode.h) -- a distinction that is
;; invisible until a field is at the wrong offset, which is why CHECK-LAYOUTS
;; measures them.

(cffi:defcfun ("drmSetClientCap" %drm-set-client-cap) :int
  (fd :int) (capability :uint64) (value :uint64))

(cffi:defcfun ("drmModeObjectGetProperties" %drm-mode-object-get-properties) :pointer
  (fd :int) (object-id :uint32) (object-type :uint32))

(cffi:defcfun ("drmModeFreeObjectProperties" %drm-mode-free-object-properties) :void
  (properties :pointer))

(cffi:defcfun ("drmModeGetProperty" %drm-mode-get-property) :pointer
  (fd :int) (property-id :uint32))

(cffi:defcfun ("drmModeFreeProperty" %drm-mode-free-property) :void
  (property :pointer))

(cffi:defcfun ("drmModeGetPlaneResources" %drm-mode-get-plane-resources) :pointer
  (fd :int))

(cffi:defcfun ("drmModeFreePlaneResources" %drm-mode-free-plane-resources) :void
  (planes :pointer))

(cffi:defcfun ("drmModeGetPlane" %drm-mode-get-plane) :pointer
  (fd :int) (plane-id :uint32))

(cffi:defcfun ("drmModeFreePlane" %drm-mode-free-plane) :void
  (plane :pointer))

(cffi:defcfun ("drmModeCreatePropertyBlob" %drm-mode-create-property-blob) :int
  (fd :int) (data :pointer) (length :size) (id :pointer))

(cffi:defcfun ("drmModeDestroyPropertyBlob" %drm-mode-destroy-property-blob) :int
  (fd :int) (id :uint32))

;; The other direction: the kernel stores a blob and names it by id, and a property
;; whose value is a blob (MODE_ID, IN_FORMATS, IN_FORMATS_MODIFIERS) is only readable
;; through it.  The struct is transcribed above; the octets are the caller's to parse,
;; because their shape belongs to the property, not to DRM.
(cffi:defcfun ("drmModeGetPropertyBlob" %drm-mode-get-property-blob) :pointer
  (fd :int) (blob-id :uint32))

(cffi:defcfun ("drmModeFreePropertyBlob" %drm-mode-free-property-blob) :void
  (blob :pointer))

(cffi:defcfun ("drmModeAtomicAlloc" %drm-mode-atomic-alloc) :pointer)

(cffi:defcfun ("drmModeAtomicFree" %drm-mode-atomic-free) :void
  (request :pointer))

(cffi:defcfun ("drmModeAtomicAddProperty" %drm-mode-atomic-add-property) :int
  (request :pointer) (object-id :uint32) (property-id :uint32) (value :uint64))

(cffi:defcfun ("drmModeAtomicCommit" %drm-mode-atomic-commit) :int
  (fd :int) (request :pointer) (flags :uint32) (user-data :pointer))

;;; ---------------------------------------------------------------------------
;;; What a card says about itself
;;; ---------------------------------------------------------------------------

(defstruct (drm-mode (:constructor %make-drm-mode))
  "One mode a connector offers, as numbers and a name.

No pointers: this is what survives after drmModeFreeConnector has freed the C
array it came from."
  (name "" :type string)
  (clock 0 :type (unsigned-byte 32))
  (hdisplay 0 :type (unsigned-byte 16))
  (hsync-start 0 :type (unsigned-byte 16))
  (hsync-end 0 :type (unsigned-byte 16))
  (htotal 0 :type (unsigned-byte 16))
  (hskew 0 :type (unsigned-byte 16))
  (vdisplay 0 :type (unsigned-byte 16))
  (vsync-start 0 :type (unsigned-byte 16))
  (vsync-end 0 :type (unsigned-byte 16))
  (vtotal 0 :type (unsigned-byte 16))
  (vscan 0 :type (unsigned-byte 16))
  (vrefresh 0 :type (unsigned-byte 32))
  (flags 0 :type (unsigned-byte 32))
  (type 0 :type (unsigned-byte 32)))

(defun drm-mode-refresh-milli-hz (mode)
  "The mode's refresh rate in millihertz, from its pixel clock and totals.

The clock is in kilohertz and one frame is HTOTAL x VTOTAL pixels, so the rate
is clock x 10^6 / pixels millihertz.  Integer arithmetic rather than a float: a
59.94 Hz mode and a 60 Hz mode have to compare unequal, and this is exactly
where that gets lost.  Zero when the totals are unknown, which some virtual
modes report."
  (let ((pixels (* (drm-mode-htotal mode) (drm-mode-vtotal mode))))
    (if (zerop pixels)
        0
        (round (* 1000000 (drm-mode-clock mode)) pixels))))

(defun drm-mode-refresh (mode)
  "The mode's refresh rate in hertz, for printing."
  (/ (drm-mode-refresh-milli-hz mode) 1000.0))

(defun drm-mode-preferred-p (mode)
  "True when the monitor nominated this mode as its preferred one."
  (logtest +mode-type-preferred+ (drm-mode-type mode)))

(defstruct (drm-connector (:constructor %make-drm-connector))
  "A connector: a physical or virtual output socket, the modes it offers, and
what the kernel currently believes is plugged into it.

STATUS is :CONNECTED, :DISCONNECTED or :UNKNOWN.  NAME is the kernel's own name
for it -- `HDMI-A-1', `DP-1' -- so that a log, a /sys path and an error message
all say the same word."
  (id 0 :type (unsigned-byte 32))
  (name "" :type string)
  (type 0 :type (unsigned-byte 32))
  (type-id 0 :type (unsigned-byte 32))
  (status :unknown :type keyword)
  (mm-width 0 :type (unsigned-byte 32))
  (mm-height 0 :type (unsigned-byte 32))
  (encoder-id 0 :type (unsigned-byte 32))
  (modes '() :type list)
  (encoders '() :type list))

(defun drm-connector-connected-p (connector)
  (eq :connected (drm-connector-status connector)))

(defun drm-connector-status-string (connector)
  "The connector's status as the word sysfs uses, for cross-checking against it."
  (string-downcase (symbol-name (drm-connector-status connector))))

(defun drm-connector-preferred-mode (connector)
  "The mode the monitor nominated, or NIL."
  (find-if #'drm-mode-preferred-p (drm-connector-modes connector)))

(defun drm-pick-mode (connector &key width height)
  "The mode to program for CONNECTOR.

An exact WIDTH x HEIGHT match wins, and among those the preferred one, else the
highest refresh: a monitor offering its native size at 60, 59.94 and 50 Hz is
offering one good answer and two worse ones.  Failing an exact match the
preferred mode is the answer -- it is the timing the monitor asked for -- and if
no mode carries that flag, the largest by area, then the fastest, then the first
in name order."
  (let* ((modes (drm-connector-modes connector))
         (sized (when (and width height)
                  (remove-if-not (lambda (mode)
                                   (and (= width (drm-mode-hdisplay mode))
                                        (= height (drm-mode-vdisplay mode))))
                                 modes))))
    (cond
      ((null modes) nil)
      (sized (or (find-if #'drm-mode-preferred-p sized)
                 (first (sort (copy-list sized) #'drm-mode-better-p))))
      ((drm-connector-preferred-mode connector))
      (t (first (sort (copy-list modes) #'drm-mode-better-p))))))

(defun drm-mode-better-p (a b)
  "Choose between two modes: bigger, then faster, then the cheaper clock, then
by name -- a total order, so two runs pick the same mode."
  (let ((area-a (* (drm-mode-hdisplay a) (drm-mode-vdisplay a)))
        (area-b (* (drm-mode-hdisplay b) (drm-mode-vdisplay b)))
        (refresh-a (drm-mode-refresh-milli-hz a))
        (refresh-b (drm-mode-refresh-milli-hz b)))
    (cond ((/= area-a area-b) (> area-a area-b))
          ((/= refresh-a refresh-b) (> refresh-a refresh-b))
          ((/= (drm-mode-clock a) (drm-mode-clock b))
           (< (drm-mode-clock a) (drm-mode-clock b)))
          (t (string< (drm-mode-name a) (drm-mode-name b))))))

(defstruct (drm-encoder (:constructor %make-drm-encoder))
  "An encoder: the thing that turns a CRTC's pixels into a connector's signal.

POSSIBLE-CRTCS and POSSIBLE-CLONES are bitmasks over the *index* of a CRTC in
the resources array, which is why the encoder keeps the raw mask and the caller
compares it with a CRTC's index rather than with its id."
  (id 0 :type (unsigned-byte 32))
  (type 0 :type (unsigned-byte 32))
  (crtc-id 0 :type (unsigned-byte 32))
  (possible-crtcs 0 :type (unsigned-byte 32))
  (possible-clones 0 :type (unsigned-byte 32)))

(defstruct (drm-crtc (:constructor %make-drm-crtc))
  "A CRTC: one scanout pipeline, and what it is currently doing.

BUFFER-ID 0 means the pipeline is off.  MODE is the timing it is programmed with
and MODE-VALID-P says whether the kernel thinks that timing is real.  Reading
this needs no master, which is what makes it useful: it is the state a scanout has
to put back when it gives the screen back."
  (id 0 :type (unsigned-byte 32))
  (buffer-id 0 :type (unsigned-byte 32))
  (x 0 :type (unsigned-byte 32))
  (y 0 :type (unsigned-byte 32))
  (width 0 :type (unsigned-byte 32))
  (height 0 :type (unsigned-byte 32))
  (mode-valid-p nil)
  (mode nil))

(defstruct (drm-inventory (:constructor %make-drm-inventory))
  "Everything one enumeration of a card found, in Lisp values only."
  (driver-name "" :type string)
  (driver-version "" :type string)
  (crtcs '() :type list)
  (connectors '() :type list)
  (encoders '() :type list)
  (framebuffers '() :type list)
  (min-width 0 :type (unsigned-byte 32))
  (max-width 0 :type (unsigned-byte 32))
  (min-height 0 :type (unsigned-byte 32))
  (max-height 0 :type (unsigned-byte 32)))

(defun drm-inventory-connector (inventory name-or-id)
  "The connector called NAME-OR-ID (`HDMI-A-1' or 138), or NIL."
  (find name-or-id (drm-inventory-connectors inventory)
        :key (lambda (connector)
               (if (stringp name-or-id)
                   (drm-connector-name connector)
                   (drm-connector-id connector)))
        :test #'equal))

(defun drm-inventory-crtc (inventory id)
  (find id (drm-inventory-crtcs inventory) :key #'drm-crtc-id))

(defun drm-inventory-encoder (inventory id)
  (find id (drm-inventory-encoders inventory) :key #'drm-encoder-id))

(defun drm-inventory-connected-connectors (inventory)
  (remove-if-not #'drm-connector-connected-p (drm-inventory-connectors inventory)))

;;; ---------------------------------------------------------------------------
;;; Hotplug: the same question asked twice
;;;
;;; The kernel's hotplug is a udev change event, and this project has no udev
;;; dependency: CFFI covers kernel and driver APIs only.  What a card *is* willing
;;; to answer at any time, without master, is GETRESOURCES and GETCONNECTOR -- so
;;; "did a cable move?" is asked, not delivered.  The answer is reduced to a value
;;; two calls compare with EQUAL.

(defun drm-mode-key (mode)
  "The part of MODE that changes what a screen looks like."
  (list (drm-mode-name mode)
        (drm-mode-hdisplay mode)
        (drm-mode-vdisplay mode)
        (drm-mode-refresh-milli-hz mode)))

(defun drm-connector-hotplug-key (connector)
  "What CONNECTOR says about its cable, as a value two polls can compare.

The name and the id say which socket it is, the status says whether anything is
plugged into it, and the modes are the monitor's own claim about itself -- so a
different monitor on the same cable is a different key even when the connector
never reports a disconnect."
  (list (drm-connector-name connector)
        (drm-connector-id connector)
        (drm-connector-status connector)
        (sort (mapcar #'drm-mode-key (drm-connector-modes connector)) #'string< :key #'car)))

(defun drm-inventory-hotplug-key (inventory)
  "Every connector in INVENTORY, sorted by name."
  (sort (mapcar #'drm-connector-hotplug-key (drm-inventory-connectors inventory))
        #'string< :key #'car))

;;; ---------------------------------------------------------------------------
;;; The device
;;; ---------------------------------------------------------------------------

;;; The two numbers linux-dmabuf feedback needs.  A client matches the dev_t in a
;;; tranche against the DRM nodes it can open, so it has to be the number the kernel gave
;;; the node -- stat(2)'s st_rdev -- and the render node has to be the one belonging to the
;;; same card, which is the kernel's own topology in /sys, not a guess from the name.

(defun drm-device-number (path)
  "The dev_t of the DRM node at PATH (card or render node), or NIL when it is not one.

This is the number a linux-dmabuf feedback tranche carries: a client compares it with the
nodes it can open, so it has to be the kernel's own (WAYLAND.FFI:DEVICE-NUMBER, statx)."
  (ffi:device-number path))

(defun drm-render-node-path (card-path)
  "The render node beside CARD-PATH, from /sys/class/drm/<node>/device/drm/, or NIL.

The kernel lists every node of one GPU in that directory, so the answer is the same
renderD node whether the caller named the card or the render node, and a machine with two
GPUs gets the one that belongs to the card that was opened."
  (let* ((name (file-namestring (pathname (string-right-trim "/" (princ-to-string card-path)))))
         (directory (format nil "/sys/class/drm/~A/device/drm/" name)))
    (handler-case
        ;; The nodes are directories in sysfs, so DIRECTORY with a trailing slash is
        ;; what finds them; UIOP:DIRECTORY-FILES would answer NIL for every one.
        (let ((entries (directory (format nil "~ArenderD*/" directory))))
          (when entries
            ;; The name is a *directory* component once the pathname carries the trailing
            ;; slash that found it, so the last component is the node's name.
            (format nil "/dev/dri/~A"
                    (car (last (pathname-directory (first entries)))))))
      (error () nil))))

(defun drm-render-node-number (card-path)
  "The sampling device's dev_t for the GPU behind CARD-PATH, or NIL when there is none.

This is MAIN-DEVICE in linux-dmabuf feedback: the device buffers are imported to and
sampled from, which on this stack is the render node Mesa renders on."
  (let ((path (drm-render-node-path card-path)))
    (and path (ffi:device-number path))))

(defclass drm-device ()
  ((path :initarg :path :reader drm-device-path)
   (fd :initarg :fd :accessor drm-device-fd)
   (driver-name :initarg :driver-name :initform "" :reader drm-device-driver-name)
   (version-major :initarg :version-major :initform 0 :reader drm-device-version-major)
   (version-minor :initarg :version-minor :initform 0 :reader drm-device-version-minor)
   (version-patchlevel :initarg :version-patchlevel :initform 0 :reader drm-device-version-patchlevel)
   (master-p :initarg :master-p :initform nil :accessor drm-device-master-p)
   (capabilities :initarg :capabilities :initform '() :reader drm-device-capabilities)
   (events :initform '() :accessor drm-device-events)
   (event-leftovers :initform nil :accessor drm-device-event-leftovers)
   (flips :initform 0 :accessor drm-device-flips)
   ;; Whether this descriptor's driver does atomic commits: :UNKNOWN until asked,
   ;; then the kernel's answer.
   (atomic-p :initform :unknown :accessor drm-device-atomic-p)
   ;; Per-object property tables, per-property descriptions, and the plane list.
   ;; All three are fixed for the life of the card's objects, which is why they are
   ;; caches rather than queries; DRM-FORGET-PROPERTIES is the way out.
   (property-cache :initform (make-hash-table :test #'equal)
                   :reader drm-device-property-cache)
   (property-detail-cache :initform (make-hash-table :test #'eql)
                          :reader drm-device-property-detail-cache)
   (plane-cache :initform nil :accessor drm-device-plane-cache))
  (:documentation
   "One open DRM device node: a card (or a render node) and what it says about
itself.

MASTER-P is the kernel's answer, recorded here: NIL for a card another process
is presenting on, T after DRM-TAKE-MASTER.  It is a slot and not a live query so
that a recording device can stand in for a card; DRM-REFRESH-MASTER is the call
that asks the kernel again.  CAPABILITIES is a plist of :DUMB-BUFFER and :PRIME,
because a driver without dumb buffers is not a card a compositor can use yet.

EVENTS and EVENT-LEFTOVERS are a read(2)'s worth of state: one read can deliver
several flip completions, and the last record in the buffer can be a partial one
if the kernel wrote the stream in pieces.  Consuming one event must not lose the
others, and a half event must not be parsed as a whole one."))

(defun drm-device-version (device)
  (format nil "~D.~D.~D"
          (drm-device-version-major device)
          (drm-device-version-minor device)
          (drm-device-version-patchlevel device)))

(defun drm-device-open-p (device)
  (let ((fd (drm-device-fd device)))
    (and fd (not (minusp fd)))))

(defgeneric drm-descriptor-open-p (device)
  (:documentation
   "Whether DEVICE's descriptor is still a descriptor this process can use.

Not the same question as DRM-DEVICE-OPEN-P, which is this object's own bookkeeping.
The seat closes a device's descriptor itself at a VT switch, before this compositor's
disable hook runs, and nothing tells the DRM object: it still holds the number.  A
teardown that asks the bookkeeping takes a closed number to the kernel and gets EBADF
back; one that asks the descriptor learns the truth.  A generic function because it is
a kernel fact and a recording device has to be able to answer it."))

(defmethod drm-descriptor-open-p ((device drm-device))
  (let ((fd (drm-device-fd device)))
    (and (integerp fd) (not (minusp fd)) (ffi:fd-open-p fd))))

(defun close-drm-device (device)
  "Close DEVICE's descriptor.

Closing a descriptor that is already closed does nothing, so a teardown may call
this unconditionally.  Returns no values."
  (when (drm-device-open-p device)
    (ffi:close-fd (drm-device-fd device))
    (setf (drm-device-fd device) nil))
  (values))

(defun open-drm-device (path &key (direction :io))
  "Open the DRM character device at PATH and read what it says about itself.

Signals DRM-ERROR if the node cannot be opened, and closes the descriptor again
if the version ioctl fails, so a failed open never leaves a descriptor behind."
  (let ((fd (handler-case
                (ffi:open-path path :direction direction)
              (ffi:io-error (condition)
                (drm-failed 'open :errno (ffi:io-error-errno condition) :path path)))))
    (adopt-drm-device fd path)))

(defun open-drm-device-from-fd (fd &key (path "seat") attributes)
  "Adopt an already-open DRM descriptor and read what it says about itself.

This is how a compositor gets a card that a seat holds: libseat opens the node on
its behalf and hands over the descriptor, so the compositor does not open the node
itself.  While a seat owns the session the descriptor is the only handle that
survives a VT switch, and opening the path again asks for a second, unentitled view
of the same card.  FD is taken over: CLOSE-DRM-DEVICE closes it, and a caller closes
it itself only if this signals.

PATH names what the descriptor refers to, for messages; the default says this
process did not open it by name.  ATTRIBUTES is the kernel's answer, and NIL means
ask the kernel.  A test supplies it to adopt a descriptor with no card behind it, the
same way a recording device stands in for the kernel's other calls: what is left to
prove here is the handover, and a handover is counted in descriptors, not in driver
strings."
  (unless (and (integerp fd) (not (minusp fd)))
    (drm-failed 'open-from-fd :errno ffi:+ebadf+ :path path))
  (adopt-drm-device fd path :attributes attributes))

(defun adopt-drm-device (fd path &key attributes)
  "Build a DRM-DEVICE over an open FD, closing FD if anything goes wrong.

The close is the whole reason this is one function: a caller that adopts a
seat's descriptor and then fails to describe it would otherwise leak a
descriptor the seat still believes is open, and the seat closes what it thinks
it owns."
  (handler-case
      (apply #'make-instance 'drm-device
             (append (list :path path :fd fd)
                     (or attributes (drm-describe-fd fd path))))
    (error (condition)
      (ffi:close-fd fd)
      (error condition))))

(defun drm-describe-fd (fd path)
  "The kernel's description of FD, as the initargs a DRM-DEVICE is built from.

PATH is used only by the error a driver that is not a card produces: a caller
that supplied ATTRIBUTES itself has already said what the descriptor is."
  (let ((version (%drm-get-version fd)))
    (when (cffi:null-pointer-p version)
      (drm-failed 'drm-get-version :path path))
    (unwind-protect
         (list :driver-name (version-string version 'name 'name-length)
               :version-major (cffi:foreign-slot-value version '(:struct drm-version) 'major)
               :version-minor (cffi:foreign-slot-value version '(:struct drm-version) 'minor)
               :version-patchlevel (cffi:foreign-slot-value version '(:struct drm-version) 'patchlevel)
               ;; Not asked here, deliberately: libdrm's drmIsMaster is not a query.
               ;; It calls DRM_IOCTL_SET_MASTER and answers `not EACCES', so asking it
               ;; *tries to take master* and cannot tell `I am master' from `the card
               ;; is busy' (verified by disassembling libdrm's drmIsMaster: one
               ;; SET_MASTER, then a compare against -EACCES).  A descriptor is master
               ;; when DRM-TAKE-MASTER was told so by the kernel, and not before.
               :master-p nil
               :capabilities (list :dumb-buffer (plusp (capability fd +cap-dumb-buffer+))
                                   :prime (plusp (capability fd +cap-prime+))))
      (%drm-free-version version))))

(defun version-string (version slot length-slot)
  "One of drmVersion's strings, bounded by the length the kernel reported."
  (let ((pointer (cffi:foreign-slot-value version '(:struct drm-version) slot))
        (length (cffi:foreign-slot-value version '(:struct drm-version) length-slot)))
    (if (or (cffi:null-pointer-p pointer) (not (plusp length)))
        ""
        (cffi:foreign-string-to-lisp pointer :max-chars length))))

(defun capability (fd capability)
  "The value of one DRM capability, or 0 when the kernel does not know it."
  (cffi:with-foreign-object (value :uint64)
    (setf (cffi:mem-ref value :uint64) 0)
    (if (minusp (%drm-get-cap fd capability value))
        0
        (cffi:mem-ref value :uint64))))
(defun device-fd (device)
  "DEVICE's descriptor, or a DRM-ERROR naming the device if it was closed."
  (let ((fd (drm-device-fd device)))
    (unless (and fd (not (minusp fd)))
      (drm-failed :device-closed :errno nil :path (drm-device-path device)))
    fd))

;;; ---------------------------------------------------------------------------
;;; Enumeration
;;; ---------------------------------------------------------------------------
;;
;; One pass: resources, then a connector and an encoder per id, then the current
;; state of each CRTC.  Every C object is freed inside the function that read it.
;; A connector that disappears between the resource query and its own query is
;; dropped rather than signalled: that is a hotplug, not an error, and the
;; inventory is a statement about what is there now.

(defun read-mode (modes index)
  "One drmModeModeInfo from a C array of them, as a DRM-MODE."
  (let ((mode (cffi:mem-aptr modes '(:struct drm-mode-info) index)))
    (flet ((slot (name) (cffi:foreign-slot-value mode '(:struct drm-mode-info) name)))
      (%make-drm-mode
       :name (cffi:foreign-string-to-lisp
              (cffi:foreign-slot-pointer mode '(:struct drm-mode-info) 'name)
              :max-chars 32)
       :clock (slot 'clock)
       :hdisplay (slot 'hdisplay)
       :hsync-start (slot 'hsync-start)
       :hsync-end (slot 'hsync-end)
       :htotal (slot 'htotal)
       :hskew (slot 'hskew)
       :vdisplay (slot 'vdisplay)
       :vsync-start (slot 'vsync-start)
       :vsync-end (slot 'vsync-end)
       :vtotal (slot 'vtotal)
       :vscan (slot 'vscan)
       :vrefresh (slot 'vrefresh)
       :flags (slot 'flags)
       :type (slot 'type)))))

;;; ---------------------------------------------------------------------------
;;; Writing a mode back
;;; ---------------------------------------------------------------------------
;;
;; SETCRTC takes a timing, not a name, so the mode chosen from a connector has to
;; go back into C memory.  That makes the two directions a pair worth testing as
;; one: what READ-MODE read out, WRITE-MODE-INFO must be able to write back, field
;; for field.  A struct half filled is a timing the kernel may quietly adjust or
;; refuse, and both look like "the mode did not stick".

(defun write-mode-info (mode pointer)
  "Write MODE into the ::STRUCT DRM-MODE-INFO at POINTER.

Every field is written, including the ones this module never looks at (the sync
edges, hskew, vscan): left at whatever the allocator had, the struct is not the mode
that was chosen."
  (unless (cffi:pointerp pointer)
    (error "write-mode-info needs a foreign pointer, got ~S" pointer))
  (labels ((put (name value)
             (setf (cffi:foreign-slot-value pointer '(:struct drm-mode-info) name) value)))
    (put 'clock (drm-mode-clock mode))
    (put 'hdisplay (drm-mode-hdisplay mode))
    (put 'hsync-start (drm-mode-hsync-start mode))
    (put 'hsync-end (drm-mode-hsync-end mode))
    (put 'htotal (drm-mode-htotal mode))
    (put 'hskew (drm-mode-hskew mode))
    (put 'vdisplay (drm-mode-vdisplay mode))
    (put 'vsync-start (drm-mode-vsync-start mode))
    (put 'vsync-end (drm-mode-vsync-end mode))
    (put 'vtotal (drm-mode-vtotal mode))
    (put 'vscan (drm-mode-vscan mode))
    (put 'vrefresh (drm-mode-vrefresh mode))
    (put 'flags (drm-mode-flags mode))
    (put 'type (drm-mode-type mode))
    (loop with name = (drm-mode-name mode)
          with string = (cffi:foreign-slot-pointer pointer '(:struct drm-mode-info) 'name)
          for index below 32
          do (setf (cffi:mem-aref string :uint8 index)
                   (if (< index (min 31 (length name)))
                       (char-code (char name index))
                       0))))
  pointer)

(defun read-mode-info (mode-info)
  "The DRM-MODE at the ::STRUCT DRM-MODE-INFO MODE-INFO points at.

The inverse of WRITE-MODE-INFO, and the same reader enumeration uses: a write
followed by a read has to give an equal mode back."
  (read-mode mode-info 0))

(defun drm-connection-status (value)
  "The kernel's DRM-MODE-CONNECTION number as a keyword.

The numbers are spelled out here on purpose: this is the one place the kernel's
encoding is translated, so a test can call it with 1, 2 and 3 without a card and
without a constant that might itself be wrong."
  (case value
    (1 :connected)
    (2 :disconnected)
    (t :unknown)))

(defun uint32-list (pointer count)
  "COUNT uint32s from a C array, as a Lisp list."
  (loop for index below count
        collect (cffi:mem-aref pointer :uint32 index)))

(defun read-connector (fd id &key (probe t))
  "One connector as a DRM-CONNECTOR, or NIL if it went away while it was read.

PROBE asks the kernel to re-read the monitor (EDID over I2C), which is what a caller that
is about to *program* a screen wants and what a once-a-second hotplug poll must not pay:
the cached state answers \"is the cable still there\" just as well."
  (let ((connector (if probe
                       (%drm-mode-get-connector fd id)
                       (%drm-mode-get-connector-current fd id))))
    (when (cffi:null-pointer-p connector)
      (return-from read-connector nil))
    (unwind-protect
         (flet ((slot (name)
                  (cffi:foreign-slot-value connector '(:struct drm-mode-connector) name)))
           (let ((type (slot 'type))
                 (type-id (slot 'type-id))
                 (count-modes (slot 'count-modes))
                 (modes (slot 'modes)))
             (%make-drm-connector
              :id id
              :name (format nil "~A-~D" (drm-connector-type-name type) type-id)
              :type type
              :type-id type-id
              :status (drm-connection-status (slot 'connection))
              :mm-width (slot 'mm-width)
              :mm-height (slot 'mm-height)
              :encoder-id (slot 'encoder-id)
              :modes (loop for index below count-modes
                           collect (read-mode modes index))
              :encoders (uint32-list (slot 'encoders) (slot 'count-encoders)))))
      (%drm-mode-free-connector connector))))

(defun drm-connector-type-name (type)
  "The kernel's name for a connector type: `HDMI-A', `DP', `eDP'."
  (let ((name (%drm-connector-type-name type)))
    (or name (format nil "TYPE-~D" type))))

(defun read-encoder (fd id)
  (let ((encoder (%drm-mode-get-encoder fd id)))
    (when (cffi:null-pointer-p encoder)
      (return-from read-encoder nil))
    (unwind-protect
         (flet ((slot (name)
                  (cffi:foreign-slot-value encoder '(:struct drm-mode-encoder) name)))
           (%make-drm-encoder
            :id id
            :type (slot 'type)
            :crtc-id (slot 'crtc-id)
            :possible-crtcs (slot 'possible-crtcs)
            :possible-clones (slot 'possible-clones)))
      (%drm-mode-free-encoder encoder))))

(defun read-crtc (fd id)
  "What CRTC ID is doing now.  Read-only, and allowed without master."
  (let ((crtc (%drm-mode-get-crtc fd id)))
    (when (cffi:null-pointer-p crtc)
      (return-from read-crtc (%make-drm-crtc :id id)))
    (unwind-protect
         (flet ((slot (name)
                  (cffi:foreign-slot-value crtc '(:struct drm-mode-crtc) name)))
           (let ((valid (slot 'mode-valid)))
             (%make-drm-crtc
              :id id
              :buffer-id (slot 'buffer-id)
              :x (slot 'x)
              :y (slot 'y)
              :width (slot 'width)
              :height (slot 'height)
              :mode-valid-p (not (zerop valid))
              :mode (when (not (zerop valid))
                      (read-mode (cffi:foreign-slot-pointer
                                  crtc '(:struct drm-mode-crtc) 'mode)
                                 0)))))
      (%drm-mode-free-crtc crtc))))

(defun read-inventory (device &key (probe t))
  "Enumerate DEVICE.  Signals DRM-ERROR when the resource query fails.

PROBE is passed to every connector: true for a caller that will program the screen, NIL
for the hotplug poll."
  (let ((resources (%drm-mode-get-resources (device-fd device))))
    (when (cffi:null-pointer-p resources)
      (drm-failed 'drm-mode-get-resources :path (drm-device-path device)))
    (unwind-protect
         (flet ((slot (name)
                  (cffi:foreign-slot-value resources '(:struct drm-mode-res) name)))
           (let ((fd (device-fd device)))
             (%make-drm-inventory
              :driver-name (drm-device-driver-name device)
              :driver-version (drm-device-version device)
              :crtcs (loop for id in (uint32-list (slot 'crtcs) (slot 'count-crtcs))
                           collect (read-crtc fd id))
              :connectors (loop for id in (uint32-list (slot 'connectors) (slot 'count-connectors))
                                for connector = (read-connector fd id :probe probe)
                                when connector collect connector)
              :encoders (loop for id in (uint32-list (slot 'encoders) (slot 'count-encoders))
                              for encoder = (read-encoder fd id)
                              when encoder collect encoder)
              :framebuffers (uint32-list (slot 'framebuffers) (slot 'count-framebuffers))
              :min-width (slot 'min-width)
              :max-width (slot 'max-width)
              :min-height (slot 'min-height)
              :max-height (slot 'max-height))))
      (%drm-mode-free-resources resources))))

;;; ---------------------------------------------------------------------------
;;; Properties, planes and atomic commits
;;; ---------------------------------------------------------------------------
;;
;; Everything up to here speaks the legacy API: one ioctl per object, one object
;; per call, and an object the driver does not have is invisible.  Atomic KMS is a
;; different shape.  The kernel describes every object with *named* properties --
;; a CRTC has ACTIVE and MODE_ID, a plane has CRTC_ID, FB_ID and two rectangles --
;; and one commit sets any subset of them on any set of objects, all or nothing.
;;
;; Two consequences, and they are the whole design:
;;
;;   1. No property name in this file is an assumption about a driver.  The names
;;      live in whatever property table the kernel is running, so they are looked
;;      up per object, cached on the device (a property id is stable for the life
;;      of the card), and a missing one is a *refusal to try* rather than a commit
;;      with a zero in it.  That is also what makes the fallback honest: a driver
;;      without the properties is told apart from a driver that refused a commit,
;;      and both are reasons, not crashes.
;;   2. A commit is testable.  DRM_MODE_ATOMIC_TEST_ONLY runs every check the real
;;      commit would and changes nothing, so a modeset is verified before it is
;;      made; the test and the commit are the same request, which is the only way
;;      the two can be about the same thing.
;;
;; The rectangle properties are where a planes-capable driver and the legacy API
;; disagree silently: SRC_* are 16.16 fixed point *inside the framebuffer*, CRTC_*
;; are device pixels *on the screen*.  Getting that wrong draws a window at
;; quarter scale, which is exactly the kind of wrong a person notices immediately
;; and a log never mentions, so the conversion is one function.

(defun drm-client-cap (device capability value)
  "Set one drmSetClientCap bit for DEVICE.  Returns true when the driver agreed.

libdrm's Set helpers answer 0 on success and a negative errno on failure, which is
the opposite of the question being asked: a `plusp' here would report every driver
that said yes as one that said no, so the fallback would be the only path anybody
ever measured."
  (zerop (%drm-set-client-cap (device-fd device) capability value)))

(defun drm-atomic-available-p (device)
  "Does DEVICE's driver do atomic commits?

Asked by setting DRM_CLIENT_CAP_ATOMIC, because that is the only way the kernel
offers the question: a driver without atomic modesetting answers a negative and
leaves the client's caps alone.  Asked once per device and remembered, because the
answer cannot change while the descriptor lives."
  (let ((cached (drm-device-atomic-p device)))
    (if (eq cached :unknown)
        (let ((answer (drm-client-cap device +client-cap-atomic+ 1)))
          (setf (drm-device-atomic-p device) answer)
          (when answer
            ;; A plane is only in the resources list when universal planes are on,
            ;; and every atomic compositor needs the planes: one client cap, asked
            ;; for next to the other.
            (drm-client-cap device +client-cap-universal-planes+ 1))
          answer)
        cached)))

(defun drm-forget-properties (device)
  "Forget every cached property and plane on DEVICE.

Called when the card's objects may have changed -- a scanout opening, a hotplug,
a revalidation -- because a property id read before a driver reload, or a plane
list read before a CRTC was created, would be a stale id passed to a commit that
then fails for a reason nobody can see."
  (clrhash (drm-device-property-cache device))
  (clrhash (drm-device-property-detail-cache device))
  (setf (drm-device-plane-cache device) nil)
  device)

(defgeneric drm-object-properties (device object-id object-type)
  (:documentation
   "OBJECT-ID's property ids and what they are set to, read from the kernel: an alist
of (id . value), in the kernel's order.

One call, no cache: this is the syscall DRM-PROPERTY-TABLE is a cache *of*, and
splitting the two is what makes the cache testable -- the recording devices in the
tests answer it, count it, and can therefore say whether a second frame asked the
kernel again.")
  (:method ((device drm-device) object-id object-type)
    (let ((properties (%drm-mode-object-get-properties
                       (device-fd device) object-id object-type)))
      (when (cffi:null-pointer-p properties)
        (drm-failed 'drm-mode-object-get-properties
                    :errno nil :path (drm-device-path device)))
      (unwind-protect
           (let ((count (cffi:foreign-slot-value
                         properties '(:struct drm-mode-object-properties) 'count-props))
                 (ids (cffi:foreign-slot-value
                       properties '(:struct drm-mode-object-properties) 'props))
                 (prop-values (cffi:foreign-slot-value
                               properties '(:struct drm-mode-object-properties)
                               'prop-values)))
             (loop for index below count
                   collect (cons (cffi:mem-aref ids :uint32 index)
                                 (cffi:mem-aref prop-values :uint64 index))))
        (%drm-mode-free-object-properties properties)))))

(defun drm-property-table (device object-id &key (object-type +drm-mode-object-crtc+))
  "OBJECT-ID's properties as a list of (:NAME :ID :VALUE), read from the kernel once.

Cached on the device: the property set of an object is fixed for its lifetime, and
a frame that asked the kernel for a CRTC's property list would be a syscall per
property per frame, which is how a compositor spends 4% of a core on syscalls.

:VALUE is what the kernel says the property is *now*, which is what an immutable
property has to be read for: a plane's `type' is a number in an enum table, where
the number says which kind of plane this one is, and a name looked up from the enum
table would answer for whichever plane was asked about last."
  (let* ((cache (drm-device-property-cache device))
         ;; Keyed by the object *and* the type it was asked about: drmModeObject's
         ;; id space is shared, and asking for a plane's properties as if it were a
         ;; connector answers with the plane's list -- which the cache would then
         ;; hand to a caller that asked the right question.
         ;;
         ;; The key is a cons and the table is EQUAL.  That is not a detail: a fresh
         ;; cons is built per lookup and can never be EQL to a stored one, so an EQL
         ;; table would miss every time, keep a kernel read per property per frame,
         ;; and grow an entry per query.
         (key (cons object-id object-type)))
    (or (gethash key cache)
        (setf (gethash key cache)
              (loop for (id . value) in (drm-object-properties device object-id object-type)
                    for detail = (or (gethash id (drm-device-property-detail-cache device))
                                     (setf (gethash id (drm-device-property-detail-cache device))
                                           (drm-property-description device id)))
                    when detail
                      collect (list :name (getf detail :name)
                                    :id id
                                    :value value))))))

(defun drm-property-description (device property-id)
  "What PROPERTY-ID is: a plist of :ID, :NAME, :FLAGS and :ENUMS.

:ENUMS maps the property's names to its values -- `cursor' to 2, `ARGB8888' to a
fourcc -- so that a commit can be written in the kernel's words rather than in
numbers only one driver's header knows.  A property the kernel no longer has comes
back NIL, which is a hotplug between two calls and not an error."
  (let ((property (%drm-mode-get-property (device-fd device) property-id)))
    (when (cffi:null-pointer-p property)
      (return-from drm-property-description nil))
    (unwind-protect
         (flet ((slot (name)
                  (cffi:foreign-slot-value property '(:struct drm-mode-property) name)))
           (let ((count (slot 'count-enums))
                 (enums (slot 'enums)))
             (list :id property-id
                   :name (cffi:foreign-string-to-lisp
                          (cffi:foreign-slot-pointer property '(:struct drm-mode-property) 'name)
                          :max-chars 32)
                   :flags (slot 'flags)
                   :enums (loop for index below count
                                for entry = (cffi:mem-aptr
                                             enums '(:struct drm-mode-property-enum) index)
                                collect (cons
                                         (cffi:foreign-string-to-lisp
                                          (cffi:foreign-slot-pointer
                                           entry '(:struct drm-mode-property-enum) 'name)
                                          :max-chars 32)
                                         (cffi:foreign-slot-value
                                          entry '(:struct drm-mode-property-enum) 'value))))))
      (%drm-mode-free-property property))))

(defun drm-property-id (device object-id name &key (object-type +drm-mode-object-crtc+))
  "The id of property NAME on OBJECT-ID, or NIL when that object has no such property."
  (getf (find name (drm-property-table device object-id :object-type object-type)
              :key (lambda (entry) (getf entry :name)) :test #'string=)
        :id))

(defun drm-property-value (device object-id name &key (object-type +drm-mode-object-crtc+))
  "What OBJECT-ID's property NAME is set to now, or NIL when it has none."
  (getf (find name (drm-property-table device object-id :object-type object-type)
              :key (lambda (entry) (getf entry :name)) :test #'string=)
        :value))

;;; ---------------------------------------------------------------------------
;;; Property blobs: IN_FORMATS and what a plane will actually scan
;;; ---------------------------------------------------------------------------
;;
;; A plane that accepts a fourcc may not accept every layout that fourcc can be
;; stored in.  IN_FORMATS is the kernel's answer -- a blob of formats and, per
;; modifier, the subset of those formats it may be used with -- and the difference
;; matters for direct scanout: a GPU client hands over a tiled, compressed buffer whose
;; modifier is the only thing that says how to read it, and "XRGB8888 is supported"
;; would let a framebuffer be named that scans the wrong bytes.  Linear is one value
;; among many (DRM_FORMAT_MOD_LINEAR, 0), and DRM_FORMAT_MOD_INVALID means "no
;; modifier was given at all".

(defconstant +drm-format-mod-invalid+ #x00FFFFFFFFFFFFFF)

(defgeneric drm-property-blob-octets (device blob-id)
  (:documentation
   "BLOB-ID's bytes on DEVICE, or NIL when the kernel no longer has that blob.

A blob may be destroyed between the property read and this call -- a mode changed, a
plane re-created -- so NIL is an answer rather than an error.  A generic function
because it is a kernel read and a recording device has to be able to answer it."))

(defmethod drm-property-blob-octets ((device drm-device) blob-id)
  (when (and (integerp blob-id) (plusp blob-id))
    (let ((blob (%drm-mode-get-property-blob (device-fd device) blob-id)))
      (when (cffi:null-pointer-p blob)
        (return-from drm-property-blob-octets nil))
      (unwind-protect
           (let ((length (cffi:foreign-slot-value
                          blob '(:struct drm-mode-property-blob) 'length))
                 (data (cffi:foreign-slot-value
                        blob '(:struct drm-mode-property-blob) 'data)))
             (unless (or (cffi:null-pointer-p data) (zerop length))
               (let ((octets (make-array length :element-type '(unsigned-byte 8))))
                 (dotimes (index length octets)
                   (setf (aref octets index) (cffi:mem-aref data :uint8 index))))))
        (%drm-mode-free-property-blob blob)))))

(defun drm-blob-u32 (octets offset)
  "The little-endian 32-bit word at OFFSET; the blob is the kernel's own byte order."
  (if (> (+ offset 4) (length octets))
      0
      (logior (aref octets offset)
              (ash (aref octets (1+ offset)) 8)
              (ash (aref octets (+ offset 2)) 16)
              (ash (aref octets (+ offset 3)) 24))))

(defun drm-parse-in-formats (octets)
  "Parse an IN_FORMATS blob into (:VERSION :FLAGS :FORMATS :MODIFIERS).

:FORMATS is a list of fourcc values.  :MODIFIERS is a list of (MODIFIER . FORMATS),
where FORMATS is the subset of :FORMATS that modifier may be used with -- the blob
stores it as a 64-bit mask over the format table, and the entry's offset says where
that mask starts, which is how a driver with more than 64 formats describes itself.

Pure, so the awkward part (an offset into a mask) is a test rather than a hardware
run: a parser that read every mask from the start of the table would report a tiled
buffer as supported in the wrong format, and nothing on screen would say so."
  (labels ((u32 (offset) (drm-blob-u32 octets offset))
           (u64 (offset) (logior (u32 offset) (ash (u32 (+ offset 4)) 32))))
    (when (< (length octets) 24)
      (return-from drm-parse-in-formats nil))
    (let* ((version (u32 0))
           (flags (u32 4))
           (format-count (u32 8))
           (formats-offset (u32 12))
           (modifier-count (u32 16))
           (modifiers-offset (u32 20))
           (formats (loop for index below format-count
                          collect (u32 (+ formats-offset (* 4 index))))))
      (list :version version
            :flags flags
            :formats formats
            :modifiers
            (loop for index below modifier-count
                  for base = (+ modifiers-offset (* 24 index))
                  for mask = (u64 base)
                  for offset = (u32 (+ base 8))
                  for modifier = (u64 (+ base 16))
                  collect (cons modifier
                                (loop for bit below 64
                                      when (logbitp bit mask)
                                        collect (nth (+ offset bit) formats))))))))

(defgeneric drm-plane-in-formats (device plane-id)
  (:documentation
   "What PLANE-ID will scan: (values FORMATS MODIFIERS) as IN_FORMATS describes it.

NIL when the plane has no IN_FORMATS property, which a driver that does not do atomic
commits answers -- and then nothing here may assume a layout is supported.  A generic
function because it is a kernel read and a recording device has to be able to answer
it."))

(defmethod drm-plane-in-formats ((device drm-device) plane-id)
  (let ((blob-id (drm-property-value device plane-id "IN_FORMATS"
                                     :object-type +drm-mode-object-plane+)))
    (when blob-id
      (let ((parsed (drm-parse-in-formats
                     (drm-property-blob-octets device blob-id))))
        (when parsed
          (values (getf parsed :formats) (getf parsed :modifiers)))))))

(defun drm-format-supported-p (formats modifiers fourcc &optional modifier)
  "Whether FOURCC on MODIFIER is one of FORMATS/MODIFIERS as IN_FORMATS reported it.

Without MODIFIER the question is only about the format.  With one it is about the
pair, and DRM_FORMAT_MOD_INVALID in the table means the plane takes that format
without being told a layout -- which is what a dumb buffer is."
  (unless (member fourcc formats)
    (return-from drm-format-supported-p nil))
  (or (null modifier)
      (let ((entry (find modifier modifiers :key #'car :test #'=)))
        (or (and entry (member fourcc (cdr entry)))
            (let ((invalid (find +drm-format-mod-invalid+ modifiers
                                 :key #'car :test #'=)))
              (and invalid (member fourcc (cdr invalid))))))))

(defun drm-property-names (device object-id &key (object-type +drm-mode-object-crtc+))
  "Every property NAME on OBJECT-ID, in the kernel's order: what a gate reads."
  (mapcar (lambda (entry) (getf entry :name))
          (drm-property-table device object-id :object-type object-type)))

(defun drm-property-enum-value (device property-id name)
  "The value NAME means for PROPERTY-ID's enum, or NIL."
  (cdr (assoc name (getf (drm-property-description device property-id) :enums)
              :test #'string=)))

(defun drm-plane-type-keyword (value)
  "The kernel's plane-type number as :OVERLAY, :PRIMARY or :CURSOR.

Spelled out here, as DRM-CONNECTION-STATUS is: one place translates the encoding,
so that the value a property table offered can be checked against the word a
selection rule used."
  (case value
    (#.+plane-type-overlay+ :overlay)
    (#.+plane-type-primary+ :primary)
    (#.+plane-type-cursor+ :cursor)
    (t :unknown)))

(defstruct (drm-plane (:constructor %make-drm-plane))
  "One plane: what it is for, which CRTCs may drive it, and what it can sample.

TYPE comes from the plane's own `type' property (immutable, and the kernel's word
for it), not from its position in the list.  POSSIBLE-CRTCS is the mask over CRTC
*indices* in the resources array, the same encoding an encoder's possible mask uses
-- and the same index arithmetic, so DRM-PLANE-FOR-CRTC and DRM-CONNECTOR-CRTCS
answer the same question the same way."
  (id 0 :type (unsigned-byte 32))
  (type :unknown :type keyword)
  (possible-crtcs 0 :type (unsigned-byte 32))
  (formats '() :type list)
  (crtc-id 0 :type (unsigned-byte 32))
  (fb-id 0 :type (unsigned-byte 32)))

(defun drm-plane-description (device plane-id)
  "One plane as a DRM-PLANE, with its type read out of its property table."
  (let ((plane (%drm-mode-get-plane (device-fd device) plane-id)))
    (when (cffi:null-pointer-p plane)
      (return-from drm-plane-description nil))
    (unwind-protect
         (flet ((slot (name)
                  (cffi:foreign-slot-value plane '(:struct drm-mode-plane) name)))
           (let ((type (drm-property-value device plane-id "type"
                                           :object-type +drm-mode-object-plane+)))
             (%make-drm-plane
              :id plane-id
              :type (drm-plane-type-keyword (or type 0))
              :possible-crtcs (slot 'possible-crtcs)
              :formats (loop for index below (slot 'count-formats)
                             collect (cffi:mem-aref (slot 'formats) :uint32 index))
              :crtc-id (slot 'crtc-id)
              :fb-id (slot 'fb-id))))
      (%drm-mode-free-plane plane))))

(defun drm-planes (device)
  "Every plane DEVICE lists, with the types the kernel gave them.

Universal planes have to be switched on first, or the list is only the primary
planes and a cursor plane looks like a thing the card does not have."
  (let ((cached (drm-device-plane-cache device)))
    (or cached
        (progn
          (drm-client-cap device +client-cap-universal-planes+ 1)
          (let ((resources (%drm-mode-get-plane-resources (device-fd device))))
            (if (cffi:null-pointer-p resources)
                (drm-failed 'drm-mode-get-plane-resources
                            :errno nil :path (drm-device-path device))
                (let ((planes '()))
                  (unwind-protect
                       (let ((count (cffi:foreign-slot-value
                                     resources '(:struct drm-mode-plane-res) 'count-planes))
                             (ids (cffi:foreign-slot-value
                                   resources '(:struct drm-mode-plane-res) 'planes)))
                         (dotimes (index count)
                           (let ((plane (drm-plane-description
                                         device (cffi:mem-aref ids :uint32 index))))
                             (when plane (push plane planes)))))
                    (%drm-mode-free-plane-resources resources))
                  (setf planes (nreverse planes)
                        (drm-device-plane-cache device) planes))))))))

(defun drm-plane-for-crtc (device crtc-id type)
  "The first plane of TYPE that may drive CRTC-ID, or NIL when the card has none.

The mask is over the *index* of the CRTC in the resources array, which is the same
order DRM-INVENTORY keeps and the same rule DRM-CONNECTOR-CRTCS follows for
encoders: a mask is a set of positions, and a position is not an id."
  (let* ((inventory (drm-inventory device))
         (index (position crtc-id (mapcar #'drm-crtc-id (drm-inventory-crtcs inventory)))))
    (when index
      (find-if (lambda (plane)
                 (and (eq type (drm-plane-type plane))
                      (logbitp index (drm-plane-possible-crtcs plane))))
               (drm-planes device)))))

(defun drm-fixed-16-16 (value)
  "VALUE in 16.16 fixed point, as the low 32 bits a property value carries.

One function for the two kinds of number a plane takes: SRC_* are fixed point
inside the framebuffer, CRTC_X/Y are *signed* device pixels (a plane may hang off
the edge of the screen), and both travel in a uint64.  A negative X is two's
complement in its low 32 bits, which is why this masks rather than shifts twice."
  (logand #xFFFFFFFF (ash value 16)))

(defmacro with-atomic-request ((request device) &body body)
  "Run BODY with a fresh atomic request bound to REQUEST, freed when it ends.

A request is libdrm's, not the kernel's: it accumulates triples and marshals them
once at commit.  Freeing it here is the only thing that can leak."
  `(let ((,request (%drm-mode-atomic-alloc))
         (*atomic-commit-watching* t)
         (*atomic-commit-trail* '()))
     (when (cffi:null-pointer-p ,request)
       (drm-failed 'drm-mode-atomic-alloc :errno nil :path (drm-device-path ,device)))
     (unwind-protect (progn ,@body)
       (%drm-mode-atomic-free ,request))))

(defvar *atomic-commit-watching* nil
  "Whether the commit being built keeps a record of what it names.

A kernel that refuses an atomic commit answers EINVAL and nothing else, naming no
property and no value -- so the request is the only evidence there is, and a request is
exactly its list of (OBJECT-ID TYPE NAME VALUE) triples.  Recording is off by default
because building a frame is not a place to allocate a list nobody reads.")

(defvar *atomic-commit-trail* '()
  "The triples of the commit being built, newest first.  Meaningful only when watching.")

(defun note-atomic-property (object-id object-type property-name value)
  "Remember one property of the commit being built, when something is watching."
  (when *atomic-commit-watching*
    (push (list object-id object-type property-name value) *atomic-commit-trail*))
  value)

(defun format-atomic-commit-trail (trail)
  "The request as one line: '60/plane FB_ID=163 114/crtc ACTIVE=1 ...', oldest first."
  (format nil "~{~A ~}"
          (loop for (id type name value) in (reverse trail)
                collect (format nil "~D/~(~A~) ~A=~D" id type name value))))

(defun atomic-set (device request object-id object-type property-name value)
  "Add (OBJECT-ID, PROPERTY-NAME) = VALUE to REQUEST, for an object of OBJECT-TYPE.

Signals DRM-ERROR when the object has no such property: an atomic commit with a
zero where a property should be is a modeset the kernel would accept and a screen
that would not come on, and a refusal to try is the honest alternative.

The triple is also recorded on *ATOMIC-COMMIT-TRAIL* when something is watching, so a
commit the kernel refuses can say what it asked for."
  (note-atomic-property object-id object-type property-name value)
  (let ((property-id (drm-property-id device object-id property-name
                                      :object-type object-type)))
    (unless property-id
      (drm-failed (format nil "object ~D has no property ~A" object-id property-name)
                  :errno nil :path (drm-device-path device)))
    (when (minusp (%drm-mode-atomic-add-property request object-id property-id
                                                (logand #xFFFFFFFFFFFFFFFF value)))
      (drm-failed 'drm-mode-atomic-add-property :errno nil
                                                 :path (drm-device-path device))))
  value)

(defun atomic-set-connector (device request connector-id property-name value)
  (atomic-set device request connector-id +drm-mode-object-connector+
              property-name value))

(defun atomic-set-crtc (device request crtc-id property-name value)
  (atomic-set device request crtc-id +drm-mode-object-crtc+ property-name value))

(defun atomic-set-plane (device request plane-id property-name value)
  (atomic-set device request plane-id +drm-mode-object-plane+ property-name value))

(defun atomic-set-plane-rect (device request plane-id
                              &key src-x src-y src-width src-height
                                   crtc-x crtc-y crtc-width crtc-height)
  "Set a plane's two rectangles: source in pixels, destination in device pixels.

The property names are the kernel's; the conversion from pixels to fixed point is
DRM-FIXED-16-16's, and the destination stays in whole pixels because that is what
the hardware positions a plane in."
  (atomic-set-plane device request plane-id "SRC_X" (drm-fixed-16-16 src-x))
  (atomic-set-plane device request plane-id "SRC_Y" (drm-fixed-16-16 src-y))
  (atomic-set-plane device request plane-id "SRC_W" (drm-fixed-16-16 src-width))
  (atomic-set-plane device request plane-id "SRC_H" (drm-fixed-16-16 src-height))
  (atomic-set-plane device request plane-id "CRTC_X" crtc-x)
  (atomic-set-plane device request plane-id "CRTC_Y" crtc-y)
  (atomic-set-plane device request plane-id "CRTC_W" crtc-width)
  (atomic-set-plane device request plane-id "CRTC_H" crtc-height))

(defun drm-set-crtc-active (device crtc-id on-p)
  "Turn CRTC-ID's screen on (ON-P true) or off, and return the value it wrote.

DPMS in atomic form is the CRTC's ACTIVE property.  It is what the kernel's own legacy
connector DPMS handler sets (DRM-ATOMIC-CONNECTOR-COMMIT-DPMS writes crtc-state active),
and the connector's DPMS property is a compatibility shim that atomic drivers refuse
when userspace writes it directly -- a real card answered EINVAL to it, which left a
blank as a black frame and never switched the monitor off.

ACTIVE off keeps the CRTC enabled with its mode, framebuffer and plane, so nothing is
re-programmed and waking is one commit; the kernel promises that ACTIVE on always
succeeds.  The commit is allowed to be a modeset because an ACTIVE change is one, and it
names nothing else.  Signals DRM-ERROR when the card refuses."
  (let ((value (if on-p 1 0)))
    (with-atomic-request (request device)
      (atomic-set-crtc device request crtc-id "ACTIVE" value)
      (atomic-commit device request +atomic-allow-modeset+))
    value))

(defun atomic-commit (device request flags &key user-data)
  "Commit REQUEST.  Signals DRM-ERROR carrying the kernel's errno when it refuses.

FLAGS is a combination of +PAGE-FLIP-EVENT+, +ATOMIC-TEST-ONLY+,
+ATOMIC-NONBLOCK+ and +ATOMIC-ALLOW-MODESET+."
  (let ((result (%drm-mode-atomic-commit (device-fd device) request flags
                                        (cffi:make-pointer (or user-data 0)))))
    (when (minusp result)
      ;; EINVAL names nothing.  The trail names everything the request asked for, which
      ;; is the only evidence a refusal of this kind leaves.
      (when *atomic-commit-trail*
        (wayland.server:log-message
                         :warn "vt: the card refused an atomic commit (errno ~D); it named: ~A"
                         (result-errno result)
                         (format-atomic-commit-trail *atomic-commit-trail*)))
      (drm-failed 'drm-mode-atomic-commit
                  :errno (result-errno result) :path (drm-device-path device))))
  (values))

;;; ---------------------------------------------------------------------------
;;; Modesets and flips, atomically
;;; ---------------------------------------------------------------------------
;;
;; A modeset and a flip are the same operation at two sizes: one commit that names
;; what changes.  The difference that matters is that a modeset must be allowed to
;; change the CRTC's timing (ALLOW_MODESET) and a flip must not, so a flip that is
;; quietly a modeset fails here rather than flashing the screen.
;;
;; A modeset is tested before it is made.  TEST_ONLY runs the kernel's checks --
;; resources, formats, timing, voltage -- and changes nothing; the request is then
;; committed as it is, so "the test passed" and "the commit is the one that was
;; tested" are the same statement rather than two.

(defun drm-mode-blob (device mode)
  "Store MODE as a property blob on DEVICE and return its id.

A mode is 68 bytes of timing that the kernel wants by *reference*; the blob is that
reference.  The caller destroys it after the commit that used it, because the commit
takes its own reference."
  (cffi:with-foreign-object (blob :uint32)
    (cffi:with-foreign-object (mode-info '(:struct drm-mode-info))
      (setf (cffi:mem-ref blob :uint32) 0)
      (write-mode-info mode mode-info)
      (when (minusp (%drm-mode-create-property-blob
                     (device-fd device) mode-info
                     (cffi:foreign-type-size '(:struct drm-mode-info)) blob))
        (drm-failed 'drm-mode-create-property-blob
                    :errno (ffi:errno) :path (drm-device-path device)))
      (cffi:mem-ref blob :uint32))))

(defun drm-destroy-blob (device id)
  "Release a property blob.  Idempotent enough for an unwind-protect: a zero is not
a blob and is skipped rather than passed to the kernel."
  (when (and id (plusp id))
    (%drm-mode-destroy-property-blob (device-fd device) id))
  (values))

(defun drm-atomic-set-mode (device &key connector-id crtc-id plane-id framebuffer-id mode)
  "Program a screen atomically: the connector's CRTC, the CRTC's mode, and the
primary plane's framebuffer and rectangle, in one tested commit.

Signals DRM-ERROR carrying the kernel's errno when the test or the commit refuses;
DRM-OPEN-SCANOUT is where that becomes a fallback, and it is the only place that
should be allowed to make that decision."
  (with-atomic-request (request device)
    (let ((blob (drm-mode-blob device mode)))
      (unwind-protect
           (progn
             ;; The connector first: it is the object whose CRTC_ID says "this
             ;; socket shows that CRTC", and the kernel checks the plane's CRTC
             ;; against it during TEST_ONLY.
             (atomic-set-connector device request connector-id "CRTC_ID" crtc-id)
             (atomic-set-crtc device request crtc-id "ACTIVE" 1)
             (atomic-set-crtc device request crtc-id "MODE_ID" blob)
             (atomic-set-plane device request plane-id "CRTC_ID" crtc-id)
             (atomic-set-plane device request plane-id "FB_ID" framebuffer-id)
             (atomic-set-plane-rect device request plane-id
                                    :src-x 0 :src-y 0
                                    :src-width (drm-mode-hdisplay mode)
                                    :src-height (drm-mode-vdisplay mode)
                                    :crtc-x 0 :crtc-y 0
                                    :crtc-width (drm-mode-hdisplay mode)
                                    :crtc-height (drm-mode-vdisplay mode))
             (atomic-commit device request (+ +atomic-test-only+ +atomic-allow-modeset+))
             (atomic-commit device request +atomic-allow-modeset+))
        (drm-destroy-blob device blob)))
    (values)))

(defun drm-atomic-page-flip (device &key crtc-id plane-id framebuffer-id
                                    (timeout-ms 1000) async-p)
  "Flip the primary plane to FRAMEBUFFER-ID and wait for the display to retire it.

One property changes, which is what makes this a flip rather than a modeset: no
ALLOW_MODESET, so a request the kernel would have to reprogram the timing for is
refused instead of flashing the screen.  NONBLOCK because the wait is the next
line, and the event is asked for with the same counter the legacy flip uses, so
DRM-AWAIT-FLIP can tell this completion from an older one.  ASYNC-P adds the
driver's asynchronous-flip flag, which retires the flip without waiting for vblank
and is what tearing control asks for."
  (let ((user-data (incf (drm-device-flips device))))
    (with-atomic-request (request device)
      (atomic-set-plane device request plane-id "FB_ID" framebuffer-id)
      (atomic-commit device request
                     (+ +page-flip-event+ +atomic-nonblock+
                        (if async-p +page-flip-async+ 0))
                     :user-data user-data))
    (drm-await-flip device crtc-id :timeout-ms timeout-ms :user-data user-data)))

;;; ---------------------------------------------------------------------------
;;; Dumb buffers
;;; ---------------------------------------------------------------------------
;;
;; A dumb buffer is the only kind of framebuffer a card without a GPU driver (or
;; without EGL) needs: the kernel allocates a linear chunk of memory, hands back
;; a handle, a pitch and a size, and lets the caller mmap it.  Then the pixels
;; belong to this process to write with pixman, and a framebuffer object names that
;; memory so a CRTC can scan it out.
;;
;; Three resources, and the order they are released in is the contract:
;;
;;   the mapping   munmap, ours
;;   the fb id     RMFB, a name the CRTC may still be using
;;   the handle    DESTROY_DUMB, which frees the memory the fb pointed at
;;
;; Getting that order wrong is not a leak, it is a use-after-free the kernel has
;; to reject (or worse, does not).  DRM-DESTROY-DUMB does all three in that
;; order, which is why it exists rather than a set of independent calls.

(defclass dumb-buffer ()
  ((device :initarg :device :initform nil :reader dumb-buffer-device)
   (width :initarg :width :reader dumb-buffer-width)
   (height :initarg :height :reader dumb-buffer-height)
   (bits-per-pixel :initarg :bits-per-pixel :reader dumb-buffer-bits-per-pixel)
   ;; 24 for a scanout buffer (XRGB8888: the fourth byte is padding) and 32 for a
   ;; cursor (ARGB8888: the fourth byte is the pointer's transparency).  ADDFB takes
   ;; depth and bpp separately and the pair is what picks the format.
   (depth :initarg :depth :initform +dumb-buffer-depth+ :reader dumb-buffer-depth)
   (handle :initarg :handle :reader dumb-buffer-handle)
   (pitch :initarg :pitch :reader dumb-buffer-pitch)
   (size :initarg :size :reader dumb-buffer-size)
   (mapping :initform nil :accessor dumb-buffer-mapping)
   (framebuffer-id :initform nil :accessor dumb-buffer-framebuffer-id)
   ;; The dma-buf descriptor this buffer was exported as, if a GPU renderer asked for
   ;; one.  Opened once and closed when the buffer dies: reopening it every frame
   ;; would leak a descriptor per frame.
   (dmabuf-fd :initform nil :accessor dumb-buffer-dmabuf-fd))
  (:documentation
   "A linear 32-bit image the kernel allocated for us, its mapping, and the
framebuffer id that names it to a CRTC if one was made.

PITCH is the driver's answer, not WIDTH x 4: a driver may pad rows, and every
pixel access goes through PITCH for that reason.  SIZE is the driver's answer
too, and is never smaller than PITCH x HEIGHT."))

(defun dumb-buffer-mapped-p (buffer)
  (not (null (dumb-buffer-mapping buffer))))

(defun dumb-buffer-framebuffer-p (buffer)
  (not (null (dumb-buffer-framebuffer-id buffer))))

(defun dumb-buffer-minimum-size (buffer)
  "The bytes BUFFER must have to hold every pixel: pitch x height."
  (* (dumb-buffer-pitch buffer) (dumb-buffer-height buffer)))

(defun dumb-buffer-pointer (buffer)
  "The mapping, for a renderer to draw into."
  (or (dumb-buffer-mapping buffer)
      (error "dumb buffer ~Dx~D is not mapped" (dumb-buffer-width buffer) (dumb-buffer-height buffer))))

(defun dumb-buffer-pixel (buffer x y)
  "The ARGB8888 word at (X, Y) in BUFFER's mapping, read for tests and probes.

One pixel at a time through CFFI: this is not the render path, it is the thing a
probe checks the render path's output with."
  (let ((offset (+ (* y (dumb-buffer-pitch buffer)) (* x 4))))
    (logior (cffi:mem-aref (dumb-buffer-pointer buffer) :uint8 offset)
            (ash (cffi:mem-aref (dumb-buffer-pointer buffer) :uint8 (+ offset 1)) 8)
            (ash (cffi:mem-aref (dumb-buffer-pointer buffer) :uint8 (+ offset 2)) 16)
            (ash (cffi:mem-aref (dumb-buffer-pointer buffer) :uint8 (+ offset 3)) 24))))

(defun dumb-buffer-octets (buffer)
  "A fresh vector holding BUFFER's pixels: pitch x height octets from the start
of the mapping.

For probes and tests only: a frame's worth of pixels copied through CFFI one
byte at a time is exactly the thing the renderer exists to avoid."
  (ffi:mapped-octets (dumb-buffer-pointer buffer) 0 (dumb-buffer-minimum-size buffer)))

;;; ---------------------------------------------------------------------------
;;; Events
;;; ---------------------------------------------------------------------------
;;
;; A page flip is asynchronous: the ioctl queues it, and the kernel answers on the
;; same descriptor when the display has retired it.  What comes back is a byte
;; stream of fixed-size records -- an 8-byte header saying kind and size, then for
;; a flip or a vblank a 24-byte payload with the frame's sequence number and
;; timestamp.  Parsing is a pure function over octets, so the awkward cases
;; (several events in one read, an unknown kind, a record cut in half) are unit
;; tests rather than things discovered mid-flip.

(defun drm-event-type (code)
  "The kernel's drm_event type as a keyword: :vblank, :flip-complete, :other.

The numbers are spelled out here for the same reason DRM-CONNECTION-STATUS spells
out its own: this is the one place the encoding is translated."
  (case code
    (1 :vblank)
    (2 :flip-complete)
    (t :other)))

(defun parse-drm-events-from-pointer (pointer length)
  "Parse whole drm_event records from the LENGTH octets at POINTER.

Returns (values events consumed).  EVENTS is in arrival order, and CONSUMED is the
number of octets that formed whole records: a caller reading a stream keeps the
remaining tail for the next read instead of dropping it.  A record whose LENGTH is
smaller than its own header stops the parse -- otherwise a corrupt length is an
infinite loop."
  (let ((offset 0)
        (events '()))
    (loop
      (when (> (+ offset 8) length) (return))
      (let* ((start (cffi:inc-pointer pointer offset))
             (type (cffi:mem-ref start :uint32))
             (record-length (cffi:mem-ref (cffi:inc-pointer start 4) :uint32)))
        (when (or (< record-length 8) (> (+ offset record-length) length))
          (return))
        (let* ((kind (drm-event-type type))
               (complete (and (not (eq kind :other)) (>= record-length 32)))
               (event (if complete
                          (list :type kind
                                :length record-length
                                :user-data (cffi:mem-ref (cffi:inc-pointer start 8) :uint64)
                                :tv-sec (cffi:mem-ref (cffi:inc-pointer start 16) :uint32)
                                :tv-usec (cffi:mem-ref (cffi:inc-pointer start 20) :uint32)
                                :sequence (cffi:mem-ref (cffi:inc-pointer start 24) :uint32)
                                :crtc-id (cffi:mem-ref (cffi:inc-pointer start 28) :uint32))
                          (list :type kind :code type :length record-length))))
          (push event events)
          (incf offset record-length))))
    (values (nreverse events) offset)))

(defun parse-drm-events (octets &key (start 0) (end (length octets)))
  "Parse whole drm_event records from OCTETS[START:END]; see the pointer version."
  (cffi:with-pointer-to-vector-data (data octets)
    (parse-drm-events-from-pointer (cffi:inc-pointer data start) (- end start))))

;;; ---------------------------------------------------------------------------
;;; The kernel calls, as a protocol of generic functions
;;; ---------------------------------------------------------------------------
;;
;; Two layers, on purpose.  The generic functions below are the *only* place in
;; the project that calls these ioctls and this read, and each one is a single
;; call with its arguments in kernel order: CREATE_DUMB, MAP_DUMB plus mmap,
;; munmap, ADDFB, RMFB, DESTROY_DUMB, IS_MASTER, SET_MASTER, DROP_MASTER, SETCRTC,
;; PAGE_FLIP, and read(2) on the descriptor.  Everything above them -- DRM-CREATE-DUMB,
;; DRM-SET-MODE, DRM-PAGE-FLIP, DRM-OPEN-SCANOUT and the rest -- is the contract:
;; it checks arguments, records what it made, and releases things in the one order
;; that is safe.
;;
;; The split exists so that a unit test can stand in a recording device: it
;; overrides these and sees exactly the arguments and the order a real card would
;; have been given, without a card, a kernel, or root.  It is the Lisp equivalent of
;; the vtable wlroots builds these calls around.

(defgeneric drm-inventory (device &key probe)
  (:documentation
   "Enumerate DEVICE.  Returns a DRM-INVENTORY of Lisp values.

PROBE says whether the kernel may re-read each monitor's EDID.  It defaults to true --
the right answer for a caller about to program a screen -- and the hotplug poll passes
NIL, because a probe on this card costs up to 185 ms inside the compositor's loop."))

(defgeneric drm-claim-dumb (device width height bits-per-pixel)
  (:documentation
   "CREATE_DUMB: allocate WIDTH x HEIGHT at BITS-PER-PIXEL on DEVICE.

Returns three values: the kernel's GEM HANDLE, the PITCH in bytes and the SIZE in
bytes.  The memory is not mapped and no framebuffer names it yet."))

(defgeneric drm-map-dumb-memory (device handle size)
  (:documentation
   "MAP_DUMB followed by mmap: map HANDLE's SIZE bytes read-write.

Returns the foreign pointer the mapping starts at.  DRM-UNMAP-DUMB-MEMORY releases it."))

(defgeneric drm-unmap-dumb-memory (device buffer)
  (:documentation "munmap BUFFER's mapping."))

(defgeneric drm-allocate-framebuffer (device buffer)
  (:documentation
   "ADDFB: name BUFFER's memory to a CRTC.  Returns the framebuffer id the kernel
assigned."))

(defgeneric drm-release-framebuffer (device id)
  (:documentation "RMFB: drop the framebuffer ID.  The memory it named stays."))

(defgeneric drm-release-dumb (device handle)
  (:documentation "DESTROY_DUMB: frees the memory the handle names."))

(defgeneric drm-query-master (device)
  (:documentation
   "IS_MASTER: is DEVICE master right now?

A recording device answers from its own slot, which is why the contract asks rather
than calling DRM-IS-MASTER itself."))

(defgeneric drm-request-master (device)
  (:documentation
   "SET_MASTER.  A card another client is presenting on answers EBUSY, which is the
kernel's way of refusing to take the screen from it."))

(defgeneric drm-release-master (device)
  (:documentation "DROP_MASTER: give the card back."))

(defgeneric drm-program-crtc (device crtc-id framebuffer-id x y connector-ids mode)
  (:documentation
   "SETCRTC with CONNECTOR-IDS and MODE, which switches the CRTC on, or with neither,
which switches it off."))

(defgeneric drm-queue-page-flip (device crtc-id framebuffer-id user-data &key async-p)
  (:documentation
   "PAGE_FLIP, asking for the completion event.

Returns before the flip is retired: DRM-AWAIT-FLIP is what waits, and USER-DATA is
the stamp the completion carries back.  ASYNC-P adds PAGE_FLIP_ASYNC, the legacy
ioctl's flag for a tearable flip."))

(defgeneric drm-read-events (device &key timeout-ms)
  (:documentation
   "The next events the kernel has for DEVICE, as plists, or NIL after TIMEOUT-MS.

One read(2) can hold several events, so what is not consumed is kept on the device; a
partial record at the end of a read is kept as octets and prepended to the next one."))

(defgeneric drm-syncobj-timeline-supported-p (device)
  (:documentation
   "True when DEVICE's driver exports timeline synchronization objects.

Both DRM_CAP_SYNCOBJ and DRM_CAP_SYNCOBJ_TIMELINE must be set: linux-drm-syncobj
uses timeline points, which a binary-syncobj-only driver cannot honour."))

(defgeneric drm-syncobj-create (device &key signaled)
  (:documentation
   "Create a synchronization object on DEVICE and return its handle.

SIGNALED-P asks for the initial binary fence to be signalled, which is what a
gate or test wants for a timeline it will only read; a compositor's client
timelines arrive already made through DRM-SYNCOBJ-IMPORT-TIMELINE."))

(defgeneric drm-syncobj-export-fd (device handle)
  (:documentation
   "Return a new descriptor naming syncobj HANDLE on DEVICE, for a test or gate."))

(defgeneric drm-syncobj-import-timeline (device descriptor)
  (:documentation
   "Import DESCRIPTOR's DRM syncobj as a timeline handle on DEVICE.

Returns the handle number.  The descriptor is the client's and stays open; the
caller closes its own copy after this returns."))

(defgeneric drm-syncobj-destroy-timeline (device handle)
  (:documentation
   "Destroy syncobj HANDLE on DEVICE; returns true when the kernel took it."))

(defgeneric drm-syncobj-timeline-wait (device handle point &key timeout-ms)
  (:documentation
   "Wait until timeline HANDLE on DEVICE reaches POINT.

TIMEOUT-MS (default 1000) is a relative limit converted to the absolute monotonic
nanosecond deadline the kernel ioctl takes.  Returns true when the point is
reached and NIL when the deadline passes; other kernel refusals signal DRM-ERROR."))

(defgeneric drm-syncobj-timeline-signal (device handle point)
  (:documentation
   "Signal timeline POINT on HANDLE; returns true when the kernel took it."))

;;; ---------------------------------------------------------------------------
;;; The contract
;;; ---------------------------------------------------------------------------

(defun drm-create-dumb (device width height
                        &key (bits-per-pixel +dumb-buffer-bits-per-pixel+)
                          (depth +dumb-buffer-depth+))
  "Ask DEVICE for a WIDTH x HEIGHT linear buffer: unmapped, and with no
framebuffer id yet.

The driver chooses the pitch, and a pitch below WIDTH x 4 is refused here rather
than trusted: every pixel access multiplies by it, so a driver answering with a
narrower pitch would make each row write over the previous one."
  (unless (and (plusp width) (plusp height))
    (error "a dumb buffer needs a positive size, got ~Dx~D" width height))
  (multiple-value-bind (handle pitch size) (drm-claim-dumb device width height bits-per-pixel)
    (when (< pitch (* width 4))
      (error "the driver answered a ~D-byte pitch for a ~D-pixel-wide buffer" pitch width))
    (make-instance 'dumb-buffer
                   :device device
                   :width width
                   :height height
                   :bits-per-pixel bits-per-pixel
                   :depth depth
                   :handle handle
                   :pitch pitch
                   :size (max size (* pitch height)))))

(defun drm-map-dumb (device buffer)
  "Map BUFFER read-write.  Idempotent: mapping a mapped buffer returns it."
  (unless (dumb-buffer-mapped-p buffer)
    (setf (dumb-buffer-mapping buffer)
          (drm-map-dumb-memory device (dumb-buffer-handle buffer) (dumb-buffer-size buffer))))
  buffer)

(defun drm-unmap-dumb (device buffer)
  "Unmap BUFFER if it is mapped.  Idempotent."
  (when (dumb-buffer-mapped-p buffer)
    (drm-unmap-dumb-memory device buffer)
    (setf (dumb-buffer-mapping buffer) nil))
  buffer)

(defconstant +drm-cloexec+ 2)
(defconstant +drm-rdwr+ 2)

(defun drm-export-dmabuf (device buffer)
  "BUFFER's memory as a dma-buf file descriptor, opened once and remembered.

A scanout buffer the GPU renders into has to be *the same memory* the CRTC scans, so
the renderer imports this descriptor rather than a copy; the descriptor is close-on-exec
so a forked client cannot inherit a handle into the compositor's framebuffer budget.
The caller must not close it -- DRM-DESTROY-DUMB does, in the right order."
  (or (dumb-buffer-dmabuf-fd buffer)
      (cffi:with-foreign-object (fd :int)
        (when (minusp (%drm-prime-handle-to-fd (device-fd device)
                                               (dumb-buffer-handle buffer)
                                               (logior +drm-cloexec+ +drm-rdwr+)
                                               fd))
          (drm-failed 'drmPrimeHandleToFD))
        (let ((descriptor (cffi:mem-ref fd :int)))
          (when (minusp descriptor)
            (drm-failed 'drmPrimeHandleToFD))
          (setf (dumb-buffer-dmabuf-fd buffer) descriptor)))))

(defgeneric drm-import-dmabuf (device descriptor)
  (:documentation
   "DESCRIPTOR as a GEM handle on DEVICE: the import direction of DRM-EXPORT-DMABUF.

The handle names the *same memory*, so a framebuffer over it scans the pixels the
exporting process drew, with no copy -- which is what a client's buffer needs before it
can go to a plane at all (direct scanout).  Importing a descriptor this device exported
may name the same GEM object and hand back the same handle number, so a caller must
compare before releasing: closing a handle it shares with a scanout buffer it still
needs empties that buffer (DRM-RELEASE-DMABUF-IMPORT).  A generic function because it
is a kernel call and a recording device has to be able to answer it."))

(defmethod drm-import-dmabuf ((device drm-device) descriptor)
  (cffi:with-foreign-object (handle :uint32)
    (setf (cffi:mem-ref handle :uint32) 0)
    (when (minusp (%drm-prime-fd-to-handle (device-fd device) descriptor handle))
      (drm-failed 'drmPrimeFDToHandle :path (drm-device-path device)))
    (cffi:mem-ref handle :uint32)))

(defgeneric drm-release-dmabuf-import (device handle)
  (:documentation
   "Drop an imported handle.  Not the buffer it names and not the descriptor it came
from: three references to one allocation, released separately."))

(defmethod drm-release-dmabuf-import ((device drm-device) handle)
  (when (and (integerp handle) (plusp handle))
    (when (minusp (%drm-close-buffer-handle (device-fd device) handle))
      (drm-failed 'drmCloseBufferHandle :path (drm-device-path device))))
  handle)

;;; ---------------------------------------------------------------------------
;;; DRM synchronization objects
;;; ---------------------------------------------------------------------------

(defmethod drm-syncobj-timeline-supported-p ((device drm-device))
  "True when DEVICE advertises both syncobjs and timeline syncobjs."
  (and (drm-device-open-p device)
       (let ((fd (drm-device-fd device)))
         (and (plusp (capability fd +cap-syncobj+))
              (plusp (capability fd +cap-syncobj-timeline+))))))

(defmethod drm-syncobj-create ((device drm-device) &key signaled)
  "Create a syncobj on DEVICE and return its handle."
  (cffi:with-foreign-object (handle :uint32)
    (setf (cffi:mem-ref handle :uint32) 0)
    (let ((result (%drm-syncobj-create (device-fd device)
                                       (if signaled 1 0) handle)))
      (when (minusp result)
        (drm-failed 'drmSyncobjCreate :errno (result-errno result)
                                     :path (drm-device-path device))))
    (cffi:mem-ref handle :uint32)))

(defmethod drm-syncobj-export-fd ((device drm-device) handle)
  "Return a descriptor naming syncobj HANDLE on DEVICE."
  (cffi:with-foreign-object (fd :int)
    (setf (cffi:mem-ref fd :int) -1)
    (let ((result (%drm-syncobj-handle-to-fd (device-fd device) handle fd)))
      (when (minusp result)
        (drm-failed 'drmSyncobjHandleToFD :errno (result-errno result)
                                           :path (drm-device-path device))))
    (cffi:mem-ref fd :int)))

(defmethod drm-syncobj-import-timeline ((device drm-device) descriptor)
  "Import DESCRIPTOR as a timeline syncobj handle on DEVICE."
  (cffi:with-foreign-object (handle :uint32)
    (setf (cffi:mem-ref handle :uint32) 0)
    (let ((result (%drm-syncobj-fd-to-handle (device-fd device) descriptor handle)))
      (when (minusp result)
        (drm-failed 'drmSyncobjFDToHandle :errno (result-errno result)
                                          :path (drm-device-path device))))
    (cffi:mem-ref handle :uint32)))

(defmethod drm-syncobj-destroy-timeline ((device drm-device) handle)
  "Destroy syncobj HANDLE on DEVICE."
  (let ((result (%drm-syncobj-destroy (device-fd device) handle)))
    (when (minusp result)
      (drm-failed 'drmSyncobjDestroy :errno (result-errno result)
                                     :path (drm-device-path device))))
  t)

(defun drm-syncobj-timeout-nsec (timeout-ms)
  "The absolute CLOCK_MONOTONIC nanosecond deadline TIMEOUT-MS from now.

DRM_IOCTL_SYNCOBJ_TIMELINE_WAIT's timeout is absolute, not relative: a small
relative value like 1000 lands in the past and is refused as EINVAL instead of
waiting.  The conversion is one pure function so the unit tests can pin that."
  (round (+ (* (ffi:monotonic-seconds) 1d9)
            (* timeout-ms 1d6))))

(defmethod drm-syncobj-timeline-wait ((device drm-device) handle point
                                      &key (timeout-ms 1000))
  "Wait for HANDLE to reach POINT, up to TIMEOUT-MS; true when reached."
  (cffi:with-foreign-objects ((handles :uint32) (points :uint64)
                              (first :uint32))
    (setf (cffi:mem-ref handles :uint32) handle
          (cffi:mem-ref points :uint64) point
          (cffi:mem-ref first :uint32) 0)
    (let* ((deadline (drm-syncobj-timeout-nsec timeout-ms))
           (result (%drm-syncobj-timeline-wait (device-fd device)
                                               handles points 1 deadline 0 first)))
      (cond
        ((zerop result) t)
        ((= (result-errno result) +drm-etimedout+) nil)
        (t (drm-failed 'drmSyncobjTimelineWait :errno (result-errno result)
                                                 :path (drm-device-path device)))))))

(defmethod drm-syncobj-timeline-signal ((device drm-device) handle point)
  "Signal timeline POINT on HANDLE; true when the kernel took it."
  (cffi:with-foreign-objects ((handles :uint32) (points :uint64))
    (setf (cffi:mem-ref handles :uint32) handle
          (cffi:mem-ref points :uint64) point)
    (let ((result (%drm-syncobj-timeline-signal (device-fd device)
                                                handles points 1)))
      (when (minusp result)
        (drm-failed 'drmSyncobjTimelineSignal :errno (result-errno result)
                                               :path (drm-device-path device))))
    t))

(defgeneric drm-add-framebuffer2 (device &key width height fourcc handle pitch offset modifier)
  (:documentation
   "Name HANDLE's memory to a CRTC with a FORMAT and, when given, a MODIFIER.

The legacy ADDFB takes a depth and a bits-per-pixel; this takes the fourcc the client
actually produced and the layout its modifier describes, which is the only way a tiled
or compressed buffer is scanned as the pixels it holds rather than as their bytes in
another order.  OFFSET is where the image starts in the buffer, because a client may
export a plane of a larger allocation.  A generic function so a recording device can
count framebuffers without a card."))

(defmethod drm-add-framebuffer2 ((device drm-device) &key width height fourcc handle pitch
                                              (offset 0) modifier)
  (cffi:with-foreign-objects ((handles :uint32 4) (pitches :uint32 4)
                              (offsets :uint32 4) (id :uint32))
    (dotimes (plane 4)
      (setf (cffi:mem-aref handles :uint32 plane) 0
            (cffi:mem-aref pitches :uint32 plane) 0
            (cffi:mem-aref offsets :uint32 plane) 0))
    (setf (cffi:mem-aref handles :uint32 0) handle
          (cffi:mem-aref pitches :uint32 0) pitch
          (cffi:mem-aref offsets :uint32 0) offset
          (cffi:mem-ref id :uint32) 0)
    (let ((result
            (if modifier
                (cffi:with-foreign-object (modifiers :uint64 4)
                  (dotimes (plane 4)
                    (setf (cffi:mem-aref modifiers :uint64 plane) 0))
                  (setf (cffi:mem-aref modifiers :uint64 0) modifier)
                  (%drm-mode-add-fb2-with-modifiers
                   (device-fd device) width height fourcc
                   handles pitches offsets modifiers id
                   (drm-fb2-flags modifier)))
                (%drm-mode-add-fb2 (device-fd device) width height fourcc
                                   handles pitches offsets id
                                   +drm-mode-fb2-flags-none+))))
      (when (minusp result)
        (drm-failed (if modifier 'drmModeAddFB2WithModifiers 'drmModeAddFB2)
                    :path (drm-device-path device)))
      (cffi:mem-ref id :uint32))))

(defun drm-unexport-dmabuf (buffer)
  "Close BUFFER's dma-buf descriptor, if it has one.  Idempotent."
  (let ((fd (dumb-buffer-dmabuf-fd buffer)))
    (when fd
      (ffi:close-fd fd)
      (setf (dumb-buffer-dmabuf-fd buffer) nil)))
  buffer)

(defun dumb-buffer-fourcc (buffer)
  "The DRM fourcc BUFFER's pixels are in, which its depth chose.

The kernel's dumb-buffer interface takes a depth and a bits-per-pixel and no
format: 24/32 is XRGB8888 (the alpha byte is padding, which is what a scanout
buffer wants) and 32/32 is ARGB8888 (the alpha byte means something, which is what
a cursor wants)."
  (if (= 32 (dumb-buffer-depth buffer))
      #x34325241                                ; DRM_FORMAT_ARGB8888, "AR24"
      #x34325258))                              ; DRM_FORMAT_XRGB8888, "XR24"

(defun drm-add-framebuffer (device buffer)
  "Name BUFFER's memory to a CRTC.  Returns the framebuffer id, which is also
recorded on the buffer so that DRM-DESTROY-DUMB can release it first."
  (unless (dumb-buffer-framebuffer-p buffer)
    (setf (dumb-buffer-framebuffer-id buffer) (drm-allocate-framebuffer device buffer)))
  (dumb-buffer-framebuffer-id buffer))

(defun drm-remove-framebuffer (device buffer)
  "Drop BUFFER's framebuffer id if it has one.  Idempotent."
  (when (dumb-buffer-framebuffer-p buffer)
    (drm-release-framebuffer device (dumb-buffer-framebuffer-id buffer))
    (setf (dumb-buffer-framebuffer-id buffer) nil))
  buffer)

(defun drm-destroy-dumb (device buffer)
  "Release BUFFER, in the order KMS requires: the framebuffer that names the
memory, then the mapping, then the memory itself.

A framebuffer left behind would keep the memory alive after DESTROY_DUMB (a leak
the driver may only report at close), and a mapping left behind would be a
SIGBUS waiting for the next render."
  (drm-remove-framebuffer device buffer)
  (drm-unexport-dmabuf buffer)
  (drm-unmap-dumb device buffer)
  (drm-release-dumb device (dumb-buffer-handle buffer))
  (values))

;;; ---------------------------------------------------------------------------
;;; Master, and the state that has to be given back
;;; ---------------------------------------------------------------------------
;;
;; A program that sets a mode is a program that took the screen, and taking the
;; screen obliges it to put back what it found.  DRM-OPEN-SCANOUT reads the CRTC's
;; state before it changes it and DRM-CLOSE-SCANOUT writes that state back before
;; it releases a single buffer: a framebuffer still on screen cannot be removed
;; (the kernel answers EBUSY), and one that is removed while scanned out would be
;; a screen showing freed memory.

(defun drm-refresh-master (device)
  "What DRM-TAKE-MASTER and DRM-DROP-MASTER recorded about DEVICE; the kernel is not
asked.

There is no side-effect-free way to ask: the kernel has no `am I master' ioctl, and
libdrm's drmIsMaster tries to take master.  So the state is what taking and dropping
the master recorded -- which is also the only thing closing a scanout needs to know,
and the reason a refused SET MASTER is not an error this function can hide."
  (drm-device-master-p device))

(defun drm-take-master (device)
  "Ask the kernel to make DEVICE's descriptor master, and record its answer.

Signals DRM-ERROR with the ioctl's own errno when it refuses: EBUSY when another
client holds the card, EACCES when this descriptor was never granted the right -- a
seat hands out a descriptor, not the right, and logind is the one that grants it (or
does not).  T means the kernel agreed.

The record is the kernel's answer and nothing else, which is why DRM-REFRESH-MASTER
is not called here: it would ask libdrm's drmIsMaster, and that is a SET MASTER call in
disguise, so the `answer' could be yes for a card that had just refused."
  (drm-request-master device)
  (setf (drm-device-master-p device) t)
  t)

(defun drm-drop-master (device)
  "Give DEVICE back, and record that it was given back.  Idempotent.

The record is cleared only after the kernel accepted the drop, so a drop that failed
leaves the device marked master -- which is the truth."
  (when (drm-device-master-p device)
    (drm-release-master device)
    (setf (drm-device-master-p device) nil))
  (values))

(defun drm-crtc-connectors (inventory crtc-id)
  "The connector ids currently driven through CRTC-ID.

SETCRTC with a mode and *no* connectors is EINVAL -- the kernel will not put a
timing on a CRTC without being told what it feeds -- so a restore has to name the
connectors again, and this is what names them: every connector whose attached
encoder says it is feeding this CRTC."
  (loop for connector in (drm-inventory-connectors inventory)
        for encoder = (drm-inventory-encoder inventory
                                             (drm-connector-encoder-id connector))
        when (and encoder (= crtc-id (drm-encoder-crtc-id encoder)))
          collect (drm-connector-id connector)))

(defun drm-crtc-state (device crtc-id)
  "What CRTC-ID is doing right now, as a fresh DRM-CRTC.

Read through the same enumeration a probe uses, so the state a scanout saves and
the state a probe prints are the same kind of value: the framebuffer that was on
screen and the mode it was programmed with, which is all SETCRTC needs to restore
it."
  (let ((crtc (drm-inventory-crtc (drm-inventory device) crtc-id)))
    (unless crtc
      (error "the card has no CRTC ~D" crtc-id))
    crtc))

(defun drm-set-mode (device crtc-id connector framebuffer-id &key mode)
  "Program CRTC-ID with FRAMEBUFFER-ID and the mode MODE (the connector's choice
when MODE is NIL), driven through CONNECTOR.  Returns the mode it used."
  (let ((mode (or mode (drm-pick-mode connector))))
    (unless mode
      (error "connector ~A has no modes to set" (drm-connector-name connector)))
    (drm-program-crtc device crtc-id framebuffer-id 0 0
                      (list (drm-connector-id connector)) mode)
    mode))

(defun drm-restore-crtc (device state &key connector-ids)
  "Put CRTC-ID back the way DRM-CRTC-STATE found it, driven through CONNECTOR-IDS.

Both branches are real and only one of them takes connectors:

  * a saved state with a framebuffer is a CRTC that was showing something, and
    restoring it needs the connectors it was showing it through -- SETCRTC with a
    mode and an empty connector list is EINVAL, measured on vkms;
  * a saved state with no framebuffer is a CRTC that was off, and restoring it
    means switching it off: no framebuffer, no connectors, no mode.

A state that is inconsistent -- a mode with no framebuffer -- is restored as off,
because that is the nearest legal state to it and the kernel will not accept the
combination that was read."
  (let* ((buffer-id (drm-crtc-buffer-id state))
         ;; A saved framebuffer the card no longer lists is a state that cannot be
         ;; put back: the memory belonged to a process that is gone (a crash, a killed
         ;; session), the kernel freed it with the descriptor, and SETCRTC with a dead
         ;; id is EINVAL.  Measured on vkms: a session killed mid-frame leaves the
         ;; CRTC naming a framebuffer that no longer exists, and the next session's
         ;; restore would fail on it.  Such a CRTC is restored as off, the same answer
         ;; an inconsistent state gets and for the same reason -- there is nothing
         ;; left to show.
         (live-p (or (zerop buffer-id)
                     (member buffer-id
                             (drm-inventory-framebuffers (drm-inventory device)))))
         (mode (and (drm-crtc-mode-valid-p state) (drm-crtc-mode state))))
    (if (and live-p (plusp buffer-id) connector-ids)
        (drm-program-crtc device (drm-crtc-id state) buffer-id
                          (drm-crtc-x state) (drm-crtc-y state)
                          connector-ids mode)
        (drm-program-crtc device (drm-crtc-id state) 0 0 0 '() nil))
    state))

;;; ---------------------------------------------------------------------------
;;; Flips, and waiting for them
;;; ---------------------------------------------------------------------------
;;
;; PAGE_FLIP queues a flip and returns; the display retires it at the next vblank
;; and the kernel then writes a completion event.  Waiting for that event is what
;; makes double buffering honest: the buffer just replaced is not drawn into again
;; until the display has stopped reading it.

(defun drm-next-event (device &key (timeout-ms -1))
  "The next single event, or NIL after TIMEOUT-MS.

One read can deliver several events; the ones this call does not hand out stay on
the device for the next call, so waiting for one event never throws the others
away."
  (let ((queued (drm-device-events device)))
    (if queued
        (pop (drm-device-events device))
        (let ((events (drm-read-events device :timeout-ms timeout-ms)))
          (when events
            (setf (drm-device-events device) (rest events))
            (first events))))))

(defun drm-await-flip (device crtc-id &key (timeout-ms 1000) user-data)
  "Wait for the completion of the flip queued for CRTC-ID.

Signals DRM-ERROR (with no errno: nothing failed, time passed) after TIMEOUT-MS.
Events for other CRTCs are skipped and stay on the device: they were never ours
to consume.

When USER-DATA is given, a completion for this CRTC that does not carry it is an
*older* flip's, and satisfying this wait with it would be answering
`the display has retired my frame' about a frame it has not shown yet.  DRM-PAGE-FLIP always
gives it: the counter it stamps on each flip is the only thing that tells two
completions for the same CRTC apart, and a caller that gets the wrong one flips
the next frame into the buffer the display is still reading -- a tear."
  (let ((deadline (and timeout-ms (+ (ffi:monotonic-seconds) (/ timeout-ms 1000)))))
    (loop
      (let ((remaining (if deadline
                           (max 0 (round (* 1000 (- deadline (ffi:monotonic-seconds)))))
                           -1)))
        (let ((event (drm-next-event device :timeout-ms remaining)))
          (cond ((null event)
                 (when (or (null deadline) (<= deadline (ffi:monotonic-seconds)))
                   (error 'drm-error :operation :await-flip :errno nil
                                      :path (drm-device-path device))))
                ((and (eq :flip-complete (getf event :type))
                      (= crtc-id (getf event :crtc-id))
                      (or (null user-data)
                          (= user-data (getf event :user-data))))
                 (return event))
                ;; A completion for another CRTC, or for a flip this wait did not
                ;; ask about: dropped, and the wait goes on.  Keeping it would only
                ;; hand it to the next caller, which would be no less wrong.
                (t nil)))))))

(defun drm-page-flip (device crtc-id framebuffer-id &key (timeout-ms 1000) async-p)
  "Queue a flip of CRTC-ID to FRAMEBUFFER-ID, wait for it to be retired, and return
the completion event: :SEQUENCE, :TV-SEC, :TV-USEC, :CRTC-ID and :USER-DATA.

The user-data is a per-device flip counter, so the event can be told apart from
somebody else's and the sequence numbers a caller sees can be checked for being
the kernel's and not ours.  ASYNC-P asks for an asynchronous flip, which the
completion still retires and this wait still catches."
  (let ((user-data (incf (drm-device-flips device))))
    (if async-p
        (drm-queue-page-flip device crtc-id framebuffer-id user-data :async-p t)
        (drm-queue-page-flip device crtc-id framebuffer-id user-data))
    (drm-await-flip device crtc-id :timeout-ms timeout-ms :user-data user-data)))

;;; ---------------------------------------------------------------------------
;;; A scanout: a CRTC taken, two frames, and the state to give back
;;; ---------------------------------------------------------------------------
;;
;; The unit a compositor scans out with.  It owns the things that have to be
;; released in the right order -- master, the buffers, the CRTC's previous state --
;; and it owns them for exactly as long as it is open, so giving the screen back is
;; closing it and not a checklist a caller has to remember.
;;
;; Two buffers, not one: a single framebuffer can only be redrawn while the
;; display is not reading it, which is the tear double buffering exists to avoid.

(defun drm-virtual-driver-p (name)
  "Is NAME a DRM driver whose scanout reaches no physical display?

vkms is the kernel's virtual KMS: a card with a connector, modes, flips and
vblank, and no screen on the other end.  It is the only card this project's gate
and demo will take master from without being told to; a real driver is a person's
decision, because taking it takes their screen."
  (member (string-downcase (or name "")) '("vkms") :test #'string=))

(defun drm-connector-crtcs (inventory connector)
  "The CRTC ids CONNECTOR can be driven by, from its encoders' possible-CRTC masks.

The mask is over the *index* of a CRTC in the resources array, which is the order
DRM-INVENTORY keeps, so the index is what makes the mask mean an id."
  (let ((crtcs (coerce (drm-inventory-crtcs inventory) 'vector))
        (ids '()))
    (dolist (encoder-id (drm-connector-encoders connector))
      (let ((encoder (drm-inventory-encoder inventory encoder-id)))
        (when encoder
          (loop for index below (length crtcs)
                when (logbitp index (drm-encoder-possible-crtcs encoder))
                  do (pushnew (drm-crtc-id (aref crtcs index)) ids)))))
    (nreverse ids)))

(defun drm-connector-current-crtc (inventory connector)
  "The CRTC CONNECTOR is attached to now, or NIL when it is attached to none.

Read through the connector's encoder, which is the only object that says which CRTC a
connector is wired to."
  (let* ((encoder-id (drm-connector-encoder-id connector))
         (encoder (and encoder-id
                       (find encoder-id (drm-inventory-encoders inventory)
                             :key #'drm-encoder-id)))
         (crtc-id (and encoder (drm-encoder-crtc-id encoder))))
    (and crtc-id (plusp crtc-id) crtc-id)))

(defun drm-scanout-crtc (inventory connector &key crtc-id)
  "The CRTC to program for CONNECTOR: CRTC-ID when given, otherwise the screen the
connector is already on, otherwise a CRTC that is currently off, otherwise the first
one this connector's encoders allow.

The screen the connector is already on wins over an idle CRTC, and it is not a theft:
a connector's encoder names the CRTC that drives it, so that CRTC is *this* screen.
Leaving it to program a second one strands the first, and a modeset that moves a
connector away while its old CRTC stays active is an inconsistent atomic state, which
one card refuses with EINVAL.  Programming the connector's own CRTC avoids that.  With
several outputs each connector takes its own CRTC this way; a connector attached to none
still gets an idle one, because then there is nothing of its own to take."
  (let* ((possible (or (drm-connector-crtcs inventory connector)
                       (mapcar #'drm-crtc-id (drm-inventory-crtcs inventory)))))
    (when crtc-id
      (unless (member crtc-id possible)
        (error "CRTC ~D cannot drive connector ~A (possible: ~{~D~^, ~})"
               crtc-id (drm-connector-name connector) possible))
      (return-from drm-scanout-crtc crtc-id))
    (let ((current (drm-connector-current-crtc inventory connector)))
      (when (and current (member current possible))
        (return-from drm-scanout-crtc current)))
    (or (loop for id in possible
              for crtc = (drm-inventory-crtc inventory id)
              when (and crtc (zerop (drm-crtc-buffer-id crtc)))
                return id)
        (first possible)
        (error "the card has no CRTC to program"))))

(defclass drm-scanout ()
  ((device :initarg :device :reader drm-scanout-device)
   (crtc-id :initarg :crtc-id :reader drm-scanout-crtc-id)
   (connector :initarg :connector :reader drm-scanout-connector)
   (mode :initarg :mode :reader drm-scanout-mode)
   (buffers :initarg :buffers :reader drm-scanout-buffers)   ; a vector, one per frame
   (saved-state :initarg :saved-state :reader drm-scanout-saved-state)
   (saved-connectors :initarg :saved-connectors :initform '()
                     :reader drm-scanout-saved-connectors)
   (front :initform 0 :accessor drm-scanout-front)
   (frames :initform 0 :accessor drm-scanout-frames)
   ;; Which way the screen is programmed: atomic or the legacy SETCRTC and
   ;; PAGE_FLIP.  ATOMIC-P is the answer this scanout is using, and ATOMIC-NOTE says
   ;; why when it is NIL -- the driver's lack of the capability, or the condition a
   ;; test commit raised.  A fallback nobody can read is a bug with a workaround.
   (atomic-p :initarg :atomic-p :initform nil :accessor drm-scanout-atomic-p)
   (atomic-note :initarg :atomic-note :initform nil :reader drm-scanout-atomic-note)
   ;; The CRTC's primary plane, when the atomic path found one.
   (plane :initarg :plane :initform nil :accessor drm-scanout-plane)
   ;; What that plane will scan, read once at open: the formats it takes and,
   ;; per modifier, which of those formats.  NIL on the legacy path, where there is no
   ;; plane to ask -- and then direct scanout is not offered, because what would be
   ;; promised to a client is a layout nobody described.
   (in-formats :initarg :in-formats :initform nil :accessor drm-scanout-in-formats)
   (modifiers :initarg :modifiers :initform nil :accessor drm-scanout-modifiers)
   ;; The CRTC's cursor plane and what draws the pointer on it.
   (cursor-plane :initarg :cursor-plane :initform nil :reader drm-scanout-cursor-plane)
   (cursor-buffer :initform nil :accessor drm-scanout-cursor-buffer)
   ;; The largest square picture this plane takes, read from the driver's own
   ;; capability once at open: the ladder a pointer's picture is chosen from.  A slot
   ;; because the question is asked per pointer change, and an ioctl per pointer
   ;; change is a syscall per motion for an answer that cannot change.
   (cursor-picture-max :initarg :cursor-picture-max :initform nil
                       :accessor drm-scanout-cursor-picture-max)
   ;; Evidence for the frame log and the gate: how many times the plane was given a
   ;; new picture, how many times it was moved, and whether it is showing.
   (cursor-uploads :initform 0 :accessor drm-scanout-cursor-uploads)
   (cursor-moves :initform 0 :accessor drm-scanout-cursor-moves)
   (cursor-shown-p :initform nil :accessor drm-scanout-cursor-shown-p)
   ;; Whether the bisection of a refused cursor commit has been asked already:
   ;; one probe per scanout, because the refusal repeats per frame and the answer
   ;; cannot change.
   (cursor-probed-p :initform nil :accessor drm-scanout-cursor-probed-p)
   ;; The largest image written into the cursor buffer, in pixels: what the buffer
   ;; holds, which is what decides whether a whole-buffer commit shows the pointer at
   ;; the size the caller asked for.  A slot rather than a local because the upload and
   ;; the commit are two calls with a frame between them.
   (cursor-written-width :initform 0 :accessor drm-scanout-cursor-written-width)
   (cursor-written-height :initform 0 :accessor drm-scanout-cursor-written-height)
   (cursor-cleared-p :initform nil :accessor drm-scanout-cursor-cleared-p)
   ;; How many times the buffer had to be cleared, and why: once when it is first
   ;; written and once whenever the picture shrinks.  A count rather than a flag because
   ;; "the tail was cleared" and "the buffer was made ready" are different facts.
   (cursor-clears :initform 0 :accessor drm-scanout-cursor-clears)
   ;; How many times the plane's buffer was replaced because the pointer needed a
   ;; different picture size.  Right-sizing a pointer is only a saving if it does not
   ;; churn, so the number is in the statistics line and a run is the evidence.
   (cursor-buffer-changes :initform 0 :accessor drm-scanout-cursor-buffer-changes)
   ;; What the last cursor commit cost, the most any commit cost, and how many of them
   ;; the card made the compositor wait for.  A blocking atomic commit finishes at the
   ;; vblank that shows it, so on one card a commit is ~16 ms -- fine once a frame and
   ;; fatal once a motion event.  Numbers, because the lag is otherwise a feeling.
   ;; What the legacy cursor ioctls last showed, so a commit that changes nothing sends
   ;; nothing, and whether they refused (a card that will not take them keeps the
   ;; atomic path, and says so once).  HANDLE, WIDTH and HEIGHT are the picture the
   ;; plane is scanning; X and Y are where it is, in device pixels.
   (cursor-legacy-handle :initform nil :accessor drm-scanout-cursor-legacy-handle)
   (cursor-legacy-width :initform 0 :accessor drm-scanout-cursor-legacy-width)
   (cursor-legacy-height :initform 0 :accessor drm-scanout-cursor-legacy-height)
   (cursor-legacy-x :initform nil :accessor drm-scanout-cursor-legacy-x)
   (cursor-legacy-y :initform nil :accessor drm-scanout-cursor-legacy-y)
   (cursor-legacy-failed-p :initform nil :accessor drm-scanout-cursor-legacy-failed-p)
   (cursor-legacy-failure :initform nil :accessor drm-scanout-cursor-legacy-failure)
   (cursor-commit-seconds :initform 0 :accessor drm-scanout-cursor-commit-seconds)
   (cursor-commit-max-seconds :initform 0 :accessor drm-scanout-cursor-commit-max-seconds)
   (cursor-slow-commits :initform 0 :accessor drm-scanout-cursor-slow-commits)
   (master-p :initarg :master-p :initform nil :accessor drm-scanout-master-p)
   ;; What the CRTC was doing immediately after the restore, read through GETCRTC
   ;; while this process still held the card.  It is not the same question as "what
   ;; is the screen doing now": on a card with kernel fbdev emulation the console
   ;; re-programs the screen asynchronously when the last master goes, so a caller
   ;; that asked afterwards would be asking about the console's frame, not this
   ;; scanout's restore.
   (restored-state :initform nil :accessor drm-scanout-restored-state)
   ;; The condition that said the card had been taken away from under this scanout --
   ;; a VT switch drops DRM master in the kernel first.  NIL is the ordinary case, and
   ;; a slot rather than a log line for the same reason the counters above are: what a
   ;; teardown did about a screen it no longer owned is evidence.
   (master-loss :initform nil :accessor drm-scanout-master-loss)
   ;; Refusals collected while closing a scanout whose card was gone: everything the
   ;; teardown could not do, kept rather than signalled.
   (release-refusals :initform nil :accessor drm-scanout-release-refusals)
   ;; The teardown found the descriptor gone before it could ask the card anything:
   ;; the seat closed it at a VT switch, so there is nothing left to put back and
   ;; nothing to fail about.  T means "this teardown did no ioctl at all", which is a
   ;; fact about the screen and the answer to "was the descriptor closed twice".
   (descriptor-closed :initform nil :accessor drm-scanout-descriptor-closed)
   (last-event :initform nil :accessor drm-scanout-last-event)
   ;; Variable refresh rate: whether the connector's VRR property is enabled, why
   ;; the last attempt failed, and whether this device can do asynchronous flips on
   ;; the path this scanout chose.  The two are different questions: a panel can
   ;; support VRR without the driver exposing async flips, and async flips are what
   ;; tearing control asks for.
   (adaptive-sync-p :initarg :adaptive-sync-p :initform nil
                    :accessor drm-scanout-adaptive-sync-p)
   (adaptive-sync-note :initarg :adaptive-sync-note :initform nil
                       :accessor drm-scanout-adaptive-sync-note)
   (async-flip-available-p :initarg :async-flip-available-p :initform nil
                           :accessor drm-scanout-async-flip-available-p)
   (open-p :initform t :accessor drm-scanout-open-p))
  (:documentation
   "A CRTC taken for an output, the connector it drives, the mode it is programmed
with, and the buffers flipped between.

FRAMES counts completed flips, so it is the frame number the next buffer is chosen
with.  SAVED-STATE is the CRTC as it was before this object existed -- the thing
DRM-CLOSE-SCANOUT puts back.  OPEN-P is false once closing has begun, which makes
closing idempotent and makes presenting a closed scanout an error rather than a
flip into nowhere.

ATOMIC-P, PLANE and CURSOR-PLANE are how this screen is programmed: one atomic
commit of named properties when the driver supports it, the legacy SETCRTC and
PAGE_FLIP otherwise, with ATOMIC-NOTE carrying the reason for the fallback.  The
pointer is drawn by the cursor plane when there is one, and by the scene when there
is not -- one flag, two implementations, and the output decides per frame."))

(defun drm-scanout-width (scanout)
  (drm-mode-hdisplay (drm-scanout-mode scanout)))

(defun drm-scanout-height (scanout)
  (drm-mode-vdisplay (drm-scanout-mode scanout)))

(defun drm-scanout-buffer (scanout index)
  "One of SCANOUT's buffers, for a renderer to draw the next frame into."
  (aref (drm-scanout-buffers scanout) index))

(defun drm-scanout-buffer-count (scanout)
  (length (drm-scanout-buffers scanout)))

(defun drm-scanout-next-buffer (scanout)
  "The buffer the next frame should be drawn into: the one not being scanned out.

Asked of FRONT, not of a frame counter.  OPEN-SCANOUT programs the CRTC with buffer
0, so the display is reading buffer 0 before any frame is drawn, and the first frame
must go into buffer 1 -- a frame drawn into the buffer the display is reading is a
tear.  The rule is to ask the scanout where the picture is instead of counting
presents, which holds after every enable: a VT switch back, a replug, a resume.
See THE-FIRST-FRAME-AFTER-AN-ENABLE in tests/unit/drm-modeset.lisp.

FRONT is NIL when the screen is showing memory that is not one of these buffers -- a
direct-scanout frame, where the plane holds a client's dma-buf.  Then none of them is
being read and any will do; buffer 0 is the one OPEN-SCANOUT left programmed, which
is also the oldest thing in the set."
  (if (null (drm-scanout-front scanout))
      (drm-scanout-buffer scanout 0)
      (drm-scanout-buffer scanout (mod (1+ (drm-scanout-front scanout))
                                       (drm-scanout-buffer-count scanout)))))

(defun drm-vrr-property (device connector-id crtc-id)
  "Find the variable-refresh property on CONNECTOR-ID or CRTC-ID.

Returns three values -- the object id, its DRM object type, and the property name --
or NIL when the driver exposes neither.  Linux DRM names the switch `VRR_ENABLED`
on the connector on most drivers and on the CRTC on some; both are looked up by
name through the property table, never assumed to have one id."
  (let ((connector-property (drm-property-id device connector-id "VRR_ENABLED"
                                              :object-type +drm-mode-object-connector+)))
    (if connector-property
        (values connector-id +drm-mode-object-connector+ "VRR_ENABLED")
        (let ((crtc-property (drm-property-id device crtc-id "VRR_ENABLED"
                                              :object-type +drm-mode-object-crtc+)))
          (when crtc-property
            (values crtc-id +drm-mode-object-crtc+ "VRR_ENABLED"))))))

(defun drm-scanout-set-adaptive-sync (scanout enabled-p)
  "Turn variable refresh on or off for SCANOUT's connector; true when it took.

A driver that commits atomically and exposes a VRR_ENABLED property receives one
tested-free commit setting it.  A legacy scanout, a driver with no such property,
or a kernel that refuses the change leaves the screen alone and records the
reason on DRM-SCANOUT-ADAPTIVE-SYNC-NOTE; false is the answer, never an error,
because a panel that cannot do variable refresh is a capability the session can
live without."
  (let ((enabled (and enabled-p t)))
    (cond
      ((not (drm-scanout-atomic-p scanout))
       (setf (drm-scanout-adaptive-sync-note scanout)
             "the driver has no atomic commits")
       nil)
      (t
       (multiple-value-bind (object-id object-type name)
           (drm-vrr-property (drm-scanout-device scanout)
                             (drm-connector-id (drm-scanout-connector scanout))
                             (drm-scanout-crtc-id scanout))
         (unless object-id
           (setf (drm-scanout-adaptive-sync-note scanout)
                 "the card has no VRR_ENABLED property")
           (return-from drm-scanout-set-adaptive-sync nil))
         (let ((device (drm-scanout-device scanout)))
           (handler-case
               (progn
                 (with-atomic-request (request device)
                   (atomic-set device request object-id object-type name
                               (if enabled 1 0))
                   (atomic-commit device request +atomic-allow-modeset+))
                 (setf (drm-scanout-adaptive-sync-p scanout) enabled
                       (drm-scanout-adaptive-sync-note scanout) nil)
                 t)
             (drm-error (condition)
               (setf (drm-scanout-adaptive-sync-note scanout)
                     (princ-to-string condition))
               nil))))))))

(defun drm-open-scanout (device &key connector crtc-id mode (buffer-count 2))
  "Take DEVICE's screen for a CONNECTOR at MODE and return the DRM-SCANOUT.

In this order and no other: become master, save the CRTC's state, allocate, map and
name BUFFER-COUNT buffers, program the CRTC with the first.  An error anywhere in
the middle undoes what was done -- restore, destroy, drop master -- and re-signals,
so a failed open never leaves a card taken.

CONNECTOR is a DRM-CONNECTOR or a name such as `Virtual-1'; the first connected
connector is used when it is NIL.  MODE defaults to the connector's choice.

The screen is programmed atomically when the driver commits atomically: the
connector's CRTC, the CRTC's mode and the primary plane's framebuffer are one
request, and that request is *tested* before it is made.  A driver without atomic
commits, or a commit the kernel refuses, falls back to SETCRTC and PAGE_FLIP and
keeps the reason on the scanout.  The cursor plane is looked for only on the atomic
path, because driving it is the same shape of commit."
  (unless (<= 1 buffer-count 4)
    (error "a scanout wants one to four buffers, not ~D" buffer-count))
  (let* ((inventory (drm-inventory device))
         (connector (if (stringp connector)
                        (or (drm-inventory-connector inventory connector)
                            (error "the card has no connector called ~A" connector))
                        (or connector
                            (first (drm-inventory-connected-connectors inventory))
                            (error "no connector is connected"))))
         (crtc-id (drm-scanout-crtc inventory connector :crtc-id crtc-id))
         (mode (or mode (drm-pick-mode connector)
                  (error "connector ~A has no modes" (drm-connector-name connector))))
         (width (drm-mode-hdisplay mode))
         (height (drm-mode-vdisplay mode))
         (saved-state nil)
         (saved-connectors '())
         (buffers '())
         (took-master nil)
         (opened nil)
         (atomic-p nil)
         (atomic-note nil)
         (plane nil)
         (cursor-plane nil)
         (screen-formats nil)
         (screen-modifiers nil))
    (unwind-protect
         (progn
           ;; Master is best effort here.  A VT seat hands over a descriptor and
           ;; logind may not have granted the right, so SET MASTER answers EACCES on a
           ;; card nobody else is using; the CRTC programming is where the kernel says
           ;; no, and that error is the honest one.  EBUSY (another client owns the
           ;; card) is tolerated the same way.
           (handler-case (drm-take-master device)
             (drm-error (condition)
               (unless (member (drm-error-errno condition)
                               (list ffi:+eacces+ ffi:+ebusy+))
                 (error condition))))
           (setf took-master (drm-device-master-p device)
                 saved-state (drm-crtc-state device crtc-id)
                 ;; What the CRTC was feeding, so a later restore can name it.
                 saved-connectors (drm-crtc-connectors
                                   (drm-inventory device) crtc-id))
           ;; A fresh object set: a property id or a plane list read before a driver
           ;; reload would be about objects that no longer exist.
           (drm-forget-properties device)
           (dotimes (index buffer-count)
             (let ((buffer (drm-create-dumb device width height)))
               (push buffer buffers)
               (drm-map-dumb device buffer)
               (drm-add-framebuffer device buffer)))
           (setf buffers (nreverse buffers))
           ;; Two ways to program the same screen, and the atomic one is tried first
           ;; with a reason kept when it does not happen.
           (setf atomic-p (drm-atomic-available-p device))
           (when atomic-p
             (handler-case
                 (progn
                   (setf plane (drm-plane-for-crtc device crtc-id :primary))
                   (unless plane
                     (drm-failed "the card lists no primary plane for this CRTC"
                                 :errno nil :path (drm-device-path device)))
                   (drm-atomic-set-mode device
                                        :connector-id (drm-connector-id connector)
                                        :crtc-id crtc-id
                                        :plane-id (drm-plane-id plane)
                                        :framebuffer-id (drm-add-framebuffer device (first buffers))
                                        :mode mode)
                   ;; The plane's own answer to "what will you scan", kept on the
                   ;; scanout so a frame does not re-read a blob to ask.
                   (multiple-value-setq (screen-formats screen-modifiers)
                     (drm-plane-in-formats device (drm-plane-id plane)))
                   (setf cursor-plane (drm-plane-for-crtc device crtc-id :cursor)))
               (drm-error (condition)
                 (setf atomic-p nil
                       atomic-note condition
                       plane nil
                       cursor-plane nil))))
           (unless atomic-p
             (unless atomic-note
               (setf atomic-note "the driver has no atomic commits"))
             (drm-set-mode device crtc-id connector
                           (dumb-buffer-framebuffer-id (first buffers))
                           :mode mode))
           (setf opened t)
           (make-instance 'drm-scanout
                          :device device :crtc-id crtc-id :connector connector
                          :mode mode :buffers (coerce buffers 'vector)
                          :saved-state saved-state
                          :saved-connectors saved-connectors
                          :atomic-p atomic-p
                          :atomic-note atomic-note
                          :plane plane
                          :in-formats screen-formats
                          :modifiers screen-modifiers
                          :cursor-plane cursor-plane
                          :cursor-picture-max (and cursor-plane
                                                  (multiple-value-bind (width height)
                                                      (drm-cursor-capability-size device)
                                                    (min width height)))
                          :async-flip-available-p
                          (plusp (capability (device-fd device)
                                             (if atomic-p
                                                 +cap-atomic-async-page-flip+
                                                 +cap-async-page-flip+)))
                          :master-p (drm-device-master-p device)))
      ;; A failed open: undo what was done, newest first, without letting one
      ;; failure hide the next.  On success OPENED is true and the scanout owns
      ;; all of this -- the only reason not to leave it is a bug in MAKE-INSTANCE.
      (unless opened
        (dolist (buffer buffers)
          (ignore-errors (drm-destroy-dumb device buffer)))
        (when saved-state
          (ignore-errors (drm-restore-crtc device saved-state
                                           :connector-ids saved-connectors)))
        (when (and took-master (drm-device-open-p device)
                   (drm-device-master-p device))
          (ignore-errors (drm-drop-master device)))))))

(defun drm-scanout-present (scanout buffer &key (timeout-ms 1000) async-p)
  "Flip SCANOUT to BUFFER and wait until the display has retired it.

Returns the completion event.  Drawing into BUFFER again before this returns would
be drawing into the frame the display is still reading, which is why there is no
version of this that does not wait.

The flip is one property of one plane on the atomic path -- the framebuffer changes
and nothing else does -- and PAGE_FLIP on the legacy one.  Both ask for the same
completion event, so what a caller waits on is the same event either way.  ASYNC-P
asks for an asynchronous flip, which the caller chooses from a surface's tearing
hint and a card that advertises the capability."
  (unless (drm-scanout-open-p scanout)
    (error "this scanout is closed"))
  (let* ((device (drm-scanout-device scanout))
         (framebuffer (drm-add-framebuffer device buffer))
         (event (if (drm-scanout-atomic-p scanout)
                    (drm-atomic-page-flip device
                                          :crtc-id (drm-scanout-crtc-id scanout)
                                          :plane-id (drm-plane-id (drm-scanout-plane scanout))
                                          :framebuffer-id framebuffer
                                          :timeout-ms timeout-ms
                                          :async-p async-p)
                    (drm-page-flip device (drm-scanout-crtc-id scanout)
                                   framebuffer
                                   :timeout-ms timeout-ms
                                   :async-p async-p))))
    (setf (drm-scanout-front scanout)
          (or (position buffer (drm-scanout-buffers scanout) :test #'eq)
              (drm-scanout-front scanout)))
    (incf (drm-scanout-frames scanout))
    (setf (drm-scanout-last-event scanout) event)
    event))

(defun drm-scanout-present-next (scanout &key (timeout-ms 1000) async-p)
  "Draw into DRM-SCANOUT-NEXT-BUFFER, then present it."
  (drm-scanout-present scanout (drm-scanout-next-buffer scanout)
                       :timeout-ms timeout-ms :async-p async-p))

(defun drm-scanout-present-framebuffer (scanout framebuffer &key (timeout-ms 1000)
                                                             async-p)
  "Flip SCANOUT to FRAMEBUFFER and wait for the completion; FRAMEBUFFER is an id.

The frame direct scanout presents: the memory is the client's, so it is not one of
this scanout's buffers and the front index cannot say which buffer is on screen --
it is set to NIL, which is the honest answer (see DRM-SCANOUT-FRONT).  Nothing here
allocates or imports: naming the client's memory to the CRTC is the caller's, because
the import's lifetime is the client's buffer's, not one frame's.  ASYNC-P asks for a
tearing flip of that memory."
  (unless (drm-scanout-open-p scanout)
    (error "this scanout is closed"))
  (let* ((device (drm-scanout-device scanout))
         (event (if (drm-scanout-atomic-p scanout)
                    (drm-atomic-page-flip device
                                          :crtc-id (drm-scanout-crtc-id scanout)
                                          :plane-id (drm-plane-id (drm-scanout-plane scanout))
                                          :framebuffer-id framebuffer
                                          :timeout-ms timeout-ms
                                          :async-p async-p)
                    (drm-page-flip device (drm-scanout-crtc-id scanout)
                                   framebuffer
                                   :timeout-ms timeout-ms
                                   :async-p async-p))))
    (setf (drm-scanout-front scanout) nil)
    (incf (drm-scanout-frames scanout))
    (setf (drm-scanout-last-event scanout) event)
    event))

;;; ---------------------------------------------------------------------------
;;; The pointer on a plane
;;; ---------------------------------------------------------------------------
;;
;; A cursor plane exists to make the pointer cost nothing: the compositor moves one
;; rectangle, the hardware composites it over the frame already on screen, and no
;; client's pixels are read and no framebuffer is drawn.  The price is that the
;; pointer is now two things -- the scene's node, which is where it is, and a
;; framebuffer that holds what it looks like -- and the two have to agree about
;; scale, hotspot and visibility.  The rule that keeps them agreeing is the same
;; one the software cursor has always used: the image is whatever the scene would
;; have drawn, so a client's cursor surface and the built-in arrow take the same
;; path through here.
;;
;; Three facts decide whether the plane can be used at all:
;;
;;   * the plane's buffer is ARGB8888 -- depth 32, not the 24 a scanout buffer has
;;     -- because a cursor's fourth byte is transparency and ADDFB picks the format
;;     from the depth (a XRGB cursor is a black box around an arrow);
;;   * its size is the driver's DRM_CAP_CURSOR_WIDTH/HEIGHT, and an image larger
;;     than that is scaled by the plane rather than refused: SRC_* is a subrectangle
;;     of the buffer and CRTC_W/H is the size on screen, so the two rectangles are
;;     what a scale factor is written in;
;;   * an image that is not in shared memory, or is turned by a wl_surface
;;     transform, is *not* copied here: the caller keeps the software cursor for it
;;     and says so, because a wrong pointer is worse than a composited one.

(defun drm-scanout-cursor-available-p (scanout)
  "Does this scanout draw its pointer with a plane?"
  (and (drm-scanout-atomic-p scanout)
       (not (null (drm-scanout-cursor-plane scanout)))))

(defun drm-cursor-capability-size (device)
  "The cursor plane's picture size as the driver names it: DRM_CAP_CURSOR_WIDTH/HEIGHT.

The capability is a *maximum*, and every driver that has a cursor plane at all
documents one.  A driver that answers zero gets the size every cursor theme uses.
Capped at 256: larger pictures were never measured on any card here."
  (let ((fd (device-fd device)))
    (values (let ((width (capability fd +cap-cursor-width+)))
              (if (plusp width) (min width 256) 64))
            (let ((height (capability fd +cap-cursor-height+)))
              (if (plusp height) (min height 256) 64)))))

(defun drm-scanout-cursor-size (scanout)
  "The cursor plane's picture size: the driver's capability, or 64x64."
  (drm-cursor-capability-size (drm-scanout-device scanout)))

(defconstant +cursor-picture-floor+ 64
  "The smallest whole picture a cursor plane here is offered: 64x64.

Measured on card1: whole pictures of 16x16 and 32x32 were refused EINVAL and 64x64 was
accepted, so a pointer smaller than this cannot be *shown* -- it can only be padded into
a picture of this size with transparent pixels around it, which is what the plane's
maximum does for a large picture and this size for a small one.")

(defun drm-cursor-picture-size (scanout image-width image-height)
  "The smallest picture this plane takes that holds a WIDTH x HEIGHT image; NIL if none.

A picture is a square on the ladder 64, 128, 256 -- the three sizes measured as accepted
-- and never larger than the plane's own capability.  Sizes between them are not asked
about: the ladder is the evidence, and a driver that accepts 100x100 but not 128x128 does
not exist in any measurement here.

NIL means this image cannot be shown by the plane at all: it is larger than the plane's
largest picture, or the plane's capability is below the floor, which is a plane whose
rules nobody has measured."
  (let ((max (or (drm-scanout-cursor-picture-max scanout) +cursor-picture-floor+)))
    (when (and (plusp image-width) (plusp image-height)
               (<= image-width max) (<= image-height max))
      (loop for size = +cursor-picture-floor+ then (* 2 size)
            while (<= size max)
            when (and (>= size image-width) (>= size image-height))
              return size))))

(defun drm-scanout-ensure-cursor-buffer (scanout &key size)
  "The cursor plane's buffer: ARGB8888, created on first use at SIZE (a square).

SIZE defaults to the plane's maximum square -- the smaller of the two capabilities, since
every picture here is a square -- which is what a caller that has not thought about
pictures gets; the pointer path asks for the smallest picture that holds the image
(DRM-CURSOR-PICTURE-SIZE), which is 64x64 for every pointer a theme has at scale 1.
A buffer of the wrong size is destroyed and made again -- dumb buffers cannot be
resized -- so the caller that wants a different size says so once per pointer change
and DRM-SCANOUT-CURSOR-BUFFER-CHANGES counts it.

A *fresh* buffer has to be cleared before anything is written into it: the plane shows
the whole picture and a new dumb buffer is not promised to be zero."
  (let* ((size (or size
                   (multiple-value-bind (width height) (drm-scanout-cursor-size scanout)
                     (min width height))))
         (buffer (drm-scanout-cursor-buffer scanout)))
    (when (and buffer
               (= (dumb-buffer-width buffer) size)
               (= (dumb-buffer-height buffer) size))
      (return-from drm-scanout-ensure-cursor-buffer buffer))
    (when buffer
      (drm-destroy-dumb (drm-scanout-device scanout) buffer)
      (setf (drm-scanout-cursor-buffer scanout) nil))
    (let ((new (drm-create-dumb (drm-scanout-device scanout) size size :depth 32)))
      (drm-map-dumb (drm-scanout-device scanout) new)
      (drm-add-framebuffer (drm-scanout-device scanout) new)
      (setf (drm-scanout-cursor-buffer scanout) new
            (drm-scanout-cursor-cleared-p scanout) nil
            (drm-scanout-cursor-written-width scanout) 0
            (drm-scanout-cursor-written-height scanout) 0)
      new)))

(defgeneric drm-scanout-ensure-cursor-picture (scanout width height)
  (:documentation
   "Make the plane's buffer a WIDTH x HEIGHT picture; true when it now is.

A generic function so that a scanout which records its kernel calls can answer it, and
so a test can say what a plane does without a card.  The seam exists for the buffer the
pointer's picture lives in."))

(defmethod drm-scanout-ensure-cursor-picture ((scanout drm-scanout) width height)
  "Make the plane's buffer a WIDTH x HEIGHT picture, replacing a different size.

The old buffer is *hidden* before it is destroyed, and hiding is what keeps a released
framebuffer from being the one a plane is reading: for the primary plane that mistake
cleared the CRTC and refused every commit after it.  One plane down the rule is the
same and the cost is smaller -- the next upload shows the pointer again in the same
call."
  (let ((buffer (drm-scanout-cursor-buffer scanout)))
    (when (and buffer
               (= (dumb-buffer-width buffer) width)
               (= (dumb-buffer-height buffer) height))
      (return-from drm-scanout-ensure-cursor-picture t))
    (when buffer
      (ignore-errors (drm-scanout-hide-cursor scanout)))
    (drm-scanout-ensure-cursor-buffer scanout :size width)
    (incf (drm-scanout-cursor-buffer-changes scanout))
    t))

(defun drm-cursor-plane-rect (x y hotspot-x hotspot-y width height
                              &key (scale 1) (buffer-scale 1))
  "The cursor plane's destination rectangle for a pointer at (X, Y); four values.

X and Y are layout coordinates (the scene's, and the protocol's), WIDTH and HEIGHT
are the image's own pixels, HOTSPOT is the image point under the pointer in layout
coordinates, SCALE is the output scale and BUFFER-SCALE the client's.  The result is
device pixels, because that is the space a plane lives in, and the hotspot is
subtracted *before* scaling -- the order the software cursor uses, so a pointer does
not jump by its hotspot when a scale-2 output picks up the plane."
  (let ((device-x (round (* (- x hotspot-x) scale)))
        (device-y (round (* (- y hotspot-y) scale))))
    (values device-x device-y
            (max 1 (round (/ (* width scale) buffer-scale)))
            (max 1 (round (/ (* height scale) buffer-scale))))))

(defun drm-cursor-buffer-fits-p (scanout width height)
  "Can the cursor plane's buffer hold a WIDTH x HEIGHT image?"
  (and (drm-scanout-cursor-available-p scanout)
       (let ((scanout-width (drm-scanout-width scanout))
             (scanout-height (drm-scanout-height scanout)))
         ;; A pointer is not bigger than the screen it is on, and a client that says
         ;; otherwise gets the software cursor rather than a plane nobody can see.
         (and (<= width scanout-width) (<= height scanout-height)))))

(defgeneric drm-scanout-upload-cursor-rows (scanout pointer stride width height)
  (:documentation
   "Copy WIDTH x HEIGHT rows of a client's pointer image into the cursor plane's
buffer.

A generic function so that a scanout which records its kernel calls can answer it, which
is the only way this path is testable without a card."))

(defun drm-clear-cursor-buffer (scanout)
  "Zero the cursor plane's buffer: premultiplied ARGB8888 with alpha 0 is no pixel.

The plane shows the *whole* buffer, so everything the pointer's image does not cover
has to be transparent rather than whatever the last pointer left there -- a larger
cursor's tail would still be on screen.  Called when the image shrinks and when the
buffer is made; not per frame, because an image that grows or moves within the same
region overwrites what it covered."
  (let* ((buffer (drm-scanout-cursor-buffer scanout))
         (mapping (and buffer (dumb-buffer-pointer buffer))))
    (when mapping
      (cffi:foreign-funcall "memset" :pointer mapping :int 0
                            :size (* (dumb-buffer-pitch buffer)
                                     (dumb-buffer-height buffer))
                            :pointer))
    (setf (drm-scanout-cursor-written-width scanout) 0
          (drm-scanout-cursor-written-height scanout) 0))
  (values))

(defun drm-note-cursor-image (scanout width height)
  "Record that the buffer now holds a WIDTH x HEIGHT image, clearing it when it must be.

The plane shows the whole buffer, so everything the image does not cover has to be
transparent: cleared once when the buffer is first written, and again whenever the
picture shrinks, because a smaller image cannot cover the one before it.  Growing needs
no clear -- the new pixels cover the old ones and the rest is already transparent."
  (when (or (not (drm-scanout-cursor-cleared-p scanout))
            (< width (drm-scanout-cursor-written-width scanout))
            (< height (drm-scanout-cursor-written-height scanout)))
    (incf (drm-scanout-cursor-clears scanout))
    (drm-clear-cursor-buffer scanout)
    (setf (drm-scanout-cursor-cleared-p scanout) t))
  (setf (drm-scanout-cursor-written-width scanout) width
        (drm-scanout-cursor-written-height scanout) height)
  (values))

(defun drm-cursor-picture-for-upload (scanout width height)
  "The buffer a WIDTH x HEIGHT pointer image is written into; NIL when it cannot be.

Called by both uploads so that no caller has to know the picture rule: the smallest
picture the plane takes *and* holds the image, with the plane's buffer made that size
if it is not already.  A caller that has already said what picture it wants (the VT
backend, which may want one larger than the image so the pointer has somewhere to
shrink into) gets its own answer back unchanged -- the ladder is a function of the
size, so asking twice is one answer."
  (let ((size (drm-cursor-picture-size scanout width height)))
    (when (and size (drm-scanout-ensure-cursor-picture scanout size size))
      (drm-scanout-cursor-buffer scanout))))

(defmethod drm-scanout-upload-cursor-rows ((scanout drm-scanout) pointer stride width height)
  "Copy WIDTH x HEIGHT ARGB8888 pixels at POINTER, STRIDE bytes apart, to the plane.

The client's mapping is not ours to repack: a cursor surface may be a subrectangle of
a pool and its stride the driver's, so the rows are copied one at a time through
both strides.  Returns true when the image fit the plane's buffer."
  (let* ((buffer (drm-cursor-picture-for-upload scanout width height))
         (buffer-width (and buffer (dumb-buffer-width buffer)))
         (buffer-height (and buffer (dumb-buffer-height buffer))))
    (when (and buffer (<= width buffer-width) (<= height buffer-height))
      (let ((pitch (dumb-buffer-pitch buffer))
            (mapping (dumb-buffer-pointer buffer)))
        (dotimes (row height)
          (cffi:foreign-funcall "memcpy" :pointer
                                (cffi:inc-pointer mapping (* pitch row))
                                :pointer (cffi:inc-pointer pointer (* stride row))
                                :size (* width 4) :pointer)))
      (drm-note-cursor-image scanout width height)
      (incf (drm-scanout-cursor-uploads scanout))
      t)))

(defgeneric drm-scanout-upload-cursor (scanout octets width height)
  (:documentation
   "Copy WIDTH x HEIGHT premultiplied ARGB8888 octets into the cursor plane's buffer.

A generic function so that a scanout which records its kernel calls can answer it, which
is the only way this path is testable without a card."))

(defmethod drm-scanout-upload-cursor ((scanout drm-scanout) octets width height)
  "Copy a WIDTH x HEIGHT premultiplied ARGB8888 image into the cursor buffer.

Returns true when it fit.  An image larger than the plane's buffer is refused rather
than clipped: the caller has a software cursor that can draw it, and half a pointer on
the screen would be a defect nobody would connect to a capability."
  (let* ((buffer (drm-cursor-picture-for-upload scanout width height))
         (buffer-width (and buffer (dumb-buffer-width buffer)))
         (buffer-height (and buffer (dumb-buffer-height buffer))))
    (when (and buffer (<= width buffer-width) (<= height buffer-height))
      (let ((pitch (dumb-buffer-pitch buffer))
            (mapping (dumb-buffer-pointer buffer))
            (data (if (typep octets '(simple-array (unsigned-byte 8) (*)))
                      octets
                      (coerce octets '(simple-array (unsigned-byte 8) (*))))))
        (cffi:with-pointer-to-vector-data (source data)
          (dotimes (row height)
            (cffi:foreign-funcall "memcpy" :pointer
                                  (cffi:inc-pointer mapping (* pitch row))
                                  :pointer (cffi:inc-pointer source (* row width 4))
                                  :size (* width 4) :pointer))))
      (drm-note-cursor-image scanout width height)
      (incf (drm-scanout-cursor-uploads scanout))
      t)))

(defun drm-test-commit (device request)
  "Commit REQUEST as TEST_ONLY and answer the kernel's errno, or NIL when it checks.

TEST_ONLY runs the kernel's checks -- formats, sizes, resources -- and programs
nothing, which is what makes it the instrument for a *refused* request: ask whether a
shape of request would be accepted, without risking the screen it would be accepted on.
Unlike ATOMIC-COMMIT this never signals, because here a refusal is the answer."
  (let ((result (%drm-mode-atomic-commit (device-fd device) request +atomic-test-only+
                                         (cffi:null-pointer))))
    (when (minusp result)
      (result-errno result))))

(defun format-cursor-bisection (plane-id framebuffer bare full)
  "One line saying which half of a refused cursor commit the card objects to.

BARE and FULL are the errnos the two TEST_ONLY probes answered, or NIL for a shape the
card accepted.  The verdict is deliberately narrow: the bare pair names a plane and a
framebuffer with *no size*, and a kernel may refuse that for the size it is missing
rather than for the pair itself -- so a refused bare probe clears nothing."
  (flet ((answer (errno)
           (if errno
               (format nil "errno ~D~@[ (~A)~]" errno (ignore-errors (ffi:strerror errno)))
               "accepted"))
         (verdict ()
           (cond ((and (null bare) full)
                  "the rectangles are the trigger")
                 ((and bare (null full))
                  "the bare pair is refused for the size it omits")
                 (t
                  "not the rectangles alone: the plane, the framebuffer, or the size the bare pair omits"))))
    (format nil "vt: cursor bisection on plane ~D, framebuffer ~D: CRTC_ID+FB_ID alone ~A; with the rectangles ~A -- ~A"
            plane-id framebuffer (answer bare) (answer full) (verdict))))

(defun drm-probe-atomic-plane (device &key plane-id crtc-id framebuffer
                                       x y width height src-width src-height)
  "Show FRAMEBUFFER on PLANE at (X, Y) as one TEST_ONLY commit; answer its errno.

The same request a cursor commit makes, with every number a caller's choice rather than
the pointer's, so a refusal can be attributed to one of them.  NIL means the kernel's
checks accepted it."
  (with-atomic-request (request device)
    (atomic-set-plane device request plane-id "CRTC_ID" crtc-id)
    (atomic-set-plane device request plane-id "FB_ID" framebuffer)
    (atomic-set-plane-rect device request plane-id
                           :src-x 0 :src-y 0
                           :src-width src-width :src-height src-height
                           :crtc-x x :crtc-y y
                           :crtc-width width :crtc-height height)
    (drm-test-commit device request)))

(defun format-cursor-sweep (plane-id whole-errno primary-errno)
  "Which of the three things that differ from the working commit is refused.

WHOLE-ERRNO is the refused request's framebuffer shown *whole* on the cursor plane, and
PRIMARY-ERRNO is that same framebuffer on the primary plane -- a commit this run is
known to accept.  Three candidates separate between them: the framebuffer (a plane that
works refuses it too), the plane (only the cursor plane refuses it), or the crop (the
cursor plane takes the picture whole, so only the subrectangle was refused)."
  (flet ((answer (errno)
           (cond ((eq errno :unknown) "not asked")
                 (errno (format nil "errno ~D~@[ (~A)~]" errno
                                (ignore-errors (ffi:strerror errno))))
                 (t "accepted"))))
    (format nil "vt: cursor sweep on plane ~D: the framebuffer whole ~A; the same framebuffer on the primary plane ~A -- ~A"
            plane-id (answer whole-errno) (answer primary-errno)
            (cond ((or (eq whole-errno :unknown) (eq primary-errno :unknown))
                   "the sweep could not ask both questions, so nothing is cleared")
                  ((null whole-errno)
                   "the crop is the trigger: the plane takes the picture whole")
                  ((null primary-errno)
                   "the plane refuses this framebuffer; the framebuffer itself is accepted")
                  (t
                   "the framebuffer itself: format, layout or size")))))

(defun format-cursor-size-sweep (plane-id results)
  "Which whole-picture sizes PLANE accepts, and the smallest of them.

RESULTS is a list of (WIDTH HEIGHT ERRNO) in the order asked, three elements rather than
a dotted pair because the third one *is* a value and not a rest: ERRNO is NIL for accepted
and :UNKNOWN when the card would not be asked -- a buffer it would not create and a picture
it would not show are two different facts."
  (let* ((accepted (remove-if-not (lambda (entry) (null (third entry))) results))
         (smallest (first (sort (copy-list accepted) #'<
                               :key (lambda (entry) (* (first entry) (second entry)))))))
    (format nil "vt: cursor whole-picture sizes on plane ~D: ~{~A~^, ~} -- ~A"
            plane-id
            (mapcar (lambda (entry)
                      (destructuring-bind (width height errno) entry
                        (format nil "~Dx~D ~A" width height
                                (cond ((eq errno :unknown) "not asked")
                                      (errno (format nil "refused(~D)" errno))
                                      (t "accepted")))))
                    results)
            (if smallest
                (format nil "the smallest whole picture this plane takes is ~Dx~D"
                        (first smallest) (second smallest))
                "the plane takes no whole picture at any size swept"))))

(defun format-cursor-scale-probe (plane-id source-width source-height
                                            width height errno)
  "Whether PLANE scales a whole picture at all.

ERRNO is the answer to showing the SOURCE-WIDTH x SOURCE-HEIGHT picture at
WIDTH x HEIGHT -- the one question a per-size fix cannot answer, because a scaled pointer
sends a destination that is not its source's size however large the buffer is."
  (format nil "vt: cursor scaling on plane ~D: a ~Dx~D picture shown at ~Dx~D ~A -- ~A"
          plane-id source-width source-height width height
          (cond ((eq errno :unknown) "not asked")
                (errno (format nil "errno ~D~@[ (~A)~]" errno
                               (ignore-errors (ffi:strerror errno))))
                (t "accepted"))
          (cond ((eq errno :unknown)
                 "so a scaled pointer is neither cleared nor proven")
                ((null errno)
                 "so the plane scales, and a scaled pointer can stay on it")
                (t
                 "so a scaled pointer has to stay composited: the plane shows a picture at its own size only"))))

(defun drm-probe-whole-picture-size (device plane-id crtc-id width height)
  "Offer PLANE a WIDTH x HEIGHT ARGB8888 picture, whole, TEST_ONLY; answer the errno.

The buffer is created for the question and released with it: never mapped, so no pixel is
touched, and no framebuffer is left alive.  :UNKNOWN when the buffer or its framebuffer
could not be made, which is a different fact from a picture the plane refuses."
  (let ((buffer nil))
    (unwind-protect
         (handler-case
             (progn
               (setf buffer (drm-create-dumb device width height :depth 32))
               (drm-add-framebuffer device buffer)
               (drm-probe-atomic-plane device
                                       :plane-id plane-id
                                       :crtc-id crtc-id
                                       :framebuffer (dumb-buffer-framebuffer-id buffer)
                                       :x 0 :y 0
                                       :width (dumb-buffer-width buffer)
                                       :height (dumb-buffer-height buffer)
                                       :src-width (dumb-buffer-width buffer)
                                       :src-height (dumb-buffer-height buffer)))
           (drm-error () :unknown))
      (when buffer
        (ignore-errors (drm-destroy-dumb device buffer))))))

(defun drm-scanout-probe-cursor-commit (scanout framebuffer x y width height
                                                          src-width src-height
                                                          &key
                                                            (framebuffer-width src-width)
                                                            (framebuffer-height src-height))
  "Ask the card what it objects to in a refused cursor commit.

Called only after a refusal, and once per scanout (the caller sets
DRM-SCANOUT-CURSOR-PROBED-P first), because the refusal repeats per frame and the
answer cannot.  Four TEST_ONLY commits, nothing programmed:

  bare    CRTC_ID and FB_ID, no rectangles
  full    the same, plus both rectangles -- the request that was refused
  whole   FRAMEBUFFER-WIDTH x FRAMEBUFFER-HEIGHT of it on the cursor plane, uncropped
  primary the same whole framebuffer on the primary plane, which this run accepts

The first two split the request; the last two split the three things the refused
request differs from a working commit in at once -- the plane, the crop and the
framebuffer.  Signals DRM-ERROR only when an object lacks a property to ask with, which
the caller ignores: a probe that cannot ask must not cost the frame it was asked about."
  (let* ((device (drm-scanout-device scanout))
         (cursor-plane (drm-scanout-cursor-plane scanout))
         (plane-id (drm-plane-id cursor-plane))
         (primary-plane (drm-scanout-plane scanout))
         (crtc-id (drm-scanout-crtc-id scanout)))
    (flet ((probe (rectangles-p)
             (with-atomic-request (request device)
               (atomic-set-plane device request plane-id "CRTC_ID" crtc-id)
               (atomic-set-plane device request plane-id "FB_ID" framebuffer)
               (when rectangles-p
                 (atomic-set-plane-rect device request plane-id
                                        :src-x 0 :src-y 0
                                        :src-width src-width :src-height src-height
                                        :crtc-x x :crtc-y y
                                        :crtc-width width :crtc-height height))
               (drm-test-commit device request)))
           (show-whole (plane)
             (if (null plane)
                 :unknown
                 (handler-case
                     (drm-probe-atomic-plane device
                                             :plane-id (drm-plane-id plane)
                                             :crtc-id crtc-id
                                             :framebuffer framebuffer
                                             :x 0 :y 0
                                             :width framebuffer-width
                                             :height framebuffer-height
                                             :src-width framebuffer-width
                                             :src-height framebuffer-height)
                   (drm-error () :unknown))))
           (sweep-sizes ()
             ;; The pointer's own size is refused too, which leaves the size itself as
             ;; the rule.  Squares from 16 to the plane's maximum, plus the pointer's
             ;; own rectangle, all shown whole: the table is the rule, and the maximum
             ;; in it is the control this run is known to accept.
             (let ((sizes (sort (remove-duplicates
                                 (cons (list src-width src-height)
                                       (mapcar (lambda (edge) (list edge edge))
                                               '(16 32 64 128 256)))
                                 :test #'equal)
                                #'< :key (lambda (size) (* (car size) (cadr size))))))
               (loop for (width height) in sizes
                     collect (list width height
                                   (drm-probe-whole-picture-size device plane-id crtc-id
                                                                 width height)))))
           (show-scaled ()
             ;; The question a per-size fix cannot answer: does the plane show a picture at
             ;; a size other than its own?  A pointer on a scale-2 output asks exactly this.
             (let ((half-width (max 1 (floor framebuffer-width 2)))
                   (half-height (max 1 (floor framebuffer-height 2))))
               (handler-case
                   (drm-probe-atomic-plane device
                                           :plane-id plane-id
                                           :crtc-id crtc-id
                                           :framebuffer framebuffer
                                           :x 0 :y 0
                                           :width half-width :height half-height
                                           :src-width framebuffer-width
                                           :src-height framebuffer-height)
                 (drm-error () :unknown)))))
      (let ((bare (probe nil))
            (full (probe t)))
        (wayland.server:log-message :warn "~A"
                                    (format-cursor-bisection plane-id framebuffer bare full))
        (wayland.server:log-message :warn "~A"
                                    (format-cursor-sweep plane-id
                                                         (show-whole cursor-plane)
                                                         (show-whole primary-plane)))
        (wayland.server:log-message :warn "~A"
                                    (format-cursor-size-sweep plane-id (sweep-sizes)))
        (wayland.server:log-message :warn "~A"
                                    (format-cursor-scale-probe plane-id
                                                               framebuffer-width
                                                               framebuffer-height
                                                               (max 1 (floor framebuffer-width 2))
                                                               (max 1 (floor framebuffer-height 2))
                                                               (show-scaled)))
        (values bare full)))))

(defconstant +cursor-commit-slow-seconds+ 0.004
  "A cursor commit slower than this is the card making the compositor wait, not doing
the work.

One plane, one framebuffer, one rectangle: the work is a handful of registers.  What
takes milliseconds is the *commit's own completion* -- a blocking atomic commit finishes
at the vblank that shows it -- and that is the difference between a pointer that costs a
frame and a pointer that costs an input loop.")

(defun format-cursor-commit-wait (seconds)
  "One line saying the card made a cursor update wait, and what that costs.

Pure, so its shape is a test: a slow update is a fact about the *cadence* a pointer can be
shown at, and the line has to say what to do with it rather than only how long it was.
It covers both paths -- the asynchronous pair and the atomic fallback -- because either one
can be the slow one on a card that disagrees with its documentation."
  (format nil "vt: a cursor update took ~,1Fms: the card makes it wait for the vblank ~
that shows it, so committing the pointer once per motion sets the pace of the input loop -- ~
once per frame is the cadence (D128, D129)"
          (* 1000 seconds)))

(defun drm-note-cursor-commit-time (scanout seconds)
  "Record what a cursor commit cost, and say once when the card made the commit wait."
  (setf (drm-scanout-cursor-commit-seconds scanout) seconds)
  (when (> seconds (drm-scanout-cursor-commit-max-seconds scanout))
    (setf (drm-scanout-cursor-commit-max-seconds scanout) seconds))
  (when (> seconds +cursor-commit-slow-seconds+)
    (incf (drm-scanout-cursor-slow-commits scanout))
    (when (= 1 (drm-scanout-cursor-slow-commits scanout))
      (wayland.server:log-message :warn "~A" (format-cursor-commit-wait seconds))))
  (values seconds))

(defun format-cursor-legacy-refusal (condition)
  "One line saying the legacy cursor ioctls were refused and the atomic path is now it.

A card that answers EINVAL or ENOSYS to `drmModeSetCursor` is a card whose pointer moves
by atomic commits only; saying so once is the difference between that and a pointer that
silently waits for a vblank per motion."
  (format nil "vt: the legacy cursor ioctls were refused (~A); the pointer moves by atomic ~
commit from now on, which costs a vblank per commit (D128, D129)" condition))

(defgeneric drm-scanout-set-cursor-bo (scanout handle width height)
  (:documentation
   "Show HANDLE as the cursor plane's picture at WIDTH x HEIGHT, through the legacy
`drmModeSetCursor`, which is asynchronous.  HANDLE 0 hides the pointer.  A generic
function so a recording scanout can answer it."))

(defgeneric drm-scanout-move-cursor (scanout x y)
  (:documentation
   "Move the cursor plane to (X, Y) in device pixels, through the legacy
`drmModeMoveCursor`, which is asynchronous.  A generic function so a recording scanout
can answer it."))

(defmethod drm-scanout-set-cursor-bo ((scanout drm-scanout) handle width height)
  (let ((result (%drm-mode-set-cursor (device-fd (drm-scanout-device scanout))
                                      (drm-scanout-crtc-id scanout)
                                      handle width height)))
    (when (minusp result)
      (drm-failed 'set-cursor :errno (result-errno result)))
    t))

(defmethod drm-scanout-move-cursor ((scanout drm-scanout) x y)
  (let ((result (%drm-mode-move-cursor (device-fd (drm-scanout-device scanout))
                                       (drm-scanout-crtc-id scanout)
                                       x y)))
    (when (minusp result)
      (drm-failed 'move-cursor :errno (result-errno result)))
    t))

(defun drm-cursor-commit-legacy (scanout buffer width height x y)
  "Show BUFFER as the pointer at (X, Y) through the asynchronous ioctls; true when shown.

Two calls at most, and each only when it changes something: a `set` when the picture the
plane scans is a different handle or size, and a `move` when the position differs from
the last one accepted.  The position is kept in device pixels after the hotspot has been
subtracted, which is what the ioctl takes.

A refusal is not fatal and does not repeat: the fact is recorded on the scanout
(`cursor-legacy-failed-p`), the run says why once, and every later commit goes to the
atomic path -- which is slower and always correct.

Answers two values: whether the plane is showing what was asked, and whether anything
had to be *sent* to make that true.  A frame that asks for the position the plane is
already at sends nothing, and the caller does not count it as a move.

The pair is *timed* with the same instrument as the atomic fallback: \"asynchronous\" is
a claim about this card, and the number that says whether it holds is the cycle time,
so a slow legacy update is visible in `cursorwait=` too."
  (handler-case
      (let ((handle (dumb-buffer-handle buffer))
            (sent nil)
            (started (wayland.ffi:monotonic-seconds)))
        (unless (and (eql handle (drm-scanout-cursor-legacy-handle scanout))
                     (= width (drm-scanout-cursor-legacy-width scanout))
                     (= height (drm-scanout-cursor-legacy-height scanout)))
          (drm-scanout-set-cursor-bo scanout handle width height)
          (setf (drm-scanout-cursor-legacy-handle scanout) handle
                (drm-scanout-cursor-legacy-width scanout) width
                (drm-scanout-cursor-legacy-height scanout) height
                ;; A new picture may land the plane where the kernel last put it; the
                ;; position is asked for again, which is one cheap ioctl.
                (drm-scanout-cursor-legacy-x scanout) nil
                (drm-scanout-cursor-legacy-y scanout) nil
                sent t))
        (unless (and (eql x (drm-scanout-cursor-legacy-x scanout))
                     (eql y (drm-scanout-cursor-legacy-y scanout)))
          (drm-scanout-move-cursor scanout x y)
          (setf (drm-scanout-cursor-legacy-x scanout) x
                (drm-scanout-cursor-legacy-y scanout) y
                sent t))
        (when sent
          (drm-note-cursor-commit-time scanout
                                       (- (wayland.ffi:monotonic-seconds) started)))
        (values t sent))
    (drm-error (condition)
      (setf (drm-scanout-cursor-legacy-failed-p scanout) t
            (drm-scanout-cursor-legacy-failure scanout) condition)
      (wayland.server:log-message :warn "~A" (format-cursor-legacy-refusal condition))
      nil)))

(defun drm-scanout-forget-cursor-screen (scanout)
  "Forget what the cursor plane was last told, because the screen was programmed again.

Called when the seat gives the screen back or takes it again: the plane's state is not
this scanout's across a switch, so the next commit must `set` and `move` rather than
trust what it remembered -- and a card that refused the legacy ioctls while somebody
else owned the screen is asked again."
  (setf (drm-scanout-cursor-legacy-handle scanout) nil
        (drm-scanout-cursor-legacy-width scanout) 0
        (drm-scanout-cursor-legacy-height scanout) 0
        (drm-scanout-cursor-legacy-x scanout) nil
        (drm-scanout-cursor-legacy-y scanout) nil
        (drm-scanout-cursor-legacy-failed-p scanout) nil
        (drm-scanout-cursor-legacy-failure scanout) nil)
  (values))

(defgeneric drm-scanout-commit-cursor-atomic (scanout buffer width height x y)
  (:documentation
   "Show BUFFER as the pointer at (X, Y) through one *blocking* atomic commit.

The fallback, and the shape the card demands: the whole buffer, one buffer pixel to one
device pixel.  A generic function because the choice between this and the legacy ioctls
is exactly what a test has to be able to see without a card."))

(defgeneric drm-scanout-commit-cursor (scanout x y)
  (:documentation
   "Put the cursor plane at (X, Y) showing the plane's own buffer, whole.

A generic function so that a scanout which records its kernel calls can answer it, which
is the only way this path is testable without a card."))

(defun drm-cursor-commit-picture (scanout)
  "The buffer a whole-buffer cursor commit shows, and its size; NIL when there is none.

The picture is the buffer and the buffer is the picture, so it is *read* here and never
made: a version that asked for the plane's buffer without a size made a 256x256 buffer
over the 64x64 picture the caller had just written, and answered NIL on every frame
with no refusal to show for it.

Answers NIL when there is no buffer, or when nothing has been written into it: an
uploaded image is what makes a commit worth sending."
  (let ((buffer (drm-scanout-cursor-buffer scanout)))
    (when (and buffer (plusp (drm-scanout-cursor-written-width scanout)))
      (values buffer
              (dumb-buffer-width buffer)
              (dumb-buffer-height buffer)))))

(defmethod drm-scanout-commit-cursor ((scanout drm-scanout) x y)
  "Show the cursor plane's buffer whole at (X, Y).

The picture is the **whole buffer**, sampled from (0,0) and shown at the buffer's own
size, one buffer pixel to one device pixel.  That is the shape this card demands: its
cursor plane takes pictures of 64x64 and up and refuses a subrectangle of a larger one,
so the plane's buffer is made the picture's size and the pointer's image is written into
its corner -- the buffer becomes the pointer, instead of the pointer being cropped out
of the buffer.  The caller sizes the buffer before it uploads
(DRM-SCANOUT-ENSURE-CURSOR-PICTURE) and this method only reads it, because a commit that
*chose* a size would be a second answer to the same question.

Which path: the **legacy cursor ioctls**, which are asynchronous, and the blocking
atomic commit only when the card refuses them.  That choice is not an optimisation -- a
blocking commit completes at the vblank that shows it, so a pointer driven by one sets
the pace of the whole loop; 23 cycles a second on a 30 Hz screen is what a jagged
window looks like.

Returns true when the plane is showing the pointer, NIL when there is nothing to show."
  (multiple-value-bind (buffer buffer-width buffer-height)
      (drm-cursor-commit-picture scanout)
    (unless buffer
      ;; Nothing uploaded yet: the scene's business, and not worth a commit.
      (return-from drm-scanout-commit-cursor nil))
    (let ((shown nil)
          (sent nil))
      (if (drm-scanout-cursor-legacy-failed-p scanout)
          ;; The card refused the asynchronous pair already: the fallback is the path.
          (setf sent (drm-scanout-commit-cursor-atomic scanout buffer buffer-width
                                                        buffer-height x y)
                shown sent)
          (multiple-value-setq (shown sent)
            (drm-cursor-commit-legacy scanout buffer buffer-width buffer-height x y)))
      ;; A refusal on *this* frame falls back on this frame too, so the pointer is on
      ;; the screen either way; the next frame will not ask the legacy pair again.
      (when (and (not shown) (drm-scanout-cursor-legacy-failed-p scanout))
        (setf sent (drm-scanout-commit-cursor-atomic scanout buffer buffer-width
                                                      buffer-height x y)
              shown sent))
      (when shown
        ;; A frame that asks for where the plane already is sends nothing, and is not
        ;; counted as a move: the number says the pointer was *given*, not re-stated.
        (when sent
          (incf (drm-scanout-cursor-moves scanout)))
        (setf (drm-scanout-cursor-shown-p scanout) t)
        t))))

(defmethod drm-scanout-commit-cursor-atomic ((scanout drm-scanout) buffer buffer-width buffer-height x y)
  "Show BUFFER whole at (X, Y) as one *blocking* atomic commit.

One request, one property per fact: the plane's CRTC, its framebuffer, the source
rectangle (which part of the buffer to sample) and the destination rectangle (where
on the screen, at what size).

The commit **blocks** (no NONBLOCK), and that is why it is the fallback and not the
path: two nonblocking commits on one plane are not allowed to get ahead of each other
(the kernel answers EBUSY), so the choice is between waiting for the commit here or
having it coalesced by the kernel's own cursor update, which is what the legacy ioctl
does."
  (let* ((device (drm-scanout-device scanout))
         (plane-id (drm-plane-id (drm-scanout-cursor-plane scanout))))
    (with-atomic-request (request device)
      (atomic-set-plane device request plane-id "CRTC_ID" (drm-scanout-crtc-id scanout))
      (atomic-set-plane device request plane-id "FB_ID"
                        (dumb-buffer-framebuffer-id buffer))
      (atomic-set-plane-rect device request plane-id
                             :src-x 0 :src-y 0
                             :src-width buffer-width :src-height buffer-height
                             :crtc-x x :crtc-y y
                             :crtc-width buffer-width :crtc-height buffer-height)
      ;; Blocking: see this function's docstring.  Nothing waits for a pointer, but
      ;; two unsynchronised commits on one plane are refused with EBUSY.  What the wait
      ;; costs is measured, because it is the number that decides the cadence.
      (let ((started (wayland.ffi:monotonic-seconds)))
        (handler-case (atomic-commit device request 0)
        (drm-error (condition)
          ;; EINVAL names nothing, so the first refusal is bisected into its two halves
          ;; -- once, because the refusal then repeats every frame.  TEST_ONLY
          ;; programs nothing, so the frame this commit was for is unaffected.
          (unless (drm-scanout-cursor-probed-p scanout)
            (setf (drm-scanout-cursor-probed-p scanout) t)
            (ignore-errors
              (drm-scanout-probe-cursor-commit scanout (dumb-buffer-framebuffer-id buffer)
                                               x y buffer-width buffer-height
                                               buffer-width buffer-height
                                               :framebuffer-width buffer-width
                                               :framebuffer-height buffer-height)))
          (error condition)))
        (drm-note-cursor-commit-time scanout (- (wayland.ffi:monotonic-seconds) started))))
    t))

(defgeneric drm-scanout-commit-cursor-framebuffer (scanout framebuffer x y width height src-width src-height)
  (:documentation
   "Put the cursor plane at (X, Y) showing FRAMEBUFFER, sampled SRC-WIDTH x SRC-HEIGHT.

A generic function so that a scanout which records its kernel calls can answer it, which
is the only way this path is testable without a card."))

(defmethod drm-scanout-commit-cursor-framebuffer ((scanout drm-scanout) framebuffer x y width height src-width src-height)
  "Put the cursor plane at (X, Y) showing FRAMEBUFFER, sampled SRC-WIDTH x SRC-HEIGHT.

The dma-buf cursor: the pixels are a client's, named to the plane by the caller because
the import's lifetime is the image's, so there is no upload here and no plane buffer
involved.  SRC is the image's own size and CRTC the size it should appear at -- the two
numbers that make output scale and a client's buffer scale the same question.

Blocking, for DRM-SCANOUT-COMMIT-CURSOR's reason: the kernel refuses two nonblocking
commits on one plane that get ahead of each other (EBUSY), and a pointer has exactly
that shape of traffic."
  (let* ((device (drm-scanout-device scanout))
         (plane-id (drm-plane-id (drm-scanout-cursor-plane scanout))))
    (with-atomic-request (request device)
      (atomic-set-plane device request plane-id "CRTC_ID" (drm-scanout-crtc-id scanout))
      (atomic-set-plane device request plane-id "FB_ID" framebuffer)
      (atomic-set-plane-rect device request plane-id
                             :src-x 0 :src-y 0
                             :src-width src-width :src-height src-height
                             :crtc-x x :crtc-y y
                             :crtc-width width :crtc-height height)
      (let ((started (wayland.ffi:monotonic-seconds)))
        (handler-case (atomic-commit device request 0)
          (drm-error (condition)
            ;; Same bisection as the dumb-buffer path, with the client's framebuffer --
            ;; the number the probe is asking about is this one's.
            (unless (drm-scanout-cursor-probed-p scanout)
              (setf (drm-scanout-cursor-probed-p scanout) t)
              (ignore-errors
                (drm-scanout-probe-cursor-commit scanout framebuffer x y width height
                                                 src-width src-height
                                                 :framebuffer-width src-width
                                                 :framebuffer-height src-height)))
            (error condition)))
        (drm-note-cursor-commit-time scanout (- (wayland.ffi:monotonic-seconds) started))))
    (incf (drm-scanout-cursor-moves scanout))
    (setf (drm-scanout-cursor-shown-p scanout) t)))

(defgeneric drm-scanout-hide-cursor (scanout)
  (:documentation
   "Turn the cursor plane off, if it is showing.

A generic function so that a scanout which records its kernel calls can answer it, which
is the only way this path is testable without a card."))

(defgeneric drm-cursor-hide-atomic (scanout)
  (:documentation
   "Turn the cursor plane off with one blocking atomic commit.

A generic function because the legacy path is what a test has to be able to see instead
of it."))

(defmethod drm-scanout-hide-cursor ((scanout drm-scanout))
  "Turn the cursor plane off.  Idempotent: hiding a hidden pointer is not a commit.

The plane is not the screen, so hiding it repaints nothing and the frame underneath
is the frame that was already there -- which is exactly why the caller must stop
painting the pointer into the scanout buffer at the same moment.

Hidden through the legacy ioctl when it is available -- handle 0 is that call's way of
turning the plane off -- because a hide is a pointer update too and a blocking one would
wait for a vblank."
  (when (drm-scanout-cursor-shown-p scanout)
    (unless (and (not (drm-scanout-cursor-legacy-failed-p scanout))
                 (handler-case
                     (progn
                       (drm-scanout-set-cursor-bo scanout 0 0 0)
                       (setf (drm-scanout-cursor-legacy-handle scanout) 0
                             (drm-scanout-cursor-legacy-width scanout) 0
                             (drm-scanout-cursor-legacy-height scanout) 0
                             (drm-scanout-cursor-legacy-x scanout) nil
                             (drm-scanout-cursor-legacy-y scanout) nil)
                       t)
                   (drm-error (condition)
                     (setf (drm-scanout-cursor-legacy-failed-p scanout) t
                           (drm-scanout-cursor-legacy-failure scanout) condition)
                     (wayland.server:log-message :warn "~A"
                                                 (format-cursor-legacy-refusal condition))
                     nil)))
      (drm-cursor-hide-atomic scanout))
    (setf (drm-scanout-cursor-shown-p scanout) nil))
  (values))

(defmethod drm-cursor-hide-atomic ((scanout drm-scanout))
  "Turn the cursor plane off with one blocking atomic commit: the fallback."
  (let* ((device (drm-scanout-device scanout))
         (plane-id (drm-plane-id (drm-scanout-cursor-plane scanout))))
    (with-atomic-request (request device)
        ;; *Everything* that makes a plane enabled, not just the framebuffer: the
        ;; kernel refuses a plane with no framebuffer that still names a CRTC or a
        ;; rectangle (`enabling inactive plane without framebuffer', EINVAL), and a
        ;; request that changes only FB_ID leaves the old CRTC and the old rectangle
        ;; in the plane's state.  Measured the hard way on vkms: FB_ID = 0 alone is
        ;; EINVAL, all ten properties zero is a hidden pointer.
        (atomic-set-plane device request plane-id "CRTC_ID" 0)
        (atomic-set-plane device request plane-id "FB_ID" 0)
        (atomic-set-plane-rect device request plane-id
                               :src-x 0 :src-y 0 :src-width 0 :src-height 0
                               :crtc-x 0 :crtc-y 0 :crtc-width 0 :crtc-height 0)
      ;; Blocking, for the same reason a show is: the kernel refuses a nonblocking
      ;; commit that would get ahead of the last one.
      (atomic-commit device request 0)
      t)))

(defun drm-close-scanout (scanout)
  "Give the screen back and release everything, in the order KMS allows.

Restore the CRTC's saved state, destroy the buffers (RMFB cannot remove a
framebuffer a CRTC is still scanning), then drop master.  Each step is attempted
even if an earlier one failed, and the first failure is signalled afterwards: a
restore that fails must not also leak the buffers, and a buffer that will not go
away must not leave the card taken.

The one exception is a card that was taken away while this scanout held it -- a VT
switch, which the kernel does *before* the seat's disable callback arrives.  Then the
restore and the drop answer `not master', and there is nothing here to put back: the
screen is already somebody else's and the kernel frees what the descriptor held.  Those
refusals are recorded on the scanout (DRM-SCANOUT-MASTER-LOSS and
DRM-SCANOUT-RELEASE-REFUSALS) rather than signalled, because a teardown that died on the
switch would be a session a person could not switch away from.

Idempotent: a second call does nothing."
  (when (drm-scanout-open-p scanout)
    (setf (drm-scanout-open-p scanout) nil)
    (let ((device (drm-scanout-device scanout))
          (failures '()))
      ;; The seat closes the devices it handed out before it runs this compositor's
      ;; disable hook, so at a VT switch the descriptor this scanout holds may already
      ;; be closed.  Asking the descriptor once is what turns a teardown that would
      ;; answer EBADF four times into one that knows there is nothing to put back: the
      ;; kernel freed what the descriptor held when it closed, and the screen belongs
      ;; to the console now.
      (unless (drm-descriptor-open-p device)
        ;; Nothing to put back and no ioctl that could say so: the kernel freed what
        ;; the descriptor held when the seat closed it, and master went with it.  The
        ;; bookkeeping is corrected here because the teardown is the last thing that
        ;; knows this scanout existed; the descriptor itself is CLOSE-VT-DEVICE's to
        ;; drop, by hand, and it does.
        (setf (drm-scanout-descriptor-closed scanout) t
              (drm-scanout-master-p scanout) nil
              (drm-device-master-p device) nil))
      (flet ((attempt (thunk)
               (unless (drm-scanout-descriptor-closed scanout)
                 (handler-case (funcall thunk)
                   (error (condition)
                     ;; A refusal that means "this descriptor is not the master any
                     ;; more' is a VT switch having taken the card back, and there is
                     ;; nothing this teardown could put back: the screen is already
                     ;; somebody else's, and the console programs it for itself.
                     ;; Recorded, not signalled -- and recorded rather than skipped,
                     ;; because a restore that did not happen is a fact about the
                     ;; screen.
                     (cond
                       ((and (drm-scanout-master-p scanout)
                             (null (drm-scanout-master-loss scanout))
                             (drm-error-not-master-p condition))
                        (setf (drm-scanout-master-loss scanout) condition))
                       ;; A descriptor that went away between the question above and
                       ;; this call is the same fact arriving late.
                       ((eql (drm-error-errno condition) ffi:+ebadf+)
                        (setf (drm-scanout-descriptor-closed scanout) t))
                       (t (push condition failures))))))))
        ;; Attempted even when the scanout is not master: if the CRTC was
        ;; programmed, the state has to go back, and a refusal is reported rather
        ;; than skipped.  Master itself is dropped only when it was taken.
        (when (drm-scanout-saved-state scanout)
          (attempt (lambda ()
                     (drm-restore-crtc device (drm-scanout-saved-state scanout)
                                       :connector-ids
                                       (drm-scanout-saved-connectors scanout))))
          ;; Recorded here, before the master bit is dropped and before any console can
          ;; take the screen back: this is what the restore left.  There is nothing to
          ;; read when the descriptor was already closed.
          (unless (drm-scanout-descriptor-closed scanout)
            (setf (drm-scanout-restored-state scanout)
                  (ignore-errors (drm-crtc-state device (drm-scanout-crtc-id scanout))))))
        ;; The cursor buffer before the frames it is composited over: it is the
        ;; newest resource and the one a plane may still be showing.
        (when (drm-scanout-cursor-buffer scanout)
          (attempt (lambda ()
                     (ignore-errors (drm-scanout-hide-cursor scanout))
                     (drm-destroy-dumb device (drm-scanout-cursor-buffer scanout)))))
        (loop for buffer across (drm-scanout-buffers scanout)
              do (attempt (lambda () (drm-destroy-dumb device buffer))))
        (when (drm-scanout-master-p scanout)
          (attempt (lambda ()
                     (handler-case (drm-drop-master device)
                       (drm-error (condition)
                         ;; Dropping a master nobody holds answers EINVAL, and after
                         ;; the restore above has said the card is gone that is the
                         ;; same fact rather than a second failure.
                         (unless (drm-scanout-master-loss scanout)
                           (error condition))))))
          (setf (drm-scanout-master-p scanout) nil)))
      ;; Once the kernel has taken master away there is nothing left in this teardown
      ;; that is ours to insist on: the CRTC and the framebuffers belong to whoever
      ;; has the screen now, and the kernel frees what the descriptor holds.  The
      ;; refusals are kept on the scanout so the teardown of a screen somebody else
      ;; took is still evidence, and are not signalled.
      (when failures
        (if (drm-scanout-master-loss scanout)
            (setf (drm-scanout-release-refusals scanout) (nreverse failures))
            (error (first (last failures)))))))
  (values))

;;; ---------------------------------------------------------------------------
;;; The cursor in the frame: rendering into the scanout
;;; ---------------------------------------------------------------------------
;;
;; A session with no cursor plane draws the pointer into the same mapping the CRTC
;; scans out of, as the last thing the scene draws; a session with one leaves it to
;; the plane (further down this file).  Either way the *scene* render below is what a
;; frame is, and two facts make that a function of its own rather than a line in a
;; compositor.
;;
;;   1. The buffer's pitch is the driver's, not the width's.  A dumb buffer at
;;      3840x2160 on one monitor has pitch 15360 (= width * 4), but the kernel is
;;      allowed to pad it, and every write goes through the target's stride.  A
;;      picture drawn as if stride were width * 4 is a sheared picture, and a clip
;;      that ignores the padding writes into a row it does not own.
;;   2. The scene already draws the cursor last, at the output's scale, with the
;;      client's image or the built-in arrow.  So "the cursor in the scanout" is not
;;      a second renderer: it is the same scene render, given a target over the
;;      scanout buffer instead of an in-memory one.  This is the function that says
;;      so, and the only place that knows both halves.

(defun drm-scanout-target (buffer)
  "A pixman target over BUFFER's mapping, at the driver's pitch.

The mapping belongs to the dumb buffer: the target borrows it, and DESTROY-TARGET
frees only the pixman image.  That is the contract MAKE-TARGET-OVER-POINTER states, and
it is why this can be done per frame without copying 33 MB."
  (render:make-target-over-pointer (dumb-buffer-mapping buffer)
                                   (dumb-buffer-width buffer)
                                   (dumb-buffer-height buffer)
                                   :stride (dumb-buffer-pitch buffer)))

(defun drm-scanout-render (scanout scene buffer &key damage (background #xFF000000))
  "Draw SCENE into BUFFER (one of SCANOUT's) and return the surfaces to release.

DAMAGE is a region in device pixels, or NIL for the whole buffer.  The background is
painted only on a full repaint: a damaged frame must leave the rest of the buffer as
it was, or the buffer's age stops meaning anything.  The scene draws the cursor last,
into this mapping, whenever the pointer is composited here rather than put on a plane.

Nothing is presented here.  DRM-SCANOUT-PRESENT is what flips and waits for the
kernel's vblank: drawing and presenting are separate so a compositor can draw the
next frame while the last is being scanned out, and so a test can read the pixels
back from the mapping before they ever reach a display."
  (declare (ignore scanout))
  (let ((target (drm-scanout-target buffer)))
    (unwind-protect
         (progn
           (unless damage
             (render:fill-target target background))
           (scene:scene-render-items scene target :damage damage))
      (render:destroy-target target))))

;;; ---------------------------------------------------------------------------
;;; The kernel calls
;;; ---------------------------------------------------------------------------

(defmethod drm-inventory ((device drm-device) &key (probe t))
  (read-inventory device :probe probe))

(defun drm-hotplug-key (device)
  "What is plugged into DEVICE now, from a fresh enumeration that does not probe.

Read-only, and allowed without master, which is what makes it usable as a poll while
a compositor is presenting on the card.  The poll asks for the *current* connector state
rather than forcing a probe: a probe is an EDID read over I2C, measured at up to 185 ms on
this card, and this runs once a second inside the loop every frame is drawn in.  The
state is still the kernel's own -- it probes at hotplug and at open -- so a cable that
moved is a different key, which is the only question a poll asks."
  (drm-inventory-hotplug-key (drm-inventory device :probe nil)))

(defmethod drm-claim-dumb ((device drm-device) width height bits-per-pixel)
  (cffi:with-foreign-objects ((handle :uint32) (pitch :uint32) (size :uint64))
    (setf (cffi:mem-ref handle :uint32) 0
          (cffi:mem-ref pitch :uint32) 0
          (cffi:mem-ref size :uint64) 0)
    (let ((result (%drm-mode-create-dumb-buffer (device-fd device) width height
                                               bits-per-pixel 0 handle pitch size)))
      (when (minusp result)
        (drm-failed 'drm-mode-create-dumb-buffer
                    :errno (result-errno result) :path (drm-device-path device)))
      (values (cffi:mem-ref handle :uint32)
              (cffi:mem-ref pitch :uint32)
              (cffi:mem-ref size :uint64)))))

(defmethod drm-map-dumb-memory ((device drm-device) handle size)
  (cffi:with-foreign-object (offset :uint64)
    (setf (cffi:mem-ref offset :uint64) 0)
    (let ((result (%drm-mode-map-dumb-buffer (device-fd device) handle offset)))
      (when (minusp result)
        (drm-failed 'drm-mode-map-dumb-buffer
                    :errno (result-errno result) :path (drm-device-path device)))
      (handler-case
          (ffi:map-file (device-fd device) size
                        :offset (cffi:mem-ref offset :uint64)
                        :protection (logior ffi:+prot-read+ ffi:+prot-write+))
        (ffi:io-error (condition)
          (drm-failed 'mmap :errno (ffi:io-error-errno condition)
                            :path (drm-device-path device)))))))

(defmethod drm-unmap-dumb-memory ((device drm-device) (buffer dumb-buffer))
  (declare (ignore device))
  (ffi:unmap-file (dumb-buffer-mapping buffer) (dumb-buffer-size buffer)))

(defmethod drm-allocate-framebuffer ((device drm-device) (buffer dumb-buffer))
  (cffi:with-foreign-object (id :uint32)
    (setf (cffi:mem-ref id :uint32) 0)
    (let ((result (%drm-mode-add-fb (device-fd device)
                                    (dumb-buffer-width buffer)
                                    (dumb-buffer-height buffer)
                                    (dumb-buffer-depth buffer)
                                    (dumb-buffer-bits-per-pixel buffer)
                                    (dumb-buffer-pitch buffer)
                                    (dumb-buffer-handle buffer)
                                    id)))
      (when (minusp result)
        (drm-failed 'drm-mode-add-fb
                    :errno (result-errno result) :path (drm-device-path device)))
      (cffi:mem-ref id :uint32))))

(defmethod drm-release-framebuffer ((device drm-device) id)
  (let ((result (%drm-mode-remove-fb (device-fd device) id)))
    (when (minusp result)
      (drm-failed 'drm-mode-rmfb
                  :errno (result-errno result) :path (drm-device-path device))))
  (values))

(defmethod drm-release-dumb ((device drm-device) handle)
  (let ((result (%drm-mode-destroy-dumb-buffer (device-fd device) handle)))
    (when (minusp result)
      (drm-failed 'drm-mode-destroy-dumb-buffer
                  :errno (result-errno result) :path (drm-device-path device))))
  (values))

;;; The four calls that change the screen, and the one that waits for them.

(defmethod drm-query-master ((device drm-device))
  "What was recorded, for a device that is still open -- see DRM-REFRESH-MASTER.

The kernel is not asked: libdrm's drmIsMaster would try to take master as its way of
answering, and this project does not take a screen to ask a question about one."
  (and (drm-device-open-p device)
       (drm-device-master-p device)))

(defmethod drm-request-master ((device drm-device))
  (let ((result (%drm-set-master (device-fd device))))
    (when (minusp result)
      (drm-failed :take-master
                  :errno (result-errno result) :path (drm-device-path device))))
  (values))

(defmethod drm-release-master ((device drm-device))
  (let ((result (%drm-drop-master (device-fd device))))
    (when (minusp result)
      (drm-failed :drop-master
                  :errno (result-errno result) :path (drm-device-path device))))
  (values))

(defmethod drm-program-crtc ((device drm-device) crtc-id framebuffer-id x y connector-ids mode)
  "SETCRTC.  CONNECTOR-IDS NIL and MODE NIL is the kernel's way of switching a
CRTC off, which is a state a restore has to be able to ask for."
  (cffi:with-foreign-object (mode-info '(:struct drm-mode-info))
    (let ((mode-pointer (cffi:null-pointer))
          (connectors (cffi:null-pointer))
          (count 0))
      (when mode
        (write-mode-info mode mode-info)
        (setf mode-pointer mode-info))
      (unwind-protect
           (progn
             (when (plusp (length connector-ids))
               (setf count (length connector-ids)
                     connectors (cffi:foreign-alloc :uint32 :count count))
               (loop for id in connector-ids
                     for index from 0
                     do (setf (cffi:mem-aref connectors :uint32 index) id)))
             (let ((result (%drm-mode-set-crtc (device-fd device) crtc-id framebuffer-id
                                               x y connectors count mode-pointer)))
               (when (minusp result)
                 (drm-failed :program-crtc
                             :errno (result-errno result)
                             :path (drm-device-path device)))))
        (unless (cffi:null-pointer-p connectors)
          (cffi:foreign-free connectors))))))

(defmethod drm-queue-page-flip ((device drm-device) crtc-id framebuffer-id user-data
                               &key async-p)
  (let ((result (%drm-mode-page-flip
                 (device-fd device) crtc-id framebuffer-id
                 (if async-p
                     (logior +page-flip-event+ +page-flip-async+)
                     +page-flip-event+)
                 (cffi:make-pointer (or user-data 0)))))
    (when (minusp result)
      (drm-failed :queue-page-flip
                  :errno (result-errno result) :path (drm-device-path device))))
  (values))

(defmethod drm-read-events ((device drm-device) &key (timeout-ms -1))
  "One read(2)'s worth of events, parsed.  Waits at most TIMEOUT-MS for the
descriptor to be readable; -1 waits until it is."
  (let ((wait (ffi:poll-fd (device-fd device) :timeout-ms timeout-ms)))
    (case wait
      (:read
       (cffi:with-foreign-object (buffer :uint8 +event-buffer-size+)
         (multiple-value-bind (count eof)
             (ffi:read-into-pointer (device-fd device) buffer +event-buffer-size+)
           (declare (ignore eof))
           (let* ((fresh (ffi:mapped-octets buffer 0 count))
                  (leftover (drm-device-event-leftovers device))
                  (octets (if leftover
                              (concatenate '(vector (unsigned-byte 8)) leftover fresh)
                              fresh)))
             (multiple-value-bind (events consumed) (parse-drm-events octets)
               (setf (drm-device-event-leftovers device)
                     (if (< consumed (length octets))
                         (subseq octets consumed)
                         nil))
               events)))))
      (:timeout '())
      (t (error 'drm-error :operation :read-events :errno nil
                             :path (drm-device-path device))))))

;;; ---------------------------------------------------------------------------
;;; The kernel's own view: sysfs
;;; ---------------------------------------------------------------------------
;;
;; libdrm's view of the card and the kernel's are two independent witnesses, and
;; the gate compares them.  Reading sysfs is also how a probe answers questions
;; about a card it cannot open at all, which is the case on a machine whose session
;; has not handed over the node.

(defun read-file-or-nil (path)
  (let ((file (uiop:probe-file* path)))
    (when file
      (string-trim '(#\Newline #\Space #\Tab #\Return)
                   (uiop:read-file-string file)))))

(defun directory-name (directory)
  "The last component of DIRECTORY's pathname: `card1-HDMI-A-1', `card1'."
  (let ((parts (pathname-directory (uiop:ensure-directory-pathname directory))))
    (and parts (car (last parts)))))

(defun drm-sysfs-cards (&key (root "/sys/class/drm"))
  "The cards under ROOT, as names such as `card1'.

Connector directories (`card1-HDMI-A-1') and render nodes are not cards: a card
is the node whose name is `card' followed only by digits."
  (let ((directory (uiop:probe-file* (uiop:ensure-directory-pathname root))))
    (sort (loop for entry in (and directory (uiop:subdirectories directory))
                for name = (directory-name entry)
                when (and name (> (length name) 4)
                          (uiop:string-prefix-p "card" name)
                          (every #'digit-char-p (subseq name 4)))
                  collect name)
          #'string<)))

(defun drm-sysfs-state (card &key (root "/sys/class/drm"))
  "The kernel's view of CARD's connectors: one plist per connector.

Each plist has :NAME, :STATUS, :ENABLED, :DPMS and :MODES as the files spell
them, so that comparing it with libdrm's view compares two witnesses instead of
asking one arithmetic the same question twice."
  (let ((directory (uiop:probe-file* (uiop:ensure-directory-pathname root)))
        (prefix (concatenate 'string card "-")))
    (loop for entry in (and directory (uiop:subdirectories directory))
          for name = (directory-name entry)
          when (and name (> (length name) (length prefix))
                    (uiop:string-prefix-p prefix name))
            collect (let ((connector (subseq name (length prefix))))
                      (flet ((file (file-name)
                               (merge-pathnames file-name
                                                (uiop:ensure-directory-pathname entry))))
                        (list :name connector
                              :status (read-file-or-nil (file "status"))
                              :enabled (read-file-or-nil (file "enabled"))
                              :dpms (read-file-or-nil (file "dpms"))
                              :modes (let ((text (read-file-or-nil (file "modes"))))
                                       (if (or (null text) (zerop (length text)))
                                           '()
                                           (uiop:split-string text :separator '(#\Newline))))))))))

(defun drm-sysfs-driver-name (card &key (root "/sys/class/drm"))
  "The driver the kernel bound to CARD, from its uevent: `amdgpu', `i915'.

A second witness for what drmGetVersion calls the driver name, and the one a
person can read without opening anything.  NIL when the card has no uevent (a
virtual or leased device may not)."
  (let ((text (read-file-or-nil (format nil "~A/~A/device/uevent"
                                        (string-right-trim "/" root) card))))
    (loop for line in (and text (uiop:split-string text :separator '(#\Newline)))
          when (uiop:string-prefix-p "DRIVER=" line)
            return (subseq line (length "DRIVER=")))))

(defun drm-driver-at (path)
  "The driver's own name for the card at PATH (`vkms', `amdgpu'), opening and
closing it.

The kernel's uevent is not always the same answer: vkms presents as a faux device
and /sys reports `faux_driver', while libdrm and the driver itself say `vkms'.
A program deciding whether a card is a test bed or somebody's screen needs the
name the driver answers to, so this asks the card."
  (let ((device (open-drm-device path)))
    (unwind-protect (drm-device-driver-name device)
      (close-drm-device device))))

(defun drm-device-paths (&key (directory "/dev/dri"))
  "The card nodes in DIRECTORY, sorted: `card0', `card1'.

Not render nodes and not control nodes: this module programs CRTCs, and a render
node has none."
  (let ((path (uiop:probe-file* (uiop:ensure-directory-pathname directory))))
    (sort (loop for entry in (and path (uiop:directory-files path))
                for name = (file-namestring entry)
                when (and (uiop:string-prefix-p "card" name)
                          (> (length name) 4)
                          (every #'digit-char-p (subseq name 4)))
                  collect (namestring entry))
          #'string<)))
