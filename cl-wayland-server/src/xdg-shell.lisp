;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; xdg-shell on the server side: xdg_wm_base, xdg_surface, xdg_toplevel,
;;;; xdg_positioner and xdg_popup.  The implemented requests are version 1; the global is
;;;; advertised at version 2, whose only addition is the tiled state values (D262).
;;;;
;;;; These objects are the state machine a client needs to put a window on screen,
;;;; and no more (docs/framework.md §6).  The handshake: get_xdg_surface,
;;;; get_toplevel, set_title, commit with no buffer; the server answers with
;;;; xdg_toplevel.configure(0x0, []) and xdg_surface.configure(serial); the client
;;;; acks that serial, attaches a buffer and commits; the window is mapped and the
;;;; frame callbacks fire.
;;;;
;;;; Protocol errors make this a state machine rather than a set of no-ops: a
;;;; buffer attached before the initial configure is acked is unconfigured_buffer;
;;;; an ack for a serial never sent, or already consumed, is invalid_serial, and
;;;; PENDING-SERIALS is the memory that makes a stale ack detectable; a second role
;;;; on one wl_surface is already_constructed; a role on a surface that already has a
;;;; buffer is the wm_base's role error, which is why that code lives on the wm_base
;;;; object; a role object outliving its xdg_surface is defunct_role_object; and
;;;; destroying a wm_base while surfaces live is defunct_surfaces.  A roleless commit
;;;; with no buffer is allowed: xwayland-satellite forwards Xwayland's null-attach
;;;; commit before it creates the xdg_surface (D263).
;;;;
;;;; The initial configure carries 0x0 and an empty state array, the compositor's
;;;; way of saying "you choose, nothing special about you" (docs/protocol-layer.md
;;;; §8).  Policy stays outside this layer: a popup gets one configure from the
;;;; positioner's copied rules, constrained to the box the compositor names
;;;; (POPUP-CONSTRAINT-BOX), and grabs, fullscreen placement, move and resize
;;;; reach the compositor through hooks dispatched on the wl_surface.
;;;;
;;;; A request with no method is unimplemented, and the dispatch layer turns it
;;;; into wl_display.error implementation.  Decoration negotiation and the v3 popup
;;;; requests are absent because the advertised version does not include them.

(in-package #:wayland.server)

;;; ---------------------------------------------------------------------------
;;; Small shared pieces
;;; ---------------------------------------------------------------------------

(defun resource-display (resource)
  "The DISPLAY RESOURCE belongs to.  Resources are per client; the display is shared."
  (client-display (resource-client resource)))

(defun shell-alive-p (shell)
  "Whether SHELL can still be spoken to: it exists and its wl_surface does."
  (and (not (resource-destroyed-p shell))
       (xdg-surface-live-p shell)))

(defun encode-u32-array (values)
  "VALUES as the octet vector an :array argument carries: little-endian u32s.

Returns an (unsigned-byte 8) vector, or NIL for an empty VALUES, which is how the
wire spells a zero-length array and what xdg_toplevel.configure's empty state list
must look like."
  (when values
    (let ((octets (make-array (* 4 (length values))
                              :element-type '(unsigned-byte 8))))
      (loop for value in values
            for index from 0
            do (setf (aref octets (* 4 index)) (ldb (byte 8 0) value)
                     (aref octets (+ (* 4 index) 1)) (ldb (byte 8 8) value)
                     (aref octets (+ (* 4 index) 2)) (ldb (byte 8 16) value)
                     (aref octets (+ (* 4 index) 3)) (ldb (byte 8 24) value)))
      octets)))

;;; ---------------------------------------------------------------------------
;;; Destroying
;;;
;;; Each object unlinks itself from the two objects that point at it, so a
;;; resource can never be reachable after its id is gone.
;;; ---------------------------------------------------------------------------

(defun destroy-xdg-surface (shell)
  "SHELL's id is gone: unlink it from its wl_surface and from its wm_base."
  (let ((surface (xdg-surface-surface shell)))
    (when (and surface
               (not (resource-destroyed-p surface))
               (eq (surface-shell-surface surface) shell))
      (setf (surface-shell-surface surface) nil)))
  (let ((wm-base (xdg-surface-wm-base shell)))
    (when wm-base
      (setf (xdg-wm-base-shell-surfaces wm-base)
            (remove shell (xdg-wm-base-shell-surfaces wm-base)))))
  (setf (xdg-surface-live-p shell) nil
        (xdg-surface-role shell) nil
        (xdg-surface-surface shell) nil
        (xdg-surface-pending-serials shell) nil))

(defun destroy-xdg-toplevel (toplevel)
  "TOPLEVEL's id is gone: unmap its surface and reset the role.

The xdg_surface waits for a new role, and its next buffer needs a fresh initial
commit and configure."
  (let ((shell (xdg-toplevel-shell-surface toplevel)))
    (when (and shell (not (resource-destroyed-p shell)))
      (let ((surface (xdg-surface-surface shell)))
        (when (and surface (not (resource-destroyed-p surface)))
          ;; Unmapping is a state change, not a request: per the spec the
          ;; toplevel returns to the state right after get_toplevel, so the next
          ;; buffer needs a fresh initial commit and configure.
          (setf (surface-mapped-p surface) nil))
        (setf (xdg-surface-role shell) nil
              (xdg-surface-role-name shell) nil
              (xdg-surface-configured-p shell) nil
              (xdg-surface-acknowledged-p shell) nil
              (xdg-surface-configure-serial shell) nil
              (xdg-surface-pending-serials shell) nil
              (xdg-surface-mapped-p shell) nil)))))

;;; ---------------------------------------------------------------------------
;;; Configuring
;;; ---------------------------------------------------------------------------

(defun send-configure (shell &key (width 0) (height 0) (states nil))
  "Send the role's configure, if the shell has one, then xdg_surface.configure.

SHELL is the xdg_surface to configure.  WIDTH and HEIGHT default to 0 and go into
the role's configure, where 0x0 means 'you choose'.  STATES defaults to NIL and is
the xdg_toplevel.state list for the event's array argument.

The serial comes from the display and is recorded before the events leave this
function, because the client's ack_configure consumes it and that record is what
makes a stale ack detectable.  Returns the serial, or NIL when the shell is gone."
  (unless (shell-alive-p shell)
    (return-from send-configure nil))
  (let* ((client (resource-client shell))
         (serial (display-next-serial (resource-display shell)))
         (toplevel (xdg-surface-role shell)))
    (when (and toplevel (not (resource-destroyed-p toplevel)))
      (xdg-toplevel.configure toplevel width height (encode-u32-array states))
      (setf (xdg-toplevel-configure-count toplevel)
            (1+ (xdg-toplevel-configure-count toplevel))
            (xdg-toplevel-configure-width toplevel) width
            (xdg-toplevel-configure-height toplevel) height
            (xdg-toplevel-configure-states toplevel) (copy-list states)))
    (xdg-surface.configure shell serial)
    (setf (xdg-surface-configure-serial shell) serial
          (xdg-surface-configured-p shell) t
          (xdg-surface-pending-serials shell)
          (cons serial (xdg-surface-pending-serials shell)))
    (log-message :debug "client ~D: configured ~A ~D as ~Dx~D states ~S (serial ~D)"
                 (client-id client)
                 (or (xdg-surface-role-name shell) "surface")
                 (resource-id shell) width height states serial)
    serial))

(defun request-configure (shell &key (width 0) (height 0))
  "Coalesce a configure for SHELL into one send per reactor cycle.

WIDTH and HEIGHT default to 0 and are the size to configure; the newest request wins
over an older one still waiting for the cycle to end.

An interactive resize calls this once per motion event -- a thousand times a second on
a mouse that reports that fast -- and every configure makes a client allocate a buffer
the size of the window and redraw it.  Sending them all is how a resize ends up
*behind* the hand: the client chases a queue of sizes and the window catches up with
the pointer only after the drag has stopped, which reads as a resize that lags.

So the size is what is remembered, and one idle per cycle sends it.  The state array
is taken at send time, not at request time, so a focus change that arrives between the
ask and the end of the cycle is in the configure that goes out, and the size is the
newest ask, so an activation configure cannot ship a size a drag has already replaced.

Returns true when the request was queued, NIL when the shell is already gone.  The
serial does not exist until the cycle ends, so this returns the request's own truth
rather than one."
  (unless (and (shell-alive-p shell) (not (resource-destroyed-p shell)))
    (return-from request-configure nil))
  (setf (xdg-surface-pending-configure shell) (list width height))
  (unless (xdg-surface-configure-queued-p shell)
    (setf (xdg-surface-configure-queued-p shell) t)
    (let ((display (resource-display shell)))
      (wayland.reactor:add-idle
       (display-reactor display)
       (lambda ()
         (setf (xdg-surface-configure-queued-p shell) nil)
         (let ((request (xdg-surface-pending-configure shell)))
           (when (and request (shell-alive-p shell) (not (resource-destroyed-p shell)))
             (setf (xdg-surface-pending-configure shell) nil)
             (destructuring-bind (width height) request
               (let ((role (xdg-surface-role shell)))
                 (send-configure shell
                                 :width width :height height
                                 :states (when (typep role 'xdg-toplevel)
                                           (toplevel-state-array role)))))))))))
  t)

(defun toplevel-wanted-size (toplevel)
  "The size the next configure for TOPLEVEL should carry, as two values.

A resize that has been asked for but not sent is the *newest* word on the size; the
toplevel's own slots only know what was last sent, so an activation configure in the
same cycle repeats the drag's size rather than undoing it."
  (let* ((shell (xdg-toplevel-shell-surface toplevel))
         (pending (and shell (xdg-surface-pending-configure shell))))
    (if pending
        (values (first pending) (second pending))
        (values (xdg-toplevel-configure-width toplevel)
                (xdg-toplevel-configure-height toplevel)))))

(defgeneric initial-toplevel-size (shell surface)
  (:documentation
   "The size to put in SHELL's initial configure, as two values, or 0 and 0.

The initial configure is the only word a compositor gets in before a client has drawn
anything: a client is told the size it should be, and it commits its first buffer at that
size.  Answering 0x0 -- the protocol's \"you choose\" -- hands the client the decision, and
a compositor that then places the window differently has to resize it, which is a window
that appears at its own size for a round trip and then snaps (D246).

SURFACE is the wl_surface the role draws through.  The default answers 0x0, so a server,
a demo and a test are unchanged; a compositor that knows where the window will go answers
with the slot it is about to give it.")
  (:method ((shell xdg-surface) surface)
    (declare (ignore shell surface))
    (values 0 0)))

;;; ---------------------------------------------------------------------------
;;; wl_surface role hooks
;;; ---------------------------------------------------------------------------

(defmethod surface-shell-check-commit ((shell xdg-surface) surface)
  "Refuse a buffer attached before the initial configure was acked.

This is the rule that makes the handshake mean something: without it a client can
attach and commit at any time, and the configure/ack exchange is decoration.  An
attach of NIL, which unmaps the surface, is always allowed."
  (when (and (xdg-surface-live-p shell)
             (not (xdg-surface-acknowledged-p shell))
             (surface-pending-attach-p surface)
             (surface-pending-buffer surface))
    (protocol-error (resource-client shell) (resource-id shell)
                    +xdg-surface-error-unconfigured-buffer+
                    "a buffer was attached before the initial configure was acked")))

(defmethod surface-shell-committed ((shell xdg-surface) surface damage)
  "Handle SURFACE's commit, the point where the handshake advances.

On the first commit, answer with the initial configure.  A popup is answered with
PLACE-POPUP's geometry instead of a toplevel configure; that is the one place where
the two roles differ in the handshake.  On a later commit, notice the role's surface
appearing or disappearing, the transition the compositor's map and unmap hooks hang
off.  DAMAGE is ignored here; the surface layer owns it."
  (declare (ignore damage))
  (unless (xdg-surface-live-p shell)
    (return-from surface-shell-committed nil))
  (cond
    ((not (xdg-surface-configured-p shell))
     ;; The initial commit is the client saying "I am ready to be told a size".
     ;; Nothing may be attached yet (SURFACE-SHELL-CHECK-COMMIT has already refused
     ;; it), so there is nothing to draw and no state to compute.  The size comes from
     ;; the compositor, which is where the window's slot is known.
     (if (eq (xdg-surface-role-name shell) :popup)
         (configure-popup (xdg-surface-role shell) surface)
         ;; A toplevel is told the size it is about to be given, when the compositor
         ;; has an opinion: the alternative is a client that picks its own and is
         ;; resized after it maps, which is a frame of the wrong size on screen
         ;; (INITIAL-TOPLEVEL-SIZE says why that matters).
         (multiple-value-bind (width height) (initial-toplevel-size shell surface)
           (send-configure shell :width (max 0 (or width 0)) :height (max 0 (or height 0))))))
    (t
     (shell-surface-mapped shell surface)))
  nil)

(defun shell-surface-mapped (shell surface)
  "Notice SHELL's surface mapping or unmapping, and tell the role.

One function serves both roles because the question is the same: did the surface go
from unmapped to mapped, or the other way?  What differs is which slot records the
answer and which log line reports it."
  (let ((mapped (and (surface-mapped-p surface) t))
        (role (xdg-surface-role shell)))
    (unless (eq mapped (xdg-surface-mapped-p shell))
      (setf (xdg-surface-mapped-p shell) mapped)
      (typecase role
        (xdg-toplevel
         (setf (xdg-toplevel-mapped-p role) mapped)
         (log-message :info "client ~D: toplevel ~D ~:[unmapped~;mapped~]~@[ (title ~S)~]"
                      (client-id (resource-client shell))
                      (resource-id role)
                      mapped
                      (xdg-toplevel-title role)))
        (xdg-popup
         (setf (xdg-popup-mapped-p role) mapped)
         (log-message :debug "client ~D: popup ~D ~:[unmapped~;mapped~] at ~S"
                      (client-id (resource-client shell))
                      (resource-id role)
                      mapped
                      (xdg-popup-geometry role))))))
  nil)

(defmethod surface-shell-lost ((shell xdg-surface) surface)
  "The wl_surface died under this role: stop pointing at it, keep the id honest.

The role and the reference to the wl_surface are cleared, while SHELL's own id stays
addressable until the client destroys it."
  (declare (ignore surface))
  (setf (xdg-surface-live-p shell) nil
        (xdg-surface-surface shell) nil
        (xdg-surface-role shell) nil
        (xdg-surface-pending-serials shell) nil)
  nil)

;;; ---------------------------------------------------------------------------
;;; xdg_wm_base
;;; ---------------------------------------------------------------------------

(defmethod xdg-wm-base.destroy ((wm-base xdg-wm-base))
  "Destroy WM-BASE; live xdg_surface objects make it defunct_surfaces, per the spec."
  (let ((live (remove-if #'resource-destroyed-p
                         (xdg-wm-base-shell-surfaces wm-base))))
    (when live
      (protocol-error (resource-client wm-base) (resource-id wm-base)
                      +xdg-wm-base-error-defunct-surfaces+
                      "~D xdg_surface~:P still alive: ~{~D~^, ~}"
                      (length live) (mapcar #'resource-id live))))
  (destroy-resource wm-base))

(defmethod xdg-wm-base.get-xdg-surface ((wm-base xdg-wm-base) surface)
  "Create the xdg_surface for SURFACE and return it; the role comes next.

Signals the wm_base's role error when SURFACE already carries a role or has a buffer
attached, which is where that error belongs rather than on the surface.  A roleless
commit with no buffer is accepted because xwayland-satellite commits a null attach
before it creates the xdg_surface while translating an X11 window (D263)."
  (let ((client (resource-client wm-base)))
    (cond
      ((surface-shell-surface surface)
       (protocol-error client (resource-id wm-base) +xdg-wm-base-error-role+
                       "wl_surface ~D already has the ~(~A~) role (xdg_surface ~D)"
                       (resource-id surface)
                       (xdg-surface-role-name (surface-shell-surface surface))
                       (resource-id (surface-shell-surface surface))))
      ((or (surface-current-buffer surface) (surface-pending-buffer surface))
       (protocol-error client (resource-id wm-base) +xdg-wm-base-error-role+
                       "wl_surface ~D already has a buffer; an xdg_surface must be \
created before the surface is used"
                       (resource-id surface))))
    (let ((shell (allocate-resource client
                                    (resolve-interface "xdg_surface")
                                    :version (resource-version wm-base)
                                    :class 'xdg-surface
                                    :destroy-function #'destroy-xdg-surface)))
      (setf (xdg-surface-surface shell) surface
            (xdg-surface-wm-base shell) wm-base
            (surface-shell-surface surface) shell)
      (push shell (xdg-wm-base-shell-surfaces wm-base))
      (log-message :debug "client ~D: xdg_surface ~D for wl_surface ~D"
                   (client-id client) (resource-id shell) (resource-id surface))
      shell)))

(defmethod xdg-wm-base.pong ((wm-base xdg-wm-base) serial)
  "Handle SERIAL, a client's answer to a ping; unknown serials are ignored.

The spec leaves an unknown pong alone, so nothing is signalled; a known serial is
removed from the pending list and counted."
  (let ((known (member serial (xdg-wm-base-pending-pings wm-base))))
    (if known
        (progn
          (setf (xdg-wm-base-pending-pings wm-base)
                (remove serial (xdg-wm-base-pending-pings wm-base)))
          (incf (xdg-wm-base-pong-count wm-base))
          (log-message :debug "client ~D: pong ~D" (client-id (resource-client wm-base))
                       serial))
        (log-message :debug "client ~D: pong ~D does not answer a pending ping"
                     (client-id (resource-client wm-base)) serial)))
  nil)

(defun ping-xdg-wm-base (wm-base)
  "Send xdg_wm_base.ping, record the serial as pending, and return it.

WM-BASE is the client's xdg_wm_base.  The client's pong clears the serial and bumps
the pong count.  Nothing pings on its own, because a compositor pings a client it
suspects has stopped reading, and that policy belongs to a watchdog rather than to
this layer."
  (let ((serial (display-next-serial (resource-display wm-base))))
    (xdg-wm-base.ping wm-base serial)
    (setf (xdg-wm-base-pending-pings wm-base)
          (cons serial (xdg-wm-base-pending-pings wm-base)))
    (incf (xdg-wm-base-ping-count wm-base))
    (log-message :debug "client ~D: ping ~D"
                 (client-id (resource-client wm-base)) serial)
    serial))

;;; xdg_wm_base.create-positioner and xdg_positioner: a rule for a child surface
;;;
;;; A positioner is the odd object of the shell: a *rule* rather than a surface, which
;;; exists for one call and never appears on screen.  The spec is explicit that the
;;; compositor copies the rules at get_popup, so the methods here only store values;
;;; the arithmetic that turns them into a position is PLACE-POPUP and the functions
;;; below it.

(defmethod xdg-wm-base.create-positioner ((wm-base xdg-wm-base))
  "Create and return the xdg_positioner a client will fill in for get_popup."
  (let ((client (resource-client wm-base)))
    (let ((positioner (allocate-resource client
                                         (resolve-interface "xdg_positioner")
                                         :version (resource-version wm-base)
                                         :class 'xdg-positioner)))
      (log-message :debug "client ~D: xdg_positioner ~D"
                   (client-id client) (resource-id positioner))
      positioner)))

(defmethod xdg-positioner.destroy ((positioner xdg-positioner))
  (destroy-resource positioner))

(defmethod xdg-positioner.set-size ((positioner xdg-positioner) width height)
  (when (or (<= width 0) (<= height 0))
    (protocol-error (resource-client positioner) (resource-id positioner)
                    +xdg-positioner-error-invalid-input+
                    "positioner size ~Dx~D is not positive" width height))
  (setf (xdg-positioner-size positioner) (list width height)))

(defmethod xdg-positioner.set-anchor-rect ((positioner xdg-positioner) x y width height)
  (when (or (minusp width) (minusp height))
    (protocol-error (resource-client positioner) (resource-id positioner)
                    +xdg-positioner-error-invalid-input+
                    "anchor rectangle ~Dx~D has a negative side" width height))
  (setf (xdg-positioner-anchor-rect positioner) (list x y width height)))

(defmethod xdg-positioner.set-anchor ((positioner xdg-positioner) anchor)
  (unless (<= +xdg-positioner-anchor-none+ anchor +xdg-positioner-anchor-bottom-right+)
    (protocol-error (resource-client positioner) (resource-id positioner)
                    +xdg-positioner-error-invalid-input+
                    "anchor ~D is not an xdg_positioner.anchor value" anchor))
  (setf (xdg-positioner-anchor positioner) anchor))

(defmethod xdg-positioner.set-gravity ((positioner xdg-positioner) gravity)
  ;; The XML names invalid_input for a gravity outside its enum.  set_anchor names
  ;; no error, but a value outside its enum does not describe a positioner rule
  ;; either, so it is checked the same way.
  (unless (<= +xdg-positioner-gravity-none+ gravity +xdg-positioner-gravity-bottom-right+)
    (protocol-error (resource-client positioner) (resource-id positioner)
                    +xdg-positioner-error-invalid-input+
                    "gravity ~D is not an xdg_positioner.gravity value" gravity))
  (setf (xdg-positioner-gravity positioner) gravity))

(defmethod xdg-positioner.set-constraint-adjustment ((positioner xdg-positioner)
                                                     adjustment)
  "Store ADJUSTMENT's known constraint bits on POSITIONER.

The positioner's error enum has one value, invalid_input, and the XML names no error
for an unknown adjustment bit.  Dropping a bit nobody defines is the honest reading
of 'adjust as you can'; disconnecting the client over it is not."
  (let ((known (logand adjustment
                       (logior +xdg-positioner-constraint-adjustment-slide-x+
                               +xdg-positioner-constraint-adjustment-slide-y+
                               +xdg-positioner-constraint-adjustment-flip-x+
                               +xdg-positioner-constraint-adjustment-flip-y+
                               +xdg-positioner-constraint-adjustment-resize-x+
                               +xdg-positioner-constraint-adjustment-resize-y+))))
    (unless (= known adjustment)
      (log-message :debug "positioner ~D: constraint adjustment ~D has unknown bits; ~D used"
                   (resource-id positioner) adjustment known))
    (setf (xdg-positioner-constraint-adjustment positioner) known)))

(defmethod xdg-positioner.set-offset ((positioner xdg-positioner) x y)
  (setf (xdg-positioner-offset positioner) (list x y)))

(defun positioner-complete-p (positioner)
  "Whether POSITIONER is complete enough to place a popup.

The spec asks for a non-zero size and a non-zero anchor rectangle.  An unset slot
holds NIL, which is not zero: set_size with 0 already raises invalid_input at the
request, so a stored size is positive, while set_anchor_rect accepts a zero side (a
client may place a popup relative to a one-pixel-wide caret and widen the rectangle
later), so the rectangle is checked here.  Returns true when both parts are usable,
NIL otherwise."
  (let ((size (xdg-positioner-size positioner))
        (rect (xdg-positioner-anchor-rect positioner)))
    (and size (plusp (first size)) (plusp (second size))
         rect (plusp (third rect)) (plusp (fourth rect)))))

(defun positioner-rule (positioner)
  "A snapshot of POSITIONER's rules, as the plist a popup keeps for its lifetime.

Returns the plist itself, with keys :width and :height (the surface size),
:anchor-rect (:x :y :width :height), :anchor, :gravity, :constraint (the adjustment
bits) and :offset (:x :y).  Copying is the point: the xdg_positioner description says
the compositor makes a copy at the request, so the client may reuse or destroy the
positioner the moment get_popup has been answered."
  (list :width (first (xdg-positioner-size positioner))
        :height (second (xdg-positioner-size positioner))
        :anchor-rect (copy-list (xdg-positioner-anchor-rect positioner))
        :anchor (xdg-positioner-anchor positioner)
        :gravity (xdg-positioner-gravity positioner)
        :constraint (xdg-positioner-constraint-adjustment positioner)
        :offset (copy-list (xdg-positioner-offset positioner))))

;;; ---------------------------------------------------------------------------
;;; The positioner's arithmetic
;;;
;;; Pure functions on a rule plist and a box, so the part that can be wrong in a way
;;; a screenshot will not show is testable on its own; cf.grab:resize-target-size
;;; makes the same split.  All coordinates are in the parent's *window geometry*
;;; space, because that is the space xdg_popup.configure's x and y are relative to: a
;;; compositor converts its output bounds into that space and hands them to
;;; POPUP-CONSTRAINT-BOX.
;;; ---------------------------------------------------------------------------

(defun corner-directions (value)
  "The sides VALUE names, as two values, horizontal then vertical.

ANCHOR and GRAVITY share this layout (none=0, top=1, bottom=2, left=3, right=4, then
the four corners), so one reader serves both.  0, and any value out of range, which
the setters refuse, means no direction: centred on that axis."
  (case value
    (1 (values nil :top))
    (2 (values nil :bottom))
    (3 (values :left nil))
    (4 (values :right nil))
    (5 (values :left :top))
    (6 (values :left :bottom))
    (7 (values :right :top))
    (8 (values :right :bottom))
    (t (values nil nil))))

(defparameter +flip-horizontal+
  '((0 . 0) (1 . 1) (2 . 2) (3 . 4) (4 . 3) (5 . 7) (6 . 8) (7 . 5) (8 . 6))
  "ANCHOR/GRAVITY values with left and right exchanged, top and bottom kept.")

(defparameter +flip-vertical+
  '((0 . 0) (1 . 2) (2 . 1) (3 . 3) (4 . 4) (5 . 6) (6 . 5) (7 . 8) (8 . 7))
  "ANCHOR/GRAVITY values with top and bottom exchanged, left and right kept.")

(defun flip-horizontal (value) (cdr (assoc value +flip-horizontal+)))
(defun flip-vertical (value) (cdr (assoc value +flip-vertical+)))

(defun anchor-point (rect anchor)
  "The point inside RECT that ANCHOR names, as two values, x then y.

RECT is (x y width height).  A corner anchors the corner itself, an edge the middle of
that edge, and none the centre of the rectangle."
  (multiple-value-bind (horizontal vertical) (corner-directions anchor)
    (destructuring-bind (x y width height) rect
      (values (case horizontal
                (:left x)
                (:right (+ x width))
                (t (+ x (floor width 2))))
              (case vertical
                (:top y)
                (:bottom (+ y height))
                (t (+ y (floor height 2))))))))

(defun gravity-origin (gravity width height)
  "Where a WIDTH x HEIGHT popup's top-left corner sits relative to its anchor point.

GRAVITY is the xdg_positioner.gravity value.  Gravity top_left means the popup is
placed *towards* the top left, so its own bottom-right corner is on the anchor point
and both offsets are negative.  A gravity with no direction on an axis centres the
popup on it.  Returns two values, the horizontal and vertical offsets."
  (multiple-value-bind (horizontal vertical) (corner-directions gravity)
    (values (case horizontal
              (:right 0)
              (:left (- width))
              (t (- (floor width 2))))
            (case vertical
              (:bottom 0)
              (:top (- height))
              (t (- (floor height 2)))))))

(defun popup-position (rule anchor gravity)
  "The popup's top-left corner for RULE with ANCHOR and GRAVITY, plus its offset.

The result is relative to the upper-left corner of the parent's window geometry, which
is exactly what xdg_popup.configure carries.  RULE is a positioner rule plist.
Returns two values, x and y."
  (multiple-value-bind (anchor-x anchor-y)
      (anchor-point (getf rule :anchor-rect) anchor)
    (multiple-value-bind (dx dy) (gravity-origin gravity (getf rule :width) (getf rule :height))
      (values (+ anchor-x dx (first (getf rule :offset)))
              (+ anchor-y dy (second (getf rule :offset)))))))

(defun span-inside-p (position size box-position box-size)
  "Whether a SIZE-long span at POSITION lies inside a box of BOX-SIZE at BOX-POSITION.

A single axis.  Returns true or NIL."
  (and (<= box-position position)
       (<= (+ position size) (+ box-position box-size))))

(defun slide-position (position size box-position box-size)
  "Slide one axis until the span is inside the box, or as close as it can get.

POSITION and SIZE are the span, BOX-POSITION and BOX-SIZE the box, all along one
axis.  A span shorter than the box moves the shortest distance that puts it inside.
A span *longer* than the box cannot fit at all, so it is placed to cover the box --
the rule cf.grab:clamp-to-output applies, for the same reason: what is left outside
must not be the part the user needs.  Returns the new position."
  (if (<= size box-size)
      (max box-position (min position (- (+ box-position box-size) size)))
      (max (- (+ box-position box-size) size) (min position box-position))))

(defun shrink-to-fit (position size box-position box-size)
  "Shrink one axis so a SIZE-long span at POSITION is inside the box.

Returns two values, the position and the size; a size is never returned below 1, so a
popup keeps a buffer to draw into."
  (when (< position box-position)
    (decf size (- box-position position))
    (setf position box-position))
  (when (> (+ position size) (+ box-position box-size))
    (setf size (- (+ box-position box-size) position)))
  (values position (max 1 size)))

(defun constrain-popup (rule x y width height box)
  "Apply RULE's constraint adjustment to a popup at X, Y, WIDTH, HEIGHT inside BOX.

BOX is (x y width height) in the parent's window-geometry space.  Adjustments are
applied only to an axis whose span is outside the box, in the order the spec fixes:

  1. flip   -- swap the anchor and gravity on that axis, and keep the result only if
               it lands inside; otherwise the unflipped position stands, as the XML
               requires;
  2. slide  -- move the popup along the axis until it is inside, or as close as a
               popup larger than the box can be;
  3. resize -- shrink the popup so that it fits, when the client allowed it.

Returns four values: x, y, width and height."
  (let ((adjustment (getf rule :constraint))
        (anchor (getf rule :anchor))
        (gravity (getf rule :gravity))
        (box-x (first box))
        (box-y (second box))
        (box-width (third box))
        (box-height (fourth box)))
    (unless (span-inside-p x width box-x box-width)
      (when (logtest +xdg-positioner-constraint-adjustment-flip-x+ adjustment)
        (multiple-value-bind (flipped-x flipped-y)
            (popup-position rule (flip-horizontal anchor) (flip-horizontal gravity))
          (declare (ignore flipped-y))
          (when (span-inside-p flipped-x width box-x box-width)
            (setf x flipped-x
                  anchor (flip-horizontal anchor)
                  gravity (flip-horizontal gravity)))))
      (when (and (logtest +xdg-positioner-constraint-adjustment-slide-x+ adjustment)
                 (not (span-inside-p x width box-x box-width)))
        (setf x (slide-position x width box-x box-width)))
      (when (and (logtest +xdg-positioner-constraint-adjustment-resize-x+ adjustment)
                 (not (span-inside-p x width box-x box-width)))
        (multiple-value-setq (x width) (shrink-to-fit x width box-x box-width))))
    (unless (span-inside-p y height box-y box-height)
      (when (logtest +xdg-positioner-constraint-adjustment-flip-y+ adjustment)
        (multiple-value-bind (flipped-x flipped-y)
            (popup-position rule (flip-vertical anchor) (flip-vertical gravity))
          (declare (ignore flipped-x))
          (when (span-inside-p flipped-y height box-y box-height)
            (setf y flipped-y))))
      (when (and (logtest +xdg-positioner-constraint-adjustment-slide-y+ adjustment)
                 (not (span-inside-p y height box-y box-height)))
        (setf y (slide-position y height box-y box-height)))
      (when (and (logtest +xdg-positioner-constraint-adjustment-resize-y+ adjustment)
                 (not (span-inside-p y height box-y box-height)))
        (multiple-value-setq (y height) (shrink-to-fit y height box-y box-height))))
    (values x y (max 1 width) (max 1 height))))

(defun place-popup (rule &optional constraint-box)
  "Where RULE puts a popup, relative to the parent's window geometry.

CONSTRAINT-BOX is (x y width height) in that space, or NIL for no constraint; a server
with no output has no work area to constrain against, and a guess would be worse than
the client's own numbers.  Returns four values: x, y, width and height."
  (multiple-value-bind (x y)
      (popup-position rule (getf rule :anchor) (getf rule :gravity))
    (if constraint-box
        (constrain-popup rule x y (getf rule :width) (getf rule :height) constraint-box)
        (values x y (getf rule :width) (getf rule :height)))))


;;; ---------------------------------------------------------------------------
;;; xdg_surface
;;; ---------------------------------------------------------------------------

(defmethod xdg-surface.destroy ((shell xdg-surface))
  "Destroy SHELL, refusing while a live role object still exists.

An xdg_surface that outlives its role object is defunct_role_object, per the spec, so
the client has to destroy the role first."
  (let ((role (xdg-surface-role shell)))
    (when (and role (not (resource-destroyed-p role)))
      (protocol-error (resource-client shell) (resource-id shell)
                      +xdg-surface-error-defunct-role-object+
                      "the ~(~A~) role object ~D outlives its xdg_surface"
                      (xdg-surface-role-name shell) (resource-id role))))
  (destroy-resource shell))

(defmethod xdg-surface.get-toplevel ((shell xdg-surface))
  "Give SHELL the toplevel role and return the new xdg_toplevel.

The surface stays unmapped until the next commit.  Signals not_constructed when SHELL
lost its wl_surface, and already_constructed when it already carries a role."
  (let ((client (resource-client shell)))
    (unless (xdg-surface-live-p shell)
      (protocol-error client (resource-id shell) +xdg-surface-error-not-constructed+
                      "this xdg_surface lost its wl_surface"))
    (when (xdg-surface-role shell)
      (protocol-error client (resource-id shell)
                      +xdg-surface-error-already-constructed+
                      "this xdg_surface already has the ~(~A~) role"
                      (xdg-surface-role-name shell)))
    (let ((toplevel (allocate-resource client
                                       (resolve-interface "xdg_toplevel")
                                       :version (resource-version shell)
                                       :class 'xdg-toplevel
                                       :destroy-function #'destroy-xdg-toplevel)))
      (setf (xdg-toplevel-shell-surface toplevel) shell
            (xdg-surface-role shell) toplevel
            (xdg-surface-role-name shell) :toplevel)
      (log-message :debug "client ~D: xdg_toplevel ~D for xdg_surface ~D"
                   (client-id client) (resource-id toplevel) (resource-id shell))
      toplevel)))

;; xdg_surface.get_popup is implemented with xdg_popup, further down.

(defmethod xdg-surface.set-window-geometry ((shell xdg-surface) x y width height)
  "Remember the visible bounds X, Y, WIDTH, HEIGHT of the window.

The xdg_surface must already have a role, and a zero or negative WIDTH or HEIGHT is
invalid_size, per the spec."
  (unless (xdg-surface-role shell)
    (protocol-error (resource-client shell) (resource-id shell)
                    +xdg-surface-error-not-constructed+
                    "set_window_geometry before assigning a role"))
  (when (or (<= width 0) (<= height 0))
    (protocol-error (resource-client shell) (resource-id shell)
                    +xdg-surface-error-invalid-size+
                    "window geometry ~Dx~D is not positive" width height))
  ;; Double-buffered in the protocol; stored at once here because nothing reads it
  ;; yet: the scene graph and a window manager will, and then this moves into the
  ;; surface's pending state like every other commit-time attribute.
  (setf (xdg-surface-window-geometry shell) (list x y width height))
  nil)

(defmethod xdg-surface.ack-configure ((shell xdg-surface) serial)
  "Consume SERIAL on SHELL, and every configure sent before it.

A serial never sent, or already consumed, is invalid_serial; acking before a role
exists is not_constructed.  Consuming the older serials too is what the spec asks
for, and what stops a client from acking the oldest configure in a burst while
pretending it applied the newest."
  (let ((client (resource-client shell)))
    (unless (xdg-surface-role shell)
      (protocol-error client (resource-id shell)
                      +xdg-surface-error-not-constructed+
                      "ack_configure before assigning a role"))
    (let* ((pending (xdg-surface-pending-serials shell))
           (tail (member serial pending)))
      (unless tail
        (protocol-error client (resource-id shell)
                        +xdg-surface-error-invalid-serial+
                        "serial ~D was never sent by this xdg_surface, or was \
already acknowledged (pending: ~S)"
                        serial pending))
      (setf (xdg-surface-pending-serials shell) (ldiff pending tail)
            (xdg-surface-last-acked-serial shell) serial
            (xdg-surface-acknowledged-p shell) t)
      (incf (xdg-surface-ack-count shell))
      (log-message :debug "client ~D: ack_configure ~D on xdg_surface ~D"
                   (client-id client) serial (resource-id shell))
      nil)))

;;; ---------------------------------------------------------------------------
;;; xdg_toplevel
;;; ---------------------------------------------------------------------------

(defmethod xdg-toplevel.destroy ((toplevel xdg-toplevel))
  (destroy-resource toplevel))

(defmethod xdg-toplevel.set-parent ((toplevel xdg-toplevel) parent)
  (when (eq parent toplevel)
    (protocol-error (resource-client toplevel) (resource-id toplevel)
                    +xdg-toplevel-error-invalid-parent+
                    "a toplevel cannot be its own parent"))
  (setf (xdg-toplevel-parent toplevel) parent)
  ;; A taskbar groups by application id, but a window with a parent is a dialog
  ;; and some bars show it as one; the handles are told whenever one exists.
  (notify-foreign-toplevel-parent toplevel)
  nil)

(defmethod xdg-toplevel.set-title ((toplevel xdg-toplevel) title)
  (setf (xdg-toplevel-title toplevel) title)
  (notify-foreign-toplevel-title toplevel)
  nil)

(defmethod xdg-toplevel.set-app-id ((toplevel xdg-toplevel) app-id)
  (setf (xdg-toplevel-app-id toplevel) app-id)
  (notify-foreign-toplevel-app-id toplevel)
  nil)

;;; ---------------------------------------------------------------------------
;;; Interactive move/resize: the policy hook
;;; ---------------------------------------------------------------------------
;;
;; xdg_toplevel.move and .resize are a client *asking* to be dragged.  The
;; compositor decides whether to honor the ask: the serial must be one the display
;; issued recently, and the asking surface must be the one the pointer or the
;; keyboard is on.  A refused request is a no-op rather than an error; the protocol
;; defines no error for it, because a client asking to move a window it does not
;; have is a client whose click was already ignored.
;;
;; The grab itself is policy, so the shell only *reports* it.  The hook is dispatched
;; on the wl_surface, the object a framework has already subclassed (CF-SURFACE in
;; the headless compositor); the default does nothing, so a transport-only server
;; still answers xdg-shell correctly.

(defgeneric toplevel-move-requested (surface toplevel serial seat)
  (:documentation
   "SURFACE, a toplevel's wl_surface, asked to be moved, with a validated SERIAL.

TOPLEVEL is the role object, and SEAT the seat the client named, resolved, or NIL if
it named something else.  The default does nothing, because grabbing is compositor
policy.  A compositor that honors the request sends the matching `move' event to the
client when the grab ends; that event is xdg-shell v5 and this global advertises v2,
so there is nothing to send here.")
  (:method (surface toplevel serial seat)
    (declare (ignore surface toplevel serial seat))
    nil))

(defgeneric toplevel-resize-requested (surface toplevel serial seat edges)
  (:documentation
   "SURFACE, a toplevel's wl_surface, asked to be resized from EDGES.

TOPLEVEL is the role object, SEAT the resolved seat the client named (or NIL), and
SERIAL a serial the display issued.  EDGES is the xdg_toplevel.resize_edge bitmask,
from one edge to two adjacent ones (a corner).  The default does nothing.")
  (:method (surface toplevel serial seat edges)
    (declare (ignore surface toplevel serial seat edges))
    nil))

(defun toplevel-surface (toplevel)
  "The wl_surface TOPLEVEL draws through, or NIL when it has none."
  (let ((shell (xdg-toplevel-shell-surface toplevel)))
    (and shell (xdg-surface-surface shell))))

(defun grab-request-acceptable-p (seat surface serial)
  "Whether a move or resize request from SURFACE, naming SERIAL on SEAT, is to be
honored.

The serial must be one the display issued recently, and SURFACE must be the surface
that holds the pointer or the keyboard focus.  A NIL SEAT, SURFACE or SERIAL fails, as
does an unknown serial.  Returns true or NIL."
  (and seat
       surface
       serial
       (valid-serial-p seat serial)
       (or (eq surface (seat-keyboard-focus seat))
           (eq surface (seat-pointer-focus seat)))))

(defun request-toplevel-size (toplevel width height)
  "Ask the client for WIDTH x HEIGHT on TOPLEVEL, keeping the states this compositor
claims.

This is what an interactive resize *is* for a shm client: the compositor cannot
resize a buffer it does not own, so it configures a size and the client comes
back with a buffer that size.  The size is kept as the pending configure, so a
later configure for a focus change (SET-TOPLEVEL-ACTIVATED) reuses it instead of
resetting the window to 0x0, 'you choose'.  The state array comes from the
compositor's own flags, so a focused fullscreen window stays both.  Returns true
when a configure was queued, NIL when the shell is gone."
  (let ((shell (xdg-toplevel-shell-surface toplevel)))
    (when (and shell (shell-alive-p shell))
      ;; Requested, not sent: a drag asks on every motion, and the client must not be
      ;; made to allocate a buffer per pixel.
      (request-configure shell :width (max 0 width) :height (max 0 height)))))

(defmethod xdg-toplevel.show-window-menu ((toplevel xdg-toplevel) seat serial x y)
  (declare (ignore seat x y))
  (log-message :debug "toplevel ~D: show_window_menu (serial ~D) ignored"
               (resource-id toplevel) serial)
  nil)

(defmethod xdg-toplevel.move ((toplevel xdg-toplevel) seat-object serial)
  (let* ((surface (toplevel-surface toplevel))
         (seat (and (typep seat-object 'seat-resource)
                    (seat-resource-seat seat-object))))
    (if (grab-request-acceptable-p seat surface serial)
        (toplevel-move-requested surface toplevel serial seat)
        (log-message :debug "toplevel ~D: move refused (serial ~D, seat ~S, focused ~S)"
                     (resource-id toplevel) serial
                     (not (null seat)) (not (null surface))))))

(defmethod xdg-toplevel.resize ((toplevel xdg-toplevel) seat-object serial edges)
  (unless (member edges '(0 1 2 4 5 6 8 9 10))
    (protocol-error (resource-client toplevel) (resource-id toplevel)
                    +xdg-toplevel-error-invalid-resize-edge+
                    "resize edge ~D is not a variant of the enum" edges))
  (let* ((surface (toplevel-surface toplevel))
         (seat (and (typep seat-object 'seat-resource)
                    (seat-resource-seat seat-object))))
    (if (grab-request-acceptable-p seat surface serial)
        (toplevel-resize-requested surface toplevel serial seat edges)
        (log-message :debug "toplevel ~D: resize refused (serial ~D, edges ~D)"
                     (resource-id toplevel) serial edges))))

(defun check-size-hint (toplevel width height what)
  (when (or (minusp width) (minusp height))
    (protocol-error (resource-client toplevel) (resource-id toplevel)
                    +xdg-toplevel-error-invalid-size+
                    "~A size ~Dx~D is negative" what width height)))

(defmethod xdg-toplevel.set-max-size ((toplevel xdg-toplevel) width height)
  (check-size-hint toplevel width height "maximum")
  (setf (xdg-toplevel-max-width toplevel) width
        (xdg-toplevel-max-height toplevel) height)
  nil)

(defmethod xdg-toplevel.set-min-size ((toplevel xdg-toplevel) width height)
  (check-size-hint toplevel width height "minimum")
  (setf (xdg-toplevel-min-width toplevel) width
        (xdg-toplevel-min-height toplevel) height)
  nil)

;; Maximized and minimized are requests, not commands: the compositor decides, and
;; this layer has no layout or activation policy for them.  Ignoring the request and
;; saying so in the log is the honest answer; the configures the compositor does send
;; still carry a complete state array.  Fullscreen is different, and is handled below:
;; it has one answer this layer can give -- the output's size -- and one it cannot,
;; which is where the window goes.

(defmethod xdg-toplevel.set-maximized ((toplevel xdg-toplevel))
  (let ((surface (toplevel-surface toplevel)))
    (if surface
        (toplevel-maximize-requested surface toplevel)
        (log-message :debug "toplevel ~D: set_maximized ignored: its surface is gone"
                     (resource-id toplevel))))
  nil)

(defmethod xdg-toplevel.unset-maximized ((toplevel xdg-toplevel))
  (let ((surface (toplevel-surface toplevel)))
    (if surface
        (toplevel-maximize-ended surface toplevel)
        (log-message :debug "toplevel ~D: unset_maximized ignored: its surface is gone"
                     (resource-id toplevel))))
  nil)

;;; ---------------------------------------------------------------------------
;;; Fullscreen: the state, the configure, and the policy hook
;;;
;;; set_fullscreen is a request too, but unlike maximize it has an answer this layer
;;; can give: a size.  What it cannot answer is which output the window fills, or
;;; where on that output it sits -- that is layout, and layout belongs to the
;;; compositor -- so the split is the same one the popups use: the protocol layer
;;; records the state and sends a complete configure, and a hook dispatched on the
;;; wl_surface asks the compositor to place the window.  A compositor with no output
;;; to fill says so and leaves the window alone, which is the honest no-op; a client
;;; told it is fullscreen on a screen nobody sized draws a wrong frame.

(defgeneric toplevel-fullscreen-requested (surface toplevel output)
  (:documentation
   "TOPLEVEL, drawn through SURFACE, asked to be fullscreen on OUTPUT.

OUTPUT is the wl_output resource the client named, or NIL for 'you choose'.  A
compositor with a layout honors this by moving the window to the output's origin and
calling SET-TOPLEVEL-FULLSCREEN with the output's layout size.  The default does
nothing and logs it, because a transport-only server has no output to fill.")
  (:method (surface toplevel output)
    (declare (ignore surface output))
    (log-message :info "toplevel ~D: fullscreen asked, but this compositor has no output: ignored"
                 (resource-id toplevel))
    nil))

(defgeneric toplevel-fullscreen-ended (surface toplevel)
  (:documentation
   "TOPLEVEL, drawn through SURFACE, left fullscreen.

The size to restore is already configured by UNSET-TOPLEVEL-FULLSCREEN, and the state
array no longer claims fullscreen; this hook is for the compositor's placement --
putting a cascaded window back where it was.  The default does nothing.")
  (:method (surface toplevel)
    (declare (ignore surface toplevel))
    nil))

(defgeneric toplevel-maximize-requested (surface toplevel)
  (:documentation
   "TOPLEVEL, drawn through SURFACE, asked to be maximized.

A compositor with a layout honors this by filling the window's slot on its output and
calling SET-TOPLEVEL-MAXIMIZED with the area the client should occupy.  The default
does nothing and logs it: a transport-only server has no layout to fill, and a client
told it is maximized on a screen nobody sized draws a wrong frame.")
  (:method (surface toplevel)
    (declare (ignore surface))
    (log-message :debug
                 "toplevel ~D: maximize asked, but this compositor has no layout: ignored"
                 (resource-id toplevel))
    nil))

(defgeneric toplevel-maximize-ended (surface toplevel)
  (:documentation
   "TOPLEVEL, drawn through SURFACE, left maximized.

The restored slot is the compositor's to arrange and configure; this hook is for that
placement.  The default does nothing.")
  (:method (surface toplevel)
    (declare (ignore surface toplevel))
    nil))

(defgeneric toplevel-minimize-requested (surface toplevel)
  (:documentation
   "TOPLEVEL, drawn through SURFACE, asked to be minimized.

A configure cannot carry a minimized state, so a compositor that honors this hides
the window and records it with SET-TOPLEVEL-MINIMIZED.  The default does nothing and
logs it: a server with no window model has nothing to hide.")
  (:method (surface toplevel)
    (declare (ignore surface))
    (log-message :debug
                 "toplevel ~D: minimize asked, but this compositor has no window model: ignored"
                 (resource-id toplevel))
    nil))

(defun toplevel-state-array (toplevel)
  "The complete xdg_toplevel.state array for TOPLEVEL, as this compositor sees it.

The list is recomputed on every configure and never patched (docs/framework.md §6):
fullscreen, maximized and activated as the compositor has configured them.  A
configure that dropped one of them would tell a focused fullscreen client it is
neither.  Returns the list of state values, possibly empty."
  (append (when (xdg-toplevel-fullscreen-p toplevel)
            (list +xdg-toplevel-state-fullscreen+))
          (when (xdg-toplevel-maximized-p toplevel)
            (list +xdg-toplevel-state-maximized+))
          (when (xdg-toplevel-activated-p toplevel)
            (list +xdg-toplevel-state-activated+))))

(defun set-toplevel-fullscreen (toplevel width height)
  "Configure TOPLEVEL fullscreen at WIDTH x HEIGHT, remembering what to restore.

WIDTH and HEIGHT are the output's *layout* size: a card programmed at 1920x1080 with
scale 2 is configured at 960x540, because that is the coordinate space the client's
own buffer scale expects.  The first call while the window is not fullscreen saves
the configure it had, so UNSET-TOPLEVEL-FULLSCREEN can put it back.  Returns the
serial of the configure, or NIL when the shell is gone."
  (let ((shell (xdg-toplevel-shell-surface toplevel)))
    (when (and shell (shell-alive-p shell))
      (unless (xdg-toplevel-fullscreen-p toplevel)
        (setf (xdg-toplevel-restore-size toplevel)
              (list (xdg-toplevel-configure-width toplevel)
                    (xdg-toplevel-configure-height toplevel))))
      (setf (xdg-toplevel-fullscreen-p toplevel) t)
      (send-configure shell
                      :width (max 0 width)
                      :height (max 0 height)
                      :states (toplevel-state-array toplevel)))))

(defun unset-toplevel-fullscreen (toplevel)
  "Take TOPLEVEL out of fullscreen and configure the size it had before.

Returns the serial it configured with, or NIL when nothing was configured: a toplevel
that was never fullscreen is not having a state change, and answering the request with
a configure would resize a window nobody asked to resize."
  (let ((shell (xdg-toplevel-shell-surface toplevel)))
    (when (and shell (shell-alive-p shell)
               (xdg-toplevel-fullscreen-p toplevel))
      (let ((restore (xdg-toplevel-restore-size toplevel)))
        (setf (xdg-toplevel-fullscreen-p toplevel) nil
              (xdg-toplevel-restore-size toplevel) nil)
        (send-configure shell
                        :width (or (first restore) 0)
                        :height (or (second restore) 0)
                        :states (toplevel-state-array toplevel))))))

(defun set-toplevel-maximized (toplevel width height)
  "Configure TOPLEVEL maximized at WIDTH x HEIGHT and remember the state.

The size is the area the compositor's layout gave the window, not a screen: maximize
is a layout question, which is why the compositor supplies it.  The state array is
recomputed, so a maximized window that also has the keyboard says both.  Returns the
serial of the configure, or NIL when the shell is gone."
  (let ((shell (xdg-toplevel-shell-surface toplevel)))
    (when (and shell (shell-alive-p shell))
      (setf (xdg-toplevel-maximized-p toplevel) t)
      (send-configure shell
                      :width (max 0 width)
                      :height (max 0 height)
                      :states (toplevel-state-array toplevel)))))

(defun unset-toplevel-maximized (toplevel width height)
  "Take TOPLEVEL out of maximized, configuring it back to WIDTH x HEIGHT.

WIDTH and HEIGHT are the slot the layout restored, supplied by the compositor for the
same reason SET-TOPLEVEL-MAXIMIZED takes them.  Returns the serial of the configure,
or NIL when the toplevel was not maximized: a window that never maximized is not
having a state change."
  (let ((shell (xdg-toplevel-shell-surface toplevel)))
    (when (and shell (shell-alive-p shell)
               (xdg-toplevel-maximized-p toplevel))
      (setf (xdg-toplevel-maximized-p toplevel) nil)
      (send-configure shell
                      :width (max 0 width)
                      :height (max 0 height)
                      :states (toplevel-state-array toplevel)))))

(defun set-toplevel-minimized (toplevel)
  "Record TOPLEVEL as minimized and tell every taskbar; returns true when it changed.

There is no minimized state in an xdg_toplevel configure, so nothing is sent to the
client: the compositor hides the window.  The taskbar protocol has the state, so the
handles are told.  Hiding and showing are the compositor's decision, which is why this
only records what happened."
  (unless (xdg-toplevel-minimized-p toplevel)
    (setf (xdg-toplevel-minimized-p toplevel) t)
    (notify-foreign-toplevel-state toplevel)
    t))

(defun clear-toplevel-minimized (toplevel)
  "Record TOPLEVEL as no longer minimized and tell every taskbar; returns true if it changed."
  (when (xdg-toplevel-minimized-p toplevel)
    (setf (xdg-toplevel-minimized-p toplevel) nil)
    (notify-foreign-toplevel-state toplevel)
    t))

(defmethod xdg-toplevel.set-fullscreen ((toplevel xdg-toplevel) output)
  (let ((surface (toplevel-surface toplevel)))
    (if surface
        (toplevel-fullscreen-requested surface toplevel output)
        (log-message :debug "toplevel ~D: set_fullscreen ignored: its surface is gone"
                     (resource-id toplevel))))
  nil)

(defmethod xdg-toplevel.unset-fullscreen ((toplevel xdg-toplevel))
  (let ((surface (toplevel-surface toplevel)))
    (when (and surface (unset-toplevel-fullscreen toplevel))
      (toplevel-fullscreen-ended surface toplevel)))
  nil)

(defmethod xdg-toplevel.set-minimized ((toplevel xdg-toplevel))
  (let ((surface (toplevel-surface toplevel)))
    (if surface
        (toplevel-minimize-requested surface toplevel)
        (log-message :debug "toplevel ~D: set_minimized ignored: its surface is gone"
                     (resource-id toplevel))))
  nil)

;;; ---------------------------------------------------------------------------
;;; Compositor policy hooks (what a scene graph and a window manager call)
;;; ---------------------------------------------------------------------------

(defun close-toplevel (toplevel)
  "Ask TOPLEVEL's client to close the window with xdg_toplevel.close.

The client may refuse.  Returns true when the event was sent, NIL when the window was
already asked once."
  (unless (xdg-toplevel-closed-p toplevel)
    (setf (xdg-toplevel-closed-p toplevel) t)
    (xdg-toplevel.close toplevel)
    t))

(defun set-toplevel-activated (toplevel activated)
  "Send a new configure whose state array says whether the window is focused.

ACTIVATED is the new focus state.  Activated and fullscreen are the two states this
layer can justify; tiled and maximized have no layout behind them.  The array is
complete on every send and never patched (docs/framework.md §6).  The size is the
newest one asked for, or the last configure's when no resize is pending -- the
output's size for a fullscreen window -- so taking focus does not shrink it.  Returns
true when a configure was queued, NIL when the shell is gone."
  (let ((shell (xdg-toplevel-shell-surface toplevel)))
    (when (and shell (shell-alive-p shell))
      (setf (xdg-toplevel-activated-p toplevel) (and activated t))
      ;; The size a drag has already asked for wins over the size last sent: this is
      ;; the same configure queue as the drag's, so it coalesces with it instead of
      ;; overtaking it with a stale size.
      (multiple-value-bind (width height) (toplevel-wanted-size toplevel)
        (request-configure shell :width width :height height)))))

;;; ---------------------------------------------------------------------------
;;; xdg_surface.get_popup and xdg_popup
;;;
;;; A popup is a toplevel's child: it is positioned once, from a copy of a
;;; positioner's rules, it may take an explicit grab (an owner-events grab: the
;;; popup's client hears the pointer, and a press outside the stack dismisses it),
;;; and when it goes away the compositor says so with popup_done rather than
;;; unmapping in silence.
;;;
;;; The protocol layer owns the *state*: the parent chain, the copied rule, the
;;; configure that carries the placement, the ordering rule that a client may only
;;; destroy the topmost popup, and the popup errors the XML names.  Policy goes to
;;; the compositor through three hooks, dispatched on the popup's wl_surface, the
;;; object a framework subclasses:
;;;
;;;   POPUP-CONSTRAINT-BOX    where the popup may not leave (the output, in the
;;;                           parent's window-geometry space)
;;;   POPUP-GRAB-REQUESTED    a validated explicit grab: take the pointer
;;;   POPUP-DISMISSED         it is off the screen: drop the node, hand focus back
;;; ---------------------------------------------------------------------------

(defgeneric popup-constraint-box (surface popup)
  (:documentation
   "The box POPUP must stay inside, in its parent's window-geometry space, or NIL.

SURFACE is the popup's wl_surface.  The popup's configure position is relative to the
upper-left corner of the parent's *window geometry*, so a compositor converts its
output into that space: an output at (0,0) sized 1280x800, with the parent's geometry
at (32,32) in output space, gives the box (-32 -32 1280 800).  The default answers
NIL, meaning no constraint, because a transport-only server has no output and an
unconstrained position is honest where a guess would not be.")
  (:method (surface popup)
    (declare (ignore surface popup))
    nil))

(defgeneric popup-grab-requested (surface popup seat serial)
  (:documentation
   "POPUP asked for an explicit grab, with SEAT and a SERIAL this display issued.

The default does nothing, so a compositor without a seat still answers the protocol
and lets the popup be dismissed by its own client.  A compositor that honors the
request owns the pointer until the popup is dismissed, and must send popup_done when
the user clicks outside it.  SURFACE is the popup's own wl_surface, and SERIAL has
already been validated against the display's recent serials.")
  (:method (surface popup seat serial)
    (declare (ignore surface popup seat serial))
    nil))

(defgeneric popup-dismissed (surface popup reason)
  (:documentation
   "POPUP is off the screen: dismissed by the compositor (:DISMISSED, :CLICK-OUTSIDE,
:KEYBOARD, :GRAB-REFUSED, :PARENT-DISMISSED) or destroyed by its client (:DESTROYED).

SURFACE is the popup's wl_surface.  The default does nothing; a compositor drops the
scene node and hands keyboard focus back to the window the popup belonged to.")
  (:method (surface popup reason)
    (declare (ignore surface popup reason))
    nil))

(defun xdg-popup-toplevel (popup)
  "The xdg_toplevel POPUP ultimately belongs to, or NIL for an unparented popup.

A popup's parent is an xdg_surface whose role is a toplevel or another popup; the
walk up that chain is what the stacking and \"topmost popup\" rules are about.  The
walk gives up after 16 links, so a cycle of parents cannot hang it."
  (loop with shell = (xdg-popup-parent popup)
        with limit = 16
        while (and shell (plusp limit))
        do (let ((role (xdg-surface-role shell)))
             (cond ((typep role 'xdg-toplevel)
                    (return role))
                   ((typep role 'xdg-popup)
                    (setf shell (xdg-popup-parent role)))
                   (t (return nil))))
           (decf limit)))

(defun popup-topmost-p (popup)
  "Whether POPUP is the popup its client may destroy: the newest live one of its
toplevel.

The answer is yes for a popup with no toplevel, and for one whose siblings are all
dismissed or gone.  Dismissed popups do not count as rivals: they are off the screen
but still the client's to destroy, and refusing that would leave a client unable to
clean up.  Returns true or NIL."
  (let ((toplevel (xdg-popup-toplevel popup)))
    (if toplevel
        (let ((live (remove-if (lambda (other)
                                 (or (resource-destroyed-p other)
                                     (xdg-popup-dismissed-p other)))
                               (xdg-toplevel-popups toplevel))))
          (or (null live) (eq popup (car (last live)))))
        t)))

(defun unlink-popup (popup)
  "Take POPUP out of its toplevel's popup list and return it."
  (let ((toplevel (xdg-popup-toplevel popup)))
    (when toplevel
      (setf (xdg-toplevel-popups toplevel)
            (remove popup (xdg-toplevel-popups toplevel) :test #'eq)))
    popup))

(defmethod xdg-surface.get-popup ((shell xdg-surface) parent positioner)
  "Give SHELL the popup role and return the new xdg_popup.

PARENT is the xdg_surface the popup belongs to, or NIL when the client expects some
other protocol to provide one; POSITIONER supplies the rules, which are copied.
Signals invalid_positioner for an incomplete positioner, and invalid_popup_parent for
a parent that is SHELL itself, destroyed, or without a role."
  (let ((client (resource-client shell)))
    (unless (xdg-surface-live-p shell)
      (protocol-error client (resource-id shell) +xdg-surface-error-not-constructed+
                      "this xdg_surface lost its wl_surface"))
    (when (xdg-surface-role shell)
      (protocol-error client (resource-id shell)
                      +xdg-surface-error-already-constructed+
                      "this xdg_surface already has the ~(~A~) role"
                      (xdg-surface-role-name shell)))
    (unless (positioner-complete-p positioner)
      (protocol-error client (resource-id shell)
                      +xdg-wm-base-error-invalid-positioner+
                      "the positioner has no size, or no anchor rectangle"))
    (when parent
      (cond
        ((eq parent shell)
         (protocol-error client (resource-id shell)
                         +xdg-wm-base-error-invalid-popup-parent+
                         "an xdg_surface cannot be its own popup parent"))
        ((or (resource-destroyed-p parent)
             (not (xdg-surface-live-p parent))
             (null (xdg-surface-role parent)))
         (protocol-error client (resource-id shell)
                         +xdg-wm-base-error-invalid-popup-parent+
                         "the parent xdg_surface ~D has no role (or no surface)"
                         (resource-id parent)))))
    (let ((popup (allocate-resource client
                                    (resolve-interface "xdg_popup")
                                    :version (resource-version shell)
                                    :class 'xdg-popup
                                    :destroy-function #'destroy-xdg-popup)))
      (setf (xdg-popup-shell-surface popup) shell
            (xdg-popup-parent popup) parent
            (xdg-popup-rule popup) (positioner-rule positioner)
            (xdg-surface-role shell) popup
            (xdg-surface-role-name shell) :popup)
      ;; Creation order is stacking order, so a new popup goes last.
      (let ((toplevel (xdg-popup-toplevel popup)))
        (when toplevel
          (setf (xdg-toplevel-popups toplevel)
                (append (xdg-toplevel-popups toplevel) (list popup)))))
      (log-message :debug "client ~D: xdg_popup ~D for xdg_surface ~D (parent ~S)"
                   (client-id client) (resource-id popup) (resource-id shell)
                   (and parent (resource-id parent)))
      popup)))

(defun send-popup-configure (popup x y width height)
  "Send xdg_popup.configure at X, Y, WIDTH, HEIGHT, then xdg_surface.configure.

The order is what makes the pair atomic: the role's geometry comes first, and the
xdg_surface.configure serial that the client acks comes last, exactly as for a
toplevel (docs/framework.md §6).  Returns the serial, or NIL when the popup's shell is
gone."
  (let ((shell (xdg-popup-shell-surface popup)))
    (unless (and shell (shell-alive-p shell))
      (return-from send-popup-configure nil))
    (let ((serial (display-next-serial (resource-display popup))))
      (xdg-popup.configure popup x y width height)
      (setf (xdg-popup-geometry popup) (list x y width height)
            (xdg-popup-configure-count popup)
            (1+ (xdg-popup-configure-count popup)))
      (xdg-surface.configure shell serial)
      (setf (xdg-surface-configure-serial shell) serial
            (xdg-surface-configured-p shell) t
            (xdg-surface-pending-serials shell)
            (cons serial (xdg-surface-pending-serials shell)))
      (log-message :debug "client ~D: popup ~D configured at (~D, ~D) ~Dx~D (serial ~D)"
                   (client-id (resource-client popup)) (resource-id popup)
                   x y width height serial)
      serial)))

(defun configure-popup (popup surface)
  "Answer a popup's initial commit with its placement.

POPUP is the role object and SURFACE its wl_surface.  Unlike a toplevel there is
nothing for the client to choose: the size comes from the positioner and the position
from the compositor, so the configure is a decision.  A popup with no parent is not
configured at all, because in v1 a null parent means some other protocol provides one;
a layer surface's get_popup is that other protocol.  Returns the serial, or NIL when
nothing was configured."
  (let ((parent (or (xdg-popup-parent popup) (xdg-popup-layer-parent popup))))
    (cond
      ((null parent)
       (log-message :debug "popup ~D has no parent and no other protocol gives it one; not mapping"
                    (resource-id popup))
       nil)
      (t
       (multiple-value-bind (x y width height)
           (place-popup (xdg-popup-rule popup) (popup-constraint-box surface popup))
         (send-popup-configure popup x y width height))))))

(defmethod xdg-popup.grab ((popup xdg-popup) seat-object serial)
  "Take an explicit grab on SEAT-OBJECT with SERIAL, or refuse it and dismiss POPUP.

A grab requested after the popup is mapped is invalid_grab.  A refused grab dismisses
the popup immediately, as the spec requires.  SEAT-OBJECT is the wl_seat resource the
client named, resolved to a seat; a serial the display never issued is a grab that
cannot be honored, so it is refused."
  (let* ((shell (xdg-popup-shell-surface popup))
         (surface (and shell (xdg-surface-surface shell)))
         (seat (and (typep seat-object 'seat-resource)
                    (seat-resource-seat seat-object)))
         (parent (xdg-popup-parent popup))
         (parent-role (and parent (xdg-surface-role parent))))
    (when (xdg-popup-mapped-p popup)
      (protocol-error (resource-client popup) (resource-id popup)
                      +xdg-popup-error-invalid-grab+
                      "grab after the popup was mapped"))
    ;; A popup may only parent a *grabbing* popup, and a dismissed parent dismisses
    ;; its child before the child could ever be shown.
    (when (typep parent-role 'xdg-popup)
      (cond
        ((xdg-popup-dismissed-p parent-role)
         (dismiss-popup popup :reason :parent-dismissed)
         (return-from xdg-popup.grab nil))
        ((not (xdg-popup-grabbed-p parent-role))
         (let ((wm-base (xdg-surface-wm-base shell)))
           (protocol-error (resource-client popup)
                           (if wm-base (resource-id wm-base) (resource-id popup))
                           +xdg-wm-base-error-invalid-popup-parent+
                           "the parent popup ~D has no explicit grab"
                           (resource-id parent-role))))))
    (cond
      ((and surface serial seat (valid-serial-p seat serial))
       (setf (xdg-popup-grabbed-p popup) t)
       (log-message :debug "client ~D: popup ~D took an explicit grab (serial ~D)"
                    (client-id (resource-client popup)) (resource-id popup) serial)
       (popup-grab-requested surface popup seat serial)
       t)
      (t
       ;; "If the compositor denies the grab, the popup will be immediately
       ;; dismissed."  A serial the display never issued is a grab that cannot be
       ;; honored.
       (log-message :debug "popup ~D: grab refused (serial ~S, seat ~S); dismissing"
                    (resource-id popup) serial (not (null seat)))
       (dismiss-popup popup :reason :grab-refused)
       nil))))

(defun dismiss-popup (popup &key (reason :dismissed))
  "Take POPUP off the screen and tell its client with xdg_popup.popup_done.

REASON is what the hook is told: :dismissed by default, :click-outside, :keyboard,
:grab-refused, :parent-dismissed or :destroyed for the specific causes.

Idempotent: a popup dismissed twice (a click and a key in the same batch) sends one
popup_done, because the second one would name a surface the client has already
forgotten.  The object stays alive, since destroying it is the client's decision.
Returns true when this call did the dismissing, NIL when the popup was already gone."
  (unless (or (xdg-popup-dismissed-p popup) (resource-destroyed-p popup))
    (let* ((shell (xdg-popup-shell-surface popup))
           (surface (and shell (xdg-surface-surface shell))))
      (setf (xdg-popup-dismissed-p popup) t
            (xdg-popup-mapped-p popup) nil
            (xdg-popup-grabbed-p popup) nil)
      (when (and shell (shell-alive-p shell))
        (xdg-popup.popup-done popup)
        (setf (xdg-surface-mapped-p shell) nil))
      (when (and surface (not (resource-destroyed-p surface)))
        ;; Unmapping here, not only in the client: "at the same time the surface
        ;; will be unmapped" is the compositor's half of popup_done.
        (setf (surface-mapped-p surface) nil)
        (popup-dismissed surface popup reason))
      (log-message :debug "client ~D: popup ~D dismissed (~A)"
                   (client-id (resource-client popup)) (resource-id popup) reason)
      t)))

(defun dismiss-popup-chain (popup &key (reason :dismissed))
  "Dismiss POPUP and every popup created after it under the same toplevel.

Topmost first, which is the only order a client can answer: a submenu goes before
the menu it belongs to, and each gets its own popup_done.  A compositor is allowed
to dismiss a whole nested stack, as the xdg_popup.grab description says, and a click
outside a menu is exactly that.  REASON is passed to DISMISS-POPUP, and defaults to
:dismissed."
  (let* ((toplevel (xdg-popup-toplevel popup))
         (stack (if toplevel (xdg-toplevel-popups toplevel) (list popup)))
         (tail (member popup stack :test #'eq)))
    (dolist (other (reverse (copy-list tail)))
      (dismiss-popup other :reason reason))))

(defun destroy-xdg-popup (popup)
  "POPUP's id is gone: unmap the surface, unlink it, and free the role."
  (let* ((shell (xdg-popup-shell-surface popup))
         (surface (and shell (not (resource-destroyed-p shell))
                       (xdg-surface-surface shell))))
    ;; The compositor hears first, while both objects still point at each other.
    (when (and surface (not (resource-destroyed-p surface)))
      (popup-dismissed surface popup :destroyed)
      (setf (surface-mapped-p surface) nil))
    (unlink-popup popup)
    (when (and shell (not (resource-destroyed-p shell)))
      ;; The surface is "newly unmapped": per the spec it needs a fresh initial
      ;; commit and a new role, exactly as after an xdg_toplevel is destroyed.
      (setf (xdg-surface-role shell) nil
            (xdg-surface-role-name shell) nil
            (xdg-surface-configured-p shell) nil
            (xdg-surface-acknowledged-p shell) nil
            (xdg-surface-configure-serial shell) nil
            (xdg-surface-pending-serials shell) nil
            (xdg-surface-mapped-p shell) nil))
    (setf (xdg-popup-shell-surface popup) nil
          (xdg-popup-parent popup) nil
          (xdg-popup-dismissed-p popup) t)))

(defmethod xdg-popup.destroy ((popup xdg-popup))
  "Destroy POPUP, which the XML allows only for the topmost popup.

Any other popup is refused with not_the_topmost_popup, reported against its wm_base
when that is still reachable."
  (unless (popup-topmost-p popup)
    (let* ((shell (xdg-popup-shell-surface popup))
           (wm-base (and shell (xdg-surface-wm-base shell))))
      (protocol-error (resource-client popup)
                      (if wm-base (resource-id wm-base) (resource-id popup))
                      +xdg-wm-base-error-not-the-topmost-popup+
                      "popup ~D is not the topmost popup of its toplevel"
                      (resource-id popup))))
  (destroy-resource popup))
