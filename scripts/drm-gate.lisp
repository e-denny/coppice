;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The DRM gate: a real card, its connector, a mode, and a scanout-sized dumb
;;;; buffer -- without setcrtc and without DRM master.
;;;;
;;;; Run by scripts/drm-gate.sh.  Exit status: 0 pass, 1 fail, 77 skip.  A skip
;;;; is "no card" or "this user was not given the card": EACCES is the difference
;;;; between not a DRM machine and not this user's session, and neither is a
;;;; failure of the code.
;;;;
;;;; What makes this a check rather than a rehearsal of the gate's own arithmetic:
;;;; the kernel's view and libdrm's are compared to each other.  /sys/class/drm/
;;;; cardN-<connector>/{status,enabled,modes} is a second witness for the
;;;; connector list, the plug state and the mode table, and the uevent names the
;;;; driver independently of drmGetVersion.  The buffer half is checked through
;;;; the renderer that will draw the frame: pixels are painted into the dumb
;;;; buffer's mapping with pixman and read back, so a wrong pitch or a mapping
;;;; that is not the buffer shows up as a wrong pixel rather than as a quiet
;;;; success.
;;;;
;;;; What makes it safe to run on the machine someone is using: nothing here sets
;;;; a mode, flips a page, or asks to be master.  The probe proves that in the
;;;; only way a probe can -- the connector state from sysfs is identical before
;;;; and after, the device reports that it was never master, and the descriptor
;;;; count is flat.

(asdf:load-system "cl-compositor-framework")

(in-package #:cl-user)

(defparameter *checks* 0)
(defparameter *failures* 0)

(defun check (value description &rest arguments)
  "Record one assertion and its outcome.

VALUE is the assertion's result and is true when the check passes.  DESCRIPTION is a
format control string and ARGUMENTS are its format arguments; together they name the
check in the transcript.  VALUE is computed by the caller, in the caller's scope,
before this function is entered, so a check cannot pass because its arguments were
reassembled wrongly.  Returns VALUE."
  (incf *checks*)
  (if value
      (format t "  ok   ~A~%" (apply #'format nil description arguments))
      (progn
        (incf *failures*)
        (format t "  FAIL ~A~%" (apply #'format nil description arguments)))))

(defun note (description &rest arguments)
  (format t "       ~A~%" (apply #'format nil description arguments)))

(defun skip (description &rest arguments)
  (format t "drm-gate: skip ~A~%" (apply #'format nil description arguments))
  (uiop:quit 77))

(defun finish (summary &rest arguments)
  (format t "~&drm-gate: ~D checks, ~D failed~%" *checks* *failures*)
  (if (plusp *failures*)
      (uiop:quit 1)
      (progn
        (format t "drm-gate: ~A~%" (apply #'format nil summary arguments))
        (uiop:quit 0))))

(defun fd-count ()
  (length (uiop:directory-files #p"/proc/self/fd/")))

(defun card-of (path)
  "The sysfs card name for a /dev/dri/cardN device path.

PATH is a device node such as /dev/dri/card0 and the returned name is `card0', the
directory under /sys/class/drm that the kernel's own view is read from."
  (file-namestring path))

(defun writeback-connector-p (entry)
  "Reports whether ENTRY describes a writeback connector.

ENTRY is one connector plist as cf.backend.drm:drm-sysfs-state returns it, and the
answer is true when its :NAME is a writeback connector.  Writeback connectors appear
in /sys/class/drm/cardN-Writeback-M and are not in GETRESOURCES' connector list at
all: they are configured through atomic properties and are not drmModeConnectors.
Comparing them with the inventory would compare two different questions, so they are
left out of the comparison and named here instead of being silently dropped."
  (uiop:string-prefix-p "Writeback-" (getf entry :name)))

(defun framebuffer-connectors (state)
  "The /sys connectors libdrm is supposed to know about: everything but writeback.

STATE is a connector list as cf.backend.drm:drm-sysfs-state returns it.  Returns that
list without its writeback entries, in the order sysfs printed them, so that it can be
compared with the inventory's connector list question for question."
  (remove-if #'writeback-connector-p state))

(defun sysfs-sizes (strings)
  "Mode sizes from a sysfs modes file, with a trailing `i' removed.

STRINGS are the lines of the connector's `modes' file.  sysfs prints an interlaced
mode as 1920x1080i and one libdrm struct carries hdisplay 1920, vdisplay 1080 and a
flag, so the comparison has to be about the size and not about the spelling.
Returns the sizes as strings, in file order."
  (mapcar (lambda (string)
            (if (uiop:string-suffix-p string "i")
                (subseq string 0 (1- (length string)))
                string))
          strings))

(defun probe-connector (device connector)
  "Probe the dumb-buffer half for one connected connector.

DEVICE is an open DRM device and CONNECTOR is one of its connected connectors.  The
buffer is allocated at the size of the mode CONNECTOR would be programmed with,
painted through the renderer, read back pixel by pixel, named as a framebuffer and
unnamed again, then exported and imported back as a dma-buf; everything is released
before the function returns.  Records its checks and returns no useful value."
  (let* ((name (cf.backend.drm:drm-connector-name connector))
         (mode (cf.backend.drm:drm-pick-mode connector))
         (width (cf.backend.drm:drm-mode-hdisplay mode))
         (height (cf.backend.drm:drm-mode-vdisplay mode))
         (buffer (cf.backend.drm:drm-create-dumb device width height)))
    (unwind-protect
         (progn
           (check (>= (cf.backend.drm:dumb-buffer-pitch buffer) (* 4 width))
                  "~A: a ~Dx~D dumb buffer has a pitch of at least 4 x ~D (~D)"
                  name width height width (cf.backend.drm:dumb-buffer-pitch buffer))
           (check (and (>= (cf.backend.drm:dumb-buffer-size buffer)
                           (cf.backend.drm:dumb-buffer-minimum-size buffer))
                       (< (cf.backend.drm:dumb-buffer-size buffer)
                          (* 1024 1024 512)))
                  "~A: ~D bytes, at least pitch x height and under half a gigabyte"
                  name (cf.backend.drm:dumb-buffer-size buffer))
           (cf.backend.drm:drm-map-dumb device buffer)
           (check (cf.backend.drm:dumb-buffer-mapped-p buffer) "~A: the buffer mapped" name)
           ;; Paint through the renderer that will draw the frame: a background,
           ;; then a rectangle at the origin.
           (let ((target (cf.render:make-target-over-pointer
                          (cf.backend.drm:dumb-buffer-mapping buffer)
                          width height
                          :stride (cf.backend.drm:dumb-buffer-pitch buffer))))
             (unwind-protect
                  (progn
                    (cf.render:fill-target target #xFF101820)
                    (cf.render:fill-rect target 0 0 64 48 #xFFFF8000))
               (cf.render:destroy-target target)))
           (check (= #xFFFF8000 (cf.backend.drm:dumb-buffer-pixel buffer 0 0))
                  "~A: pixel (0,0) is the rectangle we drew" name)
           (check (= #xFFFF8000 (cf.backend.drm:dumb-buffer-pixel buffer 63 47))
                  "~A: pixel (63,47) is inside it" name)
           (check (and (= #xFF101820 (cf.backend.drm:dumb-buffer-pixel buffer (1- width) (1- height)))
                       (= #xFF101820 (cf.backend.drm:dumb-buffer-pixel buffer 64 48)))
                  "~A: the last pixel (~D,~D) and the one past the rectangle are the background"
                  name (1- width) (1- height))
           (let ((id (cf.backend.drm:drm-add-framebuffer device buffer)))
             (check (plusp id) "~A: ADDFB named it framebuffer ~D" name id)
             (note "dumb buffer: ~Dx~D, pitch ~D, ~D bytes, framebuffer ~D"
                   width height (cf.backend.drm:dumb-buffer-pitch buffer)
                   (cf.backend.drm:dumb-buffer-size buffer) id))
           (cf.backend.drm:drm-remove-framebuffer device buffer)
           (check (not (cf.backend.drm:dumb-buffer-framebuffer-p buffer))
                  "~A: RMFB forgot it" name)
           (probe-dmabuf-framebuffer device buffer name))
      (cf.backend.drm:drm-destroy-dumb device buffer)
      (check (and (not (cf.backend.drm:dumb-buffer-mapped-p buffer))
                  (not (cf.backend.drm:dumb-buffer-framebuffer-p buffer)))
             "~A: destroyed with neither a mapping nor a framebuffer left" name))))

(defun probe-plane-in-formats (device plane name)
  "What PLANE will *scan*, not just sample: its IN_FORMATS, read and parsed.

The property-enum answer -- a fourcc the plane may sample -- is one question; this is
the other: which memory layouts that fourcc may arrive in.  Direct scanout needs the
pair, because a GPU client's buffer is tiled and its modifier is the only description
of how.  Nothing is set and nothing is scanned; the blob is read and parsed.

DEVICE is an open DRM device and NAME labels the output in the transcript.  XRGB8888
with an explicit LINEAR modifier is checked; whether the table also lists
DRM_FORMAT_MOD_INVALID, and which tiled layouts are offered, are only noted.
Returns no useful value."
  (multiple-value-bind (formats modifiers)
      (cf.backend.drm:drm-plane-in-formats device (cf.backend.drm:drm-plane-id plane))
    (check (and formats (member #x34325258 formats))
           "~A: plane ~D's IN_FORMATS lists ~D format(s), XRGB8888 among them"
           name (cf.backend.drm:drm-plane-id plane) (length formats))
    (when formats
      (let ((linear (find 0 modifiers :key #'car :test #'=))
            (invalid (find cf.backend.drm:+drm-format-mod-invalid+ modifiers
                           :key #'car :test #'=)))
        (check (and linear (member #x34325258 (cdr linear)))
               "~A: and it scans XRGB8888 with an explicit LINEAR modifier (~D modifier(s) listed)"
               name (length modifiers))
        ;; Whether the table also lists DRM_FORMAT_MOD_INVALID -- "no modifier at all,
        ;; any layout" -- is the driver's choice and not a defect either way: this card
        ;; does not list it, and ADDFB2 without a modifier is still accepted (the
        ;; dma-buf probe measures that separately).  Recorded, not asserted.
        (let ((tiled (loop for (modifier . supported) in modifiers
                           when (and (/= modifier 0) (member #x34325258 supported))
                             collect (format nil "#x~16,'0X" modifier))))
          (note "IN_FORMATS: ~D formats, ~D modifiers, LINEAR ~:[not ~;~]listed explicitly, MOD_INVALID ~:[not listed~;listed~]; tiled XRGB8888: ~A"
                (length formats) (length modifiers)
                (and linear t) (and invalid t)
                (or (and tiled (format nil "~{~A~^ ~}" tiled)) "none")))))))

(defun probe-dmabuf-framebuffer (device buffer name)
  "Ask, without master, whether this card can turn a dma-buf into a framebuffer.

Direct scanout needs one thing before any plane is switched: a client's dma-buf named
to a CRTC as a framebuffer, with the format and layout it was produced with.  That is
PRIME_FD_TO_HANDLE plus ADDFB2, and the question is the card's, not the gate's: a
driver may refuse the modifier, the fourcc, or both.

DEVICE is an open DRM device, BUFFER is the dumb buffer that is exported and imported
straight back, and NAME labels the output in the transcript.  A dumb buffer is the
smallest thing that answers the question: the pixels are irrelevant here, the
*naming* is the subject.  Nothing is set on a CRTC, so nothing on screen changes.
Returns no useful value."
  (let ((descriptor (cf.backend.drm:drm-export-dmabuf device buffer)))
    (check (and (integerp descriptor) (not (minusp descriptor)))
           "~A: the buffer exports as a dma-buf descriptor (~D)" name descriptor)
    (when (and (integerp descriptor) (not (minusp descriptor)))
      (let* ((handle (cf.backend.drm:drm-import-dmabuf device descriptor))
             (own (cf.backend.drm:dumb-buffer-handle buffer))
             (shared (= handle own)))
        (check (plusp handle) "~A: and imports back as GEM handle ~D" name handle)
        (note "dma-buf: descriptor ~D -> handle ~D (~:[a second reference~;the same GEM object~])"
              descriptor handle (if shared 0 1))
        (let ((fourcc (cf.backend.drm:dumb-buffer-fourcc buffer)))
          (flet ((named (modifier)
                   (handler-case
                       (let ((id (cf.backend.drm:drm-add-framebuffer2
                                  device
                                  :width (cf.backend.drm:dumb-buffer-width buffer)
                                  :height (cf.backend.drm:dumb-buffer-height buffer)
                                  :fourcc fourcc :handle handle
                                  :pitch (cf.backend.drm:dumb-buffer-pitch buffer)
                                  :modifier modifier)))
                         (cf.backend.drm:drm-release-framebuffer device id)
                         id)
                     (error () nil))))
            (let ((id (named nil)))
              (check id "~A: ADDFB2 names it as fourcc #x~8,'0X, framebuffer ~@[~D~]"
                     name fourcc id))
            (let ((id (named cf.backend.drm:+drm-format-mod-linear+)))
              (check id
                     "~A: and with an explicit LINEAR modifier, framebuffer ~@[~D~]"
                     name id))))
        ;; A handle shared with the buffer itself is not closed here: the buffer
        ;; still needs it.
        (unless shared
          (cf.backend.drm:drm-release-dmabuf-import device handle))))))

(defun probe-atomic (device inventory)
  "Probe the atomic half without taking the screen: properties, planes, one request.

DEVICE is an open DRM device and INVENTORY is its enumeration.  Nothing here changes
the card: a modeset is *built* -- every property a real one needs, in one request --
and committed with TEST_ONLY, which runs the kernel's checks and applies none of
them.  Without master the kernel refuses the commit itself, which is the expected
answer on a machine somebody is using; what the check records is that the whole
request marshalled and that the refusal came from the kernel's permissions rather
than from a property that was not found.  Returns NIL; a driver without atomic
commits is noted and the function returns before any check is recorded."
  (let ((atomic-p (cf.backend.drm:drm-atomic-available-p device)))
    (note "atomic commits: ~A" (if atomic-p "yes" "no"))
    (unless atomic-p
      (note "this driver does not commit atomically; the atomic checks are skipped")
      (return-from probe-atomic nil))
    (let* ((planes (cf.backend.drm:drm-planes device))
           (types (mapcar #'cf.backend.drm:drm-plane-type planes)))
      (check (plusp (length planes)) "~D planes are listed with universal planes on"
             (length planes))
      (check (not (member :unknown types))
             "every plane's type came from its own `type' property (~A)"
             (remove-duplicates types))
      (check (member :primary types) "the card has primary planes")
      (dolist (connector (cf.backend.drm:drm-inventory-connected-connectors inventory))
        (let* ((name (cf.backend.drm:drm-connector-name connector))
               (crtc-id (cf.backend.drm:drm-scanout-crtc inventory connector))
               (primary (cf.backend.drm:drm-plane-for-crtc device crtc-id :primary))
               (cursor (cf.backend.drm:drm-plane-for-crtc device crtc-id :cursor)))
          (check (not (null primary)) "~A: CRTC ~D has a primary plane (~A)" name crtc-id
                 (and primary (cf.backend.drm:drm-plane-id primary)))
          (check (not (null cursor)) "~A: and a cursor plane (~A)" name
                 (and cursor (cf.backend.drm:drm-plane-id cursor)))
          (when primary
            (check (member #x34325258 (cf.backend.drm:drm-plane-formats primary))
                   "~A: the primary plane can sample XRGB8888" name)
            (probe-plane-in-formats device primary name)
            (check (subsetp '("CRTC_ID" "FB_ID" "SRC_X" "SRC_Y" "SRC_W" "SRC_H"
                              "CRTC_X" "CRTC_Y" "CRTC_W" "CRTC_H")
                            (cf.backend.drm:drm-property-names
                             device (cf.backend.drm:drm-plane-id primary)
                             :object-type cf.backend.drm:+drm-mode-object-plane+)
                            :test #'string=)
                   "~A: the primary plane has the two rectangles an atomic commit names"
                   name))
          (when cursor
            (check (member #x34325241 (cf.backend.drm:drm-plane-formats cursor))
                   "~A: the cursor plane takes ARGB8888, so a pointer has transparency"
                   name))
          (check (subsetp '("ACTIVE" "MODE_ID")
                          (cf.backend.drm:drm-property-names device crtc-id)
                          :test #'string=)
                 "~A: CRTC ~D has ACTIVE and MODE_ID" name crtc-id)
          (check (member "CRTC_ID"
                         (cf.backend.drm:drm-property-names
                          device (cf.backend.drm:drm-connector-id connector)
                          :object-type cf.backend.drm:+drm-mode-object-connector+)
                         :test #'string=)
                 "~A: the connector has a CRTC_ID" name)
          (when (and primary cursor)
            (probe-atomic-request device connector crtc-id primary cursor)))))
    (multiple-value-bind (width height)
        (let ((fake (make-instance 'cf.backend.drm:drm-scanout
                                   :device device :crtc-id 0 :connector nil
                                   :mode nil :buffers (vector))))
          (cf.backend.drm:drm-scanout-cursor-size fake))
      (check (and (plusp width) (plusp height))
             "the cursor plane's picture is ~Dx~D" width height))))

(defun probe-atomic-request (device connector crtc-id primary cursor)
  "Build a full modeset and commit it TEST_ONLY: the kernel must answer, not crash.

The request is the one DRM-ATOMIC-SET-MODE builds, minus its commit: the connector's
CRTC_ID, the CRTC's ACTIVE and MODE_ID, and the primary plane's framebuffer and two
rectangles.  A refusal is not the check failing -- being refused is what a card
somebody else is presenting does -- so the check is that the answer is *one of* the
two the kernel can give without a bug.

DEVICE is an open DRM device, CONNECTOR is a connected connector, CRTC-ID is the CRTC
that drives it and PRIMARY is that CRTC's primary plane.  CURSOR is unused: this
request names no cursor plane.  Returns no useful value."
  (declare (ignore cursor))
  (let* ((connector-id (cf.backend.drm:drm-connector-id connector))
         (mode (cf.backend.drm:drm-pick-mode connector))
         (width (cf.backend.drm:drm-mode-hdisplay mode))
         (height (cf.backend.drm:drm-mode-vdisplay mode))
         (buffer (cf.backend.drm:drm-create-dumb device (min width 64) (min height 64))))
    (unwind-protect
         (progn
           (cf.backend.drm:drm-map-dumb device buffer)
           (cf.backend.drm:drm-add-framebuffer device buffer)
           (let ((outcome
                   (handler-case
                       (progn
                         (cf.backend.drm::with-atomic-request (request device)
                           (let ((blob (cf.backend.drm:drm-mode-blob device mode)))
                             (unwind-protect
                                  (progn
                                    (cf.backend.drm:atomic-set-connector
                                     device request connector-id "CRTC_ID" crtc-id)
                                    (cf.backend.drm:atomic-set-crtc
                                     device request crtc-id "ACTIVE" 1)
                                    (cf.backend.drm:atomic-set-crtc
                                     device request crtc-id "MODE_ID" blob)
                                    (cf.backend.drm:atomic-set-plane
                                     device request (cf.backend.drm:drm-plane-id primary)
                                     "CRTC_ID" crtc-id)
                                    (cf.backend.drm:atomic-set-plane
                                     device request (cf.backend.drm:drm-plane-id primary)
                                     "FB_ID"
                                     (cf.backend.drm:dumb-buffer-framebuffer-id buffer))
                                    (cf.backend.drm:atomic-set-plane-rect
                                     device request (cf.backend.drm:drm-plane-id primary)
                                     :src-x 0 :src-y 0
                                     :src-width (cf.backend.drm:dumb-buffer-width buffer)
                                     :src-height (cf.backend.drm:dumb-buffer-height buffer)
                                     :crtc-x 0 :crtc-y 0
                                     :crtc-width (cf.backend.drm:dumb-buffer-width buffer)
                                     :crtc-height (cf.backend.drm:dumb-buffer-height buffer))
                                    (cf.backend.drm:atomic-commit
                                     device request
                                     (logior cf.backend.drm:+atomic-test-only+
                                             cf.backend.drm:+atomic-allow-modeset+)))
                               (cf.backend.drm:drm-destroy-blob device blob))))
                         :accepted)
                     (cf.backend.drm::drm-error (condition)
                       (list :refused
                             (cf.backend.drm::drm-error-operation condition)
                             (cf.backend.drm::drm-error-errno condition))))))
             (check (or (eq :accepted outcome)
                        (member (third outcome)
                                (list wayland.ffi:+eacces+ wayland.ffi:+eperm+)))
                    "~A: a full modeset request reaches the kernel (~A)"
                    (cf.backend.drm:drm-connector-name connector)
                    (if (eq :accepted outcome)
                        "TEST_ONLY accepted: this process already has master"
                        (format nil "refused with errno ~D, as a card in use should be"
                                (third outcome))))
             (when (eq :accepted outcome)
               (note "a test-only commit was accepted; nothing was applied"))))
      (cf.backend.drm:drm-destroy-dumb device buffer))))

(defun check-inventory (inventory sysfs-before)
  "Check everything enumeration claims against the kernel's own view.

INVENTORY is a device's enumeration and SYSFS-BEFORE is the connector state read from
/sys/class/drm before the device was opened.  Connectors, ids, modes, CRTCs and the
referential integrity between them are compared with sysfs and with each other.
Returns no useful value."
  (let ((connectors (cf.backend.drm:drm-inventory-connectors inventory))
        (crtcs (cf.backend.drm:drm-inventory-crtcs inventory))
        (encoders (cf.backend.drm:drm-inventory-encoders inventory))
        (framebuffers (cf.backend.drm:drm-inventory-framebuffers inventory)))
    (check (and (plusp (length crtcs)) (plusp (length connectors)) (plusp (length encoders)))
           "~D CRTCs, ~D connectors, ~D encoders, ~D framebuffers"
           (length crtcs) (length connectors) (length encoders) (length framebuffers))
    (check (= (length sysfs-before) (length connectors))
           "every connector sysfs lists is in the inventory (~D)"
           (length connectors))

    (dolist (entry sysfs-before)
      (let* ((name (getf entry :name))
             (connector (cf.backend.drm:drm-inventory-connector inventory name)))
        (check (not (null connector)) "~A is in the inventory" name)
        (when connector
          (check (string= (cf.backend.drm:drm-connector-status-string connector)
                          (getf entry :status))
                 "~A: libdrm says ~A and /sys says ~A"
                 name (cf.backend.drm:drm-connector-status-string connector)
                 (getf entry :status))
          (check (integerp (cf.backend.drm:drm-connector-id connector))
                 "~A: has a kernel id (~D)" name (cf.backend.drm:drm-connector-id connector))
          (when (cf.backend.drm:drm-connector-connected-p connector)
            (let ((modes (cf.backend.drm:drm-connector-modes connector))
                  (sysfs-modes (getf entry :modes)))
              (check (plusp (length modes)) "~A is connected and offers ~D modes"
                     name (length modes))
              ;; The kernel's sysfs file prints the connector's whole mode table;
              ;; the GETCONNECTOR ioctl answers with the probed subset, which is
              ;; the smaller list.  So the count is bounded, and every mode libdrm
              ;; reports has to be one the kernel also lists.
              (check (<= (length modes) (length sysfs-modes))
                     "~A: libdrm reports ~D of the ~D modes /sys lists"
                     name (length modes) (length sysfs-modes))
              (check (every (lambda (mode)
                              (member (format nil "~Dx~D"
                                              (cf.backend.drm:drm-mode-hdisplay mode)
                                              (cf.backend.drm:drm-mode-vdisplay mode))
                                      (sysfs-sizes sysfs-modes)
                                      :test #'string=))
                            modes)
                     "~A: every mode libdrm reports is a size /sys lists" name)
              ;; Totals must exceed the visible size in both directions and the clock
              ;; must be non-zero: a swapped or misread struct slot lands here.
              (check (every (lambda (mode)
                              (and (> (cf.backend.drm:drm-mode-htotal mode)
                                      (cf.backend.drm:drm-mode-hdisplay mode))
                                   (> (cf.backend.drm:drm-mode-vtotal mode)
                                      (cf.backend.drm:drm-mode-vdisplay mode))
                                   (plusp (cf.backend.drm:drm-mode-clock mode))))
                            modes)
                     "~A: every mode has totals larger than its size and a clock" name)
              (check (every (lambda (mode)
                              (< 20000 (cf.backend.drm:drm-mode-refresh-milli-hz mode) 240000))
                            modes)
                     "~A: every refresh is between 20 and 240 Hz" name)
              (let ((preferred (cf.backend.drm:drm-connector-preferred-mode connector)))
                (check (not (null preferred)) "~A nominates a preferred mode" name)
                (when preferred
                  (let ((size (format nil "~Dx~D"
                                      (cf.backend.drm:drm-mode-hdisplay preferred)
                                      (cf.backend.drm:drm-mode-vdisplay preferred))))
                    (note "preferred: ~A ~A, ~D kHz, ~,3F Hz"
                          (cf.backend.drm:drm-mode-name preferred) size
                          (cf.backend.drm:drm-mode-clock preferred)
                          (cf.backend.drm:drm-mode-refresh preferred))
                    (check (member size sysfs-modes :test #'string=)
                           "~A: the preferred mode (~A) is one /sys lists" name size)))))))))

    ;; Referential integrity: every id one object names is an object this
    ;; enumeration found.  A wrong struct offset breaks this immediately.
    (check (every (lambda (connector)
                    (let ((id (cf.backend.drm:drm-connector-encoder-id connector)))
                      (or (zerop id)
                          (not (null (cf.backend.drm:drm-inventory-encoder inventory id))))))
                  connectors)
           "every connector's encoder id names an encoder we enumerated")
    (check (every (lambda (encoder)
                    (let ((id (cf.backend.drm:drm-encoder-crtc-id encoder)))
                      (or (zerop id)
                          (not (null (cf.backend.drm:drm-inventory-crtc inventory id))))))
                  encoders)
           "every encoder's CRTC id names a CRTC we enumerated")

    ;; What each CRTC is doing right now: read-only, and the state a modeset has
    ;; to restore when the screen is given back.
    (dolist (crtc crtcs)
      (let ((mode (cf.backend.drm:drm-crtc-mode crtc)))
        (note "crtc ~D: framebuffer ~D, ~:[no valid mode~;~A, ~Dx~D~]"
              (cf.backend.drm:drm-crtc-id crtc)
              (cf.backend.drm:drm-crtc-buffer-id crtc)
              (and mode t)
              (and mode (cf.backend.drm:drm-mode-name mode))
              (cf.backend.drm:drm-crtc-width crtc)
              (cf.backend.drm:drm-crtc-height crtc))))
    (check (every (lambda (crtc)
                    (and (plusp (cf.backend.drm:drm-crtc-width crtc))
                         (plusp (cf.backend.drm:drm-crtc-height crtc))))
                  (remove-if-not #'cf.backend.drm:drm-crtc-mode-valid-p crtcs))
           "every CRTC with a valid mode reads as a non-empty size")))

;;; ---------------------------------------------------------------------------
;;; The probe
;;; ---------------------------------------------------------------------------
;;
;; The only part of the file that runs on entry: one card is chosen, opened, and
;; measured, and then the machine is compared with the state captured around it.
;; Everything above is a definition; this is the gate, so it is a section of its
;; own.

(let* ((paths (cf.backend.drm:drm-device-paths))
       (descriptors-before (fd-count))
       (candidates (loop for path in paths
                         for card = (card-of path)
                         for state = (framebuffer-connectors
                                      (cf.backend.drm:drm-sysfs-state card))
                         for connected = (find "connected" state
                                               :key (lambda (entry) (getf entry :status))
                                               :test #'string=)
                         for driver = (handler-case (cf.backend.drm:drm-driver-at path)
                                        (cf.backend.drm:drm-error () nil))
                         when (and driver connected)
                           collect (list path card driver state))))
  (unless candidates
    (skip "no /dev/dri/card* with a connected connector~@[ (cards: ~{~A~^, ~})~]"
          paths))
  ;; A real card first when there is one: this check is about the driver's own
  ;; numbers, and a virtual card exists to be the modeset gate's test bed.
  ;; Naming the rest says what was not looked at rather than leaving it to be
  ;; guessed.
  (let ((ordered (sort (copy-list candidates)
                       (lambda (left right)
                         (< (if (cf.backend.drm:drm-virtual-driver-p (third left)) 1 0)
                            (if (cf.backend.drm:drm-virtual-driver-p (third right)) 1 0))))))
    (when (rest ordered)
      (note "also present and not probed: ~{~A~^, ~}"
            (mapcar (lambda (candidate) (second candidate)) (rest ordered))))
  (destructuring-bind (path card driver sysfs-before)
      (first ordered)
    (note "card ~A (~A): ~{~A~^, ~}"
          card path
          (loop for entry in sysfs-before
                collect (format nil "~A ~A" (getf entry :name) (getf entry :status))))

    (let ((device (handler-case
                      (cf.backend.drm:open-drm-device path)
                    (cf.backend.drm:drm-error (condition)
                      (if (member (cf.backend.drm:drm-error-errno condition)
                                  (list wayland.ffi:+eacces+ wayland.ffi:+enoent+))
                          (skip "~A was not given to this user (errno ~D)"
                                path (cf.backend.drm:drm-error-errno condition))
                          (progn
                            (incf *failures*)
                            (check nil "open ~A: ~A" path condition)
                            (finish "opening the card failed")))))))
      (let ((connected-count 0))
        (unwind-protect
             (progn
               (check (plusp (length (cf.backend.drm:drm-device-driver-name device)))
                      "the driver is named: ~A" (cf.backend.drm:drm-device-driver-name device))
               (note "version ~A, capabilities ~S"
                     (cf.backend.drm:drm-device-version device)
                     (cf.backend.drm:drm-device-capabilities device))
               (check (= 3 (length (uiop:split-string (cf.backend.drm:drm-device-version device)
                                                      :separator ".")))
                      "the DRM version is major.minor.patch: ~A"
                      (cf.backend.drm:drm-device-version device))
               ;; A virtual card presents as a faux device, so its uevent says
               ;; `faux_driver' while the driver says `vkms'.  Every real driver's
               ;; two names agree; only a virtual one is exempt, and it is said so.
               (check (if (cf.backend.drm:drm-virtual-driver-p
                           (cf.backend.drm:drm-device-driver-name device))
                          t
                          (string= (cf.backend.drm:drm-device-driver-name device)
                                   (cf.backend.drm:drm-sysfs-driver-name card)))
                      "the driver is ~A~@[ (its uevent calls the device ~A)~]"
                      (cf.backend.drm:drm-device-driver-name device)
                      (unless (string= (cf.backend.drm:drm-device-driver-name device)
                                       (cf.backend.drm:drm-sysfs-driver-name card))
                        (cf.backend.drm:drm-sysfs-driver-name card)))
               (check (null (cf.backend.drm:drm-device-master-p device))
                      "the card was opened without DRM master")
               (check (getf (cf.backend.drm:drm-device-capabilities device) :dumb-buffer)
                      "the driver has dumb buffers, which is the whole point")
               (check (getf (cf.backend.drm:drm-device-capabilities device) :prime)
                      "and PRIME, so a GPU path in phase 5 has something to import")

               (let* ((inventory (cf.backend.drm:drm-inventory device))
                      (connectors (cf.backend.drm:drm-inventory-connected-connectors inventory)))
                 (setf connected-count (length connectors))
                 (check-inventory inventory sysfs-before)
                 (dolist (connector connectors)
                   (probe-connector device connector))
                 (probe-atomic device inventory)))
          (cf.backend.drm:close-drm-device device))

        (check (not (cf.backend.drm:drm-device-open-p device)) "the descriptor is closed")
        (check (null (cf.backend.drm:drm-device-master-p device))
               "the device was never master, so it never touched the screen")
        (check (= descriptors-before (fd-count))
               "no descriptor leaked (~D before, ~D after)" descriptors-before (fd-count))
        (check (equal sysfs-before (framebuffer-connectors
                                    (cf.backend.drm:drm-sysfs-state card)))
               "the kernel's connector state is identical to before the probe")
        (unless (equal sysfs-before (cf.backend.drm:drm-sysfs-state card))
          (note "before: ~S" sysfs-before)
          (note "after:  ~S" (framebuffer-connectors
                              (cf.backend.drm:drm-sysfs-state card))))
        (finish "~A enumerated, ~D connector(s) buffered, no mode set, nothing on screen changed"
                card connected-count))))))
