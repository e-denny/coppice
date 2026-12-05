;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; wlr-layer-shell: the protocol on the wire, and the compositor's placement.
;;;;
;;;; The wire tests use two raw connections and the server's own objects, in the
;;;; style of tests/unit/data-device.lisp: what a configure event contains and what
;;;; the state machine believes are two different claims, and both are checked.
;;;;
;;;; The placement tests use a headless compositor and faked layer surfaces (the
;;;; trick tests/unit/tinywl.lisp uses): a node's position and the configure it was
;;;; sent are the compositor's answer, and arithmetic is easier to read as numbers
;;;; than as a screenshot.

(in-package #:cl-user)

(defpackage #:wayland.test.layer-shell
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:scene #:cf.scene)
                    (#:ffi #:wayland.ffi)
                    (#:wire #:wayland.wire)
                    (#:wlr #:wlr-layer-shell-unstable-v1)
                    (#:xdg #:xdg-shell))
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
   "Tests for wlr-layer-shell: state, the configure handshake, and placement."))

(in-package #:wayland.test.layer-shell)

;;; ---------------------------------------------------------------------------
;;; Raw-wire fixtures
;;; ---------------------------------------------------------------------------

(defmacro with-layer-display ((display) &body body)
  "A display offering wl_shm (1), wl_compositor (2), wl_seat (3) and the layer
shell (4)."
  `(with-seat-display (,display)
     (srv:add-layer-shell-global ,display)
     (locally ,@body)))

(defun bind-layer (display socket &key (compositor-id 30) (layer-id 5) (shm-id 33)
                                    (surface-id 31))
  "get_registry, then bind wl_compositor, wl_shm and zwlr_layer_shell_v1."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)                          ; four global announcements
  (send-bind socket 2 1 "wl_shm" 1 shm-id)
  (send-bind socket 2 2 "wl_compositor" 1 compositor-id)
  (send-bind socket 2 4 "zwlr_layer_shell_v1" 4 layer-id)
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (run-server display)
  (read-events socket)                          ; the two shm format events
  socket)

(defun get-layer-surface (display socket &key (layer-id 5) (surface-id 31)
                                             (layer-surface-id 32) output
                                             (layer 2) (namespace "test-panel"))
  "zwlr_layer_shell_v1.get_layer_surface (opcode 0)."
  (send-message socket layer-id 0
                (lambda (buffer)
                  (wire:put-new-id buffer layer-surface-id)
                  (wire:put-object buffer surface-id)
                  (wire:put-object buffer output)
                  (wire:put-uint buffer layer)
                  (wire:put-string buffer namespace)))
  (run-server display))

(defun commit (display socket &optional (surface-id 31))
  "wl_surface.commit."
  (send-message socket surface-id 6 nil)
  (run-server display))

(defun set-layer-size (display socket width height &key (layer-surface-id 32))
  "zwlr_layer_surface_v1.set_size (opcode 0)."
  (send-message socket layer-surface-id 0
                (lambda (buffer)
                  (wire:put-uint buffer width)
                  (wire:put-uint buffer height)))
  (run-server display))

(defun set-layer-anchor (display socket anchor &key (layer-surface-id 32))
  "zwlr_layer_surface_v1.set_anchor (opcode 1)."
  (send-message socket layer-surface-id 1
                (lambda (buffer) (wire:put-uint buffer anchor)))
  (run-server display))

(defun set-layer-exclusive-zone (display socket zone &key (layer-surface-id 32))
  "zwlr_layer_surface_v1.set_exclusive_zone (opcode 2)."
  (send-message socket layer-surface-id 2
                (lambda (buffer) (wire:put-int buffer zone)))
  (run-server display))

(defun set-layer-margin (display socket top right bottom left
                         &key (layer-surface-id 32))
  "zwlr_layer_surface_v1.set_margin (opcode 3)."
  (send-message socket layer-surface-id 3
                (lambda (buffer)
                  (wire:put-int buffer top)
                  (wire:put-int buffer right)
                  (wire:put-int buffer bottom)
                  (wire:put-int buffer left)))
  (run-server display))

(defun set-layer-keyboard-interactivity (display socket interactivity
                                         &key (layer-surface-id 32))
  "zwlr_layer_surface_v1.set_keyboard_interactivity (opcode 4)."
  (send-message socket layer-surface-id 4
                (lambda (buffer) (wire:put-uint buffer interactivity)))
  (run-server display))

(defun set-layer-layer (display socket layer &key (layer-surface-id 32))
  "zwlr_layer_surface_v1.set_layer (opcode 8)."
  (send-message socket layer-surface-id 8
                (lambda (buffer) (wire:put-uint buffer layer)))
  (run-server display))

(defun ack-layer-configure (display socket serial &key (layer-surface-id 32))
  "zwlr_layer_surface_v1.ack_configure (opcode 6)."
  (send-message socket layer-surface-id 6
                (lambda (buffer) (wire:put-uint buffer serial)))
  (run-server display))

(defun read-layer-configure (socket)
  "One zwlr_layer_surface_v1.configure, as (values SERIAL WIDTH HEIGHT)."
  (let ((events (read-events socket)))
    (ok (= 1 (length events))
        (format nil "one configure expected, got ~D message~:P"
                (length events)))
    (destructuring-bind (id opcode reader) (first events)
      (ok (= 32 id) "the configure arrives on the layer surface")
      (ok (= 0 opcode) "zwlr_layer_surface_v1.configure is opcode 0")
      (values (wire:read-uint reader)
              (wire:read-uint reader)
              (wire:read-uint reader)))))

(defun make-test-buffer (display socket &key (shm-id 33) (pool-id 20)
                                          (buffer-id 21) (width 8) (height 4))
  "A real WIDTH x HEIGHT ARGB8888 buffer on the fixture's wl_shm."
  (multiple-value-bind (fd size) (make-client-pool width height #xFF00FF00)
    (unwind-protect
         (progn
           (send-create-pool socket pool-id fd size :shm-id shm-id)
           (run-server display)
           (send-create-buffer socket pool-id buffer-id 0 width height
                               (* 4 width) srv:+wl-shm-format-argb8888+)
           (run-server display))
      (ffi:close-fd fd))))

;;; ---------------------------------------------------------------------------
;;; The protocol
;;; ---------------------------------------------------------------------------

(deftest a-layer-surface-gets-a-configure-on-its-first-commit
  (with-layer-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-layer display socket)
             (get-layer-surface display socket)
             ;; A zero size asks the compositor to assign the dimension, so the
             ;; protocol requires both opposite anchors on each axis.
             (set-layer-anchor display socket 15)
             (set-layer-size display socket 0 0)
             (commit display socket)
             (multiple-value-bind (serial width height) (read-layer-configure socket)
               (ok (= 0 width) "the default requested size is zero in both axes")
               (ok (= 0 height))
               (let* ((layer-surface (server-object display 32))
                      (manager (server-object display 5))
                      (surface (server-object display 31)))
                 (ok (eq surface (srv:zwlr-layer-surface-v1-surface layer-surface))
                     "the layer surface points at its wl_surface")
                 (ok (eq layer-surface (srv:surface-shell-surface surface))
                     "the wl_surface's role is the layer surface")
                 (ok (eq layer-surface (first (srv:zwlr-layer-shell-v1-surfaces manager))))
                 (ok (eq :top (srv:layer-surface-layer layer-surface))
                     "the layer from get_layer_surface is the committed one")
                 (ok (equal "test-panel"
                            (srv:zwlr-layer-surface-v1-namespace layer-surface)))
                 (ok (srv:zwlr-layer-surface-v1-configured-p layer-surface))
                 (ok (not (srv:zwlr-layer-surface-v1-acknowledged-p layer-surface))
                     "a configure is not an ack")
                 (ok (equal (list serial)
                            (srv:zwlr-layer-surface-v1-pending-serials layer-surface))
                     "the serial is kept for the ack to match"))
               (ack-layer-configure display socket serial)
               (let ((layer-surface (server-object display 32)))
                 (ok (srv:zwlr-layer-surface-v1-acknowledged-p layer-surface))
                 (ok (= 1 (srv:zwlr-layer-surface-v1-ack-count layer-surface)))
                 (ok (null (srv:zwlr-layer-surface-v1-pending-serials layer-surface))
                     "acking consumes the serial"))))
        (ffi:close-fd socket)))))

(deftest a-buffer-before-the-first-ack-is-refused
  (with-layer-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-layer display socket)
             (make-test-buffer display socket)
             (get-layer-surface display socket)
             (attach-buffer socket 21 31)
             (commit display socket)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 32 object-id) "the error names the layer surface")
               (ok (= 0 code)
                   "zwlr_layer_surface_v1.error.invalid_surface_state")
               (ok (search "acknowledged" message)))
             (ok (null (srv:display-clients display)) "the client is disconnected"))
        (ffi:close-fd socket)))))

(deftest a-zero-size-without-opposite-anchors-is-refused
  (with-layer-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-layer display socket)
             (get-layer-surface display socket)
             ;; Anchored top and left only: a zero width has no second edge to span
             ;; to, which the protocol calls invalid_size.
             (set-layer-anchor display socket 5)
             (set-layer-size display socket 0 30)
             (commit display socket)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 32 object-id))
               (ok (= 1 code) "zwlr_layer_surface_v1.error.invalid_size")
               (ok (search "zero width" message))))
        (ffi:close-fd socket)))))

(deftest every-request-is-applied-at-the-next-commit
  (with-layer-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-layer display socket)
             (get-layer-surface display socket)
             (set-layer-size display socket 100 30)
             (set-layer-anchor display socket 15)
             (set-layer-exclusive-zone display socket 12)
             (set-layer-margin display socket 1 2 3 4)
             (set-layer-keyboard-interactivity display socket 1)
             (set-layer-layer display socket 3)
             (let ((layer-surface (server-object display 32)))
               (ok (eq :top (srv:layer-surface-layer layer-surface))
                   "nothing is applied before the commit")
               (let ((pending (srv:zwlr-layer-surface-v1-pending layer-surface)))
                 (ok (equal '(100 30)
                            (list (srv:layer-surface-state-width pending)
                                  (srv:layer-surface-state-height pending)))
                     "the requested size waits in the pending state")))
             (commit display socket)
             (multiple-value-bind (serial width height) (read-layer-configure socket)
               (declare (ignore serial))
               (ok (= 100 width) "the requested size is what the default policy echoes")
               (ok (= 30 height)))
             (let ((layer-surface (server-object display 32)))
               (ok (eq :overlay (srv:layer-surface-layer layer-surface)))
               (ok (= 15 (srv:layer-surface-anchor layer-surface)))
               (ok (= 12 (srv:layer-surface-exclusive-zone layer-surface)))
               (ok (equal '(1 2 3 4)
                          (multiple-value-list
                           (srv:layer-surface-margins layer-surface))))
               (ok (eq :exclusive
                       (srv:layer-surface-keyboard-interactivity layer-surface)))))
        (ffi:close-fd socket)))))

(deftest an-invalid-layer-is-refused
  (with-layer-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-layer display socket)
             (get-layer-surface display socket :layer 9)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 5 object-id) "the error names the manager")
               (ok (= 1 code) "zwlr_layer_shell_v1.error.invalid_layer")
               (ok (search "not a layer" message))))
        (ffi:close-fd socket)))))

(deftest an-invalid-anchor-bitfield-is-refused
  (with-layer-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-layer display socket)
             (get-layer-surface display socket)
             (set-layer-anchor display socket 16)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 32 object-id))
               (ok (= 2 code) "zwlr_layer_surface_v1.error.invalid_anchor")
               (ok (search "anchor bitfield" message))))
        (ffi:close-fd socket)))))

(deftest an-unknown-keyboard-interactivity-is-refused
  (with-layer-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-layer display socket)
             (get-layer-surface display socket)
             (set-layer-keyboard-interactivity display socket 7)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 32 object-id))
               (ok (= 3 code)
                   "zwlr_layer_surface_v1.error.invalid_keyboard_interactivity")
               (ok (search "interactivity" message))))
        (ffi:close-fd socket)))))

(deftest an-ack-for-a-serial-that-was-never-sent-is-refused
  (with-layer-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-layer display socket)
             (get-layer-surface display socket)
             (ack-layer-configure display socket 12345)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 32 object-id))
               (ok (= 0 code)
                   "zwlr_layer_surface_v1.error.invalid_surface_state")
               (ok (search "never sent" message))))
        (ffi:close-fd socket)))))

(deftest a-second-role-on-the-same-surface-is-refused
  (with-layer-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-layer display socket)
             (get-layer-surface display socket)
             (get-layer-surface display socket :layer-surface-id 34)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 5 object-id))
               (ok (= 0 code) "zwlr_layer_shell_v1.error.role")
               (ok (search "already has a role" message))))
        (ffi:close-fd socket)))))

(deftest destroying-the-layer-surface-returns-the-surface-to-no-role
  (with-layer-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-layer display socket)
             (get-layer-surface display socket)
             (send-message socket 32 7 nil)     ; zwlr_layer_surface_v1.destroy
             (run-server display)
             (let ((surface (server-object display 31))
                   (manager (server-object display 5)))
               (ok (null (srv:surface-shell-surface surface))
                   "the wl_surface has no role again")
               (ok (null (srv:zwlr-layer-shell-v1-surfaces manager))
                   "the manager forgot the layer surface")))
        (ffi:close-fd socket)))))

(deftest closing-a-layer-surface-sends-closed-once
  (with-layer-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-layer display socket)
             (get-layer-surface display socket)
             (let ((layer-surface (server-object display 32)))
               (ok (srv:close-layer-surface layer-surface)
                   "the compositor can close a layer surface")
               (ok (srv:zwlr-layer-surface-v1-closed-p layer-surface))
               (ok (not (srv:close-layer-surface layer-surface))
                   "closing twice sends nothing the second time")
               (run-server display)
               (let ((events (read-events socket)))
                 (ok (= 1 (length events))
                     "exactly one closed event")
                 (destructuring-bind (id opcode reader) (first events)
                   (declare (ignore reader))
                   (ok (= 32 id))
                   (ok (= 1 opcode) "zwlr_layer_surface_v1.closed is opcode 1")))
               ;; A commit after close changes nothing and is not an error.
               (set-layer-size display socket 10 10)
               (commit display socket)
               (ok (null (read-events socket :timeout 0.05))
                   "further changes are ignored")))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; A popup parent can be a layer surface
;;; ---------------------------------------------------------------------------

(defun bind-layer-xdg (display socket &key (compositor-id 3) (wm-base-id 4)
                                          (layer-id 5) (surface-id 31))
  "Bind wl_compositor, xdg_wm_base and zwlr_layer_shell_v1, and make a surface."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)                          ; four globals
  (send-bind socket 2 2 "wl_compositor" 1 compositor-id)
  ;; The layer shell was registered first, so it is global 4 and xdg_wm_base 5.
  (send-bind socket 2 5 "xdg_wm_base" 1 wm-base-id)
  (send-bind socket 2 4 "zwlr_layer_shell_v1" 4 layer-id)
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (run-server display)
  socket)

(deftest a-layer-surface-can-be-a-popups-parent
  (with-layer-display (display)
    (srv:add-global display
                    :interface "xdg_wm_base"
                    :version 1
                    :resource-class 'srv:xdg-wm-base)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-layer-xdg display socket)
             (get-layer-surface display socket)
             ;; An xdg_positioner, then a popup made with a null parent: the case
             ;; the layer shell's get_popup exists to answer.
             (send-message socket 4 1
                           (lambda (buffer) (wire:put-new-id buffer 30)))
             (send-message socket 30 1          ; xdg_positioner.set_size
                           (lambda (buffer)
                             (wire:put-int buffer 100)
                             (wire:put-int buffer 50)))
             (send-message socket 30 2          ; xdg_positioner.set_anchor_rect
                           (lambda (buffer)
                             (wire:put-int buffer 0)
                             (wire:put-int buffer 0)
                             (wire:put-int buffer 1)
                             (wire:put-int buffer 1)))
             (send-message socket 3 0
                           (lambda (buffer) (wire:put-new-id buffer 40)))
             (send-message socket 4 2
                           (lambda (buffer)
                             (wire:put-new-id buffer 41)
                             (wire:put-object buffer 40)))
             (send-message socket 41 2
                           (lambda (buffer)
                             (wire:put-new-id buffer 42)
                             (wire:put-object buffer nil)
                             (wire:put-object buffer 30)))
             (run-server display)
             ;; The layer surface adopts it.
             (send-message socket 32 5
                           (lambda (buffer) (wire:put-object buffer 42)))
             (run-server display)
             (let ((popup (server-object display 42))
                   (layer-surface (server-object display 32)))
               (ok (eq layer-surface (srv:xdg-popup-layer-parent popup))
                   "the popup's layer parent is the layer surface")
               (ok (null (srv:xdg-popup-parent popup))
                   "it has no xdg_surface parent")
               (ok (eq (server-object display 31)
                       (srv:popup-parent-surface popup))
                   "placement asks for the layer surface's wl_surface"))
             ;; The popup's initial commit is answered now that it has a parent:
             ;; xdg_popup.configure and xdg_surface.configure.
             (commit display socket 40)
             (let ((events (read-events socket)))
               (ok (= 2 (length events))
                   "a popup configure and its xdg_surface configure")
               (destructuring-bind ((popup-id popup-opcode popup-reader)
                                    (shell-id shell-opcode shell-reader))
                   events
                 (declare (ignore shell-reader))
                 (ok (= 42 popup-id))
                 (ok (= 0 popup-opcode) "xdg_popup.configure")
                 (ok (= 100 (third (list (wire:read-int popup-reader)
                                         (wire:read-int popup-reader)
                                         (wire:read-int popup-reader)
                                         (wire:read-int popup-reader)))))
                 (ok (= 41 shell-id))
                 (ok (= 0 shell-opcode) "xdg_surface.configure"))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Placement policy: a headless compositor and faked layer surfaces
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)
(defvar *fake-id* 1000)

(defun make-test-directory ()
  (let ((path (format nil "/tmp/cl-wayland-layer-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-layer-compositor ((compositor &key (width 1000) (height 600)
                                            class)
                                 &body body)
  "A headless compositor on a private socket, and a quiet server."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width ,width :height ,height
                                :display-name "layer-test-0"
                                :runtime-dir ,directory
                                :compositor-class ,(or class ''cf:headless-compositor))))
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defclass recording-layer-surface (srv:zwlr-layer-surface-v1)
  ((configures :initform nil :accessor recording-layer-surface-configures)
   (closed-p :initform nil :accessor recording-layer-surface-closed-p))
  (:documentation "A layer surface that keeps its configures and its close."))

(defmethod wlr:zwlr-layer-surface-v1.configure
    ((layer-surface recording-layer-surface) serial width height)
  (declare (ignore serial))
  (push (list width height) (recording-layer-surface-configures layer-surface)))

(defmethod wlr:zwlr-layer-surface-v1.closed ((layer-surface recording-layer-surface))
  (setf (recording-layer-surface-closed-p layer-surface) t))

(defun configure-shapes (layer-surface)
  "Every configure LAYER-SURFACE recorded, newest first, as (WIDTH HEIGHT)."
  (recording-layer-surface-configures layer-surface))

(defun add-test-node (compositor surface &key (mapped t))
  "Put SURFACE in COMPOSITOR's scene and in its surface list, as a commit would."
  (setf (cf:compositor-surfaces compositor)
        (append (cf:compositor-surfaces compositor) (list surface)))
  (setf (srv:surface-owner surface)
        (make-instance 'cf:cf-compositor :client (srv::resource-client surface)
                                         :id (incf *fake-id*) :interface nil
                                         :version 1 :headless compositor))
  (setf (srv:surface-committed-p surface) t
        (srv:surface-mapped-p surface) mapped)
  (when mapped
    (let ((node (scene:scene-add-node (cf:compositor-scene compositor)
                                      (scene:make-buffer-node surface))))
      (setf (cf:surface-scene-node surface) node)
      node)))

(defun fake-layer-surface (compositor &key (layer :top) (anchor 0)
                                          (width 0) (height 0)
                                          (margins '(0 0 0 0)) (zone 0)
                                          (interactivity :none)
                                          (mapped t) (configured t))
  "A layer surface with a committed state, a mapped node, and a recording client.

The state is what a commit would have made current; CONFIGURED T records a configure
at the requested size, which is the state a client is in after the handshake and
before the compositor has arranged it."
  (let* ((display (cf:compositor-display compositor))
         (client (make-instance 'srv:client :id 99 :display display :fd -1))
         (surface (make-instance 'cf:cf-surface :client client
                                 :id (incf *fake-id*) :interface nil :version 1))
         (layer-surface (make-instance 'recording-layer-surface
                                       :client client :id (incf *fake-id*)
                                       :interface nil :version 4))
         (state (srv:make-layer-surface-state)))
    (setf (srv:layer-surface-state-layer state) layer
          (srv:layer-surface-state-width state) width
          (srv:layer-surface-state-height state) height
          (srv:layer-surface-state-anchor state) anchor
          (srv:layer-surface-state-exclusive-zone state) zone
          (srv:layer-surface-state-margin-top state) (first margins)
          (srv:layer-surface-state-margin-right state) (second margins)
          (srv:layer-surface-state-margin-bottom state) (third margins)
          (srv:layer-surface-state-margin-left state) (fourth margins)
          (srv:layer-surface-state-keyboard-interactivity state) interactivity)
    (setf (srv:zwlr-layer-surface-v1-state layer-surface) state
          (srv:zwlr-layer-surface-v1-pending layer-surface) state
          (srv:surface-shell-surface surface) layer-surface
          (srv:zwlr-layer-surface-v1-surface layer-surface) surface)
    (add-test-node compositor surface :mapped mapped)
    (setf (srv:zwlr-layer-surface-v1-mapped-p layer-surface) mapped)
    (when configured
      (srv:configure-layer-surface layer-surface width height))
    layer-surface))

(defun fake-window-node (compositor)
  "A plain mapped surface node, which the stack treats as an ordinary window."
  (let* ((display (cf:compositor-display compositor))
         (client (make-instance 'srv:client :id 98 :display display :fd -1))
         (surface (make-instance 'cf:cf-surface :client client
                                 :id (incf *fake-id*) :interface nil :version 1)))
    (add-test-node compositor surface)))

(defun node-index (compositor node)
  (position node (scene:node-children (scene:scene-root (cf:compositor-scene compositor)))
            :test #'eq))

(deftest a-bar-across-the-top-takes-the-whole-width
  (with-layer-compositor (compositor :width 1000 :height 600)
    (let* ((layer-surface (fake-layer-surface compositor
                                              :layer :top
                                              :anchor 13              ; top, left, right
                                              :width 0 :height 30
                                              :zone 30))
           (surface (srv:zwlr-layer-surface-v1-surface layer-surface))
           (node (cf:surface-scene-node surface)))
      (cf:arrange-layer-surfaces compositor)
      (ok (equal '(1000 30) (first (configure-shapes layer-surface)))
          "a zero width anchored left-to-right is the output's width")
      (ok (= 0 (scene:node-x node)))
      (ok (= 0 (scene:node-y node)))
      (multiple-value-bind (x y width height) (cf:layer-usable-area compositor)
        (ok (= 0 x))
        (ok (= 30 y) "the bar reserved its zone plus margin")
        (ok (= 1000 width))
        (ok (= 570 height))))))

(deftest a-notch-zone-zero-surface-moves-out-of-the-bars-way
  (with-layer-compositor (compositor :width 1000 :height 600)
    (fake-layer-surface compositor :layer :top :anchor 1 :width 0 :height 30 :zone 30)
    (let* ((notification (fake-layer-surface compositor
                                             :layer :overlay
                                             :anchor 5   ; top-left
                                             :width 200 :height 40
                                             :zone 0))
           (surface (srv:zwlr-layer-surface-v1-surface notification))
           (node (cf:surface-scene-node surface)))
      (cf:arrange-layer-surfaces compositor)
      (ok (= 0 (scene:node-x node)))
      (ok (= 30 (scene:node-y node))
          "a zero zone places the surface inside the usable area"))))

(deftest margins-measure-from-the-anchored-edges
  (with-layer-compositor (compositor :width 1000 :height 600)
    (let* ((panel (fake-layer-surface compositor
                                      :layer :bottom
                                      :anchor 10          ; bottom-right
                                      :width 100 :height 50
                                      :margins '(0 25 10 0)
                                      :zone -1))
           (node (cf:surface-scene-node
                  (srv:zwlr-layer-surface-v1-surface panel))))
      (cf:arrange-layer-surfaces compositor)
      (ok (= 875 (scene:node-x node)) "1000 - 100 - 25")
      (ok (= 540 (scene:node-y node)) "600 - 50 - 10"))))

(deftest an-unanchored-surface-is-centred
  (with-layer-compositor (compositor :width 1000 :height 600)
    (let* ((dialogue (fake-layer-surface compositor :width 200 :height 100 :zone -1))
           (node (cf:surface-scene-node
                  (srv:zwlr-layer-surface-v1-surface dialogue))))
      (cf:arrange-layer-surfaces compositor)
      (ok (= 400 (scene:node-x node)))
      (ok (= 250 (scene:node-y node))))))

(deftest a-corner-zone-reserves-nothing
  (with-layer-compositor (compositor :width 1000 :height 600)
    (fake-layer-surface compositor :layer :top :anchor 5  ; top-left corner
                          :width 100 :height 20 :zone 40)
    (multiple-value-bind (x y width height) (cf:layer-usable-area compositor)
      (declare (ignore x width height))
      (ok (= 0 y)
          "the protocol treats a corner-anchored positive zone as zero"))))

(deftest layers-stack-around-ordinary-windows
  (with-layer-compositor (compositor)
    (let* ((window (fake-window-node compositor))
           (background (fake-layer-surface compositor :layer :background
                                            :width 10 :height 10 :zone -1))
           (bottom (fake-layer-surface compositor :layer :bottom
                                      :width 10 :height 10 :zone -1))
           (top (fake-layer-surface compositor :layer :top
                                 :width 10 :height 10 :zone -1))
           (overlay (fake-layer-surface compositor :layer :overlay
                                       :width 10 :height 10 :zone -1)))
      (cf:arrange-layer-surfaces compositor)
      (let ((window-index (node-index compositor window))
            (background-index (node-index compositor
                                          (cf:surface-scene-node
                                           (srv:zwlr-layer-surface-v1-surface
                                            background))))
            (bottom-index (node-index compositor
                                      (cf:surface-scene-node
                                       (srv:zwlr-layer-surface-v1-surface bottom))))
            (top-index (node-index compositor
                                   (cf:surface-scene-node
                                    (srv:zwlr-layer-surface-v1-surface top))))
            (overlay-index (node-index compositor
                                       (cf:surface-scene-node
                                        (srv:zwlr-layer-surface-v1-surface overlay)))))
        (ok (< background-index bottom-index))
        (ok (< bottom-index window-index))
        (ok (< window-index top-index))
        (ok (< top-index overlay-index))))))

(deftest a-window-that-maps-after-a-panel-goes-under-it
  (with-layer-compositor (compositor)
    (let* ((panel (fake-layer-surface compositor :layer :top
                                      :width 1000 :height 30 :zone 30))
           (panel-node (cf:surface-scene-node
                        (srv:zwlr-layer-surface-v1-surface panel))))
      (cf:arrange-layer-surfaces compositor)
      ;; A window opening after the panel: the node is added on top, which is what a
      ;; mapping does, and ON-NEW-TOPLEVEL then puts it in the windows' band.
      (let ((window (fake-window-node compositor)))
        (cf:raise-window-with-popups compositor window)
        (ok (< (node-index compositor window) (node-index compositor panel-node))
            "the new window is below the top layer")))))

(deftest raising-a-window-does-not-lift-it-over-a-panel
  (with-layer-compositor (compositor)
    (let* ((window (fake-window-node compositor))
           (panel (fake-layer-surface compositor :layer :top
                                      :width 1000 :height 30 :zone 30))
           (overlay (fake-layer-surface compositor :layer :overlay
                                        :width 50 :height 50 :zone -1))
           (panel-node (cf:surface-scene-node
                        (srv:zwlr-layer-surface-v1-surface panel)))
           (overlay-node (cf:surface-scene-node
                          (srv:zwlr-layer-surface-v1-surface overlay))))
      (cf:arrange-layer-surfaces compositor)
      (cf:raise-window-with-popups compositor window)
      (ok (< (node-index compositor window) (node-index compositor panel-node))
          "a raised window stays below the top layer")
      (ok (< (node-index compositor panel-node) (node-index compositor overlay-node))
          "and the overlay layer stays above them both"))))

(deftest a-window-still-rises-to-the-top-with-no-layers-above-it
  (with-layer-compositor (compositor)
    (let* ((background (fake-layer-surface compositor :layer :background
                                           :width 100 :height 100 :zone -1))
           (background-node (cf:surface-scene-node
                             (srv:zwlr-layer-surface-v1-surface background)))
           (window (fake-window-node compositor)))
      (cf:arrange-layer-surfaces compositor)
      (cf:raise-window-with-popups compositor window)
      (ok (> (node-index compositor window) (node-index compositor background-node))
          "with nothing above the windows, a raise is a raise"))))

(defclass area-recording-compositor (cf:headless-compositor)
  ((areas :initform nil :accessor recording-areas))
  (:documentation "A compositor that remembers each usable area it was told about."))

(defmethod cf:usable-area-changed ((compositor area-recording-compositor) output
                                   x y width height)
  (declare (ignore output))
  (push (list x y width height) (recording-areas compositor)))

(deftest the-usable-area-is-announced-when-it-changes
  (with-layer-compositor (compositor :class 'area-recording-compositor)
    (cf:arrange-layer-surfaces compositor)
    (ok (equal '((0 0 1000 600)) (recording-areas compositor))
        "the first arrangement announces the whole output")
    (cf:arrange-layer-surfaces compositor)
    (ok (equal '((0 0 1000 600)) (recording-areas compositor))
        "an unchanged area is not announced again")
    (fake-layer-surface compositor :layer :top :anchor 13
                        :width 0 :height 30 :zone 30)
    (cf:arrange-layer-surfaces compositor)
    (ok (equal '((0 30 1000 570) (0 0 1000 600)) (recording-areas compositor))
        "a bar's zone shrinks the area and says so once")))

(deftest a-cascade-starts-inside-the-usable-area
  (with-layer-compositor (compositor :width 1000 :height 600)
    (fake-layer-surface compositor :layer :top :anchor 13
                        :width 0 :height 30 :zone 30)
    (cf:arrange-layer-surfaces compositor)
    (let* ((client (make-instance 'srv:client
                                  :id 97 :display (cf:compositor-display compositor)
                                  :fd -1))
           (surface (make-instance 'cf:cf-surface :client client
                                   :id (incf *fake-id*) :interface nil :version 1))
           (node (cf:on-new-toplevel compositor surface)))
      (ok (= 0 (scene:node-x node)))
      (ok (= 30 (scene:node-y node))
          "the first cascade position is the usable area's origin"))))

(defclass recording-xdg-surface (srv:xdg-surface)
  ((serial :initform nil :accessor recording-configure-serial)))

(defmethod xdg:xdg-surface.configure ((shell recording-xdg-surface) serial)
  (setf (recording-configure-serial shell) serial))

(defclass recording-toplevel (srv:xdg-toplevel)
  ((shape :initform nil :accessor recording-toplevel-shape)))

(defmethod xdg:xdg-toplevel.configure ((toplevel recording-toplevel)
                                       width height states)
  (declare (ignore states))
  (setf (recording-toplevel-shape toplevel) (list width height)))

(deftest fullscreen-fills-the-area-the-bar-leaves
  (with-layer-compositor (compositor :width 1000 :height 600)
    (fake-layer-surface compositor :layer :top :anchor 13
                        :width 0 :height 30 :zone 30)
    (cf:arrange-layer-surfaces compositor)
    (let* ((display (cf:compositor-display compositor))
           (client (make-instance 'srv:client :id 96 :display display :fd -1))
           (surface (make-instance 'cf:cf-surface :client client
                                   :id (incf *fake-id*) :interface nil :version 1))
           (shell (make-instance 'recording-xdg-surface
                                 :client client :id (incf *fake-id*)
                                 :interface nil :version 1))
           (toplevel (make-instance 'recording-toplevel
                                    :client client :id (incf *fake-id*)
                                    :interface :toplevel :version 1)))
      (setf (srv:xdg-surface-role shell) toplevel
            (srv:xdg-toplevel-shell-surface toplevel) shell
            (srv:xdg-surface-surface shell) surface
            (srv:surface-shell-surface surface) shell)
      (add-test-node compositor surface)
      (ok (srv:toplevel-fullscreen-requested surface toplevel nil)
          "the request is accepted")
      (ok (equal '(1000 570) (recording-toplevel-shape toplevel))
          "the configure asks for the area, not the whole output")
      (ok (equal '(0 30)
                 (multiple-value-list
                  (scene:node-position (cf:surface-scene-node surface))))
          "and the window's node sits at the area's origin"))))

(deftest keyboard-interactivity-decides-who-may-take-the-keyboard
  (with-layer-compositor (compositor)
    (let ((exclusive (fake-layer-surface compositor :layer :top
                                         :interactivity :exclusive))
          (exclusive-bottom (fake-layer-surface compositor :layer :bottom
                                                :interactivity :exclusive))
          (on-demand (fake-layer-surface compositor :layer :top
                                          :interactivity :on-demand))
          (none (fake-layer-surface compositor :layer :top
                                    :interactivity :none)))
      (ok (cf:shell-takes-keyboard-focus compositor exclusive)
          "an exclusive top-layer surface takes the keyboard")
      (ok (not (cf:shell-takes-keyboard-focus compositor exclusive-bottom))
          "the bottom layer is left to normal focus semantics")
      (ok (cf:shell-takes-keyboard-focus compositor on-demand))
      (ok (not (cf:shell-takes-keyboard-focus compositor none)))
      (ok (cf:layer-exclusive-focus-held-p compositor)
          "and a window must not take the keyboard from it"))))

(deftest an-exclusive-surface-that-does-not-exist-holds-nothing
  (with-layer-compositor (compositor)
    (fake-layer-surface compositor :layer :top :interactivity :none)
    (ok (not (cf:layer-exclusive-focus-held-p compositor)))))

(deftest closing-a-drawn-layer-surface-takes-its-node-away
  (with-layer-compositor (compositor)
    (let* ((layer-surface (fake-layer-surface compositor :width 100 :height 20))
           (surface (srv:zwlr-layer-surface-v1-surface layer-surface)))
      (cf:arrange-layer-surfaces compositor)
      (ok (cf:surface-scene-node surface))
      (srv:close-layer-surface layer-surface)
      (ok (srv:zwlr-layer-surface-v1-closed-p layer-surface))
      (ok (null (cf:surface-scene-node surface))
          "the node is gone, so the surface is no longer drawn"))))

;;; ---------------------------------------------------------------------------
;;; A real client against the compositor that advertises the global
;;; ---------------------------------------------------------------------------

(deftest a-real-client-gets-the-compositors-width
  (with-layer-compositor (compositor :width 800 :height 600)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (flet ((global (interface)
                    (find interface (srv:display-globals display)
                          :key #'srv:global-interface :test #'string=)))
             (let ((layer-global (global "zwlr_layer_shell_v1"))
                   (compositor-global (global "wl_compositor"))
                   (shm-global (global "wl_shm")))
             (ok layer-global "the headless compositor advertises the layer shell")
             (ok (= 4 (srv:global-version layer-global)))
             (send-get-registry socket 2)
             (run-server display)
             (read-events socket)
             (send-bind socket 2 (srv:global-name compositor-global)
                        "wl_compositor" 1 30)
             (send-bind socket 2 (srv:global-name layer-global)
                        "zwlr_layer_shell_v1" 4 5)
             (send-bind socket 2 (srv:global-name shm-global) "wl_shm" 1 33)
             (run-server display)
             (read-events socket)              ; the two shm format events
             (send-message socket 30 0
                           (lambda (buffer) (wire:put-new-id buffer 31)))
             (get-layer-surface display socket :layer-id 5 :surface-id 31
                                        :layer-surface-id 32)
             (set-layer-anchor display socket 13)   ; top, left, right
             (set-layer-size display socket 0 30)
             (set-layer-exclusive-zone display socket 30)
             (commit display socket 31)
             (multiple-value-bind (serial width height) (read-layer-configure socket)
               (ok (= 800 width) "the compositor assigned the anchored span")
               (ok (= 30 height))
               (ack-layer-configure display socket serial)
               (make-test-buffer display socket :shm-id 33 :pool-id 20
                                             :buffer-id 21 :width 800 :height 30)
               (attach-buffer socket 21 31)
               (commit display socket 31)
               (let* ((surface (server-object display 31))
                      (node (cf:surface-scene-node surface)))
                 (ok node "the mapped surface has a scene node")
                 (ok (= 0 (scene:node-x node)))
                 (ok (= 0 (scene:node-y node)))
                 (ok (= 30 (nth-value 1 (cf:layer-usable-area compositor)))
                     "the bar reserved its zone")
                 (cf:render-frame compositor)
                 ;; Away from the pointer's arrow, which the scene draws at the
                 ;; origin and which would otherwise be the pixel under test.
                 (ok (= #xFF00FF00 (cf:frame-pixel compositor 400 15))
                     "the client's pixels are on the screen")))))
        (ffi:close-fd socket)))))
