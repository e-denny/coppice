;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; text-input-v3: the manager, the per-seat text-input object, its
;;;; double-buffered state, focus following the keyboard, the commit serial and
;;;; the version-2 additions (actions, panel hints and the two-stage cursor
;;;; rectangle).
;;;;
;;;; The tests drive a raw connection through a headless compositor.  Keyboard
;;;; focus is set through the server's own SET-KEYBOARD-FOCUS seam, which is
;;;; what the framework's compositor calls; the DOM/IME bridge lives in the
;;;; input-method suite.

(in-package #:cl-user)

(defpackage #:wayland.test.text-input
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:cf #:cf)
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
   "Tests for zwp_text_input_manager_v3 and zwp_text_input_v3."))

(in-package #:wayland.test.text-input)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)

(defun make-test-directory ()
  "Create a private runtime directory for a compositor fixture."
  (let ((path (format nil "/tmp/cl-wayland-text-input-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-text-input-compositor
    ((compositor &key (width 256) (height 256)) &body body)
  "Run BODY with COMPOSITOR bound to a headless compositor on a private socket."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width ,width :height ,height
                                :display-name "text-input-test-0"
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

(defun client-at (display index)
  "The INDEX-th client DISPLAY accepted, oldest first."
  (nth index (srv:display-clients display)))

(defun object-in (display client-index id)
  "The server resource for object ID on the CLIENT-INDEX-th connection."
  (object:object-table-ref (srv:client-objects (client-at display client-index)) id))

;;; A fresh connection uses these ids: registry 2, compositor 30, seat 34,
;;; surface 31, text-input manager 5, text-input object 41.
(defun bind-app-client (display socket &key (manager-version 2)
                                             (compositor-id 30) (seat-id 34)
                                             (surface-id 31) (manager-id 5)
                                             (text-input-id 41)
                                             (create-text-input-p t))
  "Bind the text-input fixture on SOCKET and return SOCKET with events drained.

When CREATE-TEXT-INPUT-P is true, get_text_input is sent for the seat and the
new object claims TEXT-INPUT-ID.  The caller runs the server and drains events."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)
  (send-bind socket 2 (srv:global-name (global-named display "wl_compositor"))
             "wl_compositor" 1 compositor-id)
  (send-bind socket 2 (srv:global-name (global-named display "wl_seat"))
             "wl_seat" 4 seat-id)
  (send-bind socket 2
             (srv:global-name (global-named display "zwp_text_input_manager_v3"))
             "zwp_text_input_manager_v3" manager-version manager-id)
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (when create-text-input-p
    (send-message socket manager-id 1
                  (lambda (buffer)
                    (wire:put-new-id buffer text-input-id)
                    (wire:put-object buffer seat-id))))
  (run-server display)
  (read-events socket)
  socket)

(defun send-text-input-request (socket object-id opcode writer)
  "Send a request with OPCODE and WRITER on OBJECT-ID over SOCKET."
  (send-message socket object-id opcode writer))

(defun send-enable (socket object-id)
  "Send zwp_text_input_v3.enable on OBJECT-ID."
  (send-message socket object-id 1 nil))

(defun send-disable (socket object-id)
  "Send zwp_text_input_v3.disable on OBJECT-ID."
  (send-message socket object-id 2 nil))

(defun send-surrounding (socket object-id text cursor anchor)
  "Send set_surrounding_text(TEXT, CURSOR, ANCHOR) on OBJECT-ID."
  (send-message socket object-id 3
                (lambda (buffer)
                  (wire:put-string buffer text)
                  (wire:put-int buffer cursor)
                  (wire:put-int buffer anchor))))

(defun send-change-cause (socket object-id cause)
  "Send set_text_change_cause(CAUSE) on OBJECT-ID."
  (send-message socket object-id 4
                (lambda (buffer) (wire:put-uint buffer cause))))

(defun send-content-type (socket object-id hint purpose)
  "Send set_content_type(HINT, PURPOSE) on OBJECT-ID."
  (send-message socket object-id 5
                (lambda (buffer)
                  (wire:put-uint buffer hint)
                  (wire:put-uint buffer purpose))))

(defun send-cursor-rectangle (socket object-id x y width height)
  "Send set_cursor_rectangle(X, Y, WIDTH, HEIGHT) on OBJECT-ID."
  (send-message socket object-id 6
                (lambda (buffer)
                  (wire:put-int buffer x)
                  (wire:put-int buffer y)
                  (wire:put-int buffer width)
                  (wire:put-int buffer height))))

(defun send-commit (socket object-id)
  "Send zwp_text_input_v3.commit on OBJECT-ID."
  (send-message socket object-id 7 nil))

(defun u32-array (&rest values)
  "VALUES encoded as the little-endian u32 octet vector a wire array carries."
  (let ((octets (make-array (* 4 (length values))
                            :element-type '(unsigned-byte 8))))
    (loop for value in values
          for position from 0 by 4
          do (setf (aref octets position) (ldb (byte 8 0) value)
                   (aref octets (+ position 1)) (ldb (byte 8 8) value)
                   (aref octets (+ position 2)) (ldb (byte 8 16) value)
                   (aref octets (+ position 3)) (ldb (byte 8 24) value)))
    octets))

(defun send-available-actions (socket object-id octets)
  "Send set_available_actions(OCTETS) on OBJECT-ID."
  (send-message socket object-id 8
                (lambda (buffer) (wire:put-array buffer octets))))

(defun send-panel-hint (socket object-id show-p)
  "Send show_input_panel (opcode 9) or hide_input_panel (10) on OBJECT-ID."
  (send-message socket object-id (if show-p 9 10) nil))

(defun focus-keyboard (display client-index surface-id)
  "Give keyboard focus to SURFACE-ID on the CLIENT-INDEX-th connection."
  (let ((surface (object-in display client-index surface-id)))
    (srv:set-keyboard-focus (seat-of-display display) surface))
  (run-server display))

(defun events-on (events object-id)
  "The events in EVENTS whose target is OBJECT-ID."
  (remove-if-not (lambda (event) (= object-id (first event))) events))

(defun event-opcodes (events object-id)
  "The opcodes of the events in EVENTS whose target is OBJECT-ID."
  (mapcar #'second (events-on events object-id)))

(defun done-serial (events object-id)
  "The serial argument of the single done event on OBJECT-ID, or NIL."
  (let ((done (find 5 (events-on events object-id) :key #'second)))
    (when done
      (destructuring-bind (id opcode reader) done
        (declare (ignore id opcode))
        (wire:read-uint reader)))))

;;; ---------------------------------------------------------------------------
;;; The global and the object
;;; ---------------------------------------------------------------------------

(deftest the-text-input-manager-is-advertised
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (global (global-named display "zwp_text_input_manager_v3")))
      (ok global "the text-input manager is a global")
      (ok (= 2 (srv:global-version global))
          "version 2 carries actions, language, hints and the staged cursor rectangle"))))

(deftest get-text-input-makes-a-seat-linked-object
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display socket)
             (let ((object (object-in display 0 41))
                   (seat (seat-of-display display)))
               (ok (typep object 'srv:zwp-text-input-v3))
               (ok (eq seat (srv:text-input-seat object)))
               (ok (member object (srv:seat-text-inputs seat)))
               (ok (null (srv:text-input-surface object))
                   "no keyboard focus yet")
               (ok (not (srv:text-input-current-enabled-p object)))))
        (ffi:close-fd socket)))))

(deftest creating-a-text-input-on-an-already-focused-surface-sends-enter
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display socket :create-text-input-p nil)
             (focus-keyboard display 0 31)
             (send-message socket 5 1
                           (lambda (buffer)
                             (wire:put-new-id buffer 41)
                             (wire:put-object buffer 34)))
             (run-server display)
             (let ((events (events-on (read-events socket) 41)))
               (ok (= 1 (length events)))
               (destructuring-bind (id opcode reader) (first events)
                 (ok (= 41 id))
                 (ok (= 0 opcode) "enter")
                 (ok (= 31 (wire:read-object reader))
                     "enter names the focused surface"))))
        (ffi:close-fd socket)))))

(deftest keyboard-focus-sends-enter-and-leave-and-invalidates-state
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-app-client display socket)
             (focus-keyboard display 0 31)
             (let ((events (read-events socket)))
               (ok (equal '(0) (event-opcodes events 41)) "enter"))
             (send-enable socket 41)
             (send-surrounding socket 41 "hello" 5 5)
             (send-commit socket 41)
             (run-server display)
             (read-events socket)
             (let ((object (object-in display 0 41)))
               (ok (srv:text-input-current-enabled-p object))
               (ok (equal "hello" (srv:text-input-current-surrounding-text object)))
               (ok (= 1 (srv:text-input-commit-count object))))
             (srv:set-keyboard-focus seat nil)
             (run-server display)
             (let ((events (read-events socket))
                   (object (object-in display 0 41)))
               (ok (equal '(1) (event-opcodes events 41)) "leave")
               (ok (null (srv:text-input-surface object)))
               (ok (not (srv:text-input-current-enabled-p object)))
               (ok (null (srv:text-input-current-surrounding-text object)))
               (ok (= 1 (srv:text-input-commit-count object))
                   "the commit count survives focus changes")))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; State, commit and serials
;;; ---------------------------------------------------------------------------

(deftest commit-applies-state-and-done-carries-the-commit-count
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display socket)
             (focus-keyboard display 0 31)
             (read-events socket)
             (send-enable socket 41)
             (send-surrounding socket 41 "hoofd" 4 1)
             (send-change-cause socket 41 1)
             (send-content-type socket 41 2 6)
             (send-cursor-rectangle socket 41 10 20 30 40)
             (send-commit socket 41)
             (run-server display)
             (let* ((events (events-on (read-events socket) 41))
                    (object (object-in display 0 41)))
               (ok (equal '(5) (mapcar #'second events))
                   "a bare commit answers with done")
               (ok (= 1 (done-serial events 41)))
               (ok (srv:text-input-current-enabled-p object))
               (ok (equal "hoofd" (srv:text-input-current-surrounding-text object)))
               (ok (= 4 (srv:text-input-current-surrounding-cursor object)))
               (ok (= 1 (srv:text-input-current-surrounding-anchor object)))
               (ok (= 1 (srv:text-input-current-change-cause object)))
               (ok (= 2 (srv:text-input-current-content-hint object)))
               (ok (= 6 (srv:text-input-current-content-purpose object)))
               (ok (= 0 (srv:text-input-pending-change-cause object))
                   "the change cause resets after its commit")
               (ok (equal '(10 20 30 40)
                          (srv:text-input-committed-cursor-rect object)))
               (ok (equal '(0 0 0 0)
                          (srv:text-input-cursor-rectangle object))
                   "version 2 waits for the surface commit to apply the rectangle"))
             (send-content-type socket 41 0 1)
             (send-commit socket 41)
             (run-server display)
             (let ((events (read-events socket)))
               (ok (= 2 (done-serial events 41))
                   "the serial counts every commit request"))
             (let ((object (object-in display 0 41)))
               (ok (= 0 (srv:text-input-current-content-hint object)))
               (ok (= 1 (srv:text-input-current-content-purpose object)))
               (ok (equal "hoofd" (srv:text-input-current-surrounding-text object))
                   "pending state not resent survives a later commit")))
        (ffi:close-fd socket)))))

(deftest version-2-cursor-rectangle-applies-on-the-surface-commit
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display socket)
             (focus-keyboard display 0 31)
             (read-events socket)
             (send-enable socket 41)
             (send-cursor-rectangle socket 41 5 6 7 8)
             (send-commit socket 41)
             (run-server display)
             (read-events socket)
             (let ((object (object-in display 0 41)))
               (ok (equal '(0 0 0 0) (srv:text-input-cursor-rectangle object))))
             (send-message socket 31 6 nil)     ; wl_surface.commit
             (run-server display)
             (let ((object (object-in display 0 41)))
               (ok (equal '(5 6 7 8) (srv:text-input-cursor-rectangle object))
                   "the focused surface's commit applies the committed rectangle")))
        (ffi:close-fd socket)))))

(deftest version-1-applies-the-cursor-rectangle-at-commit
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display socket :manager-version 1)
             (focus-keyboard display 0 31)
             (read-events socket)
             (send-enable socket 41)
             (send-cursor-rectangle socket 41 1 2 3 4)
             (send-commit socket 41)
             (run-server display)
             (let ((object (object-in display 0 41)))
               (ok (equal '(1 2 3 4) (srv:text-input-cursor-rectangle object))
                   "version 1 has no surface-commit stage")))
        (ffi:close-fd socket)))))

(deftest a-version-1-client-cannot-send-version-2-requests
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display socket :manager-version 1)
             (focus-keyboard display 0 31)
             (read-events socket)
             (send-available-actions socket 41 (u32-array 1))
             (run-server display)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 41 object-id))
               (ok (= 1 code) "invalid_method")
               (ok (search "version" message))))
        (ffi:close-fd socket)))))

(deftest a-disable-commit-clears-state-and-invalidates-the-rectangle
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display socket)
             (focus-keyboard display 0 31)
             (read-events socket)
             (send-enable socket 41)
             (send-surrounding socket 41 "abc" 3 3)
             (send-content-type socket 41 1 1)
             (send-cursor-rectangle socket 41 1 2 3 4)
             (send-commit socket 41)
             (run-server display)
             (read-events socket)
             (send-message socket 31 6 nil)     ; apply the rectangle
             (run-server display)
             (ok (equal '(1 2 3 4)
                        (srv:text-input-cursor-rectangle (object-in display 0 41))))
             (send-disable socket 41)
             (send-commit socket 41)
             (run-server display)
             (let ((events (read-events socket))
                   (object (object-in display 0 41)))
               (ok (= 2 (done-serial events 41)))
               (ok (not (srv:text-input-current-enabled-p object)))
               (ok (null (srv:text-input-current-surrounding-text object)))
               (ok (= 0 (srv:text-input-current-content-hint object)))
               (ok (equal '(0 0 0 0)
                          (srv:text-input-committed-cursor-rect object)))
               (ok (equal '(0 0 0 0)
                          (srv:text-input-cursor-rectangle object)))))
        (ffi:close-fd socket)))))

(deftest state-requests-without-focus-are-ignored
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display))
           (seat (seat-of-display display)))
      (unwind-protect
           (progn
             (bind-app-client display socket)
             (send-enable socket 41)
             (send-surrounding socket 41 "lost" 4 4)
             (send-commit socket 41)
             (run-server display)
             (ok (null (events-on (read-events socket :timeout 0.05) 41))
                 "no done while there is no focused surface")
             (let ((object (object-in display 0 41)))
               (ok (null (srv:text-input-surface object)))
               (ok (= 0 (srv:text-input-commit-count object))))
             (focus-keyboard display 0 31)
             (read-events socket)
             (send-enable socket 41)
             (send-commit socket 41)
             (run-server display)
             (read-events socket)
             (srv:set-keyboard-focus seat nil)
             (run-server display)
             (read-events socket)
             (send-enable socket 41)
             (send-surrounding socket 41 "after" 5 5)
             (send-commit socket 41)
             (run-server display)
             (ok (null (events-on (read-events socket :timeout 0.05) 41))
                 "requests after leave are ignored until the next enter")
             (let ((object (object-in display 0 41)))
               (ok (null (srv:text-input-surface object)))
               (ok (not (srv:text-input-current-enabled-p object)))))
        (ffi:close-fd socket)))))

(deftest only-one-text-input-per-seat-can-enable
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display socket)
             (send-message socket 5 1
                           (lambda (buffer)
                             (wire:put-new-id buffer 42)
                             (wire:put-object buffer 34)))
             (run-server display)
             (focus-keyboard display 0 31)
             (read-events socket)
             (send-enable socket 41)
             (send-commit socket 41)
             (run-server display)
             (read-events socket)
             (ok (srv:text-input-current-enabled-p (object-in display 0 41)))
             (send-enable socket 42)
             (send-commit socket 42)
             (run-server display)
             (let ((events (read-events socket)))
               (ok (= 1 (done-serial events 42))))
             (let ((first (object-in display 0 41))
                   (second (object-in display 0 42)))
               (ok (srv:text-input-current-enabled-p first))
               (ok (not (srv:text-input-current-enabled-p second))
                   "the second enable request is ignored on the same seat")
               (ok (not (srv:text-input-pending-enabled-p second))
                   "the ignored enable does not stay pending")))
        (ffi:close-fd socket)))))

(deftest text-input-objects-of-both-clients-follow-their-own-focus
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket-a (raw-connect display))
           (socket-b (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display socket-a)
             (read-events socket-a)
             (bind-app-client display socket-b :compositor-id 50 :seat-id 54
                              :surface-id 51 :manager-id 6 :text-input-id 43)
             (read-events socket-b)
             (focus-keyboard display 0 31)
             (ok (equal '(0) (event-opcodes (read-events socket-a) 41)))
             (ok (null (events-on (read-events socket-b :timeout 0.05) 43))
                 "the other client's text input does not hear enter")
             (srv:set-keyboard-focus (seat-of-display display)
                                     (object-in display 1 51))
             (run-server display)
             (ok (equal '(1) (event-opcodes (read-events socket-a) 41)))
             (ok (equal '(0) (event-opcodes (read-events socket-b) 43))))
        (ffi:close-fd socket-a)
        (ffi:close-fd socket-b)))))

;;; ---------------------------------------------------------------------------
;;; Version 2: available actions and the event seam
;;; ---------------------------------------------------------------------------

(deftest available-actions-are-validated-at-the-request
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display socket)
             (focus-keyboard display 0 31)
             (read-events socket)
             (send-available-actions socket 41 (u32-array 0))
             (run-server display)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 41 object-id))
               (ok (= 0 code) "invalid_action is the object's first error")
               (ok (search "none" message))))
        (ffi:close-fd socket)))))

(deftest available-actions-are-double-buffered-and-applied-at-commit
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display socket)
             (focus-keyboard display 0 31)
             (read-events socket)
             (send-enable socket 41)
             (send-available-actions socket 41 (u32-array 1))
             (run-server display)
             (let ((object (object-in display 0 41)))
               (ok (null (srv:text-input-current-available-actions object))))
             (send-commit socket 41)
             (run-server display)
             (read-events socket)
             (let ((object (object-in display 0 41)))
               (ok (equal '(1) (srv:text-input-current-available-actions object)))))
        (ffi:close-fd socket)))))

(deftest version-2-events-carry-their-fields
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display socket)
             (focus-keyboard display 0 31)
             (read-events socket)
             (send-enable socket 41)
             (send-commit socket 41)
             (run-server display)
             (read-events socket)
             (let ((object (object-in display 0 41)))
               (srv:send-text-input-preedit-string object "ni" 1 2)
               (srv:send-text-input-commit-string object "n")
               (srv:send-text-input-delete-surrounding-text object 1 2)
               (srv:send-text-input-action object 1 7)
               (srv:send-text-input-language object "ja")
               (srv:send-text-input-preedit-hint object 0 2 3)
               (srv:send-text-input-done object)
               (run-server display)
               (let ((events (events-on (read-events socket) 41)))
                 (ok (equal '(2 3 4 6 7 8 5)
                            (mapcar #'second events))
                     "the events arrive in the order they were queued")
                 (destructuring-bind (id opcode reader) (first events)
                   (declare (ignore id opcode))
                   (ok (equal "ni" (wire:read-string reader)))
                   (ok (= 1 (wire:read-int reader)))
                   (ok (= 2 (wire:read-int reader))))
                 (destructuring-bind (id opcode reader) (second events)
                   (declare (ignore id opcode))
                   (ok (equal "n" (wire:read-string reader))))
                 (destructuring-bind (id opcode reader) (third events)
                   (declare (ignore id opcode))
                   (ok (= 1 (wire:read-uint reader)))
                   (ok (= 2 (wire:read-uint reader))))
                 (destructuring-bind (id opcode reader) (fourth events)
                   (declare (ignore id opcode))
                   (ok (= 1 (wire:read-uint reader)) "submit")
                   (ok (= 7 (wire:read-uint reader)) "action serial"))
                 (destructuring-bind (id opcode reader) (fifth events)
                   (declare (ignore id opcode))
                   (ok (equal "ja" (wire:read-string reader))))
                 (destructuring-bind (id opcode reader) (sixth events)
                   (declare (ignore id opcode))
                   (ok (= 0 (wire:read-uint reader)))
                   (ok (= 2 (wire:read-uint reader)))
                   (ok (= 3 (wire:read-uint reader))))
                 (destructuring-bind (id opcode reader) (seventh events)
                   (declare (ignore id opcode))
                   (ok (= 1 (wire:read-uint reader))
                       "done carries the last commit count")))))
        (ffi:close-fd socket)))))

(deftest panel-hints-change-state-only-on-a-change
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display socket)
             (focus-keyboard display 0 31)
             (read-events socket)
             (let ((object (object-in display 0 41)))
               (ok (not (srv:text-input-panel-shown-p object)))
               (send-panel-hint socket 41 t)
               (send-panel-hint socket 41 t)
               (run-server display)
               (ok (srv:text-input-panel-shown-p object))
               (send-panel-hint socket 41 nil)
               (run-server display)
               (ok (not (srv:text-input-panel-shown-p object)))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Lifetimes
;;; ---------------------------------------------------------------------------

(deftest destroying-the-manager-leaves-the-text-input-working
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display socket)
             (focus-keyboard display 0 31)
             (read-events socket)
             (send-message socket 5 0 nil)      ; manager.destroy
             (run-server display)
             (ok (null (object-in display 0 5)))
             (let ((object (object-in display 0 41)))
               (ok (null (srv:text-input-manager object)))
               (send-enable socket 41)
               (send-commit socket 41)
               (run-server display)
               (ok (= 1 (done-serial (read-events socket) 41))
                   "the object still commits after its manager is gone")))
        (ffi:close-fd socket)))))

(deftest destroying-a-text-input-removes-it-from-the-seat
  (with-text-input-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display socket)
             (focus-keyboard display 0 31)
             (read-events socket)
             (send-message socket 41 0 nil)     ; zwp_text_input_v3.destroy
             (run-server display)
             (ok (null (object-in display 0 41)))
             (ok (null (srv:seat-text-inputs (seat-of-display display))))
             (ok (null (srv:surface-text-inputs (object-in display 0 31)))))
        (ffi:close-fd socket)))))
