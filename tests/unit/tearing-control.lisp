;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; tearing-control-v1, per-surface presentation hints and VRR output metadata.
;;;;
;;;; The wire tests drive a raw connection through a headless compositor: the
;;;; manager global, the one-object-per-surface rule and its protocol error, the
;;;; double-buffered hint, the revert a destroy schedules, and the inert object left
;;;; behind by a destroyed surface.  The framework tests check that an output's
;;;; adaptive-sync flag is metadata with a backend hook, and that a frame is only
;;;; flagged as tearable when every surface it drew asked for asynchronous
;;;; presentation.

(in-package #:cl-user)

(defpackage #:wayland.test.tearing-control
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
                #:make-client-pool
                #:send-create-pool
                #:send-create-buffer
                #:attach-buffer
                #:server-object)
  (:documentation
   "Tests for wp_tearing_control_manager_v1, surface presentation hints and VRR."))

(in-package #:wayland.test.tearing-control)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)

(defun make-test-directory ()
  "Create a private runtime directory for a compositor fixture."
  (let ((path (format nil "/tmp/cl-wayland-tearing-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-tearing-compositor ((compositor &key (width 64) (height 64)) &body body)
  "Run BODY with COMPOSITOR bound to a headless compositor on a private socket."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width ,width :height ,height
                                :display-name "tearing-test-0"
                                :runtime-dir ,directory)))
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun global-named (display interface)
  "Return the global DISPLAY advertises for INTERFACE, or NIL."
  (find interface (srv:display-globals display)
        :key #'srv:global-interface :test #'string=))

(defun bind-tearing-client (display socket &key (manager-id 5) (compositor-id 30)
                                             (shm-id 33) (surface-id 31))
  "Bind wl_compositor, wl_shm and wp_tearing_control_manager_v1; make a surface."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)
  (send-bind socket 2
             (srv:global-name (global-named display "wl_compositor"))
             "wl_compositor" 1 compositor-id)
  (send-bind socket 2
             (srv:global-name (global-named display "wl_shm"))
             "wl_shm" 1 shm-id)
  (send-bind socket 2
             (srv:global-name (global-named display
                                            "wp_tearing_control_manager_v1"))
             "wp_tearing_control_manager_v1" 1 manager-id)
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (run-server display)
  (read-events socket)
  socket)

(defun create-tearing-control (display socket &key (manager-id 5) (surface-id 31)
                                                  (object-id 40))
  "Ask for a tearing-control object for SURFACE-ID and run the server."
  (send-message socket manager-id 1
                (lambda (buffer)
                  (wire:put-new-id buffer object-id)
                  (wire:put-object buffer surface-id)))
  (run-server display))

(defun set-hint (display socket hint &key (object-id 40) (surface-id 31)
                                        (commit t))
  "Set HINT on OBJECT-ID and optionally commit SURFACE-ID."
  (send-message socket object-id 0
                (lambda (buffer) (wire:put-uint buffer hint)))
  (when commit
    (send-message socket surface-id 6 nil))
  (run-server display))

(defun map-surface (display socket &key (shm-id 33) (surface-id 31)
                                    (pool-id 20) (buffer-id 21))
  "Give SURFACE-ID an 8 by 4 buffer and commit it so it maps."
  (multiple-value-bind (fd size) (make-client-pool 8 4 #xFF00FF00)
    (unwind-protect
         (progn
           (send-create-pool socket pool-id fd size :shm-id shm-id)
           (run-server display)
           (send-create-buffer socket pool-id buffer-id 0 8 4 32
                               srv:+wl-shm-format-argb8888+)
           (run-server display))
      (ffi:close-fd fd)))
  (attach-buffer socket buffer-id surface-id)
  (send-message socket surface-id 6 nil)
  (run-server display))

;;; ---------------------------------------------------------------------------
;;; The protocol
;;; ---------------------------------------------------------------------------

(deftest the-tearing-control-manager-is-advertised-at-version-one
  (with-tearing-compositor (compositor)
    (let ((display (cf:compositor-display compositor)))
      (let ((global (global-named display "wp_tearing_control_manager_v1")))
        (ok global "the tearing-control manager is a global")
        (ok (= 1 (srv:global-version global))
            "and version 1 is the only version the protocol has")))))

(deftest a-surface-hint-is-double-buffered-until-commit
  (with-tearing-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-tearing-client display socket)
             (create-tearing-control display socket)
             (let ((surface (server-object display 31))
                   (object (server-object display 40)))
               (ok (typep object 'srv:wp-tearing-control-v1)
                   "get_tearing_control makes a per-surface object")
               (ok (eq :vsync (srv:surface-presentation-hint surface))
                   "the default hint is tearing-free presentation")
               (ok (eq surface (srv:wp-tearing-control-v1-surface object))))
             (set-hint display socket 1 :commit nil)
             (let ((surface (server-object display 31)))
               (ok (eq :vsync (srv:surface-presentation-hint surface))
                   "setting async does not change the committed hint before commit")
               (ok (eq :async (srv:surface-pending-presentation-hint surface))
                   "the pending copy holds the new hint"))
             (send-message socket 31 6 nil)             ; wl_surface.commit
             (run-server display)
             (ok (eq :async (srv:surface-presentation-hint
                             (server-object display 31)))
                 "commit makes the asynchronous hint current")
             (ok (not (srv:surface-presentation-hint-pending-p
                       (server-object display 31)))
                 "and clears the pending state"))
        (ffi:close-fd socket)))))

(deftest a-second-tearing-object-for-one-surface-is-refused
  (with-tearing-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-tearing-client display socket)
             (create-tearing-control display socket)
             (read-events socket)
             (create-tearing-control display socket :object-id 41)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 5 object-id) "the error names the manager")
               (ok (= 0 code) "tearing_control_exists is error 0")
               (ok (search "already has" message))))
        (ffi:close-fd socket)))))

(deftest destroying-tearing-control-reverts-the-hint-at-the-next-commit
  (with-tearing-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-tearing-client display socket)
             (create-tearing-control display socket)
             (set-hint display socket 1)
             (ok (eq :async (srv:surface-presentation-hint
                             (server-object display 31))))
             (send-message socket 40 1 nil)             ; wp_tearing_control_v1.destroy
             (run-server display)
             (ok (null (server-object display 40)) "the object is gone")
             (ok (eq :async (srv:surface-presentation-hint
                             (server-object display 31)))
                 "the current hint stays in force until commit")
             (send-message socket 31 6 nil)
             (run-server display)
             (ok (eq :vsync (srv:surface-presentation-hint
                             (server-object display 31)))
                 "commit applies the revert to vsync")
             (create-tearing-control display socket :object-id 41)
             (ok (server-object display 41)
                 "a new object may be made after the old one is destroyed"))
        (ffi:close-fd socket)))))

(deftest destroying-the-surface-leaves-the-tearing-object-inert
  (with-tearing-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-tearing-client display socket)
             (create-tearing-control display socket)
             (set-hint display socket 1)
             (send-message socket 31 0 nil)             ; wl_surface.destroy
             (run-server display)
             (ok (null (srv:wp-tearing-control-v1-surface
                        (server-object display 40)))
                 "the object no longer points at the destroyed surface")
             ;; Requests on an inert object are ignored, not fatal.
             (send-message socket 40 0
                           (lambda (buffer) (wire:put-uint buffer 0)))
             (run-server display)
             (send-message socket 40 1 nil)             ; destroy still works
             (run-server display)
             (ok (null (server-object display 40)))
             (ok (not (null (srv:display-clients display)))
                 "and the client stayed connected"))
        (ffi:close-fd socket)))))

(deftest destroying-the-manager-leaves-tearing-objects-working
  (with-tearing-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-tearing-client display socket)
             (create-tearing-control display socket)
             (send-message socket 5 0 nil)              ; manager.destroy
             (run-server display)
             (ok (null (server-object display 5)))
             (set-hint display socket 1)
             (ok (eq :async (srv:surface-presentation-hint
                             (server-object display 31)))
                 "an object made before the manager died still sets its hint"))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; The framework: adaptive-sync metadata and the per-frame tearing answer
;;; ---------------------------------------------------------------------------

(deftest an-output-carries-adaptive-sync-and-calls-its-hook
  (with-tearing-compositor (compositor)
    (let* ((output (cf:compositor-primary-output compositor))
           (calls '()))
      (ok (not (cf:output-adaptive-sync-p output))
          "variable refresh defaults to off")
      (setf (cf:output-adaptive-sync-hook output)
            (lambda (enabled) (push enabled calls)))
      (cf:set-output-adaptive-sync output t)
      (ok (cf:output-adaptive-sync-p output)
          "the output records the request")
      (ok (equal '(t) calls) "the backend hook is told once")
      (cf:set-output-adaptive-sync output t)
      (ok (equal '(t) calls)
          "an equal request does not call the hook a second time")
      (cf:set-output-adaptive-sync output nil)
      (ok (not (cf:output-adaptive-sync-p output)))
      (ok (equal '(nil t) calls) "turning it off reaches the hook too"))
    (let ((second (cf:add-output-global compositor :name "SECOND-1"
                                        :width 32 :height 32
                                        :adaptive-sync-p t)))
      (declare (ignore second))
      (let ((output (find "SECOND-1" (cf:compositor-outputs compositor)
                          :key #'cf:output-name :test #'string=)))
        (ok (cf:output-adaptive-sync-p output)
            "an output can be created with adaptive sync enabled")))))

(deftest a-frame-is-tearable-only-when-every-drawn-surface-asks-for-it
  (with-tearing-compositor (compositor :width 64 :height 64)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (output (cf:compositor-primary-output compositor)))
      (unwind-protect
           (progn
             (bind-tearing-client display socket)
             (create-tearing-control display socket)
             (map-surface display socket)
             (cf:render-frame compositor)
             (ok (not (cf:output-frame-tearing-p output))
                 "a vsync surface is not a tearable frame")
             (set-hint display socket 1)
             (read-events socket)
             (cf:render-frame compositor)
             (ok (cf:output-frame-tearing-p output)
                 "an async surface filling the output allows tearing")
             (send-message socket 40 1 nil)             ; destroy -> revert on commit
             (send-message socket 31 6 nil)
             (run-server display)
             (cf:render-frame compositor)
             (ok (not (cf:output-frame-tearing-p output))
                 "reverting to vsync takes tearing away again"))
        (ffi:close-fd socket)))))
