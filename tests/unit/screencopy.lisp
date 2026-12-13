;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; wlr-screencopy: the frame's buffer events, the copy into a client's shm
;;;; buffer, the errors, and the pixels.
;;;;
;;;; A headless compositor is the fixture.  A white 2x2 window at a known place
;;;; over a coloured background means what the copy wrote can be read back out of
;;;; the client's own mapping and compared with the frame the compositor drew.
;;;; The two colours differ, so a pixel read back says which part of the frame it
;;;; came from.
;;;;
;;;; Two kinds of client appear here.  The raw ones write messages by hand, which
;;;; is how a test asks for a region that clips away or copies twice; the library
;;;; client uses wayland.client, which is what a real tool does.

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
;;;
;;; Every test needs the same three things: a headless compositor with a quiet
;;; log, a private runtime directory, and a raw connection that carries no
;;; protocol code.  The helpers here build them, so the rest of the file asks
;;; only for the shape it wants to capture.
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)

(defun make-test-directory ()
  "Return a new private runtime directory for a compositor fixture.

The name carries the universal time and a counter, so two fixtures made in the
same second cannot collide.  The directory is created and then restricted to its
owner, because the display's socket lives in it.  The caller deletes the tree.
Returns the path as a string with a trailing slash."
  (let ((path (format nil "/tmp/cl-wayland-screencopy-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-screencopy-compositor ((compositor &key (width 16) (height 12)
                                                        (scale 1)
                                                        (background #xFF000000))
                                      &body body)
  "Run BODY against a headless compositor on a private socket.

COMPOSITOR is bound to the compositor inside BODY.  WIDTH, HEIGHT, SCALE and
BACKGROUND shape the frame the tests capture, and default to a small unscaled black
one.  The server logs at the warning level, which keeps the transcript to the
test's own assertions.

The pointer cursor is hidden: it sits at the origin and would otherwise be the
first pixel every test reads, while the capture tests want the compositor's own
content.  The display is closed and the runtime directory removed when BODY
finishes, whether it returns or unwinds.  Returns the value of BODY."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width ,width :height ,height :scale ,scale
                                :background ,background
                                :display-name "screencopy-test-0"
                                :runtime-dir ,directory)))
              (setf (cf:compositor-cursor-visible-p ,compositor) nil)
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun global-named (display interface)
  "Return the global DISPLAY advertises for INTERFACE, or NIL.

The match is on the interface name string, so the global's version does not
matter and a global the display does not advertise comes back as NIL."
  (find interface (srv:display-globals display)
        :key #'srv:global-interface :test #'string=))

(defun bind-screencopy (display socket &key (compositor-id 30) (shm-id 33)
                                              (output-id 34) (manager-id 7)
                                              (manager-version 3))
  "Bind the four globals a capture needs and return the events that follow.

Sends get_registry on SOCKET, runs the server, then binds wl_compositor,
wl_shm, wl_output and zwlr_screencopy_manager_v1 to COMPOSITOR-ID, SHM-ID,
OUTPUT-ID and MANAGER-ID.  MANAGER-VERSION is the version asked of the capture
manager; it is the only version the tests vary, because a frame's buffer_done
depends on it.

Returns the events read after the binds."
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
  "Send zwlr_screencopy_manager_v1.capture_output (opcode 0) and return the events after it.

FRAME-ID is the id of the frame proxy the request creates, OUTPUT-ID the wl_output
to capture, and MANAGER-ID the capture manager on SOCKET.  OVERLAY-CURSOR says
whether the pointer is drawn into the frame; it is zero, so the copied pixels are
the scene alone."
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
  "Send capture_output_region (opcode 1) and return the events after it.

X, Y, WIDTH and HEIGHT are in output coordinates and are clipped to the output,
so a region that runs past an edge copies the part that exists.  FRAME-ID names
the frame proxy, OUTPUT-ID the wl_output, MANAGER-ID the capture manager on
SOCKET, and OVERLAY-CURSOR whether the pointer is drawn in."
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
  "Send zwlr_screencopy_frame_v1.copy (opcode 0) or copy_with_damage (opcode 2).

FRAME-ID is the frame the request goes to and BUFFER-ID the wl_buffer it fills.
OPCODE picks the variant, whose only difference is the damage event that
copy_with_damage adds.  The reply stays on SOCKET for READ-EVENTS."
  (send-message socket frame-id opcode
                (lambda (buffer) (wire:put-object buffer buffer-id)))
  (run-server display))

(defun messages-on (events object-id &optional opcode)
  "Return the messages in EVENTS that arrived on OBJECT-ID.

OPCODE, when given, keeps only the messages with that opcode.  Each event is a
list of object id, opcode and reader, in the order the socket delivered them."
  (remove-if-not (lambda (event)
                   (and (= object-id (first event))
                        (or (null opcode) (= opcode (second event)))))
                 events))

(defun make-pool (display socket width height
                  &key (pool-id 20) (buffer-id 21) (shm-id 33)
                       (format srv:+wl-shm-format-argb8888+))
  "Announce a solid black WIDTH by HEIGHT pool and a buffer cut from it.

POOL-ID, BUFFER-ID and SHM-ID are the ids the hand-written messages create, and
FORMAT is the buffer's wl_shm format.  The pool starts black so a copy that wrote
nothing leaves a colour the assertions can tell from the frame.

Returns (values FD SIZE) so the test can map the file itself and read what the
compositor wrote, exactly as a real client would.  FD is open and the caller
closes it; SIZE is the file's byte length."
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
  "Return a copy of the SIZE octets behind FD as little-endian ARGB8888 pixels.

WIDTH and HEIGHT say how the buffer is laid out, one row of WIDTH pixels after
another.  Reading the mapping the client itself sent is what makes a pixel
assertion a claim about the compositor's output rather than about its internal
structures.

The file is mapped read-write and unmapped before the copy is returned, so the
mapping does not outlive the call; the descriptor stays the caller's."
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
  "Return the premultiplied 0xAARRGGBB pixel at (X, Y) of packed ARGB8888 OCTETS.

WIDTH is the row length in pixels, which is what turns X and Y into an offset
into OCTETS."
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
needs to prove it copied the composited frame and not a cleared buffer.
SURFACE-ID, COMPOSITOR-ID, POOL-ID and BUFFER-ID name the objects the
hand-written messages create, and the shm file's descriptor is closed here once
the buffer exists.

Returns the events read after the commit."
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
;;;
;;; Before a client may copy anything, a frame announces the buffer shape the
;;; compositor expects: format, width, height and stride.  The tests here read
;;; that event straight off the wire and check that the frame's server-side state
;;; holds the same values.  The version-1 case belongs here because buffer_done
;;; arrives at version 3, so a v1 frame must send the buffer event alone.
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

(deftest a-fractional-output-captures-in-device-pixels-and-rounds-its-edges
  ;; A 16x12 layout output at 3/2 is 24x18 device pixels, and a region's size is its two
  ;; *edges* rounded, not its width multiplied: at a fractional scale a region that
  ;; starts on a half pixel would otherwise leave a sliver at the far edge or claim one
  ;; the frame does not have.
  (with-screencopy-compositor (compositor :width 16 :height 12 :scale 3/2)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-screencopy display socket)
             (let ((events (capture-output display socket)))
               (destructuring-bind ((id1 op1 reader1) (id2 op2 reader2)) events
                 (declare (ignore id1 op1 id2 op2 reader2))
                 (ok (= srv:+wl-shm-format-argb8888+ (wire:read-uint reader1)))
                 (ok (= 24 (wire:read-uint reader1))
                     "the buffer is the device width, 16 times 3/2")
                 (ok (= 18 (wire:read-uint reader1))
                     "and the device height")
                 (ok (= 96 (wire:read-uint reader1))
                     "with a stride of four octets a device pixel")))
             (let ((events (capture-region display socket 4 3 100 100)))
               (destructuring-bind ((id1 op1 reader1) (id2 op2 reader2)) events
                 (declare (ignore id1 op1 id2 op2 reader2))
                 (wire:read-uint reader1)  ; the format
                 (ok (= 18 (wire:read-uint reader1))
                     "a region at x=4 is 24 minus round(4 times 3/2) wide")
                 (ok (= 14 (wire:read-uint reader1))
                     "and one at y=3 is 18 minus round(3 times 3/2) high"))))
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
;;;
;;; A copy is the moment the frame becomes pixels, so the tests here hold a
;;; buffer, copy into it and read it back.  The background and the window are
;;; distinct colours, which tells a copied pixel from one the buffer already
;;; held, and the checks are at the window's corners so a wrong offset shows up.
;;; A region is clipped to the output, and copy_with_damage reports the whole
;;; frame as damaged here.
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
;;;
;;; A frame reports a capture it cannot perform with the failed event; misuse of
;;; the interface is a wl_display.error instead.  A buffer of the wrong shape is
;;; invalid_buffer, and a second copy on one frame is already_used.  Both name
;;; the frame as the object in error, which the tests check alongside the code,
;;; since that id tells a client which resource is at fault.
;;; ---------------------------------------------------------------------------

(defun screencopy-attempt (display socket buffer-width buffer-height buffer-stride
                           &key (format srv:+wl-shm-format-argb8888+)
                                (copies 1))
  "Capture an output, copy a buffer of the given shape COPIES times, and return the errors.

BUFFER-WIDTH, BUFFER-HEIGHT and BUFFER-STRIDE describe the buffer sent, which
need not match the frame, and FORMAT is its wl_shm format.  The socket must not
be bound yet: this helper binds it, captures the output and creates the pool.

Returns the wl_display.error events that followed the last copy, which is what
the caller asserts on.  A second copy on the same frame is already_used, and a
buffer of the wrong shape is invalid_buffer."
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
;;;
;;; The manager exists only to create frames, so destroying it must not take the
;;; frames with it, and a frame's own destroy is what releases its id.  A client
;;; frees the manager as soon as it has the frames it asked for, which makes this
;;; the order real tools rely on.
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
;;;
;;; A capture is only worth anything when it comes back with the frame of the
;;; output that was asked for, so one test adds a second, smaller output and
;;; checks that the shape and the pixels are that output's.  Another takes the
;;; target away from an output, which is what a backend leaves behind between
;;; targets, and expects a failed event rather than an empty copy.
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
;;;
;;; The other tests write protocol by hand; this one goes through
;;; wayland.client, so the copy path is driven the way a screenshot tool would
;;; drive it.  The client and the compositor live in one process, so a repeating
;;; timer runs the server while the client waits for its events.
;;; ---------------------------------------------------------------------------

(defun client-capture (client)
  "Capture the first advertised output with the client library.

CLIENT is a connected wayland.client display.  The registry is searched for
wl_shm, zwlr_screencopy_manager_v1 and wl_output, the manager is asked for a
capture, and the frame is copied into a pool sized from the buffer event.
Records one assertion that the frame reached :ready.

Returns five values: the frame proxy, which the caller destroys; the buffer
WIDTH, HEIGHT and STRIDE; and the pool holding the copied pixels, which the
caller frees."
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
