;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; viewporter: crop and scale state, the commit-time errors, and the pixels.
;;;;
;;;; A viewport's source and destination are surface state: they take effect on a
;;;; commit of the surface they belong to, and they are dropped by the first commit
;;;; after the viewport is destroyed.  Most tests here therefore drive a real commit
;;;; and then ask either the scene for the layout size or the frame for a pixel.
;;;;
;;;; A headless compositor and a two-colour buffer make the geometry visible: the
;;;; left half is red and the right half blue, so a source rectangle that keeps the
;;;; right half is blue at the surface origin, and a destination that stretches it
;;;; covers the larger size the scene reports.

(in-package #:cl-user)

(defpackage #:wayland.test.viewporter
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:cf #:cf)
                    (#:scene #:cf.scene)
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
   "Tests for wp_viewporter and wp_viewport: state, validation, layout size and pixels."))

(in-package #:wayland.test.viewporter)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------
;;
;; Every test builds its client scene through these, so the object ids, the request
;; encodings and the buffer colours live in one place.  The compositor is headless, so
;; a frame can be rendered and read back without a device.

(defvar *directory-counter* 0)

(defun make-test-directory ()
  "A private runtime directory for a compositor fixture.

The name carries the universal time and a per-run counter, so two fixtures started in
the same second cannot want one socket path.  The directory is 0700, so only this user
can enter it and reach the socket inside.  Returns the pathname as a string with a
trailing slash."
  (let ((path (format nil "/tmp/cl-wayland-viewporter-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-viewporter-compositor ((compositor &key (width 200) (height 150))
                                      &body body)
  "Bind COMPOSITOR to a headless compositor on a private socket and run BODY.

WIDTH and HEIGHT are the output's size in layout coordinates.  The server's log level
is :warn for the duration.  The pointer is hidden, because the pixel assertions read
the surface origin, where the scene draws its pointer arrow.  The display is closed and
the directory tree removed on exit, whether BODY returns or unwinds.  Returns whatever
BODY returns."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width ,width :height ,height
                                :display-name "viewporter-test-0"
                                :runtime-dir ,directory)))
              ;; The pixel assertions read the surface origin, which the scene's
              ;; pointer arrow overlaps, so the pointer is hidden for the whole body.
              (setf (cf:compositor-cursor-visible-p ,compositor) nil)
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun global-named (display interface)
  "The global that DISPLAY advertises for INTERFACE, or NIL when no global names it."
  (find interface (srv:display-globals display)
        :key #'srv:global-interface :test #'string=))

(defun bind-viewporter (display socket &key (compositor-id 30) (shm-id 33)
                                             (viewporter-id 7) (surface-id 31)
                                             (viewport-id 40))
  "Bind the fixture's globals, make a surface and one viewport for it.

DISPLAY supplies the server cycles and SOCKET is the raw client.  wl_compositor, wl_shm
and wp_viewporter become objects COMPOSITOR-ID, SHM-ID and VIEWPORTER-ID; the surface
is SURFACE-ID and its viewport is VIEWPORT-ID.  The registry round trip comes first,
because the global names are only known from its announcements; the surface and the
viewport follow in one server cycle, so a test starts with a viewport already bound to
the surface.  Returns the events that final cycle produced."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)                          ; the global announcements
  (send-bind socket 2 (srv:global-name (global-named display "wl_compositor"))
             "wl_compositor" 1 compositor-id)
  (send-bind socket 2 (srv:global-name (global-named display "wl_shm"))
             "wl_shm" 1 shm-id)
  (send-bind socket 2 (srv:global-name (global-named display "wp_viewporter"))
             "wp_viewporter" 1 viewporter-id)
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (send-message socket viewporter-id 1
                (lambda (buffer)
                  (wire:put-new-id buffer viewport-id)
                  (wire:put-object buffer surface-id)))
  (run-server display)
  (read-events socket))

(defun make-pattern-pool (width height left-colour right-colour)
  "A memfd holding WIDTH x HEIGHT ARGB8888 pixels: LEFT-COLOUR, then RIGHT-COLOUR.

The split falls at the middle column, so a source rectangle in either half is chosen
by its x coordinate alone.  The octets go through a shared mapping, unmapped again
before this returns.  Returns (values FD SIZE): FD is open for the caller to send to
the server and then close, and SIZE is the pool's size in bytes."
  (let* ((stride (* width 4))
         (size (* stride height))
         (split (floor width 2))
         (octets (make-array size :element-type '(unsigned-byte 8)))
         (fd (ffi:memfd-create "cl-wayland-viewporter-test")))
    (dotimes (row height)
      (dotimes (column width)
        (let* ((colour (if (< column split) left-colour right-colour))
               (offset (+ (* row stride) (* column 4))))
          (setf (aref octets offset)       (ldb (byte 8 0) colour)
                (aref octets (+ offset 1))  (ldb (byte 8 8) colour)
                (aref octets (+ offset 2))  (ldb (byte 8 16) colour)
                (aref octets (+ offset 3))  (ldb (byte 8 24) colour)))))
    (ffi:set-file-size fd size)
    (let ((mapping (ffi:map-file fd size
                                 :protection (logior ffi:+prot-read+
                                                     ffi:+prot-write+))))
      (unwind-protect
           (ffi:write-mapped-octets mapping 0 octets)
        (ffi:unmap-file mapping size)))
    (values fd size)))

(defun map-pattern-surface (display socket &key (shm-id 33) (surface-id 31)
                                          (pool-id 20) (buffer-id 21)
                                          (width 8) (height 4))
  "Create a two-colour buffer WIDTH by HEIGHT and map it on SURFACE-ID.

Half the buffer is red and half blue; WIDTH and HEIGHT default to the 8x4 buffer the
geometry tests read.  The pool and the buffer are objects POOL-ID and BUFFER-ID on
SHM-ID, and the descriptor is closed as soon as the server holds the pool.  The
surface attaches the buffer at the origin and commits, so the buffer is its current
one.  Returns NIL, after the final server cycle has run the requests."
  (multiple-value-bind (fd size) (make-pattern-pool width height
                                                    #xFFFF0000 #xFF0000FF)
    (unwind-protect
         (progn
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
                           (wire:put-uint buffer srv:+wl-shm-format-argb8888+)))
           (run-server display))
      (ffi:close-fd fd)))
  (send-message socket surface-id 1
                (lambda (buffer)
                  (wire:put-object buffer buffer-id)
                  (wire:put-int buffer 0)
                  (wire:put-int buffer 0)))
  (send-message socket surface-id 6 nil)
  (run-server display))

(defun set-viewport-source (display socket x y width height
                            &key (viewport-id 40))
  "Set the viewport's source rectangle: wp_viewport.set_source, opcode 1.

X, Y, WIDTH and HEIGHT are in buffer coordinates and are sent as fixed-point, since
the protocol allows a fractional source; such a source is valid only alongside a
destination.  Minus one in all four unsets the source again.  DISPLAY supplies the
server cycles, SOCKET is the client, and the request goes to VIEWPORT-ID.  A refused
rectangle arrives as a wl_display.error, which the caller reads."
  (send-message socket viewport-id 1
                (lambda (buffer)
                  (wire:put-fixed buffer x)
                  (wire:put-fixed buffer y)
                  (wire:put-fixed buffer width)
                  (wire:put-fixed buffer height)))
  (run-server display))

(defun set-viewport-destination (display socket width height
                                 &key (viewport-id 40))
  "Set the viewport's destination size: wp_viewport.set_destination, opcode 2.

WIDTH and HEIGHT are integers in surface-local coordinates, and they are what makes
the viewport scale.  Minus one in both unsets the destination.  DISPLAY supplies the
server cycles, SOCKET is the client, and the request goes to VIEWPORT-ID.  A
non-positive size arrives as a wl_display.error, which the caller reads."
  (send-message socket viewport-id 2
                (lambda (buffer)
                  (wire:put-int buffer width)
                  (wire:put-int buffer height)))
  (run-server display))

(defun commit-surface (display socket &optional (surface-id 31))
  "Commit the surface: wl_surface.commit, opcode 6.

DISPLAY supplies the server cycles, SOCKET is the client, and SURFACE-ID is the
fixture's surface by default.  Since viewport state only becomes current at a commit,
this is what changes the layout size and the rendered pixels.  An error raised by the
commit arrives as a wl_display.error, which the caller reads."
  (send-message socket surface-id 6 nil)
  (run-server display))

(defun layout-size (display)
  "The fixture surface's layout size as a (WIDTH HEIGHT) list.

DISPLAY supplies the server, and the surface is the fixture's object 31.  The list is
fresh, so a caller can compare it with EQUAL.  The size comes from the viewport when
one is current, and from the current buffer otherwise."
  (multiple-value-list (scene:surface-layout-size (server-object display 31))))

;;; ---------------------------------------------------------------------------
;;; Geometry
;;; ---------------------------------------------------------------------------
;;
;; What a viewport does to the surface: the source crops, the destination scales, and
;; either changes the layout size the scene reports.  Each test asserts the size and
;; the pixels, because a size alone would also pass for state that was stored and
;; never drawn.

(deftest a-viewport-changes-the-layout-size-and-the-pixels
  (with-viewporter-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-viewporter display socket)
             (map-pattern-surface display socket)
             (ok (equal '(8 4) (layout-size display))
                 "the buffer's own size is the surface size before a viewport")
             (cf:render-frame compositor)
             (ok (= #xFFFF0000 (cf:frame-pixel compositor 1 1)) "left half is red")
             (ok (= #xFF0000FF (cf:frame-pixel compositor 6 1)) "right half is blue")
             (set-viewport-destination display socket 16 8)
             (commit-surface display socket)
             (ok (equal '(16 8) (layout-size display))
                 "the destination becomes the surface size")
             (cf:render-frame compositor)
             (ok (= #xFFFF0000 (cf:frame-pixel compositor 1 1))
                 "the whole buffer is scaled into the destination")
             (ok (= #xFF0000FF (cf:frame-pixel compositor 12 4))))
        (ffi:close-fd socket)))))

(deftest a-source-rectangle-crops-without-scaling
  (with-viewporter-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-viewporter display socket)
             (map-pattern-surface display socket)
             (set-viewport-source display socket 4 0 4 4)
             (commit-surface display socket)
             (ok (equal '(4 4) (layout-size display))
                 "an integral source makes the surface its size")
             (cf:render-frame compositor)
             (ok (= #xFF0000FF (cf:frame-pixel compositor 1 1))
                 "the right half is what the source kept")
             (ok (= #xFF0000FF (cf:frame-pixel compositor 3 3)))
             (set-viewport-destination display socket 8 8)
             (commit-surface display socket)
             (ok (equal '(8 8) (layout-size display)))
             (cf:render-frame compositor)
             (ok (= #xFF0000FF (cf:frame-pixel compositor 1 1))
                 "the cropped half is scaled to the destination")
             (ok (= #xFF0000FF (cf:frame-pixel compositor 7 7))))
        (ffi:close-fd socket)))))

(deftest unsetting-both-sides-returns-the-buffer-size
  (with-viewporter-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-viewporter display socket)
             (map-pattern-surface display socket)
             (set-viewport-source display socket 4 0 4 4)
             (set-viewport-destination display socket 8 8)
             (commit-surface display socket)
             (ok (equal '(8 8) (layout-size display)))
             (set-viewport-source display socket -1 -1 -1 -1)
             (set-viewport-destination display socket -1 -1)
             (commit-surface display socket)
             (ok (equal '(8 4) (layout-size display))
                 "-1 on both sides unsets the viewport state")
             (cf:render-frame compositor)
             (ok (= #xFFFF0000 (cf:frame-pixel compositor 1 1)))
             (ok (= #xFF0000FF (cf:frame-pixel compositor 6 1))))
        (ffi:close-fd socket)))))

(deftest destroying-the-viewport-restores-the-buffer-at-the-next-commit
  (with-viewporter-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-viewporter display socket)
             (map-pattern-surface display socket)
             (set-viewport-destination display socket 16 8)
             (commit-surface display socket)
             (ok (equal '(16 8) (layout-size display)))
             (send-message socket 40 0 nil)     ; wp_viewport.destroy: state outlives it
             (run-server display)
             (ok (equal '(16 8) (layout-size display))
                 "the old state applies until the next commit")
             (commit-surface display socket)
             (ok (equal '(8 4) (layout-size display))
                 "and is removed by that commit"))
        (ffi:close-fd socket)))))

(deftest destroying-the-manager-leaves-the-viewport-working
  (with-viewporter-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-viewporter display socket)
             (map-pattern-surface display socket)
             (send-message socket 7 0 nil)      ; wp_viewporter.destroy: the viewport stays
             (run-server display)
             (ok (null (server-object display 7)))
             (set-viewport-destination display socket 16 8)
             (commit-surface display socket)
             (ok (equal '(16 8) (layout-size display))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Errors
;;; ---------------------------------------------------------------------------
;;
;; The protocol's own refusals: a source or destination that is not positive, a
;; fractional source with no destination, a source outside the buffer, a second
;; viewport on one surface, and a viewport whose surface has gone.  Each test asserts
;; the object the error names, its code and a word of its message, so a wrong error
;; cannot pass for the right one.

(deftest a-non-positive-source-is-bad-value
  (with-viewporter-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-viewporter display socket)
             (set-viewport-source display socket 0 0 0 4)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 40 object-id))
               (ok (= 0 code) "bad_value")
               (ok (search "positive" message))))
        (ffi:close-fd socket)))))

(deftest a-non-positive-destination-is-bad-value
  (with-viewporter-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-viewporter display socket)
             (set-viewport-destination display socket -1 4)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 40 object-id))
               (ok (= 0 code) "bad_value")
               (ok (search "positive" message))))
        (ffi:close-fd socket)))))

(deftest a-fractional-source-with-no-destination-is-bad-size
  (with-viewporter-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-viewporter display socket)
             (map-pattern-surface display socket)
             (read-events socket)               ; the wl_buffer.release, if sent
             (set-viewport-source display socket 0 0 9/2 4)
             (commit-surface display socket)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 40 object-id))
               (ok (= 1 code) "bad_size")
               (ok (search "integral" message))))
        (ffi:close-fd socket)))))

(deftest a-source-outside-the-buffer-is-out-of-buffer
  (with-viewporter-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-viewporter display socket)
             (map-pattern-surface display socket)
             (read-events socket)               ; the wl_buffer.release, if sent
             (set-viewport-source display socket 6 0 4 4)
             (commit-surface display socket)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 40 object-id))
               (ok (= 2 code) "out_of_buffer")
               (ok (search "outside" message))))
        (ffi:close-fd socket)))))

(deftest a-viewport-for-another-surface-is-viewport-exists
  (with-viewporter-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-viewporter display socket)
             (send-message socket 7 1
                           (lambda (buffer)
                             (wire:put-new-id buffer 41)
                             (wire:put-object buffer 31)))
             (run-server display)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 7 object-id))
               (ok (= 0 code) "viewport_exists")
               (ok (search "already has" message))))
        (ffi:close-fd socket)))))

(deftest a-destroyed-surface-makes-the-viewport-inert
  (with-viewporter-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-viewporter display socket)
             (send-message socket 31 0 nil)     ; wl_surface.destroy: viewport outlives it
             (run-server display)
             (read-events socket)               ; the wl_display.delete_id for the surface
             (set-viewport-source display socket 0 0 4 4)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 40 object-id))
               (ok (= 3 code) "no_surface")
               (ok (search "no longer exists" message))))
        (ffi:close-fd socket)))))
