;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; pointer-constraints-v1 and relative-pointer-v1: lock and confine a pointer, and
;;;; relative motion that shares its focus.
;;;;
;;;; The protocol tests drive a raw connection through a headless compositor: the
;;;; manager globals, the one-constraint-per-surface rule, the activation and
;;;; deactivation transitions, the double-buffered region and cursor hint, and the
;;;; inert objects left behind by a destroyed surface, pointer or manager.  The
;;;; framework tests drive CF:INJECT-POINTER-MOTION through a mapped window: a
;;;; locked pointer leaves the scene cursor where it is and still reports relative
;;;; motion, and a confined pointer stops at the region's edge.

(in-package #:cl-user)

(defpackage #:wayland.test.pointer-constraints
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
   "Tests for zwp_pointer_constraints_v1 and zwp_relative_pointer_manager_v1."))

(in-package #:wayland.test.pointer-constraints)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)

(defun make-test-directory ()
  "Create a private runtime directory for a compositor fixture."
  (let ((path (format nil "/tmp/cl-wayland-constraint-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-constraint-compositor ((compositor &key (width 256) (height 256)) &body body)
  "Run BODY with COMPOSITOR bound to a headless compositor on a private socket."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width ,width :height ,height
                                :display-name "constraint-test-0"
                                :runtime-dir ,directory)))
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun global-named (display interface)
  "Return the global DISPLAY advertises for INTERFACE, or NIL."
  (find interface (srv:display-globals display)
        :key #'srv:global-interface :test #'string=))

(defun seat-of-display (display)
  "Return the seat DISPLAY's wl_compositor fixture uses."
  (srv:global-data
   (find "wl_seat" (srv:display-globals display)
         :key #'srv:global-interface :test #'string=)))

;; Client-side object ids every fixture uses:
;;   registry 2, compositor 30, shm 33, seat 34, pointer 35, surface 31,
;;   pointer-constraints manager 5, relative-pointer manager 6, region 40.
(defun bind-pointer-client (display socket &key (seat-version 4)
                                                (manager-id 5)
                                                (relative-manager-id 6)
                                                (compositor-id 30)
                                                (shm-id 33)
                                                (seat-id 34)
                                                (pointer-id 35)
                                                (surface-id 31)
                                                (region-id 40)
                                                (relative-pointer-id nil))
  "Bind the fixture's globals, make a surface, a pointer and a region.

When RELATIVE-POINTER-ID is non-nil, also create a relative pointer for the
pointer.  Returns SOCKET with the initial events drained."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)
  (send-bind socket 2 (srv:global-name (global-named display "wl_compositor"))
             "wl_compositor" 1 compositor-id)
  (send-bind socket 2 (srv:global-name (global-named display "wl_shm"))
             "wl_shm" 1 shm-id)
  (send-bind socket 2 (srv:global-name (global-named display "wl_seat"))
             "wl_seat" seat-version seat-id)
  (send-bind socket 2 (srv:global-name (global-named display
                                                      "zwp_pointer_constraints_v1"))
             "zwp_pointer_constraints_v1" 1 manager-id)
  (send-bind socket 2 (srv:global-name (global-named display
                                                      "zwp_relative_pointer_manager_v1"))
             "zwp_relative_pointer_manager_v1" 1 relative-manager-id)
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (send-message socket compositor-id 1
                (lambda (buffer) (wire:put-new-id buffer region-id)))
  (send-message socket seat-id 0
                (lambda (buffer) (wire:put-new-id buffer pointer-id)))
  (when relative-pointer-id
    (send-message socket relative-manager-id 1
                  (lambda (buffer)
                    (wire:put-new-id buffer relative-pointer-id)
                    (wire:put-object buffer pointer-id))))
  (run-server display)
  (read-events socket)
  socket)

(defun send-constraint (display socket kind &key (manager-id 5) (object-id 41)
                                                 (surface-id 31) (pointer-id 35)
                                                 (region-id nil) (lifetime 1)
                                                 (surface-arg surface-id)
                                                 (pointer-arg pointer-id)
                                                 (region-arg region-id))
  "Send lock_pointer (KIND :LOCK) or confine_pointer (:CONFINE) and run the server.

SURFACE-ARG, POINTER-ARG and REGION-ARG override the object ids the request
names, so a test can hand it the wrong object on purpose.  LIFETIME is the
protocol's enum value, oneshot (1) by default."
  (send-message socket manager-id (if (eq kind :lock) 1 2)
                (lambda (buffer)
                  (wire:put-new-id buffer object-id)
                  (wire:put-object buffer surface-arg)
                  (wire:put-object buffer pointer-arg)
                  (wire:put-object buffer region-arg)
                  (wire:put-uint buffer lifetime)))
  (run-server display))

(defun send-constraint-destroy (display socket object-id)
  "Destroy the constraint OBJECT-ID and run the server."
  (send-message socket object-id 0 nil)
  (run-server display))

(defun send-set-region (display socket object-id kind region-id)
  "Send set_region on a locked (:LOCK, opcode 2) or confined (:CONFINE, opcode 1) object."
  (send-message socket object-id (if (eq kind :lock) 2 1)
                (lambda (buffer) (wire:put-object buffer region-id)))
  (run-server display))

(defun send-cursor-hint (display socket object-id surface-x surface-y)
  "Send wp_locked_pointer_v1.set_cursor_position_hint with fixed coordinates."
  (send-message socket object-id 1
                (lambda (buffer)
                  (wire:put-fixed buffer surface-x)
                  (wire:put-fixed buffer surface-y)))
  (run-server display))

(defun create-region (display socket region-id &key (compositor-id 30))
  "Create an empty wl_region with id REGION-ID and run the server."
  (send-message socket compositor-id 1
                (lambda (buffer) (wire:put-new-id buffer region-id)))
  (run-server display))

(defun add-rect (display socket region-id x y width height)
  "Add a rectangle to the wl_region REGION-ID and run the server."
  (send-message socket region-id 1
                (lambda (buffer)
                  (wire:put-int buffer x)
                  (wire:put-int buffer y)
                  (wire:put-int buffer width)
                  (wire:put-int buffer height)))
  (run-server display))

(defun send-commit (display socket &key (surface-id 31))
  "Commit SURFACE-ID (wl_surface.commit, opcode 6) and run the server."
  (send-message socket surface-id 6 nil)
  (run-server display))

(defun send-input-region (display socket region-id &key (surface-id 31))
  "Send wl_surface.set_input_region (opcode 5) with REGION-ID and run the server."
  (send-message socket surface-id 5
                (lambda (buffer) (wire:put-object buffer region-id)))
  (run-server display))

(defun focus (display socket x y &key (surface-id 31) (pointer-id 35))
  "Give the pointer focus on SURFACE-ID of SOCKET at (X, Y) and run the server."
  (let ((pointer (server-object display pointer-id)))
    (srv:set-pointer-focus (srv:pointer-seat pointer)
                           (server-object display surface-id) x y))
  (run-server display))

(defun pointer-of (display &key (pointer-id 35))
  "Return the server's pointer resource the fixture made."
  (server-object display pointer-id))

(defun constraint-of (display &key (object-id 41))
  "Return the server's constraint resource the fixture made."
  (server-object display object-id))

(defun events-on (events object-id)
  "The events in EVENTS whose target is OBJECT-ID."
  (remove-if-not (lambda (event) (= object-id (first event))) events))

(defun event-opcodes (events object-id)
  "The opcodes of the events in EVENTS whose target is OBJECT-ID."
  (mapcar #'second (events-on events object-id)))

(defun map-surface (display socket &key (shm-id 33) (surface-id 31)
                                      (pool-id 20) (buffer-id 21)
                                      (width 200) (height 200))
  "Give SURFACE-ID a WIDTH by HEIGHT ARGB8888 buffer and commit it so it maps."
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

;;; ---------------------------------------------------------------------------
;;; The globals and the manager
;;; ---------------------------------------------------------------------------

(deftest the-pointer-constraints-and-relative-pointer-managers-are-advertised
  (with-constraint-compositor (compositor)
    (let ((display (cf:compositor-display compositor)))
      (let ((constraints (global-named display "zwp_pointer_constraints_v1"))
            (relative (global-named display "zwp_relative_pointer_manager_v1")))
        (ok constraints "the pointer-constraints manager is a global")
        (ok (= 1 (srv:global-version constraints)) "version 1")
        (ok relative "the relative-pointer manager is a global")
        (ok (= 1 (srv:global-version relative)) "version 1")))))

(deftest lock-pointer-makes-a-locked-constraint-object
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (send-constraint display socket :lock)
             (let ((object (constraint-of display))
                   (surface (server-object display 31))
                   (pointer (pointer-of display)))
               (ok (typep object 'srv:zwp-locked-pointer-v1))
               (ok (eq surface (srv:pointer-constraint-surface object)))
               (ok (eq pointer (srv:pointer-constraint-pointer object)))
               (ok (eq (srv:pointer-seat pointer)
                       (srv:pointer-constraint-seat object)))
               (ok (eq :oneshot (srv:pointer-constraint-lifetime object)))
               (ok (member object (srv:surface-pointer-constraints surface)))
               (ok (member object (srv:pointer-constraints pointer)))
               (ok (null (srv:active-pointer-constraint (srv:pointer-seat pointer)
                                                        surface))
                   "no pointer focus means no active constraint")))
        (ffi:close-fd socket)))))

(deftest confine-pointer-makes-a-confined-constraint-object
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (send-constraint display socket :confine :lifetime 2)
             (let ((object (constraint-of display)))
               (ok (typep object 'srv:zwp-confined-pointer-v1))
               (ok (eq :confine (srv:pointer-constraint-kind object)))
               (ok (eq :persistent (srv:pointer-constraint-lifetime object)))))
        (ffi:close-fd socket)))))

(deftest a-second-constraint-on-one-surface-for-one-seat-is-refused
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (send-constraint display socket :lock)
             (send-constraint display socket :confine :object-id 42)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 5 object-id) "the error names the manager")
               (ok (= 1 code) "already_constrained is error 1")
               (ok (search "already has" message))))
        (ffi:close-fd socket)))))

(deftest a-surface-may-constrain-again-once-the-first-object-is-destroyed
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (send-constraint display socket :lock)
             (send-constraint-destroy display socket 41)
             (ok (null (constraint-of display)) "the object is gone")
             (send-constraint display socket :confine :object-id 42)
             (ok (typep (constraint-of display :object-id 42) 'srv:zwp-confined-pointer-v1)
                 "a new constraint is accepted after the first is destroyed"))
        (ffi:close-fd socket)))))

(deftest lock-pointer-refuses-objects-of-the-wrong-kind
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             ;; A surface where the pointer belongs.
             (send-constraint display socket :lock :pointer-arg 31)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 5 object-id))
               (ok (= 0 code) "invalid_object is error 0")
               (ok (search "wl_pointer" message))))
        (ffi:close-fd socket)))))

(deftest lock-pointer-refuses-a-surface-argument-that-is-not-a-surface
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (send-constraint display socket :lock :surface-arg 35)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 5 object-id))
               (ok (= 0 code) "invalid_object")
               (ok (search "wl_surface" message))))
        (ffi:close-fd socket)))))

(deftest an-invalid-lifetime-is-refused
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (send-constraint display socket :lock :lifetime 7)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 5 object-id))
               (ok (= 1 code) "invalid_method is error 1")
               (ok (search "lifetime" message))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Activation and deactivation
;;; ---------------------------------------------------------------------------

(deftest a-lock-activates-when-the-pointer-is-focused-inside-it
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (focus display socket 5 5)
             (read-events socket)                   ; the pointer enter
             (send-constraint display socket :lock)
             (let ((object (constraint-of display)))
               (ok (srv:pointer-constraint-active-p object)
                   "focus inside the region activates the lock at once")
               (ok (equal '(0) (event-opcodes (read-events socket) 41))
                   "the client hears wp_locked_pointer_v1.locked")))
        (ffi:close-fd socket)))))

(deftest a-lock-stays-pending-until-the-pointer-enters-its-region
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (add-rect display socket 40 10 10 20 20)
             (focus display socket 5 5)
             (read-events socket)
             (send-constraint display socket :lock :region-id 40)
             (let ((object (constraint-of display)))
               (ok (not (srv:pointer-constraint-active-p object))
                   "the pointer is outside the lock region")
               (ok (null (read-events socket)) "and nothing was sent"))
             (srv:send-pointer-motion seat 15 15)
             (run-server display)
             (ok (srv:pointer-constraint-active-p (constraint-of display))
                 "moving into the region activates the lock")
             (ok (equal '(0) (event-opcodes (read-events socket) 41))
                 "and the locked event follows the motion"))
        (ffi:close-fd socket)))))

(deftest a-confined-pointer-activates-and-clamps-motion-into-its-region
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (add-rect display socket 40 10 10 20 20)
             (focus display socket 15 15)
             (read-events socket)                   ; the enter
             (send-constraint display socket :confine :region-id 40)
             (ok (srv:pointer-constraint-active-p (constraint-of display))
                 "focus inside the confine region activates it")
             (ok (equal '(0) (event-opcodes (read-events socket) 41))
                 "confined is opcode 0 on the confined pointer")
             (srv:send-pointer-motion seat 100 100)
             (run-server display)
             (ok (= 29 (srv:seat-pointer-x seat)) "x clamps to the region's right edge")
             (ok (= 29 (srv:seat-pointer-y seat)) "y clamps to the region's bottom edge")
             (let ((events (events-on (read-events socket) 35)))
               (destructuring-bind (id opcode reader) (first events)
                 (ok (= 35 id))
                 (ok (= 2 opcode) "wl_pointer.motion")
                 (ok (integerp (wire:read-uint reader)) "time")
                 (ok (= 29 (wire:read-fixed reader)) "the client is told the clamped x")))
             (srv:send-pointer-motion seat -50 -50)
             (run-server display)
             (ok (= 10 (srv:seat-pointer-x seat)) "and clamps to the region's left edge")
             (ok (= 10 (srv:seat-pointer-y seat)) "and top edge"))
        (ffi:close-fd socket)))))

(deftest a-locked-pointer-hears-no-motion-and-keeps-its-position
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (focus display socket 5 5)
             (read-events socket)
             (send-constraint display socket :lock)
             (read-events socket)                   ; the locked event
             (srv:send-pointer-motion seat 30 40)
             (run-server display)
             (ok (null (events-on (read-events socket) 35))
                 "a locked pointer emits no wl_pointer.motion")
             (ok (= 5 (srv:seat-pointer-x seat))
                 "the seat's pointer position stays where the lock froze it")
             (ok (= 5 (srv:seat-pointer-y seat)))
             (srv:send-pointer-button seat #x110 :pressed)
             (run-server display)
             (ok (equal '(3) (event-opcodes (read-events socket) 35))
                 "button events are unaffected by a lock"))
        (ffi:close-fd socket)))))

(deftest a-oneshot-constraint-deactivates-and-never-returns
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (focus display socket 5 5)
             (read-events socket)
             (send-constraint display socket :lock :lifetime 1)
             (read-events socket)                   ; locked
             (srv:set-pointer-focus seat nil 0 0)
             (run-server display)
             (let ((events (read-events socket)))
               (ok (equal '(1) (event-opcodes events 41))
                   "losing focus sends unlocked (opcode 1)"))
             (let ((object (constraint-of display)))
               (ok (not (srv:pointer-constraint-active-p object)))
               (ok (srv:pointer-constraint-spent-p object)
                   "a oneshot constraint is spent by deactivation"))
             (focus display socket 5 5)
             (read-events socket)
             (ok (not (srv:pointer-constraint-active-p (constraint-of display)))
                 "a spent oneshot constraint does not reactivate")
             (ok (null (events-on (read-events socket) 41))
                 "and no locked event is sent"))
        (ffi:close-fd socket)))))

(deftest a-persistent-constraint-reactivates-when-focus-and-region-return
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (focus display socket 5 5)
             (read-events socket)
             (send-constraint display socket :lock :lifetime 2)
             (read-events socket)                   ; locked
             (srv:set-pointer-focus seat nil 0 0)
             (run-server display)
             (ok (equal '(1) (event-opcodes (read-events socket) 41))
                 "losing focus sends unlocked")
             (ok (not (srv:pointer-constraint-spent-p (constraint-of display)))
                 "a persistent constraint is not spent")
             (focus display socket 5 5)
             (ok (srv:pointer-constraint-active-p (constraint-of display))
                 "focus inside the region activates it again")
             (let ((events (read-events socket)))
               (ok (some (lambda (event) (and (= 41 (first event)) (= 0 (second event))))
                         events)
                   "and the locked event is sent again")))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Double-buffered state
;;; ---------------------------------------------------------------------------

(deftest a-set-region-is-double-buffered-and-applied-at-commit
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (focus display socket 15 15)
             (read-events socket)
             (send-constraint display socket :confine)
             (read-events socket)                   ; confined
             (add-rect display socket 40 100 100 20 20)
             (send-set-region display socket 41 :confine 40)
             (let ((object (constraint-of display)))
               (ok (eq :whole (srv:pointer-constraint-effective-region object))
                   "before commit the old (whole-surface) region is in force")
               (ok (srv:pointer-constraint-active-p object)))
             (send-commit display socket)
             (let ((object (constraint-of display)))
               (ok (equal '((100 100 20 20))
                          (srv:pointer-constraint-effective-region object))
                   "commit makes the new region current")
               (ok (not (srv:pointer-constraint-pending-region-p object)))
               (ok (not (srv:pointer-constraint-active-p object))
                   "the pointer is outside the new region, so confinement ends")
               (ok (equal '(1) (event-opcodes (read-events socket) 41))
                   "and the client hears unconfined")))
        (ffi:close-fd socket)))))

(deftest the-effective-region-intersects-the-surface-input-region
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (add-rect display socket 40 0 0 100 100)
             (send-constraint display socket :lock :region-id 40)
             (let ((object (constraint-of display)))
               (ok (equal '((0 0 100 100))
                          (srv:pointer-constraint-effective-region object))
                   "the constraint's own region is the effective region")
               ;; The surface's input region is a smaller rectangle.  (Id 41 is
               ;; the constraint object; the new region takes 42.)
               (create-region display socket 42)
               (add-rect display socket 42 0 0 50 50)
               (send-input-region display socket 42)
               (send-commit display socket)
               (ok (equal '((0 0 50 50))
                          (srv:pointer-constraint-effective-region object))
                   "the input region narrows it to the intersection")
               (ok (srv:pointer-constraint-contains-p object 10 10))
               (ok (not (srv:pointer-constraint-contains-p object 60 60)))))
        (ffi:close-fd socket)))))

(deftest an-empty-constraint-region-allows-nothing
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             ;; The region id 40 is created empty and never added to.
             (focus display socket 5 5)
             (read-events socket)
             (send-constraint display socket :lock :region-id 40)
             (let ((object (constraint-of display)))
               (ok (null (srv:pointer-constraint-effective-region object)))
               (ok (not (srv:pointer-constraint-contains-p object 5 5)))
               (ok (not (srv:pointer-constraint-active-p object)))))
        (ffi:close-fd socket)))))

(deftest a-cursor-position-hint-is-double-buffered
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (focus display socket 5 5)
             (read-events socket)
             (send-constraint display socket :lock)
             (read-events socket)
             (send-cursor-hint display socket 41 25/2 7)
             (let ((object (constraint-of display)))
               (ok (null (srv:zwp-locked-pointer-v1-cursor-position-hint object))
                   "the hint is pending, not current, before the commit")
               (ok (srv:zwp-locked-pointer-v1-cursor-position-hint-pending-p object)))
             (send-commit display socket)
             (let ((object (constraint-of display)))
               (ok (equal (list 25/2 7)
                          (srv:zwp-locked-pointer-v1-cursor-position-hint object))
                   "commit makes the fixed-point hint current")
               (ok (not (srv:zwp-locked-pointer-v1-cursor-position-hint-pending-p
                         object)))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Destruction and inert objects
;;; ---------------------------------------------------------------------------

(deftest destroying-an-active-constraint-releases-the-pointer
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (focus display socket 5 5)
             (read-events socket)
             (send-constraint display socket :lock)
             (ok (srv:pointer-constraint-active-p (constraint-of display)))
             (read-events socket)                   ; locked
             (send-constraint-destroy display socket 41)
             (ok (null (constraint-of display)))
             (let ((events (read-events socket)))
               (ok (null (events-on events 41))
                   "destroying the object sends no unlocked event on the destroyed id")
               (ok (equal '(1) (event-opcodes events 1))
                   "the only message is the wl_display.delete_id"))
             (srv:send-pointer-motion seat 30 40)
             (run-server display)
             (ok (equal '(2) (event-opcodes (read-events socket) 35))
                 "the pointer moves again after the lock is destroyed"))
        (ffi:close-fd socket)))))

(deftest destroying-the-surface-leaves-the-constraint-inert
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (focus display socket 5 5)
             (read-events socket)
             (send-constraint display socket :lock)
             (read-events socket)
             (send-message socket 31 0 nil)         ; wl_surface.destroy
             (run-server display)
             (let ((object (constraint-of display)))
               (ok (null (srv:pointer-constraint-surface object))
                   "the constraint no longer points at the surface")
               (ok (not (srv:pointer-constraint-active-p object))
                   "and is no longer active")
               (ok (equal '(1) (event-opcodes (read-events socket) 41))
                   "the active lock was deactivated before the object went inert"))
             ;; Requests on the inert object are ignored, not errors.
             (send-set-region display socket 41 :lock 40)
             (send-cursor-hint display socket 41 1 2)
             (send-constraint-destroy display socket 41)
             (ok (null (constraint-of display)))
             (ok (not (null (srv:display-clients display)))
                 "the client stayed connected"))
        (ffi:close-fd socket)))))

(deftest destroying-the-pointer-leaves-the-constraint-inert
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (focus display socket 5 5)
             (read-events socket)
             (send-constraint display socket :lock)
             (read-events socket)
             (send-message socket 35 1 nil)         ; wl_pointer.release
             (run-server display)
             (read-events socket)                   ; the pointer leave
             (let ((object (constraint-of display)))
               (ok (null (srv:pointer-constraint-pointer object)))
               (ok (null (srv:pointer-constraint-surface object)))
               (ok (not (srv:pointer-constraint-active-p object))))
             (send-constraint-destroy display socket 41)
             (ok (null (constraint-of display)))
             (ok (not (null (srv:display-clients display)))
                 "the client stayed connected"))
        (ffi:close-fd socket)))))

(deftest destroying-the-manager-leaves-the-constraint-working
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (focus display socket 5 5)
             (read-events socket)
             (send-constraint display socket :lock)
             (read-events socket)                   ; locked
             (send-message socket 5 0 nil)          ; manager.destroy
             (run-server display)
             (ok (null (server-object display 5)))
             (let ((object (constraint-of display)))
               (ok (null (srv:pointer-constraint-manager object)))
               (ok (srv:pointer-constraint-active-p object)
                   "the active lock survives its manager's destruction"))
             (srv:set-pointer-focus seat nil 0 0)
             (run-server display)
             (ok (equal '(1) (event-opcodes (read-events socket) 41))
                 "the constraint still deactivates and tells its client"))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; relative-pointer-v1
;;; ---------------------------------------------------------------------------

(deftest get-relative-pointer-makes-an-object-for-a-pointer
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket :relative-pointer-id 42)
             (let ((object (server-object display 42)))
               (ok (typep object 'srv:zwp-relative-pointer-v1))
               (ok (eq (pointer-of display) (srv:zwp-relative-pointer-v1-pointer object)))
               (ok (member object (srv:pointer-relative-pointers (pointer-of display))))
               (ok (member object (srv:zwp-relative-pointer-manager-v1-objects
                                   (server-object display 6))))))
        (ffi:close-fd socket)))))

(deftest get-relative-pointer-refuses-an-object-that-is-not-a-pointer
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (send-message socket 6 1
                           (lambda (buffer)
                             (wire:put-new-id buffer 42)
                             (wire:put-object buffer 31)))  ; a wl_surface
             (run-server display)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 6 object-id) "the error names the manager")
               (ok (= 0 code) "invalid_object")
               (ok (search "wl_pointer" message))))
        (ffi:close-fd socket)))))

(deftest relative-motion-reaches-a-focused-pointer-and-carries-the-deltas
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket :relative-pointer-id 42)
             (focus display socket 5 5)
             (read-events socket)                   ; the enter
             (ok (= 1 (srv:send-relative-motion seat 10 -4 5/2 -1))
                 "one relative pointer object hears the motion")
             (run-server display)
             (let ((events (events-on (read-events socket) 42))
                   (now (srv:relative-pointer-time)))
               (destructuring-bind (id opcode reader) (first events)
                 (ok (= 42 id))
                 (ok (= 0 opcode) "zwp_relative_pointer_v1.relative_motion")
                 (let ((hi (wire:read-uint reader))
                       (lo (wire:read-uint reader)))
                   (ok (<= (- now 1000000) (+ (ash hi 32) lo) now)
                       "the microsecond timestamp is from this instant"))
                 (ok (= 10 (wire:read-fixed reader)) "dx")
                 (ok (= -4 (wire:read-fixed reader)) "dy")
                 (ok (= 5/2 (wire:read-fixed reader)) "dx_unaccel is fractional")
                 (ok (= -1 (wire:read-fixed reader)) "dy_unaccel"))))
        (ffi:close-fd socket)))))

(deftest relative-motion-needs-the-pointers-focus
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket :relative-pointer-id 42)
             (ok (= 0 (srv:send-relative-motion seat 10 4 10 4))
                 "with no pointer focus there is nothing to send to")
             (ok (null (events-on (read-events socket) 42)))
             (focus display socket 5 5)
             (read-events socket)
             (srv:set-pointer-focus seat nil 0 0)
             (run-server display)
             (read-events socket)
             (ok (= 0 (srv:send-relative-motion seat 3 3 3 3))
                 "clearing the focus takes the relative pointer with it"))
        (ffi:close-fd socket)))))

(deftest relative-motion-only-reaches-the-focused-clients-relative-pointers
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket-a (raw-connect display))
           (socket-b (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket-a :relative-pointer-id 42)
             (bind-pointer-client display socket-b :relative-pointer-id 42
                                  :compositor-id 50 :shm-id 53 :seat-id 54
                                  :pointer-id 55 :surface-id 51 :region-id 60
                                  :manager-id 7 :relative-manager-id 8)
             (focus display socket-a 5 5 :surface-id 31 :pointer-id 35)
             (read-events socket-a)
             (read-events socket-b)
             (ok (= 1 (srv:send-relative-motion seat 2 2 2 2)))
             (run-server display)
             (ok (equal '(0) (event-opcodes (read-events socket-a) 42))
                 "the focused client's relative pointer hears the motion")
             (ok (null (events-on (read-events socket-b) 42))
                 "the other client's relative pointer hears nothing"))
        (ffi:close-fd socket-a)
        (ffi:close-fd socket-b)))))

(deftest destroying-a-relative-pointer-stops-its-events
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket :relative-pointer-id 42)
             (focus display socket 5 5)
             (read-events socket)
             (send-message socket 42 0 nil)         ; relative pointer destroy
             (run-server display)
             (ok (null (server-object display 42)))
             (ok (= 0 (srv:send-relative-motion seat 2 2 2 2))))
        (ffi:close-fd socket)))))

(deftest destroying-the-pointer-makes-the-relative-pointer-inert
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket :relative-pointer-id 42)
             (focus display socket 5 5)
             (read-events socket)
             (send-message socket 35 1 nil)         ; wl_pointer.release
             (run-server display)
             (read-events socket)
             (ok (null (srv:zwp-relative-pointer-v1-pointer
                        (server-object display 42))))
             (ok (= 0 (srv:send-relative-motion seat 2 2 2 2)))
             (send-message socket 42 0 nil)         ; destroy still works
             (run-server display)
             (ok (null (server-object display 42)))
             (ok (not (null (srv:display-clients display)))))
        (ffi:close-fd socket)))))

(deftest destroying-the-relative-manager-leaves-the-object-working
  (with-constraint-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket :relative-pointer-id 42)
             (focus display socket 5 5)
             (read-events socket)
             (send-message socket 6 0 nil)          ; relative manager destroy
             (run-server display)
             (ok (null (server-object display 6)))
             (ok (null (srv:zwp-relative-pointer-v1-manager
                        (server-object display 42))))
             (read-events socket)                   ; delete_id of the manager
             (ok (= 1 (srv:send-relative-motion seat 2 2 2 2)))
             (run-server display)
             (ok (equal '(0) (event-opcodes (read-events socket) 42))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; The framework's pointer path
;;; ---------------------------------------------------------------------------

(deftest a-confined-pointer-cursor-stops-at-the-region-edge
  (with-constraint-compositor (compositor :width 200 :height 200)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (map-surface display socket)
             (add-rect display socket 40 10 10 50 50)
             (cf:inject-pointer-motion compositor 25 25)
             (read-events socket)                   ; the pointer enter
             (send-constraint display socket :confine :region-id 40)
             (ok (srv:pointer-constraint-active-p (constraint-of display)))
             (read-events socket)                   ; confined
             (cf:inject-pointer-motion compositor 100 100)
             (run-server display)
             (ok (= 59 (cf:compositor-cursor-x compositor))
                 "the scene cursor stops at the region's last covered column")
             (ok (= 59 (cf:compositor-cursor-y compositor)))
             (let ((events (events-on (read-events socket) 35)))
               (destructuring-bind (id opcode reader) (first events)
                 (ok (= 35 id))
                 (ok (= 2 opcode) "the client still hears wl_pointer.motion")
                 (wire:read-uint reader)
                 (ok (= 59 (wire:read-fixed reader)) "clamped to the region"))))
        (ffi:close-fd socket)))))

(deftest a-locked-pointer-freezes-the-cursor-and-still-reports-relative-motion
  (with-constraint-compositor (compositor :width 200 :height 200)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket :relative-pointer-id 42)
             (map-surface display socket)
             (cf:inject-pointer-motion compositor 50 40)
             (read-events socket)                   ; the pointer enter
             (send-constraint display socket :lock)
             (ok (srv:pointer-constraint-active-p (constraint-of display)))
             (read-events socket)                   ; locked
             (cf:inject-pointer-motion compositor 80 60)
             (run-server display)
             (ok (= 50 (cf:compositor-cursor-x compositor))
                 "the locked cursor does not move")
             (ok (= 40 (cf:compositor-cursor-y compositor)))
             (let ((events (read-events socket)))
               (ok (null (events-on events 35))
                   "a locked pointer sends the client no wl_pointer.motion")
               (let ((relative (events-on events 42)))
                 (destructuring-bind (id opcode reader) (first relative)
                   (ok (= 42 id))
                   (ok (= 0 opcode) "relative_motion")
                   (wire:read-uint reader)          ; utime_hi
                   (wire:read-uint reader)          ; utime_lo
                   (ok (= 30 (wire:read-fixed reader)) "dx is the device's own motion")
                   (ok (= 20 (wire:read-fixed reader)) "dy is the device's own motion")
                   (ok (= 30 (wire:read-fixed reader)) "dx_unaccel")
                   (ok (= 20 (wire:read-fixed reader)) "dy_unaccel")))))
        (ffi:close-fd socket)))))

(deftest a-confined-pointer-still-reports-the-unclipped-relative-delta
  (with-constraint-compositor (compositor :width 200 :height 200)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket :relative-pointer-id 42)
             (map-surface display socket)
             (add-rect display socket 40 10 10 50 50)
             (cf:inject-pointer-motion compositor 25 25)
             (read-events socket)
             (send-constraint display socket :confine :region-id 40)
             (read-events socket)
             ;; The device reports a 100-pixel move with explicit deltas, while the
             ;; cursor clamps at the region's edge: relative motion is the device's.
             (cf:inject-pointer-motion compositor 125 125
                                       :dx 100 :dy 75
                                       :dx-unaccel 55/2 :dy-unaccel 25/2)
             (run-server display)
             (let ((events (read-events socket)))
               (let ((relative (events-on events 42)))
                 (destructuring-bind (id opcode reader) (first relative)
                   (ok (= 42 id))
                   (ok (= 0 opcode))
                   (wire:read-uint reader)
                   (wire:read-uint reader)
                   (ok (= 100 (wire:read-fixed reader)) "dx is unclipped")
                   (ok (= 75 (wire:read-fixed reader)) "dy is unclipped")
                   (ok (= 55/2 (wire:read-fixed reader)) "dx_unaccel passes through")
                   (ok (= 25/2 (wire:read-fixed reader)) "dy_unaccel passes through")))))
        (ffi:close-fd socket)))))

(deftest destroying-the-lock-lets-the-cursor-move-again
  (with-constraint-compositor (compositor :width 200 :height 200)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-pointer-client display socket)
             (map-surface display socket)
             (cf:inject-pointer-motion compositor 50 40)
             (read-events socket)
             (send-constraint display socket :lock)
             (read-events socket)
             (cf:inject-pointer-motion compositor 80 60)
             (run-server display)
             (ok (= 50 (cf:compositor-cursor-x compositor)))
             (send-constraint-destroy display socket 41)
             (read-events socket)                   ; delete_id of the constraint
             (cf:inject-pointer-motion compositor 90 70)
             (run-server display)
             (ok (= 90 (cf:compositor-cursor-x compositor))
                 "with the lock gone the cursor follows the device again")
             (ok (= 70 (cf:compositor-cursor-y compositor)))
             (ok (equal '(2) (event-opcodes (read-events socket) 35))))
        (ffi:close-fd socket)))))
