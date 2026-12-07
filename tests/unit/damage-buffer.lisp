;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; wl_compositor version 4: damage_buffer.
;;;;
;;;; The only thing version 4 adds is a damage rectangle stated in the buffer's own
;;;; pixels.  It cannot be merged with surface-local damage before the commit, because
;;;; the buffer scale and the buffer transform may change in between, so the protocol
;;;; layer carries the two lists separately and the compositor converts after the
;;;; commit has made those current.  These tests read the surface's accumulated
;;;; damage after a commit and before a frame, which is exactly the moment the
;;;; conversion exists for.

(in-package #:cl-user)

(defpackage #:wayland.test.damage-buffer
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:cf #:cf)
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
   "Tests for wl_compositor v4's damage_buffer: the version gate and the conversion."))

(in-package #:wayland.test.damage-buffer)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------
;;
;; A recording compositor and a private display for each test, plus raw-protocol
;; helpers that set the scale, the transform and both kinds of damage without the
;; client library in the way.

;; Distinguishes two test directories made in the same second, so a parallel run
;; cannot hand both the same name.
(defvar *directory-counter* 0)

;; Create a private directory to hold the compositor's socket: the name carries the
;; time and the counter, and the mode is 0700 so only this user may connect.  Returns
;; the path with its trailing slash.
(defun make-test-directory ()
  (let ((path (format nil "/tmp/cl-wayland-damage-buffer-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defclass recording-compositor (cf:headless-compositor)
  ((last-commit-surface :initform nil :accessor recording-last-surface)
   (last-commit-damage :initform nil :accessor recording-last-damage))
  (:documentation
   "A compositor that remembers the damage of the last commit it saw.

The frame that follows a commit clears the surface's damage, so a test cannot read
it afterwards; ON-SURFACE-COMMIT runs after the damage is recorded and before the
frame is asked for, which is the one moment the answer exists.  The scale and the
transform are applied by then, so the remembered rectangles are in surface
coordinates."))

(defmethod cf:on-surface-commit ((compositor recording-compositor) surface)
  (setf (recording-last-surface compositor) surface
        (recording-last-damage compositor)
        (srv:surface-damage-since-frame surface))
  nil)

(defmacro with-damage-compositor ((compositor) &body body)
  "Run BODY with COMPOSITOR bound to a recording headless compositor.

The compositor has its own private socket, and the server logs only warnings, so
connect chatter does not drown the assertions.  The cursor is hidden so it cannot
damage anything itself.  Its display is closed and its runtime directory removed
afterwards, whatever BODY does."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width 100 :height 80
                                :display-name "damage-buffer-test-0"
                                :runtime-dir ,directory
                                :compositor-class 'recording-compositor)))
              (setf (cf:compositor-cursor-visible-p ,compositor) nil)
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

;; The global DISPLAY advertises for INTERFACE, or NIL when there is none.
(defun global-named (display interface)
  (find interface (srv:display-globals display)
        :key #'srv:global-interface :test #'string=))

(defun bind-compositor (display socket &key (version 4) (compositor-id 30)
                                          (shm-id 33) (surface-id 31))
  "Bind wl_compositor at VERSION and wl_shm version 1, then create one surface.

DISPLAY is pumped after each request, so the server has handled one message before
the next is written.  COMPOSITOR-ID, SHM-ID and SURFACE-ID are the client-side ids
to allocate; the surface id is what the damage helpers below take.  Returns the
events read after the surface was created."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)
  (send-bind socket 2 (srv:global-name (global-named display "wl_compositor"))
             "wl_compositor" version compositor-id)
  (send-bind socket 2 (srv:global-name (global-named display "wl_shm"))
             "wl_shm" 1 shm-id)
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (run-server display)
  (read-events socket))

(defun create-buffer (display socket &key (shm-id 33) (pool-id 20) (buffer-id 21)
                                        (width 8) (height 4)
                                        (colour #xFF0000FF))
  "Create a WIDTH by HEIGHT wl_buffer of solid COLOUR and return its id.

COLOUR is ARGB8888 as one integer, #xFF0000FF being opaque red.  SHM-ID is the
wl_shm the pool is created from; POOL-ID and BUFFER-ID are the client-side ids.
DISPLAY is pumped and SOCKET carries the requests, and the pool's descriptor is
closed whatever the server does."
  (multiple-value-bind (fd size) (make-client-pool width height colour)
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
  buffer-id)

;; Send wl_surface.attach (opcode 1) at 0,0, so the buffer's pixels sit at the origin.
(defun attach (display socket surface-id buffer-id)
  (send-message socket surface-id 1
                (lambda (buffer)
                  (wire:put-object buffer buffer-id)
                  (wire:put-int buffer 0)
                  (wire:put-int buffer 0)))
  (run-server display))

;; Send wl_surface.set_buffer_scale (opcode 8): SCALE buffer pixels make one surface
;; pixel.
(defun set-buffer-scale (display socket surface-id scale)
  (send-message socket surface-id 8
                (lambda (buffer) (wire:put-int buffer scale)))
  (run-server display))

;; Send wl_surface.set_buffer_transform (opcode 7), a wl_output.transform value.
(defun set-buffer-transform (display socket surface-id transform)
  (send-message socket surface-id 7
                (lambda (buffer) (wire:put-int buffer transform)))
  (run-server display))

(defun damage (display socket surface-id x y width height)
  "Send wl_surface.damage (opcode 2) with X, Y, WIDTH and HEIGHT in surface coordinates.

DISPLAY is pumped so the server has handled the request before this returns."
  (send-message socket surface-id 2
                (lambda (buffer)
                  (wire:put-int buffer x)
                  (wire:put-int buffer y)
                  (wire:put-int buffer width)
                  (wire:put-int buffer height)))
  (run-server display))

(defun damage-buffer (display socket surface-id x y width height)
  "Send wl_surface.damage_buffer (opcode 9), with the rectangle in the buffer's pixels.

X, Y, WIDTH and HEIGHT are unaffected by the buffer scale and the buffer transform.
DISPLAY is pumped so the server has handled the request before this returns."
  (send-message socket surface-id 9
                (lambda (buffer)
                  (wire:put-int buffer x)
                  (wire:put-int buffer y)
                  (wire:put-int buffer width)
                  (wire:put-int buffer height)))
  (run-server display))

;; Send wl_surface.commit (opcode 6) and pump DISPLAY: this is the moment the pending
;; state, including both damage lists, becomes current.
(defun commit (display socket surface-id)
  (send-message socket surface-id 6 nil)
  (run-server display))

(defun surface-damage (compositor surface-id)
  "The damage COMPOSITOR recorded for SURFACE-ID's last commit, in surface coordinates.

The buffer-local rectangles have been converted and both kinds kept, in the order
the client sent them.  Fails the current test when the last commit was on another
surface, since the recorded damage would then belong to that commit.  Returns the
list of (X Y WIDTH HEIGHT) rectangles, or NIL when nothing was damaged."
  (ok (= surface-id
         (srv:resource-id (or (recording-last-surface compositor)
                              (error "no commit was recorded"))))
      (format nil "the last commit was on surface ~D" surface-id))
  (recording-last-damage compositor))

;;; ---------------------------------------------------------------------------
;;; The version
;;; ---------------------------------------------------------------------------
;;
;; The version gate: a client may send damage_buffer only on a wl_compositor bound
;; at version 4, and one that binds below it gets an error rather than silence.

(deftest the-compositor-advertises-version-4
  (with-damage-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (global (global-named display "wl_compositor")))
      (ok (= 4 (srv:global-version global))
          "a client may bind wl_compositor version 4 now"))))

(deftest damage-buffer-below-version-4-is-invalid-method
  (with-damage-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-compositor display socket :version 3)
             (damage-buffer display socket 31 0 0 4 4)
             (let ((error (error-reply (read-events socket))))
               (ok (equal '(31 1) (subseq error 0 2))
                   "the request needs version 4, and the object is version 3")
               (ok (search "damage_buffer" (third error))
                   "and the message names the request")))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; The conversion
;;; ---------------------------------------------------------------------------
;;
;; Buffer pixels become surface coordinates at the commit, once the scale and the
;; transform are current: the rectangle is divided by the scale, mapped through the
;; transform rather than dropped, and whatever falls outside the buffer is clipped.

(deftest damage-buffer-is-divided-by-the-buffer-scale
  (with-damage-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-compositor display socket)
             (create-buffer display socket)
             (attach display socket 31 21)
             ;; An 8x4 buffer at scale 2 covers a 4x2 surface, so one buffer pixel
             ;; is half a surface pixel.
             (set-buffer-scale display socket 31 2)
             (damage-buffer display socket 31 2 0 4 4)
             (commit display socket 31)
             (ok (equal '((1 0 2 2)) (surface-damage compositor 31))
                 "a scale of 2 halves the rectangle"))
        (ffi:close-fd socket)))))

(deftest damage-buffer-follows-a-quarter-turn
  (with-damage-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-compositor display socket)
             (create-buffer display socket)
             (attach display socket 31 21)
             ;; 8x4 turned 90 CCW is a 4x8 surface; the buffer's top two rows
             ;; (0 0 8 2) become a two-pixel-wide column at the left, full height.
             (set-buffer-transform display socket 31 1)
             (damage-buffer display socket 31 0 0 8 2)
             (commit display socket 31)
             (ok (equal '((0 0 2 8)) (surface-damage compositor 31))
                 "a quarter turn maps the rectangle rather than dropping it"))
        (ffi:close-fd socket)))))

(deftest damage-buffer-is-clipped-to-the-buffer
  (with-damage-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-compositor display socket)
             (create-buffer display socket)
             (attach display socket 31 21)
             (damage-buffer display socket 31 -4 -4 8 8)
             (commit display socket 31)
             (ok (equal '((0 0 4 4)) (surface-damage compositor 31))
                 "the part outside the buffer is dropped, as the protocol says"))
        (ffi:close-fd socket)))))

(deftest both-kinds-of-damage-survive-one-commit
  (with-damage-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-compositor display socket)
             (create-buffer display socket)
             (attach display socket 31 21)
             (damage display socket 31 0 0 1 1)
             (damage-buffer display socket 31 2 2 2 2)
             (commit display socket 31)
             (ok (equal '((0 0 1 1) (2 2 2 2)) (surface-damage compositor 31))
                 "surface-local and buffer-local damage are two statements, both kept"))
        (ffi:close-fd socket)))))

(deftest a-damage-buffer-rectangle-with-no-area-is-ignored
  (with-damage-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-compositor display socket)
             (create-buffer display socket)
             (attach display socket 31 21)
             (damage-buffer display socket 31 0 0 0 4)
             (damage-buffer display socket 31 0 0 4 -1)
             (commit display socket 31)
             (ok (null (surface-damage compositor 31))
                 "an empty rectangle changed no pixels"))
        (ffi:close-fd socket)))))

(deftest damage-buffer-without-a-buffer-changes-nothing
  (with-damage-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-compositor display socket)
             ;; No attach: there is no buffer for the rectangle to be stated in, and
             ;; an unmapped surface commits no pixels, so no commit is recorded.
             (damage-buffer display socket 31 0 0 4 4)
             (commit display socket 31)
             (ok (null (recording-last-surface compositor))
                 "an unmapped surface is not painted, so nothing is damaged")
             (ok (not (srv:surface-mapped-p (server-object display 31)))))
        (ffi:close-fd socket)))))
