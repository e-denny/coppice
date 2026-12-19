;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; pointer-gestures-v1: the manager, the swipe, pinch and hold objects, and the
;;;; framework's gesture injection seam.
;;;;
;;;; The protocol tests drive a raw connection through a headless compositor: the
;;;; global, the three gesture objects, the begin/update/end events and their
;;;; serials, the focus gating, and the inert objects left by destroyed objects,
;;;; pointers and the manager.  The framework tests inject a gesture through
;;;; CF:INJECT-POINTER-GESTURE and read the wire, the same path a touchpad's libinput
;;;; events take.

(in-package #:cl-user)

(defpackage #:wayland.test.pointer-gestures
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
   "Tests for zwp_pointer_gestures_v1 and the seat's gesture path."))

(in-package #:wayland.test.pointer-gestures)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)

(defun make-test-directory ()
  "Create a private runtime directory for a compositor fixture."
  (let ((path (format nil "/tmp/cl-wayland-gesture-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-gesture-compositor ((compositor &key (width 256) (height 256)) &body body)
  "Run BODY with COMPOSITOR bound to a headless compositor on a private socket."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width ,width :height ,height
                                :display-name "gesture-test-0"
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
  "Return the seat DISPLAY's wl_seat fixture uses."
  (srv:global-data
   (find "wl_seat" (srv:display-globals display)
         :key #'srv:global-interface :test #'string=)))

;;; Client-side object ids every fixture uses:
;;;   registry 2, compositor 30, seat 34, pointer 35, surface 31,
;;;   gestures manager 5, swipe 41, pinch 42, hold 43.
(defun send-get-gesture (socket kind id &key (manager-id 5) (pointer-id 35))
  "Send the manager request that makes gesture object ID of KIND for POINTER-ID."
  (send-message socket manager-id
                (case kind
                  (:swipe 0)
                  (:pinch 1)
                  (:hold 3))
                (lambda (buffer)
                  (wire:put-new-id buffer id)
                  (wire:put-object buffer pointer-id))))

(defun bind-gesture-client (display socket &key (manager-version 3)
                                                (manager-id 5)
                                                (compositor-id 30)
                                                (seat-version 4)
                                                (seat-id 34)
                                                (pointer-id 35)
                                                (surface-id 31)
                                                (swipe-id nil)
                                                (pinch-id nil)
                                                (hold-id nil))
  "Bind the globals, make a surface and a pointer, and optionally gesture objects.

The gesture manager is bound at MANAGER-VERSION, which must be at most 3.  SWIPE-ID,
PINCH-ID and HOLD-ID, when non-nil, ask the manager for that kind of gesture object
for the pointer.  Returns SOCKET with the initial events drained."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)
  (send-bind socket 2 (srv:global-name (global-named display "wl_compositor"))
             "wl_compositor" 1 compositor-id)
  (send-bind socket 2 (srv:global-name (global-named display "wl_seat"))
             "wl_seat" seat-version seat-id)
  (send-bind socket 2 (srv:global-name (global-named display
                                                      "zwp_pointer_gestures_v1"))
             "zwp_pointer_gestures_v1" manager-version manager-id)
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (send-message socket seat-id 0
                (lambda (buffer) (wire:put-new-id buffer pointer-id)))
  (when swipe-id
    (send-get-gesture socket :swipe swipe-id
                      :manager-id manager-id :pointer-id pointer-id))
  (when pinch-id
    (send-get-gesture socket :pinch pinch-id
                      :manager-id manager-id :pointer-id pointer-id))
  (when hold-id
    (send-get-gesture socket :hold hold-id
                      :manager-id manager-id :pointer-id pointer-id))
  (run-server display)
  (read-events socket)
  socket)

(defun focus (display socket x y &key (surface-id 31) (pointer-id 35))
  "Give the pointer focus on SURFACE-ID of SOCKET at (X, Y) and run the server."
  (let ((pointer (server-object display pointer-id)))
    (srv:set-pointer-focus (srv:pointer-seat pointer)
                           (server-object display surface-id) x y))
  (run-server display))

(defun events-on (events object-id)
  "The events in EVENTS whose target is OBJECT-ID."
  (remove-if-not (lambda (event) (= object-id (first event))) events))

(defun event-opcodes (events object-id)
  "The opcodes of the events in EVENTS whose target is OBJECT-ID."
  (mapcar #'second (events-on events object-id)))

;;; ---------------------------------------------------------------------------
;;; The global and the manager
;;; ---------------------------------------------------------------------------

(deftest the-pointer-gestures-manager-is-advertised
  (with-gesture-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (global (global-named display "zwp_pointer_gestures_v1")))
      (ok global "the pointer-gestures manager is a global")
      (ok (= 3 (srv:global-version global))
          "version 3 carries release and hold gestures"))))

(deftest get-gesture-makes-swipe-pinch-and-hold-objects
  (with-gesture-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-gesture-client display socket
                                  :swipe-id 41 :pinch-id 42 :hold-id 43)
             (let ((pointer (server-object display 35))
                   (manager (server-object display 5)))
               (ok (typep (server-object display 41) 'srv:zwp-pointer-gesture-swipe-v1))
               (ok (typep (server-object display 42) 'srv:zwp-pointer-gesture-pinch-v1))
               (ok (typep (server-object display 43) 'srv:zwp-pointer-gesture-hold-v1))
               (dolist (id '(41 42 43))
                 (let ((object (server-object display id)))
                   (ok (eq pointer (srv:pointer-gesture-pointer object)))
                   (ok (eq manager (srv:pointer-gesture-manager object)))
                   (ok (member object (srv:pointer-gestures pointer))
                       "the pointer owns the object")
                   (ok (null (srv:pointer-gesture-begin-serial object))
                       "an object starts idle")))
               (ok (= 3 (length (srv:zwp-pointer-gestures-v1-objects manager)))
                   "the manager remembers all three objects")))
        (ffi:close-fd socket)))))

(deftest a-gesture-request-refuses-an-object-that-is-not-a-pointer
  (with-gesture-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-gesture-client display socket)
             (send-get-gesture socket :swipe 41 :pointer-id 31) ; a wl_surface
             (run-server display)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 5 object-id) "the error names the manager")
               (ok (= 0 code) "invalid_object")
               (ok (search "wl_pointer" message))))
        (ffi:close-fd socket)))))

(deftest a-version-2-client-cannot-ask-for-a-hold-gesture
  (with-gesture-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-gesture-client display socket :manager-version 2)
             (send-get-gesture socket :hold 43)
             (run-server display)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 5 object-id))
               (ok (= 1 code) "invalid_method: get_hold_gesture is since version 3")
               (ok (search "version" message))))
        (ffi:close-fd socket)))))

(deftest releasing-the-manager-leaves-the-gesture-object-working
  (with-gesture-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-gesture-client display socket :swipe-id 41)
             (focus display socket 5 5)
             (read-events socket)                   ; pointer enter
             (send-message socket 5 2 nil)         ; manager.release (since 2)
             (run-server display)
             (ok (null (server-object display 5)) "the manager id is gone")
             (ok (null (srv:pointer-gesture-manager (server-object display 41)))
                 "the object drops its manager link")
             (ok (= 1 (cf:inject-pointer-gesture compositor :swipe :begin
                                                 :fingers 3 :time 10)))
             (run-server display)
             (ok (equal '(0) (event-opcodes (read-events socket) 41))
                 "the object still hears begin after its manager was released"))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Events
;;; ---------------------------------------------------------------------------

(deftest a-swipe-gesture-sends-begin-update-and-end
  (with-gesture-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-gesture-client display socket :swipe-id 41)
             (focus display socket 5 5)
             (read-events socket)                   ; pointer enter
             (ok (= 1 (cf:inject-pointer-gesture compositor :swipe :begin
                                                 :fingers 3 :time 1200)))
             (run-server display)
             (let ((begin-events (events-on (read-events socket) 41)))
               (ok (= 1 (length begin-events)))
               (destructuring-bind (id opcode reader) (first begin-events)
                 (ok (= 41 id))
                 (ok (= 0 opcode) "zwp_pointer_gesture_swipe_v1.begin")
                 (let ((serial (wire:read-uint reader)))
                   (ok (integerp serial) "a fresh serial")
                   (ok (= 1200 (wire:read-uint reader)) "the time passed through")
                   (ok (= 31 (wire:read-object reader))
                       "the focused surface is the gesture's surface")
                   (ok (= 3 (wire:read-uint reader)) "the finger count")
                   ;; The end carries the begin's serial.
                   (ok (= 1 (cf:inject-pointer-gesture compositor :swipe :update
                                                       :dx 21/2 :dy -2 :time 1210)))
                   (run-server display)
                   (let ((update-events (events-on (read-events socket) 41)))
                     (ok (= 1 (length update-events)))
                     (destructuring-bind (id opcode reader) (first update-events)
                       (ok (= 41 id))
                       (ok (= 1 opcode) "zwp_pointer_gesture_swipe_v1.update")
                       (ok (= 1210 (wire:read-uint reader)) "time")
                       (ok (= 21/2 (wire:read-fixed reader)) "dx is fixed point")
                       (ok (= -2 (wire:read-fixed reader)) "dy is fixed point")))
                   (ok (= 1 (cf:inject-pointer-gesture compositor :swipe :end
                                                       :time 1220)))
                   (run-server display)
                   (let ((end-events (events-on (read-events socket) 41)))
                     (ok (= 1 (length end-events)))
                     (destructuring-bind (id opcode reader) (first end-events)
                       (ok (= 41 id))
                       (ok (= 2 opcode) "zwp_pointer_gesture_swipe_v1.end")
                       (ok (= serial (wire:read-uint reader))
                           "end carries the begin's serial")
                       (ok (= 1220 (wire:read-uint reader)) "time")
                       (ok (= 0 (wire:read-int reader)) "not cancelled")))))))
        (ffi:close-fd socket)))))

(deftest a-pinch-gesture-carries-scale-rotation-and-cancellation
  (with-gesture-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-gesture-client display socket :pinch-id 42)
             (focus display socket 5 5)
             (read-events socket)
             (ok (= 1 (cf:inject-pointer-gesture compositor :pinch :begin
                                                 :fingers 2 :time 10)))
             (run-server display)
             (let ((begin-events (events-on (read-events socket) 42))
                   (serial nil))
               (destructuring-bind (id opcode reader) (first begin-events)
                 (ok (= 42 id))
                 (ok (= 0 opcode) "zwp_pointer_gesture_pinch_v1.begin")
                 (setf serial (wire:read-uint reader))
                 (ok (= 10 (wire:read-uint reader)))
                 (ok (= 31 (wire:read-object reader)))
                 (ok (= 2 (wire:read-uint reader))))
               (ok (= 1 (cf:inject-pointer-gesture compositor :pinch :update
                                                   :dx 3 :dy -4
                                                   :scale 3/2 :rotation 30
                                                   :time 20)))
               (run-server display)
               (let ((update-events (events-on (read-events socket) 42)))
                 (ok (= 1 (length update-events)))
                 (destructuring-bind (id opcode reader) (first update-events)
                   (ok (= 42 id))
                   (ok (= 1 opcode) "zwp_pointer_gesture_pinch_v1.update")
                   (ok (= 20 (wire:read-uint reader)))
                   (ok (= 3 (wire:read-fixed reader)) "dx")
                   (ok (= -4 (wire:read-fixed reader)) "dy")
                   (ok (= 3/2 (wire:read-fixed reader)) "absolute scale")
                   (ok (= 30 (wire:read-fixed reader)) "clockwise degrees")))
               (ok (= 1 (cf:inject-pointer-gesture compositor :pinch :end
                                                   :time 30 :cancelled t)))
               (run-server display)
               (let ((end-events (events-on (read-events socket) 42)))
                 (ok (= 1 (length end-events)))
                 (destructuring-bind (id opcode reader) (first end-events)
                   (ok (= 42 id))
                   (ok (= 2 opcode) "zwp_pointer_gesture_pinch_v1.end")
                   (ok (= serial (wire:read-uint reader)))
                   (ok (= 30 (wire:read-uint reader)))
                   (ok (= 1 (wire:read-int reader)) "cancelled")))))
        (ffi:close-fd socket)))))

(deftest a-hold-gesture-has-begin-and-end
  (with-gesture-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-gesture-client display socket :hold-id 43)
             (focus display socket 5 5)
             (read-events socket)
             (ok (= 1 (cf:inject-pointer-gesture compositor :hold :begin
                                                 :fingers 1 :time 100)))
             (run-server display)
             (let ((begin-events (events-on (read-events socket) 43))
                   (serial nil))
               (destructuring-bind (id opcode reader) (first begin-events)
                 (ok (= 43 id))
                 (ok (= 0 opcode) "zwp_pointer_gesture_hold_v1.begin")
                 (setf serial (wire:read-uint reader))
                 (ok (= 100 (wire:read-uint reader)))
                 (ok (= 31 (wire:read-object reader)))
                 (ok (= 1 (wire:read-uint reader))))
               (ok (= 1 (cf:inject-pointer-gesture compositor :hold :end
                                                   :time 110)))
               (run-server display)
               (let ((end-events (events-on (read-events socket) 43)))
                 (ok (= 1 (length end-events)))
                 (destructuring-bind (id opcode reader) (first end-events)
                   (ok (= 43 id))
                   (ok (= 1 opcode) "zwp_pointer_gesture_hold_v1.end")
                   (ok (= serial (wire:read-uint reader)))
                   (ok (= 110 (wire:read-uint reader)))
                   (ok (= 0 (wire:read-int reader)))))))
        (ffi:close-fd socket)))))

(deftest a-hold-has-no-update-event
  (with-gesture-compositor (compositor)
    (ok (handler-case
            (progn (cf:inject-pointer-gesture compositor :hold :update) nil)
          (error () t))
        "injecting a hold update is a programming error, not a wire event")))

(deftest update-and-end-without-begin-are-dropped
  (with-gesture-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-gesture-client display socket :swipe-id 41)
             (focus display socket 5 5)
             (read-events socket)
             (ok (zerop (cf:inject-pointer-gesture compositor :swipe :update
                                                 :dx 1 :dy 1)))
             (ok (zerop (cf:inject-pointer-gesture compositor :swipe :end)))
             (run-server display)
             (ok (null (events-on (read-events socket) 41))
                 "no begin means nothing to update or end"))
        (ffi:close-fd socket)))))

(deftest a-gesture-begin-needs-pointer-focus
  (with-gesture-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-gesture-client display socket :swipe-id 41)
             (ok (zerop (cf:inject-pointer-gesture compositor :swipe :begin
                                                 :fingers 3 :time 10))
                 "no pointer focus, no gesture begin")
             (run-server display)
             (ok (null (events-on (read-events socket) 41))))
        (ffi:close-fd socket)))))

(deftest a-gesture-reaches-only-objects-of-its-kind-and-focus
  (with-gesture-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket-a (raw-connect display))
           (socket-b (raw-connect display)))
      (unwind-protect
           (progn
             (bind-gesture-client display socket-a :swipe-id 41 :pinch-id 42)
             (bind-gesture-client display socket-b
                                  :compositor-id 50 :seat-id 54
                                  :pointer-id 55 :surface-id 51
                                  :manager-id 7 :swipe-id 44)
             (focus display socket-a 5 5 :surface-id 31 :pointer-id 35)
             (read-events socket-a)
             (read-events socket-b)
             (ok (= 1 (cf:inject-pointer-gesture compositor :swipe :begin
                                                 :fingers 3 :time 10)))
             (run-server display)
             (ok (equal '(0) (event-opcodes (read-events socket-a) 41))
                 "the focused client's swipe object hears the begin")
             (ok (null (events-on (read-events socket-a) 42))
                 "the same pointer's pinch object does not")
             (ok (null (events-on (read-events socket-b) 44))
                 "the other client's swipe object does not"))
        (ffi:close-fd socket-a)
        (ffi:close-fd socket-b)))))

(deftest a-begin-on-an-active-gesture-ends-it-as-cancelled-first
  (with-gesture-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-gesture-client display socket :swipe-id 41)
             (focus display socket 5 5)
             (read-events socket)
             (cf:inject-pointer-gesture compositor :swipe :begin :fingers 3 :time 10)
             (run-server display)
             (let ((first-serial nil))
               (destructuring-bind (id opcode reader)
                   (first (events-on (read-events socket) 41))
                 (declare (ignore id opcode))
                 (setf first-serial (wire:read-uint reader)))
               (ok (= 1 (cf:inject-pointer-gesture compositor :swipe :begin
                                                   :fingers 3 :time 20)))
               (run-server display)
               (let* ((events (events-on (read-events socket) 41))
                      (end-event (first events))
                      (begin-event (second events)))
                 (ok (= 2 (length events)))
                 (destructuring-bind (id opcode reader) end-event
                   (ok (= 41 id))
                   (ok (= 2 opcode) "the old gesture ends first")
                   (ok (= first-serial (wire:read-uint reader)))
                   (ok (= 20 (wire:read-uint reader)))
                   (ok (= 1 (wire:read-int reader)) "cancelled"))
                 (destructuring-bind (id opcode reader) begin-event
                   (ok (= 41 id))
                   (ok (= 0 opcode))
                   (let ((second-serial (wire:read-uint reader)))
                     (ok (integerp second-serial))
                     (ok (/= first-serial second-serial)
                         "the new gesture has its own serial"))))))
        (ffi:close-fd socket)))))

(deftest a-focus-change-cancels-the-gesture-in-flight
  (with-gesture-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-gesture-client display socket :swipe-id 41)
             (focus display socket 5 5)
             (read-events socket)
             (cf:inject-pointer-gesture compositor :swipe :begin :fingers 3 :time 10)
             (run-server display)
             (let ((serial nil))
               (destructuring-bind (id opcode reader)
                   (first (events-on (read-events socket) 41))
                 (declare (ignore id opcode))
                 (setf serial (wire:read-uint reader)))
               (srv:set-pointer-focus seat nil 0 0)
               (run-server display)
               (let ((end-events (events-on (read-events socket) 41)))
                 (ok (= 1 (length end-events)))
                 (destructuring-bind (id opcode reader) (first end-events)
                   (ok (= 41 id))
                   (ok (= 2 opcode) "the gesture ends when focus leaves")
                   (ok (= serial (wire:read-uint reader)))
                   (wire:read-uint reader)          ; time
                   (ok (= 1 (wire:read-int reader)) "cancelled")))
               (ok (zerop (cf:inject-pointer-gesture compositor :swipe :update
                                                   :dx 1 :dy 1))
                   "no update reaches an ended gesture")))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Destruction and inert objects
;;; ---------------------------------------------------------------------------

(deftest destroying-a-gesture-object-stops-its-events
  (with-gesture-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-gesture-client display socket :swipe-id 41)
             (focus display socket 5 5)
             (read-events socket)
             (send-message socket 41 0 nil)         ; gesture object destroy
             (run-server display)
             (ok (null (server-object display 41)))
             (ok (zerop (cf:inject-pointer-gesture compositor :swipe :begin
                                                 :fingers 3 :time 10))))
        (ffi:close-fd socket)))))

(deftest destroying-the-pointer-makes-the-gesture-object-inert
  (with-gesture-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-gesture-client display socket :swipe-id 41)
             (focus display socket 5 5)
             (read-events socket)
             (send-message socket 35 1 nil)         ; wl_pointer.release
             (run-server display)
             (read-events socket)
             (let ((object (server-object display 41)))
               (ok (null (srv:pointer-gesture-pointer object)))
               (ok (null (srv:pointer-gesture-begin-serial object))))
             (ok (zerop (cf:inject-pointer-gesture compositor :swipe :begin
                                                 :fingers 3 :time 10)))
             (send-message socket 41 0 nil)         ; destroy still works
             (run-server display)
             (ok (null (server-object display 41)))
             (ok (not (null (srv:display-clients display)))
                 "the client stayed connected"))
        (ffi:close-fd socket)))))
