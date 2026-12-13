;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; xdg-output and fractional-scale, plus the protocol half of output hotplug.
;;;;
;;;; A headless compositor is the fixture: it advertises the output and both
;;;; managers, so a test sees the same events a real client would.  The hotplug
;;;; test adds a second wl_output at runtime and withdraws it, which is the part
;;;; of a hotplug the protocol layer owns while the scene still renders one
;;;; output.

(in-package #:cl-user)

(defpackage #:wayland.test.output-protocols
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
                #:server-object)
  (:documentation
   "Tests for xdg-output, fractional-scale and output announcement."))

(in-package #:wayland.test.output-protocols)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------
;;
;; A test needs a compositor of its own -- a private runtime directory, a private
;; socket -- and requests written by hand, so that it chooses the object ids and
;; the versions the compositor sees.

;; Per-process counter, so two fixtures in one run never take the same name.
(defvar *directory-counter* 0)

(defun make-test-directory ()
  "Create a private runtime directory for a compositor fixture; return its path.

The name mixes the universal time with a per-process counter, so fixtures in one
run never share a name.  The directory is created and its mode set to 0700, and
the returned path ends in a slash."
  (let ((path (format nil "/tmp/cl-wayland-output-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-output-compositor ((compositor &key (width 800) (height 600)
                                                    (scale 1))
                                  &body body)
  "Run BODY with a headless compositor on a private socket and a quiet server.

COMPOSITOR is bound to the compositor for BODY, whose forms run as an implicit
progn.  WIDTH and HEIGHT are the output's size in pixels and SCALE its buffer
scale; they default to 800 by 600 at scale 1.  The server logs at :warn, so
connect and disconnect chatter does not drown a failing test's output.  On the
way out the fixture closes the display and deletes the runtime directory, so a
failed test leaves neither a socket nor a temporary tree behind."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width ,width :height ,height :scale ,scale
                                :display-name "output-test-0"
                                :runtime-dir ,directory)))
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun global-named (display interface)
  "Return the global DISPLAY advertises under INTERFACE, or NIL.

INTERFACE is compared as a string, since the registry announcement of a global
carries nothing else to match on; the name and version used by a bind are then
read from the returned object."
  (find interface (srv:display-globals display)
        :key #'srv:global-interface :test #'string=))

(defun bind-outputs (display socket &key (output-version 4) (xdg-version 3)
                                       (fractional-version 1)
                                       (compositor-id 30) (shm-id 33)
                                       (output-id 34) (xdg-id 5)
                                       (fractional-id 6) (surface-id 31))
  "Bind wl_compositor, wl_shm, wl_output and both scale managers; return the events.

OUTPUT-VERSION, XDG-VERSION and FRACTIONAL-VERSION are the versions claimed for
wl_output, for its xdg-output manager and for its fractional-scale manager.
COMPOSITOR-ID, SHM-ID, OUTPUT-ID, XDG-ID, FRACTIONAL-ID and SURFACE-ID are the
client-side ids to use; the wl_surface is created here because a fractional
scale attaches to one.

The returned list is the two wl_shm format events followed by the six wl_output
events -- geometry, mode, done, scale, name and description -- in that order, so
a test can inspect them or discard them before creating an object."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)                          ; the global announcements
  (send-bind socket 2 (srv:global-name (global-named display "wl_compositor"))
             "wl_compositor" 1 compositor-id)
  (send-bind socket 2 (srv:global-name (global-named display "wl_shm"))
             "wl_shm" 1 shm-id)
  (send-bind socket 2 (srv:global-name (global-named display "wl_output"))
             "wl_output" output-version output-id)
  (send-bind socket 2 (srv:global-name (global-named display "zxdg_output_manager_v1"))
             "zxdg_output_manager_v1" xdg-version xdg-id)
  (send-bind socket 2
             (srv:global-name (global-named display "wp_fractional_scale_manager_v1"))
             "wp_fractional_scale_manager_v1" fractional-version fractional-id)
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (run-server display)
  (read-events socket))

(defun create-xdg-output (display socket &key (xdg-id 5) (output-id 34)
                                            (object-id 40))
  "Create a zxdg_output_v1 for OUTPUT-ID and run one server cycle.

XDG-ID is the manager and OBJECT-ID the new object.  zxdg_output_manager_v1's
get_xdg_output names the new id before the output it describes, which is the
order the wire format requires.  Returns NIL; the caller reads the events the
compositor queued."
  (send-message socket xdg-id 1
                (lambda (buffer)
                  (wire:put-new-id buffer object-id)
                  (wire:put-object buffer output-id)))
  (run-server display))

(defun create-fractional-scale (display socket &key (manager-id 6)
                                                 (surface-id 31) (object-id 41))
  "Create a wp_fractional_scale_v1 for SURFACE-ID and run one server cycle.

MANAGER-ID is the fractional-scale manager and OBJECT-ID the new object.  The
protocol allows one scale object per surface, so a test that wants a second one
passes a different SURFACE-ID or expects fractional_scale_exists.  Returns NIL;
the caller reads the events the compositor queued."
  (send-message socket manager-id 1
                (lambda (buffer)
                  (wire:put-new-id buffer object-id)
                  (wire:put-object buffer surface-id)))
  (run-server display))

(defun messages-on (events object-id &optional opcode)
  "Return the messages in EVENTS that arrived on OBJECT-ID, in their original order.

Each message is (OBJECT-ID OPCODE READER).  OPCODE, when given, keeps only the
events of that request; NIL keeps every event on the object."
  (remove-if-not (lambda (event)
                   (and (= object-id (first event))
                        (or (null opcode) (= opcode (second event)))))
                 events))

(defun read-position (event)
  "Decode an xdg_output.logical_position event and return it as (X Y).

The event's reader is consumed, so the event decodes only once."
  (let ((reader (third event)))
    (list (wire:read-int reader) (wire:read-int reader))))

(defun read-size (event)
  "Decode an xdg_output.logical_size event and return it as (WIDTH HEIGHT).

The event's reader is consumed, and the width precedes the height on the wire."
  (let ((reader (third event)))
    (list (wire:read-int reader) (wire:read-int reader))))

;; A name or description event: one length-prefixed string and nothing else.
(defun read-string-event (event)
  (wire:read-string (third event)))

;;; ---------------------------------------------------------------------------
;;; xdg-output
;;; ---------------------------------------------------------------------------
;;
;; zxdg_output_v1 relays the compositor's layout view of an output -- logical
;; position, logical size, name and description -- and the version decides which
;; request closes the batch: a version-2 object ends with xdg_output.done, a
;; version-3 one with wl_output.done and never sends the deprecated event.  The
;; tests below pin both terminators, the resize path and the manager's
;; destruction, which the spec says leaves existing objects working.

(deftest xdg-output-sends-logical-geometry-and-ends-with-wl-output-done
  (with-output-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-outputs display socket)
             (create-xdg-output display socket)
             (let ((events (read-events socket)))
               (let ((position (first (messages-on events 40 0)))
                     (size (first (messages-on events 40 1)))
                     (name (first (messages-on events 40 3)))
                     (description (first (messages-on events 40 4))))
                 (ok (equal '(0 0) (read-position position)))
                 (ok (equal '(800 600) (read-size size)))
                 (ok (equal "HEADLESS-1" (read-string-event name)))
                 (ok (search "cl-compositor-framework"
                             (read-string-event description)))
                 (ok (messages-on events 34 2)
                     "a version-3 object ends with wl_output.done")
                 (ok (null (messages-on events 40 2))
                     "and does not send the deprecated xdg_output.done"))))
        (ffi:close-fd socket)))))

(deftest a-version-two-xdg-output-gets-its-own-done
  (with-output-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-outputs display socket :xdg-version 2)
             (create-xdg-output display socket)
             (let ((events (read-events socket)))
               (ok (messages-on events 40 2)
                   "xdg_output.done is the version-2 terminator")))
        (ffi:close-fd socket)))))

(deftest a-resize-updates-the-logical-size
  (with-output-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-outputs display socket)
             (create-xdg-output display socket)
             (read-events socket)              ; the batch sent at creation
             (cf:resize-compositor compositor 512 384)
             (run-server display)
             (let* ((events (read-events socket))
                    (size (first (messages-on events 40 1))))
               (ok (equal '(512 384) (read-size size))
                   "xdg-output follows the output's layout size")
               (ok (messages-on events 34 2))
               (let ((reader (third (first (messages-on events 34 1)))))
                 (wire:read-uint reader)     ; skip the mode's flags word
                 (ok (equal (list (wire:read-uint reader)
                                  (wire:read-uint reader))
                            '(512 384))
                     "wl_output.mode carries the new hardware size"))))
        (ffi:close-fd socket)))))

(deftest destroying-the-xdg-manager-leaves-its-objects-working
  (with-output-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-outputs display socket)
             (create-xdg-output display socket)
             (read-events socket)
             (send-message socket 5 0 nil)      ; xdg_output_manager.destroy
             (run-server display)
             (ok (null (server-object display 5)))
             (cf:resize-compositor compositor 500 400)
             (run-server display)
             (ok (messages-on (read-events socket) 40 1)
                 "the spec says existing objects are not affected"))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Output announcement: the protocol half of hotplug
;;; ---------------------------------------------------------------------------
;;
;; A client hears of a new output as wl_registry.global and of a removed one as
;; wl_registry.global_remove.  A client that bound the output before it went away
;; keeps its resource, which the test checks; the scene keeps rendering one
;; output throughout, so what is under test here is the protocol half alone.

(deftest an-output-can-be-added-and-removed-while-a-client-is-connected
  (with-output-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-outputs display socket)
             (let ((global (cf:add-output-global compositor
                                                 :name "SECOND-1"
                                                 :x 1280 :y 0
                                                 :width 800 :height 600)))
               (run-server display)
               (let ((announcement (first (read-events socket))))
                 (ok (= 0 (second announcement)) "wl_registry.global")
                 (ok (= (srv:global-name global)
                        (wire:read-uint (third announcement)))
                     "the announced global is the one just added"))
               (send-bind socket 2 (srv:global-name global)
                          "wl_output" 4 35)
               (run-server display)
               (read-events socket)          ; the second output's initial batch
               (create-xdg-output display socket :output-id 35 :object-id 42)
               (let ((events (read-events socket)))
                 (ok (equal '(1280 0) (read-position (first (messages-on events 42 0)))))
                 (ok (equal '(800 600) (read-size (first (messages-on events 42 1)))))
                 (ok (equal "SECOND-1"
                            (read-string-event (first (messages-on events 42 3))))))
               (cf:remove-output-global compositor global)
               (run-server display)
               (let ((removal (first (read-events socket))))
                 (ok (= 1 (second removal)) "wl_registry.global_remove")
                 (ok (= (srv:global-name global)
                        (wire:read-uint (third removal)))))
               (ok (server-object display 35)
                   "a client that already bound the output keeps its resource")))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Fractional scale
;;; ---------------------------------------------------------------------------
;;
;; wp_fractional_scale_v1 reports the scale a surface should use in 120ths, so
;; 2.0 arrives as 240, and a surface may have only one such object.  The tests
;; cover the announcement, the refusal of a second object, a re-announcement
;; after a scale change and what survives the manager's destruction.

(deftest fractional-scale-is-announced-in-120ths
  (with-output-compositor (compositor :scale 2)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-outputs display socket)
             (create-fractional-scale display socket)
             (let ((event (first (messages-on (read-events socket) 41 0))))
               (ok event "preferred_scale arrived")
               (ok (= 240 (wire:read-uint (third event)))
                   "a scale-2 output is 240/120")))
        (ffi:close-fd socket)))))

(deftest a-fractional-output-announces-a-whole-scale-and-its-real-mode
  ;; wl_output.scale is an integer argument and wp_fractional_scale_v1 is 120ths, so a
  ;; 3/2 output answers both questions and they are not the same number: a client that
  ;; cannot draw fractionally hears 2 (the ceiling, so its buffer is downsampled and
  ;; stays sharp rather than being upscaled from 1) and a client that can hears 180.
  ;; The mode is the hardware size, 800x600 layout by 1200x900 device pixels.
  (with-output-compositor (compositor :width 800 :height 600 :scale 3/2)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (let* ((events (bind-outputs display socket))
                  (mode (first (messages-on events 34 1)))
                  (scale (first (messages-on events 34 3))))
             (ok mode "the mode arrived")
             (let ((reader (third mode)))
               (wire:read-uint reader)    ; the mode's flags word
               (ok (equal (list (wire:read-uint reader) (wire:read-uint reader))
                          '(1200 900))
                   "the mode is the layout size times 3/2"))
             (ok (= 2 (wire:read-uint (third scale)))
                 "wl_output.scale is the ceiling of 3/2")
             (create-fractional-scale display socket)
             (let ((event (first (messages-on (read-events socket) 41 0))))
               (ok event "preferred_scale arrived")
               (ok (= 180 (wire:read-uint (third event)))
                   "a 3/2 output is 180/120")))
        (ffi:close-fd socket)))))

(deftest a-second-fractional-scale-object-for-one-surface-is-refused
  (with-output-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-outputs display socket)
             (create-fractional-scale display socket)
             (read-events socket)
             (create-fractional-scale display socket :object-id 42)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 6 object-id) "the error names the manager")
               (ok (= 0 code) "fractional_scale_exists")
               (ok (search "already has" message))))
        (ffi:close-fd socket)))))

(deftest the-compositor-can-re-announce-a-preferred-scale
  (with-output-compositor (compositor :scale 2)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-outputs display socket)
             (create-fractional-scale display socket)
             (read-events socket)
             (srv:notify-fractional-scale-changed (server-object display 31))
             (run-server display)
             (let ((event (first (messages-on (read-events socket) 41 0))))
               (ok (= 240 (wire:read-uint (third event)))))
             (send-message socket 41 0 nil)     ; fractional_scale.destroy
             (run-server display)
             (srv:notify-fractional-scale-changed (server-object display 31))
             (run-server display)
             (ok (null (messages-on (read-events socket) 41 0))
                 "a destroyed object is not told anything"))
        (ffi:close-fd socket)))))

(deftest destroying-the-fractional-scale-manager-leaves-its-object-alive
  (with-output-compositor (compositor :scale 2)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-outputs display socket)
             (create-fractional-scale display socket)
             (read-events socket)
             (send-message socket 6 0 nil)      ; fractional_scale_manager.destroy
             (run-server display)
             (srv:notify-fractional-scale-changed (server-object display 31))
             (run-server display)
             (ok (messages-on (read-events socket) 41 0)))
        (ffi:close-fd socket)))))
