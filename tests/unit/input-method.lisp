;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; input-method-v1 and the framework bridge: a text input enables, an input
;;;; method client binds the input-method global, a context is activated with
;;;; surrounding text, content type and serial, and the input method's preedit,
;;;; commit and delete requests reach the application as text-input events.
;;;;
;;;; Each test opens two raw connections through a headless compositor: the
;;;; application first (client index 0) and the input method second (index 1).
;;;; The bridge is the framework's, so every event here crosses the real
;;;; protocol state machines on both sides.

(in-package #:cl-user)

(defpackage #:wayland.test.input-method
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
   "Tests for zwp_input_method_v1, zwp_input_method_context_v1, the input panel
and the framework's text-input/input-method bridge."))

(in-package #:wayland.test.input-method)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)

(defun make-test-directory ()
  "Create a private runtime directory for a compositor fixture."
  (let ((path (format nil "/tmp/cl-wayland-input-method-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-input-method-compositor
    ((compositor &key (width 256) (height 256)) &body body)
  "Run BODY with COMPOSITOR bound to a headless compositor on a private socket."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width ,width :height ,height
                                :display-name "input-method-test-0"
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

(defun send-request (socket object-id opcode writer)
  "Send a request with OPCODE and WRITER on OBJECT-ID over SOCKET."
  (send-message socket object-id opcode writer))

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

;; App ids: registry 2, compositor 30, seat 34, surface 31, text-input manager
;; 5, text-input 41.
(defun bind-app-client (display socket)
  "Bind the application side of the fixture on SOCKET; client index 0.

Returns SOCKET with the global and initial events drained."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)
  (send-bind socket 2 (srv:global-name (global-named display "wl_compositor"))
             "wl_compositor" 1 30)
  (send-bind socket 2 (srv:global-name (global-named display "wl_seat"))
             "wl_seat" 4 34)
  (send-bind socket 2
             (srv:global-name (global-named display "zwp_text_input_manager_v3"))
             "zwp_text_input_manager_v3" 2 5)
  (send-request socket 30 0 (lambda (buffer) (wire:put-new-id buffer 31)))
  (send-request socket 5 1
                (lambda (buffer)
                  (wire:put-new-id buffer 41)
                  (wire:put-object buffer 34)))
  (run-server display)
  (read-events socket)
  socket)

;; IM ids: registry 2, input-method 50.
(defun bind-input-method-client (display socket)
  "Bind zwp_input_method_v1 on SOCKET; client index 1.

Returns SOCKET with the global announcement drained."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)
  (send-bind socket 2 (srv:global-name (global-named display "zwp_input_method_v1"))
             "zwp_input_method_v1" 1 50)
  (run-server display)
  socket)

(defun focus-keyboard (display client-index surface-id)
  "Give keyboard focus to SURFACE-ID on the CLIENT-INDEX-th connection."
  (srv:set-keyboard-focus (seat-of-display display)
                          (object-in display client-index surface-id))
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

(defun send-enable (socket)
  "Send text-input enable and commit on object 41 over SOCKET."
  (send-request socket 41 1 nil)
  (send-request socket 41 7 nil))

(defun send-disable (socket)
  "Send text-input disable and commit on object 41 over SOCKET."
  (send-request socket 41 2 nil)
  (send-request socket 41 7 nil))

(defun send-surrounding (socket text cursor anchor)
  "Send set_surrounding_text on text-input object 41."
  (send-request socket 41 3
                (lambda (buffer)
                  (wire:put-string buffer text)
                  (wire:put-int buffer cursor)
                  (wire:put-int buffer anchor))))

(defun send-content-type (socket hint purpose)
  "Send set_content_type on text-input object 41."
  (send-request socket 41 5
                (lambda (buffer)
                  (wire:put-uint buffer hint)
                  (wire:put-uint buffer purpose))))

(defun send-change-cause (socket cause)
  "Send set_text_change_cause on text-input object 41."
  (send-request socket 41 4
                (lambda (buffer) (wire:put-uint buffer cause))))

(defun send-commit (socket)
  "Send text-input commit on object 41."
  (send-request socket 41 7 nil))

(defun activate-context-id (events &key (im-id 50))
  "The new context id from the single activate event on IM-ID, or NIL."
  (let ((activate (find 0 (events-on events im-id) :key #'second)))
    (when activate
      (destructuring-bind (id opcode reader) activate
        (declare (ignore id opcode))
        (wire:read-uint reader)))))

(defun enable-with-context (display app-socket im-socket
                            &key (text "abc") (cursor 3) (anchor 3)
                                 (hint 2) (purpose 6))
  "Enable the text input, commit its state and return the activated context id.

Drains the app's done and the IM's activate and initial context events.  Returns
the context id from the activate event."
  (send-request app-socket 41 1 nil)
  (send-surrounding app-socket text cursor anchor)
  (send-content-type app-socket hint purpose)
  (send-commit app-socket)
  (run-server display)
  (ok (= 1 (done-serial (read-events app-socket) 41)))
  (let* ((events (read-events im-socket))
         (context (activate-context-id events)))
    (ok context "an input method context was activated")
    context))

;;; ---------------------------------------------------------------------------
;;; The globals and the input-method object
;;; ---------------------------------------------------------------------------

(deftest the-input-method-globals-are-advertised
  (with-input-method-compositor (compositor)
    (let ((display (cf:compositor-display compositor)))
      (let ((text-input (global-named display "zwp_text_input_manager_v3"))
            (input-method (global-named display "zwp_input_method_v1"))
            (input-panel (global-named display "zwp_input_panel_v1")))
        (ok text-input "the text-input manager is a global")
        (ok (= 2 (srv:global-version text-input)))
        (ok input-method "the input-method interface is a global")
        (ok (= 1 (srv:global-version input-method)))
        (ok input-panel "the on-screen keyboard panel is a global")
        (ok (= 1 (srv:global-version input-panel)))))))

(deftest binding-the-input-method-global-creates-the-object
  (with-input-method-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-input-method-client display socket)
             (let ((im (object-in display 0 50)))
               (ok (typep im 'srv:zwp-input-method-v1))
               (ok (member im (srv:input-methods-on-display display))
                   "the display keeps track of bound input methods")))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Activation: enable commits activate a context and send its state
;;; ---------------------------------------------------------------------------

(deftest enabling-a-text-input-activates-a-context-with-state
  (with-input-method-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (app-socket (raw-connect display))
           (im-socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display app-socket)
             (bind-input-method-client display im-socket)
             (focus-keyboard display 0 31)
             (read-events app-socket)
             (send-request app-socket 41 1 nil)
             (send-surrounding app-socket "abc" 3 3)
             (send-content-type app-socket 2 6)
             (send-commit app-socket)
             (run-server display)
             (ok (= 1 (done-serial (read-events app-socket) 41)))
             (let* ((events (read-events im-socket))
                    (context-id (activate-context-id events))
                    (context-events (events-on events context-id)))
               (ok context-id "activate names a server-allocated context")
               (ok (equal '(0 2 4)
                          (mapcar #'second context-events))
                   "surrounding_text, content_type, commit_state")
               (destructuring-bind (id opcode reader) (first context-events)
                 (declare (ignore id opcode))
                 (ok (equal "abc" (wire:read-string reader)))
                 (ok (= 3 (wire:read-uint reader)))
                 (ok (= 3 (wire:read-uint reader))))
               (destructuring-bind (id opcode reader) (second context-events)
                 (declare (ignore id opcode))
                 (ok (= 2 (wire:read-uint reader)))
                 (ok (= 6 (wire:read-uint reader))))
               (destructuring-bind (id opcode reader) (third context-events)
                 (declare (ignore id opcode))
                 (ok (= 1 (wire:read-uint reader))
                     "commit_state carries the text-input commit count"))
               (let ((context (object-in display 1 context-id)))
                 (ok (typep context 'srv:zwp-input-method-context-v1))
                 (ok (eq (object-in display 0 41)
                         (srv:input-method-context-text-input context)))
                 (ok (eq (object-in display 1 50)
                         (srv:input-method-context-im context)))
                 (ok (srv:input-method-context-active-p context))
                 (ok (= 1 (length (cf:compositor-input-method-contexts compositor)))))))
        (ffi:close-fd app-socket)
        (ffi:close-fd im-socket)))))

(deftest enabling-with-no-input-method-bound-still-answers-done
  (with-input-method-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (app-socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display app-socket)
             (focus-keyboard display 0 31)
             (read-events app-socket)
             (send-enable app-socket)
             (run-server display)
             (ok (= 1 (done-serial (read-events app-socket) 41)))
             (ok (null (cf:compositor-input-method-contexts compositor))
                 "no input method client means no context")
             (ok (srv:text-input-current-enabled-p (object-in display 0 41))))
        (ffi:close-fd app-socket)))))

;;; ---------------------------------------------------------------------------
;;; Requests on the context translate into text-input events
;;; ---------------------------------------------------------------------------

(deftest preedit-string-and-cursor-reach-the-application
  (with-input-method-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (app-socket (raw-connect display))
           (im-socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display app-socket)
             (bind-input-method-client display im-socket)
             (focus-keyboard display 0 31)
             (read-events app-socket)
             (let ((context (enable-with-context display app-socket im-socket)))
               (send-request im-socket context 3
                             (lambda (buffer)
                               (wire:put-uint buffer 0)
                               (wire:put-uint buffer 6)
                               (wire:put-uint buffer 1)))
               (send-request im-socket context 4
                             (lambda (buffer) (wire:put-int buffer 2)))
               (send-request im-socket context 2
                             (lambda (buffer)
                               (wire:put-uint buffer 1)
                               (wire:put-string buffer "にほ")
                               (wire:put-string buffer "日本")))
               (run-server display)
               (let ((events (events-on (read-events app-socket) 41)))
                 (ok (equal '(2 5) (mapcar #'second events))
                     "preedit_string then done")
                 (destructuring-bind (id opcode reader) (first events)
                   (declare (ignore id opcode))
                   (ok (equal "にほ" (wire:read-string reader)))
                   (ok (= 2 (wire:read-int reader))
                       "preedit_cursor became cursor_begin")
                   (ok (= 2 (wire:read-int reader))
                       "preedit_cursor became cursor_end"))
                 (destructuring-bind (id opcode reader) (second events)
                   (declare (ignore id opcode))
                   (ok (= 1 (wire:read-uint reader))))
                 (let ((context-object (object-in display 1 context)))
                   (ok (null (srv:input-method-context-preedit-stylings context-object))
                       "styling is consumed by the preedit_string")
                   (ok (null (srv:input-method-context-preedit-cursor context-object))
                       "preedit cursor is consumed by the preedit_string")))))
        (ffi:close-fd app-socket)
        (ffi:close-fd im-socket)))))

(deftest commit-string-and-delete-reach-the-application
  (with-input-method-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (app-socket (raw-connect display))
           (im-socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display app-socket)
             (bind-input-method-client display im-socket)
             (focus-keyboard display 0 31)
             (read-events app-socket)
             (let ((context (enable-with-context display app-socket im-socket)))
               (send-request im-socket context 5
                             (lambda (buffer)
                               (wire:put-int buffer -3)
                               (wire:put-uint buffer 3)))
               (send-request im-socket context 1
                             (lambda (buffer)
                               (wire:put-uint buffer 1)
                               (wire:put-string buffer "日本")))
               (run-server display)
               (let ((events (events-on (read-events app-socket) 41)))
                 (ok (equal '(4 3 5) (mapcar #'second events))
                     "delete_surrounding_text, commit_string, done")
                 (destructuring-bind (id opcode reader) (first events)
                   (declare (ignore id opcode))
                   (ok (= 3 (wire:read-uint reader))
                       "three bytes before the cursor")
                   (ok (= 0 (wire:read-uint reader))))
                 (destructuring-bind (id opcode reader) (second events)
                   (declare (ignore id opcode))
                   (ok (equal "日本" (wire:read-string reader))))
                 (destructuring-bind (id opcode reader) (third events)
                   (declare (ignore id opcode))
                   (ok (= 1 (wire:read-uint reader))))
                 (ok (null (srv:input-method-context-pending-delete
                            (object-in display 1 context)))
                     "the deletion is consumed by the commit_string"))))
        (ffi:close-fd app-socket)
        (ffi:close-fd im-socket)))))

(deftest delete-surrounding-text-splits-around-the-cursor
  (with-input-method-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (app-socket (raw-connect display))
           (im-socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display app-socket)
             (bind-input-method-client display im-socket)
             (focus-keyboard display 0 31)
             (read-events app-socket)
             (let ((context (enable-with-context display app-socket im-socket)))
               ;; Straddling the cursor: index -1, length 4 -> before 1, after 3.
               (send-request im-socket context 5
                             (lambda (buffer)
                               (wire:put-int buffer -1)
                               (wire:put-uint buffer 4)))
               (send-request im-socket context 1
                             (lambda (buffer)
                               (wire:put-uint buffer 1)
                               (wire:put-string buffer "a")))
               (run-server display)
               (let ((events (events-on (read-events app-socket) 41)))
                 (destructuring-bind (id opcode reader) (first events)
                   (declare (ignore id opcode))
                   (ok (= 1 (wire:read-uint reader)))
                   (ok (= 3 (wire:read-uint reader)))))
               ;; Entirely after the cursor: index 2, length 2 -> before 0, after 2.
               (send-request im-socket context 5
                             (lambda (buffer)
                               (wire:put-int buffer 2)
                               (wire:put-uint buffer 2)))
               (send-request im-socket context 1
                             (lambda (buffer)
                               (wire:put-uint buffer 1)
                               (wire:put-string buffer "b")))
               (run-server display)
               (let ((events (events-on (read-events app-socket) 41)))
                 (destructuring-bind (id opcode reader) (first events)
                   (declare (ignore id opcode))
                   (ok (= 0 (wire:read-uint reader)))
                   (ok (= 2 (wire:read-uint reader)))))))
        (ffi:close-fd app-socket)
        (ffi:close-fd im-socket)))))

(deftest state-changes-send-reset-only-for-an-other-cause
  (with-input-method-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (app-socket (raw-connect display))
           (im-socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display app-socket)
             (bind-input-method-client display im-socket)
             (focus-keyboard display 0 31)
             (read-events app-socket)
             (let ((context (enable-with-context display app-socket im-socket)))
               (send-surrounding app-socket "abcd" 4 4)
               (send-change-cause app-socket 1)
               (send-commit app-socket)
               (run-server display)
               (read-events app-socket)
               (let ((events (events-on (read-events im-socket) context)))
                 (ok (member 1 (mapcar #'second events))
                     "cause other sends reset")
                 (ok (find 4 events :key #'second)
                     "and the new state with a fresh serial")
                 (destructuring-bind (id opcode reader)
                     (find 4 events :key #'second)
                   (declare (ignore id opcode))
                   (ok (= 2 (wire:read-uint reader)))))
               (send-surrounding app-socket "abcde" 5 5)
               (send-change-cause app-socket 0)
               (send-commit app-socket)
               (run-server display)
               (read-events app-socket)
               (let ((events (events-on (read-events im-socket) context)))
                 (ok (not (member 1 (mapcar #'second events)))
                     "cause input_method does not send reset")
                 (destructuring-bind (id opcode reader)
                     (find 4 events :key #'second)
                   (declare (ignore id opcode))
                   (ok (= 3 (wire:read-uint reader)))))))
        (ffi:close-fd app-socket)
        (ffi:close-fd im-socket)))))

(deftest a-stale-serial-is-ignored
  (with-input-method-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (app-socket (raw-connect display))
           (im-socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display app-socket)
             (bind-input-method-client display im-socket)
             (focus-keyboard display 0 31)
             (read-events app-socket)
             (let ((context (enable-with-context display app-socket im-socket)))
               ;; Second commit raises the serial to 2.
               (send-content-type app-socket 0 1)
               (send-commit app-socket)
               (run-server display)
               (read-events app-socket)
               (read-events im-socket)
               ;; Serial 1 is now stale.
               (send-request im-socket context 1
                             (lambda (buffer)
                               (wire:put-uint buffer 1)
                               (wire:put-string buffer "stale")))
               (run-server display)
               (ok (null (events-on (read-events app-socket :timeout 0.05) 41))
                   "an outdated serial reaches no text-input event")
               (send-request im-socket context 1
                             (lambda (buffer)
                               (wire:put-uint buffer 2)
                               (wire:put-string buffer "fresh")))
               (run-server display)
               (let ((events (events-on (read-events app-socket) 41)))
                 (ok (equal '(3 5) (mapcar #'second events))))))
        (ffi:close-fd app-socket)
        (ffi:close-fd im-socket)))))

;;; ---------------------------------------------------------------------------
;;; Deactivation and lifetimes
;;; ---------------------------------------------------------------------------

(deftest a-disable-commit-deactivates-the-context
  (with-input-method-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (app-socket (raw-connect display))
           (im-socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display app-socket)
             (bind-input-method-client display im-socket)
             (focus-keyboard display 0 31)
             (read-events app-socket)
             (let ((context (enable-with-context display app-socket im-socket)))
               (send-disable app-socket)
               (run-server display)
               (ok (= 2 (done-serial (read-events app-socket) 41)))
               (let ((events (events-on (read-events im-socket) 50)))
                 (ok (equal '(1) (mapcar #'second events)) "deactivate")
                 (destructuring-bind (id opcode reader) (first events)
                   (declare (ignore id opcode))
                   (ok (= context (wire:read-object reader)))))
               (let ((context-object (object-in display 1 context)))
                 (ok (not (srv:input-method-context-active-p context-object))))
               (ok (null (cf:compositor-input-method-contexts compositor)))
               (send-request im-socket context 1
                             (lambda (buffer)
                               (wire:put-uint buffer 1)
                               (wire:put-string buffer "late")))
               (run-server display)
               (ok (null (events-on (read-events app-socket :timeout 0.05) 41))
                   "requests on a deactivated context are ignored")))
        (ffi:close-fd app-socket)
        (ffi:close-fd im-socket)))))

(deftest leaving-the-surface-deactivates-the-context
  (with-input-method-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (app-socket (raw-connect display))
           (im-socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display app-socket)
             (bind-input-method-client display im-socket)
             (focus-keyboard display 0 31)
             (read-events app-socket)
             (enable-with-context display app-socket im-socket)
             (srv:set-keyboard-focus (seat-of-display display) nil)
             (run-server display)
             (ok (equal '(1) (event-opcodes (read-events app-socket) 41))
                 "the text input hears leave")
             (let ((events (events-on (read-events im-socket) 50)))
               (ok (equal '(1) (mapcar #'second events))
                   "the input method hears deactivate"))
             (ok (null (cf:compositor-input-method-contexts compositor))))
        (ffi:close-fd app-socket)
        (ffi:close-fd im-socket)))))

(deftest destroying-the-text-input-deactivates-the-context
  (with-input-method-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (app-socket (raw-connect display))
           (im-socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display app-socket)
             (bind-input-method-client display im-socket)
             (focus-keyboard display 0 31)
             (read-events app-socket)
             (enable-with-context display app-socket im-socket)
             (send-request app-socket 41 0 nil)  ; zwp_text_input_v3.destroy
             (run-server display)
             (let ((events (events-on (read-events im-socket) 50)))
               (ok (equal '(1) (mapcar #'second events))
                   "destroying the text input ends the input method context"))
             (ok (null (cf:compositor-input-method-contexts compositor))))
        (ffi:close-fd app-socket)
        (ffi:close-fd im-socket)))))

(deftest destroying-a-context-forgets-the-association
  (with-input-method-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (app-socket (raw-connect display))
           (im-socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display app-socket)
             (bind-input-method-client display im-socket)
             (focus-keyboard display 0 31)
             (read-events app-socket)
             (let ((context (enable-with-context display app-socket im-socket)))
               (send-request im-socket context 0 nil) ; context.destroy
               (run-server display)
               (ok (null (object-in display 1 context)))
               (ok (null (cf:compositor-input-method-contexts compositor)))
               ;; The text input is still enabled; its next commit activates a
               ;; fresh context because the old one is gone.
               (send-content-type app-socket 0 1)
               (send-commit app-socket)
               (run-server display)
               (read-events app-socket)
               (let* ((events (read-events im-socket))
                      (new-context (activate-context-id events)))
                 (ok new-context "a new context replaces the destroyed one")
                 (ok (= 1 (length (cf:compositor-input-method-contexts compositor)))))))
        (ffi:close-fd app-socket)
        (ffi:close-fd im-socket)))))

;;; ---------------------------------------------------------------------------
;;; The rest of the context's requests
;;; ---------------------------------------------------------------------------

(deftest context-requests-are-recorded-and-grab-keyboard-creates-an-object
  (with-input-method-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (app-socket (raw-connect display))
           (im-socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-app-client display app-socket)
             (bind-input-method-client display im-socket)
             (focus-keyboard display 0 31)
             (read-events app-socket)
             (let ((context (enable-with-context display app-socket im-socket)))
               (send-request im-socket context 3     ; preedit_styling
                             (lambda (buffer)
                               (wire:put-uint buffer 0)
                               (wire:put-uint buffer 3)
                               (wire:put-uint buffer 1)))
               (send-request im-socket context 4     ; preedit_cursor
                             (lambda (buffer) (wire:put-int buffer 1)))
               (send-request im-socket context 5     ; delete_surrounding_text
                             (lambda (buffer)
                               (wire:put-int buffer -2)
                               (wire:put-uint buffer 2)))
               (send-request im-socket context 6     ; cursor_position
                             (lambda (buffer)
                               (wire:put-int buffer 1)
                               (wire:put-int buffer 2)))
               (send-request im-socket context 7     ; modifiers_map
                             (lambda (buffer)
                               (wire:put-array buffer (u32-array 0 1 2 3))))
               (send-request im-socket context 8     ; keysym
                             (lambda (buffer)
                               (wire:put-uint buffer 1)
                               (wire:put-uint buffer 100)
                               (wire:put-uint buffer #x61)
                               (wire:put-uint buffer 1)
                               (wire:put-uint buffer 4)))
               (send-request im-socket context 10    ; key
                             (lambda (buffer)
                               (wire:put-uint buffer 1)
                               (wire:put-uint buffer 100)
                               (wire:put-uint buffer 30)
                               (wire:put-uint buffer 1)))
               (send-request im-socket context 11    ; modifiers
                             (lambda (buffer)
                               (wire:put-uint buffer 1)
                               (wire:put-uint buffer 1)
                               (wire:put-uint buffer 0)
                               (wire:put-uint buffer 0)
                               (wire:put-uint buffer 0)))
               (send-request im-socket context 12    ; language
                             (lambda (buffer)
                               (wire:put-uint buffer 1)
                               (wire:put-string buffer "ja")))
               (send-request im-socket context 13    ; text_direction
                             (lambda (buffer)
                               (wire:put-uint buffer 1)
                               (wire:put-uint buffer 1)))
               (send-request im-socket context 9     ; grab_keyboard
                             (lambda (buffer) (wire:put-new-id buffer 60)))
               (run-server display)
               (let ((context-object (object-in display 1 context)))
                 (ok (equal '((0 3 1))
                            (srv:input-method-context-preedit-stylings context-object)))
                 (ok (= 1 (srv:input-method-context-preedit-cursor context-object)))
                 (ok (equal '(-2 2)
                            (srv:input-method-context-pending-delete context-object)))
                 (ok (equal '(1 2)
                            (srv:input-method-context-pending-cursor context-object)))
                 (let ((keyboard (object-in display 1 60)))
                   (ok (typep keyboard 'srv:keyboard))
                   (ok (eq keyboard
                           (srv:input-method-context-keyboard context-object))))
                 (ok (= 2 (length (srv:display-clients display)))
                     "the input method stayed connected"))))
        (ffi:close-fd app-socket)
        (ffi:close-fd im-socket)))))

;;; ---------------------------------------------------------------------------
;;; The input panel
;;; ---------------------------------------------------------------------------

(deftest input-panel-surfaces-carry-a-role-and-placement
  (with-input-method-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (send-get-registry socket 2)
             (run-server display)
             (read-events socket)
             (send-bind socket 2
                        (srv:global-name (global-named display "wl_compositor"))
                        "wl_compositor" 1 30)
             (send-bind socket 2
                        (srv:global-name (global-named display "wl_output"))
                        "wl_output" 1 60)
             (send-bind socket 2
                        (srv:global-name (global-named display "zwp_input_panel_v1"))
                        "zwp_input_panel_v1" 1 5)
             (send-request socket 30 0 (lambda (buffer) (wire:put-new-id buffer 31)))
             (send-request socket 5 0
                           (lambda (buffer)
                             (wire:put-new-id buffer 41)
                             (wire:put-object buffer 31)))
             (run-server display)
             (read-events socket)
             (let* ((panel-surface (object-in display 0 41))
                    (surface (object-in display 0 31)))
               (ok (typep panel-surface 'srv:zwp-input-panel-surface-v1))
               (ok (eq panel-surface (srv:surface-shell-surface surface))
                   "the panel object is the surface's role")
               (ok (eq :input-panel (srv:xdg-surface-role-name panel-surface)))
               (send-request socket 41 0
                             (lambda (buffer)
                               (wire:put-object buffer 60)
                               (wire:put-uint buffer 0)))
               (run-server display)
               (ok (eq :toplevel (srv:input-panel-surface-role panel-surface)))
               (ok (eq (object-in display 0 60)
                       (srv:input-panel-surface-output panel-surface)))
               (ok (= 0 (srv:input-panel-surface-position panel-surface)))
               (send-request socket 41 1 nil)     ; set_overlay_panel
               (run-server display)
               (ok (eq :overlay (srv:input-panel-surface-role panel-surface)))
               (ok (null (srv:input-panel-surface-output panel-surface)))
               (send-request socket 31 0 nil)     ; wl_surface.destroy
               (run-server display)
               (ok (null (srv:input-panel-surface-surface panel-surface)))
               (ok (null (srv:input-panel-surface-role panel-surface)))))
        (ffi:close-fd socket)))))
