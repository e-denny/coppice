;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The nested backend: this compositor running as a client of another compositor
;;;; (docs/framework.md §2).
;;;;
;;;; Nothing new is rendered here.  A nested session is a HEADLESS-COMPOSITOR -- same
;;;; display, same scene, same seat -- whose frame destination is a wl_shm buffer in
;;;; a parent compositor instead of a target of its own, and whose input devices are
;;;; the parent's wl_pointer and wl_keyboard instead of a test's INJECT-* calls.  Two
;;;; function slots on the compositor (COMPOSITOR-FRAME-PREPARER and
;;;; COMPOSITOR-FRAME-PRESENTER) are the whole seam, which is why this file lives
;;;; outside cf.backend.headless and the headless backend never learns that a parent
;;;; exists.
;;;;
;;;; The parent sees an ordinary toplevel: an xdg_surface with a title and an app_id,
;;;; double-buffered shm buffers attached and committed, and a frame callback
;;;; requested per commit.  The nested compositor sees its own display on its own
;;;; socket, with clients of its own: one process, two protocol endpoints.  Input
;;;; crosses the other way, a parent pointer or key event becoming
;;;; CF:INJECT-POINTER-MOTION or CF:INJECT-KEY in this compositor's coordinates and
;;;; key names.  Modifier state is recomputed from this compositor's own key table
;;;; rather than copied from the parent's masks, because those masks belong to the
;;;; parent's keymap and this compositor's clients are sent its own.
;;;;
;;;; Deliberate limits: a configure that carries a size resizes the output (see
;;;; RESIZE-OUTPUT) while inner clients keep their own sizes, so a window can end up
;;;; larger than the output; there are exactly two shm buffers, and a frame that
;;;; finds none free is deferred until the parent releases one; the parent is told to
;;;; draw no cursor while this session draws the client's cursor image; the two
;;;; reactors are polled separately rather than merged into one epoll set; and only
;;;; the toplevel role is created, with no popups and no decoration negotiation.

(in-package #:cf.backend.nested)

;;; ---------------------------------------------------------------------------
;;; State
;;; ---------------------------------------------------------------------------

(defstruct (buffer-slot (:constructor make-buffer-slot))
  (buffer nil)                    ; wayland.client:client-buffer
  (target nil)                    ; pixman target over the buffer's pixels
  (free-p t)
  ;; The frame this slot's pixels were brought up to date with, or NIL for a buffer
  ;; the parent has never seen.
  (frame nil)
  ;; What this slot owes, accumulated frame by frame rather than derived from a
  ;; two-frame history, and the region its last answer handed out.
  (debt nil))

(defstruct (buffer-debt (:constructor make-buffer-debt))
  "What one parent buffer owes; the nested twin of VT-BUFFER-DEBT.

PENDING is the union of the damage of the frames this slot missed, and FULL-P records
that one of them painted everything.  ANSWERED is the region the last
SLOT-REPAINT-REGION handed out, which the caller may still be drawing from.  The two
regions are swapped when the answer is given, so a frame allocates nothing."
  (pending (render:make-region))
  (answered (render:make-region))
  (full-p nil))

(defclass nested-backend ()
  ((display :initarg :display :reader nested-display)
   (compositor :initarg :compositor :reader nested-compositor)
   (width :initarg :width :accessor nested-width)
   (height :initarg :height :accessor nested-height)
   (parent-compositor :initform nil :accessor nested-parent-compositor)
   (surface :initform nil :accessor nested-surface)
   (shm :initform nil :accessor nested-shm)
   (seat :initarg :seat :initform nil :accessor nested-seat)
   (seat-name :initform nil :accessor nested-seat-name)
   (pointer :initform nil :accessor nested-pointer)
   (keyboard :initform nil :accessor nested-keyboard)
   (wm-base :initform nil :accessor nested-wm-base)
   ;; The parent's primary wl_output, bound for its scale, and the scale it last
   ;; announced in `wl_output.scale' events.  A nested session that did not ask the parent
   ;; how densely it draws would present a scale-1 buffer into a scale-2 slot: every glyph
   ;; resampled, which is what "blurry in the nested window" is (ADOPT-PARENT-SCALE).
   (parent-output :initform nil :accessor nested-parent-output)
   (parent-scale :initform nil :accessor nested-parent-scale)
   (xdg-surface :initform nil :accessor nested-xdg-surface)
   (toplevel :initform nil :accessor nested-toplevel)
   (pool :initform nil :accessor nested-pool)
   (buffers :initform nil :accessor nested-buffers)
   (current :initform nil :accessor nested-current)
   ;; The frame number every prepare consumes, whether or not the frame reaches
   ;; the parent: a frame that painted nothing still advances the sequence, or a
   ;; slot taken for it could never be told apart from the one before.
   (sequence :initform 0 :accessor nested-sequence)
   (configure-serial :initform nil :accessor nested-configure-serial)
   (configured-p :initform nil :accessor nested-configured-p)
   (mapped-p :initform nil :accessor nested-mapped-p)
   (awaiting-frame-p :initform nil :accessor nested-awaiting-frame-p)
   ;; The parent's pointer: the serial of its last enter (set_cursor requires one),
   ;; the picture this session has asked it to show (:default until the first ask,
   ;; :blank after), and the serial the ask was made with.  A new enter is worth
   ;; asking again, because a compositor may reset a client's cursor when the pointer
   ;; comes back.  See SYNC-PARENT-CURSOR.
   (parent-pointer-serial :initform nil :accessor nested-parent-pointer-serial)
   (parent-cursor-state :initform :default :accessor nested-parent-cursor-state)
   (parent-cursor-serial :initform nil :accessor nested-parent-cursor-serial)
   (blank-cursor-surface :initform nil :accessor nested-blank-cursor-surface)
   (blank-cursor-pool :initform nil :accessor nested-blank-cursor-pool)
   (blank-cursor-buffer :initform nil :accessor nested-blank-cursor-buffer)
   (closing-p :initform nil :accessor nested-closing-p)
   ;; An optional hook that lets the *parent's own* reactor run: it takes a timeout
   ;; in seconds.  It is NIL in the ordinary case, where the parent is another
   ;; process and the socket read is all the waiting there is; the in-process gate
   ;; passes one that runs the parent compositor's reactor.  Dispatching this
   ;; session's own connection is this package's job and happens whether a pump is
   ;; set or not.
   (pump :initarg :pump :initform nil :accessor nested-pump)
   ;; Evidence a gate can read without guessing (all counted, never inferred).
   (frame-count :initform 0 :accessor nested-frame-count)
   (pointer-event-count :initform 0 :accessor nested-pointer-event-count)
   (key-count :initform 0 :accessor nested-key-count)
   (parent-keymap-size :initform 0 :accessor nested-parent-keymap-size))
  (:documentation
   "A nested session: the parent connection, the parent-side window, and the nested
compositor that draws into it.

DISPLAY is the parent's wl_display and COMPOSITOR the HEADLESS-COMPOSITOR drawing for
this session.  WIDTH and HEIGHT are the output's layout size in parent units; the
buffers attached to the parent are that size times the output scale.  SURFACE,
XDG-SURFACE and TOPLEVEL are the window on the parent side, and BUFFERS holds the two
shm buffers whose pixels are attached to it.  SEAT, POINTER and KEYBOARD are the
parent's input objects, whose events are translated into the same INJECT-* calls a
test makes.

The counters -- FRAME-COUNT, POINTER-EVENT-COUNT, KEY-COUNT and PARENT-KEYMAP-SIZE --
are evidence a test or gate can read instead of inferring from pixels, and CLOSING-P
says the session is shutting down or the parent hung up.  PUMP is an optional
function of a timeout in seconds that lets a parent in this image run its reactor.
A caller builds a session with START-NESTED, drives it with NESTED-DISPATCH or
RUN-NESTED, and releases it with STOP-NESTED."))

(defmethod print-object ((backend nested-backend) stream)
  (print-unreadable-object (backend stream :type t)
    (format stream "~Dx~D, ~D frame~:P, ~:[not mapped~;mapped~]"
            (nested-width backend) (nested-height backend)
            (nested-frame-count backend) (nested-mapped-p backend))))

;;; ---------------------------------------------------------------------------
;;; Waiting without blocking the parent
;;; ---------------------------------------------------------------------------

(defun wait-until (backend predicate &key (timeout 10) (interval 0.01))
  "Pump the parent connection until PREDICATE returns true, or TIMEOUT seconds pass.

Returns true when PREDICATE is satisfied, false on TIMEOUT or when the parent's
connection fails.  Each pass dispatches the parent connection for at most INTERVAL
seconds, defaulting to 0.01.  Every wait in this file goes through here, so a parent in
this image (where the parent's reactor has to be pumped) and a parent in another
process (where the reply arrives on the socket) take the same path."
  (let ((deadline (+ (get-internal-real-time)
                     (round (* timeout internal-time-units-per-second)))))
    (loop
      (when (funcall predicate)
        (return t))
      (when (> (get-internal-real-time) deadline)
        (return nil))
      (handler-case
          (wc:dispatch (nested-display backend) :timeout interval)
        (wc:client-error ()
          (return nil)))
      (when (nested-pump backend)
        (funcall (nested-pump backend) 0)))))

;;; ---------------------------------------------------------------------------
;;; Starting
;;; ---------------------------------------------------------------------------

(defun make-parent-pointer (backend)
  "Bind the parent's wl_pointer and route its events into this session's seat."
  (let ((pointer (wc:wl-seat.get-pointer (nested-seat backend))))
    (push (lambda (event &rest arguments)
            (handle-pointer-event backend event arguments))
          (wc:proxy-hooks pointer))
    pointer))

(defun make-parent-keyboard (backend)
  "Bind the parent's wl_keyboard and route its events into this session's seat."
  (let ((keyboard (wc:wl-seat.get-keyboard (nested-seat backend))))
    (push (lambda (event &rest arguments)
            (handle-keyboard-event backend event arguments))
          (wc:proxy-hooks keyboard))
    keyboard))

(defun update-devices (backend capabilities)
  "Create the devices the parent's new capability mask allows.

A device is not destroyed when its capability goes away.  Releasing it is a request the
client sends, and a parent that stopped offering a pointer sends no pointer events
either way, so the device is kept rather than released."
  (when (and (logtest srv:+wl-seat-capability-pointer+ capabilities)
             (null (nested-pointer backend)))
    (setf (nested-pointer backend) (make-parent-pointer backend)))
  (when (and (logtest srv:+wl-seat-capability-keyboard+ capabilities)
             (null (nested-keyboard backend)))
    (setf (nested-keyboard backend) (make-parent-keyboard backend))))

(defun parent-seat-hooks (backend seat)
  (push (lambda (event &rest arguments)
          ;; CASE, not ECASE: a newer parent may send a seat event this version has
          ;; no use for, and that is not an error.
          (case event
            (:capabilities (update-devices backend (first arguments)))
            (:name (setf (nested-seat-name backend) (first arguments)))))
        (wc:proxy-hooks seat)))

(defun bind-parent-globals (backend registry)
  "Bind the parent's wl_compositor, wl_shm and, when offered, wl_seat and xdg_wm_base.

Returns true once wl_compositor and wl_shm are bound, which is the minimum a nested
output needs.  The parent announces its globals asynchronously, so this waits for both
before binding anything, and signals an error when the parent does not offer them.  A
parent that offers no wl_seat leaves the session without input, and one that offers no
xdg_wm_base leaves it without a toplevel to present into."
  (let ((globals '()))
    (push (lambda (event &rest arguments)
            (when (eq event :global)
              (push arguments globals)))
          (wc:proxy-hooks registry))
    (wc:flush (nested-display backend))
    ;; Every global the parent announces arrives before this sync's answer, so the list is
    ;; complete when the binds below are chosen.  Waiting only for wl_compositor and wl_shm
    ;; was a race: a parent that announced them first left wl_output (and therefore the
    ;; scale a nested session adopts) and wl_seat out of the list, which is a session with
    ;; no input and no density rather than a slow one.
    (pump-roundtrip backend)
    (unless (wait-until backend
                        (lambda ()
                          (and (find "wl_compositor" globals :key #'second :test #'string=)
                               (find "wl_shm" globals :key #'second :test #'string=)))
                        :timeout 10)
      (error "the parent did not announce wl_compositor and wl_shm"))
    (flet ((bind (interface version)
             (let ((global (find interface globals :key #'second :test #'string=)))
               (and global
                    (wc:wl-registry.bind registry (first global) interface version)))))
      (let ((compositor (bind "wl_compositor" 3))
            (shm (bind "wl_shm" 1))
            (seat (bind "wl_seat" 4))
            (wm-base (bind "xdg_wm_base" 1))
            ;; wl_output is asked for out of interest, not necessity: its
            ;; `scale' event is the one thing a nested session needs in order to draw
            ;; at the parent's density.  A parent that offers none leaves the scale the
            ;; caller asked for.
            (output (bind "wl_output" 3)))
        (unless (and compositor shm)
          (error "the parent does not offer wl_compositor and wl_shm"))
        (when seat
          (setf (nested-seat backend) seat)
          (parent-seat-hooks backend seat))
        (when wm-base
          (setf (nested-wm-base backend) wm-base))
        (when output
          (setf (nested-parent-output backend) output)
          (push (lambda (event &rest arguments)
                  (when (eq event :scale)
                    (setf (nested-parent-scale backend) (first arguments))))
                (wc:proxy-hooks output)))
        ;; The parent answers get_registry, the binds, the seat's capabilities and
        ;; (with xdg-shell) nothing else yet; START-NESTED pumps the roundtrip that
        ;; brings those answers, and only then do the devices exist and a configure
        ;; need acking.
        (setf (nested-parent-compositor backend) compositor
              (nested-shm backend) shm)
        t))))

(defun nested-scale (backend)
  "Device pixels per layout coordinate for this session: the inner output's scale.

One number, read from the compositor, so the output this session offers its clients,
the buffers it hands the parent and the scene it draws cannot disagree."
  (max 1 (round (headless:compositor-scale (nested-compositor backend)))))

(defun sync-parent-buffer-scale (backend)
  "Tell the parent what one layout coordinate of this session's buffer is worth.

The buffers handed to the parent are device pixels, so the parent must divide
`buffer_scale' out to get the layout size it configured this session at; without it a
scale-2 session is drawn twice the size it asked for, which is every window, every bar and
every glyph enlarged and clipped.  The call is separate from CREATE-PARENT-SURFACE because
the scale is not always known when the surface is made: a nested session adopts the
parent's own scale after the first roundtrip (ADOPT-PARENT-SCALE), and the buffers are
made after that.  Calling it again is cheap and idempotent -- the value is a property of
the surface, applied on the next commit -- so the two orders cost the same.

Returns BACKEND's parent surface, or NIL when it has none yet."
  (let ((surface (nested-surface backend)))
    (when surface
      (let ((scale (nested-scale backend)))
        (when (> scale 1)
          (wc:wl-surface.set-buffer-scale surface scale))))
    surface))

(defun create-parent-surface (backend)
  "Create the parent-side wl_surface the output is presented into.

The surface says `set_buffer_scale' through SYNC-PARENT-BUFFER-SCALE, which
ADOPT-PARENT-SCALE calls again once the scale is settled."
  (setf (nested-surface backend)
        (wc:wl-compositor.create-surface (nested-parent-compositor backend)))
  (sync-parent-buffer-scale backend))

(defun pump-roundtrip (backend)
  "A roundtrip that lets the parent -- in another process, or in this image -- run."
  (let* ((display (nested-display backend))
         (callback (wc:wl-display.sync display))
         (done nil))
    (push (lambda (event &rest arguments)
            (declare (ignore arguments))
            (when (eq event :done)
              (setf done t)))
          (wc:proxy-hooks callback))
    (wc:flush display)
    (unless (wait-until backend (lambda () done) :timeout 10)
      (error "the parent did not answer a sync"))))

(defun request-parent-frame (backend &key after)
  "Ask the parent for a frame callback and return it.

When the callback fires it clears AWAITING-FRAME-P and calls AFTER, if any, which is
where a deferred frame gets requested again."
  (let ((callback (wc:wl-surface.frame (nested-surface backend))))
    (push (lambda (event &rest arguments)
            (declare (ignore arguments))
            (when (eq event :done)
              (setf (nested-awaiting-frame-p backend) nil)
              (when after (funcall after))))
          (wc:proxy-hooks callback))
    callback))

(defun create-buffers (backend)
  "One pool, two buffers, one pixman target per buffer, and their release hooks.

The buffers are the output's device size: the layout size the parent configured times
the output scale.  At scale 1 the two sizes are the same."
  (let* ((scale (nested-scale backend))
         (width (* (nested-width backend) scale))
         (height (* (nested-height backend) scale))
         (stride (* width 4))
         (frame-size (* stride height))
         (pool (wc:make-client-pool (nested-shm backend) (* 2 frame-size))))
    (setf (nested-pool backend) pool)
    (dotimes (index 2)
      (let* ((buffer (wc:allocate-client-buffer pool
                                                :offset (* index frame-size)
                                                :width width :height height
                                                :stride stride :format 0))
             (slot (make-buffer-slot
                    :buffer buffer
                    :target (render:make-target-over-pointer
                             (wc:client-buffer-pointer buffer) width height
                             :stride stride))))
        ;; A release is the parent saying "I have the pixels".  The slot becomes
        ;; drawable again, and a frame deferred for want of a buffer is requested now
        ;; -- but only when something is actually dirty, or every release would
        ;; schedule another frame forever.
        (push (lambda (event &rest arguments)
                (declare (ignore arguments))
                (when (eq event :release)
                  (setf (buffer-slot-free-p slot) t)
                  (when (headless:compositor-dirty-p (nested-compositor backend))
                    (headless:request-frame (nested-compositor backend)))))
              (wc:proxy-hooks (wc:client-buffer-proxy buffer)))
        (push slot (nested-buffers backend))))))

(defun resize-output (backend width height)
  "Make the nested output WIDTH x HEIGHT: new buffers, new scene size, new frame.

The parent's `xdg_toplevel.configure' is how a nested session learns how much space it
was given, and a tiling parent tells the truth about it: ignoring the size draws a
small window inside a much larger slot.  The scene keeps every node where it was, and
inner clients are not resized -- a client's size is its own statement -- so a window
can end up larger than the output, exactly as on a small screen.  Returns BACKEND.

The buffers belong to the old size, so they are destroyed first and made again.  A
configure that arrives while the parent still holds the last buffer cannot destroy the
buffer being presented -- but it does not need to: presenting happens synchronously
inside a frame, and a configure is dispatched between frames, so the buffer in
NESTED-CURRENT is this session's again by the time this runs."
  (unless (and (= width (nested-width backend)) (= height (nested-height backend)))
    (setf (nested-width backend) width
          (nested-height backend) height)
    (dolist (slot (nested-buffers backend))
      (ignore-errors (wc:destroy-client-buffer (buffer-slot-buffer slot))))
    ;; The new buffers hold nothing anyone has seen, and their debts go with the
    ;; old slots: CREATE-BUFFERS makes the slots again.
    (setf (nested-buffers backend) nil
          (nested-current backend) nil)
    (when (nested-pool backend)
      (ignore-errors (wc:destroy-client-pool (nested-pool backend)))
      (setf (nested-pool backend) nil))
    (create-buffers backend)
    (headless:resize-compositor (nested-compositor backend) width height)
    (srv:log-message :info "nested: the parent gave us ~Dx~D" width height)
    (headless:request-frame (nested-compositor backend)))
  backend)

(defun create-parent-toplevel (backend)
  "Give the parent surface the toplevel role and wait for the first configure.

The commit that asks for the configure carries no buffer on purpose: the protocol's
first commit is the client saying \"tell me a size\".  The usual initial configure is
0x0, which leaves the already chosen size alone; a configure with a positive size goes
to RESIZE-OUTPUT."
  (let* ((wm-base (nested-wm-base backend))
         (surface (nested-surface backend))
         (shell (wc:xdg-wm-base.get-xdg-surface wm-base surface))
         (toplevel (wc:xdg-surface.get-toplevel shell)))
    (setf (nested-xdg-surface backend) shell
          (nested-toplevel backend) toplevel)
    (wc:xdg-toplevel.set-title toplevel "coppice nested")
    (wc:xdg-toplevel.set-app-id toplevel "coppice")
    (push (lambda (event &rest arguments)
            (declare (ignore arguments))
            (when (eq event :close)
              ;; The user closed the window: end the nested session rather than
              ;; pretend the surface is still there.
              (setf (nested-closing-p backend) t)
              (headless:stop-compositor (nested-compositor backend))))
          (wc:proxy-hooks toplevel))
    ;; xdg_toplevel.configure carries the size the parent offers.  A tiling parent
    ;; offers the slot this session was given; 0x0 is "choose for yourself", which is
    ;; what the first configure says and what the chosen size already answered.
    (push (lambda (event &rest arguments)
            (when (eq event :configure)
              (destructuring-bind (width height &rest states) arguments
                (declare (ignore states))
                (when (and (integerp width) (plusp width)
                           (integerp height) (plusp height))
                  (resize-output backend width height)))))
          (wc:proxy-hooks toplevel))
    ;; xdg_surface.configure arrives on the xdg_surface object, not the toplevel.
    (push (lambda (event &rest arguments)
            (when (eq event :configure)
              (let ((serial (first arguments)))
                (setf (nested-configure-serial backend) serial)
                (wc:xdg-surface.ack-configure shell serial)
                (setf (nested-configured-p backend) t))))
          (wc:proxy-hooks shell))
    (wc:wl-surface.commit surface)
    (wc:flush (nested-display backend))
    (unless (wait-until backend (lambda () (nested-configured-p backend)) :timeout 10)
      (error "the parent never configured our toplevel"))))

(defun adopt-parent-scale (backend)
  "Take the parent output's scale as this session's, and return it, or NIL.

The parent says in `wl_output.scale' how many device pixels it draws per layout
coordinate, and a nested session that ignores that presents a scale-1 buffer into a
scale-2 slot: the parent stretches every glyph and border, and the result is the blurry
text a scale-1 nested session has always been.  The events arrive with the first
roundtrip, so this is called once that has happened and before the buffers are made.

The inner output takes the parent's scale as its own, which is one number for the
clients it serves, the buffers it hands the parent and the scene it draws (NESTED-SCALE).
A parent at a fractional scale reports the integer a client without `wp_fractional_scale'
is asked to draw at -- 2 for a 1.5-scale output -- so the result is a supersampled frame
the parent downsamples, which is sharp.  Returns NIL when the parent announced no scale."
  (let ((parent (nested-parent-scale backend)))
    (when parent
      (let ((scale (max 1 (round parent))))
        (setf (headless:compositor-scale (nested-compositor backend)) scale)
        ;; The parent surface exists already and was told scale 1 when it was made; the
        ;; buffers about to be made are scale times bigger, so it has to be told again or
        ;; the parent draws them at twice the size they describe.
        (sync-parent-buffer-scale backend)
        (srv:log-message :info "nested: the parent draws at scale ~D, so this session does too"
                         scale)
        scale))))

(defun start-nested (&key parent-path (width 256) (height 256) (scale nil)
                          (display-name "wayland-1")
                          runtime-dir
                          (pump nil)
                          (compositor-class 'headless:headless-compositor))
  "Run a compositor inside the compositor at PARENT-PATH.

PARENT-PATH is the socket of the parent compositor; a nested session is a client of
somebody, so there is no default.  WIDTH and HEIGHT are the output's layout size in
parent units and default to 256 each.  SCALE is the output scale; the buffers handed to
the parent are WIDTH x HEIGHT times SCALE device pixels.  NIL -- the default -- means
the parent's own: its `wl_output.scale' is read after the first roundtrip, so a nested
session on a scale-2 parent draws at scale 2 instead of being stretched (ADOPT-PARENT-
SCALE).  A number overrides what the parent says.
DISPLAY-NAME is the name of the socket this compositor listens on and defaults to
\"wayland-1\"; it has to differ from the parent's, or the nested display cannot bind.
RUNTIME-DIR is the directory that socket lives in, and a relative DISPLAY-NAME needs
it: NIL is passed through to the socket resolution, which accepts only an absolute
name in that case.

PUMP takes a timeout in seconds and is for a parent compositor in this image: it lets
the parent run its own reactor.  It defaults to NIL, which is right when the parent is
another process, because then the socket read is all the waiting there is.
COMPOSITOR-CLASS is passed through to MAKE-HEADLESS-COMPOSITOR and defaults to
HEADLESS:HEADLESS-COMPOSITOR: the nested session runs that class's policy (cl-tinywl's,
coppice's) for placement and input, so it behaves as that compositor does on an output
of its own.

Returns a NESTED-BACKEND.  The nested compositor's own display is
(COMPOSITOR-DISPLAY (NESTED-COMPOSITOR ...)), and a client is started against it the
same way a client is started against any compositor.  Signals an error when the parent
cannot host a nested output or never answers; a half-started session is torn down
before the error is resignalled."
  (let ((display nil)
        (compositor nil)
        (backend nil))
    (handler-case
        (progn
          (setf display (wc:connect :path parent-path)
                compositor (headless:make-headless-compositor
                            :width width :height height :scale (or scale 1)
                            :display-name display-name
                            :runtime-dir runtime-dir
                            :compositor-class compositor-class)
                backend (make-instance 'nested-backend
                                       :display display
                                       :compositor compositor
                                       :width width
                                       :height height
                                       :pump pump))
          ;; The compositor's own cursor is the fallback inside this window: when the
          ;; client under the pointer has an image, that image is drawn, and when it
          ;; has none, this session's arrow is.  The parent is told to draw nothing
          ;; over the surface for as long as the session is alive
          ;; (SYNC-PARENT-CURSOR), so exactly one pointer is visible; letting the
          ;; parent's cursor through would leave the client's image with nowhere to
          ;; appear.
          (let ((registry (wc:wl-display.get-registry display)))
            (unless (bind-parent-globals backend registry)
              (error "the parent cannot host a nested output"))
            (create-parent-surface backend)
            (pump-roundtrip backend)
            (when (null scale)
              (adopt-parent-scale backend))
            (when (nested-wm-base backend)
              (create-parent-toplevel backend))
            (create-buffers backend)
            ;; From here on the compositor owns the frame clock: a dirty output asks
            ;; for a render, the preparer hands it a free parent buffer, and the
            ;; presenter attaches and commits it.
            (setf (headless:compositor-frame-preparer compositor)
                  (lambda (inner)
                    (declare (ignore inner))
                    (prepare-nested-frame backend))
                  (headless:compositor-frame-presenter compositor)
                  (lambda (inner target damage)
                    (declare (ignore inner target))
                    (present-nested-frame backend damage)))
            (headless:request-frame compositor)
            backend))
      (error (condition)
        ;; A half-started backend owns a socket, a parent connection and a display;
        ;; leaving any of them behind turns a failed start into a leak.  A backend
        ;; that exists is torn down whole, since only it knows what was created.
        (cond
          (backend (ignore-errors (stop-nested backend)))
          (t
           (when display (ignore-errors (wc:disconnect display)))
           (when compositor
             (ignore-errors (srv:close-display
                             (headless:compositor-display compositor))))))
        (error condition)))))

;;; ---------------------------------------------------------------------------
;;; Drawing and presenting
;;; ---------------------------------------------------------------------------

(defun slot-debt (slot)
  "SLOT's debt, made on first use."
  (or (buffer-slot-debt slot)
      (setf (buffer-slot-debt slot) (make-buffer-debt))))

(defun slot-repaint-region (slot)
  "What SLOT's buffer has to repaint before a frame can be shown from it.

Returns :FULL or a region.  A buffer the parent has never seen is painted whole, and
so is one whose pixels are unknown because a frame that painted everything -- a new
buffer, a resize -- happened while this slot was not the one being drawn.

Otherwise the answer is the union of the damage of every frame this slot missed,
accumulated per slot as the frames are recorded.  A frame that painted nothing adds
nothing, and a debt does not go stale by being old.  Answering resets the debt, so the
region returned is exactly what the frame now being prepared is responsible for.  It
belongs to the backend and is reused for this slot, so a caller must draw before the
next prepare."
  (if (null (buffer-slot-frame slot))
      :full
      (let* ((debt (slot-debt slot))
             (answered (buffer-debt-answered debt)))
        (if (buffer-debt-full-p debt)
            ;; The frame taking this answer repaints the slot whole, so the debt
            ;; restarts empty -- in PENDING, which no caller is reading.
            (progn (setf (buffer-debt-full-p debt) nil)
                   (render:region-clear (buffer-debt-pending debt))
                   :full)
            (let ((pending (buffer-debt-pending debt)))
              (render:region-clear answered)
              (setf (buffer-debt-pending debt) answered
                    (buffer-debt-answered debt) pending)
              pending)))))

(defun record-frame-damage (backend frame damage)
  "Remember what FRAME painted: DAMAGE (a region) or NIL for \"everything\".

Every slot the frame is newer than owes it: the union of its existing debt and DAMAGE,
or \"pixels unknown\" when DAMAGE is NIL.  A slot drawn in FRAME owes nothing, because
that paint brought its pixels up to date; PREPARE-NESTED-FRAME therefore records the
slot's frame number before PRESENT-NESTED-FRAME gets here.  Returns NIL.

DAMAGE is what the frame painted against the frame before it, and an empty frame adds
nothing.  That is why the debt is accumulated per slot instead of being derived from a
two-frame history, where an empty frame would evict the entry that still held a slot's
damage."
  (dolist (slot (nested-buffers backend))
    (let ((held (buffer-slot-frame slot)))
      (when (and held (< held frame))
        (let ((debt (slot-debt slot)))
          (cond
            ((null damage)
             (setf (buffer-debt-full-p debt) t))
            ((or (buffer-debt-full-p debt)
                 (render:region-empty-p damage)))
            (t
             (render:region-union (buffer-debt-pending debt)
                                  (buffer-debt-pending debt)
                                  damage)))))))
  nil)

(defun prepare-nested-frame (backend)
  "The target for this frame and the least it must repaint; NIL when it cannot draw.

Returns two values.  The first is the pixman target of the first parent buffer the
parent has released.  The second is that buffer's own damage requirement -- :FULL for a
buffer the parent has not seen, else the damage of the frames this buffer missed -- which
the compositor merges with what changed since its last frame.

Returns NIL when the session is closing, a frame is already in flight, or no buffer is
free.  One frame in flight is the rule: the parent's frame callback is the clock, so a
second commit before it arrives would be a frame the parent never asked for."
  (when (or (nested-closing-p backend)
            (nested-awaiting-frame-p backend))
    (return-from prepare-nested-frame nil))
  (let ((slot (find-if #'buffer-slot-free-p (nested-buffers backend))))
    (unless slot
      (return-from prepare-nested-frame nil))
    (setf (buffer-slot-free-p slot) nil
          (nested-current backend) slot)
    (let ((next-frame (1+ (nested-sequence backend))))
      (prog1 (values (buffer-slot-target slot)
                     (slot-repaint-region slot))
        (setf (nested-sequence backend) next-frame)
        ;; The frame this buffer will be, decided before it is drawn so that the
        ;; presenter's history and the next prepare agree about age.
        (setf (buffer-slot-frame slot) next-frame)))))

(defun damage-in-surface-coordinates (compositor damage)
  "DAMAGE (device pixels) as (X Y WIDTH HEIGHT) rectangles in surface-local units.

wl_surface.damage takes surface-local coordinates, so a scaled output divides by the
scale, rounding outwards: a damage rectangle a pixel too small leaves a stale pixel on
screen, while one too large only repaints it."
  (let ((scale (max 1 (round (headless:compositor-scale compositor)))))
    (loop for (x y width height) in (render:region-rectangles damage)
          collect (list (floor x scale)
                        (floor y scale)
                        (ceiling (+ x width) scale)
                        (ceiling (+ y height) scale)))))

(defun present-nested-frame (backend damage)
  "Attach the frame just drawn, damage what changed, commit, and ask for a frame.

DAMAGE is what the compositor painted: :FULL (a new buffer, or one too old to trust) or
a device-pixel region.  The parent is told exactly that, in surface coordinates, instead
of the whole buffer, which is what makes a nested frame cost its damage rather than its
size.  Returns NIL.

Presenting before the inner clients' buffers are released is deliberate: the pixels are in
the parent's buffer now, so the frame that contains them exists."
  (let ((slot (nested-current backend)))
    (unless slot
      (return-from present-nested-frame nil))
    (let ((surface (nested-surface backend))
          (compositor (nested-compositor backend))
          (frame (buffer-slot-frame slot)))
      (when (and (not (eq damage :full))
                 (render:region-empty-p damage))
        ;; Nothing changed since the last frame, so the buffer this slot holds is
        ;; already what the parent is showing: do not attach, do not commit, and give
        ;; the slot straight back.  Committing an unchanged frame every time the
        ;; compositor was dirty for a non-visual reason would cost a round trip and a
        ;; parent repaint for nothing.
        (setf (buffer-slot-free-p slot) t)
        (record-frame-damage backend frame damage)
        (return-from present-nested-frame nil))
      (wc:wl-surface.attach surface (buffer-slot-buffer slot) 0 0)
      (cond
        ((eq damage :full)
         (wc:wl-surface.damage surface 0 0 (nested-width backend) (nested-height backend)))
        (t
         (dolist (rect (damage-in-surface-coordinates compositor damage))
           (wc:wl-surface.damage surface (first rect) (second rect)
                                 (third rect) (fourth rect)))))
      (request-parent-frame backend
                            :after (lambda ()
                                     (when (and (not (nested-closing-p backend))
                                                (headless:compositor-dirty-p
                                                 (nested-compositor backend)))
                                       (headless:request-frame
                                        (nested-compositor backend)))))
      (wc:wl-surface.commit surface)
      (wc:flush (nested-display backend))
      ;; Only after the commit is the buffer's contents the parent's business, so
      ;; this frame's damage is what the slots will owe when they come round again.
      (record-frame-damage backend frame (unless (eq damage :full) damage))
      (setf (nested-awaiting-frame-p backend) t
            (nested-mapped-p backend) t)
      (incf (nested-frame-count backend))))
  nil)

;;; ---------------------------------------------------------------------------
;;; The pointer's picture
;;; ---------------------------------------------------------------------------
;;
;; The parent draws a cursor over this session's surface, and the client under the
;; pointer may have an image of its own: a terminal's I-beam over its text and its
;; resize arrow on its frame are the client saying what the pointer means there, and
;; one arrow everywhere would throw that away.
;;
;; So the division is by picture, not by session: this compositor draws the client's
;; image, and the parent is told to draw nothing while it is being drawn.  The way to
;; say "nothing" to another compositor as its client is wl_pointer.set_cursor with a
;; fully transparent image.  When there is no client image -- over the bare output, or
;; over a window whose client sets none -- this session draws its own arrow, because
;; set_cursor with no surface means *hide* to a compositor, not "use your default".

(defun ensure-blank-cursor-surface (backend)
  "A 1x1 fully transparent cursor surface, made once and kept on BACKEND."
  (or (nested-blank-cursor-surface backend)
      (let* ((surface (wc:wl-compositor.create-surface (nested-parent-compositor backend)))
             (pool (wc:make-client-pool (nested-shm backend) 4))
             ;; A fresh pool is a fresh memfd: the pixel is already #x00000000, which
             ;; is premultiplied transparent.  Nothing to write.
             (buffer (wc:allocate-client-buffer pool :offset 0 :width 1 :height 1
                                                :stride 4 :format 0)))
        (setf (nested-blank-cursor-pool backend) pool
              (nested-blank-cursor-buffer backend) buffer
              (nested-blank-cursor-surface backend) surface))))

(defun sync-parent-cursor (backend)
  "Tell the parent to draw nothing while the scene's cursor is visible.

Called once per dispatched cycle, after the inner frame has decided what the scene's
cursor is.  The request goes out when the parent has not been asked before, or when
the pointer has entered again, since a compositor may reset a client's cursor on a new
enter.  Otherwise this says nothing: a set_cursor per cycle would be a request per
frame for a picture nobody is looking at."
  (let ((pointer (nested-pointer backend))
        (serial (nested-parent-pointer-serial backend)))
    ;; Blank for as long as this session exists, and blank again on every new enter.
    ;; Handing the pointer back is not an option: set_cursor with no surface means
    ;; *hide* to a compositor, not "use your default", so the pointer would vanish
    ;; whenever this session has nothing of its own to draw.
    (when (and pointer serial
               (not (nested-closing-p backend))
               (or (not (eq :blank (nested-parent-cursor-state backend)))
                   (not (eql serial (nested-parent-cursor-serial backend)))))
      (handler-case
          (let ((surface (ensure-blank-cursor-surface backend)))
            (when surface
              (wc:wl-surface.attach surface (nested-blank-cursor-buffer backend) 0 0)
              (wc:wl-surface.damage surface 0 0 1 1))
            ;; set_cursor first, then the commit that carries the image into effect:
            ;; the protocol applies the image at the surface's *next* commit.
            (wc:wl-pointer.set-cursor pointer serial surface 0 0)
            (when surface
              (wc:wl-surface.commit surface))
            (wc:flush (nested-display backend))
            (setf (nested-parent-cursor-state backend) :blank
                  (nested-parent-cursor-serial backend) serial))
        (wc:client-error () nil))))
  nil)

;;; ---------------------------------------------------------------------------
;;; Input from the parent
;;; ---------------------------------------------------------------------------
;;
;; Every event is translated into the same call a test or the libinput backend
;; makes (docs/framework.md §2: a backend only reports).  The pointer's coordinates
;; are surface-local to the parent surface, which is output-local here because the
;; parent surface starts at (0, 0) inside itself.

(defparameter +parent-pointer-buttons+
  '((#x110 . :left) (#x111 . :right) (#x112 . :middle)))

(defun handle-pointer-event (backend event arguments)
  (let ((compositor (nested-compositor backend)))
    (incf (slot-value backend 'pointer-event-count))
    (ecase event
      (:enter
       (destructuring-bind (serial surface x y) arguments
         (declare (ignore surface))
         ;; Kept because wl_pointer.set_cursor takes the serial of a recent enter:
         ;; this session sets the parent's cursor (SYNC-PARENT-CURSOR).
         (setf (nested-parent-pointer-serial backend) serial)
         (cf:inject-pointer-motion compositor (round x) (round y))))
      (:leave
       ;; The parent has taken the pointer: no coordinates follow, so this says
       ;; something about the pointer rather than naming a position off the output,
       ;; and it is what ends a drag.
       (cf:inject-pointer-leave compositor))
      (:motion
       (destructuring-bind (time x y) arguments
         (declare (ignore time))
         (cf:inject-pointer-motion compositor (round x) (round y))))
      (:button
       (destructuring-bind (serial time button state) arguments
         (declare (ignore serial time))
         (cf:inject-pointer-button compositor
                                   (or (cdr (assoc button +parent-pointer-buttons+))
                                       button)
                                   (if (= state 1) :pressed :released))))
      (:axis
       (destructuring-bind (time axis value) arguments
         (declare (ignore time))
         (cf:inject-pointer-axis compositor axis (round value))))
      (t nil))
    nil))

(defun handle-keyboard-event (backend event arguments)
  (let ((compositor (nested-compositor backend)))
    (ecase event
      (:keymap
       (destructuring-bind (format fd size) arguments
         (declare (ignore format))
         ;; The parent's keymap belongs to the parent's layout, while this
         ;; compositor's clients are sent its own, so the descriptor is read for
         ;; evidence and closed.  A client that never closes a received descriptor
         ;; leaks one per keyboard.
         (setf (slot-value backend 'parent-keymap-size) size)
         (when (and (integerp size) (plusp size))
           (let ((pointer (ignore-errors
                           (ffi:map-file fd size :protection ffi:+prot-read+))))
             (when pointer
               (unwind-protect
                    ;; Read a little of it: enough to prove the descriptor was
                    ;; delivered and is readable, without pretending to parse
                    ;; another compositor's keymap.
                    (ffi:mapped-octets pointer 0 (min size 64))
                 (ignore-errors (ffi:unmap-file pointer size))))))
         (ignore-errors (ffi:close-fd fd))))
      (:key
       (destructuring-bind (serial time key state) arguments
         (declare (ignore serial time))
         ;; wl_keyboard.key carries the evdev code, and the keymap names it.  A
         ;; key this compositor has no name for is not forwarded: sending the wrong
         ;; name would be worse than dropping one key.
         (let ((name (handler-case (input:key-name-for-code key) (error () nil))))
           (when name
             (incf (slot-value backend 'key-count))
             (cf:inject-key compositor name
                            (if (= state 1) :pressed :released))))))
      ((:enter :leave :modifiers :repeat-info) nil)
      (t nil))
    nil))

;;; ---------------------------------------------------------------------------
;;; Running
;;; ---------------------------------------------------------------------------

(defun nested-dispatch (backend &key (timeout 0))
  "One pass: the parent's events, then a cycle of the nested compositor.

TIMEOUT is how long the parent's socket may block, defaulting to 0.  The parent's
reactor and the nested compositor's are separate epoll sets, so this is a poll loop
rather than one merged wait; a nested session is a debugging and test backend, and
merging the waits is not worth the coupling.  A parent connection that fails sets
CLOSING-P, which ends RUN-NESTED's loop and makes later calls do nothing.  Returns
BACKEND."
  (unless (nested-closing-p backend)
    (handler-case
        (wc:dispatch (nested-display backend) :timeout timeout)
      (wc:client-error ()
        (setf (nested-closing-p backend) t)))
    (when (nested-pump backend)
      (funcall (nested-pump backend) 0)))
  ;; After STOP-NESTED the inner display is closed, and running a closed reactor is
  ;; an error rather than a no-op: the caller may still pump the parent.
  (unless (nested-closing-p backend)
    (srv:run-once (headless:compositor-display (nested-compositor backend))
                  :timeout 0)
    ;; At this point the scene has learned which client image to draw, because the
    ;; inner frame ran during it.
    (sync-parent-cursor backend))
  backend)

(defun run-nested (backend &key (timeout 0.01))
  "The nested session's main loop: NESTED-DISPATCH with TIMEOUT until it ends.

TIMEOUT is the per-iteration wait for parent events and defaults to 0.01 seconds.
The loop ends when the session is closing or the nested compositor's reactor has
stopped.  Returns BACKEND.  This blocks, so a caller with work of its own between
passes drives NESTED-DISPATCH directly."
  (let ((reactor (srv:display-reactor
                  (headless:compositor-display (nested-compositor backend)))))
    (loop until (or (nested-closing-p backend) (reactor:stopped-p reactor))
          do (nested-dispatch backend :timeout timeout))
    backend))

;;; ---------------------------------------------------------------------------
;;; Stopping
;;; ---------------------------------------------------------------------------

(defun stop-nested (backend)
  "Tear the nested session down and return BACKEND; idempotent.

Order matters: the parent-side objects are destroyed first, so the parent unmaps a
window instead of noticing a dead socket; then this session's buffers and pools; then
the inner display.  Every step is guarded, because a failed start may have created only
some of them.  A session that is already closing is left alone."
  (unless (nested-closing-p backend)
    (setf (nested-closing-p backend) t)
    (let ((display (nested-display backend)))
      (handler-case
          (progn
            (when (nested-toplevel backend)
              (ignore-errors (wc:xdg-toplevel.destroy (nested-toplevel backend))))
            (when (nested-xdg-surface backend)
              (ignore-errors (wc:xdg-surface.destroy (nested-xdg-surface backend))))
            (when (nested-surface backend)
              (ignore-errors (wc:wl-surface.destroy (nested-surface backend))))
            (wc:flush display))
        (wc:client-error () nil))
      (dolist (slot (nested-buffers backend))
        (ignore-errors (wc:destroy-client-buffer (buffer-slot-buffer slot))))
      (when (nested-pool backend)
        (ignore-errors (wc:destroy-client-pool (nested-pool backend))))
      (when (nested-blank-cursor-buffer backend)
        (ignore-errors (wc:destroy-client-buffer (nested-blank-cursor-buffer backend))))
      (when (nested-blank-cursor-pool backend)
        (ignore-errors (wc:destroy-client-pool (nested-blank-cursor-pool backend))))
      (ignore-errors (wc:disconnect display)))
    (let ((compositor (nested-compositor backend)))
      (headless:stop-compositor compositor)
      (ignore-errors (srv:close-display (headless:compositor-display compositor)))))
  backend)
