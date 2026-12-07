;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; presentation-time: the clock announcement, feedback arming, the presented
;;;; timestamp, discard on supersession, unmap and destroy, and the compositor's
;;;; sync_output.
;;;;
;;;; The wire tests are raw connections in the style of tests/unit/idle-inhibit.lisp:
;;;; a presentation is triggered by calling the server's own SURFACE-PRESENTED, which
;;;; is the contract a compositor fulfils from its frame path.  The final test uses a
;;;; headless compositor, so the feedback is answered by a real render and names the
;;;; output the client bound.

(in-package #:cl-user)

(defpackage #:wayland.test.presentation-time
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:cf #:cf)
                    (#:wire #:wayland.wire)
                    (#:ffi #:wayland.ffi)
                    (#:rt #:wayland.reactor))
  (:import-from #:wayland.test.server
                #:with-display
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
   "Tests for presentation-time: the clock announcement, feedback lifetime, the
presented timestamp and the compositor's sync_output."))

(in-package #:wayland.test.presentation-time)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------
;;
;; Every wire test opens the same way: a display carrying the globals it needs, a
;; registry read, then the binds.  These helpers fix the client-side object ids --
;; shm 33, compositor 30, presentation 5, surface 31 and feedback 40 or 41 -- so an
;; assertion can reach the matching server object by number and compare the state
;; machine directly.

;; Distinguishes two fixtures that start within the same second, whose directory
;; names would otherwise collide.
(defvar *directory-counter* 0)

(defun make-test-directory ()
  "Create and return a private runtime directory for a compositor fixture.

The name carries the universal time and a counter, so two fixtures started in the
same second do not share a directory.  The directory is chmodded to 0700, so the
compositor's socket is not reachable by other users.  The caller deletes it."
  (let ((path (format nil "/tmp/cl-wayland-presentation-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-presentation-display ((display) &body body)
  "Run BODY on a display offering wl_shm (1), wl_compositor (2) and wp_presentation
(3).

The numbers are the globals' advertised names, which is how the tests below bind
them.  DISPLAY is bound to the display."
  `(with-display (,display)
     (srv:add-global ,display
                     :interface "wl_shm"
                     :version 1
                     :resource-class 'srv:shm
                     :bind #'srv:send-shm-formats)
     (srv:add-global ,display
                     :interface "wl_compositor"
                     :version 1
                     :resource-class 'srv:compositor)
     (srv:add-presentation-global ,display)
     (locally ,@body)))

(defmacro with-presentation-compositor ((compositor) &body body)
  "Run BODY with COMPOSITOR bound to an 800 by 600 headless compositor on a private
socket.

The display is named presentation-test-0 and the server logs at :warn, so a passing
test prints nothing.  The display is closed and the runtime directory deleted when
BODY exits."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width 800 :height 600
                                :display-name "presentation-test-0"
                                :runtime-dir ,directory)))
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun bind-presentation (display socket &key (shm-id 33) (compositor-id 30)
                                           (presentation-id 5) (surface-id 31))
  "Run get_registry and bind the fixture's globals, then create one surface.

SHM-ID, COMPOSITOR-ID, PRESENTATION-ID and SURFACE-ID are the client-side ids claimed
for the four objects.  The registry's three global announcements are read and
discarded.  Returns the events the binds sent: the two wl_shm formats and the
presentation clock announcement, in that order."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)                          ; the three global announcements
  (send-bind socket 2 1 "wl_shm" 1 shm-id)
  (send-bind socket 2 2 "wl_compositor" 1 compositor-id)
  (send-bind socket 2 3 "wp_presentation" 1 presentation-id)
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (run-server display)
  (read-events socket))

(defun request-feedback (display socket &key (presentation-id 5) (surface-id 31)
                                          (feedback-id 40))
  "Send wp_presentation.feedback (opcode 1) for SURFACE-ID and run the server.

PRESENTATION-ID is the presentation object's client-side id, SURFACE-ID the surface
the feedback times, and FEEDBACK-ID the id claimed for the new feedback.  Returns
NIL."
  (send-message socket presentation-id 1
                (lambda (buffer)
                  (wire:put-object buffer surface-id)
                  (wire:put-new-id buffer feedback-id)))
  (run-server display))

(defun commit-surface (display socket &optional (surface-id 31))
  "Send wl_surface.commit (opcode 6) on SURFACE-ID and run the server.

SURFACE-ID is the client-side id of the surface.  Returns NIL."
  (send-message socket surface-id 6 nil)
  (run-server display))

(defun detach-surface (socket &optional (surface-id 31))
  "Send wl_surface.attach (opcode 1) with the null buffer, which unmaps the surface at
the next commit.

The server is not run here: the caller commits afterwards.  SURFACE-ID is the
client-side id of the surface.  Returns NIL."
  (send-message socket surface-id 1
                (lambda (buffer)
                  (wire:put-object buffer nil)
                  (wire:put-int buffer 0)
                  (wire:put-int buffer 0))))

(defun map-surface (display socket &key (shm-id 33) (surface-id 31)
                                      (pool-id 20) (buffer-id 21))
  "Give the surface an 8 by 4 ARGB8888 buffer and commit it, so it maps.

The buffer is filled with opaque green, and the pool's file descriptor is closed once
the buffer exists.  SHM-ID, SURFACE-ID, POOL-ID and BUFFER-ID are the client-side
ids, and the width and height are fixed at 8 and 4.  The server is run after each
request, so the surface has mapped by the time this returns."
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
  (commit-surface display socket surface-id))

(defun global-named (display interface)
  "Return the global DISPLAY advertises for INTERFACE, or NIL when there is none.

INTERFACE is compared with the advertised interface name as a string, so the caller
passes the protocol name."
  (find interface (srv:display-globals display)
        :key #'srv:global-interface :test #'string=))

(defun messages-on (events object-id &optional opcode)
  "Return the messages in EVENTS that arrived on OBJECT-ID.

When OPCODE is non-NIL, only messages carrying that opcode are kept.  Each event is
a list of object id, opcode and payload reader."
  (remove-if-not (lambda (event)
                   (and (= object-id (first event))
                        (or (null opcode) (= opcode (second event)))))
                 events))

(defun presented-arguments (event)
  "Return EVENT's seven presented arguments as a list.

The seven, in wire order, are the high and low halves of tv_sec, tv_nsec, refresh,
the high and low halves of the sequence number, and the flags word.  EVENT's reader
is advanced past them."
  (let ((reader (third event)))
    (loop repeat 7 collect (wire:read-uint reader))))

(defun present-surface (display)
  "Tell the server that the frame holding surface 31 has been presented.

This calls the server's own SURFACE-PRESENTED, the contract a compositor fulfils from
its frame path, and runs the server so the presented event is queued.  Returns NIL."
  (srv:surface-presented (server-object display 31))
  (run-server display))

;;; ---------------------------------------------------------------------------
;;; The global and the clock
;;; ---------------------------------------------------------------------------
;;
;; The global is advertised at version 3, and its bind answer is not a format list
;; but one clock_id.  The value must be CLOCK_MONOTONIC because that is the epoch the
;; event loop already uses for every deadline and the one the client's clock_gettime
;; reports.

(deftest the-presentation-global-announces-the-monotonic-clock
  (with-presentation-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (let ((events (bind-presentation display socket)))
             (let* ((global (global-named display "wp_presentation"))
                    (clock (messages-on events 5 0)))
               (ok global "the headless presentation global is advertised")
               (ok (= 3 (srv:global-version global))
                   "presentation-time is advertised at version 3")
               (ok (= 1 (length clock)) "clock_id arrives once at bind")
               (ok (= 1 (wire:read-uint (third (first clock))))
                   "CLOCK_MONOTONIC is 1")))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Arming and presenting
;;; ---------------------------------------------------------------------------
;;
;; A feedback times the next commit rather than a frame in the abstract, so the state
;; machine is checked at each boundary: armed on the request, submitted by the commit
;; that follows, presented once the frame is, and superseded by a newer commit.
;; Several feedbacks may belong to one submission, and every one of them must carry
;; the same seven values.

(deftest a-feedback-is-armed-until-the-next-commit
  (with-presentation-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-presentation display socket)
             (request-feedback display socket)
             (let* ((surface (server-object display 31))
                    (feedback (server-object display 40)))
               (ok (typep feedback 'srv:wp-presentation-feedback))
               (ok (eq surface (srv:wp-presentation-feedback-surface feedback)))
               (ok (eq :armed (srv:wp-presentation-feedback-state feedback)))
               (ok (equal (list feedback)
                          (srv:surface-pending-presentation-feedbacks surface)))
               (ok (null (srv:surface-submitted-presentation-feedbacks surface))))
             (map-surface display socket)
             (let* ((surface (server-object display 31))
                    (feedback (server-object display 40)))
               (ok (eq :submitted (srv:wp-presentation-feedback-state feedback))
                   "the mapped commit submitted the feedback")
               (ok (null (srv:surface-pending-presentation-feedbacks surface)))
               (ok (equal (list feedback)
                          (srv:surface-submitted-presentation-feedbacks surface)))))
        (ffi:close-fd socket)))))

(deftest presented-carries-a-monotonic-timestamp-and-destroys-the-feedback
  (with-presentation-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-presentation display socket)
             (request-feedback display socket)
             (map-surface display socket)
             (present-surface display)
             (let* ((events (read-events socket))
                    (presented (messages-on events 40 1)))
               (ok (= 1 (length presented))
                   "a transport-only server has no output to synchronise")
               (destructuring-bind (id opcode reader) (first presented)
                 (ok (= 40 id) "the presented event names the feedback")
                 (ok (= 1 opcode) "wp_presentation_feedback.presented is opcode 1")
                 (let ((seconds (+ (ash (wire:read-uint reader) 32)
                                   (wire:read-uint reader)))
                       (nanoseconds (wire:read-uint reader)))
                   (ok (< nanoseconds 1000000000)
                       "tv_nsec is below one thousand million")
                   (ok (<= 0 (- (rt:monotonic-now) seconds) 5)
                       "the timestamp is on the clock the client was told about")
                   (ok (= 0 (wire:read-uint reader)) "refresh is unknown, hence 0")
                   (ok (= 0 (wire:read-uint reader)) "seq_hi is 0")
                   (ok (= 0 (wire:read-uint reader)) "seq_lo is 0")
                   (ok (= 0 (wire:read-uint reader))
                       "no vsync or hardware-timestamp claim is made"))))
             (ok (null (server-object display 40))
                 "presented is a destructor event")
             (let ((surface (server-object display 31)))
               (ok (null (srv:surface-submitted-presentation-feedbacks surface)))))
        (ffi:close-fd socket)))))

(deftest two-feedbacks-for-one-commit-receive-the-same-information
  (with-presentation-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-presentation display socket)
             (request-feedback display socket :feedback-id 40)
             (request-feedback display socket :feedback-id 41)
             (map-surface display socket)
             (present-surface display)
             (let* ((events (read-events socket))
                    (first-presented (first (messages-on events 40 1)))
                    (second-presented (first (messages-on events 41 1))))
               (ok first-presented)
               (ok second-presented)
               (ok (equal (presented-arguments first-presented)
                          (presented-arguments second-presented))
                   "both feedbacks for one submission carry the same seven values")))
        (ffi:close-fd socket)))))

(deftest a-newer-commit-discards-the-submission-it-supersedes
  (with-presentation-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-presentation display socket)
             (map-surface display socket)        ; a first frame maps the surface
             (read-events socket)                ; the wl_buffer.release, if sent
             (request-feedback display socket :feedback-id 40)
             (commit-surface display socket)     ; the first submission
             (request-feedback display socket :feedback-id 41)
             (commit-surface display socket)     ; supersedes the first submission
             (let ((events (read-events socket)))
               (ok (messages-on events 40 2)
                   "the superseded feedback is answered with discarded")
               (ok (null (server-object display 40))))
             (present-surface display)
             (let ((events (read-events socket)))
               (ok (messages-on events 41 1)
                   "the newer submission is presented")
               (ok (null (messages-on events 40 1))
                   "the discarded submission is never presented")))
        (ffi:close-fd socket)))))

(deftest a-feedback-requested-after-a-commit-waits-for-the-next-one
  (with-presentation-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-presentation display socket)
             (map-surface display socket)
             (read-events socket)
             (request-feedback display socket)
             (let ((feedback (server-object display 40)))
               (ok (eq :armed (srv:wp-presentation-feedback-state feedback))
                   "the commit that already happened does not claim this feedback"))
             (commit-surface display socket)
             (ok (eq :submitted
                     (srv:wp-presentation-feedback-state
                      (server-object display 40)))))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Discard
;;; ---------------------------------------------------------------------------
;;
;; Discard is the other destructor event: a feedback whose pixels will never be seen
;; is answered discarded and its client-side id released.  An unmapping commit
;; presents nothing, destroying the surface answers both its armed and its submitted
;; feedback, and destroying the manager leaves existing feedback working, which the
;; spec requires.

(deftest an-unmapping-commit-discards-the-feedback
  (with-presentation-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-presentation display socket)
             (map-surface display socket)
             (read-events socket)
             (request-feedback display socket)
             (detach-surface socket)
             (commit-surface display socket)
             (let ((events (read-events socket)))
               (ok (messages-on events 40 2)
                   "nothing will present a commit that unmapped the surface"))
             (ok (null (server-object display 40)))
             (ok (not (srv:surface-mapped-p (server-object display 31)))))
        (ffi:close-fd socket)))))

(deftest destroying-the-surface-discards-armed-and-submitted-feedback
  (with-presentation-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-presentation display socket)
             (map-surface display socket)
             (read-events socket)
             (request-feedback display socket :feedback-id 40)
             (commit-surface display socket)     ; feedback 40 becomes submitted
             (request-feedback display socket :feedback-id 41) ; feedback 41 stays armed
             (send-message socket 31 0 nil)      ; wl_surface.destroy
             (run-server display)
             (let ((events (read-events socket)))
               (ok (messages-on events 40 2) "the submitted feedback is discarded")
               (ok (messages-on events 41 2) "the armed feedback is discarded too"))
             (ok (null (server-object display 40)))
             (ok (null (server-object display 41))))
        (ffi:close-fd socket)))))

(deftest destroying-the-manager-leaves-feedback-working
  (with-presentation-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-presentation display socket)
             (request-feedback display socket)
             (send-message socket 5 0 nil)       ; wp_presentation.destroy
             (run-server display)
             (ok (null (server-object display 5)))
             (map-surface display socket)
             (present-surface display)
             (ok (messages-on (read-events socket) 40 1)
                 "the spec says existing feedback objects are not affected"))
        (ffi:close-fd socket)))))

(deftest feedback-needs-a-wl-surface
  (with-presentation-display (display)
    (let ((socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-presentation display socket)
             (send-message socket 5 1
                           (lambda (buffer)
                             (wire:put-object buffer 5)
                             (wire:put-new-id buffer 40)))
             (run-server display)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (ok (= 5 object-id) "the error names the presentation object")
               (ok (= 0 code) "wl_display.error.invalid_object")
               (ok (search "wl_surface" message)))
             (ok (null (srv:display-clients display)) "the client is disconnected"))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; A real frame, and the output it names
;;; ---------------------------------------------------------------------------
;;
;; Answering sync_output needs a real frame: the server does not know which output a
;; surface was shown on, so it asks the compositor's presentation-sync-outputs hook,
;; which names the wl_output instance the client bound.  The presented event destroys
;; the feedback, so the last assertion checks that the object is gone.

(deftest the-headless-compositor-names-its-output-before-presenting
  (with-presentation-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (flet ((global (interface)
                    (global-named display interface)))
             (let ((compositor-global (global "wl_compositor"))
                   (shm-global (global "wl_shm"))
                   (presentation-global (global "wp_presentation"))
                   (output-global (global "wl_output")))
               (ok presentation-global "the compositor advertises presentation-time")
               (ok output-global)
               (send-get-registry socket 2)
               (run-server display)
               (read-events socket)
               (send-bind socket 2 (srv:global-name compositor-global)
                          "wl_compositor" 1 30)
               (send-bind socket 2 (srv:global-name shm-global) "wl_shm" 1 33)
               (send-bind socket 2 (srv:global-name presentation-global)
                          "wp_presentation" 3 5)
               (send-bind socket 2 (srv:global-name output-global)
                          "wl_output" 4 50)
               (send-message socket 30 0
                             (lambda (buffer) (wire:put-new-id buffer 31)))
               (run-server display)
               (read-events socket)            ; binds: formats, clock and output
               (request-feedback display socket)
               (map-surface display socket :shm-id 33 :surface-id 31)
               (cf:render-frame compositor)
               (let* ((events (read-events socket))
                      (sync (messages-on events 40 0))
                      (presented (messages-on events 40 1)))
                 (ok (= 1 (length sync))
                     "one sync_output for the one output the client bound")
                 (ok (= 50 (wire:read-uint (third (first sync))))
                     "sync_output names the bound wl_output instance")
                 (ok presented "the real frame answered the feedback")
                 (ok (null (server-object display 40))
                     "the feedback was consumed by its destructor event")))
             )
        (ffi:close-fd socket)))))
