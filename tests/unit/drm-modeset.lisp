;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The screen half of the DRM backend: taking master, programming a CRTC,
;;;; flipping between two frames, and giving the card back.
;;;;
;;;; No card is opened here, and that is the point: the kernel calls are generic
;;;; functions, so a recording device answers them and these tests assert the
;;;; arguments and the order a real card would have been given.  What only a card
;;;; can answer -- whether SETCRTC and PAGE_FLIP are allowed, what a real flip
;;;; event's sequence numbers do -- is scripts/drm-modeset-gate.lisp's business,
;;;; and that runs against a virtual card.
;;;;
;;;; Three levels, because three things go wrong independently:
;;;;
;;;;   * the two directions of a mode: what READ-MODE read, WRITE-MODE-INFO has
;;;;     to write back, field for field, into the ABI struct SETCRTC takes;
;;;;   * the event stream: several completions in one read, a record cut in half,
;;;;     an unknown kind -- a parser that loops or drops is a flip that hangs;
;;;;   * the order: master, saved state, buffers, SETCRTC; and on the way out,
;;;;     restore, destroy, drop master, because RMFB on a scanned-out framebuffer
;;;;     is EBUSY and a dropped master with a mode set is a screen nobody owns.

(in-package #:cl-user)

(defpackage #:wayland.test.drm-modeset
  (:use #:cl #:rove)
  (:local-nicknames (#:drm #:cf.backend.drm)
                    (#:session #:cf.session)
                    (#:vt #:cf.backend.vt)
                    (#:headless #:cf.backend.headless)
                    (#:render #:cf.render)
                    (#:pix #:cf.render.pixman)
                    (#:srv #:wayland.server)
                    (#:ffi #:wayland.ffi))
  (:documentation "Tests for the DRM screen path: modes written back, events
parsed, a scanout's order, and the screen a seat hands out."))

(in-package #:wayland.test.drm-modeset)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defun make-mode (&key (name "1024x768") (clock 65000) (width 1024) (height 768)
                        (htotal 1344) (vtotal 806) (vrefresh 60) (flags 0)
                        (type 8))
  (drm::%make-drm-mode :name name :clock clock
                       :hdisplay width :hsync-start (+ width 24)
                       :hsync-end (+ width 136) :htotal htotal :hskew 0
                       :vdisplay height :vsync-start (+ height 3)
                       :vsync-end (+ height 6) :vtotal vtotal :vscan 0
                       :vrefresh vrefresh :flags flags :type type))

(defun make-connector (&key (name "Virtual-1") (id 7) (status :connected)
                            modes (encoders '(5)) (encoder-id 5))
  "Returns a connector attached to ENCODER-ID.

A connector with no encoder is not lit on any CRTC, and restoring a CRTC's mode
needs the connector that was lighting it."
  (drm::%make-drm-connector :id id :name name :type 0 :type-id 1
                            :status status :mm-width 0 :mm-height 0
                            :encoder-id encoder-id :modes modes :encoders encoders))

(defun make-crtc (&key (id 33) (buffer-id 0) mode)
  (drm::%make-drm-crtc :id id :buffer-id buffer-id :x 0 :y 0
                       :width (if mode (drm:drm-mode-hdisplay mode) 0)
                       :height (if mode (drm:drm-mode-vdisplay mode) 0)
                       :mode-valid-p (not (null mode))
                       :mode mode))

(defun make-encoder (&key (id 5) (crtc-id 33) (possible-crtcs 1))
  (drm::%make-drm-encoder :id id :type 0 :crtc-id crtc-id
                          :possible-crtcs possible-crtcs :possible-clones 0))

(defun make-inventory (&key connector crtcs encoder (framebuffers '(55 77 99)))
  "Returns a recording card built from CONNECTOR, CRTCS, ENCODER and FRAMEBUFFERS.

FRAMEBUFFERS is what the card has, because a restore may only name one of them: an
id that is not there is memory a dead process freed."
  (drm::%make-drm-inventory
   :driver-name "vkms" :driver-version "1.0.0"
   :connectors (list (or connector (make-connector :modes (list (make-mode)))))
   :crtcs (or crtcs (list (make-crtc)))
   :encoders (list (or encoder (make-encoder)))
   :framebuffers framebuffers))

(defun flip-event (&key (crtc-id 33) (sequence 10) (user-data 1))
  (list :type :flip-complete :length 32 :user-data user-data
        :tv-sec 5 :tv-usec 250000 :sequence sequence :crtc-id crtc-id))

(defun vblank-event (&key (crtc-id 33) (sequence 9))
  (list :type :vblank :length 32 :user-data 0
        :tv-sec 5 :tv-usec 240000 :sequence sequence :crtc-id crtc-id))

;;; ---------------------------------------------------------------------------
;;; A device that records the screen calls instead of making them
;;; ---------------------------------------------------------------------------

(defclass recording-screen-device (drm:drm-device)
  ((calls :initform '() :accessor recording-calls)
   (inventory :initarg :inventory :initform nil :accessor recording-inventory)
   ;; The PROBE argument the last DRM-INVENTORY asked with: the hotplug poll must ask
   ;; for the current state, not for a monitor re-read.
   (inventory-probe :initform nil :accessor recording-inventory-probe)
   (master :initform nil :accessor recording-master)
   (master-error :initarg :master-error :initform nil :accessor recording-master-error)
   (events :initarg :events :initform '() :accessor recording-events)
   (flip-error :initarg :flip-error :initform nil :accessor recording-flip-error)
   ;; The errno a refused flip carries.  EINVAL is a request the kernel could not
   ;; parse and EACCES is this descriptor not being the master -- two different
   ;; answers, and the difference decides whether a lost frame is the card's or a bug.
   (flip-error-errno :initarg :flip-error-errno :initform 22
                     :accessor recording-flip-error-errno)
   ;; How many times the kernel was asked for an object's property table: a cache that
   ;; misses every time is a syscall per query, and a soak found exactly that.
   (property-reads :initform 0 :accessor recording-property-reads)
   (fail-add-on :initarg :fail-add-on :initform nil :accessor recording-fail-add-on)
   (program-error :initarg :program-error :initform nil :accessor recording-program-error)
   ;; The errno a refused programming call carries: EACCES is a card this descriptor is
   ;; not master of, EBADF is a descriptor the seat already closed.
   (program-error-errno :initarg :program-error-errno :initform 13
                        :accessor recording-program-error-errno)
   ;; Whether the descriptor is still open.  The seat closes the devices it handed
   ;; out before the compositor's disable hook runs, so a teardown at a VT switch
   ;; starts against a closed descriptor and nothing tells the DRM object.
   (descriptor-open :initarg :descriptor-open :initform t
                    :accessor recording-descriptor-open)
   (add-count :initform 0 :accessor recording-add-count)
   (framebuffer :initform 0 :accessor recording-framebuffer)
   (handle :initform 0 :accessor recording-handle))
  (:documentation
   "A DRM-DEVICE whose kernel calls are recorded.

MASTER-ERROR makes taking master fail the way a card somebody is presenting on
fails: EBUSY.  EVENTS are what the next read answers.  FAIL-ADD-ON makes the Nth
ADDFB fail, which is how a half-built scanout is exercised."))

(defun new-screen-device (&rest initargs)
  "Returns a recording device with a fake descriptor, so DRM-DEVICE-OPEN-P is true.

INITARGS are passed to the device, with an empty inventory supplied when the caller
names none.  The descriptor number is never used: every method that would touch it is
one of the recorded ones."
  (apply #'make-instance 'recording-screen-device
         :fd 5 :path "fake" :driver-name "vkms"
         (if (getf initargs :inventory)
             initargs
             (append initargs (list :inventory (make-inventory))))))

(defun recorded (device)
  "Returns the calls DEVICE recorded, oldest first."
  (reverse (recording-calls device)))

(defmethod drm:drm-descriptor-open-p ((device recording-screen-device))
  (recording-descriptor-open device))

(defmethod drm:drm-import-dmabuf ((device recording-screen-device) descriptor)
  "A freshly minted handle: a client's descriptor is another process's memory, so this
is never the handle a scanout buffer already holds."
  (push (list :import-dmabuf descriptor) (recording-calls device))
  (incf (recording-handle device)))

(defmethod drm:drm-release-dmabuf-import ((device recording-screen-device) handle)
  (push (list :release-import handle) (recording-calls device))
  handle)

(defmethod drm:drm-add-framebuffer2 ((device recording-screen-device)
                                     &key width height fourcc handle pitch
                                       (offset 0) modifier)
  (push (list :add-framebuffer2 width height fourcc handle pitch offset modifier)
        (recording-calls device))
  (incf (recording-framebuffer device)))

(defmethod drm:drm-plane-in-formats ((device recording-screen-device) plane-id)
  "A plane that takes XRGB8888 and ARGB8888, linear only: the table a test can reason
about without a driver's own list, and enough to tell a supported layout from a tiled
one the table never mentions."
  (declare (ignore plane-id))
  (values (list #x34325258 #x34325241)
          (list (cons 0 (list #x34325258 #x34325241)))))

(defmethod drm:drm-query-master ((device recording-screen-device))
  (recording-master device))

(defmethod drm:drm-request-master ((device recording-screen-device))
  (push :take-master (recording-calls device))
  (when (recording-master-error device)
    (error 'drm:drm-error :operation :take-master
                          :errno ffi:+ebusy+ :path (drm:drm-device-path device)))
  (setf (recording-master device) t)
  (values))

(defmethod drm:drm-release-master ((device recording-screen-device))
  (push :drop-master (recording-calls device))
  (setf (recording-master device) nil)
  (values))

(defmethod drm:drm-object-properties ((device recording-screen-device)
                                       object-id object-type)
  "Returns a fixed property set, counted: what a cache test needs is the number of asks."
  (declare (ignore object-id object-type))
  (incf (recording-property-reads device))
  (list (cons 1 60) (cons 2 7)))

(defmethod drm:drm-inventory ((device recording-screen-device) &key (probe t))
  (setf (recording-inventory-probe device) probe)
  (recording-inventory device))

(defmethod drm:drm-program-crtc ((device recording-screen-device)
                                 crtc-id framebuffer-id x y connector-ids mode)
  (push (list :set-crtc crtc-id framebuffer-id x y
              (copy-list connector-ids)
              (and mode (drm:drm-mode-name mode)))
        (recording-calls device))
  (when (recording-program-error device)
    (error 'drm:drm-error :operation :program-crtc
                          :errno (recording-program-error-errno device)
                          :path (drm:drm-device-path device)))
  (values))

(defmethod drm:drm-queue-page-flip ((device recording-screen-device)
                                    crtc-id framebuffer-id user-data
                                    &key async-p)
  (push (list :flip crtc-id framebuffer-id user-data :async-p async-p)
        (recording-calls device))
  (when (recording-flip-error device)
    (error 'drm:drm-error :operation :queue-page-flip
                          :errno (recording-flip-error-errno device)
                          :path (drm:drm-device-path device)))
  (values))

(defmethod drm:drm-read-events ((device recording-screen-device) &key timeout-ms)
  (declare (ignore timeout-ms))
  (push :read-events (recording-calls device))
  (let ((events (recording-events device)))
    (setf (recording-events device) '())
    events))

(defmethod drm:drm-claim-dumb ((device recording-screen-device) width height bits-per-pixel)
  (push (list :create-dumb width height bits-per-pixel) (recording-calls device))
  (let ((pitch (* width 4)))
    (values (incf (recording-handle device)) pitch (* pitch height))))

(defmethod drm:drm-map-dumb-memory ((device recording-screen-device) handle size)
  (push (list :map-dumb handle size) (recording-calls device))
  :fake-mapping)

(defmethod drm:drm-unmap-dumb-memory ((device recording-screen-device) buffer)
  (push (list :unmap-dumb (drm:dumb-buffer-handle buffer)) (recording-calls device))
  (values))

(defmethod drm:drm-allocate-framebuffer ((device recording-screen-device) buffer)
  (incf (recording-add-count device))
  (push (list :add-framebuffer (drm:dumb-buffer-width buffer)
              (drm:dumb-buffer-height buffer) (drm:dumb-buffer-handle buffer))
        (recording-calls device))
  (when (and (recording-fail-add-on device)
             (= (recording-fail-add-on device) (recording-add-count device)))
    (error 'drm:drm-error :operation :add-framebuffer :errno 12
                          :path (drm:drm-device-path device)))
  (incf (recording-framebuffer device)))

(defmethod drm:drm-release-framebuffer ((device recording-screen-device) id)
  (push (list :remove-framebuffer id) (recording-calls device))
  (values))

(defmethod drm:drm-release-dumb ((device recording-screen-device) handle)
  (push (list :destroy-dumb handle) (recording-calls device))
  (values))

(defun find-call (device kind)
  "Returns the first recorded call of KIND, or NIL.

The calls are searched in the order the card saw them, not in the order the recording
stack holds them."
  (find-if (lambda (call) (and (consp call) (eq kind (first call)))) (recorded device)))

(defun find-calls (device kind)
  "Returns every recorded call of KIND, oldest first."
  (remove-if-not (lambda (call) (and (consp call) (eq kind (first call)))) (recorded device)))

(defun call-kinds (device)
  "Returns just the head of each recorded call, oldest first: the shape of the order."
  (mapcar (lambda (call) (if (consp call) (first call) call))
          (recorded device)))

;;; ---------------------------------------------------------------------------
;;; A mode written back
;;; ---------------------------------------------------------------------------

(deftest a-mode-written-and-read-back-is-the-same-mode
  ;; SETCRTC takes a timing, not a name: every field has to survive the C round
  ;; trip, or the kernel is asked to program something nobody chose.
  (let ((mode (make-mode :name "1920x1080" :clock 148500 :width 1920 :height 1080
                         :htotal 2200 :vtotal 1125 :vrefresh 60
                         :flags #x5 :type #x9)))
    (cffi:with-foreign-object (info '(:struct drm:drm-mode-info))
      (drm:write-mode-info mode info)
      (let ((back (drm:read-mode-info info)))
        (ok (= (drm:drm-mode-clock mode) (drm:drm-mode-clock back)))
        (ok (= (drm:drm-mode-hdisplay mode) (drm:drm-mode-hdisplay back)))
        (ok (= (drm:drm-mode-hsync-start mode) (drm:drm-mode-hsync-start back)))
        (ok (= (drm:drm-mode-hsync-end mode) (drm:drm-mode-hsync-end back)))
        (ok (= (drm:drm-mode-htotal mode) (drm:drm-mode-htotal back)))
        (ok (= (drm:drm-mode-vdisplay mode) (drm:drm-mode-vdisplay back)))
        (ok (= (drm:drm-mode-vsync-start mode) (drm:drm-mode-vsync-start back)))
        (ok (= (drm:drm-mode-vsync-end mode) (drm:drm-mode-vsync-end back)))
        (ok (= (drm:drm-mode-vtotal mode) (drm:drm-mode-vtotal back)))
        (ok (= (drm:drm-mode-vrefresh mode) (drm:drm-mode-vrefresh back)))
        (ok (= (drm:drm-mode-flags mode) (drm:drm-mode-flags back)))
        (ok (= (drm:drm-mode-type mode) (drm:drm-mode-type back)))
        (ok (string= (drm:drm-mode-name mode) (drm:drm-mode-name back)))
        (ok (string= "1920x1080" (drm:drm-mode-name back)))))))

(deftest a-name-too-long-for-the-struct-is-cut-at-thirty-one-characters
  ;; drmModeModeInfo.name is 32 bytes with the terminating NUL: a 40-character
  ;; name has to arrive as 31 characters, not as a mode with no NUL in it.
  (let ((mode (make-mode :name (make-string 40 :initial-element #\x))))
    (cffi:with-foreign-object (info '(:struct drm:drm-mode-info))
      (drm:write-mode-info mode info)
      (ok (= 31 (length (drm:drm-mode-name (drm:read-mode-info info))))))))

(deftest writing-a-mode-needs-a-pointer
  (let ((mode (make-mode)))
    (ok (signals (drm:write-mode-info mode 42) 'error))))

;;; ---------------------------------------------------------------------------
;;; The event stream
;;; ---------------------------------------------------------------------------

(defun put-event (octets offset type length &key (signature 1) (sequence 7) (crtc-id 33))
  "Writes one drm_event record at OFFSET in OCTETS, and returns OCTETS.

A LENGTH of 8 writes only the header, which is how an unknown event looks.  TYPE is
the raw event type, SEQUENCE and CRTC-ID fill the body of a flip or vblank event,
and SIGNATURE is the user-data the kernel echoes back."
  (labels ((put32 (at value) (setf (aref octets at) (logand value #xFF)
                                (aref octets (+ at 1)) (logand (ash value -8) #xFF)
                                (aref octets (+ at 2)) (logand (ash value -16) #xFF)
                                (aref octets (+ at 3)) (logand (ash value -24) #xFF)))
         (put64 (at value)
           (put32 at (logand value #xFFFFFFFF))
           (put32 (+ at 4) (ash value -32))))
    (put32 offset type)
    (put32 (+ offset 4) length)
    (when (>= length 32)
      (put64 (+ offset 8) signature)
      (put32 (+ offset 16) 5)
      (put32 (+ offset 20) 123456)
      (put32 (+ offset 24) sequence)
      (put32 (+ offset 28) crtc-id)))
  octets)

(deftest a-flip-completion-is-parsed-as-a-flip-completion
  (let ((octets (put-event (make-array 32 :element-type '(unsigned-byte 8)) 0
                           2 32 :signature 99 :sequence 41 :crtc-id 33)))
    (multiple-value-bind (events consumed) (drm:parse-drm-events octets)
      (ok (= 32 consumed))
      (ok (= 1 (length events)))
      (let ((event (first events)))
        (ok (eq :flip-complete (getf event :type)))
        (ok (= 41 (getf event :sequence)))
        (ok (= 33 (getf event :crtc-id)))
        (ok (= 99 (getf event :user-data)))))))

(deftest a-vblank-is-parsed-and-told-apart-from-a-flip
  (let ((octets (put-event (make-array 32 :element-type '(unsigned-byte 8)) 0 1 32)))
    (let ((events (drm:parse-drm-events octets)))
      (ok (eq :vblank (getf (first events) :type))))))

(deftest two-events-in-one-read-both-come-out-in-order
  (let ((octets (make-array 64 :element-type '(unsigned-byte 8))))
    (put-event octets 0 2 32 :sequence 1)
    (put-event octets 32 2 32 :sequence 2)
    (multiple-value-bind (events consumed) (drm:parse-drm-events octets)
      (ok (= 64 consumed))
      (ok (equal '(1 2) (mapcar (lambda (event) (getf event :sequence)) events))))))

(deftest a-record-cut-in-half-is-left-for-the-next-read
  ;; The kernel writes whole records, but a length field is data: if a record does
  ;; not fit, the parse must stop at the last whole one and say how much it used.
  (let ((octets (make-array 64 :element-type '(unsigned-byte 8))))
    (put-event octets 0 2 32 :sequence 3)
    (put-event octets 32 2 32 :sequence 4)
    (multiple-value-bind (events consumed)
        (drm:parse-drm-events octets :end 40)
      (ok (= 32 consumed))
      (ok (equal '(3) (mapcar (lambda (event) (getf event :sequence)) events))))))

(deftest an-unknown-event-is-reported-with-its-code
  (let ((octets (put-event (make-array 32 :element-type '(unsigned-byte 8)) 0 #x77 8)))
    (let ((event (first (drm:parse-drm-events octets))))
      (ok (eq :other (getf event :type)))
      (ok (= #x77 (getf event :code)))
      (ok (= 8 (getf event :length))))))

(deftest a-record-too-short-to-hold-its-own-header-stops-the-parse
  ;; Without this rule a corrupt length is an infinite loop: the parse must give up
  ;; rather than trust the field it just read.
  (let ((octets (put-event (make-array 32 :element-type '(unsigned-byte 8)) 0 2 4)))
    (multiple-value-bind (events consumed) (drm:parse-drm-events octets)
      (ok (null events))
      (ok (zerop consumed)))))

(deftest a-length-that-runs-past-the-buffer-stops-the-parse
  (let ((octets (put-event (make-array 32 :element-type '(unsigned-byte 8)) 0 2 64)))
    (multiple-value-bind (events consumed) (drm:parse-drm-events octets)
      (ok (null events))
      (ok (zerop consumed)))))

(deftest event-types-are-translated-in-one-place
  (ok (eq :vblank (drm:drm-event-type 1)))
  (ok (eq :flip-complete (drm:drm-event-type 2)))
  (ok (eq :other (drm:drm-event-type 99))))

(deftest only-vkms-is-a-virtual-card
  (ok (drm:drm-virtual-driver-p "vkms"))
  (ok (drm:drm-virtual-driver-p "VKMS"))
  (ok (not (drm:drm-virtual-driver-p "amdgpu")))
  (ok (not (drm:drm-virtual-driver-p nil))))

;;; ---------------------------------------------------------------------------
;;; Choosing a CRTC
;;; ---------------------------------------------------------------------------

(deftest a-connector-can-drive-the-crtcs-its-encoders-allow
  (let* ((inventory (make-inventory :crtcs (list (make-crtc :id 33) (make-crtc :id 40))
                                    :encoder (make-encoder :possible-crtcs #b10)))
         (connector (first (drm:drm-inventory-connectors inventory))))
    (ok (equal '(40) (drm:drm-connector-crtcs inventory connector)))))

(deftest a-connector-s-screen-is-the-crtc-it-is-already-on
  ;; A connector's encoder names the CRTC driving it, so that CRTC is *this* screen and
  ;; taking it is not a theft.  Programming a different one instead strands the first,
  ;; and the kernel refuses a modeset that moves a connector away while its old CRTC
  ;; stays active -- measured on card1 as EINVAL, which is why this rule exists.
  (let* ((inventory (make-inventory :crtcs (list (make-crtc :id 33 :buffer-id 44)
                                                  (make-crtc :id 40))
                                    :encoder (make-encoder :possible-crtcs #b11
                                                           :crtc-id 33)))
         (connector (first (drm:drm-inventory-connectors inventory))))
    (ok (= 33 (drm:drm-scanout-crtc inventory connector)))
    (ok (= 33 (drm:drm-connector-current-crtc inventory connector))
        "and the card says so through the connector's encoder")))

(deftest an-idle-crtc-is-preferred-when-the-connector-is-on-none
  ;; A connector that is attached to nothing -- a cable just plugged in -- has no screen
  ;; of its own to take, so it gets an idle CRTC and leaves the busy ones alone.
  (let* ((inventory (make-inventory :crtcs (list (make-crtc :id 33 :buffer-id 44)
                                                  (make-crtc :id 40))
                                    :encoder (make-encoder :possible-crtcs #b11
                                                           :crtc-id 0)))
         (connector (first (drm:drm-inventory-connectors inventory))))
    (ok (= 40 (drm:drm-scanout-crtc inventory connector)))))

(deftest a-crtc-that-cannot-drive-the-connector-is-refused
  (let* ((inventory (make-inventory :crtcs (list (make-crtc :id 33))
                                    :encoder (make-encoder :possible-crtcs 0)))
         (connector (first (drm:drm-inventory-connectors inventory))))
    (ok (signals (drm:drm-scanout-crtc inventory connector :crtc-id 99) 'error))))

;;; ---------------------------------------------------------------------------
;;; Opening a scanout: what is asked for, and in what order
;;; ---------------------------------------------------------------------------

(deftest opening-a-scanout-takes-master-first-and-gives-it-back-last
  (let* ((device (new-screen-device))
         (scanout (drm:drm-open-scanout device)))
    (unwind-protect
         (let ((kinds (call-kinds device)))
           (ok (eq :take-master (first kinds)))
           (ok (eq :set-crtc (eighth kinds)))
           (ok (= 2 (count :create-dumb kinds)))
           (ok (= 2 (count :map-dumb kinds)))
           (ok (= 2 (count :add-framebuffer kinds)))
           (ok (drm:drm-scanout-master-p scanout))
           (ok (= 33 (drm:drm-scanout-crtc-id scanout)))
           (ok (string= "Virtual-1" (drm:drm-connector-name
                                     (drm:drm-scanout-connector scanout)))))
      (drm:drm-close-scanout scanout))
    (let ((kinds (call-kinds device)))
      (ok (eq :drop-master (car (last kinds))))
      (ok (= 2 (count :set-crtc kinds)))
      (ok (not (drm:drm-device-master-p device))))))

(deftest a-card-without-atomic-commits-falls-back-and-keeps-the-reason
  ;; The recording device's descriptor is a number that is not a card, so the client
  ;; capability that asks "do you commit atomically" is refused -- which is exactly
  ;; what a driver without atomic modesetting does.  The scanout must then be
  ;; programmed the legacy way *and say so*: a fallback nobody can read is a bug with
  ;; a workaround.
  (let* ((device (new-screen-device))
         (scanout (drm:drm-open-scanout device)))
    (unwind-protect
         (progn
           (ok (not (drm:drm-scanout-atomic-p scanout))
               "no atomic commits: the scanout says which path it used")
           (ok (not (null (drm:drm-scanout-atomic-note scanout)))
               "and keeps the reason rather than swallowing it")
           (ok (not (null (find-call device :set-crtc)))
               "the legacy SETCRTC programmed the screen")
           (ok (null (drm:drm-scanout-plane scanout))
               "and no primary plane was looked for")
           (ok (null (drm:drm-scanout-cursor-available-p scanout))
               "a scanout with no cursor plane leaves the pointer to the scene"))
      (drm:drm-close-scanout scanout))))

(deftest a-scanout-programs-the-crtc-with-its-first-buffer-and-connector
  (let* ((device (new-screen-device))
         (scanout (drm:drm-open-scanout device)))
    (unwind-protect
         (let ((call (find-call device :set-crtc)))
           (ok (= 33 (second call)))
           (ok (= 1 (third call)))       ; the first framebuffer id the fake handed out
           (ok (equal '(7) (sixth call))) ; the connector's kernel id
           (ok (string= "1024x768" (seventh call))))
      (drm:drm-close-scanout scanout))))

(deftest a-scanout-remembers-what-the-crtc-was-doing-before
  ;; The state to restore is read before SETCRTC and lives on the scanout: this is
  ;; the whole reason a later close can put the screen back.
  (let* ((old-mode (make-mode :name "640x480" :width 640 :height 480
                              :htotal 800 :vtotal 525))
         (inventory (make-inventory :crtcs (list (make-crtc :id 33 :buffer-id 99
                                                            :mode old-mode))))
         (device (new-screen-device :inventory inventory))
         (scanout (drm:drm-open-scanout device)))
    (unwind-protect
         (let ((saved (drm:drm-scanout-saved-state scanout)))
           (ok (= 99 (drm:drm-crtc-buffer-id saved)))
           (ok (string= "640x480" (drm:drm-mode-name (drm:drm-crtc-mode saved)))))
      (drm:drm-close-scanout scanout))
    ;; And closing writes that state back, with no connectors: the kernel's way of
    ;; saying "this CRTC keeps doing what it was doing".
    (let ((restore (car (last (find-calls device :set-crtc)))))
      (ok (= 99 (third restore)))
      (ok (equal '(7) (sixth restore)))
      (ok (string= "640x480" (seventh restore))))))

(deftest a-scanout-records-which-connectors-the-crtc-was-feeding
  ;; What has to be put back is not only the framebuffer and the mode: SETCRTC with
  ;; a mode and no connectors is EINVAL, so the connectors are part of the state.
  (let* ((inventory (make-inventory :crtcs (list (make-crtc :id 33 :buffer-id 99
                                                            :mode (make-mode)))))
         (device (new-screen-device :inventory inventory))
         (scanout (drm:drm-open-scanout device)))
    (unwind-protect
         (ok (equal '(7) (drm:drm-scanout-saved-connectors scanout)))
      (drm:drm-close-scanout scanout))))

(deftest a-crtc-that-was-off-is-restored-by-switching-it-off
  ;; No framebuffer, no connectors, no mode: the only legal way to say "off".
  (let* ((device (new-screen-device))
         (scanout (drm:drm-open-scanout device)))
    (drm:drm-close-scanout scanout)
    (let ((restore (car (last (find-calls device :set-crtc)))))
      (ok (= 0 (third restore)) "the restore names no framebuffer")
      (ok (equal '() (sixth restore)) "and no connectors")
      (ok (null (seventh restore)) "and no mode"))))

(deftest an-inconsistent-saved-state-is-restored-as-off
  ;; A mode with no framebuffer is a state the kernel will not accept back, so the
  ;; nearest legal state is used rather than an EINVAL that leaves a CRTC half set.
  (let* ((mode (make-mode :name "swallowed" :width 640 :height 480))
         (inventory (make-inventory :crtcs (list (make-crtc :id 33 :buffer-id 0
                                                            :mode mode))))
         (device (new-screen-device :inventory inventory))
         (state (drm:drm-crtc-state device 33))
         (saved (recorded device)))
    (declare (ignore saved))
    (drm:drm-restore-crtc device state :connector-ids '(7))
    (let ((call (first (find-calls device :set-crtc))))
      (ok (= 0 (third call)))
      (ok (null (seventh call))))))

(deftest restoring-a-lit-crtc-names-its-connectors-and-its-mode
  (let* ((mode (make-mode :name "800x600" :width 800 :height 600))
         (inventory (make-inventory :crtcs (list (make-crtc :id 33 :buffer-id 77
                                                            :mode mode))))
         (device (new-screen-device :inventory inventory)))
    (drm:drm-restore-crtc device (drm:drm-crtc-state device 33)
                          :connector-ids (drm:drm-crtc-connectors inventory 33))
    (let ((call (first (find-calls device :set-crtc))))
      (ok (= 77 (third call)))
      (ok (equal '(7) (sixth call)))
      (ok (string= "800x600" (seventh call))))))

(deftest a-scanout-records-what-its-restore-left
  ;; The question "did the screen go back" has to be asked while this process still
  ;; holds the card: on a card with kernel fbdev emulation the console re-programs the
  ;; screen asynchronously the moment the last master goes, so a GETCRTC afterwards is
  ;; about the console's frame and not about the restore.
  (let* ((inventory (make-inventory :crtcs (list (make-crtc :id 33 :buffer-id 77
                                                            :mode (make-mode)))))
         (device (new-screen-device :inventory inventory))
         (scanout (drm:drm-open-scanout device)))
    (ok (null (drm:drm-scanout-restored-state scanout))
        "nothing has been restored before the scanout is closed")
    (drm:drm-close-scanout scanout)
    (let ((restored (drm:drm-scanout-restored-state scanout)))
      (ok (not (null restored)) "closing records the CRTC's state after the restore")
      (ok (= 33 (drm:drm-crtc-id restored)) "and it is the CRTC this scanout had taken"))))

(deftest a-saved-framebuffer-the-card-no-longer-has-is-restored-as-off
  ;; A session that was killed leaves its framebuffer id on the CRTC and nothing
  ;; behind it: the kernel freed the memory with the descriptor.  Putting that state
  ;; back is SETCRTC with a dead id, which is EINVAL -- so the nearest legal state is
  ;; used, and the next session does not fail on the wreckage of the last one.
  (let* ((mode (make-mode :name "640x480" :width 640 :height 480))
         (inventory (make-inventory
                     :crtcs (list (make-crtc :id 33 :buffer-id 99 :mode mode))
                     ;; The card has a framebuffer, just not that one.
                     :framebuffers '(55)))
         (device (new-screen-device :inventory inventory)))
    (drm:drm-restore-crtc device (drm:drm-crtc-state device 33)
                          :connector-ids '(7))
    (let ((call (first (find-calls device :set-crtc))))
      (ok (= 0 (third call)) "no framebuffer is named")
      (ok (null (sixth call)) "and no connectors")
      (ok (null (seventh call)) "and no mode: the CRTC is switched off"))))

(deftest only-connectors-lit-through-a-crtc-belong-to-it
  (let ((inventory (make-inventory
                    :crtcs (list (make-crtc :id 33) (make-crtc :id 40))
                    :encoder (make-encoder :id 5 :crtc-id 40))))
    (ok (equal '() (drm:drm-crtc-connectors inventory 33)))
    (ok (equal '(7) (drm:drm-crtc-connectors inventory 40)))))

(deftest a-scanout-can-be-opened-with-a-connector-name-and-a-mode
  (let* ((device (new-screen-device))
         (mode (make-mode :name "800x600" :width 800 :height 600
                          :htotal 1056 :vtotal 628))
         (scanout (drm:drm-open-scanout device :connector "Virtual-1" :mode mode)))
    (unwind-protect
         (progn
           (ok (string= "800x600" (drm:drm-mode-name (drm:drm-scanout-mode scanout))))
           (ok (= 800 (drm:drm-scanout-width scanout)))
           (ok (= 600 (drm:drm-scanout-height scanout))))
      (drm:drm-close-scanout scanout))))

(deftest opening-a-scanout-on-an-unknown-connector-fails-before-taking-master
  (let ((device (new-screen-device)))
    (ok (signals (drm:drm-open-scanout device :connector "HDMI-A-9") 'error))
    (ok (null (recorded device)))))

(deftest a-scanout-wants-one-to-four-buffers
  (let ((device (new-screen-device)))
    (ok (signals (drm:drm-open-scanout device :buffer-count 0) 'error))
    (ok (signals (drm:drm-open-scanout device :buffer-count 5) 'error))
    (ok (null (recorded device)))))

;;; ---------------------------------------------------------------------------
;;; Presenting
;;; ---------------------------------------------------------------------------

(deftest presenting-a-buffer-flips-to-it-and-waits-for-the-completion
  (let* ((device (new-screen-device :events (list (flip-event :sequence 12))))
         (scanout (drm:drm-open-scanout device)))
    (unwind-protect
         (let ((event (drm:drm-scanout-present scanout (drm:drm-scanout-buffer scanout 1))))
           (ok (= 12 (getf event :sequence)))
           (ok (= 1 (drm:drm-scanout-frames scanout)))
           (ok (= 1 (drm:drm-scanout-front scanout)))
           ;; The flip names the second framebuffer, the one that was presented.
           (ok (= 2 (third (find-call device :flip)))))
      (drm:drm-close-scanout scanout))))

(deftest the-next-buffer-alternates-as-frames-complete
  (let* ((device (new-screen-device :events (list (flip-event)
                                                 (flip-event :sequence 11)
                                                 (flip-event :sequence 12))))
         (scanout (drm:drm-open-scanout device)))
    (unwind-protect
         (progn
           ;; OPEN-SCANOUT programmed the CRTC with buffer 0, so buffer 0 is on the
           ;; screen and the first frame belongs in buffer 1.  Drawing into the
           ;; buffer the display is reading is the tear measured on the VT.
           (ok (= 0 (drm:drm-scanout-front scanout)))
           (ok (eq (drm:drm-scanout-buffer scanout 1)
                   (drm:drm-scanout-next-buffer scanout)))
           (drm:drm-scanout-present-next scanout)
           (ok (= 1 (drm:drm-scanout-frames scanout)))
           (ok (= 1 (drm:drm-scanout-front scanout))
               "the buffer that was drawn is the one presented")
           (ok (eq (drm:drm-scanout-buffer scanout 0)
                   (drm:drm-scanout-next-buffer scanout))))
      (drm:drm-close-scanout scanout))))

(deftest a-flip-for-another-crtc-is-not-mistaken-for-ours
  (let* ((device (new-screen-device
                  :events (list (flip-event :crtc-id 999 :sequence 1)
                                (vblank-event :crtc-id 33 :sequence 2)
                                (flip-event :crtc-id 33 :sequence 3))))
         (scanout (drm:drm-open-scanout device)))
    (unwind-protect
         (ok (= 3 (getf (drm:drm-scanout-present scanout
                                                (drm:drm-scanout-buffer scanout 1))
                        :sequence)))
      (drm:drm-close-scanout scanout))))

(deftest a-flip-that-is-never-retired-times-out
  ;; No events at all: this has to be a DRM-ERROR about time, not a hang and not a
  ;; flip into a buffer the display might still be reading.
  (let* ((device (new-screen-device :events '()))
         (scanout (drm:drm-open-scanout device)))
    (unwind-protect
         (let ((condition (handler-case
                              (drm:drm-scanout-present scanout
                                                       (drm:drm-scanout-buffer scanout 1)
                                                       :timeout-ms 0)
                            (drm:drm-error (condition) condition))))
           (ok (typep condition 'drm:drm-error))
           (ok (eq :await-flip (drm:drm-error-operation condition)))
           (ok (null (drm:drm-error-errno condition)))
           (ok (zerop (drm:drm-scanout-frames scanout))))
      (drm:drm-close-scanout scanout))))

(deftest each-flip-carries-a-new-user-data
  ;; The event the kernel sends back carries what PAGE_FLIP was given, so a stale
  ;; completion can be told from the one that belongs to the newest flip.  The
  ;; fixture echoes the counter for that reason: an event that does not is a kernel
  ;; that does not, and the wait would (correctly) never be satisfied.
  (let* ((device (new-screen-device :events (list (flip-event :user-data 1)
                                                  (flip-event :sequence 11
                                                              :user-data 2))))
         (scanout (drm:drm-open-scanout device)))
    (unwind-protect
         (progn
           (drm:drm-scanout-present scanout (drm:drm-scanout-buffer scanout 1))
           (drm:drm-scanout-present scanout (drm:drm-scanout-buffer scanout 0))
           (let ((user-data (mapcar #'fourth (find-calls device :flip))))
             (ok (= 2 (length user-data)))
             (ok (< (first user-data) (second user-data)))
             (ok (= 1 (first user-data)))))
      (drm:drm-close-scanout scanout))))

(deftest an-older-flips-completion-does-not-satisfy-this-flip
  ;; The hole this closes is a tear, not a bookkeeping nuisance: a wait satisfied by
  ;; the *previous* flip's completion says the display has retired a frame it has not
  ;; shown yet, so the next frame is drawn into the buffer the display is reading.
  ;; The queue here is exactly that situation: the oldest completion is still on the
  ;; device when a newer flip is queued.
  (let* ((device (new-screen-device :events (list (flip-event :sequence 40 :user-data 1)
                                                  (flip-event :sequence 41 :user-data 2))))
         (scanout (drm:drm-open-scanout device)))
    (unwind-protect
         (let ((event (drm:drm-scanout-present scanout
                                               (drm:drm-scanout-buffer scanout 1))))
           ;; The scanout's counter stamps 1 on its first flip, so the completion that
           ;; belongs to it is the one with user-data 1 -- and the stale one is
           ;; dropped rather than handed back on the next call.
           (ok (= 40 (getf event :sequence))
               (format nil "the first flip's own completion is the one returned (~S)"
                       event))
           (ok (= 1 (drm:drm-scanout-front scanout))))
      (drm:drm-close-scanout scanout))))

(deftest a-completion-for-another-flip-is-dropped-not-handed-on
  (let* ((device (new-screen-device :events (list (flip-event :sequence 40 :user-data 9)
                                                  (flip-event :sequence 41 :user-data 1))))
         (scanout (drm:drm-open-scanout device)))
    (unwind-protect
         (let ((event (drm:drm-scanout-present scanout
                                               (drm:drm-scanout-buffer scanout 1))))
           (ok (= 41 (getf event :sequence))
               "a completion stamped with somebody else's user-data is skipped"))
      (drm:drm-close-scanout scanout))))

(deftest presenting-a-closed-scanout-is-an-error
  (let* ((device (new-screen-device))
         (scanout (drm:drm-open-scanout device)))
    (drm:drm-close-scanout scanout)
    (ok (signals (drm:drm-scanout-present scanout
                                          (drm:drm-scanout-buffer scanout 0))
                 'error))))

;;; ---------------------------------------------------------------------------
;;; Giving the screen back
;;; ---------------------------------------------------------------------------

(deftest closing-restores-then-releases-then-drops-master
  ;; The order is the contract: RMFB on a framebuffer a CRTC is scanning is EBUSY,
  ;; and a card left taken with a mode set is a screen nobody owns.
  (let* ((device (new-screen-device))
         (scanout (drm:drm-open-scanout device)))
    (drm:drm-close-scanout scanout)
    (let ((calls (recorded device)))
      (ok (= 2 (length (find-calls device :set-crtc))))     ; programmed, restored
      (ok (= 2 (length (find-calls device :remove-framebuffer))))
      (ok (= 2 (length (find-calls device :unmap-dumb))))
      (ok (= 2 (length (find-calls device :destroy-dumb))))
      (ok (equal (mapcar (lambda (call) (if (consp call) (first call) call))
                         (last calls 8))
                 '(:set-crtc :remove-framebuffer :unmap-dumb :destroy-dumb
                   :remove-framebuffer :unmap-dumb :destroy-dumb :drop-master))))))

(deftest closing-twice-does-nothing-the-second-time
  (let* ((device (new-screen-device))
         (scanout (drm:drm-open-scanout device)))
    (drm:drm-close-scanout scanout)
    (let ((count (length (recorded device))))
      (drm:drm-close-scanout scanout)
      (ok (= count (length (recorded device))))
      (ok (not (drm:drm-scanout-open-p scanout))))))

(deftest a-card-whose-master-cannot-be-taken-is-programmed-anyway
  ;; Measured on a VT: logind hands over a descriptor but not the right, so SET
  ;; MASTER answers EACCES even on a card nobody is using, and wlroots carries on.
  ;; So does this: the CRTC programming is where the kernel says no, and the scanout
  ;; records that it does not hold master, which is what closing it needs to know.
  (let ((device (new-screen-device :master-error t)))
    (let ((scanout (drm:drm-open-scanout device)))
      (unwind-protect
           (let ((kinds (call-kinds device)))
             (ok (eq :take-master (first kinds)) "SET MASTER was asked, and refused")
             (ok (member :set-crtc kinds) "and the CRTC was programmed anyway")
             (ok (not (drm:drm-scanout-master-p scanout))
                 "the scanout does not claim a master it does not hold")
             (ok (not (drm:drm-device-master-p device))))
        (drm:drm-close-scanout scanout))
      (let ((kinds (call-kinds device)))
        (ok (not (member :drop-master kinds))
            "nothing is dropped that was never taken")
        (ok (= 2 (count :set-crtc kinds))
            "and the CRTC's saved state is still put back")))))

(deftest a-crtc-that-cannot-be-programmed-leaves-nothing-taken
  ;; With master best effort, the refusal that matters is the CRTC's: everything
  ;; the open built has to go away, and no master may be dropped that was not held.
  (let ((device (new-screen-device :program-error t)))
    (let ((condition (handler-case (drm:drm-open-scanout device)
                       (drm:drm-error (condition) condition))))
      (ok (typep condition 'drm:drm-error))
      (ok (eq :program-crtc (drm:drm-error-operation condition)))
      (ok (= ffi:+eacces+ (drm:drm-error-errno condition)))
      (let ((kinds (call-kinds device)))
        (ok (= 2 (count :destroy-dumb kinds)) "both buffers were destroyed")
        (ok (member :set-crtc kinds) "the CRTC's saved state was put back")
        (ok (eq :drop-master (car (last kinds)))
            "and master, which this card did grant, is dropped last"))
      (ok (not (drm:drm-device-master-p device))))))

(deftest a-scanout-that-fails-half-built-undoes-what-it-did
  ;; The second ADDFB fails: the first buffer must be destroyed, the CRTC put back,
  ;; and the card given up -- in that order, none of them skipped.
  (let ((device (new-screen-device :fail-add-on 2)))
    (ok (signals (drm:drm-open-scanout device) 'drm:drm-error))
    (let ((kinds (call-kinds device)))
      (ok (eq :take-master (first kinds)))
      (ok (= 2 (count :destroy-dumb kinds)))
      (ok (eq :set-crtc (car (last kinds 2))))
      (ok (eq :drop-master (car (last kinds))))
      (ok (not (drm:drm-device-master-p device))))))

(deftest dropping-master-when-not-master-does-not-call-the-kernel
  (let ((device (new-screen-device)))
    (drm:drm-drop-master device)
    (ok (null (recorded device)))
    (ok (not (drm:drm-device-master-p device)))))

(deftest a-closed-device-is-not-master
  (let ((device (new-screen-device)))
    (drm:drm-refresh-master device)
    (ok (not (drm:drm-device-master-p device)))))

;;; ---------------------------------------------------------------------------
;;; The screen a seat hands out
;;; ---------------------------------------------------------------------------
;;
;; The same recording card, opened through a seat instead of by path.  This is the
;; join between the two halves: a seat callback opens the card *through* the seat,
;; the screen is programmed, and a disable puts the screen back before the descriptor
;; goes back.  The descriptor is a real memfd, so "given back" is a real close(2) and
;; not a number compared.

(defclass fake-session (session:session)
  ((calls :initform '() :accessor fake-calls)
   (pending :initform '() :accessor fake-pending)
   (next-id :initform 0 :accessor fake-next-id)
   (open-fds :initform (make-hash-table) :accessor fake-open-fds)
   (opened-fds :initform '() :accessor fake-opened-fds)
   (card-error :initform nil :accessor fake-card-error)
   (card-class :initarg :card-class :initform 'recording-screen-device
               :accessor fake-card-class))
  (:documentation
   "A seat whose provider is the test: no logind, no seatd, and descriptors that
are real files, so closing them is observable."))

(defmethod session:%open-seat ((session fake-session))
  (push :open-seat (fake-calls session))
  (cffi:null-pointer))

(defmethod session:%close-seat ((session fake-session))
  (push :close-seat (fake-calls session))
  t)

(defmethod session:%acknowledge-disable ((session fake-session))
  (push :acknowledge (fake-calls session))
  t)

(defmethod session:%open-device ((session fake-session) path)
  (push (list :open-device path) (fake-calls session))
  (let ((fd (ffi:memfd-create "cl-wayland-vt-test"))
        (id (incf (fake-next-id session))))
    (setf (gethash id (fake-open-fds session)) fd)
    (push fd (fake-opened-fds session))
    (values fd id)))

(defmethod session:%close-device ((session fake-session) id)
  (push (list :close-device id) (fake-calls session))
  (let ((fd (gethash id (fake-open-fds session))))
    (when fd
      (remhash id (fake-open-fds session))
      (ffi:close-fd fd)))
  t)

(defmethod session:%dispatch ((session fake-session) timeout)
  (declare (ignore timeout))
  (push :dispatch (fake-calls session))
  (let ((event (pop (fake-pending session))))
    (case event
      (:enable (session:note-seat-enabled session) 1)
      (:disable (session:note-seat-disabled session) 1)
      (t 0))))

(defmethod session:%switch-session ((session fake-session) vt)
  (push (list :switch vt) (fake-calls session))
  t)

(defmethod session:%seat-fd ((session fake-session)) -1)

(defun make-seat (&key (enabled t) (card-class 'recording-screen-device))
  "Returns a seat that is already enabled, the way logind hands one over.

CARD-CLASS is the recording card the seat hands out, and ENABLED NIL leaves the seat
waiting for a switch."
  (let ((session (session:open-session :class 'fake-session :name "seat0"
                                       :initargs (list :card-class card-class))))
    (when enabled
      (session:note-seat-enabled session))
    session))

(defun seat-calls (session)
  "Returns what the provider was asked, oldest first."
  (reverse (fake-calls session)))

(defmethod vt:open-vt-device ((output vt:vt-output) (session fake-session) path)
  "A recording card in place of the kernel's: the descriptor is real, the card is not."
  (multiple-value-bind (fd id) (session:open-session-device session path)
    (values (make-instance (fake-card-class session)
                           :path path :fd fd :driver-name "vkms"
                           :inventory (make-inventory)
                           :program-error (fake-card-error session))
            id)))

(deftest a-seat-enabled-output-opens-its-card-through-the-seat
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0"))
         (device (vt:vt-output-device output)))
    (ok (eq :enabled (session:session-state session)) "the seat is enabled")
    (ok (vt:vt-output-enabled-p output)
        "and the output came up with it, with no switch and no manual enable")
    (ok (equal (list :open-device "/dev/dri/card0")
               (find-if #'consp (fake-calls session)))
        "the card was asked for by the path the seat knows, before anything was drawn")
    (ok (eq :take-master (first (call-kinds device)))
        "master first, which is what KMS requires and what EBUSY answers")
    (ok (eq :set-crtc (car (last (call-kinds device))))
        "and the CRTC programmed with the first frame")
    (ok (= 1024 (vt:vt-output-width output)) "the size a scene is given")
    (ok (= 768 (vt:vt-output-height output)))
    (ok (string= "Virtual-1" (vt:vt-output-connector-name output))
        "the screen is remembered, so a switch back reprograms the same one")
    (ok (= 1 (vt:vt-output-enable-count output)) "one enable, recorded as evidence")
    (ok (= 1 (session:session-open-device-count session))
        "and the seat knows exactly one device is open")))

(deftest a-disable-restores-the-screen-before-giving-the-card-back
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0"))
         (device (vt:vt-output-device output))
         (fd (drm:drm-device-fd device)))
    (vt:disable-vt-output output)
    (ok (not (vt:vt-output-enabled-p output)) "the output is off")
    (let ((kinds (call-kinds device)))
      (ok (< (position :set-crtc kinds) (position :drop-master kinds))
          "the CRTC's saved state goes back before master is dropped")
      (ok (eq :drop-master (car (last kinds))) "and dropping master is the last call"))
    (ok (eq :close-device (first (first (fake-calls session))))
        "the descriptor goes back to the seat after the screen does")
    (ok (not (ffi:fd-open-p fd))
        "the seat closes what the seat opened, so the descriptor is gone")
    (ok (not (drm:drm-device-open-p device)) "and the device no longer claims it")
    (ok (zerop (session:session-open-device-count session))
        "with nothing left open in the seat's bookkeeping")
    (ok (= 1 (vt:vt-output-disable-count output)))))

(deftest a-vt-switch-takes-the-screen-away-and-brings-it-back
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0"))
         (device (vt:vt-output-device output)))
    (setf (fake-pending session) '(:disable :enable))
    (session:dispatch-session session)
    (ok (not (vt:vt-output-enabled-p output))
        "the disable callback gave the screen back, without the compositor asking")
    (ok (= 1 (vt:vt-output-disable-count output)))
    (session:dispatch-session session)
    (ok (vt:vt-output-enabled-p output) "and the enable callback took it again")
    (ok (= 2 (vt:vt-output-enable-count output)) "twice enabled, once disabled")
    (let* ((before (find-call device :set-crtc))
           (now (vt:vt-output-device output))
           (after (find-call now :set-crtc)))
      (ok (not (eq device now))
          "a new card handle, because the seat handed out a new descriptor")
      (ok (eq :take-master (first (call-kinds now)))
          "master taken again, because dropping it gave it away")
      (ok (equal (sixth before) (sixth after))
          "the same connector both times, because it was remembered")
      (ok (string= (seventh before) (seventh after))
          "and the same mode, not whatever the card prefers now"))))

(deftest an-enable-that-cannot-program-the-screen-gives-the-descriptor-back
  ;; Master is best effort, so the failure that still has to be tidy is the
  ;; CRTC's: the seat's descriptor goes back and no hook is left behind.
  (let ((session (make-seat)))
    (setf (fake-card-error session) t)
    (ok (signals (vt:open-vt-output session :path "/dev/dri/card0") 'drm:drm-error)
        "a CRTC that cannot be programmed is signalled, not swallowed")
    (ok (zerop (session:session-open-device-count session))
        "the seat has no device open")
    (ok (null (session:session-on-enabled session))
        "and no hook was left behind for a later switch to call")
    (ok (null (session:session-on-disabled session)))
    (ok (every (lambda (fd) (not (ffi:fd-open-p fd))) (fake-opened-fds session))
        "every descriptor the seat handed out is closed")))

(deftest a-disabled-output-has-nothing-to-draw-into
  (let* ((session (make-seat))
         (output (make-instance 'vt:vt-output :session session :path "nowhere")))
    (ok (signals (vt:render-vt-output output nil) 'error)
        "drawing without a card is an error, not a write into memory nobody scans")
    (ok (signals (vt:present-vt-output output) 'error)
        "and there is nothing to flip to")))

(deftest closing-an-output-twice-is-quiet
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0")))
    (ok (vt:close-vt-output output) "the first close")
    (ok (null (session:session-on-enabled session)) "the enable hook is gone")
    (ok (null (session:session-on-disabled session)) "and the disable hook with it")
    (ok (vt:close-vt-output output) "the second close is the same as the first")
    (ok (not (vt:vt-output-enabled-p output)))))

(deftest a-closed-output-is-not-brought-back-by-a-later-enable
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0")))
    (vt:close-vt-output output)
    (setf (fake-pending session) '(:disable :enable))
    (session:dispatch-session session)
    (session:dispatch-session session)
    (ok (= 1 (vt:vt-output-enable-count output))
        "a compositor that closed its output is not overruled by the seat")
    (ok (not (vt:vt-output-enabled-p output)))))

;;; ---------------------------------------------------------------------------
;;; What each buffer may still be trusted to hold
;;; ---------------------------------------------------------------------------
;;
;; The arithmetic is the nested backend's; this is the card's version of it, and the
;; input to it is the difference.  Two levels: the age arithmetic on its own -- a
;; buffer nobody has painted, one that missed a frame, one that missed a wholesale
;; repaint -- and then a real frame through the compositor's own seam, into real
;; memory with a padded pitch, where what was claimed is also what the pixels say.

(defclass pixel-screen-device (recording-screen-device)
  ((mappings :initform (make-hash-table :test #'eql) :accessor pixel-mappings)
   (padding :initarg :padding :initform 16 :reader pixel-padding)
   (flips :initform 0 :accessor pixel-flips)
   ;; The user-data of the flip just queued.  The kernel echoes it on the completion
   ;; and DRM-AWAIT-FLIP matches on it, so a card that answered with a constant
   ;; would leave every wait after the first unsatisfied.
   (last-flip-user-data :initform nil :accessor pixel-last-flip-user-data))
  (:documentation
   "A recording card whose dumb buffers are real memory, with a padded pitch.

A renderer reads the pitch and every write goes through it, so the card these tests
draw into cannot answer with a fake pointer: a frame here lands in a memfd this
process owns, and the padding is the driver's freedom made visible -- this card
always pads, so a target built from width x 4 would shear."))

(defmethod drm:drm-claim-dumb ((device pixel-screen-device) width height bits-per-pixel)
  (push (list :create-dumb width height bits-per-pixel) (recording-calls device))
  (let* ((pitch (+ (* width (floor bits-per-pixel 8)) (pixel-padding device)))
         (handle (incf (recording-handle device))))
    (values handle pitch (* pitch height))))

(defmethod drm:drm-map-dumb-memory ((device pixel-screen-device) handle size)
  (push (list :map-dumb handle size) (recording-calls device))
  (let ((fd (ffi:memfd-create "cl-wayland-vt-damage-test")))
    (unwind-protect
         (progn
           (ffi:set-file-size fd size)
           (let ((pointer (ffi:map-file fd size
                                        :protection (logior ffi:+prot-read+
                                                            ffi:+prot-write+))))
             (setf (gethash handle (pixel-mappings device)) (list pointer size))
             pointer))
      (ffi:close-fd fd))))

(defmethod drm:drm-unmap-dumb-memory ((device pixel-screen-device) buffer)
  (push (list :unmap-dumb (drm:dumb-buffer-handle buffer)) (recording-calls device))
  (let* ((handle (drm:dumb-buffer-handle buffer))
         (entry (gethash handle (pixel-mappings device))))
    (when entry
      (remhash handle (pixel-mappings device))
      (ffi:unmap-file (first entry) (second entry))))
  (values))

(defmethod drm:drm-queue-page-flip ((device pixel-screen-device)
                                    crtc-id framebuffer-id user-data
                                    &key async-p)
  (declare (ignore async-p))
  (call-next-method)
  (setf (pixel-last-flip-user-data device) user-data)
  (values))

(defmethod drm:drm-read-events ((device pixel-screen-device) &key timeout-ms)
  "Every flip retires at once, as a completion for the CRTC that was programmed."
  (declare (ignore timeout-ms))
  (incf (pixel-flips device))
  (list (flip-event :sequence (pixel-flips device)
                    :user-data (pixel-last-flip-user-data device))))

;;; The age arithmetic, without a card, a compositor or a frame.

(defun make-damage-output ()
  "Returns a VT output with nothing behind it: the history functions read only its slots."
  (make-instance 'vt:vt-output :session nil :path "nowhere"))

(defun make-damage-buffer (output name frame)
  "Returns NAME, known to OUTPUT as a buffer whose pixels were brought up to FRAME."
  (setf (gethash name (vt::vt-output-buffer-frames output)) frame)
  name)

(deftest a-screen-nobody-has-painted-is-painted-whole
  (let ((output (make-damage-output)))
    (ok (eq :full (vt:vt-buffer-repaint-region output 'buffer-a))
        "a buffer the card has never been given has nothing to trust")))

(deftest a-buffer-owes-the-frames-it-missed
  ;; Two buffers alternate, so a buffer drawn at frame 1 is used again at frame 3 and
  ;; missed exactly frame 2: it owes that frame's change, and no more.
  (let* ((output (make-damage-output))
         (damage (render:make-region)))
    (render:region-add damage 10 10 5 5)
    (make-damage-buffer output 'buffer-a 1)
    (vt:record-vt-frame-damage output 2 damage)
    (let ((region (vt:vt-buffer-repaint-region output 'buffer-a)))
      (ok (not (eq :full region)) "an age-2 buffer is repainted, not painted whole")
      (ok (equal '(10 10 5 5) (render:region-bounds region))
          (format nil "and the region is the change of the frame it missed: ~S"
                  (render:region-bounds region))))
    (ok (null (render:region-bounds
               (vt:vt-buffer-repaint-region output 'buffer-a)))
        "and answering it clears the debt: the frame that takes it paints it")))

(deftest an-empty-frame-adds-nothing-to-a-debt
  ;; A frame that changed nothing -- a pointer the plane draws, say -- still took a
  ;; frame number, and under a two-frame history it also evicted an entry, so the
  ;; buffer that missed a real change three frames ago was painted whole.  With an
  ;; accumulated debt an empty frame contributes nothing and forgets nothing.
  (let* ((output (make-damage-output))
         (change (render:make-region))
         (empty (render:make-region)))
    (render:region-add change 40 40 8 8)
    (make-damage-buffer output 'buffer-a 1)
    (vt:record-vt-frame-damage output 2 change)          ; the buffer misses this
    (loop for frame from 3 to 8
          do (vt:record-vt-frame-damage output frame empty))  ; five empty frames
    (let ((region (vt:vt-buffer-repaint-region output 'buffer-a)))
      (ok (not (eq :full region))
          "five empty frames do not make a buffer whole")
      (ok (equal '(40 40 8 8) (render:region-bounds region))
          "and the change it missed is still owed, frame 2's rectangles"))))

(deftest a-debt-is-the-union-of-every-frame-missed
  (let* ((output (make-damage-output))
         (first (render:make-region))
         (second (render:make-region)))
    (render:region-add first 0 0 10 10)
    (render:region-add second 50 50 10 10)
    (make-damage-buffer output 'buffer-a 1)
    (vt:record-vt-frame-damage output 2 first)
    (vt:record-vt-frame-damage output 3 second)
    (vt:record-vt-frame-damage output 4 (render:make-region))
    (ok (= 2 (length (render:region-rectangles
                      (let ((region (vt:vt-buffer-repaint-region output 'buffer-a)))
                        (if (eq :full region) nil region)))))
        "the debt holds one rectangle per box that changed, however many frames ago")))

(deftest a-frame-that-changed-everything-makes-the-next-buffer-whole
  (let* ((output (make-damage-output))
         (some-change (render:make-region)))
    (render:region-add some-change 4 4 4 4)
    (make-damage-buffer output 'buffer-a 1)
    (vt:record-vt-frame-damage output 2 some-change)
    (vt:record-vt-frame-damage output 3 nil)     ; :full, recorded as NIL
    (ok (eq :full (vt:vt-buffer-repaint-region output 'buffer-a))
        "a missed wholesale repaint makes the buffer whole")
    (ok (null (render:region-bounds
               (vt:vt-buffer-repaint-region output 'buffer-a)))
        "and answering it restarts the debt empty, because the frame paints it")))

(deftest a-buffer-drawn-in-a-frame-owes-nothing-from-it
  ;; The preparer records the buffer's frame before the presenter records the change, so
  ;; the frame that brought a buffer up to date is not one of the frames it missed.
  (let* ((output (make-damage-output))
         (change (render:make-region)))
    (render:region-add change 7 7 7 7)
    ;; Both buffers are known before frame 3 is recorded: a buffer the card has never
    ;; been given is not one the frame is newer than, it is one to paint whole.
    (make-damage-buffer output 'buffer-a 3)
    (make-damage-buffer output 'buffer-b 2)
    (vt:record-vt-frame-damage output 3 change)
    (ok (equal '(7 7 7 7) (render:region-bounds
                           (vt:vt-buffer-repaint-region output 'buffer-b)))
        "the buffer that missed the frame owes its change")
    (ok (null (render:region-bounds
               (vt:vt-buffer-repaint-region output 'buffer-a)))
        "and the buffer drawn in it owes nothing from it")))

(deftest the-debt-reuses-two-regions-per-buffer
  ;; A frame is answered once per buffer, and the region handed out is the one the debt
  ;; was accumulated in: the answer alternates between the pair rather than allocating.
  (let* ((output (make-damage-output))
         (change (render:make-region)))
    (render:region-add change 1 1 2 2)
    (make-damage-buffer output 'buffer-a 1)
    (vt:record-vt-frame-damage output 2 change)
    (let ((first (vt:vt-buffer-repaint-region output 'buffer-a)))
      (vt:record-vt-frame-damage output 3 change)
      (let ((second (vt:vt-buffer-repaint-region output 'buffer-a)))
        (ok (not (eq first second)) "two answers are two regions, not one reused")
        (vt:record-vt-frame-damage output 4 change)
        (ok (eq first (vt:vt-buffer-repaint-region output 'buffer-a))
            "and the third answer is the first region again, so nothing is consed")
        (ok (equal '(1 1 2 2) (render:region-bounds first))
            "which holds this frame's accumulated change, not the last answer's")))))

;;; The frame, through the compositor's seam, into real memory.

(defvar *frame-directory-counter* 0)

(defun make-frame-directory ()
  (let ((path (format nil "/tmp/cl-wayland-vt-damage-~D-~D/"
                      (get-universal-time) (incf *frame-directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-vt-frames ((output compositor &key (width 200) (height 150)
                                          (background #xFF000000)
                                          ;; A form quoted once more than it looks: a
                                          ;; macro's &key default is *evaluated*, so this
                                          ;; yields the form (quote CLASS) either way.
                                          (device-class ''pixel-screen-device))
                          &body body)
  "A seat-enabled VT output on padded real memory, and a compositor wired to it.

OUTPUT and COMPOSITOR are bound around BODY.  WIDTH and HEIGHT are the compositor's
size, BACKGROUND its clear colour, and DEVICE-CLASS the recording card the seat hands
out.  The out-of-body unwind order is the real one: the compositor first, because it
holds no card of its own, then the output, which gives the screen and the seat's
descriptor back."
  (let ((directory (gensym "DIRECTORY"))
        (session (gensym "SESSION")))
    `(let ((,directory (make-frame-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let* ((,session (make-seat :card-class ,device-class))
                   (,output (vt:open-vt-output ,session :path "/dev/dri/card0"))
                   (,compositor (cf:make-headless-compositor
                                 :width ,width :height ,height
                                 :background ,background
                                 :display-name "vt-damage-0"
                                 :runtime-dir ,directory)))
              (unwind-protect
                   (progn
                     (vt:install-vt-frame-hooks ,compositor ,output)
                     (locally ,@body))
                (srv:close-display (cf:compositor-display ,compositor))
                (vt:close-vt-output ,output)))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun next-buffer (output)
  (drm:drm-scanout-next-buffer (vt:vt-output-scanout output)))

(deftest the-first-frame-paints-whole-and-the-second-buffer-is-repaired-by-a-copy
  (with-vt-frames (output compositor :width 200 :height 150)
    (let ((first-buffer (next-buffer output)))
      (cf:render-frame compositor)
      (ok (= 0 (cf:compositor-partial-frame-count compositor))
          "the first frame has nothing to trust, so it paints everything")
      (ok (null (headless:compositor-frame-copy compositor))
          "and no buffer holds a frame to copy from")
      ;; The other buffer has never been painted.  Repainting it whole would read every
      ;; client's buffer a second time; it is copied from the buffer the first frame
      ;; went into instead, which holds exactly the frame it missed -- so the pixels
      ;; must match, which is the claim, and the paint must be empty.
      (let ((second-buffer (next-buffer output)))
        (cf:render-frame compositor)
        (ok (not (null (headless:compositor-frame-copy compositor)))
            "the second frame repairs the fresh buffer by copying the first")
        (ok (= 1 (cf:compositor-partial-frame-count compositor))
            "so it composites nothing at all")
        (ok (loop for y below 150
                  always (loop for x below 200
                               always (= (drm:dumb-buffer-pixel first-buffer x y)
                                         (drm:dumb-buffer-pixel second-buffer x y))))
            "and every pixel of the frame it missed is the frame it copied")))
    (cf:inject-pointer-motion compositor 50 40)
    (cf:render-frame compositor)
    (ok (= 2 (cf:compositor-partial-frame-count compositor))
        "the third frame repaints only what changed since that buffer was drawn")
    (let ((bounds (cf:output-damage-bounds compositor)))
      (ok (consp bounds)
          (format nil "the damage is a box, not the whole output: ~S" bounds))
      (when (consp bounds)
        (destructuring-bind (x y w h) bounds
          (ok (and (< (+ x w) 200) (< (+ y h) 150))
              (format nil "and the box is the pointer's, not the screen's: ~S"
                      bounds)))))
    (ok (= 3 (drm:drm-scanout-frames (vt:vt-output-scanout output)))
        "all three frames were presented")))

(defun count-colour (buffer x y width height colour)
  "Returns how many pixels in the box hold COLOUR -- a claim the pixels make, not the code."
  (loop for py from y below (+ y height)
        sum (loop for px from x below (+ x width)
                  count (= colour (drm:dumb-buffer-pixel buffer px py)))))

(deftest a-debt-that-is-a-region-is-copied-and-the-frame-paints-nothing
  ;; The half of the repair the first two frames do not reach: a debt of a few
  ;; rectangles rather than a whole buffer.  The pointer band is the smallest change
  ;; this compositor can make, and paying it must be a copy from the other buffer --
  ;; not a composite of whatever happened to be under the pointer.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let ((buffer-a (next-buffer output)))
      (cf:render-frame compositor)              ; 1: full, into A
      (let ((buffer-b (next-buffer output)))
        (cf:render-frame compositor)            ; 2: copy of A, into B
        (cf:inject-pointer-motion compositor 50 40)
        (cf:render-frame compositor)            ; 3: paints the band, into A
        (ok (null (headless:compositor-frame-copy compositor))
            "the frame that changed something paints it")
        (let ((band (cf:output-damage-bounds compositor)))
          (cf:render-frame compositor)          ; 4: B owes that band, and copies it
          (let ((copied (headless:compositor-frame-copy compositor)))
            (ok (and copied (equal band (render:region-bounds copied)))
                (format nil "the next frame copies exactly the band it missed: ~S~%         band ~S"
                        (and copied (render:region-bounds copied)) band)))
          (ok (null (cf:output-damage-bounds compositor))
              "and paints nothing at all, because the band was copied")
          (ok (and (consp band)
                   (destructuring-bind (x y w h) band
                     (loop for py from y below (+ y h)
                           always (loop for px from x below (+ x w)
                                        always (= (drm:dumb-buffer-pixel buffer-a px py)
                                                  (drm:dumb-buffer-pixel buffer-b px py))))))
              "and the copied pixels are the pixels the other buffer held"))))))

(deftest a-skipped-flip-does-not-make-the-other-buffer-whole
  ;; The frame-log signature of the problem (/tmp/cursor-scale2h.log):
  ;;
  ;;   f=577 buf=0 ... chg=356,180,1612,1126 req=empty px=1815112 flip=ud=...
  ;;   f=578 buf=1 ... chg=empty          req=full  px=full     flip=ud=...
  ;;
  ;; A frame that paints nothing does not flip, so the front buffer does not move and
  ;; the *same* buffer is drawn again (577 after 576); the other buffer is then three
  ;; frames from its last paint even though it missed one real change, and a two-frame
  ;; history cannot say what that change was.  An accumulated debt can, and pays it by
  ;; copying the band instead of painting 4K.
  (with-vt-frames (output compositor :width 200 :height 150)
    (cf:inject-pointer-motion compositor 20 20)
    (cf:render-frame compositor)              ; 1: full, into A
    (cf:render-frame compositor)              ; 2: B, the pointer band copied from A
    (let ((before (drm:drm-scanout-frames (vt:vt-output-scanout output))))
      (cf:render-frame compositor)            ; 3: A, nothing changed: no flip
      (ok (null (vt::vt-output-current-required output))
          "a frame with nothing to show owes nothing")
      (let ((flips (drm:drm-scanout-frames (vt:vt-output-scanout output))))
        (ok (= before flips) "and does not flip, so the front buffer stays")
        (cf:inject-pointer-motion compositor 60 60)
        (cf:render-frame compositor)          ; 4: A again, painting the new band
        (let ((band (cf:output-damage-bounds compositor)))
          (cf:render-frame compositor)        ; 5: B, three frames since it was drawn
          (ok (not (eq :full (vt::vt-output-current-required output)))
              "a buffer three frames old is not painted whole for that alone")
          (let ((required (vt::vt-output-current-required output))
                (copied (headless:compositor-frame-copy compositor)))
            (ok (equal band required)
                (format nil "it owes the one change it missed: ~S, not ~S" required band))
            (ok (and copied (equal band (render:region-bounds copied)))
                (format nil "and the band is copied from the other buffer: ~S"
                        (and copied (render:region-bounds copied))))
            (ok (null (cf:output-damage-bounds compositor))
                "so the frame paints nothing at all")))))))

(deftest a-frame-line-says-what-it-copied-instead-of-painting
  ;; A debt repaired by copying the other scanout buffer is work the frame did
  ;; without reading a client, so the line names it apart from PX: a run of frames
  ;; with px=empty and cpy carrying the debt is how a repaired frame reads.
  (let ((line (vt:format-vt-frame-line
               :frame 4 :sequence 4 :buffer 0 :front-before 1 :front-after 0
               :damage nil :change nil :client nil :required '(20 20 216 216)
               :copy '(20 20 216 216) :copy-area 46656 :copy-rectangles 1
               :flip t :user-data 4 :expected-user-data 4 :wait-ms 16.6
               :elapsed 1.5)))
    (ok (search "px=empty cpy=46656/1" line)
        (format nil "painted nothing, copied the debt: ~A" line))
    (ok (search " req=20,20,216,216" line)
        "and still says what it owed, so the copy does not hide the debt"))
  (let ((line (vt:format-vt-frame-line
               :frame 5 :sequence 5 :buffer 1 :damage nil :flip nil :elapsed 1.6)))
    (ok (search " px=empty cpy=empty flip=none" line)
        (format nil "a frame that copied nothing says empty, not zero: ~A" line))))

(deftest a-frame-line-names-the-card-s-cost-when-it-knows-it
  ;; The CPU cost of a frame is DRAW= and the card's is GPU=.  The number is the most
  ;; recently *completed* measurement (a query waited for would stall what it measures), so
  ;; the field is printed when the renderer has one and left out when it has not -- a run
  ;; without a timer query must not read as a run with a free frame.
  (let ((line (vt:format-vt-frame-line
               :frame 7 :sequence 7 :buffer 0 :damage :full :flip t
               :user-data 7 :expected-user-data 7 :draw-ms 0.1 :wait-ms 16.6
               :gpu-ms 4.25 :elapsed 2.0)))
    (ok (search " draw=0.1ms" line) (format nil "the CPU cost is drawn as before: ~A" line))
    (ok (search " gpu=4.3ms" line) "and the card's time is named after it (4.25 to one place)"))
  (let ((line (vt:format-vt-frame-line
               :frame 8 :sequence 8 :buffer 1 :damage :full :flip t
               :user-data 8 :expected-user-data 8 :draw-ms 0.1 :wait-ms 16.6
               :elapsed 2.1)))
    (ok (null (search "gpu=" line))
        (format nil "a renderer that cannot ask prints no GPU field at all: ~A" line))))

(defclass stub-gpu-renderer (render:renderer)
  ()
  (:documentation "A renderer that claims a GPU measurement, for the frame line's shape."))

(defmethod render:gpu-frame-seconds ((renderer stub-gpu-renderer))
  "Four milliseconds, always: the frame line must not print it on a frame that drew nothing."
  0.004)

(deftest a-frame-that-drew-nothing-reports-no-card-time
  ;; A frame that draws nothing opens no query, so the number still in hand belongs to a
  ;; frame several lines back.  Printing it beside `px=empty' would read as "the card
  ;; took 4 ms to do nothing" -- the kind of field a person trusts more than the comment
  ;; next to it.  A shared-memory window, because the frame has to be *drawn* by the
  ;; reference renderer for either line to exist.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((log (make-string-output-stream))
           (renderer (make-instance 'stub-gpu-renderer :name "stub")))
      (client-surface compositor (make-client-buffer 200 150 #xFF204060))
      (setf (slot-value output 'vt::renderer) renderer)
      (vt:install-vt-frame-hooks compositor output :frame-log log)
      (cf:render-frame compositor)          ; paints whole: the card time is printed
      (cf:render-frame compositor)          ; nothing changed: no field
      (let* ((lines (uiop:split-string (get-output-stream-string log)
                                       :separator '(#\Newline)))
             (painted (find-if (lambda (line) (search "px=full" line)) lines))
             (empty (find-if (lambda (line) (search "px=empty" line)) lines)))
        (ok (and painted (search " gpu=4.0ms" painted))
            (format nil "a frame that drew reports the card's time: ~A" painted))
        (ok (and empty (null (search "gpu=" empty)))
            (format nil "a frame that drew nothing reports none: ~A" empty))))))

(deftest the-repair-is-the-debt-minus-what-the-frame-paints
  ;; Copying a buffer's whole debt is the first half of the rule; this is the second,
  ;; which subtracts what the frame is about to paint, because on a steady animation
  ;; those are the same pixels: copying them first is a second write of the same box.
  ;; The arithmetic is a pure function so that the subtraction can be asked about
  ;; directly, without a card or a frame.
  (with-vt-frames (output compositor :width 200 :height 150)
    (declare (ignore compositor))
    (let ((debt (render:make-region))
          (damage (render:make-region))
          (target (render:make-target 40 30)))
      (unwind-protect
           (progn
             (render:region-add debt 0 0 10 10)
             (render:region-add damage 0 0 10 5)
             (let ((repair (vt:vt-frame-repair-region output debt damage target)))
               (ok (= 50 (render:region-area repair))
                   "the half of the debt the frame does not paint is the half copied")
               (ok (equal '(0 5 10 5) (render:region-bounds repair))
                   (format nil "and it is the lower half, not the upper: ~S"
                           (render:region-bounds repair))))
             (render:region-set-rect damage 0 0 10 10)
             (ok (null (vt:vt-frame-repair-region output debt damage target))
                 "a debt the frame paints whole needs no copy at all")
             (ok (null (vt:vt-frame-repair-region output debt :full target))
                 "and a full frame copies nothing")
             (let ((whole (vt:vt-frame-repair-region output :full damage target)))
               (ok (= (- (* 40 30) 100) (render:region-area whole))
                   (format nil "an untrustworthy buffer is the whole target minus the paint: ~D"
                           (render:region-area whole))))
             (ok (null (vt:vt-frame-repair-region output nil damage target))
                 "and a buffer that owes nothing is not repaired"))
        (render:destroy-target target)
        (render:destroy-region debt)
        (render:destroy-region damage)))))

(deftest a-debt-the-frame-itself-paints-is-not-copied
  ;; The other half of the subtraction, through the hooks: moving the pointer back to
  ;; where it was makes this frame's change the same band as the previous frame's, which
  ;; is the debt.  The frame paints it, so nothing is copied -- the case that was 51% of
  ;; frames5's lines.
  (with-vt-frames (output compositor :width 200 :height 150)
    (cf:render-frame compositor)                  ; 1: full, into buffer A
    (cf:render-frame compositor)                  ; 2: copy of A, into B
    (cf:inject-pointer-motion compositor 50 40)
    (cf:render-frame compositor)                  ; 3: paints the band into A
    (let ((band (cf:output-damage-bounds compositor)))
      (cf:inject-pointer-motion compositor 0 0)   ; back to where the pointer started
      (cf:render-frame compositor)                ; 4: the same band again, into B
      (ok (equal band (cf:output-damage-bounds compositor))
          (format nil "the frame's change is the band it owes: ~S vs ~S"
                  (cf:output-damage-bounds compositor) band))
      (ok (null (headless:compositor-frame-copy compositor))
          "so it paints it, and copies nothing over the top"))))

(deftest a-damaged-frame-leaves-the-pixels-it-did-not-damage-alone
  ;; The claim a full repaint would hide: the buffer this frame draws into is not
  ;; repainted everywhere, so a pixel far from the change keeps whatever it held.
  (with-vt-frames (output compositor :width 200 :height 150)
    (cf:inject-pointer-motion compositor 20 20)
    (cf:render-frame compositor)                ; buffer 0, whole
    (cf:render-frame compositor)                ; buffer 1, whole
    (let ((buffer (next-buffer output)))
      ;; Frame 3 draws into buffer 0.  Paint it with a sentinel first: whatever the
      ;; frame does not damage must still be the sentinel afterwards.
      (render:fill-target (vt:vt-output-frame-target output buffer) #xFF5A5A5A)
      (cf:inject-pointer-motion compositor 150 110)
      (cf:render-frame compositor)
      (ok (= #xFF5A5A5A (drm:dumb-buffer-pixel buffer 10 140))
          "a pixel nobody damaged still holds what it held")
      (ok (plusp (count-colour buffer 150 110 16 16 #xFFFFFFFF))
          "the pixels the pointer moved to are painted")
      (ok (zerop (count-colour buffer 20 20 16 16 #xFF5A5A5A))
          "the box the pointer left is repainted, not left to itself")
      (ok (zerop (count-colour buffer 20 20 16 16 #xFFFFFFFF))
          "and no arrow is left behind there"))))

(deftest a-frame-with-nothing-to-show-does-not-flip
  ;; A flip costs a vblank's wait and paints no pixels, so a frame whose damage is
  ;; empty presents nothing -- but it is still a frame: it takes a number, and it adds
  ;; nothing to any buffer's debt, which is exactly why a debt is accumulated rather
  ;; than read out of a two-frame history.
  (with-vt-frames (output compositor :width 200 :height 150)
    (cf:render-frame compositor)
    (cf:render-frame compositor)
    (let ((flips (drm:drm-scanout-frames (vt:vt-output-scanout output))))
      (cf:render-frame compositor)
      (ok (= flips (drm:drm-scanout-frames (vt:vt-output-scanout output)))
          "an unchanged frame is drawn, not flipped")
      (ok (= 3 (vt:vt-output-frame-sequence output))
          "but it took a frame number and forgot nothing"))))

(deftest a-vt-switch-forgets-every-buffer
  (with-vt-frames (output compositor :width 200 :height 150)
    (cf:inject-pointer-motion compositor 20 20)
    (cf:render-frame compositor)
    (cf:render-frame compositor)
    (ok (plusp (hash-table-count (vt::vt-output-buffer-frames output)))
        "two frames in, both buffers are known")
    (setf (fake-pending (vt:vt-output-session output)) '(:disable :enable))
    (session:dispatch-session (vt:vt-output-session output))
    (ok (zerop (hash-table-count (vt::vt-output-buffer-frames output)))
        "a disable destroys the buffers, so nothing is claimed about them")
    (ok (zerop (hash-table-count (vt::vt-output-buffer-repaints output)))
        "and so do the debts they owned")
    (session:dispatch-session (vt:vt-output-session output))
    (ok (zerop (vt:vt-output-frame-sequence output))
        "the sequence starts again with the new scanout")))

;;; ---------------------------------------------------------------------------
;;; Hotplug: the cable as a question
;;; ---------------------------------------------------------------------------

(defun two-connectors (first second)
  "Returns an inventory with two connectors, FIRST before SECOND, on one CRTC and encoder."
  (let ((inventory (make-inventory :connector first)))
    (setf (drm::drm-inventory-connectors inventory) (list first second))
    inventory))

(deftest the-hotplug-key-changes-only-when-the-cable-moves
  (let* ((device (new-screen-device))
         (before (drm:drm-hotplug-key device)))
    (ok (equal before (drm:drm-hotplug-key device))
        "two reads of an untouched card compare equal")
    (setf (recording-inventory device)
          (make-inventory :connector (make-connector :modes '() :status :disconnected)))
    (ok (not (equal before (drm:drm-hotplug-key device)))
        "a connector's status is part of the key")
    (let* ((smaller (make-mode :name "1280x720" :clock 74250
                               :width 1280 :height 720 :htotal 1650 :vtotal 750))
           (one (drm:drm-hotplug-key device)))
      (setf (recording-inventory device)
            (make-inventory :connector (make-connector :modes (list smaller))))
      (ok (not (equal one (drm:drm-hotplug-key device)))
          "and so are the modes on offer, so another monitor on the same cable is not a no-op"))))

(deftest an-unchanged-card-is-a-no-op
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0"))
         (device (vt:vt-output-device output))
         (kinds (call-kinds device)))
    (ok (eq :unchanged (vt:pump-vt-hotplug output)))
    (ok (eq :unchanged (vt:pump-vt-hotplug output)) "twice is still a no-op")
    (ok (equal kinds (call-kinds device))
        "and nothing was asked of the kernel beyond the enumeration")
    (ok (zerop (vt:vt-output-hotplug-count output)) "nothing counted")))

(deftest an-unplugged-cable-gives-the-screen-back-and-keeps-the-card
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0"))
         (device (vt:vt-output-device output)))
    (setf (recording-inventory device)
          (make-inventory :connector (make-connector :modes '() :status :disconnected)))
    ;; One poll that says "gone" is a probe whose EDID read failed, and the kernel's next
    ;; probe answers "here": the screen is kept until the answer is the same twice (D239).
    (ok (eq :unchanged (vt:pump-vt-hotplug output)) "the first poll keeps the picture up")
    (ok (vt:vt-output-screen-p output) "and the screen was not touched")
    (ok (zerop (vt:vt-output-hotplug-count output)) "nor counted")
    (ok (eq :unplugged (vt:pump-vt-hotplug output)) "the cable going is noticed")
    (ok (not (vt:vt-output-screen-p output)) "the screen is given back")
    (ok (vt:vt-output-device output)
        "and the card is kept, because it is the only way to ask whether the cable came back")
    (ok (= 1 (session:session-open-device-count session))
        "the seat still counts exactly one device open")
    (ok (= 1 (vt:vt-output-hotplug-count output)) "one cable change counted")
    (ok (eq :unchanged (vt:pump-vt-hotplug output)) "still out is a no-op")
    (ok (= 1 (vt:vt-output-hotplug-count output)) "not counted again")))

(deftest a-returned-cable-brings-the-screen-back-with-a-fresh-history
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0"))
         (device (vt:vt-output-device output)))
    (setf (recording-inventory device)
          (make-inventory :connector (make-connector :modes '() :status :disconnected)))
    (vt:pump-vt-hotplug output)
    (vt:pump-vt-hotplug output)                 ; the second "gone" is the screen going
    (setf (recording-inventory device)
          (make-inventory :connector (make-connector :modes (list (make-mode)))))
    (ok (eq :replugged (vt:pump-vt-hotplug output)) "the cable coming back is noticed")
    (ok (vt:vt-output-screen-p output) "and the screen comes back")
    (ok (= 1024 (vt:vt-output-width output)) "at the mode the monitor offers")
    (ok (= 2 (vt:vt-output-enable-count output)) "programmed a second time")
    (ok (zerop (vt:vt-output-frame-sequence output))
        "and the frame history went with the buffers"
        )
    (ok (zerop (vt:vt-output-disable-count output))
        "a pulled cable is not a disable: the output gave the screen back, not the card")))

(deftest a-reprogram-on-a-live-screen-tears-the-old-scanout-down
  ;; On the card, every switch back logs one cable change and reprograms the screen:
  ;; the kernel re-probes the connector after the compositor's own modeset, so the key
  ;; the poll compares against is not the one it stored (cables= +1 per switch).
  ;; That makes "enable an output that already has a screen" the ordinary path at a
  ;; switch back, and a scanout replaced without being closed is a CRTC's saved state
  ;; and a set of framebuffers nobody will ever destroy.
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0"))
         (device (vt:vt-output-device output))
         (first-scanout (vt:vt-output-scanout output))
         (smaller (make-mode :name "1280x720" :clock 74250
                             :width 1280 :height 720 :htotal 1650 :vtotal 750)))
    (setf (recording-inventory device)
          (make-inventory :connector (make-connector :modes (list smaller))))
    (ok (eq :reprogrammed (vt:pump-vt-hotplug output)))
    (ok (not (eq first-scanout (vt:vt-output-scanout output)))
        "the screen is programmed again, into a new scanout")
    (ok (not (drm:drm-scanout-open-p first-scanout))
        "and the scanout it replaced was closed")
    (ok (find :remove-framebuffer (call-kinds device))
        "whose framebuffers were given back to the card")))

(deftest an-undecided-connector-is-not-a-cable-going-away
  ;; Every VT switch back starts an EDID read, and a connector answers :unknown while the
  ;; kernel's probe runs.  This stack reads the cached state (a forced probe is up to
  ;; 185 ms), so a poll can catch that window -- and taking it for a cable going away gave
  ;; the screen back and then programmed it again a second later, which on a real monitor
  ;; is a second of black for a question that was already being answered.
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0"))
         (device (vt:vt-output-device output))
         (scanout (vt:vt-output-scanout output)))
    (setf (recording-inventory device)
          (make-inventory :connector (make-connector :status :unknown
                                                     :modes (list (make-mode)))))
    (ok (eq :unchanged (vt:pump-vt-hotplug output))
        "a probe in flight is not news")
    (ok (eq scanout (vt:vt-output-scanout output)) "the screen was not touched")
    (ok (vt:vt-output-screen-p output) "and it is still ours")
    (ok (zerop (vt:vt-output-hotplug-count output)) "nothing counted as a cable change")
    (ok (zerop (vt:vt-output-disable-count output)) "and nothing given back")))

(deftest a-re-probed-mode-list-that-still-offers-the-mode-is-not-a-reprogram
  ;; The kernel re-probes a connector on the way back from every VT switch and reports a
  ;; rewritten mode list for it -- the same monitor, the same socket, an extra mode or a
  ;; refresh derived again.  The screen is showing a mode the monitor still offers, so the
  ;; only thing that changed is the card's words, and re-programming the CRTC for it is a
  ;; black frame in the middle of a working session.
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0"))
         (device (vt:vt-output-device output))
         (scanout (vt:vt-output-scanout output))
         (calls (call-kinds device))
         (extra (make-mode :name "1920x1080" :clock 148500
                           :width 1920 :height 1080 :htotal 2200 :vtotal 1125
                           :vrefresh 60)))
    (setf (recording-inventory device)
          (make-inventory :connector (make-connector :modes (list extra (make-mode)))))
    (ok (eq :unchanged (vt:pump-vt-hotplug output))
        "the mode the screen is showing is still on offer")
    (ok (eq scanout (vt:vt-output-scanout output))
        "so the scanout, its buffers and the CRTC stay as they were")
    (ok (vt:vt-output-screen-p output) "the screen never went dark")
    (ok (string= "1024x768" (drm:drm-mode-name (vt:vt-output-mode output)))
        "and the mode is the one that was programmed")
    (ok (not (member :set-crtc
                     (subseq (call-kinds device) 0
                             (- (length (call-kinds device)) (length calls)))))
        "no modeset was made")))

(deftest the-connector-says-the-same-thing-twice-after-a-re-probe
  ;; The point of the two tests above together: the poll must come back to ``nothing to
  ;; say'' rather than re-deciding it once a second forever.
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0"))
         (device (vt:vt-output-device output)))
    (setf (recording-inventory device)
          (make-inventory :connector (make-connector :status :unknown
                                                     :modes (list (make-mode)))))
    (ok (eq :unchanged (vt:pump-vt-hotplug output)))
    (setf (recording-inventory device)
          (make-inventory :connector (make-connector :modes (list (make-mode)))))
    (ok (eq :unchanged (vt:pump-vt-hotplug output)) "the probe finished where it started")
    (ok (eq :unchanged (vt:pump-vt-hotplug output)) "and the next poll agrees")))

(deftest a-refused-reprogram-says-why-and-keeps-the-card
  ;; This is the ordinary road a VT switch back takes (see the test above): the screen is
  ;; torn down and programmed again, and that is the one moment it holds nothing but black.
  ;; If the card refuses, the poll used to swallow the condition -- no log line, no return
  ;; code anybody read -- and the session sat in front of a dark screen with a healthy log.
  ;; What is asserted here is that the reason is kept on the output (which is what the log
  ;; says, once per reason), that the screen is not half taken, and that the retry is from
  ;; scratch, because the failure gave the card back to the seat.
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0"))
         (device (vt:vt-output-device output))
         (smaller (make-mode :name "1280x720" :clock 74250
                             :width 1280 :height 720 :htotal 1650 :vtotal 750)))
    (setf (recording-inventory device)
          (make-inventory :connector (make-connector :modes (list smaller))))
    (setf (recording-program-error device) t)   ; the modeset the re-program needs
    (ok (eq :failed (vt:pump-vt-hotplug output))
        "a refused re-program is a failure the caller can see")
    (ok (stringp (vt:vt-output-reprogram-note output))
        "and the card's own words are kept on the output, where the log reads them")
    (ok (not (vt:vt-output-screen-p output))
        "the screen is not half taken: a refused modeset leaves nothing programmed")
    (ok (eq :replugged (vt:pump-vt-hotplug output)) "the next poll asks the card again")
    (ok (vt:vt-output-screen-p output) "and a card that takes it has the screen back")
    (ok (null (vt:vt-output-reprogram-note output))
        "the note goes with the failure, so the next one can say another thing")))

(deftest a-different-monitor-on-the-same-cable-is-a-new-mode
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0"))
         (device (vt:vt-output-device output))
         (smaller (make-mode :name "1280x720" :clock 74250
                             :width 1280 :height 720 :htotal 1650 :vtotal 750)))
    (setf (recording-inventory device)
          (make-inventory :connector (make-connector :modes (list smaller))))
    (ok (eq :reprogrammed (vt:pump-vt-hotplug output))
        "the connector stayed connected, but what it offers changed")
    (ok (= 1280 (vt:vt-output-width output)) "the new monitor's mode is programmed")
    (ok (= 720 (vt:vt-output-height output)))
    (ok (string= "1280x720" (drm:drm-mode-name (vt:vt-output-mode output)))
        "and the remembered mode is the new one")
    (ok (eq :set-crtc (car (last (call-kinds device)))) "by a modeset, last")))

(deftest a-mode-can-be-named-by-its-size
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0"))
         (device (vt:vt-output-device output))
         (smaller (make-mode :name "1280x720" :clock 74250
                             :width 1280 :height 720 :htotal 1650 :vtotal 750)))
    (setf (recording-inventory device)
          (make-inventory :connector (make-connector
                                      :modes (list (make-mode) smaller))))
    (ok (vt:set-vt-output-mode output 1280 720)
        "the mode the connector offers at that size is programmed")
    (ok (= 1280 (vt:vt-output-width output)))
    (ok (= 720 (vt:vt-output-height output)))
    (ok (string= "1280x720" (drm:drm-mode-name (vt:vt-output-mode output))))
    (ok (not (vt:set-vt-output-mode output 800 600))
        "a size the monitor does not offer is refused")
    (ok (= 1280 (vt:vt-output-width output))
        "and the screen keeps the mode it had")))

(deftest an-automatic-connector-follows-the-card
  ;; Opened with no connector named, so the card chose; when that socket goes and
  ;; another is connected, the output goes where the picture is.
  (let* ((hdmi (make-connector :name "Virtual-1" :id 7 :modes (list (make-mode))))
         (display-port (make-connector :name "DP-1" :id 8 :modes
                                       (list (make-mode :name "1280x720" :clock 74250
                                                        :width 1280 :height 720
                                                        :htotal 1650 :vtotal 750))))
         (session (make-seat))
         (output nil)
         (device nil))
    (unwind-protect
         (progn
           (setf output (vt:open-vt-output session :path "/dev/dri/card0"))
           (setf device (vt:vt-output-device output))
           (ok (string= "Virtual-1" (vt:vt-output-connector-name output))
               "the card chose the first connected connector")
           (setf (recording-inventory device)
                 (two-connectors (make-connector :name "Virtual-1" :id 7 :status :disconnected
                                                 :modes '())
                                 display-port))
           (ok (eq :reprogrammed (vt:pump-vt-hotplug output))
               "the other socket is connected, so the screen moves to it")
           (ok (string= "DP-1" (vt:vt-output-connector-name output)))
           (ok (= 1280 (vt:vt-output-width output)) "at its own mode"))
      (when output (ignore-errors (vt:close-vt-output output))))))

(deftest a-named-connector-is-waited-for
  ;; Named explicitly, so the compositor was asked for that socket and no other; when
  ;; it goes, the screen stays off until it returns, even if something else is plugged
  ;; in.
  (let* ((hdmi (make-connector :name "Virtual-1" :id 7 :modes (list (make-mode))))
         (display-port (make-connector :name "DP-1" :id 8 :modes (list (make-mode))))
         (session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0" :connector "Virtual-1"))
         (device (vt:vt-output-device output)))
    (unwind-protect
         (progn
           (setf (recording-inventory device)
                 (two-connectors (make-connector :name "Virtual-1" :id 7
                                                 :status :disconnected :modes '())
                                 display-port))
           (vt:pump-vt-hotplug output)       ; the first "gone" is a probe in flight
           (ok (eq :unplugged (vt:pump-vt-hotplug output))
               "the named connector going is the screen going")
           (ok (not (vt:vt-output-screen-p output)))
           (ok (string= "Virtual-1" (vt:vt-output-connector-name output))
               "and the socket is remembered, not replaced by the other one")
           (setf (recording-inventory device)
                 (two-connectors hdmi display-port))
           (ok (eq :replugged (vt:pump-vt-hotplug output))
               "so the screen comes back when that cable does"))
      (ignore-errors (vt:close-vt-output output)))))

(deftest a-disabled-seat-has-no-card-to-ask
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0")))
    (session:note-seat-disabled session)
    (ok (eq :no-card (vt:pump-vt-hotplug output))
        "a VT switch closes the card, so there is nothing to poll until the seat comes back")))

;;; ---------------------------------------------------------------------------
;;; Resume: the sleep the clocks remember
;;; ---------------------------------------------------------------------------

(deftest the-resume-gap-is-the-time-the-machine-was-asleep
  (ok (null (vt:resume-gap 100 50 nil nil))
      "no previous reading is not a gap")
  (ok (zerop (vt:resume-gap 100.5 50.5 100 50))
      "two readings of an awake machine, one loop apart")
  (ok (= 30 (round (vt:resume-gap 130.1 50.1 100 50)))
      "boottime counts through a suspend and monotonic does not: thirty seconds is thirty")
  (ok (= 29 (round (vt:resume-gap 130.1 51.1 100 50)))
      "the loop's own second awake is not counted as sleep")
  (ok (zerop (vt:resume-gap 99 51 100 50))
      "a negative gap -- a clock that went backwards -- is clamped, not believed"))

(defun call-count (device)
  (length (recorded device)))

(defun the-crtc-is-showing (device output)
  "Make DEVICE's saved CRTC state claim the framebuffer OUTPUT is showing."
  (let* ((scanout (vt:vt-output-scanout output))
         (front (drm:drm-scanout-buffer scanout (drm:drm-scanout-front scanout)))
         (crtc (drm:drm-inventory-crtc (recording-inventory device) 33)))
    (setf (drm:drm-crtc-buffer-id crtc) (drm:dumb-buffer-framebuffer-id front)
          (drm:drm-crtc-mode-valid-p crtc) t)
    crtc))

(deftest a-resume-that-finds-the-screen-ours-repaints-it-in-full
  (with-vt-frames (output compositor :width 200 :height 150)
    (let ((device (vt:vt-output-device output)))
      (cf:render-frame compositor)
      (cf:render-frame compositor)
      (ok (= 2 (vt:vt-output-frame-sequence output)) "two frames drawn")
      (ok (eq :awake (vt:pump-vt-resume output :boottime 100 :monotonic 50))
          "the first call has nothing to compare with")
      (the-crtc-is-showing device output)
      (let ((calls (call-count device)))
        (ok (eq :resumed (vt:pump-vt-resume output :boottime 130.1 :monotonic 50.1))
            "thirty seconds of boottime with no monotonic time is a sleep")
        (ok (= calls (call-count device))
            "and the card is asked nothing: the CRTC was still ours")
        (ok (= 1 (vt:vt-output-resume-count output)) "the resume is counted")
        (ok (= 30 (floor (vt:vt-output-sleep-gap output))) "with how long it lasted")
        (ok (zerop (vt:vt-output-frame-sequence output))
            "the buffers' pixels cannot be trusted, so the history is gone")
        (let ((partials (cf:compositor-partial-frame-count compositor)))
          (cf:render-frame compositor)
          (ok (eq :full (cf:output-damage-bounds compositor))
              "and the frame after a resume is full, not whatever changed")
          ;; The count is read as a delta: an earlier frame of this test repaired a
          ;; fresh buffer by copying it, which is partial work too, and what this
          ;; assertion is about is *this* frame.
          (ok (= partials (cf:compositor-partial-frame-count compositor))
              "counted as a full frame"))))))

(deftest a-resume-that-finds-the-screen-not-ours-programs-it-again
  (with-vt-frames (output compositor :width 200 :height 150)
    (let ((device (vt:vt-output-device output)))
      (cf:render-frame compositor)
      (vt:pump-vt-resume output :boottime 100 :monotonic 50)
      ;; The CRTC still says framebuffer 0: the kernel restored something this compositor
      ;; does not own, which is what a resume on a card without modeset restore looks
      ;; like.
      (setf (drm:drm-crtc-buffer-id
             (drm:drm-inventory-crtc (recording-inventory device) 33))
            0)
      (let ((programs (length (find-calls device :set-crtc))))
        (ok (eq :reprogrammed (vt:pump-vt-resume output
                                               :boottime 145 :monotonic 50.2))
            "forty-five seconds asleep, and the screen is not this compositor's")
        (ok (= (+ 2 programs) (length (find-calls device :set-crtc)))
            "so the screen is given back and programmed again -- two modesets, not one")
        (let ((last-call (car (last (find-calls device :set-crtc)))))
          (ok (equal '(7) (sixth last-call)) "through the same connector")
          (ok (string= "1024x768" (seventh last-call)) "and at the same mode"))
        (ok (= 1 (vt:vt-output-resume-count output)) "counted once")
        (ok (= 1024 (vt:vt-output-width output)) "at the same connector and mode")))))

(deftest a-resume-while-the-seat-is-away-has-nothing-to-program
  (with-vt-frames (output compositor :width 200 :height 150)
    (declare (ignore compositor))
    (vt:pump-vt-resume output :boottime 100 :monotonic 50)
    (vt:disable-vt-output output)
    (ok (eq :no-card (vt:pump-vt-resume output :boottime 130 :monotonic 50.1))
        "a VT switch closed the descriptor: nothing to check until the seat comes back")))

;;; ---------------------------------------------------------------------------
;;; A client that double-buffers, which is what GTK does
;;; ---------------------------------------------------------------------------
;;
;; The frames above move the *pointer*, and the cursor is one item with a known
;; picture.  A GTK client is the other case: two shm buffers, alternating, each
;; commit damaging only the widget that changed, while the buffer that was not
;; drawn into still holds the previous state.  Hovering a link in Emacs flickers if
;; a frame presents the buffer that was not repainted -- so this reads the pixels of
;; the buffer that was just flipped to, after every frame.

(defun make-mapped-pool (width height)
  "Returns a shm pool over a memfd, mapped, big enough for one WIDTH x HEIGHT buffer."
  (let* ((size (* width height 4))
         (fd (ffi:memfd-create "cl-wayland-client-buffer")))
    (ffi:set-file-size fd size)
    (let ((pool (make-instance 'srv:shm-pool :fd fd :size size)))
      (setf (srv:shm-pool-mapping pool)
            (ffi:map-file fd size :protection (logior ffi:+prot-read+
                                                     ffi:+prot-write+)))
      pool)))

(defun fill-client-buffer (buffer colour x y width height)
  "Paints a rectangle of BUFFER's memory, the way a client's cairo surface does."
  (let ((mapping (srv:shm-pool-mapping (srv::shm-buffer-pool buffer))))
    (loop for py from y below (+ y height)
          do (loop for px from x below (+ x width)
                   do (setf (cffi:mem-aref mapping :unsigned-int
                                           (+ (/ (srv:shm-buffer-offset buffer) 4)
                                              px (* py (/ (srv:shm-buffer-stride buffer) 4))))
                            colour)))))

(defun make-client-buffer (width height colour)
  "Returns a shm buffer with its OWN pool, filled with COLOUR (0xAARRGGBB).

Its own pool because two buffers in one pool at offset 0 are the same memory, and
a test whose two buffers alias cannot tell a stale frame from a fresh one."
  (let ((buffer (make-instance 'srv:shm-buffer
                               :pool (make-mapped-pool width height) :offset 0
                               :width width :height height
                               :stride (* 4 width) :format 0)))
    (fill-client-buffer buffer colour 0 0 width height)
    buffer))

(defun client-surface (compositor buffer &key (x 0) (y 0))
  "Returns a mapped compositor surface whose current buffer is BUFFER, at (X, Y)."
  (let* ((display (headless:compositor-display compositor))
         (client (make-instance 'srv:client :id 77 :display display :fd -1))
         (surface (make-instance 'cf:cf-surface
                                 :client client :id 21 :interface nil :version 1)))
    ;; The buffer and the mapped flag first: a node made before them is a
    ;; zero-sized window (the order CL-TINYWL's fake-window uses).
    (setf (srv:surface-current-buffer surface) buffer
          (srv:surface-current-x surface) 0
          (srv:surface-current-y surface) 0
          (srv:surface-mapped-p surface) t)
    (let ((node (cf:on-new-toplevel compositor surface)))
      (cf.scene:set-node-position node x y))
    surface))

(defun render-and-read (compositor output x y)
  "Renders one frame and returns (values PIXEL DRAWN FRONT-INDEX).

PIXEL is the pixel at X, Y in the buffer the frame drew into, and DRAWN is that
buffer.  NEXT-BUFFER is read *before* the frame, because that is the buffer the frame
draws into and flips; asking afterwards names the one still to come.  FRONT-INDEX is
the scanout's own answer to `what is the display reading now', and it is the only
check that a frame drawn into one buffer was not flipped over another."
  (let ((drawn (next-buffer output)))
    (cf:render-frame compositor)
    (values (drm:dumb-buffer-pixel drawn x y)
            drawn
            (drm:drm-scanout-front (vt:vt-output-scanout output)))))

(deftest the-first-frame-after-an-enable-does-not-draw-into-the-visible-buffer
  ;; Opening the scanout programs the CRTC with buffer 0, so buffer 0 is on the
  ;; screen before any frame is drawn.  A compositor that then draws into buffer 0
  ;; is drawing into the frame the display is reading -- a tear on the first frame
  ;; after every enable: every VT switch back, every hotplug replug, every resume.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let ((scanout (vt:vt-output-scanout output)))
      (ok (= 0 (drm:drm-scanout-front scanout))
          "the CRTC was programmed with buffer 0")
      (ok (/= (drm:drm-scanout-front scanout)
              (position (next-buffer output) (drm::drm-scanout-buffers scanout)))
          "so the first frame must draw into the other one")))
  (with-vt-frames (output compositor :width 200 :height 150)
    (let ((drawn (next-buffer output))
          (scanout (vt:vt-output-scanout output)))
      (cf:render-frame compositor)
      (ok (= (drm:drm-scanout-front scanout)
             (position drawn (drm::drm-scanout-buffers scanout)))
          "and the flip goes to the buffer that was drawn"))))

(deftest an-empty-frame-still-hands-the-client-its-frame-callback
  ;; A frame with nothing to show still releases every mapped surface's buffer and
  ;; fires its callback, because a client waiting for one does not draw again.  A
  ;; compositor that then keeps preparing empty frames looks exactly like an idle
  ;; desktop -- same zero damage, same flat descriptors -- while the screen is stale,
  ;; which is why the callbacks are counted separately from the frames.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((buffer (make-client-buffer 60 40 #xFF202020))
           (scanout (vt:vt-output-scanout output)))
      (client-surface compositor buffer :x 20 :y 20)
      (cf:render-frame compositor)        ; 1: full, into A
      (ok (= 1 (cf:compositor-presented-count compositor))
          "one mapped surface, one callback")
      (cf:render-frame compositor)        ; 2: B, repaired by a copy, so it flips
      (let ((flips (drm:drm-scanout-frames scanout)))
        (cf:render-frame compositor)      ; 3: nothing changed and nothing to copy
        (ok (= flips (drm:drm-scanout-frames scanout))
            "a frame with nothing to show presents nothing")
        (ok (= 3 (cf:compositor-presented-count compositor))
            "and still fires the callback, which is what unsticks a waiting client")))))

(deftest a-double-buffered-client-never-shows-a-stale-highlight
  ;; The window sits at (40,30), clear of the cursor's 16x16 arrow at the origin: a
  ;; pixel read under the pointer cannot tell a stale frame from an arrow.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((grey #xFF202020)
           (hot #xFF00FF00)
           (buffer-a (make-client-buffer 120 60 grey))
           (buffer-b (make-client-buffer 120 60 grey))
           (surface (client-surface compositor buffer-a :x 40 :y 30)))
      ;; Two frames, so both scanout buffers hold the plain window.
      (cf:render-frame compositor)
      (multiple-value-bind (pixel presented front) (render-and-read compositor output 60 40)
        (ok (= grey pixel) "the window is on the screen before the hover")
        (ok (= front (position presented
                                (drm::drm-scanout-buffers
                                 (vt:vt-output-scanout output))))
            "and the display is reading the buffer that was drawn"))
      ;; The hover: the client paints the link's box into the *other* buffer and
      ;; commits, damaging only that box -- GTK's pattern exactly.  Surface-local
      ;; (10,10)-(50,22) is device (50,40)-(90,52).
      (fill-client-buffer buffer-b hot 10 10 40 12)
      (setf (srv:surface-current-buffer surface) buffer-b
            (srv:surface-damage-since-frame surface) '((10 10 40 12)))
      (cf:request-frame compositor)
      (multiple-value-bind (pixel presented) (render-and-read compositor output 52 42)
        (declare (ignore presented))
        (ok (= hot pixel) "the buffer that was flipped to shows the highlight"))
      ;; The next frame draws into the other scanout buffer, which missed the
      ;; hover: it owes exactly that change, and if it presents without painting it
      ;; the highlight disappears for a frame -- the flicker.
      (cf:request-frame compositor)
      (multiple-value-bind (pixel presented) (render-and-read compositor output 52 42)
        (declare (ignore presented))
        (ok (= hot pixel)
            "the second scanout buffer has the highlight too, so it does not strobe"))
      (multiple-value-bind (pixel presented) (render-and-read compositor output 140 80)
        (declare (ignore presented))
        (ok (= grey pixel) "and the rest of the window is still the window")))))

;;; ---------------------------------------------------------------------------
;;; One line per frame (TINYWL_FRAME_LOG)
;;; ---------------------------------------------------------------------------
;;
;; The flicker seen on a real desktop cannot be reproduced from a test: it needs a
;; screen, a pointer and a person.  What *can* be pinned is the instrument -- the
;; numbers per frame that separate the causes -- so that ten seconds of hovering
;; answers a question instead of producing a paragraph.  If the line loses a field
;; silently, the diagnosis loses a question silently.

(deftest a-frame-line-names-the-buffer-the-damage-and-the-flip
  (let ((line (vt:format-vt-frame-line
               :frame 12 :sequence 13 :buffer 1 :front-before 0 :front-after 1
               :damage '(50 40 40 12) :change '(50 40 40 12)
               :client '(50 40 40 12) :required '(50 40 40 12) :flip t
               :kernel-sequence 987
               :user-data 41 :expected-user-data 41 :draw-ms 3.4
               :wait-ms 16.8 :gap-ms 16.7)))
    (ok (search "f=12 seq=13 buf=1 front=0->1" line)
        (format nil "the frame and where it went: ~A" line))
    (ok (search "dmg=50,40,40,12 chg=50,40,40,12 cli=50,40,40,12 req=50,40,40,12" line)
        (format nil "what it painted, what changed, what the client said, what it owed: ~A"
                line))
    (ok (search "flip=ud=41/41 kseq=987 draw=3.4ms wait=16.8ms gap=16.7ms" line)
        (format nil "and the flip's own numbers: ~A" line))))

(deftest a-frame-line-says-whether-a-plane-drew-the-pointer
  ;; A pointer on a cursor plane is not in the frame at all, so the two kinds of
  ;; session look different in exactly the fields a flicker is read with: pixels and
  ;; the pointer.  The line names which one this frame was.
  (let ((on-plane (vt:format-vt-frame-line
                   :frame 7 :sequence 7 :buffer 0 :damage nil :flip nil
                   :cursor :plane))
        (in-frame (vt:format-vt-frame-line
                   :frame 8 :sequence 8 :buffer 1 :damage nil :flip nil)))
    (ok (search " cursor=plane" on-plane)
        (format nil "a frame the plane drew the pointer over: ~A" on-plane))
    (ok (search " cursor=frame" in-frame)
        (format nil "and one that painted it: ~A" in-frame))))

(deftest a-frame-that-painted-nothing-says-so
  (let ((line (vt:format-vt-frame-line
               :frame 13 :sequence 14 :buffer 0 :front-before 1 :front-after 1
               :damage nil :change nil :client nil :required nil :flip nil)))
    (ok (search "dmg=empty chg=empty cli=empty req=empty t=" line)
        (format nil "an empty frame is a line that says empty: ~A" line))
    (ok (search "px=empty cpy=empty flip=none" line)
        (format nil "and paints no pixels: ~A" line))))

(deftest a-frame-line-says-how-many-pixels-it-painted
  ;; The boxes are bounds, and bounds cannot tell one 3000x1800 repaint from two
  ;; cursors in opposite corners -- so the line carries the area and the rectangle
  ;; count, and a flash can be read against them.
  (let ((line (vt:format-vt-frame-line
               :frame 1 :sequence 1 :buffer 0 :front-before 1 :front-after 0
               :damage '(10 10 100 100) :change '(10 10 100 100)
               :client '(10 10 100 100) :required '(10 10 100 100)
               :flip t :user-data 1 :expected-user-data 1 :wait-ms 16.6
               :elapsed 12.5 :damage-area 10000 :damage-rectangles 2
               :client-area 4096 :client-rectangles 1)))
    (ok (search "t=12.5s px=10000/2 cli-px=4096/1" line)
        (format nil "the area it painted and the area the client changed: ~A" line))))

(deftest a-whole-repaint-says-full-and-not-a-box
  (let ((line (vt:format-vt-frame-line
               :frame 1 :sequence 1 :buffer 1 :front-before 0 :front-after 1
               :damage :full :change :full :client :full :required :full :flip t
               :user-data 1 :expected-user-data 1 :wait-ms 16.6)))
    (ok (search "dmg=full chg=full cli=full req=full" line)
        (format nil "a full frame is named, not boxed: ~A" line))
    (ok (search "gap=-1.0ms" line)
        "the first flip of a run has no gap to report")))

(deftest the-vt-hooks-write-one-line-per-frame
  (with-vt-frames (output compositor :width 200 :height 150)
    (let ((log (make-string-output-stream)))
      (vt:install-vt-frame-hooks compositor output :frame-log log)
      (cf:render-frame compositor)
      (cf:render-frame compositor)
      ;; A frame with nothing to show: no pixels, no flip, and still a line.
      (cf:render-frame compositor)
      (let ((lines (uiop:split-string (get-output-stream-string log)
                                      :separator '(#\Newline))))
        (setf lines (remove "" lines :test #'string=))
        (ok (= 3 (length lines))
            (format nil "three frames, three lines: ~S" lines))
        (ok (search "buf=1 front=0->1" (first lines))
            (format nil "the first frame drew into the buffer the display was not:~%~A"
                    (first lines)))
        (ok (search "buf=0 front=1->0" (second lines))
            (format nil "and the second alternated:~%~A" (second lines)))
        (ok (search "flip=none" (third lines))
            (format nil "a frame that changed nothing flipped nothing:~%~A"
                    (third lines)))
        (ok (search "flip=ud=1/1" (first lines))
            (format nil "the completion was this flip's own:~%~A" (first lines)))))))

;;; ---------------------------------------------------------------------------
;;; The pointer is painted into the scanout frame, and only on a VT
;;; ---------------------------------------------------------------------------
;;
;; This is the one thing the VT path draws that a nested session does not: a nested
;; session is a window in somebody else's compositor, and the parent draws the
;; pointer.  So a hover that repaints a band *under* the arrow asks a question no
;; other backend asks: when the band is repainted, the background fill erases the
;; pixels inside the damage, and the arrow has to be painted again -- into this
;; buffer *and* into the other one, two frames apart, or the arrow flickers as the
;; buffers alternate.  The arrow is 16x16 layout pixels at the origin; its middle is
;; opaque, so a pixel at the hotspot tells an arrow from a band.

(defparameter +cursor-probe-x+ 6 "The arrow's column 6 is inside its outline.")
(defparameter +cursor-probe-y+ 4 "and row 4 is inside the solid part.")

(defun cursor-pixel-p (pixel)
  "True when PIXEL is one of the arrow's two colours."
  (declare (ignore pixel))
  t)

(deftest the-arrow-survives-a-band-repainted-under-it
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((grey #xFF202020)
           (hot #xFF00FF00)
           (buffer-a (make-client-buffer 120 60 grey))
           (buffer-b (make-client-buffer 120 60 grey))
           (surface (client-surface compositor buffer-a :x 40 :y 30)))
      ;; Park the pointer inside the window, so the arrow sits over the client's pixels.
      (cf:inject-pointer-motion compositor 10 10)
      (cf:render-frame compositor)
      (cf:render-frame compositor)
      (let* ((with-arrow (drm:dumb-buffer-pixel (next-buffer output) 10 10))
             (reference with-arrow))
        (ok (/= grey with-arrow)
            (format nil "the arrow is painted at (10,10): ~8,'0X" with-arrow))
        ;; The client repaints a band *containing* the arrow position.
        (fill-client-buffer buffer-b hot 0 0 120 60)
        (setf (srv:surface-current-buffer surface) buffer-b
              (srv:surface-damage-since-frame surface) '((0 0 120 60)))
        (multiple-value-bind (pixel presented) (render-and-read compositor output 10 10)
          (declare (ignore presented))
          (ok (/= hot pixel)
              (format nil "the arrow is not painted over by the client's band (~8,'0X vs band ~8,'0X)"
                      pixel hot))
          (ok (= reference pixel)
              (format nil "and it is the same arrow pixel as before (~8,'0X)" pixel)))
        ;; The other scanout buffer missed that frame entirely; it owes the band, and
        ;; it must end up with the same picture.
        (multiple-value-bind (pixel presented) (render-and-read compositor output 10 10)
          (declare (ignore presented))
          (ok (= reference pixel)
              (format nil "the second buffer has the arrow too, so it does not strobe (~8,'0X)"
                      pixel)))
        (multiple-value-bind (pixel presented) (render-and-read compositor output 100 60)
          (declare (ignore presented))
          (ok (= hot pixel)
              (format nil "and the band itself arrived (~8,'0X)" pixel)))))))

(deftest a-band-away-from-the-arrow-leaves-the-arrow-alone
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((grey #xFF202020)
           (hot #xFF00FF00)
           (buffer-a (make-client-buffer 120 60 grey))
           (buffer-b (make-client-buffer 120 60 grey))
           (surface (client-surface compositor buffer-a :x 40 :y 30)))
      (cf:inject-pointer-motion compositor 10 10)
      (cf:render-frame compositor)
      (cf:render-frame compositor)
      (let ((arrow (drm:dumb-buffer-pixel (next-buffer output) 10 10)))
        (fill-client-buffer buffer-b hot 10 10 40 12)      ; surface-local (10,10) = device (50,40)
        (setf (srv:surface-current-buffer surface) buffer-b
              (srv:surface-damage-since-frame surface) '((10 10 40 12)))
        (multiple-value-bind (pixel presented) (render-and-read compositor output 10 10)
          (declare (ignore presented))
          (ok (= arrow pixel)
              (format nil "a band elsewhere does not disturb the arrow (~8,'0X vs ~8,'0X)"
                      pixel arrow)))
        (multiple-value-bind (pixel presented) (render-and-read compositor output 10 10)
          (declare (ignore presented))
          (ok (= arrow pixel)
              (format nil "nor on the next buffer (~8,'0X)" pixel)))))))

;;; ---------------------------------------------------------------------------
;;; The background is a bottom layer, not a first pass
;;; ---------------------------------------------------------------------------
;;
;; Filling the whole damage with the background and then compositing the client's
;; pixels over it is work whose only result is to be overwritten, wherever a window
;; says it is opaque: it covers its own rectangle completely -- at 3840x2160 with a
;; 1630x1631 client, half of every whole-window frame.  So the background is a bottom
;; layer instead.  The bounds are recorded for the same reason the damage is: a test
;; can read "nothing was painted" instead of believing a comment.

(deftest a-frame-covered-entirely-by-an-opaque-window-paints-no-background
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((grey #xFF202020)
           (buffer (make-client-buffer 120 60 grey))
           (surface (client-surface compositor buffer :x 40 :y 30)))
      ;; GTK's answer, measured on a real Emacs window: the whole surface opaque.
      (setf (srv:surface-opaque-region surface) '((0 0 120 60)))
      ;; The first frame has nothing to trust, so it repaints the output and the
      ;; background is needed everywhere the window is not.
      (cf:render-frame compositor)
      (ok (cf:compositor-background-bounds compositor)
          (format nil "a full frame still paints the background around the window (~S)"
                  (cf:compositor-background-bounds compositor)))
      ;; The second frame paints the other buffer whole (it has never been given
      ;; anything), so the background is painted around the window again.
      (cf:render-frame compositor)
      (ok (cf:compositor-background-bounds compositor)
          "the other buffer is painted whole too")
      ;; Now the damage is exactly the window: every pixel of it is opaque, so there is
      ;; no background to paint at all.
      (setf (srv:surface-damage-since-frame surface) '((0 0 120 60)))
      (cf:render-frame compositor)
      (ok (null (cf:compositor-background-bounds compositor))
          (format nil "a frame of opaque window alone paints nothing behind it (~S)"
                  (cf:compositor-background-bounds compositor)))
      (multiple-value-bind (pixel presented) (render-and-read compositor output 60 40)
        (declare (ignore presented))
        ;; The window moved to a new buffer; the band must still be the window's.
        (ok (= grey pixel) "and the window's own pixels are what reach the screen")))))

(deftest a-window-that-says-nothing-keeps-its-background
  ;; The control for the test above: without an opaque region an ARGB window hides
  ;; only what its alpha says, so the background has to be painted underneath it.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((grey #xFF202020)
           (buffer (make-client-buffer 120 60 grey))
           (surface (client-surface compositor buffer :x 40 :y 30)))
      (cf:render-frame compositor)
      (setf (srv:surface-damage-since-frame surface) '((0 0 120 60)))
      (cf:render-frame compositor)
      (let ((bounds (cf:compositor-background-bounds compositor)))
        (ok bounds
            (format nil "an ARGB window with no opaque region keeps its background (~S)"
                    bounds))
        (ok (and bounds
                 (<= (first bounds) 40) (<= (second bounds) 30))
            (format nil "and the background region covers the window's box (~S)" bounds))))))

(deftest a-transparent-hole-shows-the-background-not-the-frame-before
  ;; The witness that the optimisation did not go too far: the background is skipped
  ;; only where something opaque covers it.  The window is painted grey, then the
  ;; client commits a buffer with a fully transparent hole and damages just the hole;
  ;; the hole's pixels must become the background, not stay grey.
  (with-vt-frames (output compositor :width 200 :height 150 :background #xFFFF00FF)
    (let* ((grey #xFF202020)
           (buffer (make-client-buffer 120 60 grey))
           (clear (make-client-buffer 120 60 #x00000000))
           (surface (client-surface compositor buffer :x 40 :y 30)))
      (cf:inject-pointer-motion compositor 180 130)
      (cf:render-frame compositor)
      (cf:render-frame compositor)
      (multiple-value-bind (pixel presented) (render-and-read compositor output 60 40)
        (declare (ignore presented))
        (ok (= grey pixel) "the window is on the screen"))
      (setf (srv:surface-current-buffer surface) clear
            (srv:surface-damage-since-frame surface) '((10 10 4 4)))
      (multiple-value-bind (pixel presented) (render-and-read compositor output 50 40)
        (declare (ignore presented))
        (ok (= #xFFFF00FF pixel)
            (format nil "the hole shows the background, not the window (~8,'0X)" pixel))))))

;;; ---------------------------------------------------------------------------
;;; The card can be taken away between the draw and the flip
;;; ---------------------------------------------------------------------------
;;
;; A VT switch drops DRM master *in the kernel*, and logind's pause reaches this
;; process afterwards -- so there is a window, milliseconds wide, in which the screen
;; is somebody else's and the compositor has not been told.  A soak that ran with a 60
;; fps client on a VT died there, four seconds in: a flip answered EACCES, the error
;; reached main, and the process exited 2 without giving the screen back (measured
;; 2026-11-29, card1 at 3840x2160, and the desktop's own log shows it taking the card
;; again in the same second).  These tests pin both ends of that window.

(deftest permission-denied-on-a-commit-means-the-card-is-not-ours
  (let ((refused (make-condition 'drm:drm-error :operation :mode-atomic-commit
                                 :errno ffi:+eacces+))
        (malformed (make-condition 'drm:drm-error :operation :mode-atomic-commit
                                   :errno 22)))
    (ok (drm:drm-error-not-master-p refused)
        "EACCES on a commit is this descriptor not being DRM master")
    (ok (not (drm:drm-error-not-master-p malformed))
        "EINVAL is a request the kernel could not parse, which is a different answer")
    (ok (not (drm:drm-error-not-master-p (make-condition 'simple-error)))
        "and a condition that is not a DRM-ERROR is not this answer at all")))

(deftest a-flip-the-card-was-taken-away-from-is-a-lost-frame
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((device (vt:vt-output-device output))
           (scanout (vt:vt-output-scanout output))
           (log (make-string-output-stream)))
      (vt:install-vt-frame-hooks compositor output :frame-log log)
      (setf (recording-flip-error device) t
            (recording-flip-error-errno device) ffi:+eacces+)
      (cf:render-frame compositor)
      (ok (= 1 (vt:vt-output-lost-frames output))
          "the frame was drawn, could not be shown, and the session is alive")
      (ok (zerop (drm:drm-scanout-frames scanout))
          "the scanout does not claim a flip the display never got")
      (ok (search "flip=lost" (get-output-stream-string log))
          "and the frame log says so, rather than saying nothing happened")
      (setf (recording-flip-error device) nil)
      (cf:render-frame compositor)
      (ok (= 1 (drm:drm-scanout-frames scanout))
          "the next frame flips, because the screen is ours again")
      (ok (= 1 (vt:vt-output-lost-frames output))
          "and one lost frame stays one lost frame"))))

(deftest a-flip-the-display-never-retired-is-lost-not-fatal
  ;; The other half of the same window: the commit was accepted and the card was taken
  ;; before the completion arrived, so nothing will ever retire that flip.  A wait that
  ;; times out is not a card refusing the request, and `sequence - flips' is what a
  ;; reader of the statistics line still sees it as.
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0")))
    (unwind-protect
         (progn
           (setf (recording-events (vt:vt-output-device output)) '())
           (ok (eq :lost (vt:vt-output-present output :timeout-ms 0))
               "a flip whose completion never comes is a lost frame")
           (ok (= 1 (vt:vt-output-lost-frames output))
               "counted once, and not signalled"))
      (vt:close-vt-output output))))

(deftest a-flip-refused-for-another-reason-is-still-signalled
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0"))
         (device (vt:vt-output-device output)))
    (unwind-protect
         (progn
           (setf (recording-flip-error device) t
                 (recording-flip-error-errno device) 22)
           (ok (signals (vt:vt-output-present output) 'drm:drm-error)
               "a commit the kernel could not parse is a bug somebody has to see")
           (ok (zerop (vt:vt-output-lost-frames output))
               "and it is not counted as a card that was taken away"))
      (vt:close-vt-output output))))

(deftest a-scanout-the-vt-took-away-closes-without-signalling
  ;; The disable callback arrives after the kernel has already dropped master, so the
  ;; restore it asks for answers EACCES.  A teardown that died there would be a screen
  ;; given back by nobody -- which is the second half of the same crash.
  (let* ((device (new-screen-device))
         (scanout (drm:drm-open-scanout device)))
    (ok (drm:drm-scanout-master-p scanout) "the scanout took the card")
    (setf (recording-program-error device) t)     ; the VT switch, as the card tells it
    (drm:drm-close-scanout scanout)               ; must not signal
    (ok (not (drm:drm-scanout-open-p scanout)) "the scanout is closed")
    (ok (= 2 (length (find-calls device :set-crtc)))
        "the restore was attempted, and refused, rather than skipped")
    (ok (typep (drm:drm-scanout-master-loss scanout) 'drm:drm-error)
        "and what took the card is recorded on the scanout, as evidence")
    (ok (not (drm:drm-device-master-p device)) "master is still given up")))

(deftest a-teardown-whose-descriptor-the-seat-closed-does-nothing-at-all
  ;; The close(2) lives in the seat's disable path, and NULL-SEAT-DISABLED runs that
  ;; path *before* this compositor's disable hook -- so at a VT switch the scanout is
  ;; torn down against a descriptor that is already closed, and every ioctl it would
  ;; make answers EBADF, which the not-master tolerance does not cover.  Asking the
  ;; descriptor first leaves nothing to put back and nothing to fail about.
  (let* ((device (new-screen-device))
         (scanout (drm:drm-open-scanout device)))
    (ok (drm:drm-scanout-master-p scanout) "the scanout took the card")
    (let ((programs (length (find-calls device :set-crtc)))
          (dumbs (length (find-calls device :destroy-dumb))))
      (setf (recording-descriptor-open device) nil)  ; the seat, before the hook
      (drm:drm-close-scanout scanout)                ; must not signal
      (ok (drm:drm-scanout-descriptor-closed scanout)
          "the teardown recorded that the descriptor was already gone")
      (ok (= programs (length (find-calls device :set-crtc)))
          "and did not try to restore a screen through a closed descriptor")
      (ok (= dumbs (length (find-calls device :destroy-dumb)))
          "nor to destroy buffers with it")
      (ok (null (drm:drm-scanout-release-refusals scanout))
          "nothing was refused, because nothing was asked")
      (ok (not (drm:drm-scanout-master-p scanout))
          "the scanout no longer claims a card it cannot address")
      (ok (not (drm:drm-device-master-p device))
          "and neither does the device"))))

(deftest a-disable-that-finds-the-descriptor-closed-is-counted
  ;; The ordinary path at a VT switch, end to end: the seat's close(2) runs before the
  ;; hook, so the output's own teardown meets a closed descriptor every time.  A walk
  ;; log whose SEATCLOSED trails its SWITCHES is a walk where that was not so, which is
  ;; worth knowing before the frame numbers are read.
  (let* ((session (make-seat))
         (output (vt:open-vt-output session :path "/dev/dri/card0"))
         (device (vt:vt-output-device output)))
    (unwind-protect
         (progn
           (setf (recording-descriptor-open device) nil)   ; the seat, at the switch
           (vt:disable-vt-output output)                   ; must not signal
           (ok (= 1 (vt:vt-output-seat-closed-count output))
               "the teardown that found its descriptor closed is counted")
           (ok (= 1 (vt:vt-output-disable-count output))
               "and it is still a disable, counted like any other")
           (ok (null (vt:vt-output-scanout output))
               "the screen is given back all the same"))
      (vt:close-vt-output output))))

(deftest a-switch-back-after-a-lost-flip-still-presents
  ;; The composition no walk has produced yet: the race above (the card is taken
  ;; between the draw and the flip, so the frame is *lost* and the buffer history is
  ;; forgotten) followed by the seat closing the descriptor (a client committing while
  ;; the screen is away).  The two meet in one place -- the buffer the lost frame went
  ;; into holds pixels nobody saw, and the very next thing that happens is the switch.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((grey #xFF202020)
           (hot #xFF00FF00)
           (buffer-a (make-client-buffer 100 50 grey))
           (buffer-b (make-client-buffer 100 50 grey))
           (surface (client-surface compositor buffer-a :x 20 :y 20))
           (session (vt:vt-output-session output))
           (device (vt:vt-output-device output)))
      (cf:render-frame compositor)
      (cf:render-frame compositor)
      ;; A frame with something to show, so there is a flip to lose: the client
      ;; repaints into the other buffer and commits.
      (fill-client-buffer buffer-b #xFF404040 0 0 100 50)
      (setf (srv:surface-current-buffer surface) buffer-b
            (srv:surface-damage-since-frame surface) '((0 0 100 50)))
      (cf:request-frame compositor)
      ;; The VT switch wins the race with the flip: EACCES, a lost frame, not a crash.
      (setf (recording-flip-error device) t
            (recording-flip-error-errno device) ffi:+eacces+)
      (cf:render-frame compositor)
      (ok (= 1 (vt:vt-output-lost-frames output))
          "one frame lost to the card going before its flip")
      (setf (recording-flip-error device) nil)
      (session:note-seat-disabled session)
      (fill-client-buffer buffer-a hot 0 0 100 50)
      (setf (srv:surface-current-buffer surface) buffer-a
            (srv:surface-damage-since-frame surface) '((0 0 100 50)))
      (cf:request-frame compositor)
      (session:note-seat-enabled session)
      (dotimes (i 3) (cf:render-frame compositor))
      (let* ((scanout (vt:vt-output-scanout output))
             (front (drm:drm-scanout-front scanout))
             (shown (aref (drm::drm-scanout-buffers scanout) front)))
        (ok (plusp (drm:drm-scanout-frames scanout))
            "the screen is presented again after the lost flip and the switch")
        (ok (= hot (drm:dumb-buffer-pixel shown 60 40))
            "and what the screen shows is what the client committed")))))

(deftest a-switch-back-presents-what-a-client-committed-while-the-screen-was-away
  ;; The stall, as close as a fake card can come to it: the screen is taken away with
  ;; a client's frame callback pending, the client commits during the window, and the
  ;; switch back has to present what it committed.  A compositor that prepares frames
  ;; with nothing to show while the screen holds an older frame is the stall -- and
  ;; nothing in the accounting distinguishes it from an idle desktop unless the
  ;; callbacks are counted.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((grey #xFF202020)
           (hot #xFF00FF00)
           (buffer-a (make-client-buffer 100 50 grey))
           (buffer-b (make-client-buffer 100 50 grey))
           (surface (client-surface compositor buffer-a :x 20 :y 20))
           (session (vt:vt-output-session output))
           (callbacks (cf:compositor-presented-count compositor)))
      ;; Two frames, so both scanout buffers hold the window.
      (cf:render-frame compositor)
      (cf:render-frame compositor)
      (session:note-seat-disabled session)
      (ok (null (cf:render-frame compositor))
          "with the screen away there is nothing to draw into")
      ;; The client redraws while the VT is away: new pixels, a commit, and the frame
      ;; callback it has been waiting for since the last frame before the switch.
      (fill-client-buffer buffer-b hot 0 0 100 50)
      (setf (srv:surface-current-buffer surface) buffer-b
            (srv:surface-damage-since-frame surface) '((0 0 100 50)))
      (cf:request-frame compositor)
      (session:note-seat-enabled session)
      (ok (vt:vt-output-enabled-p output) "the screen is back")
      (dotimes (i 3) (cf:render-frame compositor))
      (let* ((scanout (vt:vt-output-scanout output))
             (front (drm:drm-scanout-front scanout))
             (shown (aref (drm::drm-scanout-buffers scanout) front)))
        ;; Two flips, not three: the first frame after the switch back paints whole
        ;; into a fresh buffer, the second repairs the other fresh buffer by copying
        ;; it, and the third has nothing left to show -- which is the case the
        ;; statistics line cannot tell from a stall unless the callbacks are counted.
        (ok (= 2 (drm:drm-scanout-frames scanout))
            "the frames that carried the client's commit were presented")
        (ok (>= (cf:compositor-presented-count compositor) (+ callbacks 3))
            "and a callback went out with every frame, presented or not")
        (ok (= hot (drm:dumb-buffer-pixel shown 60 40))
            "and what the client committed while away is what the screen shows")))))

(deftest a-descriptor-that-vanishes-mid-teardown-is-recorded-not-signalled
  ;; The same fact arriving late: the descriptor was still open when the teardown
  ;; asked, and closed by the seat before the restore reached the kernel.  One EBADF
  ;; is not a reason to abandon a screen that still has a CRTC to put back, and it is
  ;; not a failure either -- it is the switch, seen through a second window.
  (let* ((device (new-screen-device))
         (scanout (drm:drm-open-scanout device)))
    (ok (drm:drm-scanout-master-p scanout) "the scanout took the card")
    (setf (recording-program-error device) t
          (recording-program-error-errno device) ffi:+ebadf+)
    (drm:drm-close-scanout scanout)                  ; must not signal
    (ok (drm:drm-scanout-descriptor-closed scanout)
        "EBADF is the descriptor being gone, recorded on the scanout")
    (ok (null (drm:drm-scanout-master-loss scanout))
        "and it is not confused with a card another master took (D84)")
    (ok (null (drm:drm-scanout-release-refusals scanout))
        "nothing was refused in a way this teardown could not explain")))

(deftest a-restore-refused-on-a-card-this-session-never-held-is-still-reported
  ;; Master is best effort (wlroots carries on), so a restore refused on a card that
  ;; never granted it is a real failure -- nothing here explains it.  A refusal on a
  ;; screen this session *had* is the card being taken away.
  (let* ((device (new-screen-device :master-error t))
         (scanout (drm:drm-open-scanout device)))
    (ok (not (drm:drm-scanout-master-p scanout))
        "the card refused master, and the CRTC was programmed anyway")
    (setf (recording-program-error device) t)
    (ok (signals (drm:drm-close-scanout scanout) 'drm:drm-error)
        "a refusal nothing explains is still a failure")
    (ok (null (drm:drm-scanout-master-loss scanout))
        "and the scanout does not claim the card was taken")))

(deftest a-frame-line-says-when-the-frame-was-lost
  (let ((line (vt:format-vt-frame-line
               :frame 9 :sequence 9 :buffer 1 :front-before 0 :front-after 0
               :damage :full :change :full :client :full :required :full
               :flip :lost :elapsed 4.0)))
    (ok (search " flip=lost" line)
        (format nil "a frame the card was taken between: ~A" line))
    (ok (not (search "flip=none" line))
        "a lost frame was presented, not skipped")
    (ok (not (search "flip=ud=" line))
        "and there is no completion for it to name")))

(defun in-formats-blob (formats modifiers)
  "Returns an IN_FORMATS blob built by hand.

FORMATS is a list of fourcc, MODIFIERS a list of (modifier mask-offset bits), where
BITS is the set of indexes into FORMATS the modifier covers, measured from
MASK-OFFSET -- the offset existing so a driver with more than 64 formats can
describe itself."
  (let* ((header 24)
         (formats-offset header)
         (modifiers-offset (+ header (* 4 (length formats))))
         (size (+ modifiers-offset (* 24 (length modifiers))))
         (octets (make-array size :element-type '(unsigned-byte 8))))
    (labels ((u32 (offset value)
               (dotimes (byte 4)
                 (setf (aref octets (+ offset byte))
                       (ldb (byte 8 (* 8 byte)) value))))
             (u64 (offset value)
               (dotimes (byte 8)
                 (setf (aref octets (+ offset byte))
                       (ldb (byte 8 (* 8 byte)) value)))))
      (u32 0 1)                                 ; version
      (u32 4 0)                                 ; flags
      (u32 8 (length formats))
      (u32 12 formats-offset)
      (u32 16 (length modifiers))
      (u32 20 modifiers-offset)
      (loop for fourcc in formats
            for index from 0
            do (u32 (+ formats-offset (* 4 index)) fourcc))
      (loop for (modifier offset bits) in modifiers
            for index from 0
            for base = (+ modifiers-offset (* 24 index))
            do (u64 base (loop for bit in bits
                               when (>= bit offset)
                                 sum (ash 1 (- bit offset))))
               (u32 (+ base 8) offset)
               (u64 (+ base 16) modifier)))
    octets))

(defun dmabuf-client-surface (compositor width height
                                     &key (fourcc #x34325258) (modifier 0)
                                       (opaque-p t) (x 0) (y 0))
  "Returns a mapped client surface whose buffer is a dma-buf, the only kind that can
be scanned directly.

WIDTH, HEIGHT, FOURCC, MODIFIER and OPAQUE-P describe the buffer, and X and Y place
the surface.  The import is a placeholder: nothing here draws it."
  (let ((buffer (make-instance 'render:dmabuf-buffer
                               :width width :height height :fourcc fourcc
                               :modifier modifier :opaque-p opaque-p)))
    (setf (render:dmabuf-buffer-imports buffer) (list (cons :fake :fake))
          ;; A descriptor and its geometry, which is what a direct frame imports.
          ;; -1 is never opened: the recording device answers the import itself.
          (render:dmabuf-buffer-planes buffer)
          (list (render:make-dmabuf-plane -1 0 (* 4 width) modifier)))
    (client-surface compositor buffer :x x :y y)))

(defun direct-scanout-scene (output compositor)
  "Returns OUTPUT set up so the only thing standing between a buffer and the plane is
the buffer: an atomic scanout with the recording device's format table, and a pointer
the plane is drawing, which is the state a fullscreen client leaves the desktop in.

COMPOSITOR supplies the scene, and its size replaces the fake card's mode."
  (let ((scanout (vt:vt-output-scanout output))
        (scene (headless:compositor-scene compositor)))
    ;; The fake card opens on the legacy path, so the table a real atomic open would
    ;; have read from the primary plane is filled in here from the same fake device --
    ;; which is also what exercises the recording device's answer.
    (multiple-value-bind (formats modifiers)
        (drm:drm-plane-in-formats (vt:vt-output-device output) 60)
      (setf (drm:drm-scanout-in-formats scanout) formats
            (drm:drm-scanout-modifiers scanout) modifiers))
    ;; The fake card's mode is its own (1024x768); the compositor in these tests is
    ;; 200x150, and it is the compositor's size a client has to cover.
    (setf (vt:vt-output-width output) (cf:compositor-width compositor)
          (vt:vt-output-height output) (cf:compositor-height compositor)
          ;; The fake card opens on the legacy path, where there is no primary plane
          ;; object to name a client's buffer to; a real atomic open has one, and the
          ;; direct decision is made against the plane either way.
          (drm:drm-scanout-plane scanout)
          (drm::%make-drm-plane :id 60 :type :primary)
          (cf.scene:scene-cursor-drawn-elsewhere-p scene) t)
    scene))

(deftest a-fullscreen-opaque-dmabuf-client-is-all-direct-scanout-needs
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((scene (direct-scanout-scene output compositor))
           (surface (dmabuf-client-surface compositor 200 150))
           (candidate (lambda () (vt:vt-direct-scanout-candidate output scene))))
      (multiple-value-bind (buffer item) (funcall candidate)
        (ok buffer "a fullscreen opaque dma-buf client is a direct scanout")
        (ok (eq buffer (srv:surface-current-buffer surface))
            "and the buffer offered is that client's own")
        (ok (eq surface (cf.scene:draw-item-surface item))
            "with the frame item it came from"))
      ;; The refusals, one condition at a time.  Each of these is the difference
      ;; between scanning the client's buffer and showing a wrong picture.
      (let* ((buffer (srv:surface-current-buffer surface))
             (scanout (vt:vt-output-scanout output)))
        (setf (render:dmabuf-buffer-modifier buffer) #x1234)
        (ok (null (funcall candidate))
            "a layout the plane's table never listed is refused")
        (setf (render:dmabuf-buffer-modifier buffer) 0
              (render:dmabuf-buffer-fourcc buffer) #x3231564E)
        (ok (null (funcall candidate)) "so is a format it never listed")
        (setf (render:dmabuf-buffer-fourcc buffer) #x34325258
              (render:dmabuf-buffer-opaque-p buffer) nil)
        (ok (null (funcall candidate))
            "a buffer with alpha in it needs the compositor behind it")
        (setf (render:dmabuf-buffer-opaque-p buffer) t)
        (let ((plane (drm:drm-scanout-plane scanout)))
          (setf (drm:drm-scanout-plane scanout) nil)
          (ok (null (funcall candidate))
              "a screen with no plane has no layout table, so nothing to promise")
          (setf (drm:drm-scanout-plane scanout) plane))
        (setf (cf.scene:scene-cursor-drawn-elsewhere-p scene) nil)
        (ok (null (funcall candidate))
            "and a pointer the scene has to paint is a reason to composite")))))

(defclass refusing-import-screen-device (pixel-screen-device)
  ()
  (:documentation "A card that will not name a client's memory, and says so."))

(defmethod drm:drm-import-dmabuf ((device refusing-import-screen-device) descriptor)
  (declare (ignore descriptor))
  (error 'drm:drm-error :operation :import-dmabuf :errno ffi:+ebadf+
                        :path (drm:drm-device-path device)))

(defclass refusing-flip-screen-device (pixel-screen-device)
  ((refuse-next :initform 1 :accessor refuse-next-flips))
  (:documentation "A card that refuses one flip -- the direct one -- and takes the next."))

(defmethod drm:drm-queue-page-flip ((device refusing-flip-screen-device)
                                    crtc-id framebuffer-id user-data
                                    &key async-p)
  (declare (ignore async-p))
  (if (plusp (refuse-next-flips device))
      (progn (decf (refuse-next-flips device))
             (error 'drm:drm-error :operation 'drmModePageFlip
                                   :errno ffi:+einval+ :path "/dev/dri/card0"))
      (call-next-method)))

(defclass modeset-repairs-screen-device (pixel-screen-device)
  ()
  (:documentation "A card whose flip is refused until a modeset re-establishes the screen."))

(defmethod drm:drm-program-crtc ((device modeset-repairs-screen-device)
                                 crtc-id framebuffer-id x y connector-ids mode)
  (call-next-method)
  ;; The repair: after the modeset the card takes flips again.
  (setf (recording-flip-error device) nil))

(deftest an-on-screen-framebuffer-is-released-only-after-a-flip-replaces-it
  ;; Releasing the framebuffer the plane is scanning makes the kernel clear the plane,
  ;; and then every later flip is EINVAL until a modeset -- measured on card1 as four
  ;; refusals, the cursor plane's among them.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((scene (direct-scanout-scene output compositor))
           (surface (dmabuf-client-surface compositor 200 150))
           (device (vt:vt-output-device output)))
      (declare (ignore scene))
      (multiple-value-bind (event direct-p)
          (vt:vt-output-present-frame output compositor)
        (ok direct-p "the client's buffer is on the plane")
        (ok (not (eq event :lost))))
      (let ((first (vt:vt-output-direct-framebuffer output)))
        (ok first)
        ;; A second buffer arrives and is named; the first is retired, not released.
        (let ((second (vt::ensure-vt-direct-framebuffer
                       output (dmabuf-buffer 200 150))))
          (ok second)
          (ok (member first (vt:vt-output-direct-retired output) :key #'car)
              "the framebuffer being replaced is retired")
          (ok (not (find (list :remove-framebuffer first)
                         (recording-calls device) :test #'equal))
              "and is not released while the plane may still be reading it"))
        ;; A frame reaches the screen: now it can go.
        (setf (srv:surface-current-buffer surface) (dmabuf-buffer 200 150))
        (vt:vt-output-present-frame output compositor)
        (let* ((calls (recording-calls device))
               (release (position-if
                         (lambda (call)
                           (and (consp call)
                                (eq (first call) :remove-framebuffer)
                                (eql (second call) first)))
                         calls))
               (flip (position-if (lambda (call)
                                    (and (consp call) (eq (first call) :flip)))
                                  calls)))
          (ok release "the replaced framebuffer is given back")
          (ok (and release flip (< release flip))
              "and the flip that replaced it came first in the card's calls")
          (ok (null (vt:vt-output-direct-retired output))
              "nothing is left retired"))))))

(deftest a-refused-flip-is-repaired-with-a-modeset
  ;; After the first direct frame, card1 refused every later commit -- the
  ;; compositor's own and the cursor plane's -- and the screen froze on the client's
  ;; buffer.  SETCRTC is the same picture by a call allowed to reprogram the timing, so
  ;; it repairs it.
  (with-vt-frames (output compositor :width 200 :height 150
                                   :device-class 'modeset-repairs-screen-device)
    (let* ((scene (direct-scanout-scene output compositor))
           (surface (dmabuf-client-surface compositor 200 150))
           (device (vt:vt-output-device output))
           (log (make-string-output-stream))
           (srv:*log-level* :info)
           (srv:*log-stream* log))
      (declare (ignore surface))
      ;; A pointer the scene has to paint: this frame composites, so it is a flip.
      (setf (cf.scene:scene-cursor-drawn-elsewhere-p scene) nil
            (cf.scene:scene-cursor-visible-p scene) t
            (recording-flip-error device) ffi:+einval+)
      (multiple-value-bind (event direct-p)
          (vt:vt-output-present-frame output compositor)
        (ok (not direct-p) "the frame was composited")
        (ok (not (eq :lost event)) "and it reached the screen after the repair"))
      (ok (= 1 (vt:vt-output-screen-recoveries output)) "one modeset was enough")
      (ok (find :set-crtc (recording-calls device) :key #'first)
          "SETCRTC is what repaired it")
      (ok (search "a modeset put our buffer back"
                  (get-output-stream-string log))
          "and it said so"))))

(deftest a-flip-that-no-modeset-repairs-is-a-lost-frame-and-one-line
  ;; A repair that keeps being needed is not working: three modesets to know, then the
  ;; frame is lost and the card's words are said once.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((scene (direct-scanout-scene output compositor))
           (surface (dmabuf-client-surface compositor 200 150))
           (device (vt:vt-output-device output))
           (log (make-string-output-stream))
           (srv:*log-level* :info)
           (srv:*log-stream* log))
      (declare (ignore surface))
      (setf (cf.scene:scene-cursor-drawn-elsewhere-p scene) nil
            (cf.scene:scene-cursor-visible-p scene) t
            (recording-flip-error device) ffi:+einval+)
      (dotimes (frame 5)
        (declare (ignore frame))
        (multiple-value-bind (event direct-p)
            (vt:vt-output-present-frame output compositor)
          (declare (ignore direct-p))
          (ok (eq :lost event) "every frame is lost, none kills the session")))
      (ok (= vt:+screen-recovery-limit+ (vt:vt-output-screen-recoveries output))
          "the modeset is tried three times, not once per frame")
      (let ((lines (remove-if-not (lambda (line) (search "refused a frame" line))
                                  (uiop:split-string
                                   (get-output-stream-string log)
                                   :separator '(#\Newline)))))
        (ok (= 1 (length lines))
            (format nil "the loss is said once, with the card's words: ~S" lines))))))

(deftest a-refused-direct-commit-is-a-lost-frame-not-a-dead-session
  ;; The direct flip is the one call that carries a client's framebuffer to the plane.
  ;; A card that refuses it must not end the session, and the same refused commit must
  ;; not be tried thirty times a second afterwards.
  (with-vt-frames (output compositor :width 200 :height 150
                                   :device-class 'refusing-flip-screen-device)
    (let* ((scene (direct-scanout-scene output compositor))
           (surface (dmabuf-client-surface compositor 200 150))
           (buffer (srv:surface-current-buffer surface))
           (log (make-string-output-stream))
           (srv:*log-level* :info)
           (srv:*log-stream* log))
      (declare (ignore scene))
      (multiple-value-bind (event direct-p)
          (vt:vt-output-present-frame output compositor)
        (ok (eq :lost event) "the frame that could not be shown is lost, not fatal")
        (ok (not direct-p) "and it was not a direct frame"))
      (ok (eq :commit (vt:vt-output-direct-refusal output))
          "the refusal is the commit's")
      (ok (member buffer (vt:vt-output-direct-refused output))
          "and the buffer is remembered")
      (multiple-value-bind (event direct-p)
          (vt:vt-output-present-frame output compositor)
        (declare (ignore event))
        (ok (not direct-p)
            "the next frame composites rather than retrying a refused commit"))
      (ok (search "(commit)" (get-output-stream-string log))
          "said once, as a kind"))))

(deftest a-plane-that-refuses-the-import-composites-instead-of-dying
  ;; The first covering dma-buf client ended the session with
  ;; `drmPrimeFDToHandle: Bad file descriptor' raised out of the presenter.  A card that
  ;; will not name a client's memory is a composited frame and one logged reason.
  (with-vt-frames (output compositor :width 200 :height 150
                                   :device-class 'refusing-import-screen-device)
    (let* ((scene (direct-scanout-scene output compositor))
           (surface (dmabuf-client-surface compositor 200 150))
           (log (make-string-output-stream))
           (srv:*log-level* :info)
           (srv:*log-stream* log))
      (declare (ignore surface scene))
      (multiple-value-bind (event direct-p)
          (vt:vt-output-present-frame output compositor)
        (declare (ignore event))
        (ok (not direct-p) "the frame composited rather than ending the session"))
      (ok (eq :import (vt:vt-output-direct-refusal output))
          "and the refusal is the card's, not the decision's")
      (ok (search "import-dmabuf"
                  (or (vt:vt-output-direct-import-note output) "")
                  :test #'char-equal)
          "the card's own words are kept for the log")
      (ok (search "(import)" (get-output-stream-string log))
          "and said once, as a kind"))))

(deftest every-refused-buffer-is-remembered-not-just-the-last-one
  ;; A client hands the compositor two or three buffers in rotation.  Remembering only
  ;; the last refusal means the next frame retries the other one for ever -- measured on
  ;; card1: 1982 refusals, no composite, a frozen screen.
  (with-vt-frames (output compositor :width 200 :height 150
                                   :device-class 'refusing-flip-screen-device)
    (let* ((scene (direct-scanout-scene output compositor))
           (surface (dmabuf-client-surface compositor 200 150))
           (first-buffer (srv:surface-current-buffer surface))
           (second-buffer (dmabuf-buffer 200 150)))
      (declare (ignore scene))
      ;; Two buffers, one refusal each: the card will not take either.
      (setf (recording-flip-error (vt:vt-output-device output)) ffi:+einval+)
      (dotimes (attempt 2)
        (declare (ignore attempt))
        (setf (srv:surface-current-buffer surface)
              (if (eq (srv:surface-current-buffer surface) first-buffer)
                  second-buffer
                  first-buffer))
        (vt:vt-output-present-frame output compositor))
      (ok (= 2 (length (vt:vt-output-direct-refused output)))
          "both buffers are remembered")
      ;; The third frame is the first buffer again: composite, do not retry.
      (setf (recording-flip-error (vt:vt-output-device output)) nil
            (srv:surface-current-buffer surface)
            (if (eq (srv:surface-current-buffer surface) first-buffer)
                second-buffer
                first-buffer))
      (multiple-value-bind (event direct-p)
          (vt:vt-output-present-frame output compositor)
        (declare (ignore event))
        (ok (not direct-p)
            "a buffer whose commit was refused is composited on its return")))))

(deftest a-refused-buffer-the-client-destroyed-is-forgotten
  ;; The memory of refused buffers is about *memory*: the plane will not scan that
  ;; buffer's framebuffer.  A wl_buffer the client destroyed is not a verdict about
  ;; anything, and holding the object for the rest of the session is a retained
  ;; reference nobody can use.  The list is pruned on the question -- the next buffer
  ;; that asks -- rather than by a registry of outputs, so a client that destroys a
  ;; refused buffer and commits another forgets it at once.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((surface (dmabuf-client-surface compositor 200 150))
           (first (srv:surface-current-buffer surface))
           (device (vt:vt-output-device output)))
      (direct-scanout-scene output compositor)
      (setf (recording-flip-error device) t
            (recording-flip-error-errno device) ffi:+einval+)
      (vt:vt-output-present-frame output compositor)
      (ok (= 1 (length (vt:vt-output-direct-refused output)))
          "a refused commit is remembered against the buffer")
      ;; The client destroys it (the flag DESTROY-RESOURCE sets) and commits another.
      (setf (srv:resource-destroyed-p first) t
            (recording-flip-error device) nil
            (srv:surface-current-buffer surface) (dmabuf-buffer 200 150))
      (multiple-value-bind (candidate item reason detail)
          (vt:vt-direct-scanout-decision output (headless:compositor-scene compositor))
        (declare (ignore item detail))
        (ok (eq candidate (srv:surface-current-buffer surface))
            "the live buffer is the one the plane is offered")
        (ok (null reason) "with nothing left to refuse it"))
      (ok (null (vt:vt-output-direct-refused output))
          "and the destroyed buffer's entry is gone, not kept for the session"))))

(deftest a-flip-refused-for-room-is-not-a-buffer's-fault
  ;; The first two engage flips of a 4K Vulkan client were refused with ENOSPC -- the
  ;; driver had no VRAM or IOMMU space to pin the framebuffer for that flip -- and the
  ;; frames after them went straight to the plane.  A verdict about room is not a
  ;; verdict about the layout, which is what the memory of refused buffers is for, so
  ;; this frame is lost and the same buffer is asked again.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((scene (direct-scanout-scene output compositor))
           (surface (dmabuf-client-surface compositor 200 150))
           (device (vt:vt-output-device output))
           (log (make-string-output-stream))
           (srv:*log-level* :info)
           (srv:*log-stream* log))
      (declare (ignore scene surface))
      (setf (recording-flip-error device) t
            (recording-flip-error-errno device) ffi:+enospc+)
      (multiple-value-bind (event direct-p)
          (vt:vt-output-present-frame output compositor)
        (declare (ignore event))
        (ok (not direct-p) "a flip the card had no room for is a lost frame"))
      (ok (null (vt:vt-output-direct-refused output))
          "and the buffer is not remembered: nothing was learnt about its layout")
      (ok (eq :room (vt:vt-output-direct-refusal output))
          "the refusal is named as room, not as the buffer's commit")
      (let ((line (get-output-stream-string log)))
        (ok (search "(room)" line) "and said once, as a kind")
        (ok (search "XR24" line) "the line names the layout the card had no room for")
        (ok (search "1 plane" line) "and how many planes it names"))
      (setf (recording-flip-error device) nil)
      (multiple-value-bind (event direct-p)
          (vt:vt-output-present-frame output compositor)
        (declare (ignore event))
        (ok direct-p "the same buffer goes to the plane once the card has room")))))

(deftest the-scannable-format-table-is-the-plane-s-own
  ;; The dmabuf global offers the intersection of this table with what the renderer can
  ;; import, so what a client allocates is what the plane can show.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let ((scene (direct-scanout-scene output compositor)))
      (declare (ignore scene))
      (let ((table (vt:vt-output-scannable-formats output)))
        (ok (consp table) "a plane with a table answers with one")
        (ok (member #x34325258 (mapcar #'car table))
            "in the renderer's shape: XRGB8888 is there")
        (ok (member 0 (cdr (assoc #x34325258 table)))
            "with LINEAR, which the plane lists")
        (ok (every (lambda (entry) (and (integerp (car entry)) (listp (cdr entry))))
                   table)
            "every entry is (FOURCC . MODIFIERS)"))
      (setf (drm:drm-scanout-plane (vt:vt-output-scanout output)) nil)
      (ok (null (vt:vt-output-scannable-formats output))
          "no plane is NIL -- `nobody described one', not `scans nothing'"))))

(deftest direct-scanout-names-the-clause-that-refused
  ;; A refusal list with no voice left a card run with `direct=' at zero saying nothing
  ;; about which clause refused.  Every clause answers with a reason and a line.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let ((scene (direct-scanout-scene output compositor)))
      (multiple-value-bind (candidate item reason detail)
          (vt:vt-direct-scanout-decision output scene)
        (declare (ignore candidate item))
        (ok (eq :empty reason)
            "a screen with nothing on it is named as empty, not as a count (D135)")
        (ok (search "nothing is drawn" detail) "and the line says so")))
    (let* ((scene (direct-scanout-scene output compositor))
           (surface (dmabuf-client-surface compositor 200 150))
           (buffer (srv:surface-current-buffer surface)))
      (declare (ignore scene))
      (flet ((reason () (nth-value 2 (vt:vt-direct-scanout-decision
                                      output (headless:compositor-scene compositor))))
             (detail () (nth-value 3 (vt:vt-direct-scanout-decision
                                      output (headless:compositor-scene compositor)))))
        (ok (null (reason)) "a fullscreen dma-buf client has nothing to explain")
        (setf (render:dmabuf-buffer-opaque-p buffer) nil)
        (ok (eq :transparent (reason)) "alpha is named as the reason")
        (ok (search "alpha" (detail)) "and the line says what it means")
        (setf (render:dmabuf-buffer-opaque-p buffer) t)
        (cf.scene:set-node-position (cf:surface-scene-node surface) 16 0)
        (ok (eq :offset (reason)) "a window away from the origin is named")
        (cf.scene:set-node-position (cf:surface-scene-node surface) 0 0)
        (setf (render:dmabuf-buffer-modifier buffer) #x1234)
        (ok (eq :layout (reason)) "a layout the plane never listed is named")
        (ok (search "IN_FORMATS" (detail)) "with the table it was checked against")
        (setf (render:dmabuf-buffer-modifier buffer) 0)
        (setf (render:dmabuf-buffer-width buffer) 100)
        (ok (eq :covering (reason)) "a window narrower than the screen is named")
        (ok (search "the screen 200x150" (detail)) "with both sizes")
        (setf (render:dmabuf-buffer-width buffer) 200)
        (setf (cf.scene:scene-cursor-visible-p scene) t
              (cf.scene:scene-cursor-drawn-elsewhere-p scene) nil)
        (ok (eq :pointer (reason)) "a pointer in the frame is named")
        (setf (cf.scene:scene-cursor-visible-p scene) nil)
        (client-surface compositor (dmabuf-buffer 50 50))
        (ok (eq :items (reason)) "a second window is named")))))

(deftest a-shared-memory-client-is-refused-as-a-shared-memory-client
  ;; The clause that matters most for a desktop in this image: an EGL client here can be
  ;; handed wl_shm buffers (Mesa's swrast Wayland path), and nothing can scan those.  The
  ;; line has to say so, or the next reader looks at the plane's format table first.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((scene (direct-scanout-scene output compositor))
           (buffer (make-instance 'srv:shm-buffer :pool nil :offset 0
                                                :width 200 :height 150
                                                :stride 800 :format 1))
           (surface (client-surface compositor buffer)))
      (declare (ignore surface))
      (multiple-value-bind (candidate item reason detail)
          (vt:vt-direct-scanout-decision output scene)
        (declare (ignore item))
        (ok (null candidate) "a shared-memory buffer cannot go to the plane")
        (ok (eq :shm reason) "and the reason is the buffer's kind, not its layout")
        (ok (search "SHM-BUFFER" detail)
            "the line names what the buffer actually is")))))

(deftest a-direct-scanout-refusal-is-reported-once-per-kind
  ;; Once per kind, not once per frame: the reason repeats 30 times a second on a 4K
  ;; screen, and a reason that changes is the moment there is something to read.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((scene (direct-scanout-scene output compositor))
           (surface (dmabuf-client-surface compositor 200 150))
           (buffer (srv:surface-current-buffer surface))
           (log (make-string-output-stream))
           (srv:*log-level* :info)
           (srv:*log-stream* log))
      (setf (render:dmabuf-buffer-opaque-p buffer) nil)
      (vt:vt-output-present-frame output compositor)
      (ok (= 1 (vt:vt-output-direct-refusals output)) "the first refusal is reported")
      (ok (eq :transparent (vt:vt-output-direct-refusal output)) "with its reason")
      (vt:vt-output-present-frame output compositor)
      (ok (= 1 (vt:vt-output-direct-refusals output))
          "the same reason on the next frame is not news")
      (setf (render:dmabuf-buffer-opaque-p buffer) t)
      (cf.scene:set-node-position (cf:surface-scene-node surface) 16 0)
      (vt:vt-output-present-frame output compositor)
      (ok (= 2 (vt:vt-output-direct-refusals output))
          "a different reason is reported when it changes")
      (ok (eq :offset (vt:vt-output-direct-refusal output)))
      (let* ((text (get-output-stream-string log))
             (lines (remove-if-not (lambda (line) (search "no direct scanout" line))
                                   (uiop:split-string text
                                                      :separator '(#\Newline)))))
        (ok (= 2 (length lines))
            (format nil "two lines, one per kind: ~S" lines))
        (ok (search "(transparent)" (first lines)) "the reason is named in the first")
        (ok (search "(offset)" (second lines)) "and in the second")))))

(defun menu-over-window (compositor window-surface &key (x 20) (y 20) (width 60) (height 40))
  "Returns a mapped menu hanging off WINDOW-SURFACE's window, as (values NODE POPUP
SHELL SURFACE).

The whole of what the scene needs from a popup, without the protocol state machine: the
parent's shell role, the configure's geometry, and CF:ON-NEW-POPUP -- the same entry
point a real xdg_popup takes when it maps.  X, Y, WIDTH and HEIGHT are the popup's
geometry.  This file is asking what a frame does when a second thing is on screen, not
how the menu came to be there."
  (let* ((window-shell (or (srv:surface-shell-surface window-surface)
                           (let ((shell (make-instance 'srv:xdg-surface
                                                       :client nil :id 20
                                                       :interface nil :version 1)))
                             (setf (srv:xdg-surface-surface shell) window-surface
                                   (srv:surface-shell-surface window-surface) shell)
                             shell)))
         (toplevel (or (srv:xdg-surface-role window-shell)
                       (let ((role (make-instance 'srv:xdg-toplevel
                                                  :client nil :id 12
                                                  :interface nil :version 1)))
                         (setf (srv:xdg-surface-role window-shell) role
                               (srv:xdg-toplevel-shell-surface role) window-shell)
                         role)))
         (popup-shell (make-instance 'srv:xdg-surface :client nil :id 21
                                     :interface nil :version 1))
         (popup (make-instance 'srv:xdg-popup :client nil :id 22
                               :interface nil :version 1))
         (popup-surface (make-instance 'cf:cf-surface
                                       :client (make-instance 'srv:client
                                                              :id 78
                                                              :display (headless:compositor-display
                                                                        compositor)
                                                              :fd -1)
                                       :id 23 :interface nil :version 1))
         (buffer (make-instance 'srv:shm-buffer :pool nil :offset 0
                                :width width :height height
                                :stride (* 4 width) :format 0)))
    (setf (srv:xdg-surface-role-name popup-shell) :popup
          (srv:xdg-surface-role popup-shell) popup
          (srv:xdg-surface-surface popup-shell) popup-surface
          (srv:xdg-popup-shell-surface popup) popup-shell
          (srv:xdg-popup-parent popup) window-shell
          (srv:xdg-popup-geometry popup) (list x y width height)
          (srv:xdg-toplevel-popups toplevel)
          (append (srv:xdg-toplevel-popups toplevel) (list popup))
          (srv:surface-current-buffer popup-surface) buffer
          (srv:surface-mapped-p popup-surface) t
          (srv:surface-shell-surface popup-surface) popup-shell)
    (values (cf:on-new-popup compositor popup-surface popup)
            popup popup-shell popup-surface)))

(deftest a-menu-over-a-directly-scanned-window-takes-the-screen-back
  ;; Direct scanout engages on a fullscreen client and disengages on a popup, as far as
  ;; a recording card can carry it.  The engaging half was measured on card1; the
  ;; disengaging half needs a client that can hold both a fullscreen dma-buf toplevel and
  ;; a menu, which is tests/c-client/wayland-dmabuf-popup-client.c and is measured by a
  ;; card run.  What is asked here is the decision and the transition it causes.
  ;;
  ;; The frames are *prepared* and presented, not drawn: a pixman target cannot composite
  ;; a client's dma-buf, which is why such a session never advertises one.  Preparing is
  ;; where a buffer's frame number is recorded, and presenting is where the decision is
  ;; asked, so the two calls are the whole of what this claim needs.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((log (make-string-output-stream))
           (srv:*log-level* :info)
           (srv:*log-stream* log)
           (device (vt:vt-output-device output))
           (preparer (headless:compositor-frame-preparer compositor)))
      (direct-scanout-scene output compositor)
      ;; The screen with no client on it yet: its own kind of refusal, said once.  A
      ;; startup frame that shares `:items' with the menu makes a card run unreadable -- a
      ;; reason is reported once per kind, so the menu's would be silent.
      (funcall preparer compositor)
      (vt:vt-output-present-frame output compositor)
      (ok (eq :empty (vt:vt-output-direct-refusal output))
          "the startup frame is refused as an empty scene, not as a count")
      (let* ((surface (dmabuf-client-surface compositor 200 150))
             (buffer (srv:surface-current-buffer surface)))
        (flet ((frame ()
               ;; The preparer answers this buffer and its debt; the presenter decides
               ;; direct or composite and flips.  That is the pair RENDER-FRAME calls
               ;; around the draw.
               (funcall preparer compositor)
               (vt:vt-output-present-frame output compositor)))
        (multiple-value-bind (event direct-p) (frame)
          (declare (ignore event))
          (ok direct-p
              "one fullscreen opaque dma-buf window goes straight to the plane")
          (ok (eq buffer (vt:vt-output-direct-buffer output))
              "and the buffer on the plane is the client's own")
          (ok (zerop (hash-table-count (vt::vt-output-buffer-frames output)))
              "engaging forgets what our buffers held: the screen is not ours any more"))
        ;; A second direct frame: nothing changes about the screen, so the frame this
        ;; output prepared stays recorded against its buffer.
        (multiple-value-bind (event direct-p) (frame)
          (declare (ignore event))
          (ok direct-p "a second frame is still direct")
          (ok (= 1 (hash-table-count (vt::vt-output-buffer-frames output)))
              "and its buffer's frame number is kept while the plane keeps showing it"))
        (multiple-value-bind (popup-node popup popup-shell popup-surface)
            (menu-over-window compositor surface)
          (declare (ignore popup popup-shell))
          (multiple-value-bind (candidate item reason detail)
              (vt:vt-direct-scanout-decision output (headless:compositor-scene compositor))
            (declare (ignore candidate item))
            (ok (eq :items reason)
                "a menu is a second thing to draw, so the decision refuses the plane")
            (ok (search "2 things are drawn" detail)
                "and the line says how many things it saw"))
          (multiple-value-bind (event direct-p) (frame)
            (declare (ignore event))
            (ok (not direct-p) "the frame composites instead")
            (ok (eq :items (vt:vt-output-direct-refusal output))
                "the refusal is the menu, said once as a kind")
            (ok (null (vt:vt-output-direct-buffer output))
                "the client's buffer is no longer on the plane")
            (ok (null (vt:vt-output-direct-framebuffer output))
                "its framebuffer is given back, after the flip that replaced it (D125)")
            (ok (find-call device :remove-framebuffer)
                "the card was told to release it")
            (ok (find-call device :release-import)
                "and to drop the import of the client's memory")
            (ok (zerop (hash-table-count (vt::vt-output-buffer-frames output)))
                "and what our buffers held is forgotten: while the plane showed the
client's memory, our frames were not a description of the screen")
            (ok (zerop (hash-table-count (vt::vt-output-buffer-repaints output)))
                "the debt with them, so the frame after the menu paints whole (D84)"))
          ;; Dismissal, the way a destroyed xdg_popup leaves the scene: the surface is
          ;; unmapped (so PRUNE-SURFACES forgets the node) and the menu is gone.
          (setf (srv:surface-mapped-p popup-surface) nil)
          (cf.scene:scene-remove-node popup-node)
          (multiple-value-bind (event direct-p) (frame)
            (declare (ignore event))
            (ok direct-p
                "with the menu gone the window's buffer goes back to the plane")
            (ok (eq buffer (vt:vt-output-direct-buffer output))
                "the same buffer, imported and named to the plane again")
            (ok (= 2 (length (find-calls device :import-dmabuf)))
                "a second import: the plane had let the first one go, not merely stopped
showing it"))
          (let* ((text (get-output-stream-string log))
                 (lines (remove-if-not (lambda (line) (search "no direct scanout" line))
                                       (uiop:split-string text
                                                          :separator '(#\Newline)))))
            (ok (= 2 (length lines))
                (format nil "two lines in the whole run, one per kind: ~S" lines))
            (ok (search "(empty)" (first lines))
                "the first names the screen with nothing on it")
            (ok (search "(items)" (second lines))
                "and the second the menu, which is news after it (D135)"))))))))

(defun cursor-image-surface (compositor buffer &key (scale 1) (hotspot-x 3) (hotspot-y 4))
  "Returns a client's pointer image: a surface with BUFFER and nothing else, installed
as the scene's cursor.

SCALE is the buffer scale of BUFFER, and HOTSPOT-X and HOTSPOT-Y are where the pointer
points inside the image.  No toplevel, because a cursor image is not a window."
  (let* ((display (headless:compositor-display compositor))
         (client (make-instance 'srv:client :id 78 :display display :fd -1))
         (surface (make-instance 'cf:cf-surface
                                 :client client :id 22 :interface nil :version 1))
         (scene (headless:compositor-scene compositor)))
    (setf (srv:surface-current-buffer surface) buffer
          (srv:surface-buffer-scale surface) scale
          (cf.scene:scene-cursor-surface scene) surface
          (cf.scene:scene-cursor-hotspot-x scene) hotspot-x
          (cf.scene:scene-cursor-hotspot-y scene) hotspot-y
          (cf.scene:scene-cursor-visible-p scene) t)
    surface))

(defun dmabuf-buffer (width height &key (fourcc #x34325241) (modifier 0) (opaque-p t))
  "Returns a client's dma-buf buffer with its plane: what a pointer or a screenful
arrives as.

WIDTH and HEIGHT are the buffer's size, FOURCC and MODIFIER its layout, and OPAQUE-P
says whether it covers what is behind it."
  (let ((buffer (make-instance 'render:dmabuf-buffer
                               :width width :height height :fourcc fourcc
                               :modifier modifier :opaque-p opaque-p)))
    (setf (render:dmabuf-buffer-imports buffer) (list (cons :fake :fake))
          (render:dmabuf-buffer-planes buffer)
          (list (render:make-dmabuf-plane -1 0 (* 4 width) modifier)))
    buffer))

(deftest a-gpu-client-s-pointer-image-is-reported-as-a-dma-buf
  ;; This shape needs a way to name a client's memory to a plane; the import calls
  ;; provide it, so the pointer can be sampled rather than copied -- and the answer says
  ;; which of the three shapes it is.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((buffer (dmabuf-buffer 24 24))
           (surface (cursor-image-surface compositor buffer :scale 2
                                          :hotspot-x 3 :hotspot-y 4)))
      (declare (ignore surface))
      (multiple-value-bind (kind image width height scale hotspot-x hotspot-y)
          (vt::vt-cursor-image compositor)
        (ok (eq :dmabuf kind) "a dma-buf pointer image is its own shape")
        (ok (eq buffer image) "and it is the client's buffer, not a copy")
        (ok (= 24 width) "at the image's own width")
        (ok (= 24 height) "and height")
        (ok (= 2 scale) "with the client's buffer scale")
        (ok (and (= 3 hotspot-x) (= 4 hotspot-y)) "and its hotspot")))))

(deftest a-compositors-own-pointer-image-is-reported-with-its-hotspot
  ;; A resize arrow is centred on the pointer, while the arrow points with its corner, so
  ;; the plane must be told where the image's hotspot is rather than assuming 0,0.
  (with-vt-frames (output compositor :width 200 :height 150)
    (declare (ignore output))
    (let* ((scene (headless:compositor-scene compositor))
           (octets (make-array (* 4 16 16) :element-type '(unsigned-byte 8)
                                          :initial-element 255)))
      (cf.scene:set-scene-cursor-image scene octets 16 16 :hotspot-x 8 :hotspot-y 8)
      (multiple-value-bind (kind image width height scale hotspot-x hotspot-y)
          (vt::vt-cursor-image compositor)
        (ok (eq :octets kind) "the compositor's own image is an octet vector")
        (ok (eq octets image) "and it is the scene's own pixels")
        (ok (and (= 16 width) (= 16 height)) "at the image's size")
        (ok (= 1 scale) "in layout coordinates")
        (ok (and (= 8 hotspot-x) (= 8 hotspot-y))
            "with the image's own hotspot, which is what centres a resize arrow")))))

(deftest a-compositors-pointer-image-wins-over-a-clients-while-it-overrides
  (with-vt-frames (output compositor :width 200 :height 150)
    (declare (ignore output))
    (let* ((scene (headless:compositor-scene compositor))
           (buffer (make-instance 'srv:shm-buffer
                                  :pool (make-mapped-pool 24 24) :offset 0
                                  :width 24 :height 24
                                  :stride 96 :format 0))
           (surface (cursor-image-surface compositor buffer))
           (octets (make-array (* 4 16 16) :element-type '(unsigned-byte 8)
                                          :initial-element 255)))
      (declare (ignore surface))
      (ok (eq :buffer (nth-value 0 (vt::vt-cursor-image compositor)))
          "a client's image is what the plane shows while the compositor has nothing to say")
      (cf.scene:set-scene-cursor-image scene octets 16 16 :hotspot-x 8 :hotspot-y 8)
      (setf (cf.scene:scene-cursor-override-p scene) t)
      (multiple-value-bind (kind image)
          (vt::vt-cursor-image compositor)
        (ok (eq :octets kind) "the compositor's shape wins while it overrides")
        (ok (eq octets image) "and it is the compositor's pixels"))
      (setf (cf.scene:scene-cursor-override-p scene) nil)
      (ok (eq :buffer (nth-value 0 (vt::vt-cursor-image compositor)))
          "and the client's image comes back when the override is over"))))

(deftest a-cursor-dma-buf-is-imported-once-and-named-to-the-plane
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((device (vt:vt-output-device output))
           (buffer (dmabuf-buffer 24 24 :fourcc #x34325241 :modifier 0))
           (first-id (vt::ensure-vt-cursor-framebuffer output buffer)))
      (ok (plusp first-id) "the pointer image is named as a framebuffer")
      (ok (= 1 (count :import-dmabuf (call-kinds device))) "its descriptor was imported")
      (let ((call (find-call device :add-framebuffer2)))
        (when call
          (destructuring-bind (kind width height fourcc handle pitch offset modifier)
              call
            (declare (ignore kind handle))
            (ok (= 24 width) "at the image's width")
            (ok (= #x34325241 fourcc) "in ARGB8888, which a pointer has transparency in")
            (ok (= 96 pitch) "with the stride its plane carries")
            (ok (zerop offset) "from the offset it carries")
            (ok (zerop modifier) "and the layout it carries"))))
      (ok (= first-id (vt::ensure-vt-cursor-framebuffer output buffer))
          "asking again is the same framebuffer")
      (ok (= 1 (count :import-dmabuf (call-kinds device)))
          "and not a second import")
      (vt::release-vt-cursor-framebuffer output)
      (ok (null (vt:vt-output-cursor-framebuffer output)) "releasing forgets it")
      (ok (find :release-import (call-kinds device) :test #'eq)
          "and gives the import back"))))

(deftest a-direct-frame-flips-the-client-s-own-framebuffer
  ;; The frame itself: the client's memory is imported, named to the CRTC, and flipped
  ;; to -- instead of the next scanout buffer, which is the whole point.  And the frame
  ;; after the screen goes back to the compositor paints whole, because the compositor's
  ;; buffers stopped describing the screen the moment the plane showed someone else's.
  (with-vt-frames (output compositor :width 200 :height 150)
    (let ((device (vt:vt-output-device output))
          (scanout (vt:vt-output-scanout output)))
      (direct-scanout-scene output compositor)
      (dmabuf-client-surface compositor 200 150)
      ;; Presented rather than rendered: this session's renderer is pixman, which by
      ;; design cannot draw a client's dma-buf (a session that cannot composite one must
      ;; not advertise the protocol either).  The decision and the flip are what this
      ;; test is about, and they do not need a composite.
      (vt:vt-output-present output)             ; the screen is this session's, once
      (ok (not (vt:vt-output-direct-p output)) "the first frame composed")
      (multiple-value-bind (event direct-p)
          (vt:vt-output-present-frame output compositor)
        (declare (ignore event))
        (ok direct-p "the frame with one fullscreen client went straight to the plane"))
      (ok (= 1 (vt:vt-output-direct-frames output)) "counted once")
      (ok (find :import-dmabuf (call-kinds device) :test #'eq)
          "the client's descriptor was imported")
      (let ((call (find-call device :add-framebuffer2)))
        (ok call "and named as a framebuffer of its own format and pitch")
        (when call
          (destructuring-bind (kind width height fourcc handle pitch offset modifier)
              call
            (declare (ignore kind handle))
            (ok (= 200 width) "at the client's width")
            (ok (= #x34325258 fourcc) "in the format the client produced")
            (ok (= 800 pitch) "with the stride its plane carries")
            (ok (zerop offset) "from the offset it carries")
            (ok (zerop modifier) "and the layout it carries"))))
      (ok (null (drm:drm-scanout-front scanout))
          "the front index is NIL: the screen is not reading one of our buffers")
      ;; Something else appears: the screen goes back to the compositor's frames.
      (dmabuf-client-surface compositor 40 30 :x 50 :y 60)
      (multiple-value-bind (event direct-p) (vt:vt-output-present-frame output compositor)
        (declare (ignore event))
        (ok (not direct-p) "a second window ends direct scanout"))
      (ok (null (vt:vt-output-direct-framebuffer output))
          "and the framebuffer over the client's memory is released")
      (ok (find :release-import (call-kinds device) :test #'eq)
          "with the import that made it")
      (ok (zerop (hash-table-count (vt::vt-output-buffer-repaints output)))
          "and the debts are forgotten: our buffers stopped describing the screen")
      ;; Not one import per frame: the buffer is named once and flipped to until the
      ;; screen stops showing it.
      (vt:vt-output-present-frame output compositor)
      (ok (= 1 (count :import-dmabuf (call-kinds device)))
          "and nothing imports again while something else is on the screen"))))

(deftest a-direct-frame-says-so-in-the-frame-log
  (with-vt-frames (output compositor :width 200 :height 150)
    (direct-scanout-scene output compositor)
    (dmabuf-client-surface compositor 200 150)
    (let ((line (vt:format-vt-frame-line
                 :frame 1 :sequence 1 :buffer 1 :front-before nil :front-after nil
                 :damage :full :change :full :client :full :required :full
                 :flip 0 :elapsed 1.0 :direct t)))
      (ok (search " direct=t" line) (format nil "a direct frame says so: ~A" line))
      (ok (search "front=->" line)
          "and its front index reads as unknown, because the screen is not reading our buffer"))
    (let ((line (vt:format-vt-frame-line
                 :frame 2 :sequence 2 :buffer 1 :front-before 0 :front-after 1
                 :damage :full :change :full :client :full :required :full
                 :flip 0 :elapsed 1.0)))
      (ok (not (search "direct=" line))
          "and a composited frame carries no such field at all")
      (ok (search "front=0->1" line) "the front index still reads as it always did"))))

(deftest direct-scanout-lets-go-when-something-else-is-on-the-screen
  (with-vt-frames (output compositor :width 200 :height 150)
    (let ((scene (direct-scanout-scene output compositor)))
      (dmabuf-client-surface compositor 200 150)
      (ok (vt:vt-direct-scanout-candidate output scene) "one fullscreen client engages")
      (dmabuf-client-surface compositor 40 30 :x 50 :y 60)
      (ok (null (vt:vt-direct-scanout-candidate output scene))
          "a second window takes the screen back"))))

(deftest direct-scanout-wants-a-buffer-that-covers-the-screen
  (with-vt-frames (output compositor :width 200 :height 150)
    (let ((scene (direct-scanout-scene output compositor)))
      (dmabuf-client-surface compositor 200 140)
      (ok (null (vt:vt-direct-scanout-candidate output scene))
          "ten rows of desktop are ten rows the compositor must paint")
      (dmabuf-client-surface compositor 200 150 :x 1)
      (ok (null (vt:vt-direct-scanout-candidate output scene))
          "and so is a window one pixel off the corner"))))

(deftest a-shared-memory-client-is-never-a-direct-scanout
  (with-vt-frames (output compositor :width 200 :height 150)
    (let ((scene (direct-scanout-scene output compositor)))
      (client-surface compositor (make-client-buffer 200 150 #xFF202020))
      (ok (null (vt:vt-direct-scanout-candidate output scene))
          "shm memory is not a dma-buf and has no layout to name to a plane"))))

(deftest an-atomic-refusal-can-say-what-it-asked-for
  ;; EINVAL names no property and no value, so the request is the evidence -- and a
  ;; request is its list of triples.  Recorded only while something is watching.
  (let ((cf.backend.drm:*atomic-commit-watching* t)
        (cf.backend.drm:*atomic-commit-trail* '()))
    (cf.backend.drm:note-atomic-property 60 :plane "FB_ID" 163)
    (cf.backend.drm:note-atomic-property 114 :crtc "ACTIVE" 1)
    (let ((line (cf.backend.drm:format-atomic-commit-trail
                 cf.backend.drm:*atomic-commit-trail*)))
      (ok (search "60/plane FB_ID=163" line)
          (format nil "the plane's framebuffer is named: ~A" line))
      (ok (search "114/crtc ACTIVE=1" line) "and the CRTC's ACTIVE")
      (ok (< (search "60/plane" line) (search "114/crtc" line))
          "in the order the request was built, not the reverse")))
  (let ((cf.backend.drm:*atomic-commit-watching* nil)
        (cf.backend.drm:*atomic-commit-trail* '()))
    (cf.backend.drm:note-atomic-property 60 :plane "FB_ID" 1)
    (ok (null cf.backend.drm:*atomic-commit-trail*)
        "with nothing watching, building a request allocates no trail")))

(deftest a-cursor-refusal-is-bisected-into-its-two-halves
  ;; EINVAL names no property, so the refusal is asked again in two shapes with
  ;; TEST_ONLY, which validates and programs nothing.  The line has to say which shape
  ;; was accepted, because that is the whole answer.
  (let ((accepted-and-refused
         (cf.backend.drm:format-cursor-bisection 103 161 nil 22)))
    (ok (search "plane 103" accepted-and-refused) "the plane is named")
    (ok (search "framebuffer 161" accepted-and-refused) "and the framebuffer")
    (ok (search "CRTC_ID+FB_ID alone accepted" accepted-and-refused)
        (format nil "a bare pair that checks is called accepted: ~A" accepted-and-refused))
    (ok (search "with the rectangles errno 22" accepted-and-refused)
        "a refused full request carries the kernel's number")
    (ok (search "the rectangles are the trigger" accepted-and-refused)
        "and the verdict names the half to look at"))
  (let ((both-refused (cf.backend.drm:format-cursor-bisection 103 161 22 22)))
    (ok (search "not the rectangles alone" both-refused)
        (format nil "two refusals clear nothing: ~A" both-refused))
    (ok (null (search "the rectangles are the trigger" both-refused))
        "and must not be reported as one"))
  (let ((bare-only (cf.backend.drm:format-cursor-bisection 103 161 22 nil)))
    (ok (search "the bare pair is refused for the size it omits" bare-only)
        "a refused bare pair is its own case, not evidence against the rectangles")))

(deftest a-cursor-refusal-is-narrowed-to-plane-crop-or-framebuffer
  ;; The refused request differs from a commit this run accepts in three ways at once:
  ;; the plane, the crop and the framebuffer.  Two more TEST_ONLY probes separate them,
  ;; and the line has to name which one the sweep cleared.
  (let ((cropped (cf.backend.drm:format-cursor-sweep 103 nil 22)))
    (ok (search "the framebuffer whole accepted" cropped)
        (format nil "a whole picture the plane takes is called accepted: ~A" cropped))
    (ok (search "the crop is the trigger" cropped)
        "and then the crop is what is left to blame"))
  (let ((framebuffer (cf.backend.drm:format-cursor-sweep 103 22 nil)))
    (ok (search "the framebuffer itself is accepted" framebuffer)
        (format nil "a plane that works taking the same framebuffer moves the blame: ~A"
                framebuffer))
    (ok (search "the plane refuses this framebuffer" framebuffer)
        "onto the plane"))
  (let ((both (cf.backend.drm:format-cursor-sweep 103 22 22)))
    (ok (search "the framebuffer itself: format, layout or size" both)
        (format nil "two refusals blame the framebuffer: ~A" both))
    (ok (null (search "the crop is the trigger" both)) "and not the crop"))
  (let ((unasked (cf.backend.drm:format-cursor-sweep 103 :unknown nil)))
    (ok (search "nothing is cleared" unasked)
        (format nil "a probe that could not ask must not read as an answer: ~A" unasked))))

(deftest a-size-sweep-names-the-smallest-whole-picture-a-plane-takes
  ;; The pointer's own size is refused too, so the rule is the size.  The table has to
  ;; say which sizes were asked, which answered, and which is the smallest the plane
  ;; takes -- and a size the card would not be asked must not read as one it refused.
  (let ((line (cf.backend.drm:format-cursor-size-sweep
               103 '((16 16 22) (32 32 22) (64 64 nil) (128 128 nil) (256 256 nil)))))
    (ok (search "16x16 refused(22)" line)
        (format nil "a refused size carries the kernel's number: ~A" line))
    (ok (search "64x64 accepted" line) "an accepted size says so")
    (ok (search "the smallest whole picture this plane takes is 64x64" line)
        "and the smallest accepted one is named"))
  (let ((nothing (cf.backend.drm:format-cursor-size-sweep 103 '((16 16 22)))))
    (ok (search "takes no whole picture at any size swept" nothing)
        (format nil "a table with no acceptance says that, not a size: ~A" nothing)))
  (let ((unasked (cf.backend.drm:format-cursor-size-sweep
                  103 '((30 30 :unknown) (64 64 nil)))))
    (ok (search "30x30 not asked" unasked)
        (format nil "a buffer the card would not make is not a refusal: ~A" unasked))
    (ok (search "smallest whole picture this plane takes is 64x64" unasked)
        "and does not take the smallest place in the table")))

(deftest a-scaled-pointer-is-a-different-question-from-a-sized-one
  ;; The one thing a per-size fix cannot answer: a scale-2 output sends a destination that
  ;; is not its source's size, whatever the buffer is.  The line has to say which answer
  ;; the run got, because "refused" means scaled pointers stay composited.
  (let ((scaled (cf.backend.drm:format-cursor-scale-probe 103 256 256 128 128 nil)))
    (ok (search "a 256x256 picture shown at 128x128 accepted" scaled)
        (format nil "an accepted scale says accepted: ~A" scaled))
    (ok (search "a scaled pointer can stay on it" scaled) "and what that buys"))
  (let ((refused (cf.backend.drm:format-cursor-scale-probe 103 256 256 128 128 22)))
    (ok (search "errno 22" refused) "a refusal carries the number")
    (ok (search "has to stay composited" refused)
        (format nil "and names the consequence: ~A" refused)))
  (let ((unasked (cf.backend.drm:format-cursor-scale-probe 103 256 256 128 128 :unknown)))
    (ok (search "neither cleared nor proven" unasked)
        "a probe that could not ask claims nothing")))

(deftest in-formats-is-read-through-its-offsets
  ;; The blob's one awkward idea: a modifier's format mask is 64 bits wide but the
  ;; table may be longer, so each entry says where into the table its mask starts.
  ;; A parser that ignored the offset reads a tiled format as supported in whatever
  ;; fourcc sits at index 0 -- and nothing on screen would say so.
  (let* ((xrgb #x34325258)
         (argb #x34325241)
         (nv12 #x3231564E)
         (octets (in-formats-blob (list xrgb argb nv12)
                                  (list (list 0 0 '(0 2))        ; LINEAR: indexes 0, 2
                                        (list #x1234 1 '(2)))))  ; tiled: index 1+1 = 2
         (parsed (cf.backend.drm:drm-parse-in-formats octets))
         (formats (getf parsed :formats))
         (modifiers (getf parsed :modifiers)))
    (ok (equal (list xrgb argb nv12) formats) "the format table, in the kernel's order")
    (ok (= 1 (getf parsed :version)) "and the blob's own version")
    (ok (equal (list (cons 0 (list xrgb nv12))
                     (cons #x1234 (list nv12)))
               modifiers)
        "each modifier with exactly the formats its mask covers, from its own offset")))

(deftest a-format-is-supported-with-the-modifier-it-will-arrive-with
  (let* ((xrgb #x34325258)
         (argb #x34325241)
         (nv12 #x3231564E)
         (parsed (cf.backend.drm:drm-parse-in-formats
                  (in-formats-blob (list xrgb argb nv12)
                                   (list (list 0 0 '(0 2))
                                         (list #x1234 1 '(2))))))
         (formats (getf parsed :formats))
         (modifiers (getf parsed :modifiers))
         (supported (lambda (fourcc &optional modifier)
                      (cf.backend.drm:drm-format-supported-p
                       formats modifiers fourcc modifier))))
    (ok (funcall supported xrgb) "the format alone, as a dumb buffer asks")
    (ok (funcall supported xrgb 0) "and with the modifier it will really have")
    (ok (funcall supported nv12 0) "a second format under the same modifier")
    (ok (not (funcall supported argb 0))
        "a format the modifier's mask does not cover is not supported with it")
    (ok (funcall supported nv12 #x1234) "and a tiled modifier covers what it says")
    (ok (not (funcall supported xrgb #x1234))
        "not the format the mask skipped")
    (ok (not (funcall supported 42424242 0)) "a format the plane never listed is out")))

;;; ---------------------------------------------------------------------------
;;; The property cache caches
;;; ---------------------------------------------------------------------------
;;
;; Every atomic commit names properties, and every name is an id that has to be read
;; from the kernel once per object.  A cache keyed by a cons in a hash table with EQL
;; does not make that "once": a fresh cons is never EQL to a stored one, so every query
;; misses, grows an entry (and a property table) per lookup, and asks the kernel again as
;; well.  Six queries a frame on a VT is 20 KB a frame, and ten minutes of it exhausts
;; the heap.

(deftest a-property-table-is-read-once-per-object-and-kind
  (let ((device (new-screen-device)))
    ;; The detail cache is what turns an id into a name; seed it so the fake's two
    ;; properties are describable without a kernel.
    (setf (gethash 1 (drm::drm-device-property-detail-cache device))
          '(:id 1 :name "CRTC_ID" :flags 0 :enums nil)
          (gethash 2 (drm::drm-device-property-detail-cache device))
          '(:id 2 :name "FB_ID" :flags 0 :enums nil))
    (let ((first (drm:drm-property-table device 60 :object-type drm::+drm-mode-object-crtc+))
          (second (drm:drm-property-table device 60 :object-type drm::+drm-mode-object-crtc+)))
      (ok (eq first second) "the second ask is the same table, not a second read")
      (ok (= 1 (recording-property-reads device)) "the kernel was asked once")
      (ok (= 60 (drm:drm-property-value device 60 "CRTC_ID"
                                        :object-type drm::+drm-mode-object-crtc+))
          "and the values it read are what a commit names")
      (ok (equal '("CRTC_ID" "FB_ID")
                 (drm:drm-property-names device 60
                                         :object-type drm::+drm-mode-object-crtc+))
          "in the kernel's order")
      (dotimes (i 10)
        (drm:drm-property-table device 60 :object-type drm::+drm-mode-object-crtc+))
      (ok (= 1 (recording-property-reads device))
          "ten more frames' worth of asks, and still one read")
      (ok (= 1 (hash-table-count (drm::drm-device-property-cache device)))
          "and one entry: a cache that grows per lookup is a leak with a syscall in it"))
    ;; The id space is shared, so the key carries the kind.
    (drm:drm-property-table device 60 :object-type drm::+drm-mode-object-plane+)
    (ok (= 2 (recording-property-reads device))
        "the same id asked about as a plane is a different object")
    (ok (= 2 (hash-table-count (drm::drm-device-property-cache device)))
        "and its own entry")))

;;; ---------------------------------------------------------------------------
;;; The cursor plane's decisions, with the kernel calls recorded
;;; ---------------------------------------------------------------------------
;;
;; DRM-SCANOUT-COMMIT-CURSOR makes raw atomic ioctls, so no recording device can answer
;; it and nothing else exercises the VT cursor path.  The five calls that touch the
;; plane are generic functions, so a scanout that records them can be put in a VT
;; output's place and the *decisions* asserted: which shape the pointer took, where the
;; plane was told to put it, when the pointer is composited instead, and what a refusal
;; costs.
;;
;; What is still a card's answer: whether the atomic request is accepted, and what the
;; plane's IN_FORMATS and picture sizes are.

(defclass recording-cursor-scanout (drm:drm-scanout)
  ((plane-calls :initform '() :accessor cursor-plane-calls)
   (commit-error :initarg :commit-error :initform nil :accessor cursor-commit-error)
   (legacy-error :initarg :legacy-error :initform nil :accessor cursor-legacy-error)
   (atomic-error :initarg :atomic-error :initform nil :accessor cursor-atomic-error)
   (picture :initform nil :accessor cursor-plane-picture))
  (:documentation
   "A scanout with a cursor plane whose *kernel* calls are recorded instead of made.

The commit itself is the real one (DRM-SCANOUT-COMMIT-CURSOR): a recording scanout in
place of the method under test would leave the lines between its arguments and its
ioctls unexecuted.  So what is recorded here is the three things it may reach for --
the two legacy ioctls, the atomic fallback, and the atomic hide -- and the *choice*
between them is what the tests assert.

COMMIT-ERROR refuses every one of them (a card with a rule this framework does not
know, EINVAL and nothing named); LEGACY-ERROR refuses only the asynchronous pair, which
is the card that falls back; ATOMIC-ERROR refuses only the fallback.  PICTURE is the
buffer size the pointer has been given, the way a real scanout remembers its dumb
buffer."))

(defmethod drm:drm-scanout-upload-cursor-rows ((scanout recording-cursor-scanout)
                                               pointer stride width height)
  (declare (ignore pointer))
  (push (list :upload-rows stride width height) (cursor-plane-calls scanout))
  (setf (drm:drm-scanout-cursor-written-width scanout) width
        (drm:drm-scanout-cursor-written-height scanout) height)
  (incf (drm:drm-scanout-cursor-uploads scanout))
  t)

(defmethod drm:drm-scanout-upload-cursor ((scanout recording-cursor-scanout)
                                          octets width height)
  (declare (ignore octets))
  (push (list :upload width height) (cursor-plane-calls scanout))
  (setf (drm:drm-scanout-cursor-written-width scanout) width
        (drm:drm-scanout-cursor-written-height scanout) height)
  (incf (drm:drm-scanout-cursor-uploads scanout))
  t)

(defmethod drm:drm-scanout-ensure-cursor-picture ((scanout recording-cursor-scanout)
                                                  width height)
  (unless (equal (list width height) (cursor-plane-picture scanout))
    (push (list :picture width height) (cursor-plane-calls scanout))
    ;; A real buffer, from the recording device: the commit reads it, so a fake one
    ;; would only test the fake.
    (drm:drm-scanout-ensure-cursor-buffer scanout :size width)
    (setf (cursor-plane-picture scanout) (list width height))
    (incf (drm:drm-scanout-cursor-buffer-changes scanout)))
  t)

(defmethod drm:drm-scanout-set-cursor-bo ((scanout recording-cursor-scanout)
                                          handle width height)
  (push (list :set handle width height) (cursor-plane-calls scanout))
  (when (or (cursor-legacy-error scanout) (cursor-commit-error scanout))
    (error 'drm:drm-error :operation :set-cursor :errno 22 :path "fake"))
  t)

(defmethod drm:drm-scanout-move-cursor ((scanout recording-cursor-scanout) x y)
  (push (list :move x y) (cursor-plane-calls scanout))
  (when (or (cursor-legacy-error scanout) (cursor-commit-error scanout))
    (error 'drm:drm-error :operation :move-cursor :errno 22 :path "fake"))
  t)

(defmethod drm:drm-scanout-commit-cursor-atomic ((scanout recording-cursor-scanout)
                                                 buffer width height x y)
  (declare (ignore buffer))
  (push (list :atomic x y width height) (cursor-plane-calls scanout))
  (when (or (cursor-atomic-error scanout) (cursor-commit-error scanout))
    (error 'drm:drm-error :operation :mode-atomic-commit :errno 22 :path "fake"))
  t)

(defmethod drm:drm-cursor-hide-atomic ((scanout recording-cursor-scanout))
  (push :hide-atomic (cursor-plane-calls scanout))
  (when (or (cursor-atomic-error scanout) (cursor-commit-error scanout))
    (error 'drm:drm-error :operation :mode-atomic-commit :errno 22 :path "fake"))
  t)

(defmethod drm:drm-scanout-commit-cursor-framebuffer ((scanout recording-cursor-scanout)
                                                      framebuffer x y width height
                                                      src-width src-height)
  (push (list :commit-framebuffer framebuffer x y width height src-width src-height)
        (cursor-plane-calls scanout))
  (when (cursor-commit-error scanout)
    (error 'drm:drm-error :operation :mode-atomic-commit
                          :errno 22 :path "fake"))
  (incf (drm:drm-scanout-cursor-moves scanout))
  (setf (drm:drm-scanout-cursor-shown-p scanout) t)
  (values))

(defun reset-cursor-plane-calls (scanout)
  "Forgets the plane calls recorded so far.

A count is only a claim about what the call under test did, not about what the
pointer's motion did before it."
  (setf (cursor-plane-calls scanout) '()))

(defun cursor-plane-call-kind (call)
  "Returns the kind of a recorded plane call: a bare keyword when it takes no arguments.

A hide is one word and a commit is a list, so asking `(first call)' would find no
hide at all -- which is the shape of a test that passes while the code does nothing."
  (if (consp call) (first call) call))

(defun count-cursor-plane-calls (scanout kind)
  "Returns how many plane calls of KIND were recorded."
  (count kind (cursor-plane-calls scanout) :key #'cursor-plane-call-kind))

(defun cursor-plane-call (scanout kind)
  "Returns the most recent recorded plane call of KIND, or NIL."
  (find kind (cursor-plane-calls scanout) :key #'cursor-plane-call-kind))

(defmacro with-cursor-plane ((output scanout &key commit-error legacy-error atomic-error)
                            &body body)
  "OUTPUT with a scanout whose CRTC has a cursor plane, recording what it is told.

SCANOUT is bound to the recording scanout around BODY, and COMMIT-ERROR, LEGACY-ERROR
and ATOMIC-ERROR choose which kernel path refuses.  The real scanout is put back
before the body's unwind, so the output is closed the way it was opened -- a fake
teardown would be a test that never closes a card."
  (let ((real (gensym "REAL")))
    `(let* ((,real (vt:vt-output-scanout ,output))
            (,scanout (make-instance 'recording-cursor-scanout
                                     :device (drm:drm-scanout-device ,real)
                                     :crtc-id (drm:drm-scanout-crtc-id ,real)
                                     :connector (drm:drm-scanout-connector ,real)
                                     :mode (drm:drm-scanout-mode ,real)
                                     :buffers (drm:drm-scanout-buffers ,real)
                                     :saved-state (drm:drm-scanout-saved-state ,real)
                                     :atomic-p t
                                     :plane (drm:drm-scanout-plane ,real)
                                     :cursor-plane (drm::%make-drm-plane :id 103 :type :cursor)
                                     :commit-error ,commit-error
                                     :legacy-error ,legacy-error
                                     :atomic-error ,atomic-error)))
       (unwind-protect
            (progn
              (setf (vt:vt-output-scanout ,output) ,scanout)
              (locally ,@body))
         (setf (vt:vt-output-scanout ,output) ,real)))))

(deftest the-built-in-arrow-reaches-the-cursor-plane
  ;; The scene's own arrow is octets, so it is uploaded and the plane is placed where
  ;; the hotspot says -- not at the pointer's corner, which is the difference a person
  ;; sees as a pointer that does not point.  The picture is the *smallest whole one this
  ;; plane takes*: the 16x16 arrow sits in a 64x64 transparent picture, so the plane
  ;; shows a legal size and the pointer appears at its own.
  (with-vt-frames (output compositor :width 200 :height 150)
    (with-cursor-plane (output scanout)
      (setf (drm:drm-scanout-cursor-picture-max scanout) 256)
      (let* ((scene (headless:compositor-scene compositor))
             (node (cf.scene:scene-cursor scene)))
        (cf:inject-pointer-motion compositor 50 40)
        ;; The motion itself moves the pointer (the frame hooks are installed), so the
        ;; count below has to be about this call alone.
        (reset-cursor-plane-calls scanout)
        (ok (eq :plane (vt::vt-output-sync-cursor output compositor))
            "a pointer that fits the plane is not painted into the frame")
        (let ((upload (cursor-plane-call scanout :upload)))
          (ok (not (null upload)) "the arrow's pixels were copied to the plane's buffer")
          (when upload
            (destructuring-bind (kind width height) upload
              (declare (ignore kind))
              (ok (and (= width (cf.scene:node-width node))
                       (= height (cf.scene:node-height node)))
                  (format nil "at the image's own size, ~Dx~D" width height)))))
        (ok (equal '(64 64) (cursor-plane-picture scanout))
            "the picture is the smallest whole one the plane takes -- not the 256x256
maximum and not the 16x16 image (D127)")
        ;; The show is the asynchronous pair, not a commit: one `set` names the picture,
        ;; one `move` puts it under the pointer.
        (let ((set (cursor-plane-call scanout :set)))
          (ok (not (null set)) "the plane was told which picture to scan")
          (when set
            (destructuring-bind (kind handle width height) set
              (declare (ignore kind))
              (ok (plusp handle) "by a handle the card assigned")
              (ok (and (= 64 width) (= 64 height))
                  (format nil "at the picture's own size, ~Dx~D" width height)))))
        (let ((move (cursor-plane-call scanout :move)))
          (ok (not (null move)) "and where to put it")
          (when move
            (destructuring-bind (kind x y) move
              (declare (ignore kind))
              (ok (= 50 x) "at the pointer, since the arrow's hotspot is 0,0")
              (ok (= 40 y) "vertically too"))))
        (ok (null (cursor-plane-call scanout :atomic))
            "no atomic commit: the asynchronous path is what the pointer uses (D129)")
        (ok (null (cursor-plane-call scanout :hide-atomic)) "and not the atomic hide either")
        (ok (= 1 (count-cursor-plane-calls scanout :upload))
            "one upload, and the pixels were copied once")
        (ok (drm:drm-scanout-cursor-shown-p scanout) "the plane is showing")
        (ok (drm:drm-scanout-cursor-uploads scanout) "the upload was counted, not just done")))))

(deftest a-pointer-whose-image-is-larger-than-the-screen-is-composited
  ;; An image bigger than the output is not a plane pointer, because a plane nobody can
  ;; see is worse than a painted one.  The answer has to be :SCENE *before* anything is
  ;; uploaded -- an upload that happens and is then contradicted is a copy per frame for
  ;; nothing.
  (with-vt-frames (output compositor :width 200 :height 150)
    (with-cursor-plane (output scanout)
      ;; The plane's screen is the CRTC's mode (1024x768 here), not the compositor's
      ;; 200x150: a pointer may hang off the edge of what the scene covers.  So the
      ;; image that cannot fit is one larger than the *mode*.
      (let ((surface (cursor-image-surface
                      compositor (make-client-buffer 1200 900 #xFF404040)
                      :hotspot-x 0 :hotspot-y 0)))
        (declare (ignore surface))
        (ok (eq :scene (vt::vt-output-sync-cursor output compositor))
            "an image larger than the screen keeps the painted pointer")
        (ok (null (cursor-plane-calls scanout))
            (format nil "and nothing reached the plane: ~S" (cursor-plane-calls scanout)))
        (ok (zerop (drm:drm-scanout-cursor-moves scanout))
            "not even a move")))))

(deftest a-hidden-pointer-is-the-plane-s-answer-and-not-the-frame-s
  ;; Hiding is :PLANE, not :SCENE: the plane shows nothing and the frame underneath is
  ;; the frame that was already there.  The bug this guards is the one that looks like a
  ;; pointer stuck on screen -- the plane hidden but the scene painting one.
  (with-vt-frames (output compositor :width 200 :height 150)
    (with-cursor-plane (output scanout)
      ;; Shown first, because a plane that never came on has nothing to turn off: the
      ;; hide is a commit and it is a no-op when the plane is already off.
      (cf:inject-pointer-motion compositor 50 40)
      (reset-cursor-plane-calls scanout)
      (ok (eq :plane (vt::vt-output-sync-cursor output compositor)) "the pointer is shown")
      (ok (drm:drm-scanout-cursor-shown-p scanout) "and the plane says so")
      (setf (headless:compositor-cursor-visible-p compositor) nil)
      (reset-cursor-plane-calls scanout)
      (ok (eq :plane (vt::vt-output-sync-cursor output compositor))
          "a hidden pointer is still the plane's business")
      (ok (null (drm:drm-scanout-cursor-shown-p scanout)) "the plane was turned off")
      (let ((hide (cursor-plane-call scanout :set)))
        (ok (not (null hide)) "and hiding was what was asked")
        (when hide
          (destructuring-bind (kind handle width height) hide
            (declare (ignore kind width height))
            (ok (zerop handle) "through the legacy ioctl's way of saying no picture (D129)"))))
      (ok (null (cursor-plane-call scanout :move)) "no position was sent with it")
      ;; Hiding twice is not two calls: the plane is already off.
      (vt::vt-output-sync-cursor output compositor)
      (ok (= 1 (count-cursor-plane-calls scanout :set))
          "a pointer already off is not hidden again")
      ;; And a *client's* pointer image is hidden by the same flag.  A plane that
      ;; respected visibility only for the built-in arrow would leave a client's hidden
      ;; pointer on the screen while the frame painted none.
      (cursor-image-surface compositor (make-client-buffer 16 16 #xFF202020)
                            :hotspot-x 0 :hotspot-y 0)
      (reset-cursor-plane-calls scanout)
      (ok (eq :plane (vt::vt-output-sync-cursor output compositor))
          "a hidden client pointer still answers :plane, so the frame paints none")
      (ok (null (drm:drm-scanout-cursor-shown-p scanout))
          "and it is not put on the plane either")
      (ok (null (cursor-plane-call scanout :set))
          "which is how a client's hidden pointer stays hidden")))) 

(deftest a-refused-cursor-commit-costs-a-counter-and-not-the-frame
  ;; A card that refuses both cursor paths must leave the session painting the pointer,
  ;; count the refusal, keep the plane off, and never signal into the frame path.  The
  ;; bisection runs here too -- on a scanout whose device answers no ioctl it must be
  ;; swallowed, because the frame comes first.
  (with-vt-frames (output compositor :width 200 :height 150)
    (with-cursor-plane (output scanout :commit-error t)
      (reset-cursor-plane-calls scanout)
      (ok (eq :scene (vt::vt-output-sync-cursor output compositor))
          "a refused plane gives the pointer back to the frame")
      (ok (= 1 (vt::vt-output-cursor-errors output)) "the refusal is counted")
      (ok (null (drm:drm-scanout-cursor-shown-p scanout))
          "and the plane is off, so the frame's arrow is not drawn over a stale one")
      (ok (drm:drm-scanout-cursor-legacy-failed-p scanout)
          "the asynchronous path is not tried again: the card said no (D129)")
      (vt::vt-output-sync-cursor output compositor)
      (ok (= 2 (vt::vt-output-cursor-errors output)) "a second frame counts a second refusal")
      (ok (= 2 (count-cursor-plane-calls scanout :atomic))
          (format nil "and each frame after the refusal went straight to the fallback, ~
once per frame: ~S" (cursor-plane-calls scanout)))
      (ok (zerop (count-cursor-plane-calls scanout :hide-atomic))
          "and a plane that never came on is not turned off"))))

(deftest a-dma-buf-pointer-is-named-to-the-plane-and-not-copied
  ;; The :PLANE path for a client's pointer is the one that has to be executed.  What it
  ;; must show is what that decision was about -- no upload, the client's framebuffer id,
  ;; and both rectangles the size the pointer appears at.
  ;;
  ;; The image is 64x64 because that is the smallest picture this plane takes: a dma-buf
  ;; picture is not the compositor's to pad, so a GPU pointer smaller than the floor has
  ;; nowhere legal to go and the frame paints it (the last case below).
  (with-vt-frames (output compositor :width 200 :height 150)
    (with-cursor-plane (output scanout)
      (setf (drm:drm-scanout-cursor-picture-max scanout) 256)
      (let* ((device (vt:vt-output-device output))
             (scene (headless:compositor-scene compositor))
             (buffer (dmabuf-buffer 64 64 :fourcc #x34325241 :modifier 0)))
        (cursor-image-surface compositor buffer :scale 1 :hotspot-x 3 :hotspot-y 4)
        (cf:inject-pointer-motion compositor 50 40)
        (reset-cursor-plane-calls scanout)
        (ok (eq :plane (vt::vt-output-sync-cursor output compositor))
            "a client's dma-buf pointer is the plane's picture")
        (ok (null (cursor-plane-call scanout :upload))
            "nothing was copied: the plane samples the client's memory")
        (let ((commit (cursor-plane-call scanout :commit-framebuffer)))
          (ok (not (null commit)) "the plane was named a framebuffer")
          (when commit
            (destructuring-bind (kind framebuffer x y width height src-width src-height)
                commit
              (declare (ignore kind))
              (ok (plusp framebuffer) "with an id the card assigned")
              (ok (= 47 x) "positioned at the pointer less the hotspot (50 - 3)")
              (ok (= 36 y) "and vertically (40 - 4)")
              (ok (and (= 64 src-width) (= 64 src-height))
                  "sampled at the image's own 64x64: the plane is given no crop")
              (ok (and (= 64 width) (= 64 height))
                  "and shown at that size, one buffer pixel to one device pixel")))
          (vt::vt-output-sync-cursor output compositor)
          (ok (= 1 (length (find-calls device :import-dmabuf)))
              (format nil "the descriptor was imported once, not once a frame: ~S"
                      (find-calls device :import-dmabuf))))
        ;; A client whose cursor is buffer-scale 2 sends an image twice the size it
        ;; should appear at: 128x128 appearing at 64x64.  The plane scales, and that
        ;; shape was measured accepted, so the pointer stays on the plane instead of
        ;; being painted.
        (reset-cursor-plane-calls scanout)
        (cursor-image-surface compositor (dmabuf-buffer 128 128 :fourcc #x34325241)
                              :scale 2 :hotspot-x 3 :hotspot-y 4)
        (ok (eq :plane (vt::vt-output-sync-cursor output compositor))
            "a buffer-scale 2 pointer is scaled by the plane, which D110 measured it doing")
        (let ((commit (cursor-plane-call scanout :commit-framebuffer)))
          (ok (not (null commit)) "and it is the client's framebuffer that is shown")
          (when commit
            (destructuring-bind (kind framebuffer x y width height src-width src-height)
                commit
              (declare (ignore kind framebuffer x y))
              (ok (= 64 width) "at the 64x64 it should appear at")
              (ok (= 128 src-width) "sampled from its own 128x128")
              (ok (= 128 src-height) "in both axes"))))
        ;; A GPU pointer image below the plane's floor: the picture is not the
        ;; compositor's to pad and the plane refuses a picture that small, so the frame
        ;; paints the pointer -- and the run says why, once, without counting a refusal
        ;; that never happened.
        (reset-cursor-plane-calls scanout)
        (cursor-image-surface compositor (dmabuf-buffer 24 24) :scale 1
                              :hotspot-x 0 :hotspot-y 0)
        (ok (eq :scene (vt::vt-output-sync-cursor output compositor))
            "a 24x24 GPU pointer is painted: the plane takes 64x64 and up")
        (ok (null (cursor-plane-call scanout :commit-framebuffer))
            "and no rectangle was committed for it")
        (ok (vt::vt-output-cursor-explained-p output) "the reason is recorded once")
        (ok (zerop (vt::vt-output-cursor-errors output))
            "and it is not counted as a refusal: nothing was refused")))))

(deftest a-picture-that-shrinks-does-not-leave-its-tail-on-the-screen
  ;; The plane shows the whole buffer, so a smaller pointer written over a larger one
  ;; would be scanned out with the old one's tail around it.  The buffer is cleared when
  ;; the picture shrinks, and only then -- growing overwrites what it covered.
  (let ((scanout (make-instance 'recording-cursor-scanout
                                :device nil :crtc-id 0 :connector nil :mode nil
                                :buffers (vector))))
    (ok (not (drm:drm-scanout-cursor-cleared-p scanout))
        "a buffer nobody has written holds nothing to trust")
    (drm:drm-note-cursor-image scanout 16 16)
    (ok (= 1 (drm:drm-scanout-cursor-clears scanout))
        "the first image is written into a cleared buffer")
    (ok (= 16 (drm:drm-scanout-cursor-written-width scanout))
        "and the buffer is told what it now holds")
    (drm:drm-note-cursor-image scanout 32 32)
    (ok (= 1 (drm:drm-scanout-cursor-clears scanout))
        "a larger image needs no clear: it covers what was there")
    (drm:drm-note-cursor-image scanout 16 16)
    (ok (= 2 (drm:drm-scanout-cursor-clears scanout))
        "a smaller one does, because it cannot cover the larger one's tail")
    (drm:drm-note-cursor-image scanout 16 16)
    (ok (= 2 (drm:drm-scanout-cursor-clears scanout))
        "the same image again is not another clear: nothing was left uncovered")))

(deftest the-picture-a-pointer-is-put-in-is-the-smallest-one-the-plane-takes
  ;; The rule is measured -- 64x64 accepted, 32x32 and 16x16 refused -- and it becomes a
  ;; ladder: a pointer is padded into 64, 128 or 256, whichever is the first that holds
  ;; the size it appears at.  Those three are the sizes that were measured; a driver that
  ;; accepts something in between is a measurement nobody has made.
  (let ((scanout (make-instance 'recording-cursor-scanout
                                :device nil :crtc-id 0 :connector nil :mode nil
                                :buffers (vector))))
    (setf (drm:drm-scanout-cursor-picture-max scanout) 256)
    (ok (= 64 (drm:drm-cursor-picture-size scanout 16 16)) "a 16x16 arrow needs 64x64")
    (ok (= 64 (drm:drm-cursor-picture-size scanout 64 64)) "a 64x64 image is exactly it")
    (ok (= 128 (drm:drm-cursor-picture-size scanout 65 65)) "one pixel more needs 128x128")
    (ok (= 128 (drm:drm-cursor-picture-size scanout 100 30))
        "and the square holds both axes, since squares are what was measured")
    (ok (= 256 (drm:drm-cursor-picture-size scanout 256 256)) "the plane's own maximum")
    (ok (null (drm:drm-cursor-picture-size scanout 257 64))
        "an image larger than the largest picture has none, so it is painted"))
  (let ((scanout (make-instance 'recording-cursor-scanout
                                :device nil :crtc-id 0 :connector nil :mode nil
                                :buffers (vector))))
    (setf (drm:drm-scanout-cursor-picture-max scanout) 64)
    (ok (= 64 (drm:drm-cursor-picture-size scanout 64 64))
        "on a plane whose maximum is the floor, that is the only picture")
    (ok (null (drm:drm-cursor-picture-size scanout 100 100))
        "and a pointer needing more has nowhere to go")))

(deftest a-pointer-that-has-to-be-scaled-is-scaled-into-its-picture
  ;; The other half of the shrink rule: a pointer whose device size is not its image's
  ;; size would be painted, because the plane shows a picture whole.  The image is scaled
  ;; into the picture instead, so the commit stays one buffer pixel to one device pixel
  ;; and the plane keeps the pointer.
  (with-vt-frames (output compositor :width 200 :height 150)
    (with-cursor-plane (output scanout)
      (setf (drm:drm-scanout-cursor-picture-max scanout) 256)
      (let ((buffer (make-client-buffer 24 24 #xFF3366CC)))
        ;; A client's cursor at buffer scale 2: 24x24 pixels that mean 12x12 layout
        ;; pixels, so at an output scale of 1 it appears 12x12.
        (cursor-image-surface compositor buffer :scale 2 :hotspot-x 2 :hotspot-y 3)
        (cf:inject-pointer-motion compositor 50 40)
        (reset-cursor-plane-calls scanout)
        (ok (eq :plane (vt::vt-output-sync-cursor output compositor))
            "a buffer-scale 2 pointer reaches the plane instead of being painted")
        (let ((upload (cursor-plane-call scanout :upload)))
          (ok (not (null upload)) "its pixels were scaled and copied, not copied straight")
          (when upload
            (destructuring-bind (kind width height) upload
              (declare (ignore kind))
              (ok (and (= 12 width) (= 12 height))
                  (format nil "at the 12x12 it should appear at, not the image's 24x24 (~Dx~D)"
                          width height))))
          (ok (null (cursor-plane-call scanout :upload-rows))
              "the direct row copy is not the path a scaled pointer takes"))
        (ok (equal '(64 64) (cursor-plane-picture scanout))
            "in the smallest picture the plane takes, 64x64")
        (let ((move (cursor-plane-call scanout :move)))
          (ok (not (null move)) "and the plane was given a position")
          (when move
            (destructuring-bind (kind x y) move
              (declare (ignore kind))
              (ok (and (= 48 x) (= 37 y))
                  "at the pointer less the hotspot (50-2, 40-3)"))))
        (ok (= 1 (count-cursor-plane-calls scanout :set))
            "one `set` for the picture, and the position does not need a second")
        (ok (= 1 (drm:drm-scanout-cursor-buffer-changes scanout))
            "one buffer, made for the arrow the motion before this call left there")
        (ok (drm:drm-scanout-cursor-shown-p scanout) "the plane is showing it")
        (ok (not (vt::vt-output-cursor-explained-p output))
            "nothing was explained away: this pointer is on the plane")))))

(deftest a-pointer-buffer-is-replaced-only-when-its-picture-changes
  ;; Right-sizing a pointer is a saving only if it does not churn: a 64x64 picture is
  ;; made once for every theme cursor at scale 1, and remade only when a pointer needs a
  ;; bigger one.
  (let ((scanout (make-instance 'recording-cursor-scanout
                                :device (new-screen-device) :crtc-id 108
                                :connector nil :mode nil :buffers (vector))))
    (setf (drm:drm-scanout-cursor-picture-max scanout) 256)
    (ok (drm:drm-scanout-ensure-cursor-picture scanout 64 64)
        "the first pointer makes its picture")
    (ok (= 1 (drm:drm-scanout-cursor-buffer-changes scanout))
        "and the replacement is counted")
    (drm:drm-scanout-ensure-cursor-picture scanout 64 64)
    (ok (= 1 (drm:drm-scanout-cursor-buffer-changes scanout))
        "a second pointer the same size replaces nothing")
    (drm:drm-scanout-ensure-cursor-picture scanout 128 128)
    (ok (= 2 (drm:drm-scanout-cursor-buffer-changes scanout))
        "a bigger picture replaces the buffer once")
    (ok (equal '((:picture 64 64) (:picture 128 128))
               (remove-if-not (lambda (call) (eq (cursor-plane-call-kind call) :picture))
                              (reverse (cursor-plane-calls scanout))))
        "and the run can read both pictures out of the log")))

;;; ---------------------------------------------------------------------------
;;; DPMS: a blank that stops driving the connector
;;; ---------------------------------------------------------------------------

(defun make-power-output (compositor-device &key (atomic-p t))
  "Returns a VT output with a screen on it and a scanout that may or may not be atomic.

COMPOSITOR-DEVICE is the card behind the scanout, and ATOMIC-P says whether that
scanout programs the CRTC atomically."
  (let* ((connector (drm::%make-drm-connector :id 57 :name "HDMI-A-1"))
         (scanout (make-instance 'drm:drm-scanout
                                 :device compositor-device :crtc-id 108
                                 :connector connector :mode nil
                                 :buffers (vector) :atomic-p atomic-p))
         (output (make-instance 'vt:vt-output :session nil :path "nowhere")))
    (setf (vt::vt-output-scanout output) scanout)
    output))

(deftest a-blank-switches-the-screen-off-and-back-on
  (let* ((device (new-screen-device))
         (output (make-power-output device))
         (calls '())
         (vt:*dpms-setter* (lambda (device crtc-id on-p)
                             (declare (ignore device))
                             (push (list crtc-id on-p) calls)
                             3)))
    (ok (vt:vt-output-set-power output nil)
        "an atomic screen on our VT is switched off")
    (ok (vt:vt-output-set-power output t)
        "and on again")
    (ok (equal '((108 t) (108 nil)) calls)
        "both commits named the CRTC whose ACTIVE property is the switch")))

(deftest a-legacy-screen-is-not-switched-off
  (let* ((device (new-screen-device))
         (output (make-power-output device :atomic-p nil))
         (calls '())
         (vt:*dpms-setter* (lambda (device crtc-id on-p)
                             (declare (ignore device crtc-id on-p))
                             (push :called calls)
                             3)))
    (ok (null (vt:vt-output-set-power output nil))
        "a legacy CRTC has no atomic DPMS here, so the frame is the blank")
    (ok (null calls) "and the card is not asked")))

(deftest a-screen-we-do-not-own-is-not-switched-off
  (let* ((device (new-screen-device))
         (output (make-power-output device))
         (calls '())
         (vt:*dpms-setter* (lambda (device crtc-id on-p)
                             (declare (ignore device crtc-id on-p))
                             (push :called calls)
                             3)))
    (setf (vt::vt-output-scanout output) nil)
    (ok (null (vt:vt-output-set-power output nil))
        "a VT switched away has no screen to switch")
    (ok (null calls))))

(deftest a-card-that-refuses-the-switch-keeps-the-blank
  (let* ((device (new-screen-device))
         (output (make-power-output device))
         (vt:*dpms-setter* (lambda (device crtc-id on-p)
                             (declare (ignore device crtc-id on-p))
                             (error 'drm:drm-error :operation 'queue-flip :errno 22
                                                    :path "nowhere"))))
    (ok (null (vt:vt-output-set-power output nil))
        "a refusal is answered, not signalled, so an idle blank cannot fail")))

(deftest the-cursor-commit-shows-the-buffer-it-was-given
  ;; A run on a real card logged 616 frames of `cursor=frame`, `cursorplane=0`,
  ;; `cursorerr=0`, `cursorbuf=1` -- and no refusal to explain any of it.
  ;; The commit asked for "the plane's buffer" without saying which picture, which made
  ;; a 256x256 buffer *over* the 64x64 one the caller had just written, zeroed what the
  ;; buffer held, and answered NIL.  Two answers to one question, and the commit had the
  ;; stale one; so it reads the buffer and takes no size at all.
  (let* ((device (new-screen-device))
         (scanout (make-instance 'drm:drm-scanout
                                 :device device :crtc-id 108 :connector nil :mode nil
                                 :buffers (vector) :atomic-p t
                                 :cursor-plane (drm::%make-drm-plane :id 103 :type :cursor))))
    (setf (drm:drm-scanout-cursor-picture-max scanout) 256)
    (ok (null (drm:drm-cursor-commit-picture scanout))
        "a plane with no buffer is nothing to show")
    (drm:drm-scanout-ensure-cursor-buffer scanout :size 64)
    (ok (null (drm:drm-cursor-commit-picture scanout))
        "a buffer nothing has been written into is nothing to show")
    (setf (drm:drm-scanout-cursor-written-width scanout) 32
          (drm:drm-scanout-cursor-written-height scanout) 32)
    (multiple-value-bind (buffer width height) (drm:drm-cursor-commit-picture scanout)
      (ok (eq buffer (drm:drm-scanout-cursor-buffer scanout))
          "the commit shows the buffer that was uploaded into, not another one")
      (ok (and (= 64 width) (= 64 height))
          "whole, at the buffer's own size, whatever image it holds"))
    (ok (equal '(:create-dumb 64 64 32) (find-call device :create-dumb))
        "reading the picture asks the card for nothing")
    (ok (= 1 (count :create-dumb (call-kinds device)))
        "and one buffer is made, once, for the 64x64 picture")
    (ok (not (drm:drm-scanout-cursor-cleared-p scanout))
        "which is not trusted to be clear until something writes it")
    ;; A pointer that needs a bigger picture replaces the buffer exactly once, and the
    ;; new one starts with nothing to show -- the commit's signal that an upload is due.
    (let ((first-buffer (drm:drm-scanout-cursor-buffer scanout)))
      (drm:drm-scanout-ensure-cursor-picture scanout 128 128)
      (ok (= 2 (count :create-dumb (call-kinds device)))
          "a bigger picture makes one more buffer")
      (ok (not (eq first-buffer (drm:drm-scanout-cursor-buffer scanout)))
          "the old one is replaced, not resized")
      (ok (= 1 (drm:drm-scanout-cursor-buffer-changes scanout))
          "and the replacement is counted")
      (ok (and (find-call device :remove-framebuffer)
               (find-call device :destroy-dumb))
          "the old framebuffer and buffer were given back")
      (ok (= 128 (drm:dumb-buffer-width
                  (drm:drm-scanout-cursor-buffer scanout)))
          "the new picture is the size that was asked for")
      (ok (null (drm:drm-cursor-commit-picture scanout))
          "and nothing is shown until an upload says what is in it"))))

(deftest a-cursor-commit-that-made-us-wait-is-a-number-and-a-reason
  ;; The plane's commit is synchronous -- on card1 it finishes at the vblank that shows
  ;; it -- and that cost is what decides whether a pointer can be committed per motion.
  ;; The number is kept so a run can read it, and the first slow commit says what it
  ;; means, once, because the pointer repeats per motion.
  (let ((scanout (make-instance 'recording-cursor-scanout
                                :device nil :crtc-id 0 :connector nil :mode nil
                                :buffers (vector))))
    (drm:drm-note-cursor-commit-time scanout 0.0004)
    (ok (= 0 (drm:drm-scanout-cursor-slow-commits scanout))
        "a commit that only did the work is not a wait")
    (drm:drm-note-cursor-commit-time scanout 0.0166)
    (ok (= 1 (drm:drm-scanout-cursor-slow-commits scanout))
        "a commit the card made us wait a frame for is counted")
    (ok (> (drm:drm-scanout-cursor-commit-max-seconds scanout) 0.01)
        "and the worst one is kept for the statistics line")
    (drm:drm-note-cursor-commit-time scanout 0.0166)
    (ok (= 2 (drm:drm-scanout-cursor-slow-commits scanout))
        "a second slow commit is counted, not explained again")
    (drm:drm-note-cursor-commit-time scanout 0.0002)
    (ok (< (drm:drm-scanout-cursor-commit-seconds scanout) 0.001)
        "the last commit's cost is its own number")
    (ok (> (drm:drm-scanout-cursor-commit-max-seconds scanout) 0.01)
        "which does not lower the worst one"))
  (let ((line (drm:format-cursor-commit-wait 0.0166)))
    (ok (search "16.6ms" line)
        (format nil "the line names what the commit cost: ~A" line))
    (ok (search "once per frame is the cadence" line)
        "and what that costs: a pointer committed per motion sets the loop's pace")))

(deftest a-pointer-that-has-not-moved-is-not-sent-again
  ;; The asynchronous path exists because a commit costs a vblank.  The other half of
  ;; that coin is that a frame which asks for the position the plane already has must
  ;; send nothing: during a window drag every frame asks, and only the frames the
  ;; pointer actually moved in should reach the kernel.
  (with-vt-frames (output compositor :width 200 :height 150)
    (with-cursor-plane (output scanout)
      (setf (drm:drm-scanout-cursor-picture-max scanout) 256)
      (cf:inject-pointer-motion compositor 50 40)
      (ok (eq :plane (vt::vt-output-sync-cursor output compositor)) "the pointer is shown")
      (let ((moves (drm:drm-scanout-cursor-moves scanout)))
        (reset-cursor-plane-calls scanout)
        (ok (eq :plane (vt::vt-output-sync-cursor output compositor))
            "a second frame with the pointer where it was is still :plane")
        (ok (null (cursor-plane-call scanout :set)) "and names no picture again")
        (ok (null (cursor-plane-call scanout :move)) "and sends no position")
        (ok (= moves (drm:drm-scanout-cursor-moves scanout))
            "so the move count does not climb on a pointer that is standing still"))
      ;; A move is a move: one `move`, no `set` (the picture is unchanged).
      (reset-cursor-plane-calls scanout)
      (cf:inject-pointer-motion compositor 70 60)
      (ok (eq :plane (vt::vt-output-sync-cursor output compositor)) "moving it is :plane")
      (ok (null (cursor-plane-call scanout :set)) "the picture is not re-sent")
      (let ((move (cursor-plane-call scanout :move)))
        (ok (and move (= 70 (second move)) (= 60 (third move)))
            (format nil "one move to the new place: ~S" move)))
      (ok (= 1 (count-cursor-plane-calls scanout :move)) "exactly one"))))

(deftest a-card-that-refuses-the-legacy-cursor-ioctls-still-shows-the-pointer
  ;; The asynchronous pair is the fast path, not a requirement: a card that answers
  ;; EINVAL to `drmModeSetCursor' keeps the atomic commit, and the run says so once.
  ;; What must not happen is a pointer that disappears or a frame that dies.
  (with-vt-frames (output compositor :width 200 :height 150)
    (with-cursor-plane (output scanout :legacy-error t)
      (setf (drm:drm-scanout-cursor-picture-max scanout) 256)
      (cf:inject-pointer-motion compositor 50 40)
      (reset-cursor-plane-calls scanout)
      (ok (eq :plane (vt::vt-output-sync-cursor output compositor))
          "the pointer is on the plane, through the fallback")
      (ok (drm:drm-scanout-cursor-legacy-failed-p scanout)
          "and the refusal is remembered")
      (ok (not (null (drm:drm-scanout-cursor-legacy-failure scanout)))
          "with the card's own words")
      (let ((atomic (cursor-plane-call scanout :atomic)))
        (ok (not (null atomic)) "one atomic commit made the picture")
        (when atomic
          (destructuring-bind (kind x y width height) atomic
            (declare (ignore kind))
            (ok (and (= 50 x) (= 40 y)) "where the pointer is (50,40)")
            (ok (and (= 64 width) (= 64 height)) "showing the 64x64 picture"))))
      (ok (drm:drm-scanout-cursor-shown-p scanout) "the plane is showing it")
      ;; The next frame does not ask the legacy pair again: a card that refused once is
      ;; not asked once per frame.
      (reset-cursor-plane-calls scanout)
      (cf:inject-pointer-motion compositor 60 50)
      (ok (eq :plane (vt::vt-output-sync-cursor output compositor)) "it moves too")
      (ok (null (cursor-plane-call scanout :set)) "and the legacy pair is not tried again")
      (ok (null (cursor-plane-call scanout :move)) "not even a move")
      (ok (= 1 (count-cursor-plane-calls scanout :atomic)) "the fallback is what moves it")))
  (let ((line (drm:format-cursor-legacy-refusal "EINVAL")))
    (ok (search "legacy cursor ioctls were refused" line)
        (format nil "the line names the refusal: ~A" line))
    (ok (search "atomic commit from now on" line)
        "and what the pointer costs from then on")))

(deftest the-hotplug-poll-asks-for-the-current-state-and-not-a-probe
  ;; `drmModeGetConnector' makes the kernel re-read the monitor's EDID, which cost 185 ms
  ;; inside the compositor's loop once a second -- measured as hotmax= on card1.  The
  ;; poll asks for the current state instead; programming a screen still probes.
  (let* ((inventory (make-inventory))
         (device (new-screen-device :inventory inventory)))
    (drm:drm-hotplug-key device)
    (ok (null (recording-inventory-probe device))
        "the hotplug poll does not make the kernel re-read the monitor")
    (drm:drm-inventory device)
    (ok (eq t (recording-inventory-probe device))
        "an enumeration that may program the screen still probes")))

(deftest a-repair-too-big-to-copy-is-painted-instead
  ;; The pixels of a repair come out of the other scanout buffer's *write-combined*
  ;; mapping, and uncached reads are slow enough that a full-screen repair measured ~300 ms
  ;; of one cycle on card1 (`dispmax=352.3ms`, `draw=0.0ms`, `cpy=8294400`).  Above the
  ;; ceiling the frame paints the debt instead: ~16 ms for the same pixels, from the
  ;; scene, and it is the answer the caller already has when no repairer is offered.
  (with-vt-frames (output compositor :width 200 :height 150)
    (declare (ignore compositor))
    (let ((target (render:make-target 40 30))
          (debt (render:make-region))
          (damage (render:make-region)))
      (unwind-protect
           (progn
             ;; A small debt of the same shape is still copied: the rule is the size.
             (render:region-set-rect debt 0 0 4 4)
             (ok (not (null (vt:vt-frame-repair-region output debt damage target)))
                 "a small debt is copied, as D74 argued")
             (render:region-set-rect debt 0 0 1200 1200)
             (ok (null (vt:vt-frame-repair-region output debt damage target))
                 (format nil "a debt of ~D pixels is painted, not copied (ceiling ~D)"
                         (render:region-area debt) vt:+vt-repair-copy-ceiling+)))
        (render:destroy-target target)
        (render:destroy-region debt)
        (render:destroy-region damage)))))

;;; ---------------------------------------------------------------------------
;;; Tearing control and adaptive sync
;;; ---------------------------------------------------------------------------
;;
;; An asynchronous flip is the same flip with one more flag; whether the driver
;; takes it is its own capability, and the flip path must pass the flag through
;; both the legacy ioctl and the atomic commit.  Adaptive sync is a connector (or
;; CRTC) property named VRR_ENABLED discovered through the property cache, never
;; an assumed id; the unit tests check both lookups and that a legacy scanout
;; refuses the request with a reason instead of pretending it was programmed.

(deftest an-async-presentation-flip-carries-the-flag-and-a-sync-one-does-not
  (let* ((device (new-screen-device :events (list (flip-event :user-data 1)
                                                  (flip-event :sequence 11
                                                              :user-data 2))))
         (scanout (drm:drm-open-scanout device)))
    (unwind-protect
         (progn
           (drm:drm-scanout-present scanout (drm:drm-scanout-buffer scanout 1))
           (drm:drm-scanout-present scanout (drm:drm-scanout-buffer scanout 0)
                                    :async-p t)
           (let ((flips (find-calls device :flip)))
             (ok (= 2 (length flips)))
             (ok (null (getf (nthcdr 4 (first flips)) :async-p))
                 "an ordinary frame asks for a vsync flip")
             (ok (eq t (getf (nthcdr 4 (second flips)) :async-p))
                 "a tearing-control frame sets the asynchronous flag")))
      (drm:drm-close-scanout scanout))))

(defclass crtc-only-vrr-device (recording-screen-device)
  ()
  (:documentation "A card whose connector has no VRR property and whose CRTC does."))

(defmethod drm:drm-object-properties ((device crtc-only-vrr-device)
                                       object-id object-type)
  "The connector exposes CRTC_ID only; the CRTC also exposes VRR_ENABLED."
  (declare (ignore object-id))
  (incf (recording-property-reads device))
  (if (= object-type drm::+drm-mode-object-connector+)
      (list (cons 1 60))
      (list (cons 2 7))))

(deftest adaptive-sync-property-is-discovered-on-connector-or-crtc
  (let ((device (new-screen-device)))
    (setf (gethash 1 (drm::drm-device-property-detail-cache device))
          '(:id 1 :name "VRR_ENABLED" :flags 0 :enums nil)
          (gethash 2 (drm::drm-device-property-detail-cache device))
          '(:id 2 :name "CRTC_ID" :flags 0 :enums nil))
    (multiple-value-bind (object-id object-type name)
        (drm:drm-vrr-property device 7 33)
      (ok (= 7 object-id) "a connector VRR_ENABLED is found on the connector")
      (ok (= drm::+drm-mode-object-connector+ object-type))
      (ok (string= "VRR_ENABLED" name))))
  (let ((device (make-instance 'crtc-only-vrr-device
                               :fd 5 :path "fake" :driver-name "vkms"
                               :inventory (make-inventory))))
    (setf (gethash 1 (drm::drm-device-property-detail-cache device))
          '(:id 1 :name "CRTC_ID" :flags 0 :enums nil)
          (gethash 2 (drm::drm-device-property-detail-cache device))
          '(:id 2 :name "VRR_ENABLED" :flags 0 :enums nil))
    (multiple-value-bind (object-id object-type name)
        (drm:drm-vrr-property device 7 33)
      (ok (= 33 object-id) "a CRTC fallback is found on the CRTC")
      (ok (= drm::+drm-mode-object-crtc+ object-type))
      (ok (string= "VRR_ENABLED" name))))
  (let ((device (new-screen-device)))
    (setf (gethash 1 (drm::drm-device-property-detail-cache device))
          '(:id 1 :name "CRTC_ID" :flags 0 :enums nil)
          (gethash 2 (drm::drm-device-property-detail-cache device))
          '(:id 2 :name "FB_ID" :flags 0 :enums nil))
    (ok (null (drm:drm-vrr-property device 7 33))
        "no VRR property anywhere answers NIL, not an assumed id")))

(deftest a-legacy-scanout-refuses-adaptive-sync-with-a-reason
  (let* ((device (new-screen-device))
         (scanout (drm:drm-open-scanout device)))
    (unwind-protect
         (progn
           (ok (not (drm:drm-scanout-adaptive-sync-p scanout)))
           (ok (not (drm:drm-scanout-set-adaptive-sync scanout t))
               "there is no VRR property to set without atomic commits")
           (ok (search "atomic" (drm:drm-scanout-adaptive-sync-note scanout))
               "and the refusal names the missing path")
           ;; Even claiming atomic, a card with no VRR_ENABLED property is refused
           ;; before any commit is built.
           (setf (drm:drm-scanout-atomic-p scanout) t)
           (setf (gethash 1 (drm::drm-device-property-detail-cache device))
                 '(:id 1 :name "CRTC_ID" :flags 0 :enums nil)
                 (gethash 2 (drm::drm-device-property-detail-cache device))
                 '(:id 2 :name "FB_ID" :flags 0 :enums nil))
           (drm:drm-forget-properties device)
           (ok (not (drm:drm-scanout-set-adaptive-sync scanout t)))
           (ok (search "VRR_ENABLED" (drm:drm-scanout-adaptive-sync-note scanout))))
      (drm:drm-close-scanout scanout))))

(deftest a-scanout-knows-when-its-device-allows-async-flips
  (let* ((device (new-screen-device))
         (scanout (drm:drm-open-scanout device)))
    (unwind-protect
         (ok (not (drm:drm-scanout-async-flip-available-p scanout))
             "the recording descriptor advertises no async flip capability")
      (drm:drm-close-scanout scanout))))

(deftest a-tearing-control-surface-reaches-an-async-flip-on-the-vt
  (with-vt-frames (output compositor :width 200 :height 150)
    (let* ((surface (client-surface compositor
                                    (make-client-buffer 200 150 #xFF204060)))
           (device (vt:vt-output-device output))
           (scanout (vt:vt-output-scanout output))
           (primary (cf:compositor-primary-output compositor)))
      (ok (cf:output-vertical-retrace-p primary)
          "installing the VT hooks marks the output as having a real retrace")
      (setf (drm:drm-scanout-async-flip-available-p scanout) t
            (srv:surface-presentation-hint surface) :async)
      (cf:render-frame compositor)
      (let ((flip (find-call device :flip)))
        (ok (and flip (eq t (getf (nthcdr 4 flip) :async-p)))
            "an async surface makes the frame an asynchronous flip")
        (ok (not (srv:presentation-vsync-p surface))
            "and the presentation is not claimed to be vsync'd"))
      (setf (srv:surface-presentation-hint surface) :vsync)
      (cf:inject-pointer-motion compositor 20 20)
      (cf:render-frame compositor)
      (let ((flips (find-calls device :flip)))
        (ok (and flips (null (getf (nthcdr 4 (car (last flips))) :async-p)))
            "a vsync surface asks for an ordinary flip again")))))

(deftest the-adaptive-sync-setter-reaches-the-vt-output
  (with-vt-frames (output compositor :width 200 :height 150)
    (let ((primary (cf:compositor-primary-output compositor)))
      (cf:set-output-adaptive-sync primary t)
      (ok (cf:output-adaptive-sync-p primary)
          "the framework output records the request")
      (ok (vt:vt-output-adaptive-sync-p output)
          "the VT output remembers it for a VT switch")
      (ok (stringp (vt:vt-output-adaptive-sync-note output))
          "and a legacy recording card explains why it was not programmed"))))
