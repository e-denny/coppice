;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; linux-drm-syncobj-v1: explicit-sync state machine, timeline references,
;;;; commit errors, acquire waits and release signals, plus the DRM backend over
;;;; a recording device and the promise that decides when the global is offered.
;;;;
;;;; The wire tests drive a raw client against a headless compositor whose syncobj
;;;; manager is backed by a recording fake; the framework tests stand a recording
;;;; DRM device in for the card so the kernel-call argument shapes are checked
;;;; without a GPU or privileges.

(in-package #:cl-user)

(defpackage #:wayland.test.syncobj
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:cf #:cf)
                    (#:render #:cf.render)
                    (#:syncobj #:cf.syncobj)
                    (#:drm #:cf.backend.drm)
                    (#:wp #:wayland.protocol)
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
                #:make-client-pool
                #:send-create-pool
                #:send-create-buffer
                #:server-object
                #:only-client)
  (:documentation
   "Tests for linux-drm-syncobj-v1, its surface points and the DRM timeline backend."))

(in-package #:wayland.test.syncobj)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)

(defun make-test-directory ()
  "Create a private runtime directory for a compositor fixture."
  (let ((path (format nil "/tmp/cl-wayland-syncobj-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defclass sync-test-buffer (render:dmabuf-buffer)
  ()
  (:documentation
   "A dma-buf buffer a pixman test target can accept without a GPU.

The state-machine tests commit dma-buf buffers through a headless compositor
whose reference renderer cannot sample one; this subclass and the no-op
composite below keep the headless frame loop from drawing it while the protocol
still sees a real dmabuf-buffer."))

(defmethod render:composite-buffer ((target cf.render.pixman:pixman-target)
                                    (buffer sync-test-buffer)
                                    &key (x 0) (y 0) width height (transform 0)
                                      (filter :nearest) (opacity 1.0)
                                      clip-rounded color-transform)
  "Draw nothing for a test dma-buf; the protocol state is what is under test."
  (declare (ignore target buffer x y width height transform filter opacity
                   clip-rounded color-transform))
  t)

(defclass fake-syncobj-backend ()
  ((next-handle :initform 0 :accessor fake-next-handle)
   (imported-fds :initform '() :accessor fake-imported-fds)
   (destroyed :initform '() :accessor fake-destroyed)
   (waits :initform '() :accessor fake-waits)
   (signals :initform '() :accessor fake-signals)
   (wait-result :initarg :wait-result :initform t :accessor fake-wait-result)
   (fail-import-p :initarg :fail-import-p :initform nil :accessor fake-fail-import-p))
  (:documentation
   "A syncobj backend that records every operation and answers with chosen numbers.

The handle is a fresh integer per import.  IMPORTED-FDS keeps the descriptor
number the server handed over so a test can prove the server closed its copy."))

(defmethod srv:syncobj-import-timeline ((backend fake-syncobj-backend) descriptor)
  (push descriptor (fake-imported-fds backend))
  (when (fake-fail-import-p backend)
    (return-from srv:syncobj-import-timeline nil))
  (incf (fake-next-handle backend)))

(defmethod srv:syncobj-destroy-timeline ((backend fake-syncobj-backend) handle)
  (push handle (fake-destroyed backend))
  t)

(defmethod srv:syncobj-wait-timeline ((backend fake-syncobj-backend) handle point
                                      &key timeout-ms)
  (push (list handle point timeout-ms) (fake-waits backend))
  (fake-wait-result backend))

(defmethod srv:syncobj-signal-timeline ((backend fake-syncobj-backend) handle point)
  (push (list handle point) (fake-signals backend))
  t)

(defmethod srv:syncobj-timeline-handles-identical-p ((backend fake-syncobj-backend)
                                                     handle-a handle-b)
  (declare (ignore backend))
  (eql handle-a handle-b))

(defmacro with-syncobj-compositor ((compositor backend &rest backend-initargs) &body body)
  "Run BODY with a headless compositor and a fake syncobj backend attached."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let* ((,backend (make-instance 'fake-syncobj-backend ,@backend-initargs))
                   (,compositor (cf:make-headless-compositor
                                 :width 64 :height 64
                                 :display-name "syncobj-test-0"
                                 :runtime-dir ,directory)))
              (srv:add-syncobj-manager-global
               (cf:compositor-display ,compositor) ,backend)
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun global-named (display interface)
  "Return the global DISPLAY advertises for INTERFACE, or NIL."
  (find interface (srv:display-globals display)
        :key #'srv:global-interface :test #'string=))

(defun bind-sync-client (display socket)
  "Bind wl_compositor, wl_shm and the syncobj manager; create surface 31."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)
  (send-bind socket 2
             (srv:global-name (global-named display "wl_compositor"))
             "wl_compositor" 4 30)
  (send-bind socket 2
             (srv:global-name (global-named display "wl_shm"))
             "wl_shm" 1 33)
  (send-bind socket 2
             (srv:global-name (global-named display
                                            "wp_linux_drm_syncobj_manager_v1"))
             "wp_linux_drm_syncobj_manager_v1" 1 5)
  (send-message socket 30 0 (lambda (buffer) (wire:put-new-id buffer 31)))
  (run-server display)
  (read-events socket)
  socket)

(defun import-timeline (display socket &key (timeline-id 41))
  "Ask manager 5 to import a fresh memfd as TIMELINE-ID; return the server's fd."
  (let ((fd (ffi:memfd-create "cl-wayland-syncobj-test")))
    (send-message socket 5 2
                  (lambda (buffer)
                    (wire:put-new-id buffer timeline-id)
                    (wire:put-fd buffer fd)))
    (ffi:close-fd fd)
    (run-server display)
    timeline-id))

(defun create-sync-surface (display socket &key (object-id 40) (surface-id 31))
  "Associate syncobj surface OBJECT-ID with wl_surface SURFACE-ID."
  (send-message socket 5 1
                (lambda (buffer)
                  (wire:put-new-id buffer object-id)
                  (wire:put-object buffer surface-id)))
  (run-server display)
  object-id)

(defun set-sync-point (display socket kind hi lo
                       &key (object-id 40) (timeline-id 41))
  "Set acquire (:ACQUIRE) or release (:RELEASE) point HI:LO on OBJECT-ID."
  (send-message socket object-id (ecase kind (:acquire 1) (:release 2))
                (lambda (buffer)
                  (wire:put-object buffer timeline-id)
                  (wire:put-uint buffer hi)
                  (wire:put-uint buffer lo)))
  (run-server display))

(defun attach-test-buffer (display socket buffer-id &key (surface-id 31))
  "Attach BUFFER-ID to SURFACE-ID and pump the server."
  (send-message socket surface-id 1
                (lambda (buffer)
                  (wire:put-object buffer buffer-id)
                  (wire:put-int buffer 0)
                  (wire:put-int buffer 0)))
  (run-server display))

(defun commit-test-surface (display socket &key (surface-id 31))
  "Commit SURFACE-ID and pump the server."
  (send-message socket surface-id 6 nil)
  (run-server display))

(defun install-dmabuf-buffer (display id)
  "Put a dummy dma-buf wl_buffer resource at ID in the connected client's table.

The protocol only needs the buffer's type for explicit sync; the renderer never
draws it in these state-machine tests, so no planes or imports are required."
  (let* ((client (only-client display))
         (buffer (srv:make-resource client id (wp:resolve-interface "wl_buffer")
                                    :version 1
                                    :class 'sync-test-buffer)))
    (setf (render:dmabuf-buffer-width buffer) 8
          (render:dmabuf-buffer-height buffer) 4
          (render:dmabuf-buffer-fourcc buffer) #x34325258
          (render:dmabuf-buffer-opaque-p buffer) t)
    buffer))

(defun install-shm-buffer (display socket &key (pool-id 20) (buffer-id 21))
  "Create a real 8x4 wl_shm buffer at BUFFER-ID and return it."
  (multiple-value-bind (fd size) (make-client-pool 8 4 #xFF00FF00)
    (unwind-protect
         (progn
           (send-create-pool socket pool-id fd size :shm-id 33)
           (run-server display)
           (send-create-buffer socket pool-id buffer-id 0 8 4 32
                               srv:+wl-shm-format-argb8888+)
           (run-server display))
      (ffi:close-fd fd)))
  buffer-id)

;;; ---------------------------------------------------------------------------
;;; The protocol: import, surface object, commit validation
;;; ---------------------------------------------------------------------------

(deftest the-manager-is-a-global-only-when-there-is-a-backend
  (with-syncobj-compositor (compositor backend)
    (let ((global (global-named (cf:compositor-display compositor)
                                "wp_linux_drm_syncobj_manager_v1")))
      (ok global "the manager is a global")
      (ok (= 1 (srv:global-version global))
          "version 1 is the only version the protocol has")))
  (let ((directory (make-test-directory))
        (srv:*log-level* :warn))
    (unwind-protect
         (let ((display (srv:make-display :display-name "syncobj-none-0"
                                          :runtime-dir directory)))
           (unwind-protect
                (progn
                  (ok (null (srv:add-syncobj-manager-global display nil))
                      "no backend means no global, rather than a promise nobody can keep")
                  (ok (null (global-named display
                                          "wp_linux_drm_syncobj_manager_v1"))))
             (srv:close-display display)))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(deftest importing-a-timeline-closes-the-server-descriptor
  (with-syncobj-compositor (compositor backend)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-sync-client display socket)
             (import-timeline display socket)
             (let ((timeline (server-object display 41)))
               (ok (typep timeline 'srv:wp-linux-drm-syncobj-timeline-v1)
                   "import_timeline makes a timeline object")
               (ok (= 1 (srv:syncobj-timeline-references
                         (srv:wp-linux-drm-syncobj-timeline-v1-timeline timeline)))
                   "the resource holds one reference")
               (ok (not (ffi:fd-open-p (first (fake-imported-fds backend))))
                   "the server closed its copy of the request descriptor"))
             (send-message socket 41 0 nil)             ; timeline.destroy
             (run-server display)
             (ok (equal '(1) (fake-destroyed backend))
                 "destroying the last reference destroys the backend handle"))
        (ffi:close-fd socket)))))

(deftest an-invalid-timeline-is-the-protocols-invalid-timeline
  (with-syncobj-compositor (compositor backend :fail-import-p t)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-sync-client display socket)
             (import-timeline display socket)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 5 object-id) "the error names the manager")
               (ok (= 1 code) "invalid_timeline is error 1")
               (ok (search "imported" message)))
             (ok (not (ffi:fd-open-p (first (fake-imported-fds backend))))
                 "the server closed the descriptor even though import failed"))
        (ffi:close-fd socket)))))

(deftest a-surface-has-at-most-one-syncobj-object
  (with-syncobj-compositor (compositor backend)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-sync-client display socket)
             (create-sync-surface display socket)
             (ok (typep (server-object display 40)
                        'srv:wp-linux-drm-syncobj-surface-v1)
                 "get_surface makes the per-surface object")
             (create-sync-surface display socket :object-id 42)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 5 object-id))
               (ok (= 0 code) "surface_exists is error 0")
               (ok (search "already has" message))))
        (ffi:close-fd socket)))))

(deftest points-are-double-buffered-and-applied-at-commit
  (with-syncobj-compositor (compositor backend)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-sync-client display socket)
             (import-timeline display socket)
             (create-sync-surface display socket)
             (install-dmabuf-buffer display 21)
             (let ((surface (server-object display 31)))
               (set-sync-point display socket :acquire 0 5)
               (ok (= 5 (srv:syncobj-point-point
                         (srv:surface-pending-sync-acquire surface)))
                   "set_acquire_point records a pending point")
               (ok (null (srv:surface-sync-acquire-point surface))
                   "and does not change the current point before commit")
               (set-sync-point display socket :acquire 0 6)
               (ok (= 6 (srv:syncobj-point-point
                         (srv:surface-pending-sync-acquire surface)))
                   "a second set in the same commit replaces the first")
               (set-sync-point display socket :release 0 10)
               (attach-test-buffer display socket 21)
               (commit-test-surface display socket)
               (ok (= 6 (srv:syncobj-point-point
                         (srv:surface-sync-acquire-point surface)))
                   "commit makes the acquire point current")
               (ok (= 10 (srv:syncobj-point-point
                          (srv:surface-sync-release-point surface)))
                   "and the release point current")
               (ok (null (srv:surface-pending-sync-acquire surface))
                   "pending state is cleared")))
        (ffi:close-fd socket)))))

(deftest the-compositor-waits-for-acquire-and-signals-release-once
  (with-syncobj-compositor (compositor backend)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-sync-client display socket)
             (import-timeline display socket)
             (create-sync-surface display socket)
             (install-dmabuf-buffer display 21)
             (set-sync-point display socket :acquire 0 5)
             (set-sync-point display socket :release 0 10)
             (attach-test-buffer display socket 21)
             ;; The commit marks the headless compositor dirty, so pumping the server
             ;; draws a frame -- and that frame is what waits and releases.
             (commit-test-surface display socket)
             (let ((surface (server-object display 31)))
               (ok (equal '((1 5 1000)) (fake-waits backend))
                   "the frame waited on the acquire point with the default bound")
               (ok (equal '((1 10)) (fake-signals backend))
                   "the frame signalled the release point once the buffer was released")
               (ok (srv:ensure-surface-sync-acquire surface)
                   "a second wait on the same committed point succeeds")
               (ok (= 1 (length (fake-waits backend)))
                   "and does not call the backend again")
               (srv:surface-sync-buffer-released surface)
               (ok (= 1 (length (fake-signals backend)))
                   "releasing again does not signal the release point twice")
               (ok (not (srv:surface-sync-release-pending-p surface)))))
        (ffi:close-fd socket)))))

(deftest a-commit-with-a-point-and-no-buffer-is-no-buffer
  (with-syncobj-compositor (compositor backend)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-sync-client display socket)
             (import-timeline display socket)
             (create-sync-surface display socket)
             (set-sync-point display socket :acquire 0 5)
             (commit-test-surface display socket)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 40 object-id) "the error names the surface object")
               (ok (= 3 code) "no_buffer is error 3")
               (ok (search "buffer" message))))
        (ffi:close-fd socket)))))

(deftest a-dmabuf-attached-without-points-is-refused
  (with-syncobj-compositor (compositor backend)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-sync-client display socket)
             (create-sync-surface display socket)
             (install-dmabuf-buffer display 21)
             (attach-test-buffer display socket 21)
             (commit-test-surface display socket)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 40 object-id))
               (ok (= 4 code) "no_acquire_point is error 4")
               (ok (search "acquire" message))))
        (ffi:close-fd socket))))
  (with-syncobj-compositor (compositor backend)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-sync-client display socket)
             (import-timeline display socket)
             (create-sync-surface display socket)
             (install-dmabuf-buffer display 21)
             (set-sync-point display socket :acquire 0 5)
             (attach-test-buffer display socket 21)
             (commit-test-surface display socket)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 40 object-id))
               (ok (= 5 code) "no_release_point is error 5")
               (ok (search "release" message))))
        (ffi:close-fd socket)))))

(deftest a-shm-buffer-does-not-support-explicit-sync
  (with-syncobj-compositor (compositor backend)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-sync-client display socket)
             (import-timeline display socket)
             (create-sync-surface display socket)
             (install-shm-buffer display socket)
             (set-sync-point display socket :acquire 0 5)
             (set-sync-point display socket :release 0 10)
             (attach-test-buffer display socket 21)
             (commit-test-surface display socket)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 40 object-id))
               (ok (= 2 code) "unsupported_buffer is error 2")
               (ok (search "support" message))))
        (ffi:close-fd socket)))))

(deftest points-on-one-timeline-must-be-ordered
  (with-syncobj-compositor (compositor backend)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-sync-client display socket)
             (import-timeline display socket)
             (create-sync-surface display socket)
             (install-dmabuf-buffer display 21)
             (set-sync-point display socket :acquire 0 10)
             (set-sync-point display socket :release 0 10)
             (attach-test-buffer display socket 21)
             (commit-test-surface display socket)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 40 object-id))
               (ok (= 6 code) "conflicting_points is error 6")
               (ok (search "acquire" message))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Timeline references and object lifetimes
;;; ---------------------------------------------------------------------------

(deftest destroying-a-timeline-keeps-points-it-already-set
  (with-syncobj-compositor (compositor backend)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-sync-client display socket)
             (import-timeline display socket)
             (create-sync-surface display socket)
             (install-dmabuf-buffer display 21)
             (set-sync-point display socket :acquire 0 5)
             (set-sync-point display socket :release 0 10)
             (attach-test-buffer display socket 21)
             (commit-test-surface display socket)
             (send-message socket 41 0 nil)             ; timeline.destroy
             (run-server display)
             (ok (null (server-object display 41))
                 "the timeline resource is gone")
             (ok (null (fake-destroyed backend))
                 "but the handle stays alive for the committed points")
             (let ((surface (server-object display 31)))
               (srv:ensure-surface-sync-acquire surface)
               (srv:surface-sync-buffer-released surface)
               (ok (equal '((1 5 1000)) (fake-waits backend))
                   "the committed acquire point still reaches the backend")
               (ok (equal '((1 10)) (fake-signals backend))
                   "the committed release point still reaches the backend")
               (send-message socket 31 0 nil)           ; wl_surface.destroy
               (run-server display)
               (ok (equal '(1) (fake-destroyed backend))
                   "when the surface dies the last point releases the handle")))
        (ffi:close-fd socket)))))

(deftest destroying-the-surface-object-discards-only-pending-points
  (with-syncobj-compositor (compositor backend)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-sync-client display socket)
             (import-timeline display socket)
             (create-sync-surface display socket)
             (install-dmabuf-buffer display 21)
             (set-sync-point display socket :acquire 0 5)
             (set-sync-point display socket :release 0 10)
             (attach-test-buffer display socket 21)
             (commit-test-surface display socket)
             (set-sync-point display socket :acquire 0 20)
             (send-message socket 40 0 nil)             ; surface object.destroy
             (run-server display)
             (let ((surface (server-object display 31)))
               (ok (null (server-object display 40))
                   "the surface object is gone")
               (ok (null (srv:surface-pending-sync-acquire surface))
                   "its pending point was discarded")
               (ok (= 5 (srv:syncobj-point-point
                         (srv:surface-sync-acquire-point surface)))
                   "the committed point is untouched")
               (install-dmabuf-buffer display 22)
               (attach-test-buffer display socket 22)
               (commit-test-surface display socket)
               (ok (null (srv:surface-sync-acquire-point surface))
                   "a later commit without an object installs no sync points")))
        (ffi:close-fd socket)))))

(deftest destroying-the-surface-makes-requests-no-surface-and-signals-release
  (with-syncobj-compositor (compositor backend)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-sync-client display socket)
             (import-timeline display socket)
             (create-sync-surface display socket)
             (install-dmabuf-buffer display 21)
             (set-sync-point display socket :acquire 0 5)
             (set-sync-point display socket :release 0 10)
             (attach-test-buffer display socket 21)
             (commit-test-surface display socket)
             (read-events socket :timeout 0.05)         ; the frame's buffer release
             (send-message socket 31 0 nil)             ; wl_surface.destroy
             (run-server display)
             (read-events socket :timeout 0.05)         ; the surface's delete_id
             (ok (equal '((1 10)) (fake-signals backend))
                 "destroying the surface signals its pending release point")
             (ok (null (srv:wp-linux-drm-syncobj-surface-v1-surface
                        (server-object display 40)))
                 "the syncobj object is left alive and inert")
             (set-sync-point display socket :acquire 0 6)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 40 object-id))
               (ok (= 1 code) "no_surface is error 1")
               (ok (search "destroyed" message))))
        (ffi:close-fd socket)))))

(deftest destroying-the-manager-leaves-timelines-and-surfaces-working
  (with-syncobj-compositor (compositor backend)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-sync-client display socket)
             (import-timeline display socket)
             (create-sync-surface display socket)
             (install-dmabuf-buffer display 21)
             (send-message socket 5 0 nil)              ; manager.destroy
             (run-server display)
             (ok (null (server-object display 5)))
             (set-sync-point display socket :acquire 0 5)
             (set-sync-point display socket :release 0 10)
             (attach-test-buffer display socket 21)
             (commit-test-surface display socket)
             (ok (= 5 (srv:syncobj-point-point
                       (srv:surface-sync-acquire-point
                        (server-object display 31))))
                 "already-created objects keep applying their points"))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; The framework: DRM backend and the advertising rule
;;; ---------------------------------------------------------------------------

(defclass recording-sync-drm-device (drm:drm-device)
  ((supported :initarg :supported :initform t :accessor recording-supported)
   (calls :initform '() :accessor recording-sync-calls)
   (imported-handle :initarg :imported-handle :initform 42
                    :accessor recording-imported-handle)
   (wait-result :initarg :wait-result :initform t :accessor recording-wait-result))
  (:documentation
   "A DRM device whose syncobj calls are recorded instead of sent to a card."))

(defmethod drm:drm-syncobj-timeline-supported-p ((device recording-sync-drm-device))
  (recording-supported device))

(defmethod drm:drm-syncobj-import-timeline ((device recording-sync-drm-device) descriptor)
  (push (list :import descriptor) (recording-sync-calls device))
  (recording-imported-handle device))

(defmethod drm:drm-syncobj-destroy-timeline ((device recording-sync-drm-device) handle)
  (push (list :destroy handle) (recording-sync-calls device))
  t)

(defmethod drm:drm-syncobj-timeline-wait ((device recording-sync-drm-device) handle point
                                          &key timeout-ms)
  (push (list :wait handle point timeout-ms) (recording-sync-calls device))
  (recording-wait-result device))

(defmethod drm:drm-syncobj-timeline-signal ((device recording-sync-drm-device) handle point)
  (push (list :signal handle point) (recording-sync-calls device))
  t)

(defun make-recording-sync-device (&rest initargs)
  "A recording syncobj device with an open-looking descriptor number."
  (apply #'make-instance 'recording-sync-drm-device
         :path "memory" :fd 5 initargs))

(deftest the-drm-backend-forwards-each-operation-with-its-arguments
  (let* ((device (make-recording-sync-device))
         (backend (syncobj:make-drm-syncobj-backend :device device))
         (handle (srv:syncobj-import-timeline backend 9)))
    (ok (syncobj:drm-syncobj-handle-p handle)
        "import returns a handle carrying its device")
    (ok (eq device (syncobj:drm-syncobj-handle-device handle)))
    (ok (= 42 (syncobj:drm-syncobj-handle-handle handle))
        "and the card's handle number")
    (ok (srv:syncobj-wait-timeline backend handle 7 :timeout-ms 250)
        "the wait answer is passed through")
    (ok (srv:syncobj-signal-timeline backend handle 8)
        "the signal answer is passed through")
    (srv:syncobj-destroy-timeline backend handle)
    (ok (equal (reverse (recording-sync-calls device))
               '((:import 9)
                 (:wait 42 7 250)
                 (:signal 42 8)
                 (:destroy 42)))
        "the kernel sees each call with its own arguments, in order")
    (let ((same (syncobj:make-drm-syncobj-handle device 42))
          (second (syncobj:make-drm-syncobj-handle device 43)))
      (ok (srv:syncobj-timeline-handles-identical-p backend handle same)
          "two handles to the same device and number are one timeline")
      (ok (not (srv:syncobj-timeline-handles-identical-p backend handle second))
          "a different handle number is a different timeline"))))

(deftest a-stale-handle-is-not-sent-to-a-reopened-card
  (let* ((gone-device (make-instance 'recording-sync-drm-device
                                     :path "gone" :fd nil :supported t))
         (new-device (make-recording-sync-device :supported t))
         (backend (syncobj:make-drm-syncobj-backend
                   :device-function (lambda () new-device)))
         (stale-handle (syncobj:make-drm-syncobj-handle gone-device 42)))
    (ok (srv:syncobj-wait-timeline backend stale-handle 7 :timeout-ms 10)
        "a wait on a handle whose card is gone answers true rather than blocking")
    (ok (srv:syncobj-signal-timeline backend stale-handle 8)
        "a signal on it is a no-op")
    (ok (null (recording-sync-calls new-device))
        "and no stale handle number reaches the new card")))

(deftest timeout-conversion-produces-a-future-absolute-deadline
  (let* ((now (round (* (ffi:monotonic-seconds) 1d9)))
         (deadline (drm:drm-syncobj-timeout-nsec 1000)))
    (ok (<= (* 900 1000000) (- deadline now) (* 1200 1000000))
        "1000 ms becomes roughly now + 1s in absolute monotonic nanoseconds")))

(deftest a-dmabuf-supports-explicit-sync-and-a-shm-buffer-does-not
  (let ((dmabuf (make-instance 'render:dmabuf-buffer)))
    (ok (srv:syncobj-buffer-supported-p dmabuf)
        "linux-dmabuf buffers are the protocol's supported buffer type"))
  (ok (not (srv:syncobj-buffer-supported-p :shm))
      "anything else defaults to unsupported"))

(deftest the-global-needs-both-a-dmabuf-path-and-timeline-syncobjs
  (let ((directory (make-test-directory))
        (srv:*log-level* :warn))
    (unwind-protect
         (let ((display (srv:make-display :display-name "syncobj-gate-0"
                                          :runtime-dir directory))
               (supported (make-recording-sync-device :supported t))
               (unsupported (make-recording-sync-device :supported nil)))
           (unwind-protect
                (progn
                  (ok (null (syncobj:ensure-syncobj-global display supported))
                      "with no dma-buf global the syncobj manager is not offered")
                  (ok (null (global-named display
                                          "wp_linux_drm_syncobj_manager_v1")))
                  (srv:add-global display :interface "zwp_linux_dmabuf_v1"
                                  :version 3 :resource-class 'srv:resource)
                  (ok (null (syncobj:ensure-syncobj-global display unsupported))
                      "a card without timeline syncobjs does not get the global")
                  (let ((global (syncobj:ensure-syncobj-global display supported)))
                    (ok global "with both pieces the global is offered")
                    (ok (= 1 (srv:global-version global)))
                    (ok (eq global (syncobj:ensure-syncobj-global display supported))
                        "a second call finds the global already advertised")))
             (srv:close-display display)))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))
