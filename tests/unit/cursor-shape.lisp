;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; cursor-shape-v1: the manager, the per-pointer device, the serial and focus
;;;; rules, version-gated shapes, and the compositor drawing the shape itself.
;;;;
;;;; The wire tests are raw connections in the style of tests/unit/idle-inhibit.lisp.
;;;; A bare display has no compositor to move the pointer, so focus is set with the
;;;; seat's own SET-POINTER-FOCUS, which is also what sends the enter serial a shape
;;;; request must name.  The last test uses a headless compositor and checks the
;;;; frame's pixels: a named I-beam must be white where the arrow is black.

(in-package #:cl-user)

(defpackage #:wayland.test.cursor-shape
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:cf #:cf)
                    (#:scene #:cf.scene)
                    (#:wire #:wayland.wire)
                    (#:ffi #:wayland.ffi))
  (:import-from #:wayland.test.server
                #:with-display
                #:with-seat-display
                #:run-server
                #:raw-connect
                #:send-message
                #:send-bind
                #:send-get-registry
                #:read-events
                #:error-reply
                #:make-client-pool
                #:send-create-pool
                #:send-create-buffer
                #:attach-buffer
                #:server-object
                #:seat-of)
  (:documentation
   "Tests for cursor-shape-v1: device lifetime, version gates and cursor drawing."))

(in-package #:wayland.test.cursor-shape)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------
;;; Every test needs a display started the same way: the wire tests take a bare
;;; seat display, and the last test takes a headless compositor.  The helpers
;;; below also fix the client-side object ids, so a test can reach the matching
;;; server object by number instead of carrying a lookup table.

(defvar *directory-counter* 0)

(defun make-test-directory ()
  "Create and return a private runtime directory for a compositor fixture.

The name carries the universal time and a counter, so two fixtures started in
the same second do not share a directory, and the directory is chmodded to
0700.  The caller deletes it."
  (let ((path (format nil "/tmp/cl-wayland-cursor-shape-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-cursor-shape-display ((display) &body body)
  "Run BODY with DISPLAY bound to a seat display that also advertises
wp_cursor_shape_manager_v1.

The seat display offers wl_shm at global 1, wl_compositor at 2 and wl_seat at 3;
the manager takes 4."
  `(with-seat-display (,display)
     (srv:add-cursor-shape-manager-global ,display)
     (locally ,@body)))

(defmacro with-cursor-shape-compositor ((compositor) &body body)
  "Run BODY with COMPOSITOR bound to a 400x300 headless compositor.

The compositor gets a private runtime directory and its own socket, and the
server logs only warnings for the duration, so expected protocol errors do not
bury the assertions.  The display is closed and the directory removed
afterwards."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width 400 :height 300
                                :display-name "cursor-shape-test-0"
                                :runtime-dir ,directory)))
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun bind-cursor-shape (display socket &key (manager-version 2)
                                             (shm-id 33) (compositor-id 30)
                                             (seat-id 34) (manager-id 5)
                                             (surface-id 31) (pointer-id 35)
                                             (device-id 36))
  "Bind the fixture's globals, then create a surface, a pointer and a shape device.

DISPLAY is the seat display and SOCKET a raw client connection to it.
MANAGER-VERSION is the version bound for wp_cursor_shape_manager_v1, which is
what gates the shape enum.  The id keywords name the client-side objects -- shm
33, compositor 30, seat 34, manager 5, surface 31, pointer 35 and device 36 --
so a test can reach the matching server object by number.  Returns SOCKET, with
both round trips drained."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)                          ; the four global announcements
  (send-bind socket 2 1 "wl_shm" 1 shm-id)
  (send-bind socket 2 2 "wl_compositor" 1 compositor-id)
  (send-bind socket 2 3 "wl_seat" 4 seat-id)
  (send-bind socket 2 4 "wp_cursor_shape_manager_v1" manager-version manager-id)
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (send-message socket seat-id 0
                (lambda (buffer) (wire:put-new-id buffer pointer-id)))
  (send-message socket manager-id 1
                (lambda (buffer)
                  (wire:put-new-id buffer device-id)
                  (wire:put-object buffer pointer-id)))
  (run-server display)
  (read-events socket)                          ; the shm formats and the seat events
  socket)

(defun focus-surface (display socket &key (x 5) (y 5))
  "Give the pointer focus on the fixture's surface and return the enter serial.

DISPLAY and SOCKET are the fixture's display and its raw connection; X and Y are
the pointer position handed to the seat's SET-POINTER-FOCUS, 5 by default.  That
call is what a bare display has in place of a compositor moving the pointer, and
it sends the enter a shape request must name.  The wl_pointer.enter event is
read and discarded, so a test that expects a protocol error later is not also
looking at the enter."
  (let* ((pointer (server-object display 35))
         (serial (srv:set-pointer-focus (srv:pointer-seat pointer)
                                        (server-object display 31) x y)))
    (run-server display)
    (read-events socket)
    serial))

(defun set-shape (display socket serial shape &key (device-id 36))
  "Send wp_cursor_shape_device_v1.set_shape (opcode 1) with SERIAL and SHAPE.

SERIAL must name the latest wl_pointer.enter for the client, and SHAPE is a
wp_cursor_shape_device_v1.shape enum value, gated by the version bound for the
manager.  DEVICE-ID is the client-side id of the shape device.  The server is run
once so the request is handled."
  (send-message socket device-id 1
                (lambda (buffer)
                  (wire:put-uint buffer serial)
                  (wire:put-uint buffer shape)))
  (run-server display))

(defun set-pointer-cursor (display socket serial &key (pointer-id 35))
  "Send wl_pointer.set_cursor (opcode 0) with the null surface, hiding the cursor.

SERIAL is the enter serial the request must name and POINTER-ID is the
client-side wl_pointer id.  The null surface withdraws any named shape; the
hotspot arguments are still sent, as 0 and 0, because the request always carries
them.  The server is run once so the request is handled."
  (send-message socket pointer-id 0
                (lambda (buffer)
                  (wire:put-uint buffer serial)
                  (wire:put-object buffer nil)
                  (wire:put-int buffer 0)
                  (wire:put-int buffer 0)))
  (run-server display))

(defun map-surface (display socket &key (shm-id 33) (surface-id 31)
                                      (pool-id 20) (buffer-id 21)
                                      (width 8) (height 4))
  "Give SURFACE a WIDTH by HEIGHT ARGB8888 buffer and commit it, so it maps.

The buffer is filled with opaque green and the pool's file descriptor is closed
once the buffer exists.  SHM-ID, SURFACE-ID, POOL-ID and BUFFER-ID are the
client-side ids, and WIDTH and HEIGHT default to 8 and 4.  Each round trip is
drained, so the surface has mapped by the time this returns."
  (multiple-value-bind (fd size) (make-client-pool width height #xFF00FF00)
    (unwind-protect
         (progn
           (send-create-pool socket pool-id fd size :shm-id shm-id)
           (run-server display)
           (send-create-buffer socket pool-id buffer-id 0 width height
                               (* 4 width) srv:+wl-shm-format-argb8888+)
           (run-server display))
      (ffi:close-fd fd)))
  (attach-buffer socket buffer-id surface-id)
  (send-message socket surface-id 6 nil)
  (run-server display))

(defun global-named (display interface)
  "Return the global DISPLAY advertises for INTERFACE, or NIL when there is none.

INTERFACE is compared with the advertised interface name as a string, so the
caller passes the protocol name."
  (find interface (srv:display-globals display)
        :key #'srv:global-interface :test #'string=))

;;; ---------------------------------------------------------------------------
;;; The global and the device
;;; ---------------------------------------------------------------------------
;;; These tests drive the protocol over a raw connection, because "the manager is
;;; advertised" and "the device refuses a stale serial" are claims about the
;;; client's view, not about the server's internal state.

(deftest the-cursor-shape-manager-is-advertised-at-version-two
  (with-cursor-shape-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-cursor-shape display socket)
             (let ((global (global-named display "wp_cursor_shape_manager_v1")))
               (ok global "the manager is advertised")
               (ok (= 2 (srv:global-version global))))
             (let ((device (server-object display 36))
                   (pointer (server-object display 35)))
               (ok (typep device 'srv:wp-cursor-shape-device-v1))
               (ok (eq pointer (srv:wp-cursor-shape-device-v1-pointer device)))
               (ok (member device (srv:pointer-cursor-shape-devices pointer)))))
        (ffi:close-fd socket)))))

(deftest a-shape-naming-the-latest-enter-is-accepted
  (with-cursor-shape-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-cursor-shape display socket)
             (let ((serial (focus-surface display socket)))
               (set-shape display socket serial 9) ; shape 9 is text
               (let ((pointer (server-object display 35)))
                 (ok (eq :text (srv:pointer-cursor-shape pointer)))
                 (ok (eql serial (srv:pointer-enter-serial pointer)))
                 (ok (null (srv:pointer-cursor-surface pointer))
                     "a shape replaces a surface image")))
             ;; The pointer is still focused, but the serial is stale.
             (set-shape display socket (1+ (srv:pointer-enter-serial
                                            (server-object display 35)))
                        9)
             (ok (eq :text (srv:pointer-cursor-shape (server-object display 35)))
                 "a stale serial changes nothing"))
        (ffi:close-fd socket)))))

(deftest a-shape-without-pointer-focus-is-ignored
  (with-cursor-shape-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-cursor-shape display socket)
             (let ((serial (focus-surface display socket)))
               (srv:set-pointer-focus (srv:pointer-seat (server-object display 35))
                                      nil 0 0)
               (set-shape display socket serial 9)
               (ok (null (srv:pointer-cursor-shape (server-object display 35)))
                   "the shape applies only while the pointer is over the client")))
        (ffi:close-fd socket)))))

(deftest an-invalid-shape-is-refused
  (with-cursor-shape-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-cursor-shape display socket)
             (let ((serial (focus-surface display socket)))
               (set-shape display socket serial 0))
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 36 object-id) "the error names the device")
               (ok (= 1 code) "invalid_shape")
               (ok (search "cursor shape" message)))
             (ok (null (srv:display-clients display)) "the client is disconnected"))
        (ffi:close-fd socket)))))

(deftest version-one-refuses-the-version-two-shapes
  (with-cursor-shape-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-cursor-shape display socket :manager-version 1)
             (let ((serial (focus-surface display socket)))
               ;; dnd_ask is 35, a shape that exists only from version 2.
               (set-shape display socket serial 35))
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 36 object-id))
               (ok (= 1 code) "invalid_shape")
               (ok (search "version" message))))
        (ffi:close-fd socket)))))

(deftest set-cursor-withdraws-a-named-shape
  (with-cursor-shape-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-cursor-shape display socket)
             (let ((serial (focus-surface display socket)))
               (set-shape display socket serial 9)
               (ok (eq :text (srv:pointer-cursor-shape (server-object display 35))))
               (set-pointer-cursor display socket serial)
               (ok (null (srv:pointer-cursor-shape (server-object display 35)))
                   "wl_pointer.set_cursor replaces the named shape")))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Destruction and inert objects
;;; ---------------------------------------------------------------------------
;;; A shape stays in force past the end of the object that set it, and a device
;;; stays usable after its manager is gone; both are protocol requirements, as
;;; are the errors for a proxy of the wrong kind.

(deftest destroying-the-device-leaves-the-shape-in-force
  (with-cursor-shape-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-cursor-shape display socket)
             (let ((serial (focus-surface display socket)))
               (set-shape display socket serial 9)
               (send-message socket 36 0 nil) ; device.destroy
               (run-server display)
               (ok (null (server-object display 36)))
               (ok (eq :text (srv:pointer-cursor-shape (server-object display 35)))
                   "the protocol says the cursor shape remains unchanged")))
        (ffi:close-fd socket)))))

(deftest destroying-the-manager-leaves-the-device-working
  (with-cursor-shape-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-cursor-shape display socket)
             (let ((serial (focus-surface display socket)))
               (send-message socket 5 0 nil) ; manager.destroy
               (run-server display)
               (ok (null (server-object display 5)))
               (ok (null (srv:wp-cursor-shape-device-v1-manager
                          (server-object display 36))))
               (set-shape display socket serial 9)
               (ok (eq :text (srv:pointer-cursor-shape (server-object display 35))))))
        (ffi:close-fd socket)))))

(deftest releasing-the-pointer-makes-the-device-inert
  (with-cursor-shape-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-cursor-shape display socket)
             (let* ((pointer (server-object display 35))
                    (serial (focus-surface display socket)))
               (send-message socket 35 1 nil) ; wl_pointer.release
               (run-server display)
               (ok (null (srv:wp-cursor-shape-device-v1-pointer
                          (server-object display 36))))
               (set-shape display socket serial 9)
               (ok (null (srv:pointer-cursor-shape pointer))
                   "an inert device is ignored, not an error")))
        (ffi:close-fd socket)))))

(deftest get-pointer-needs-a-wl-pointer
  (with-cursor-shape-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-cursor-shape display socket)
             (send-message socket 5 1
                           (lambda (buffer)
                             (wire:put-new-id buffer 37)
                             (wire:put-object buffer 5)))
             (run-server display)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 5 object-id) "the error names the manager")
               (ok (= 0 code) "wl_display.error.invalid_object")
               (ok (search "wl_pointer" message))))
        (ffi:close-fd socket)))))

(deftest get-tablet-tool-needs-a-tablet-tool
  (with-cursor-shape-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-cursor-shape display socket)
             (send-message socket 5 2
                           (lambda (buffer)
                             (wire:put-new-id buffer 37)
                             (wire:put-object buffer 35)))
             (run-server display)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 5 object-id))
               (ok (= 0 code) "wl_display.error.invalid_object")
               (ok (search "zwp_tablet_tool_v2" message))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; The picture
;;; ---------------------------------------------------------------------------
;;; The headless compositor renders the scene into a real buffer, so this test
;;; reads pixels back from the frame rather than trusting the scene alone: a named
;;; I-beam must show white where the arrow showed black.

(deftest the-headless-compositor-draws-the-named-shape
  (with-cursor-shape-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (flet ((global (interface)
                    (global-named display interface)))
             (let ((compositor-global (global "wl_compositor"))
                   (shm-global (global "wl_shm"))
                   (seat-global (global "wl_seat"))
                   (manager-global (global "wp_cursor_shape_manager_v1")))
               (ok manager-global "the compositor advertises cursor-shape")
               (ok (= 2 (srv:global-version manager-global)))
               (send-get-registry socket 2)
               (run-server display)
               (read-events socket)
               (send-bind socket 2 (srv:global-name compositor-global)
                          "wl_compositor" 1 30)
               (send-bind socket 2 (srv:global-name shm-global) "wl_shm" 1 33)
               (send-bind socket 2 (srv:global-name seat-global) "wl_seat" 4 34)
               (send-bind socket 2 (srv:global-name manager-global)
                          "wp_cursor_shape_manager_v1" 2 5)
               (send-message socket 30 0
                             (lambda (buffer) (wire:put-new-id buffer 31)))
               (send-message socket 34 0
                             (lambda (buffer) (wire:put-new-id buffer 35)))
               (send-message socket 5 1
                             (lambda (buffer)
                               (wire:put-new-id buffer 36)
                               (wire:put-object buffer 35)))
               (run-server display)
               (read-events socket)             ; the shm formats and the seat events
               (map-surface display socket :shm-id 33 :surface-id 31)
               (read-events socket)             ; the buffer release, if there is one
               ;; The surface covers (0,0)-(8,4), so the pointer is over the client.
               (cf:inject-pointer-motion compositor 2 2)
               (let ((pointer (server-object display 35)))
                 (ok (eq (server-object display 31)
                         (srv:seat-pointer-focus
                          (srv:pointer-seat pointer)))
                     "the pointer is over the client's surface")
                 (cf:render-frame compositor)
                 (ok (= #xFF000000 (cf:frame-pixel compositor 2 2))
                     "before a shape, the arrow's black corner is under the pointer")
                 (set-shape display socket (srv:pointer-enter-serial pointer) 9)
                 (cf:render-frame compositor)
                 (ok (eq :text (scene:scene-cursor-shape
                                (cf:compositor-scene compositor)))
                     "the scene holds the I-beam")
                 (ok (= #xFFFFFFFF (cf:frame-pixel compositor 2 2))
                     "the I-beam's middle is white where the arrow was black")
                 (set-shape display socket (srv:pointer-enter-serial pointer) 1)
                 (cf:render-frame compositor)
                 (ok (eq :default (scene:scene-cursor-shape
                                   (cf:compositor-scene compositor))))
                 (ok (= #xFF000000 (cf:frame-pixel compositor 2 2))
                     "the default shape is the arrow again"))))
        (ffi:close-fd socket)))))
