;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; tablet-v2: the manager, per-seat tablet seats, tablets, tools, pads and
;;;; their groups/rings/strips/dials, the framework's virtual injection, and the
;;;; libinput decode path that feeds the same seam.

(in-package #:cl-user)

(defpackage #:wayland.test.tablet
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:cf #:cf)
                    (#:li #:cf.backend.libinput)
                    (#:wire #:wayland.wire)
                    (#:ffi #:wayland.ffi)
                    (#:object #:wayland.object))
  (:import-from #:wayland.test.server
                #:run-server
                #:raw-connect
                #:send-message
                #:send-bind
                #:send-get-registry
                #:read-events
                #:error-reply)
  (:documentation
   "Tests for tablet-v2 state machines, cursor shapes for tools, and the
framework tablet seam."))

(in-package #:wayland.test.tablet)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)

(defun make-test-directory ()
  "Create a private runtime directory for a compositor fixture."
  (let ((path (format nil "/tmp/cl-wayland-tablet-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-tablet-compositor
    ((compositor &key (width 256) (height 256)) &body body)
  "Run BODY with COMPOSITOR bound to a headless compositor on a private socket."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width ,width :height ,height
                                :display-name "tablet-test-0"
                                :runtime-dir ,directory)))
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun global-named (display interface)
  "Return the global DISPLAY advertises for INTERFACE, or NIL."
  (find interface (srv:display-globals display)
        :key #'srv:global-interface :test #'string=))

(defun client-at (display index)
  "The INDEX-th client DISPLAY accepted, oldest first."
  (nth index (srv:display-clients display)))

(defun object-in (display client-index id)
  "The server resource for object ID on the CLIENT-INDEX-th connection."
  (object:object-table-ref (srv:client-objects (client-at display client-index)) id))

;;; Client ids used by every test: registry 2, compositor 30, seat 34,
;;; surface 31, tablet manager 5, tablet seat 6.
(defun bind-tablet-client (display socket &key (manager-version 2)
                                             (compositor-id 30) (seat-id 34)
                                             (surface-id 31) (manager-id 5)
                                             (tablet-seat-id 6))
  "Bind the tablet fixture on SOCKET and return SOCKET and the final events.

The final events include the seat's name/capabilities and any tablet_added,
tool_added or pad_added sequences the tablet seat sent because devices already
existed.  Parsing them is how a test gets the server-allocated object ids."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)
  (send-bind socket 2 (srv:global-name (global-named display "wl_compositor"))
             "wl_compositor" 1 compositor-id)
  (send-bind socket 2 (srv:global-name (global-named display "wl_seat"))
             "wl_seat" 4 seat-id)
  (send-bind socket 2
             (srv:global-name (global-named display "zwp_tablet_manager_v2"))
             "zwp_tablet_manager_v2" manager-version manager-id)
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (send-message socket manager-id 0
                (lambda (buffer)
                  (wire:put-new-id buffer tablet-seat-id)
                  (wire:put-object buffer seat-id)))
  (run-server display)
  (let ((events (read-events socket)))
    (values socket events)))

(defun events-on (events object-id)
  "The events in EVENTS whose target is OBJECT-ID."
  (remove-if-not (lambda (event) (= object-id (first event))) events))

(defun event-opcodes (events object-id)
  "The opcodes of the events in EVENTS whose target is OBJECT-ID."
  (mapcar #'second (events-on events object-id)))

(defun event-arg-uint (events object-id opcode)
  "The first uint argument of the first event ON OBJECT-ID with OPCODE."
  (let ((event (find opcode (events-on events object-id) :key #'second)))
    (when event
      (destructuring-bind (id opcode reader) event
        (declare (ignore id opcode))
        (wire:read-uint reader)))))

(defun send-tablet-tool-request (socket object-id opcode writer)
  "Send a request on a tablet-tool object over SOCKET."
  (send-message socket object-id opcode writer))

(defun send-set-cursor (socket tool-id serial surface-id hotspot-x hotspot-y)
  "Send zwp_tablet_tool_v2.set_cursor on TOOL-ID."
  (send-message socket tool-id 0
                (lambda (buffer)
                  (wire:put-uint buffer serial)
                  (wire:put-object buffer surface-id)
                  (wire:put-int buffer hotspot-x)
                  (wire:put-int buffer hotspot-y)))
  nil)

;;; ---------------------------------------------------------------------------
;;; The global and the manager
;;; ---------------------------------------------------------------------------

(deftest the-tablet-manager-is-advertised-at-version-two
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (global (global-named display "zwp_tablet_manager_v2")))
      (ok global "the tablet manager is a global")
      (ok (= 2 (srv:global-version global))
          "version 2 adds bustype and pad dials"))))

(deftest get-tablet-seat-needs-a-wl-seat
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket events)
               (bind-tablet-client display socket)
             (declare (ignore socket events))
             ;; Ask for a tablet seat for the wl_surface: wrong object type.
             (send-message socket 5 0
                           (lambda (buffer)
                             (wire:put-new-id buffer 7)
                             (wire:put-object buffer 31)))
             (run-server display)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 5 object-id) "the error names the manager")
               (ok (= 0 code) "invalid_object")
               (ok (search "wl_seat" message))))
        (ffi:close-fd socket)))))

(deftest a-tablet-seat-created-with-a-client-keeps-its-manager-link
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket events)
               (bind-tablet-client display socket)
             (declare (ignore events))
             (let ((tablet-seat (object-in display 0 6)))
               (ok (typep tablet-seat 'srv:zwp-tablet-seat-v2))
               (ok (eq (object-in display 0 5)
                       (srv:tablet-seat-manager tablet-seat)))
               (ok (eq (srv:seat-resource-seat (object-in display 0 34))
                       (srv:tablet-seat-core tablet-seat)))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Device announcement
;;; ---------------------------------------------------------------------------

(deftest adding-a-tablet-sends-its-description-before-done
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket initial)
               (bind-tablet-client display socket)
             (declare (ignore initial))
             (let ((tablet (cf:inject-tablet-add compositor
                                                 :name "Test Tablet"
                                                 :vid #x56a :pid #x123
                                                 :paths '("/dev/input/event7")
                                                 :bustype :usb)))
               (run-server display)
               (let* ((events (read-events socket))
                      (tablet-id (event-arg-uint events 6 0)))
                 (ok tablet-id "a tablet_added event allocated an object")
                 (ok (typep (object-in display 0 tablet-id) 'srv:zwp-tablet-v2))
                 (ok (eq tablet (srv:zwp-tablet-v2-device
                                (object-in display 0 tablet-id))))
                 (let* ((description (events-on events tablet-id))
                        (opcodes (mapcar #'second description)))
                   (ok (equal '(0 1 2 5 3) opcodes)
                       "name, id, path, bustype, done in that order")
                   (destructuring-bind (id opcode reader) (first description)
                     (declare (ignore id opcode))
                     (ok (equal "Test Tablet" (wire:read-string reader))))
                   (destructuring-bind (id opcode reader) (second description)
                     (declare (ignore id opcode))
                     (ok (= #x56a (wire:read-uint reader)))
                     (ok (= #x123 (wire:read-uint reader))))
                   (destructuring-bind (id opcode reader) (third description)
                     (declare (ignore id opcode))
                     (ok (equal "/dev/input/event7" (wire:read-string reader))))
                   (destructuring-bind (id opcode reader) (fourth description)
                     (declare (ignore id opcode))
                     (ok (= 3 (wire:read-uint reader))
                         "the USB bustype is sent as its enum value"))))))
        (ffi:close-fd socket)))))

(deftest a-late-client-is-told-about-existing-devices
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (seat (srv:global-data (global-named display "wl_seat"))))
      (srv:add-tablet-device seat :name "Existing" :vid 1 :pid 2)
      (srv:add-tablet-tool-device seat :tool-type :pen :capabilities '(:pressure))
      (srv:add-tablet-pad-device seat :path "/dev/input/event8"
                                       :groups '((:buttons (0 1) :rings 1)))
      (let ((socket (raw-connect display)))
        (unwind-protect
             (multiple-value-bind (socket events)
                 (bind-tablet-client display socket)
               (declare (ignore socket))
               (ok (find 0 (event-opcodes events 6))
                   "tablet_added was sent when the tablet seat was created")
               (ok (find 1 (event-opcodes events 6))
                   "tool_added was sent")
               (ok (find 2 (event-opcodes events 6))
                   "pad_added was sent"))
          (ffi:close-fd socket))))))

(deftest a-version-one-client-does-not-hear-version-two-tablet-events
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket initial)
               (bind-tablet-client display socket :manager-version 1)
             (declare (ignore initial))
             (cf:inject-tablet-add compositor :name "Old" :vid 1 :pid 2
                                                :bustype :virtual)
             (let ((pad (cf:inject-tablet-pad-add
                         compositor
                         :path "/dev/input/event9"
                         :groups '((:buttons (0) :dials 1)))))
               (declare (ignore pad))
               (run-server display)
               (let* ((events (read-events socket))
                      (tablet-id (event-arg-uint events 6 0)))
                 (ok (equal '(0 1 3) (event-opcodes events tablet-id))
                     "bustype is since version 2 and is skipped")
                 ;; The pad description has no dial event at version 1.
                 (let* ((pad-id (event-arg-uint events 6 2))
                        (group-event (find 0 (events-on events pad-id) :key #'second)))
                   (destructuring-bind (id opcode reader) group-event
                     (declare (ignore id opcode))
                     (let ((group-id (wire:read-uint reader)))
                       (ok (not (find 6 (event-opcodes events group-id)))
                           "the since-2 dial event is not sent to a v1 client")))))))
        (ffi:close-fd socket)))))

(deftest adding-a-tool-sends-type-serial-id-capabilities-then-done
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket initial)
               (bind-tablet-client display socket)
             (declare (ignore initial))
             (let ((tool (cf:inject-tablet-tool-add
                          compositor
                          :tool-type :eraser
                          :hardware-serial #x123456789abcdef0
                          :hardware-id #x802
                          :capabilities '(:tilt :pressure))))
               (run-server display)
               (let* ((events (read-events socket))
                      (tool-id (event-arg-uint events 6 1)))
                 (ok tool-id "tool_added allocated a tool object")
                 (ok (eq tool (srv:zwp-tablet-tool-v2-device
                               (object-in display 0 tool-id))))
                 (let ((description (events-on events tool-id)))
                   (ok (equal '(0 1 2 3 3 4) (mapcar #'second description))
                       "type, serial, wacom id, capabilities, done")
                   (destructuring-bind (id opcode reader) (first description)
                     (declare (ignore id opcode))
                     (ok (= #x141 (wire:read-uint reader))
                         "an eraser is 0x141 on the wire"))
                   (destructuring-bind (id opcode reader) (second description)
                     (declare (ignore id opcode))
                     (ok (= #x12345678 (wire:read-uint reader)))
                     (ok (= #x9abcdef0 (wire:read-uint reader))))
                   (destructuring-bind (id opcode reader) (third description)
                     (declare (ignore id opcode))
                     (ok (= 0 (wire:read-uint reader)))
                     (ok (= #x802 (wire:read-uint reader))))
                   (let ((capabilities
                           (mapcar (lambda (event)
                                     (destructuring-bind (id opcode reader) event
                                       (declare (ignore id opcode))
                                       (wire:read-uint reader)))
                                   (subseq description 3 5))))
                     (ok (equal '(1 2) capabilities)
                         "tilt is 1 and pressure is 2"))))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Tool events and focus
;;; ---------------------------------------------------------------------------

(deftest tool-events-are-gated-by-proximity
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket initial)
               (bind-tablet-client display socket)
             (declare (ignore initial))
             (multiple-value-bind (tool tablet) (tool-and-tablet display compositor)
               (declare (ignore tablet))
               (run-server display)
               (read-events socket)
               ;; No proximity yet: event seams send nothing.
               (ok (zerop (cf:inject-tablet-tool-motion compositor tool 5 5))
                   "a tool out of proximity delivers no motion")
               (ok (null (read-events socket :timeout 0.05))
                   "and the client hears nothing")))
        (ffi:close-fd socket)))))

(defun tool-and-tablet (display compositor)
  "Ensure one tablet and one tool are on the seat and return (values tool tablet)."
  (let* ((seat (srv:global-data (global-named display "wl_seat")))
         (tablet (or (first (srv:seat-tablets seat))
                     (cf:inject-tablet-add compositor :name "T" :vid 1 :pid 1)))
         (tool (or (first (srv:seat-tablet-tools seat))
                   (cf:inject-tablet-tool-add
                    compositor :tool-type :pen
                               :capabilities '(:tilt :pressure :distance :rotation
                                               :slider :wheel)))))
    (values tool tablet)))

(deftest a-tool-delivers-motion-and-axes-to-its-proximity-surface
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket initial)
               (bind-tablet-client display socket)
             (declare (ignore initial))
             (multiple-value-bind (tool tablet) (tool-and-tablet display compositor)
               (run-server display)
               (let* ((events (read-events socket))
                      (tool-id (event-arg-uint events 6 1)))
                 (declare (ignore events))
                 (let ((surface (object-in display 0 31)))
                   (ok (integerp (cf:inject-tablet-tool-proximity-in
                                  compositor tool surface tablet :time 10))
                       "proximity_in returns a serial")
                   (run-server display)
                   (let ((close-events (read-events socket)))
                     (ok (find 6 (event-opcodes close-events tool-id))
                         "proximity_in reached the client"))
                   (ok (= 1 (cf:inject-tablet-tool-motion compositor tool 12.5 7))
                       "motion reaches the focused tool")
                   (ok (= 1 (cf:inject-tablet-tool-pressure compositor tool 30000)))
                   (ok (= 1 (cf:inject-tablet-tool-distance compositor tool 2000)))
                   (ok (= 1 (cf:inject-tablet-tool-tilt compositor tool 10 -5)))
                   (ok (= 1 (cf:inject-tablet-tool-rotation compositor tool 45)))
                   (ok (= 1 (cf:inject-tablet-tool-slider compositor tool -100)))
                   (ok (= 1 (cf:inject-tablet-tool-wheel compositor tool 15 1)))
                   (ok (= 1 (cf:inject-tablet-tool-frame compositor tool :time 25)))
                   (run-server display)
                   (let* ((events (read-events socket))
                          (tool-events (events-on events tool-id)))
                     (ok (equal '(10 11 12 13 14 15 16 18)
                                (mapcar #'second tool-events))
                         "motion, pressure, distance, tilt, rotation, slider,
wheel and frame in that order")
                     (destructuring-bind (id opcode reader) (first tool-events)
                       (declare (ignore id opcode))
                       (ok (= 25/2 (wire:read-fixed reader)))
                       (ok (= 7 (wire:read-fixed reader))))
                     (destructuring-bind (id opcode reader) (second tool-events)
                       (declare (ignore id opcode))
                       (ok (= 30000 (wire:read-uint reader))))
                     (destructuring-bind (id opcode reader) (third tool-events)
                       (declare (ignore id opcode))
                       (ok (= 2000 (wire:read-uint reader))))
                     (destructuring-bind (id opcode reader) (fourth tool-events)
                       (declare (ignore id opcode))
                       (ok (= 10 (wire:read-fixed reader)))
                       (ok (= -5 (wire:read-fixed reader))))
                     (destructuring-bind (id opcode reader) (fifth tool-events)
                       (declare (ignore id opcode))
                       (ok (= 45 (wire:read-fixed reader))))
                     (destructuring-bind (id opcode reader) (sixth tool-events)
                       (declare (ignore id opcode))
                       (ok (= -100 (wire:read-int reader))))
                     (destructuring-bind (id opcode reader) (seventh tool-events)
                       (declare (ignore id opcode))
                       (ok (= 15 (wire:read-fixed reader)))
                       (ok (= 1 (wire:read-int reader))))
                     (destructuring-bind (id opcode reader) (eighth tool-events)
                       (declare (ignore id opcode))
                       (ok (= 25 (wire:read-uint reader)))))))))
        (ffi:close-fd socket)))))

(deftest tip-and-button-events-carry-serials
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket initial)
               (bind-tablet-client display socket)
             (declare (ignore initial))
             (multiple-value-bind (tool tablet) (tool-and-tablet display compositor)
               (run-server display)
               (let* ((events (read-events socket))
                      (tool-id (event-arg-uint events 6 1))
                      (surface (object-in display 0 31)))
                 (cf:inject-tablet-tool-proximity-in compositor tool surface tablet)
                 (run-server display)
                 (read-events socket)
                 (let ((down-serial (cf:inject-tablet-tool-down compositor tool))
                       (button-serial (cf:inject-tablet-tool-button
                                       compositor tool #x14a :pressed))
                       (up-serial (cf:inject-tablet-tool-up compositor tool))
                       (release-serial (cf:inject-tablet-tool-button
                                        compositor tool #x14a :released)))
                   (run-server display)
                   (let ((tool-events (events-on (read-events socket) tool-id)))
                     (ok (equal '(8 17 9 17)
                                (mapcar #'second tool-events)))
                     (destructuring-bind (id opcode reader) (first tool-events)
                       (declare (ignore id opcode))
                       (ok (= down-serial (wire:read-uint reader))))
                     (destructuring-bind (id opcode reader) (second tool-events)
                       (declare (ignore id opcode))
                       (ok (= button-serial (wire:read-uint reader)))
                       (ok (= #x14a (wire:read-uint reader)))
                       (ok (= 1 (wire:read-uint reader))))
                     (destructuring-bind (id opcode reader) (third tool-events)
                       (declare (ignore id opcode reader))
                       (ok (integerp up-serial)))
                     (destructuring-bind (id opcode reader) (fourth tool-events)
                       (declare (ignore id opcode))
                       (ok (= release-serial (wire:read-uint reader)))
                       (ok (= #x14a (wire:read-uint reader)))
                       (ok (= 0 (wire:read-uint reader)))))))))
        (ffi:close-fd socket)))))

(deftest proximity-moves-between-clients-and-cancels-the-old-one
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket-a (raw-connect display))
           (socket-b (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket-a initial-a)
               (bind-tablet-client display socket-a)
             (declare (ignore initial-a))
             (multiple-value-bind (socket-b initial-b)
                 (bind-tablet-client display socket-b)
               (declare (ignore initial-b))
               (multiple-value-bind (tool tablet) (tool-and-tablet display compositor)
                 ;; Both clients already had tablet/tool announced before the
                 ;; devices were created, so add them now and drain.
                 (run-server display)
                 (let* ((events-a (read-events socket-a))
                        (events-b (read-events socket-b)))
                   (declare (ignore events-a events-b))
                   (let* ((tool-id-a (event-arg-uint events-a 6 1))
                          (tool-id-b (event-arg-uint events-b 6 1))
                          (surface-a (object-in display 0 31))
                          (surface-b (object-in display 1 31)))
                     (cf:inject-tablet-tool-proximity-in
                      compositor tool surface-a tablet)
                     (run-server display)
                     (read-events socket-a)
                     (ok (= 1 (cf:inject-tablet-tool-motion compositor tool 1 2))
                         "client A hears motion")
                     (run-server display)
                     (ok (= 1 (length (events-on (read-events socket-a) tool-id-a))))
                     (cf:inject-tablet-tool-proximity-in
                      compositor tool surface-b tablet)
                     (run-server display)
                     (let ((a-events (read-events socket-a))
                           (b-events (read-events socket-b)))
                       (ok (find 7 (event-opcodes a-events tool-id-a))
                           "client A receives proximity_out")
                       (ok (find 6 (event-opcodes b-events tool-id-b))
                           "client B receives proximity_in"))
                     (ok (= 1 (cf:inject-tablet-tool-motion compositor tool 3 4))
                         "after the move client B is the one in proximity")
                     (run-server display)
                     (ok (null (read-events socket-a :timeout 0.05))
                         "client A hears no motion")
                     (ok (= 1 (length (events-on (read-events socket-b) tool-id-b)))))))))
        (ffi:close-fd socket-a)
        (ffi:close-fd socket-b)))))

;;; ---------------------------------------------------------------------------
;;; Cursor surfaces and named cursor shapes for a tool
;;; ---------------------------------------------------------------------------

(deftest a-tool-cursor-surface-takes-the-role-and-requires-proximity-serial
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket initial)
               (bind-tablet-client display socket)
             (declare (ignore initial))
             (multiple-value-bind (tool tablet) (tool-and-tablet display compositor)
               (run-server display)
               (let* ((events (read-events socket))
                      (tool-id (event-arg-uint events 6 1))
                      (surface (object-in display 0 31))
                      (tool-resource (object-in display 0 tool-id)))
                 (declare (ignore tablet))
                 (send-set-cursor socket tool-id 0 31 1 2)
                 (run-server display)
                 (ok (null (srv:zwp-tablet-tool-v2-cursor-surface tool-resource))
                     "set_cursor outside proximity is ignored")
                 (let* ((serial (cf:inject-tablet-tool-proximity-in
                                 compositor tool surface
                                 (first (srv:seat-tablets
                                         (srv:global-data
                                          (global-named display "wl_seat")))))))
                   (run-server display)
                   (read-events socket)
                   (send-set-cursor socket tool-id serial 31 3 4)
                   (run-server display)
                   (ok (eq surface (srv:zwp-tablet-tool-v2-cursor-surface
                                    tool-resource)))
                   (ok (eq tool-resource (srv:surface-shell-surface surface))
                       "the surface carries the tablet tool cursor role")
                   (ok (eq :tablet-tool-cursor
                           (srv:xdg-surface-role-name tool-resource)))
                   (send-set-cursor socket tool-id (1+ serial) nil 0 0)
                   (run-server display)
                   (ok (eq surface (srv:zwp-tablet-tool-v2-cursor-surface
                                    tool-resource))
                       "a stale serial changes nothing")))))
        (ffi:close-fd socket)))))

(deftest a-cursor-surface-already-used-by-another-tool-is-a-role-error
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket initial)
               (bind-tablet-client display socket)
             (declare (ignore initial))
             (let* ((seat (srv:global-data (global-named display "wl_seat")))
                    (tablet (cf:inject-tablet-add compositor :name "T" :vid 1 :pid 1))
                    (tool-a (cf:inject-tablet-tool-add compositor :tool-type :pen))
                    (tool-b (cf:inject-tablet-tool-add compositor :tool-type :eraser
                                                                     :hardware-serial 5)))
               (run-server display)
               (let* ((events (read-events socket))
                      (surface (object-in display 0 31))
                      ;; Find the two tool ids from tool_added events.
                      (tool-ids
                        (loop for event in (events-on events 6)
                              when (= 1 (second event))
                                collect (destructuring-bind (id opcode reader) event
                                          (declare (ignore id opcode))
                                          (wire:read-uint reader)))))
                 (declare (ignore seat))
                 (ok (= 2 (length tool-ids)))
                 (let ((serial-a (cf:inject-tablet-tool-proximity-in
                                  compositor tool-a surface tablet)))
                   (run-server display)
                   (read-events socket)
                   (send-set-cursor socket (first tool-ids) serial-a 31 0 0)
                   (run-server display)
                   (cf:inject-tablet-tool-proximity-out compositor tool-a)
                   (cf:inject-tablet-tool-proximity-in compositor tool-b surface tablet)
                   (run-server display)
                   (read-events socket)
                   ;; tool-b's proximity serial is fresh; get it from the server.
                   (let* ((tool-b-resource
                            (object-in display 0 (second tool-ids)))
                          (serial-b (srv:zwp-tablet-tool-v2-proximity-serial
                                     tool-b-resource)))
                     (send-set-cursor socket (second tool-ids) serial-b 31 0 0)
                     (run-server display)
                     (destructuring-bind (object-id code message)
                         (error-reply (read-events socket))
                       (ok (= (second tool-ids) object-id))
                       (ok (= 0 code) "zwp_tablet_tool_v2.error.role")
                       (ok (search "role" message))))))))
        (ffi:close-fd socket)))))

(deftest a-tool-cursor-shape-is-accepted-with-its-proximity-serial
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket initial)
               (bind-tablet-client display socket)
             (declare (ignore initial))
             (send-bind socket 2
                        (srv:global-name (global-named display
                                                      "wp_cursor_shape_manager_v1"))
                        "wp_cursor_shape_manager_v1" 2 7)
             (run-server display)
             (read-events socket)
             (multiple-value-bind (tool tablet) (tool-and-tablet display compositor)
               (run-server display)
               (let* ((events (read-events socket))
                      (tool-id (event-arg-uint events 6 1))
                      (surface (object-in display 0 31))
                      (tool-resource (object-in display 0 tool-id)))
                 (send-message socket 7 2
                               (lambda (buffer)
                                 (wire:put-new-id buffer 8)
                                 (wire:put-object buffer tool-id)))
                 (run-server display)
                 (let ((serial (cf:inject-tablet-tool-proximity-in
                                compositor tool surface tablet)))
                   (run-server display)
                   (read-events socket)
                   (send-set-cursor socket tool-id serial 31 0 0)
                   (run-server display)
                   (ok (eq surface (srv:zwp-tablet-tool-v2-cursor-surface
                                    tool-resource)))
                   (send-message socket 8 1
                                 (lambda (buffer)
                                   (wire:put-uint buffer serial)
                                   (wire:put-uint buffer 9))) ; text
                   (run-server display)
                   (ok (eq :text (srv:zwp-tablet-tool-v2-cursor-shape
                                  tool-resource))
                       "set_shape with the proximity serial names the shape")
                   (ok (null (srv:zwp-tablet-tool-v2-cursor-surface tool-resource))
                       "a named shape withdraws the surface cursor")
                   (ok (null (srv:surface-shell-surface surface))
                       "the surface's cursor role is released")))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Pads
;;; ---------------------------------------------------------------------------

(defun bind-pad-and-read (display socket compositor)
  "Add one pad with two groups and return (values pad-id ring-id strip-id dial-id)."
  (let ((pad (cf:inject-tablet-pad-add
              compositor
              :path "/dev/input/event10"
              :buttons 4
              :groups '((:buttons (0 1) :rings 1 :modes 2 :mode 1)
                        (:buttons (2 3) :strips 1 :dials 1)))))
    (run-server display)
    (let* ((events (read-events socket))
           (pad-id (event-arg-uint events 6 2))
           (pad-events (events-on events pad-id))
           (groups '())
           (rings '())
           (strips '())
           (dials '()))
      (dolist (event pad-events)
        (destructuring-bind (id opcode reader) event
          (declare (ignore id))
          (case opcode
            (0 (let ((group-id (wire:read-uint reader)))
                 (push group-id groups)
                 (let ((group-events (events-on events group-id)))
                   (dolist (group-event group-events)
                     (destructuring-bind (gid gopcode greader) group-event
                       (declare (ignore gid))
                       (case gopcode
                         (1 (push (wire:read-uint greader) rings))
                         (2 (push (wire:read-uint greader) strips))
                         (6 (push (wire:read-uint greader) dials))))))))
            (t nil))))
      (values pad-id (first (last rings)) (first (last strips))
              (first (last dials))))))

(deftest a-pad-announces-groups-axes-dials-and-done
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket initial)
               (bind-tablet-client display socket)
             (declare (ignore initial))
             (multiple-value-bind (pad-id ring-id strip-id dial-id)
                 (bind-pad-and-read display socket compositor)
               (ok pad-id "pad_added allocated a pad object")
               (let* ((pad (object-in display 0 pad-id))
                      (groups (srv:zwp-tablet-pad-v2-groups pad)))
                 (ok (= 2 (length groups)))
                 (ok (= 4 (srv:tablet-pad-device-buttons
                           (srv:zwp-tablet-pad-v2-device pad))))
                 (ok ring-id "a ring object was announced")
                 (ok strip-id "a strip object was announced")
                 (ok dial-id "a dial object was announced at version 2")
                 (ok (= 2 (srv:zwp-tablet-pad-group-v2-modes (first groups)))
                     "the version-2 group announces two modes")
                 (ok (= 1 (srv:zwp-tablet-pad-group-v2-mode (first groups)))))))
        (ffi:close-fd socket)))))

(deftest pad-events-need-pad-focus-and-use-the-mode-serial
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket initial)
               (bind-tablet-client display socket)
             (declare (ignore initial))
             (cf:inject-tablet-add compositor :name "T" :vid 1 :pid 1)
             (multiple-value-bind (pad-id ring-id strip-id dial-id)
                 (bind-pad-and-read display socket compositor)
               (declare (ignore strip-id dial-id))
               (let* ((seat (srv:global-data (global-named display "wl_seat")))
                      (pad (srv:zwp-tablet-pad-v2-device (object-in display 0 pad-id)))
                      (surface (object-in display 0 31))
                      (tablet (first (srv:seat-tablets seat))))
                 (ok (zerop (cf:inject-tablet-pad-button compositor pad 0 :pressed))
                     "an unfocused pad sends no button")
                 (ok (integerp (cf:inject-tablet-pad-enter
                                compositor pad surface tablet))
                     "enter returns the focus serial")
                 (run-server display)
                 (let* ((events (read-events socket))
                        (enter (find 5 (events-on events pad-id) :key #'second))
                        (serial (destructuring-bind (id opcode reader) enter
                                  (declare (ignore id opcode))
                                  (wire:read-uint reader))))
                   (ok (= 1 (cf:inject-tablet-pad-button
                             compositor pad 0 :pressed)))
                   (ok (= 1 (cf:inject-tablet-pad-ring
                             compositor pad 0 90 :source :finger)))
                   (ok (= 1 (cf:inject-tablet-pad-dial
                             compositor pad 0 120)))
                   (run-server display)
                   (let* ((events (read-events socket))
                          (pad-events (events-on events pad-id))
                          (ring-events (events-on events ring-id))
                          (dial-events (events-on events dial-id)))
                     (ok (find 4 (mapcar #'second pad-events))
                         "the button event reached the focused pad")
                     (ok (equal '(0 1 3) (mapcar #'second ring-events))
                         "ring source, angle and frame")
                     (ok (equal '(0 1) (mapcar #'second dial-events))
                         "dial delta and frame")
                     ;; Feedback with the focus/mode serial is accepted.
                     (send-message socket pad-id 0
                                   (lambda (buffer)
                                     (wire:put-uint buffer 0)
                                     (wire:put-string buffer "Button 0")
                                     (wire:put-uint buffer serial)))
                     (run-server display)
                     (let ((pad-resource (object-in display 0 pad-id)))
                       (ok (assoc 0 (srv:zwp-tablet-pad-v2-button-feedback pad-resource))
                           "matching serial records button feedback"))
                     ;; A stale serial is ignored.
                     (send-message socket pad-id 0
                                   (lambda (buffer)
                                     (wire:put-uint buffer 0)
                                     (wire:put-string buffer "Stale")
                                     (wire:put-uint buffer (1+ serial))))
                     (run-server display)
                     (let ((pad-resource (object-in display 0 pad-id)))
                       (ok (equal "Button 0"
                                  (cadr (assoc 0 (srv:zwp-tablet-pad-v2-button-feedback
                                                  pad-resource)))))
                       (ok (= 1 (cf:inject-tablet-pad-leave compositor pad))))
                     (ok (zerop (cf:inject-tablet-pad-button
                                 compositor pad 0 :released))))))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Lifetimes and removal
;;; ---------------------------------------------------------------------------

(deftest removing-devices-sends-removed-and-leaves-resources-destroyable
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket initial)
               (bind-tablet-client display socket)
             (declare (ignore initial))
             (multiple-value-bind (tool tablet) (tool-and-tablet display compositor)
               (run-server display)
               (let* ((events (read-events socket))
                      (tool-id (event-arg-uint events 6 1))
                      (tablet-id (event-arg-uint events 6 0))
                      (surface (object-in display 0 31)))
                 (cf:inject-tablet-tool-proximity-in
                  compositor tool surface tablet)
                 (run-server display)
                 (read-events socket)
                 (cf:inject-tablet-tool-remove compositor tool)
                 (cf:inject-tablet-remove compositor tablet)
                 (run-server display)
                 (let ((events (read-events socket)))
                   (ok (equal '(7 5) (event-opcodes events tool-id))
                       "proximity_out precedes removed on the tool")
                   (ok (find 4 (event-opcodes events tablet-id))
                       "the tablet hears removed"))
                 (ok (srv:tablet-tool-device-removed-p tool))
                 (ok (srv:tablet-device-removed-p tablet))
                 ;; The client may still destroy the objects it was given.
                 (send-message socket tool-id 1 nil)
                 (send-message socket tablet-id 0 nil)
                 (run-server display)
                 (ok (null (object-in display 0 tool-id)))
                 (ok (null (object-in display 0 tablet-id))))))
        (ffi:close-fd socket)))))

(deftest destroying-the-manager-and-seat-leaves-tools-and-pads-working
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket initial)
               (bind-tablet-client display socket)
             (declare (ignore initial))
             (multiple-value-bind (tool tablet) (tool-and-tablet display compositor)
               (run-server display)
               (let* ((events (read-events socket))
                      (tool-id (event-arg-uint events 6 1))
                      (surface (object-in display 0 31)))
                 (send-message socket 5 1 nil) ; manager.destroy
                 (send-message socket 6 0 nil) ; tablet seat.destroy
                 (run-server display)
                 (ok (null (object-in display 0 5)))
                 (ok (null (object-in display 0 6)))
                 (ok (null (srv:zwp-tablet-tool-v2-tablet-seat
                            (object-in display 0 tool-id))))
                 (ok (integerp (cf:inject-tablet-tool-proximity-in
                                compositor tool surface tablet))
                     "a tool survives its manager and seat objects")
                 (run-server display)
                 (ok (find 6 (event-opcodes (read-events socket) tool-id))
                     "and still receives protocol events"))))
        (ffi:close-fd socket)))))

(deftest destroying-a-surface-breaks-tool-proximity
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket initial)
               (bind-tablet-client display socket)
             (declare (ignore initial))
             (multiple-value-bind (tool tablet) (tool-and-tablet display compositor)
               (run-server display)
               (let* ((events (read-events socket))
                      (tool-id (event-arg-uint events 6 1))
                      (tool-resource (object-in display 0 tool-id))
                      (surface (object-in display 0 31)))
                 (cf:inject-tablet-tool-proximity-in
                  compositor tool surface tablet)
                 (run-server display)
                 (read-events socket)
                 (send-message socket 31 0 nil) ; wl_surface.destroy
                 (run-server display)
                 (ok (null (srv:zwp-tablet-tool-v2-proximity-surface tool-resource))
                     "surface destruction clears the tool's proximity")
                 (ok (find 7 (event-opcodes (read-events socket) tool-id))
                     "the client hears proximity_out before the surface is gone"))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; libinput decode and the framework sink seam
;;; ---------------------------------------------------------------------------

(deftest libinput-tablet-event-types-have-kinds-and-caps-are-correct
  (ok (eq :tablet-tool-axis (li:event-kind li:+event-tablet-tool-axis+)))
  (ok (eq :tablet-tool-proximity (li:event-kind li:+event-tablet-tool-proximity+)))
  (ok (eq :tablet-tool-tip (li:event-kind li:+event-tablet-tool-tip+)))
  (ok (eq :tablet-tool-button (li:event-kind li:+event-tablet-tool-button+)))
  (ok (eq :tablet-pad-button (li:event-kind li:+event-tablet-pad-button+)))
  (ok (eq :tablet-pad-ring (li:event-kind li:+event-tablet-pad-ring+)))
  (ok (eq :tablet-pad-strip (li:event-kind li:+event-tablet-pad-strip+)))
  (ok (eq :tablet-pad-key (li:event-kind li:+event-tablet-pad-key+)))
  (ok (eq :tablet-pad-dial (li:event-kind li:+event-tablet-pad-dial+)))
  ;; Capabilities are libinput's enum, and gesture is 5, not 3: tablet tool
  ;; sits at 3 and tablet pad at 4.
  (ok (= 3 li:+cap-tablet-tool+))
  (ok (= 4 li:+cap-tablet-pad+))
  (ok (= 5 li:+cap-gesture+))
  (ok (eq :pen (li:tablet-tool-type-keyword 1)))
  (ok (eq :lens (li:tablet-tool-type-keyword 7)))
  (ok (eq :finger (li:tablet-pad-source-keyword 2)))
  (ok (null (li:tablet-pad-source-keyword 1))))

(deftest libinput-tablet-event-payloads-reach-the-sink
  (let* ((events '())
         (driver (li:make-input-driver
                  :width 800 :height 600
                  :sink (lambda (kind payload) (push (cons kind payload) events)))))
    (unwind-protect
         (progn
           (li:apply-raw-event
            driver
            (li:make-raw-event
             :kind :tablet-tool-axis
             :time 40 :device '(:sysname "event1" :caps (:tablet-tool))
             :tool '(:key 1 :tool-type :pen :capabilities (:pressure :tilt))
             :changed '(:x :pressure :tilt) :absolute-x 100d0 :absolute-y 200d0
             :pressure 0.5d0 :tilt-x 10d0 :tilt-y -5d0))
           (li:apply-raw-event
            driver
            (li:make-raw-event
             :kind :tablet-pad-dial
             :time 50 :device '(:sysname "event2" :caps (:tablet-pad))
             :dial-number 1 :dial-delta 120d0 :pad-mode 1 :pad-mode-group 0))
           (ok (= 1 (li:input-driver-tablet-tool-count driver)))
           (ok (= 1 (li:input-driver-tablet-pad-count driver)))
           (let* ((tool (cdr (first (remove :tablet-tool events :key #'car
                                                                    :test-not #'eq))))
                  (pad (cdr (first (remove :tablet-pad events :key #'car
                                                                  :test-not #'eq)))))
             (ok (eq :axis (getf tool :event)))
             (ok (= 100d0 (getf tool :x)))
             (ok (= 200d0 (getf tool :y)))
             (ok (= 0.5d0 (getf tool :pressure)))
             (ok (= 10d0 (getf tool :tilt-x)))
             (ok (= -5d0 (getf tool :tilt-y)))
             (ok (eq :dial (getf pad :event)))
             (ok (= 1 (getf pad :dial-number)))
             (ok (= 120d0 (getf pad :dial-delta)))
             (ok (= 1 (getf pad :mode)))))
      (li:close-input driver))))

(deftest every-tablet-cffi-call-resolves-in-the-library
  (dolist (name '("libinput_event_get_tablet_tool_event"
                  "libinput_event_get_tablet_pad_event"
                  "libinput_event_tablet_tool_x_has_changed"
                  "libinput_event_tablet_tool_get_x_transformed"
                  "libinput_event_tablet_tool_get_y_transformed"
                  "libinput_event_tablet_tool_get_pressure"
                  "libinput_event_tablet_tool_get_distance"
                  "libinput_event_tablet_tool_get_tilt_x"
                  "libinput_event_tablet_tool_get_tilt_y"
                  "libinput_event_tablet_tool_get_rotation"
                  "libinput_event_tablet_tool_get_slider_position"
                  "libinput_event_tablet_tool_get_wheel_delta"
                  "libinput_event_tablet_tool_get_wheel_delta_discrete"
                  "libinput_event_tablet_tool_get_tool"
                  "libinput_event_tablet_tool_get_proximity_state"
                  "libinput_event_tablet_tool_get_tip_state"
                  "libinput_event_tablet_tool_get_button"
                  "libinput_event_tablet_tool_get_button_state"
                  "libinput_tablet_tool_get_type"
                  "libinput_tablet_tool_get_tool_id"
                  "libinput_tablet_tool_get_serial"
                  "libinput_tablet_tool_is_unique"
                  "libinput_tablet_tool_has_pressure"
                  "libinput_tablet_tool_has_distance"
                  "libinput_tablet_tool_has_tilt"
                  "libinput_tablet_tool_has_rotation"
                  "libinput_tablet_tool_has_slider"
                  "libinput_tablet_tool_has_wheel"
                  "libinput_event_tablet_pad_get_ring_position"
                  "libinput_event_tablet_pad_get_ring_number"
                  "libinput_event_tablet_pad_get_ring_source"
                  "libinput_event_tablet_pad_get_strip_position"
                  "libinput_event_tablet_pad_get_strip_number"
                  "libinput_event_tablet_pad_get_strip_source"
                  "libinput_event_tablet_pad_get_button_number"
                  "libinput_event_tablet_pad_get_button_state"
                  "libinput_event_tablet_pad_get_key"
                  "libinput_event_tablet_pad_get_key_state"
                  "libinput_event_tablet_pad_get_dial_delta_v120"
                  "libinput_event_tablet_pad_get_dial_number"
                  "libinput_event_tablet_pad_get_mode"
                  "libinput_event_tablet_pad_get_mode_group"
                  "libinput_device_tablet_pad_get_num_buttons"
                  "libinput_device_tablet_pad_get_num_rings"
                  "libinput_device_tablet_pad_get_num_strips"
                  "libinput_device_tablet_pad_get_num_dials"
                  "libinput_device_tablet_pad_get_num_mode_groups"
                  "libinput_device_tablet_pad_get_mode_group"
                  "libinput_tablet_pad_mode_group_has_button"
                  "libinput_tablet_pad_mode_group_has_ring"
                  "libinput_tablet_pad_mode_group_has_strip"
                  "libinput_tablet_pad_mode_group_has_dial"
                  "libinput_device_get_id_bustype"))
    (ok (cffi:foreign-symbol-pointer name) name)))

(deftest a-libinput-shaped-device-and-tool-payload-reaches-the-client
  (with-tablet-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (multiple-value-bind (socket initial)
               (bind-tablet-client display socket)
             (declare (ignore initial))
             (let* ((device '(:sysname "event7" :name "Virtual Pen Tablet"
                              :vendor #x56a :product #x123 :bustype 3
                              :caps (:tablet-tool) :tablet-pad nil))
                    (tool '(:key 99 :name "Pen" :tool-type :pen
                            :hardware-serial nil :hardware-id nil
                            :capabilities (:pressure))))
               (cf:handle-tablet-input compositor :device-added device)
               (run-server display)
               (let ((events (read-events socket)))
                 (ok (find 0 (event-opcodes events 6)) "the tablet was announced"))
               ;; Focus the pointer on the surface so proximity has a target.
               (let ((surface (object-in display 0 31)))
                 (srv:set-pointer-focus (srv:global-data
                                         (global-named display "wl_seat"))
                                        surface 0 0))
               (cf:handle-tablet-input
                compositor :tablet-tool
                (list :time 10 :device device :tool tool
                      :event :proximity :proximity :in
                      :x 50d0 :y 60d0 :pressure 0.5d0))
               (cf:handle-tablet-input
                compositor :tablet-tool
                (list :time 20 :device device :tool tool
                      :event :axis :pressure 0.75d0))
               (run-server display)
               (let* ((events (read-events socket))
                      (tool-id (event-arg-uint events 6 1)))
                 (ok tool-id "the tool was announced when its first event arrived")
                 (let ((opcodes (event-opcodes events tool-id)))
                   (ok (find 6 opcodes) "proximity_in reached the client")
                   (ok (find 10 opcodes) "motion from the proximity axes reached it")
                   (ok (find 18 opcodes) "frames followed the events")))))
        (ffi:close-fd socket)))))
