;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; wlr-screencopy: the frame's buffer events, the copy into a client's shm
;;;; buffer, the errors, and the pixels.
;;;;
;;;; A headless compositor is the fixture.  A white 2x2 window at a known place
;;;; over a coloured background means what the copy wrote can be read back out of
;;;; the client's own mapping and compared with the frame the compositor drew.
;;;;
;;;; Two kinds of client appear here.  The raw ones write messages by hand, which
;;;; is how a test asks for a region that clips away or copies twice; the
;;;; library client uses wayland.client, which is what a real tool does.

(in-package #:cl-user)

(defpackage #:wayland.test.screencopy
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:cf #:cf)
                    (#:wc #:wayland.client)
                    (#:wire #:wayland.wire)
                    (#:ffi #:wayland.ffi))
  (:import-from #:wayland.test.server
                #:run-server
                #:raw-connect
                #:send-message
                #:send-bind
                #:send-get-registry
                #:read-events
                #:error-reply
                #:server-object
                #:make-client-pool)
  (:documentation
   "Tests for wlr-screencopy: buffer events, copy, errors, regions and pixels."))

(in-package #:wayland.test.screencopy)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)

(defun make-test-directory ()
  "A private runtime directory for a compositor fixture."
  (let ((path (format nil "/tmp/cl-wayland-screencopy-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-screencopy-compositor ((compositor &key (width 16) (height 12)
                                                        (scale 1)
                                                        (background #xFF000000))
                                      &body body)
  "A headless compositor on a private socket, and a quiet server."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width ,width :height ,height :scale ,scale
                                :background ,background
                                :display-name "screencopy-test-0"
                                :runtime-dir ,directory)))
              ;; The pointer arrow sits at the origin and would be the first pixel
              ;; every test reads; the capture tests want the compositor's own
              ;; content.
              (setf (cf:compositor-cursor-visible-p ,compositor) nil)
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun global-named (display interface)
  "The GLOBAL DISPLAY advertises for INTERFACE, or NIL."
  (find interface (srv:display-globals display)
        :key #'srv:global-interface :test #'string=))

(defun bind-screencopy (display socket &key (compositor-id 30) (shm-id 33)
                                              (output-id 34) (manager-id 7)
                                              (manager-version 3))
  "Bind wl_compositor, wl_shm, wl_output and the capture manager on SOCKET."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)
  (send-bind socket 2 (srv:global-name (global-named display "wl_compositor"))
             "wl_compositor" 1 compositor-id)
  (send-bind socket 2 (srv:global-name (global-named display "wl_shm"))
             "wl_shm" 1 shm-id)
  (send-bind socket 2 (srv:global-name (global-named display "wl_output"))
             "wl_output" 4 output-id)
  (send-bind socket 2
             (srv:global-name (global-named display "zwlr_screencopy_manager_v1"))
             "zwlr_screencopy_manager_v1" manager-version manager-id)
  (run-server display)
  (read-events socket))

(defun capture-output (display socket &key (frame-id 40) (output-id 34)
                                          (manager-id 7) (overlay-cursor 0))
  "zwlr_screencopy_manager_v1.capture_output (opcode 0); return the events after it."
  (send-message socket manager-id 0
                (lambda (buffer)
                  (wire:put-new-id buffer frame-id)
                  (wire:put-int buffer overlay-cursor)
                  (wire:put-object buffer output-id)))
  (run-server display)
  (read-events socket))

(defun capture-region (display socket x y width height
                       &key (frame-id 41) (output-id 34) (manager-id 7)
                            (overlay-cursor 0))
  "capture_output_region (opcode 1); return the events after it."
  (send-message socket manager-id 1
                (lambda (buffer)
                  (wire:put-new-id buffer frame-id)
                  (wire:put-int buffer overlay-cursor)
                  (wire:put-object buffer output-id)
                  (wire:put-int buffer x)
                  (wire:put-int buffer y)
                  (wire:put-int buffer width)
                  (wire:put-int buffer height)))
  (run-server display)
  (read-events socket))

(defun send-copy (display socket &key (frame-id 40) (buffer-id 21)
                                    (opcode 0))
  "zwlr_screencopy_frame_v1.copy (opcode 0) or copy_with_damage (2)."
  (send-message socket frame-id opcode
                (lambda (buffer) (wire:put-object buffer buffer-id)))
  (run-server display))

(defun messages-on (events object-id &optional opcode)
  "The messages in EVENTS that arrived on OBJECT-ID, optionally only OPCODE."
  (remove-if-not (lambda (event)
                   (and (= object-id (first event))
                        (or (null opcode) (= opcode (second event)))))
                 events))

(defun make-pool (display socket width height
                  &key (pool-id 20) (buffer-id 21) (shm-id 33)
                       (format srv:+wl-shm-format-argb8888+))
  "Announce a solid black WIDTH x HEIGHT pool and a buffer cut from it.

Returns (values FD SIZE) so the test can map the file itself and read what the
compositor wrote, exactly as a real client would."
  (multiple-value-bind (fd size) (make-client-pool width height #xFF000000)
    (send-message socket shm-id 0
                  (lambda (buffer)
                    (wire:put-new-id buffer pool-id)
                    (wire:put-fd buffer fd)
                    (wire:put-int buffer size)))
    (run-server display)
    (send-message socket pool-id 0
                  (lambda (buffer)
                    (wire:put-new-id buffer buffer-id)
                    (wire:put-int buffer 0)
                    (wire:put-int buffer width)
                    (wire:put-int buffer height)
                    (wire:put-int buffer (* 4 width))
                    (wire:put-uint buffer format)))
    (run-server display)
    (values fd size)))

(defun pooled-pixels (fd size width height)
  "The file behind FD as little-endian ARGB8888 octets, packed row by row."
  (let ((mapping (ffi:map-file fd size
                               :protection (logior ffi:+prot-read+
                                                   ffi:+prot-write+)))
        (octets (make-array (* 4 width height)
                            :element-type '(unsigned-byte 8))))
    (unwind-protect
         (replace octets (ffi:mapped-octets mapping 0 (length octets)))
      (ffi:unmap-file mapping size))
    octets))

(defun pixel (octets width x y)
  "The premultiplied 0xAARRGGBB pixel at (X, Y) of packed ARGB8888 OCTETS."
  (let ((offset (* 4 (+ (* y width) x))))
    (logior (ash (aref octets (+ offset 3)) 24)
            (ash (aref octets (+ offset 2)) 16)
            (ash (aref octets (+ offset 1)) 8)
            (aref octets offset))))

(defun map-foreground (display socket &key (surface-id 31) (compositor-id 30)
                                        (pool-id 22) (buffer-id 23)
                                        (x 4) (y 3))
  "Attach a 2x2 white buffer at (X, Y) and map it, so the frame has content.

The surface is small and in front of the background, which is what a capture
needs to prove it copied the composited frame and not its own cleared colour."
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (multiple-value-bind (fd size) (make-client-pool 2 2 #xFFFFFFFF)
    (unwind-protect
         (progn
           (send-message socket 33 0
                         (lambda (buffer)
                           (wire:put-new-id buffer pool-id)
                           (wire:put-fd buffer fd)
                           (wire:put-int buffer size)))
           (run-server display)
           (send-message socket pool-id 0
                         (lambda (buffer)
                           (wire:put-new-id buffer buffer-id)
                           (wire:put-int buffer 0)
                           (wire:put-int buffer 2)
                           (wire:put-int buffer 2)
                           (wire:put-int buffer 8)
                           (wire:put-uint buffer srv:+wl-shm-format-argb8888+)))
           (run-server display))
      (ffi:close-fd fd)))
  (send-message socket surface-id 1
                (lambda (buffer)
                  (wire:put-object buffer buffer-id)
                  (wire:put-int buffer x)
                  (wire:put-int buffer y)))
  (send-message socket surface-id 6 nil)
  (run-server display)
  (read-events socket))

;;; ---------------------------------------------------------------------------
;;; The buffer event
;;; ---------------------------------------------------------------------------

(deftest a-frame-announces-the-buffer-it-needs
  (with-screencopy-compositor (compositor :width 16 :height 12)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-screencopy display socket)
             (let ((events (capture-output display socket)))
               (ok (= 2 (length events)) "one buffer event and buffer_done")
               (destructuring-bind ((id1 op1 reader1) (id2 op2 reader2)) events
                 (ok (= 40 id1) "the events arrive on the frame the client made")
                 (ok (= 0 op1) "buffer is opcode 0")
                 (ok (= srv:+wl-shm-format-argb8888+ (wire:read-uint reader1)))
                 (ok (= 16 (wire:read-uint reader1)))
                 (ok (= 12 (wire:read-uint reader1)))
                 (ok (= 64 (wire:read-uint reader1)) "stride is four octets a pixel")
                 (ok (= 40 id2))
                 (ok (= 6 op2) "buffer_done is opcode 6")))
             (ok (typep (server-object display 40) 'srv:zwlr-screencopy-frame-v1))
             (ok (= 16 (srv:zwlr-screencopy-frame-v1-buffer-width
                        (server-object display 40))))
             (ok (= 12 (srv:zwlr-screencopy-frame-v1-buffer-height
                        (server-object display 40))))
             (ok (equal '(0 0 16 12)
                        (srv:zwlr-screencopy-frame-v1-region
                         (server-object display 40)))))
        (ffi:close-fd socket)))))

(deftest a-version-one-frame-has-no-buffer-done
  (with-screencopy-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-screencopy display socket :manager-version 1)
             (let ((events (capture-output display socket)))
               (ok (= 1 (length events)) "v1 promises only the buffer event")
               (ok (= 0 (second (first events))))
               (ok (= 1 (srv:resource-version (server-object display 40)))
                   "the frame speaks the manager's version")))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Copying
;;; ---------------------------------------------------------------------------

(deftest a-copy-writes-the-composited-frame-and-answers-ready
  (with-screencopy-compositor (compositor :width 16 :height 12
                                          :background #xFF102030)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-screencopy display socket)
             (map-foreground display socket :x 4 :y 3)
             (capture-output display socket)
             (multiple-value-bind (fd size) (make-pool display socket 16 12)
               (unwind-protect
                    (progn
                      (send-copy display socket)
                      (let ((events (read-events socket)))
                        (ok (= 2 (length events)) "flags then ready")
                        (destructuring-bind ((id1 op1 reader1) (id2 op2 reader2))
                            events
                          (ok (= 40 id1))
                          (ok (= 1 op1) "flags is opcode 1")
                          (ok (= 0 (wire:read-uint reader1)) "no y_invert")
                          (ok (= 40 id2))
                          (ok (= 2 op2) "ready is opcode 2")
                          (let ((seconds (logior (ash (wire:read-uint reader2) 32)
                                                 (wire:read-uint reader2)))
                                (nanoseconds (wire:read-uint reader2)))
                            (ok (plusp seconds) "a CLOCK_MONOTONIC timestamp")
                            (ok (< nanoseconds 1000000000)))))
                      (let ((octets (pooled-pixels fd size 16 12)))
                        (ok (= #xFF102030 (pixel octets 16 0 0))
                            "the background was copied")
                        (ok (= #xFFFFFFFF (pixel octets 16 4 3))
                            "the window's first pixel was copied")
                        (ok (= #xFFFFFFFF (pixel octets 16 5 4))
                            "and its last")
                        (ok (= #xFF102030 (pixel octets 16 6 5))
                            "but not the rest of it"))
                      (ok (eq :done
                              (srv:zwlr-screencopy-frame-v1-state
                               (server-object display 40)))))
                 (ffi:close-fd fd))))
        (ffi:close-fd socket)))))

(deftest a-region-is-clipped-to-the-output-and-copied-where-it-belongs
  (with-screencopy-compositor (compositor :width 16 :height 12
                                          :background #xFF102030)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-screencopy display socket)
             (map-foreground display socket :x 4 :y 3)
             ;; A region that runs off the right and bottom edges: the clip is
             ;; the output, so the buffer is 12x9 of the 16x12 frame.
             (let ((events (capture-region display socket 4 3 100 100)))
               (ok (= 2 (length events)))
               (destructuring-bind ((id1 op1 reader1) (id2 op2 reader2)) events
                 (declare (ignore id2 op2 reader2))
                 (ok (= 41 id1))
                 (ok (= 0 op1))
                 (ok (= srv:+wl-shm-format-argb8888+ (wire:read-uint reader1)))
                 (ok (= 12 (wire:read-uint reader1)) "16 minus the region's x")
                 (ok (= 9 (wire:read-uint reader1)) "12 minus the region's y")))
             (multiple-value-bind (fd size) (make-pool display socket 12 9)
               (unwind-protect
                    (progn
                      (send-copy display socket :frame-id 41)
                      (ok (= 2 (length (read-events socket))))
                      (let ((octets (pooled-pixels fd size 12 9)))
                        (ok (= #xFFFFFFFF (pixel octets 12 0 0))
                            "the region starts at the window's corner")
                        (ok (= #xFFFFFFFF (pixel octets 12 1 1))
                            "both of the window's pixels are inside it")
                        (ok (= #xFF102030 (pixel octets 12 2 0))
                            "and the background is where the window is not")))
                 (ffi:close-fd fd))))
        (ffi:close-fd socket)))))

(deftest a-region-that-clips-away-fails
  (with-screencopy-compositor (compositor :width 16 :height 12)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-screencopy display socket)
             (let ((events (capture-region display socket 20 3 4 4)))
               (ok (= 1 (length events)) "one failed event and no buffer shape")
               (ok (= 3 (second (first events))) "failed is opcode 3")
               (ok (eq :failed
                       (srv:zwlr-screencopy-frame-v1-state
                        (server-object display 41)))))
             (let ((events (capture-region display socket 4 3 0 4
                                           :frame-id 42)))
               (ok (= 1 (length events)) "a zero width is nothing to copy")
               (ok (= 3 (second (first events))))))
        (ffi:close-fd socket)))))

(deftest copy-with-damage-reports-the-whole-frame
  (with-screencopy-compositor (compositor :width 16 :height 12)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-screencopy display socket)
             (capture-output display socket)
             (multiple-value-bind (fd size) (make-pool display socket 16 12)
               (unwind-protect
                    (progn
                      (send-copy display socket :opcode 2)
                      (let ((events (read-events socket)))
                        (ok (= 3 (length events)) "flags, damage and ready")
                        (ok (= 1 (second (first events))))
                        (ok (= 4 (second (second events)))
                            "damage is opcode 4")
                        (destructuring-bind (id op reader) (second events)
                          (declare (ignore id op))
                          (ok (= 0 (wire:read-uint reader)))
                          (ok (= 0 (wire:read-uint reader)))
                          (ok (= 16 (wire:read-uint reader)))
                          (ok (= 12 (wire:read-uint reader))))
                        (ok (= 2 (second (third events))))))
                 (ffi:close-fd fd))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; The errors
;;; ---------------------------------------------------------------------------

(defun screencopy-attempt (display socket buffer-width buffer-height buffer-stride
                           &key (format srv:+wl-shm-format-argb8888+)
                                (copies 1))
  "Capture an output and copy a buffer of the given shape COPIES times.

Returns the wl_display.error messages in what followed the last copy, which is
what the caller asserts on: a second copy is already_used, and a wrong shape is
invalid_buffer."
  (bind-screencopy display socket)
  (capture-output display socket)
  (multiple-value-bind (fd size) (make-client-pool buffer-width buffer-height
                                                   #xFF000000)
    (declare (ignore size))
    (unwind-protect
         (progn
           (send-message socket 33 0
                         (lambda (buffer)
                           (wire:put-new-id buffer 20)
                           (wire:put-fd buffer fd)
                           (wire:put-int buffer (* buffer-stride buffer-height))))
           (run-server display)
           (send-message socket 20 0
                         (lambda (buffer)
                           (wire:put-new-id buffer 21)
                           (wire:put-int buffer 0)
                           (wire:put-int buffer buffer-width)
                           (wire:put-int buffer buffer-height)
                           (wire:put-int buffer buffer-stride)
                           (wire:put-uint buffer format)))
           (run-server display)
           (dotimes (index copies)
             (send-copy display socket)
             (let ((events (read-events socket)))
               (when (= (1+ index) copies)
                 (return (remove-if-not
                          (lambda (event)
                            (and (= 1 (first event)) (= 0 (second event))))
                          events))))))
      (ffi:close-fd fd))))

(deftest a-buffer-of-the-wrong-shape-is-refused
  (with-screencopy-compositor (compositor :width 16 :height 12)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (destructuring-bind (object-id code message)
                 (error-reply (screencopy-attempt display socket 8 12 32))
               (declare (ignore message))
               (ok (= 40 object-id) "the error names the frame")
               (ok (= srv:+zwlr-screencopy-frame-v1-error-invalid-buffer+ code)
                   "invalid_buffer"))
             (let ((socket (raw-connect display)))
               (unwind-protect
                    (destructuring-bind (object-id code message)
                        (error-reply (screencopy-attempt display socket 16 8 64))
                      (declare (ignore message))
                      (ok (= 40 object-id))
                      (ok (= srv:+zwlr-screencopy-frame-v1-error-invalid-buffer+ code)
                          "a shorter buffer than the frame"))
                 (ffi:close-fd socket))))
        (ffi:close-fd socket)))))

(deftest a-second-copy-on-one-frame-is-already-used
  (with-screencopy-compositor (compositor :width 16 :height 12)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (destructuring-bind (object-id code message)
               (error-reply (screencopy-attempt display socket 16 12 64
                                                :copies 2))
             (declare (ignore message))
             (ok (= 40 object-id))
             (ok (= srv:+zwlr-screencopy-frame-v1-error-already-used+ code)
                 "already_used"))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Lifetime
;;; ---------------------------------------------------------------------------

(deftest a-destroyed-manager-leaves-its-frames-usable
  (with-screencopy-compositor (compositor :width 16 :height 12
                                          :background #xFF203040)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-screencopy display socket)
             (capture-output display socket)
             (send-message socket 7 2 nil)          ; manager.destroy
             (run-server display)
             (read-events socket)
             (ok (null (server-object display 7))
                 "the manager's id is gone from the client's table")
             (multiple-value-bind (fd size) (make-pool display socket 16 12)
               (unwind-protect
                    (progn
                      (send-copy display socket)
                      (ok (= 2 (length (read-events socket)))
                          "the frame still copies")
                      (ok (= #xFF203040 (pixel (pooled-pixels fd size 16 12) 16 0 0))))
                 (ffi:close-fd fd)))
             (send-message socket 40 1 nil)         ; frame.destroy
             (run-server display)
             (let ((events (read-events socket)))
               (ok (some (lambda (event)
                           (and (= 1 (first event)) (= 1 (second event))
                                (= 40 (wire:read-uint (third event)))))
                         events)
                   "the frame's id is released")))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; A compositor that cannot capture an output
;;; ---------------------------------------------------------------------------

(deftest a-second-output-is-captured-from-its-own-frame
  (with-screencopy-compositor (compositor :width 16 :height 12
                                          :background #xFF203040)
    (let* ((display (cf:compositor-display compositor))
           ;; A second output beside the first, smaller, so the frame the capture
           ;; comes back with can only be that output's.
           (second (cf:make-headless-output compositor :name "SECOND-1"
                                            :x 16 :y 0 :width 8 :height 6))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-screencopy display socket)
             (send-bind socket 2 (srv:global-name (cf:output-global second))
                        "wl_output" 4 35)
             (run-server display)
             (read-events socket)
             (let ((events (capture-output display socket :output-id 35)))
               (ok (= 2 (length events)) "a buffer event and buffer_done")
               (destructuring-bind ((id1 op1 reader1) (id2 op2 reader2)) events
                 (declare (ignore reader2))
                 (ok (= 40 id1))
                 (ok (= 0 op1) "buffer")
                 (ok (= srv:+wl-shm-format-argb8888+ (wire:read-uint reader1)))
                 (ok (= 8 (wire:read-uint reader1))
                     "the second output's own width")
                 (ok (= 6 (wire:read-uint reader1))
                     "and its own height")
                 (ok (= 32 (wire:read-uint reader1)) "stride")
                 (ok (= 6 op2) "buffer_done ends the list at version 3")))
             (multiple-value-bind (fd size) (make-pool display socket 8 6)
               (unwind-protect
                    (progn
                      (send-copy display socket)
                      (ok (= 2 (length (read-events socket)))
                          "the frame copies")
                      (ok (= #xFF203040 (pixel (pooled-pixels fd size 8 6) 8 0 0))
                          "and the pixels are the second output's"))
                 (ffi:close-fd fd))))
        (ffi:close-fd socket)))))

(deftest an-output-with-no-target-behind-it-fails
  (with-screencopy-compositor (compositor :width 16 :height 12)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-screencopy display socket)
             ;; A backend between targets -- a DRM session that lost its card, or one
             ;; that announced a connector it cannot drive -- leaves an output with
             ;; nothing to copy.
             (setf (cf:output-target (cf:compositor-primary-output compositor)) nil)
             (let ((events (capture-output display socket)))
               (ok (= 1 (length events)) "failed, without a buffer shape")
               (ok (= 3 (second (first events))))
               (ok (eq :failed
                       (srv:zwlr-screencopy-frame-v1-state
                        (server-object display 40))))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; The client library, which is what a real tool uses
;;; ---------------------------------------------------------------------------

(defun client-capture (client)
  "Capture the first advertised output with the client library.

CLIENT is a connected wayland.client display.  Returns five values: the frame
proxy, the buffer width, height and stride, and the pool holding the copied
pixels."
  (let ((registry (wc:wl-display.get-registry client))
        (globals '()))
    (push (lambda (event &rest arguments)
            (when (eq event :global)
              (push arguments globals)))
          (wc:proxy-hooks registry))
    (wc:roundtrip client)
    (flet ((bind (interface version)
             (wc:wl-registry.bind
              registry
              (first (find interface globals :key #'second :test #'string=))
              interface version)))
      (let* ((shm (bind "wl_shm" 1))
             (manager (bind "zwlr_screencopy_manager_v1" 3))
             (output (bind "wl_output" 4))
             (shape nil)
             (frame (wc:zwlr-screencopy-manager-v1.capture-output
                     manager 1 output)))
        (push (lambda (event &rest arguments)
                (when (eq event :buffer)
                  (setf shape arguments)))
              (wc:proxy-hooks frame))
        (wc:roundtrip client)
        (assert shape () "no buffer event arrived")
        (destructuring-bind (format width height stride) shape
          (let* ((pool (wc:make-client-pool shm (* stride height)))
                 (buffer (wc:allocate-client-buffer pool
                                                    :width width :height height
                                                    :stride stride
                                                    :format format)))
            (wc:zwlr-screencopy-frame-v1.copy frame buffer)
            (wc:flush client)
            (let ((status nil)
                  (deadline (+ (get-internal-real-time) internal-time-units-per-second)))
              (push (lambda (event &rest arguments)
                      (declare (ignore arguments))
                      (when (member event '(:ready :failed))
                        (setf status event)))
                    (wc:proxy-hooks frame))
              (loop until (or status
                              (> (get-internal-real-time) deadline))
                    do (wc:dispatch client :timeout 0.05))
              (ok (eq :ready status) "the capture completed")
              (values frame width height stride pool))))))))

(deftest the-client-library-captures-the-frame
  (with-screencopy-compositor (compositor :width 16 :height 12
                                          :background #xFF405060)
    (let* ((display (cf:compositor-display compositor))
           (client (wc:connect :path (srv:display-socket-path display))))
      (unwind-protect
           ;; The compositor has to keep serving while the client waits, and this
           ;; process owns both ends: a repeating timer is the pump.
           (let ((timer (wayland.reactor:add-timer
                         (wc:display-reactor client) 0.001
                         (lambda (timer)
                           (declare (ignore timer))
                           (srv:run-once display :timeout 0))
                         :repeat 0.001)))
             (unwind-protect
                  (multiple-value-bind (frame width height stride pool)
                      (client-capture client)
                    (ok (= 16 width))
                    (ok (= 12 height))
                    (ok (= 64 stride))
                    (unwind-protect
                         (let ((octets (pooled-pixels (wc:client-pool-fd pool)
                                                      (wc:client-pool-size pool)
                                                      width height)))
                           (ok (= #xFF405060 (pixel octets width 0 0))
                               "the client's own mapping holds the frame"))
                      (wc:destroy-client-pool pool))
                    (wc:zwlr-screencopy-frame-v1.destroy frame))
               (wayland.reactor:cancel-timer (wc:display-reactor client) timer)))
        (wc:disconnect client)))))
