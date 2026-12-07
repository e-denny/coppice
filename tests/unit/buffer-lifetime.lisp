;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; A buffer's pixels outlive its wl_buffer resource while a surface shows them.
;;;;
;;;; The protocol lets a client destroy a buffer as soon as the compositor has
;;;; released it.  A client that puts one picture on screen and then has nothing more
;;;; to draw -- a lock screen is the usual case -- does exactly that and expects the
;;;; picture to stay.  So the resource's destroy is only a note: the pool stays
;;;; mapped, and the renderer keeps its copy until the surface replaces the buffer or
;;;; dies.  These tests draw the same pixels twice across the destroy and watch the
;;;; pool's mapping to see when the pixels really go.

(in-package #:cl-user)

(defpackage #:wayland.test.buffer-lifetime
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
                #:server-object
                #:make-client-pool)
  (:documentation
   "Tests for the lifetime of a client buffer that is still on screen."))

(in-package #:wayland.test.buffer-lifetime)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------
;;;
;;; A headless compositor in a private runtime directory, a raw client socket, and
;;; the pool setup every test below uses, so each test owns its server and leaves
;;; nothing behind.

(defvar *directory-counter* 0)

(defun make-test-directory ()
  (let ((path (format nil "/tmp/cl-wayland-buffer-life-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-life-compositor ((compositor) &body body)
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width 40 :height 30
                                :display-name "buffer-life-test-0"
                                :runtime-dir ,directory)))
              (setf (cf:compositor-cursor-visible-p ,compositor) nil)
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun global-named (display interface)
  (find interface (srv:display-globals display)
        :key #'srv:global-interface :test #'string=))

(defun bind-compositor (display socket)
  "Bind wl_compositor and wl_shm, then create one surface.

DISPLAY drives the server side and SOCKET is the raw client connection.  Returns the
new surface's id, 31."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)
  (send-bind socket 2 (srv:global-name (global-named display "wl_compositor"))
             "wl_compositor" 4 30)
  (send-bind socket 2 (srv:global-name (global-named display "wl_shm"))
             "wl_shm" 1 33)
  (send-message socket 30 0 (lambda (buffer) (wire:put-new-id buffer 31)))
  (run-server display)
  (read-events socket)
  31)

(defun make-pool-and-buffer (display socket colour &key (pool-id 20) (buffer-id 21)
                                                (width 20) (height 10))
  "A wl_shm pool and a wl_buffer filled with COLOUR.

DISPLAY drives the server side and SOCKET is the raw client connection.  POOL-ID and
BUFFER-ID are the wire ids to give them, and WIDTH and HEIGHT are the buffer's size in
pixels; the defaults are the values the tests below share.  Returns the pool id and
the buffer id as two values.

The pool's descriptor is closed here, as a client closes it once the pool is made: a
pool keeps its buffer alive after wl_shm_pool.destroy, so the ids are what the test
keeps."
  (multiple-value-bind (fd size) (make-client-pool width height colour)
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
                           (wire:put-int buffer width)
                           (wire:put-int buffer height)
                           (wire:put-int buffer (* 4 width))
                           (wire:put-uint buffer srv:+wl-shm-format-argb8888+)))
           (run-server display))
      (ffi:close-fd fd)))
  (values pool-id buffer-id))

(defun attach-and-commit (display socket surface-id buffer-id)
  (send-message socket surface-id 1
                (lambda (buffer)
                  (wire:put-object buffer buffer-id)
                  (wire:put-int buffer 0)
                  (wire:put-int buffer 0)))
  (send-message socket surface-id 6 nil)
  (run-server display))

(defun destroy-pool (display socket pool-id)
  (send-message socket pool-id 1 nil)           ; wl_shm_pool.destroy
  (run-server display))

(defun destroy-buffer (display socket buffer-id)
  (send-message socket buffer-id 0 nil)         ; wl_buffer.destroy
  (run-server display))

(defun pool-mapped-p (pool)
  "Return true when POOL's pixels are still mapped.

POOL is the pool object, not its wire id: a destroyed pool's id is free to be reused,
while the object outlives it for as long as its buffers need the pixels."
  (and (srv:shm-pool-mapping pool) t))

;;; ---------------------------------------------------------------------------
;;; The pixels outlive the resource
;;; ---------------------------------------------------------------------------
;;;
;;; The pixel data must survive wl_buffer.destroy while a surface still shows it, and
;;; must be freed exactly when the surface moves on or dies.

(deftest a-destroyed-buffer-that-is-still-shown-keeps-its-pixels
  (with-life-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-compositor display socket)
             (make-pool-and-buffer display socket #xFF0000FF)
             (attach-and-commit display socket 31 21)
             (ok (= #xFF0000FF (progn (cf:render-frame compositor)
                                      (cf:frame-pixel compositor 1 1)))
                 "the buffer is on screen")
             (destroy-buffer display socket 21)
             (ok (= #xFF0000FF (progn (cf:render-frame compositor)
                                      (cf:frame-pixel compositor 1 1)))
                 "destroying a released buffer does not take the picture with it"))
        (ffi:close-fd socket)))))

(deftest the-pool-stays-mapped-until-the-surface-moves-on
  (with-life-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-compositor display socket)
             (make-pool-and-buffer display socket #xFF0000FF)
             (attach-and-commit display socket 31 21)
             (let ((pool (server-object display 20)))
               (destroy-pool display socket 20)
               (destroy-buffer display socket 21)
               (ok (pool-mapped-p pool)
                   "the pixels stay mapped while the surface shows them")
               ;; A second pool and buffer replace the first on the surface.
               (make-pool-and-buffer display socket #xFF00FF00
                                     :pool-id 22 :buffer-id 23)
               (attach-and-commit display socket 31 23)
               (ok (not (pool-mapped-p pool))
                   "replacing the buffer unmaps the pool nobody shows")
               (ok (= #xFF00FF00 (progn (cf:render-frame compositor)
                                        (cf:frame-pixel compositor 1 1)))
                   "and the new buffer is what is drawn")))
        (ffi:close-fd socket)))))

(deftest destroying-the-surface-lets-the-buffer-go
  (with-life-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-compositor display socket)
             (make-pool-and-buffer display socket #xFF0000FF)
             (attach-and-commit display socket 31 21)
             (let ((pool (server-object display 20)))
               (destroy-pool display socket 20)
               (destroy-buffer display socket 21)
               (ok (pool-mapped-p pool))
               (send-message socket 31 0 nil)   ; wl_surface.destroy
               (run-server display)
               (ok (not (pool-mapped-p pool))
                   "a surface that dies takes its last buffer with it")))
        (ffi:close-fd socket)))))

(deftest a-replaced-pending-buffer-is-finished-at-once
  (with-life-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-compositor display socket)
             (make-pool-and-buffer display socket #xFF0000FF)
             (make-pool-and-buffer display socket #xFF00FF00
                                   :pool-id 22 :buffer-id 23)
             ;; Both attaches precede the only commit: the second releases the first,
             ;; which therefore never reaches the screen and cannot be shown.
             (send-message socket 31 1
                           (lambda (buffer)
                             (wire:put-object buffer 21)
                             (wire:put-int buffer 0)
                             (wire:put-int buffer 0)))
             (send-message socket 31 1
                           (lambda (buffer)
                             (wire:put-object buffer 23)
                             (wire:put-int buffer 0)
                             (wire:put-int buffer 0)))
             (run-server display)
             (let ((pool (server-object display 20)))
               (destroy-pool display socket 20)
               (destroy-buffer display socket 21)
               (ok (not (pool-mapped-p pool))
                   "a buffer that never became current needs no holding"))
             (send-message socket 31 6 nil)
             (run-server display)
             (ok (= #xFF00FF00 (progn (cf:render-frame compositor)
                                      (cf:frame-pixel compositor 1 1)))
                 "the buffer that did commit is what is drawn"))
        (ffi:close-fd socket)))))
