;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; linux-dmabuf tests: the parts that need no GPU and no socket.
;;;;
;;;; The whole path -- a real dma-buf from a real card, imported and drawn -- is
;;;; exercised by scripts/render-dmabuf-gate.lisp, because it needs a driver.  What is
;;;; testable anywhere is the decision making: which formats a renderer's answer
;;;; becomes once it is filtered to what this stack can draw, and whether a buffer is
;;;; drawable.  Those are the two places that cannot be allowed to drift, and a fake
;;;; renderer suffices to pin them.

(in-package #:cl-user)

(defpackage #:wayland.test.dmabuf
  (:use #:cl #:rove)
  (:local-nicknames (#:render #:cf.render)
                    (#:dmabuf #:cf.dmabuf)
                    (#:srv #:wayland.server)
                    (#:wc #:wayland.client)
                    (#:wire #:wayland.wire)
                    (#:reactor #:wayland.reactor)
                    (#:ffi #:wayland.ffi)
                    (#:wp #:wayland.protocol))
  (:documentation "Tests for linux-dmabuf's format filtering and buffer drawability."))

(in-package #:wayland.test.dmabuf)

;;; ---------------------------------------------------------------------------
;;; Renderers whose answers the test chooses
;;; ---------------------------------------------------------------------------

(defparameter *driver-formats* nil
  "The formats the fake renderer reports the driver can import, as (FOURCC MODIFIER
...) pairs.")

(defclass test-renderer (render:renderer)
  ()
  (:documentation "A renderer that takes its capability answers from this file."))

(defmethod render:renderer-dmabuf-formats ((renderer test-renderer))
  (declare (ignore renderer))
  *driver-formats*)

(defclass lame-renderer (render:renderer)
  ()
  (:documentation "A renderer with no import path at all -- the pixman situation."))

(defclass importing-renderer (test-renderer)
  ()
  (:documentation "A renderer whose import succeeds and rejects nothing."))

(defmethod render:dmabuf-buffer-import ((renderer importing-renderer) buffer)
  (let ((import (list :fake-import buffer)))
    (push (cons renderer import) (render:dmabuf-buffer-imports buffer))
    import))

(defun make-buffer (&key (width 64) (height 48) (fourcc #x34325258)
                         (planes '((0 . nil))) (opaque-p t))
  "Return a dmabuf-buffer resource that was never imported.

WIDTH, HEIGHT, FOURCC and OPAQUE-P describe the buffer.  PLANES supplies the number
of plane descriptors, each made with fd 3, offset 0, stride 256 and modifier 0; the
entries themselves are placeholders."
  (make-instance 'render:dmabuf-buffer
                 :client nil
                 :id 5
                 :interface (wp:resolve-interface "wl_buffer")
                 :width width
                 :height height
                 :fourcc fourcc
                 :planes (mapcar (lambda (entry)
                                   (declare (ignore entry))
                                   (render:make-dmabuf-plane 3 0 256 0))
                                 planes)
                 :opaque-p opaque-p))

;;; ---------------------------------------------------------------------------
;;; What gets advertised
;;; ---------------------------------------------------------------------------

(deftest supported-formats-are-the-intersection-with-what-we-draw
  (let ((*driver-formats* (list (list #x34325258 0 #x20000044051BA01) ; XR24, linear+tiled
                                (list #x3231564E 0)                  ; NV12: a texture program cannot
                                (list #x34324152))))                 ; RA24, no modifier list
    (let ((formats (dmabuf:supported-formats (make-instance 'test-renderer))))
      (ok (= 2 (length formats))
          "the driver's list minus the formats this renderer cannot draw")
      (ok (equal (list #x34325258 #x34324152) (mapcar #'car formats))
          "in the driver's order")
      (ok (equal (list 0 #x20000044051BA01) (cdr (first formats)))
          "every modifier the driver offered, untouched")
      (ok (equal (list dmabuf:+drm-format-mod-invalid+) (cdr (second formats)))
          "a format with no modifier is offered with MOD_INVALID, not dropped"))))

(deftest a-format-with-no-importable-modifier-is-not-the-same-as-absent
  (let ((*driver-formats* (list (list #x34325258))))
    (let ((formats (dmabuf:supported-formats (make-instance 'test-renderer))))
      (ok (= 1 (length formats)))
      (ok (equal (list dmabuf:+drm-format-mod-invalid+) (cdr (first formats)))))))

(deftest the-format-names-and-alpha-rule
  (ok (equal "XR24" (dmabuf:format-name #x34325258)))
  (ok (equal "AR24" (dmabuf:format-name #x34325241)))
  (ok (dmabuf:format-opaque-p #x34325258) "XRGB has no usable alpha")
  (ok (not (dmabuf:format-opaque-p #x34325241)) "ARGB is premultiplied, not opaque")
  (ok (equal "#x3231564E" (dmabuf:format-name #x3231564E))
      "an unknown format prints as its code, not as a crash"))

(deftest the-advertised-layouts-are-what-the-plane-will-scan
  ;; The client picks from what it is told.  card1 refused a Vulkan client's
  ;; XRGB8888-with-DCC buffer because that modifier was in the feedback (the renderer
  ;; can import it) but not in the plane's table (the scanout cannot show it).
  (let ((*driver-formats* (list (list #x34325258 0 #x20000044051BA01)  ; XR24: linear + DCC
                                (list #x34324152)                    ; RA24: no modifier list
                                (list #x34325241 0))))               ; AR24: linear only
    (let ((importable (dmabuf:supported-formats (make-instance 'test-renderer))))
      (ok (equal importable (dmabuf:scannable-formats importable nil))
          "with no screen described, the renderer's list is the honest answer")
      (let ((answer (dmabuf:scannable-formats
                     importable (list (cons #x34325258 (list 0))))))
        (multiple-value-bind (scrutinised honoured-p)
            (dmabuf:scannable-formats importable (list (cons #x34325258 (list 0))))
          (declare (ignore scrutinised))
          (ok honoured-p "the plane's table was honoured, so a tranche may say `scanout'"))
        (ok (= 1 (length answer)) "a format and a modifier both sides know survives")
        (ok (= #x34325258 (caar answer)))
        (ok (equal (list 0) (cdar answer))
            "and DCC -- importable but not scannable -- is not offered")
        (ok (null (assoc #x34324152 answer))
            "a format the plane never listed is not offered at all"))
      (let ((answer (dmabuf:scannable-formats
                     importable (list (cons #x34324152 (list 0 #x1234))))))
        (ok (equal (list 0 #x1234) (cdr (assoc #x34324152 answer)))
            "a format the renderer can import `whatever the tiling' gets the plane's list"))
      (let* ((log (make-string-output-stream))
             (srv:*log-level* :info)
             (srv:*log-stream* log)
             (answer (dmabuf:scannable-formats
                      importable (list (cons #x3231564E (list 0))))))
        (ok (equal importable answer)
            "nothing in common: the importable list, because no list is no client")
        (ok (search "direct scanout will decline" (get-output-stream-string log))
            "and the fallback says why it is a fallback")
        (multiple-value-bind (scrutinised honoured-p)
            (dmabuf:scannable-formats importable (list (cons #x3231564E (list 0))))
          (declare (ignore scrutinised))
          (ok (not honoured-p)
              "and nothing was scanned, so nothing may claim the scanout flag"))))))

(deftest a-layout-that-needs-more-than-one-plane-is-not-offered
  ;; The client's ADDFB2 was refused because its XRGB8888 buffer was DCC-RETILED --
  ;; three planes -- and the framebuffer path names one.  A layout the framebuffer path
  ;; cannot name is a promise the card cannot keep, so it is not advertised.
  (ok (= 1 (dmabuf:dmabuf-modifier-planes 0))
      "LINEAR describes one plane")
  (ok (= 1 (dmabuf:dmabuf-modifier-planes dmabuf:+drm-format-mod-invalid+))
      "MOD_INVALID describes one plane")
  (ok (= 1 (dmabuf:dmabuf-modifier-planes #x200000000401901))
      "an AMD modifier without DCC describes one plane (64K_S)")
  (ok (= 2 (dmabuf:dmabuf-modifier-planes #x200000000413901))
      "DCC needs its metadata surface")
  (ok (= 3 (dmabuf:dmabuf-modifier-planes #x200000440517901))
      "DCC_RETILE needs the pipe-aligned surface too -- the client's own choice")
  (ok (= 1 (dmabuf:dmabuf-modifier-planes #x100000000000001))
      "another vendor's modifier is taken at its word")
  (let ((*driver-formats* (list (list #x34325258 0 #x200000000401901 #x200000440517901))))
    (let ((importable (dmabuf:supported-formats (make-instance 'test-renderer))))
      (ok (equal (list 0 #x200000000401901 #x200000440517901)
                 (cdr (first importable)))
          "the renderer imports all three")
      (let ((answer (dmabuf:scannable-formats
                     importable
                     (list (cons #x34325258 (list 0 #x200000000401901
                                                 #x200000440517901))))))
        (ok (equal (list 0 #x200000000401901)
                   (sort (copy-list (cdr (first answer))) #'<))
            "the scanout is offered only what one framebuffer can name")))))

(deftest a-renderer-with-no-import-path-offers-no-global
  (let ((*driver-formats* (list (list #x34325258 0))))
    (ok (not (null (render:renderer-dmabuf-formats (make-instance 'test-renderer))))
        "sanity: the test renderer answers what the driver said"))
  (ok (null (render:renderer-dmabuf-p (make-instance 'lame-renderer)))
      "the default answer is no")
  (ok (null (dmabuf:add-dmabuf-global nil (make-instance 'lame-renderer)))
      "so there is no global to register (D72's first rule)"))

(deftest a-buffer-that-was-imported-keeps-the-descriptor-a-plane-needs
  ;; Closing the descriptor once EGL has imported it leaves the scanout path with
  ;; `drmPrimeFDToHandle: Bad file descriptor', which ends the session the first time a
  ;; dma-buf client covers the output.  The descriptors belong to the buffer.
  (let* ((path "/dev/null")
         (fd (sb-posix:open path (logior sb-posix:o-rdonly)))
         (dmabuf (make-instance 'dmabuf:dmabuf :client nil :id 9 :interface nil))
         (params (make-instance 'dmabuf:buffer-params :client nil :id 10 :interface nil))
         (plane (render:make-dmabuf-plane fd 0 256 0))
         (buffer (make-buffer :planes '((0 . nil)))))
    (unwind-protect
         (progn
           (setf (dmabuf::dmabuf-renderer dmabuf) (make-instance 'importing-renderer)
                 (dmabuf::buffer-params-owner params) dmabuf
                 (render:dmabuf-buffer-planes buffer) (list plane))
           (ok (dmabuf::import-buffer params buffer) "the renderer imported the buffer")
           (ok (= fd (render:dmabuf-plane-fd plane))
               "and the descriptor the plane will import is still open")
           (ok (handler-case (progn (sb-posix:fstat fd) t)
                 (error () nil))
               "genuinely open, not just a number")
           (srv:retain-buffer buffer)
           (setf (srv:resource-destroyed-p buffer) t)
           (dmabuf::destroy-dmabuf-buffer buffer)
           (ok (= fd (render:dmabuf-plane-fd plane))
               "the descriptor stays open while a surface still shows the buffer")
           (ok (srv:buffer-usable-p buffer)
               "and the destroyed buffer is still usable")
           (srv:unretain-buffer buffer)
           (ok (minusp (render:dmabuf-plane-fd plane))
               "the buffer closes it at its death, and only then"))
      (ignore-errors (sb-posix:close fd)))))

;;; ---------------------------------------------------------------------------
;;; Drawability
;;; ---------------------------------------------------------------------------

(deftest a-dmabuf-buffer-is-drawable-only-when-imported
  (let ((buffer (make-buffer)))
    (ok (= 64 (render:buffer-pixel-width buffer)))
    (ok (= 48 (render:buffer-pixel-height buffer)))
    (ok (render:buffer-opaque-p buffer))
    (ok (not (render:buffer-drawable-p buffer))
        "no import yet: there are no pixels to sample")
    (push (cons (make-instance 'test-renderer) :an-import)
          (render:dmabuf-buffer-imports buffer))
    (ok (render:buffer-drawable-p buffer))
    (setf (render:dmabuf-buffer-failed-p buffer) t)
    (ok (not (render:buffer-drawable-p buffer))
        "a buffer whose import was refused is not drawable, even with an entry")))

(deftest a-destroyed-dmabuf-buffer-a-surface-still-shows-stays-drawable
  (let ((buffer (make-buffer)))
    (push (cons (make-instance 'importing-renderer) :an-import)
          (render:dmabuf-buffer-imports buffer))
    (srv:retain-buffer buffer)
    (setf (srv:resource-destroyed-p buffer) t)
    (dmabuf::destroy-dmabuf-buffer buffer)
    (ok (srv:buffer-usable-p buffer)
        "a destroyed buffer that a surface still shows is usable")
    (ok (render:buffer-drawable-p buffer)
        "and drawable, so the scene item and the renderer agree")
    (ok (not (render:dmabuf-buffer-finished-p buffer)))
    (srv:unretain-buffer buffer)
    (ok (not (srv:buffer-usable-p buffer))
        "replacing the buffer finishes it")
    (ok (not (render:buffer-drawable-p buffer))
        "and the renderer's import is released with it")
    (ok (render:dmabuf-buffer-finished-p buffer))))

(deftest a-dmabuf-buffer-answers-the-buffer-generics
  (let ((buffer (make-buffer :fourcc #x34324152 :opaque-p nil)))
    (ok (not (render:buffer-opaque-p buffer))
        "ARGB: the client's alpha is what gets blended")))

(deftest the-reference-renderer-refuses-a-dmabuf
  (let ((target (render:make-target 8 8))
        (buffer (make-buffer :width 8 :height 8)))
    (unwind-protect
         (ok (signals (render:composite-buffer target buffer) 'error))
      (render:destroy-target target))))

;;; ---------------------------------------------------------------------------
;;; Feedback objects: the table, the devices and the tranches
;;; ---------------------------------------------------------------------------

(deftest a-table-record-is-sixteen-octets
  ;; The protocol XML says u32 format, four unused octets, u64 modifier, native
  ;; endianness.  A client copies these with memcpy, so a record that is 12 octets long
  ;; or that puts the modifier at 4 has the client reading somebody else's bytes.
  (let* ((pairs (list (cons #x34325258 0)
                      (cons #x34325258 #x200000000401901)))
         (octets (dmabuf:format-table-octets pairs)))
    (ok (= 32 (length octets)) "two pairs, two records")
    (ok (= #x34325258 (wire:load-u32 octets 0)) "the first record's format")
    (ok (= 0 (wire:load-u32 octets 4)) "the four unused octets are zero")
    (ok (= 0 (wire:load-u64 octets 8)) "the first record's modifier")
    (ok (= #x34325258 (wire:load-u32 octets 16)) "the second record's format")
    (ok (= #x200000000401901 (wire:load-u64 octets 24))
        "and its modifier, eight octets in")
    (ok (equal pairs (loop for offset from 0 below (length octets) by 16
                           collect (cons (wire:load-u32 octets offset)
                                         (wire:load-u64 octets (+ offset 8)))))
        "the table reads back as the pairs it was made from")))

(deftest a-device-argument-is-one-dev-t
  ;; `main_device' and `tranche_target_device' are arrays of sizeof(dev_t) bytes;
  ;; libwayland hands those bytes to a client that memcpy's them into a dev_t.
  (let ((octets (dmabuf:dev-t-octets 57857)))
    (ok (= dmabuf:+dmabuf-dev-t-size+ (length octets))
        "eight octets on this platform, which is sizeof(dev_t)")
    (ok (= 57857 (wire:load-u64 octets 0))
        "and it is the kernel's own number, not a hash of the path")))

(deftest the-preferred-tranche-is-the-plane-and-the-fallback-is-the-sampler
  ;; The order is the promise: the first tranche says "a buffer from here can go straight
  ;; to this plane", and it names the plane's device.  The second names the render node
  ;; and the renderer's wider list -- importable, not necessarily scannable -- and
  ;; carries no flag, because it makes no scanout promise.
  (let* ((importable (list (list #x34325258 0 #x200000000401901 #x200000440517901)
                           (list #x34324152 0)))
         (scanout (list (cons #x34325258 (list 0 #x200000000401901))))
         (main-device 57984)
         (scanout-device 57857))
    (multiple-value-bind (formats scannable table octets tranches device)
        (dmabuf:dmabuf-advertisement importable scanout scanout-device main-device)
      (ok (= main-device device) "the event names the sampling device")
      (ok (equal (list (cons #x34325258 (list 0 #x200000000401901 #x200000440517901))
                       (cons #x34324152 (list 0)))
                 formats)
          "every pair a client may hand back is in the union, preferred ones first")
      (ok (equal (list (cons #x34325258 (list 0 #x200000000401901))) scannable)
          "the scanout list stays the plane's own")
      (ok (equal (list (cons #x34325258 0)
                       (cons #x34325258 #x200000000401901)
                       (cons #x34325258 #x200000440517901)
                       (cons #x34324152 0))
                 table)
          "the table is the union, one record per pair")
      (ok (= (* 4 dmabuf:+dmabuf-format-table-entry-size+) (length octets))
          "four pairs, four records")
      (ok (= 2 (length tranches)) "two tranches, in preference order")
      (destructuring-bind (preferred fallback) tranches
        (ok (= scanout-device (getf preferred :device))
            "the first tranche belongs to the plane")
        (ok (= dmabuf:+dmabuf-tranche-flag-scanout+ (getf preferred :flags))
            "and says a buffer from it may be scanned")
        (ok (equal '(0 1) (getf preferred :indices))
            "with the plane's pairs, by table index")
        (ok (= main-device (getf fallback :device))
            "the second belongs to the device buffers are sampled on")
        (ok (= 0 (getf fallback :flags))
            "and promises no scanout")
        (ok (equal '(2 3) (getf fallback :indices))
            "only the pairs the plane cannot take")))))

(deftest a-tranche-without-a-plane-does-not-claim-scanout
  ;; The nested and headless backends have a renderer and no plane.  One tranche, no
  ;; flag: what a client allocates can be imported, and nothing says it will be scanned.
  (let ((importable (list (list #x34325258 0))))
    (multiple-value-bind (formats scannable table octets tranches device)
        (dmabuf:dmabuf-advertisement importable nil nil 57984)
      (declare (ignore scannable table octets))
      (ok (= 57984 device))
      (ok (equal (list (cons #x34325258 (list 0))) formats))
      (ok (= 1 (length tranches)))
      (ok (= 0 (getf (first tranches) :flags)))
      (ok (= 57984 (getf (first tranches) :device)))
      (ok (equal '(0) (getf (first tranches) :indices))))))

(deftest a-scanout-flag-needs-a-plane-that-honoured-its-table
  ;; An intersection empty enough to fall back to the importable list is not a promise
  ;; that those layouts scan; the tranche says so by carrying no flag.
  (let* ((importable (list (list #x34325258 0)))
         (scanout (list (cons #x34325258 (list #x200000440517901)))))
    (multiple-value-bind (formats scannable table octets tranches device)
        (dmabuf:dmabuf-advertisement importable scanout 57857 57857)
      (declare (ignore formats scannable table octets))
      (ok (= 57857 device))
      (ok (= 1 (length tranches)) "one tranche, because the wider list is all of it")
      (ok (= 0 (getf (first tranches) :flags)) "and it carries no scanout flag"))))

;;; ---------------------------------------------------------------------------
;;; A session with a dma-buf global, over a real socket
;;; ---------------------------------------------------------------------------
;;
;; The events a client is sent depend on the version it bound, and the table crosses as a
;; descriptor: neither is testable without a client.  This is the smallest loopback in the
;; suite (tests/unit/server.lisp is the large one): one socket, one timer that gives the
;; server a cycle whenever the client's reactor runs, and a client that does the asking.

(defmethod render:renderer-dmabuf-p ((renderer importing-renderer))
  (declare (ignore renderer))
  t)

(defvar *directory-counter* 0)

(defun make-test-directory ()
  "Return a private directory to put a socket in, the way $XDG_RUNTIME_DIR is private."
  (let ((path (format nil "/tmp/cl-wayland-dmabuf-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defun clean-test-directory (directory)
  (handler-case (uiop:delete-empty-directory directory)
    (error () nil)))

(defmacro with-dmabuf-display ((display &key main-device scanout-device scanout-formats
                                             formats) &body body)
  "Run BODY against a fresh DISPLAY whose only global is zwp_linux_dmabuf_v1.

MAIN-DEVICE, SCANOUT-DEVICE, SCANOUT-FORMATS and FORMATS are handed to
DMABUF:ADD-DMABUF-GLOBAL; FORMATS defaults to *DRIVER-FORMATS*.  The display is closed
and its runtime directory removed after BODY."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (,display nil)
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((*driver-formats* (or ,formats *driver-formats*)))
              (setf ,display (srv:make-display :display-name "test-0"
                                               :runtime-dir ,directory))
              (dmabuf:add-dmabuf-global ,display (make-instance 'importing-renderer)
                                        :scanout-formats ,scanout-formats
                                        :main-device ,main-device
                                        :scanout-device ,scanout-device)
              (locally ,@body))
         (when ,display (srv:close-display ,display))
         (clean-test-directory ,directory)))))

(defmacro with-dmabuf-loopback ((client display) &body body)
  "Run BODY with CLIENT connected to DISPLAY, which is pumped from CLIENT's reactor.

A repeating timer runs one server cycle each time the client's reactor turns, so a
roundtrip in BODY can complete.  The timer is cancelled and the client disconnected
afterwards; BODY's value is returned."
  (let ((reactor (gensym "REACTOR")) (timer (gensym "TIMER")))
    `(let* ((,client (wc:connect :path (srv:display-socket-path ,display)))
            (,reactor (wc:display-reactor ,client))
            (,timer (reactor:add-timer
                     ,reactor 0.001
                     (lambda (timer)
                       (declare (ignore timer))
                       (srv:run-once ,display :timeout 0))
                     :repeat 0.001)))
       (unwind-protect (locally ,@body)
         (reactor:cancel-timer ,reactor ,timer)
         (wc:disconnect ,client)))))

(defun bind-factory (client display &key (version 5))
  "Return the zwp_linux_dmabuf_v1 proxy at VERSION, bound after the registry's list
has arrived."
  (let* ((registry (wc:wl-display.get-registry client))
         (globals '()))
    (push (lambda (event &rest arguments)
            (when (eq event :global) (push arguments globals)))
          (wc:proxy-hooks registry))
    (wc:roundtrip client)
    (values (wc:wl-registry.bind registry 1 "zwp_linux_dmabuf_v1" version)
            (reverse globals))))

(deftest a-five-client-is-sent-feedback-and-never-the-deprecated-events
  ;; v4 deprecated `format' and `modifier': a compositor must not send them, so a client
  ;; that can ask is told the table, the device and the tranches instead, exactly once.
  (with-dmabuf-display (display
                        :main-device 57984
                        :scanout-device 57857
                        :scanout-formats (list (cons #x34325258 (list 0
                                                                  #x200000000401901)))
                        :formats (list (list #x34325258 0
                                             #x200000000401901
                                             #x200000440517901)
                                       (list #x34324152 0)))
    (with-dmabuf-loopback (client display)
      (multiple-value-bind (factory globals)
          (bind-factory client display :version 5)
        (ok (equal '(("zwp_linux_dmabuf_v1" 5)) (mapcar #'cdr globals))
            "the registry offers version 5, not 3")
        (let ((deprecated '()))
          (push (lambda (event &rest arguments)
                  (declare (ignore arguments))
                  (push event deprecated))
                (wc:proxy-hooks factory))
          (let ((feedback (wc:zwp-linux-dmabuf-v1.get-default-feedback factory)))
            (ok (wc:roundtrip client))
            (ok (null deprecated)
                "a v5 client hears no format or modifier event")
            (ok (wc:feedback-done-p feedback)
                "the parameters ended with done, exactly once")
            (ok (= 1 (wc:feedback-done-count feedback)))
            (ok (= 57984 (wc:feedback-main-device feedback))
                "main_device is the render node's dev_t")
            (ok (= 64 (wc:feedback-table-size feedback))
                "four pairs, four 16-octet records")
            (ok (equal '((#x34325258 . 0)
                         (#x34325258 . #x200000000401901)
                         (#x34325258 . #x200000440517901)
                         (#x34324152 . 0))
                       (wc:feedback-table feedback))
                "the table the client maps is the one the compositor described")
            (let ((tranches (reverse (wc:feedback-tranches feedback))))
              (ok (= 2 (length tranches)) "two preference tranches")
              (ok (= 57857 (getf (first tranches) :device))
                  "the preferred one is the plane's device")
              (ok (= dmabuf:+dmabuf-tranche-flag-scanout+ (getf (first tranches) :flags)))
              (ok (equal '((#x34325258 . 0) (#x34325258 . #x200000000401901))
                         (getf (first tranches) :formats))
                  "with the plane's pairs, resolved through the table")
              (ok (= 57984 (getf (second tranches) :device))
                  "the fallback is the sampling device")
              (ok (= 0 (getf (second tranches) :flags)))
              (ok (equal '((#x34325258 . #x200000440517901) (#x34324152 . 0))
                         (getf (second tranches) :formats))
                  "and carries only the layouts the plane cannot scan"))
            (wc:zwp-linux-dmabuf-feedback-v1.destroy feedback)
            (ok (wc:roundtrip client) "the feedback object can be destroyed")))))))

(deftest a-three-client-is-told-the-same-list-with-the-old-events
  ;; Below 4 the two events are all there is, so the list narrows to the plane's -- the
  ;; same promise, said in the only words a v3 client understands.
  (with-dmabuf-display (display
                        :main-device 57984
                        :scanout-device 57857
                        :scanout-formats (list (cons #x34325258 (list 0)))
                        :formats (list (list #x34325258 0 #x200000440517901)
                                       (list #x34324152 0)))
    (with-dmabuf-loopback (client display)
      (multiple-value-bind (factory globals)
          (bind-factory client display :version 3)
        (ok (equal '(("zwp_linux_dmabuf_v1" 5)) (mapcar #'cdr globals))
            "the session can name a device, so the global is offered at 5")
        (ok (= 3 (wc:proxy-version factory))
            "and this client asked for 3, which is what it gets")
        (let ((events '()))
          (push (lambda (event &rest arguments)
                  (push (cons event arguments) events))
                (wc:proxy-hooks factory))
          (ok (wc:roundtrip client))
          (ok (equal '((:format #x34325258)
                       (:modifier #x34325258 0 0))
                     (reverse events))
              "one format, one advertised pair -- and the wider list is not in it"))))))

(deftest a-session-that-cannot-name-a-device-offers-no-feedback
  ;; `main_device' is not optional before v6, and a made-up dev_t would be a promise a
  ;; client acts on.  A surfaceless session therefore advertises 3.
  (with-dmabuf-display (display :formats (list (list #x34325258 0)))
    (with-dmabuf-loopback (client display)
      (multiple-value-bind (factory globals)
          (bind-factory client display :version 3)
        (ok (equal '(("zwp_linux_dmabuf_v1" 3)) (mapcar #'cdr globals))
            "the session cannot name a device, so it advertises 3")
        (ok (= 3 (wc:proxy-version factory)))))))

(deftest a-modifier-the-client-was-never-offered-is-refused
  ;; Since v4 the pair, not the format, is the promise: `add' raises invalid_format for a
  ;; layout that was not advertised.  At 5 the client has the table, so it can know
  ;; better; at 3 it never saw one, and the format alone is what it was told.
  (with-dmabuf-display (display
                        :main-device 57984
                        :scanout-device 57857
                        :scanout-formats (list (cons #x34325258 (list 0)))
                        :formats (list (list #x34325258 0)))
    (with-dmabuf-loopback (client display)
      (multiple-value-bind (factory globals)
          (bind-factory client display :version 5)
        (declare (ignore globals))
        (let* ((params (wc:zwp-linux-dmabuf-v1.create-params factory))
               (fd (ffi:memfd-create "cl-wayland-dmabuf-test")))
          (unwind-protect
               (progn
                 (ffi:set-file-size fd 65536)
                 (wc:zwp-linux-buffer-params-v1.add params fd 0 0 512 #x0 #x1234)
                 (ok (signals (progn
                                (wc:zwp-linux-buffer-params-v1.create-immed
                                 params 16 16 #x34325258 0)
                                (wc:roundtrip client))
                              'wc:display-error)
                     "an unadvertised modifier is invalid_format, not an import attempt"))
            (ignore-errors (ffi:close-fd fd))))))))

(deftest an-advertised-pair-is-imported
  ;; The other side of the same check: the pair the plane listed is not refused, and the
  ;; buffer reaches the renderer.
  (with-dmabuf-display (display
                        :main-device 57984
                        :scanout-device 57857
                        :scanout-formats (list (cons #x34325258 (list 0)))
                        :formats (list (list #x34325258 0)))
    (with-dmabuf-loopback (client display)
      (multiple-value-bind (factory globals)
          (bind-factory client display :version 5)
        (declare (ignore globals))
        (let* ((params (wc:zwp-linux-dmabuf-v1.create-params factory))
               (fd (ffi:memfd-create "cl-wayland-dmabuf-test")))
          (unwind-protect
               (progn
                 (ffi:set-file-size fd 65536)
                 (wc:zwp-linux-buffer-params-v1.add params fd 0 0 512 #x0 #x0)
                 (let ((buffer (wc:zwp-linux-buffer-params-v1.create-immed
                                params 16 16 #x34325258 0)))
                   (ok buffer "create_immed answered with a buffer")
                   (ok (wc:roundtrip client) "and the connection is still healthy")
                   (ok (not (wc:buffer-params-failed-p params)))) )
            (ignore-errors (ffi:close-fd fd))))))))
