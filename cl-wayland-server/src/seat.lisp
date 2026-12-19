;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; wl_seat version 5, with wl_pointer, wl_keyboard and wl_touch
;;;; (docs/framework.md §5).
;;;;
;;;; Version 5 is the newest version whose every request and event this server
;;;; honours: it adds wl_pointer.frame, axis_source, axis_stop and axis_discrete,
;;;; and wl_seat.release, and all five are implemented below.  Version 6 adds
;;;; wheel tilt, version 8 high-resolution scroll, version 9 the axis relative
;;;; direction and version 10 the "repeated" key state; advertising them would
;;;; promise events that are never sent.  The version gate in SEND-EVENT is what
;;;; makes that promise checkable rather than aspirational.
;;;;
;;;; The frame is the one that matters to a client: a toolkit that accumulates a
;;;; gesture until the frame -- kitty's GLFW, GTK's axis smoothing -- never
;;;; applies a scroll from a v4 seat, which is why this server moved to v5
;;;; (D237).
;;;;
;;;; The shape of the file follows the protocol:
;;;;
;;;;   the seat     capabilities, name, keymap, focus, and the injectors a
;;;;                backend calls (key, pointer motion/button/axis)
;;;;   wl_seat      get_pointer / get_keyboard / get_touch, and the initial events
;;;;   wl_pointer   set_cursor (recorded, and announced: SEAT-CURSOR-CHANGED)
;;;;   wl_keyboard  keymap fd plus repeat_info, enter/leave/key/modifiers
;;;;   wl_touch     created and released; nothing injects it
;;;;
;;;; Input policy lives elsewhere on purpose: which surface is focused, what a
;;;; key means, and whether a click starts a grab are the compositor's business.
;;;; The seat guarantees that what the backend reports reaches exactly the
;;;; client that has focus, in the order the protocol requires.

(in-package #:wayland.server)

(defconstant +seat-version+ 5
  "The wl_seat version this server advertises: the newest version whose every
request and event it implements.

A wl_pointer, wl_keyboard or wl_touch created from a v5 seat is v5 too: the
client asks for the version its seat has.  Version 5 adds wl_pointer.frame,
axis_source, axis_stop and axis_discrete, and wl_seat.release; SEND-EVENT's
version gate keeps a v4 client from hearing any of them.")

;;; ---------------------------------------------------------------------------
;;; Creating a seat
;;; ---------------------------------------------------------------------------

(defun make-seat (display &key (name "seat0") (capabilities 0))
  "Create a seat for DISPLAY with no keymap yet; ADD-SEAT-GLOBAL publishes it.

DISPLAY is the display whose serials and globals the seat belongs to.  NAME is
the seat's wl_seat.name and defaults to \"seat0\".  CAPABILITIES is a bitmask of
+WL-SEAT-CAPABILITY-*+ and defaults to 0, no device attached.  Returns the new
SEAT; until SET-SEAT-KEYMAP is called it has no keymap, which is a valid state
while a backend is still starting."
  (make-instance 'seat :display display :name name :capabilities capabilities))

(defun add-seat-global (display seat &key (version +seat-version+))
  "Publish SEAT as the \"wl_seat\" global on DISPLAY and return the GLOBAL.

VERSION is the wl_seat version advertised and defaults to +SEAT-VERSION+.  Each
client bind runs BIND-SEAT-RESOURCE, which is where that client's wl_seat learns
which seat it is: the initial events (name, then capabilities) go out there."
  (add-global display
              :interface "wl_seat"
              :version version
              :resource-class 'seat-resource
              :data seat
              :bind (lambda (resource) (bind-seat-resource seat resource))))

(defun bind-seat-resource (seat resource)
  "Send the seat's initial events in the order clients expect: name, then caps.

RESOURCE is the client's wl_seat, and its seat slot is filled in here.  Returns
RESOURCE."
  (setf (seat-resource-seat resource) seat)
  (setf (resource-destroy-function resource) #'destroy-seat-resource)
  (push resource (seat-bindings seat))
  (wl-seat.name resource (seat-name seat))
  (wl-seat.capabilities resource (seat-capabilities seat))
  (log-message :debug "client ~D: bound seat ~A (capabilities ~D)"
               (client-id (resource-client resource)) (seat-name seat)
               (seat-capabilities seat))
  resource)

(defun seat-bindings-of (seat client)
  "The wl_seat resources CLIENT has bound on SEAT, or NIL if it has none."
  (remove-if-not (lambda (binding) (eq (resource-client binding) client))
                 (seat-bindings seat)))

(defun seat-client-resources (seat client accessor)
  "Every pointer, keyboard or touch CLIENT has on SEAT, from its bindings.

ACCESSOR is one of SEAT-RESOURCE-POINTERS, SEAT-RESOURCE-KEYBOARDS or
SEAT-RESOURCE-TOUCHES; it is called on each of the client's bindings and the
resulting lists are appended."
  (loop for binding in (seat-bindings-of seat client)
        append (funcall accessor binding)))

(defun seat-capabilities-changed (seat)
  "Re-advertise the seat's capabilities to every client that bound it.

Called when a device appears or goes away.  Bindings that are already destroyed
are skipped.  Returns the current capability bitmask."
  (dolist (binding (seat-bindings seat))
    (unless (resource-destroyed-p binding)
      (wl-seat.capabilities binding (seat-capabilities seat))))
  (seat-capabilities seat))

;; The entry point for a backend that learns the whole device set at once:
;; record the new mask, then tell every binding.
(defun set-seat-capabilities (seat capabilities)
  (setf (seat-capabilities seat) capabilities)
  (seat-capabilities-changed seat))

;;; ---------------------------------------------------------------------------
;;; The keymap
;;; ---------------------------------------------------------------------------

(defun keymap-memfd (text)
  "A descriptor holding TEXT, NUL-terminated as the XKB format requires.

TEXT is the keymap source.  Returns two values: the descriptor, sized one octet
past TEXT, and that size.

wl_keyboard.keymap's payload is a NUL-terminated string, and the size includes
the terminator -- a client that maps only SIZE octets and passes them to
xkb_keymap_new_from_string must find its terminator inside the mapping."
  (let* ((octets (sb-ext:string-to-octets text :external-format :utf-8))
         (size (1+ (length octets)))
         (fd (wayland.ffi:memfd-create "cl-wayland-keymap")))
    (wayland.ffi:set-file-size fd size)
    (let ((mapping (wayland.ffi:map-file
                    fd size
                    :protection (logior wayland.ffi:+prot-read+
                                        wayland.ffi:+prot-write+))))
      (unwind-protect
           (progn
             (wayland.ffi:write-mapped-octets mapping 0 octets)
             ;; The terminator: a fresh memfd is zero-filled, but writing it
             ;; costs one octet and removes the doubt.
             (wayland.ffi:write-mapped-octets mapping (length octets)
                                              (make-array 1 :element-type '(unsigned-byte 8)
                                                            :initial-element 0)))
        (wayland.ffi:unmap-file mapping size)))
    (values fd size)))

(defun send-keymap (keyboard)
  "Send wl_keyboard.keymap to KEYBOARD, then wl_keyboard.repeat-info.

KEYBOARD is one client's wl_keyboard.  Nothing is sent when the seat has no
keymap yet.  The descriptor is created here, queued on the client's output
buffer and closed by FLUSH-CLIENT once it has travelled: SCM_RIGHTS duplicates
it into the client, and the original stays ours (docs/protocol-layer.md §2).
Returns KEYBOARD."
  (let* ((seat (keyboard-seat keyboard))
         (text (seat-keymap seat)))
    (when text
      (multiple-value-bind (fd size) (keymap-memfd text)
        (wl-keyboard.keymap keyboard +wl-keyboard-keymap-format-xkb-v1+ fd size)))
    ;; repeat_info is version 4 and the seat advertises exactly 4, so a keyboard
    ;; that heard the keymap hears the repeat settings too -- before any key.
    (when (>= (resource-version keyboard) 4)
      (wl-keyboard.repeat-info keyboard (seat-repeat-rate seat) (seat-repeat-delay seat)))
    keyboard))

(defun set-seat-keymap (seat text &key repeat-rate repeat-delay)
  "Give SEAT the keymap TEXT and, optionally, new repeat settings.

TEXT is the XKB keymap text; it is stored on the seat and sent to every keyboard
now present, and to every keyboard created later.  REPEAT-RATE is keys per
second and REPEAT-DELAY the milliseconds before the first repeat; either may be
NIL, which leaves the seat's current value alone.  Every keyboard hears the
keymap and then repeat_info.  Returns TEXT."
  (setf (seat-keymap seat) text)
  (when repeat-rate (setf (seat-repeat-rate seat) repeat-rate))
  (when repeat-delay (setf (seat-repeat-delay seat) repeat-delay))
  (dolist (binding (seat-bindings seat))
    (dolist (keyboard (seat-resource-keyboards binding))
      (send-keymap keyboard)))
  text)

;;; ---------------------------------------------------------------------------
;;; Focus
;;; ---------------------------------------------------------------------------

(defgeneric seat-focus-changed (seat surface has-focus)
  (:documentation
   "Called when SURFACE gains or loses keyboard focus, HAS-FOCUS saying which.

The default does nothing: a transport-only server has no policy.  A compositor
specialises this to send xdg_toplevel.configure with the activated state, which
is the only way a client learns that its toplevel is focused
(docs/framework.md §5).  The call comes after the wl_keyboard enter and leave
events for the change have been sent.")
  (:method (seat surface has-focus)
    (declare (ignore seat surface has-focus))
    nil))

(defgeneric seat-cursor-changed (seat pointer surface)
  (:documentation
   "Called when POINTER's cursor image becomes SURFACE, or NIL when hidden.

The default does nothing: a transport-only server draws no cursor, and
set_cursor is recorded whether or not anyone acts on it.  A compositor
specialises this because the request is the only place a surface is named as the
pointer's image, and a cursor surface -- a surface with a buffer and no shell
role -- is otherwise something a compositor composites as if it were a window.")
  (:method (seat pointer surface)
    (declare (ignore seat pointer surface))
    nil))

(defun seat-keyboard-for-client (seat client)
  "The keyboards CLIENT has on SEAT, gathered through its bindings.

Each keyboard object is independent and receives its own enter and leave."
  (seat-client-resources seat client #'seat-resource-keyboards))

(defun seat-pointer-for-client (seat client)
  (seat-client-resources seat client #'seat-resource-pointers))

(defun send-keyboard-enter (keyboard surface serial)
  "Send wl_keyboard.enter to KEYBOARD, then wl_keyboard.modifiers.

SURFACE is the surface being entered and SERIAL the focus-change serial the two
events carry.  The enter event carries the keys the seat has logically down: a
client that gains focus while a key is held must see that key in the array or
it will think the key is up.  Modifiers follow with the same serial, as the
protocol requires.  The keyboard's surface slot is updated here."
  (let* ((seat (keyboard-seat keyboard))
         (keys (seat-pressed-keys seat)))
    (wl-keyboard.enter keyboard serial surface
                       (and keys (encode-u32-array keys)))
    (wl-keyboard.modifiers keyboard serial
                           (seat-mods-depressed seat)
                           (seat-mods-latched seat)
                           (seat-mods-locked seat)
                           (seat-group seat))
    (setf (keyboard-surface keyboard) surface)))

(defun valid-serial-p (seat serial)
  "Was SERIAL recently issued by SEAT's display?

SEAT supplies the display and SERIAL is the number a client named.  The return
value is true when the display issued SERIAL recently, and NIL otherwise.

Selections, popup grabs and interactive move or resize all name a serial, and
the only thing that makes the number meaningful is that this server produced it
in response to an input event.  A client that invents one, or replays one from a
previous interaction, is refused.  Focus is deliberately not part of this
predicate: whether the asking surface has the pointer is a separate question,
and the shell asks both."
  (display-valid-serial-p (seat-display seat) serial))

(defun set-keyboard-focus (seat surface &optional serial)
  "Give keyboard focus to SURFACE (or NIL) and tell both sides.

SURFACE is the surface gaining focus.  SERIAL is the serial the enter and leave
events carry; NIL takes a fresh one from the display.

The keyboards of the client that owns SURFACE hear enter; the keyboards that
had focus hear leave; every other client hears nothing.  SEAT-FOCUS-CHANGED is
called for the old and the new surface once the events are out.  Doing all of it
here, in one call, keeps enter/leave and the compositor's set_activated from
drifting apart.  Returns the serial used."
  (let ((serial (or serial (display-next-serial (seat-display seat))))
        (old (seat-keyboard-focus seat)))
    (unless (eq old surface)
      (when old
        (dolist (keyboard (seat-keyboard-for-client seat (resource-client old)))
          (when (eq old (keyboard-surface keyboard))
            (wl-keyboard.leave keyboard serial old)
            (setf (keyboard-surface keyboard) nil))))
      (setf (seat-keyboard-focus seat) surface)
      (when surface
        (dolist (keyboard (seat-keyboard-for-client seat (resource-client surface)))
          (send-keyboard-enter keyboard surface serial)))
      (log-message :info "seat ~A: keyboard focus ~:[cleared~;on surface ~D~] (serial ~D)"
                   (seat-name seat) surface
                   (if surface (resource-id surface) 0) serial)
      (when old
        (seat-focus-changed seat old nil))
      (when surface
        (seat-focus-changed seat surface t))
      ;; The primary selection follows the keyboard: the client that lost focus
      ;; is told its offer is gone and the one that gained it receives the
      ;; current selection.  The protocol module owns the events.
      (primary-selection-focus-changed seat old surface)
      ;; Text-input focus follows the keyboard focus too: every text input on
      ;; the seat hears leave or enter, and its client invalidates state.
      (text-input-focus-changed seat old surface))
    serial))

(defun set-pointer-focus (seat surface x y &optional serial)
  "Give pointer focus to SURFACE at (X, Y), or clear it when SURFACE is NIL.

SURFACE is the surface under the pointer.  X and Y are its surface-local
coordinates, recorded on the seat so a later pointer can be told where it is.
SERIAL is the serial the enter and leave events carry; NIL takes a fresh one
from the display.

Nothing is sent when both the focus and the position are unchanged.  The
pointers of the client that owns the old surface hear leave, and the pointers of
the client that owns the new surface hear enter.  Returns the serial used."
  (let ((serial (or serial (display-next-serial (seat-display seat))))
        (old (seat-pointer-focus seat)))
    (unless (and (eq old surface) (eql x (seat-pointer-x seat))
                 (eql y (seat-pointer-y seat)))
      (when old
        (dolist (pointer (seat-pointer-for-client seat (resource-client old)))
          (when (eq old (pointer-surface pointer))
            (wl-pointer.leave pointer serial old)
            (wl-pointer.frame pointer)
            (setf (pointer-surface pointer) nil))))
      (setf (seat-pointer-focus seat) surface
            (seat-pointer-x seat) x
            (seat-pointer-y seat) y)
      (when surface
        (dolist (pointer (seat-pointer-for-client seat (resource-client surface)))
          (wl-pointer.enter pointer serial surface x y)
          (wl-pointer.frame pointer)
          (setf (pointer-enter-serial pointer) serial
                (pointer-surface pointer) surface)))
      ;; Pointer constraints are evaluated after the enter and leave events: a
      ;; client that hears locked or confined must already have heard enter on
      ;; the surface the pointer focuses (the protocol's guarantee), and a lock
      ;; whose surface lost focus ends before anyone is told about the new one.
      (when old
        (pointer-constraint-focus-changed seat old nil x y))
      (when surface
        (pointer-constraint-focus-changed seat surface t x y))
      ;; A gesture belongs to the surface it began on: when the pointer focus
      ;; changes, any gesture still in flight is ended as cancelled so the client
      ;; that heard begin is not left waiting for an end that never arrives.
      (unless (eq old surface)
        (pointer-gesture-focus-changed seat old surface)))
    serial))

;;; ---------------------------------------------------------------------------
;;; Injecting: what a backend calls when a device reports something
;;; ---------------------------------------------------------------------------

(defun seat-time ()
  "The current time in milliseconds, the unit every input event carries.

A wl_pointer or wl_keyboard event's time is a 32-bit millisecond timestamp, and
FRAME-TIMESTAMP supplies it wrapped at 32 bits, the same source wl_callback.done
uses."
  (frame-timestamp))

(defun send-key-event (seat keycode state
                       &key (time (seat-time))
                         (mods-depressed (seat-mods-depressed seat))
                         (mods-latched (seat-mods-latched seat))
                         (mods-locked (seat-mods-locked seat))
                         (group (seat-group seat)))
  "Deliver one key to the focused client, then the modifier state it produced.

KEYCODE is the evdev key code; under the xkb_v1 format a client adds 8 to get
the XKB keycode.  STATE is :PRESSED or :RELEASED.  TIME defaults to SEAT-TIME.
MODS-DEPRESSED, MODS-LATCHED, MODS-LOCKED and GROUP default to the seat's
current modifier state.  Returns the serial, or NIL when nothing has keyboard
focus.

Focus alone is not enough: a surface whose client has no keyboard object gets
nothing, and the other keyboards on the seat do not hear it either.  The pressed
keys and the modifier state are recorded before the events go out, so that a
later enter carries an array that agrees with what was sent."
  (let ((surface (seat-keyboard-focus seat)))
    (unless surface
      (return-from send-key-event nil))
    (let ((keyboards (seat-keyboard-for-client seat (resource-client surface))))
      (unless keyboards
        ;; Focus on a surface whose client has no keyboard object: the *other*
        ;; keyboards on the seat must not hear it either.
        (return-from send-key-event nil))
      (let ((serial (display-next-serial (seat-display seat))))
        ;; Track the logical key state before sending, so the events and the
        ;; array a later enter would carry agree.
        (ecase state
          (:pressed (pushnew keycode (seat-pressed-keys seat)))
          (:released (setf (seat-pressed-keys seat)
                           (remove keycode (seat-pressed-keys seat)))))
        (setf (seat-mods-depressed seat) mods-depressed
              (seat-mods-latched seat) mods-latched
              (seat-mods-locked seat) mods-locked
              (seat-group seat) group)
        (dolist (keyboard keyboards)
          (when (eq surface (keyboard-surface keyboard))
            (wl-keyboard.key keyboard serial time keycode
                             (if (eq state :pressed)
                                 +wl-keyboard-key-state-pressed+
                                 +wl-keyboard-key-state-released+))
            (wl-keyboard.modifiers keyboard serial mods-depressed mods-latched
                                   mods-locked group)))
        serial))))

(defun send-pointer-motion (seat x y &key (time (seat-time)))
  "Move the pointer to (X, Y) in focus-surface coordinates.

X and Y are surface-local coordinates and are recorded on the seat.  TIME
defaults to SEAT-TIME.  Returns true when the seat has a pointer focus, and NIL
when it has none.

An active pointer constraint changes what the focused client is told.  A locked
pointer emits no wl_pointer.motion at all and its recorded position stays where
the lock froze it; button and axis events are unaffected, and relative motion is
the backend's to send (RELATIVE-POINTER.LISP).  A confined pointer has (X, Y)
clamped into its region before the motion goes out, so the client's cursor stops
at the edge instead of leaving it.  With no active constraint, or after the
motion, the surface's constraints are re-evaluated at the new position: moving
into a constraint's region is what activates a constraint that was only
requested."
  (let ((surface (seat-pointer-focus seat)))
    (unless surface
      (return-from send-pointer-motion nil))
    (let ((constraint (active-pointer-constraint seat surface)))
      (when (and constraint (eq :lock (pointer-constraint-kind constraint)))
        ;; The lock is the protocol's "no motion events" state: the pointer's
        ;; position is frozen where the lock activated.
        (return-from send-pointer-motion t))
      (when (and constraint (eq :confine (pointer-constraint-kind constraint)))
        (multiple-value-setq (x y) (pointer-constraint-clamp-point constraint x y))))
    (setf (seat-pointer-x seat) x
          (seat-pointer-y seat) y)
    (dolist (pointer (seat-pointer-for-client seat (resource-client surface)))
      (when (eq surface (pointer-surface pointer))
        (wl-pointer.motion pointer time x y)
        (wl-pointer.frame pointer)))
    (when (surface-pointer-constraints surface)
      (update-pointer-constraints seat surface x y))
    t))

(defun send-pointer-button (seat button state &key (time (seat-time)))
  "Deliver a pointer button press or release to the focused client.

BUTTON is the evdev button code, STATE is :PRESSED or :RELEASED, and TIME
defaults to SEAT-TIME.  Returns the serial of the event, suitable for a grab or
a click, or NIL when nothing has pointer focus.

The seat remembers which buttons are down: a grab started from a middle-button
drag must end on the middle button, and which button is down is state the seat
owns, not something a grab can infer from the event that started it."
  (let ((surface (seat-pointer-focus seat)))
    (unless surface
      (return-from send-pointer-button nil))
    (ecase state
      (:pressed (pushnew button (seat-pressed-buttons seat)))
      (:released (setf (seat-pressed-buttons seat)
                       (remove button (seat-pressed-buttons seat)))))
    (let ((serial (display-next-serial (seat-display seat))))
      (dolist (pointer (seat-pointer-for-client seat (resource-client surface)))
        (when (eq surface (pointer-surface pointer))
          (wl-pointer.button pointer serial time button
                             (if (eq state :pressed)
                                 +wl-pointer-button-state-pressed+
                                 +wl-pointer-button-state-released+))
          (wl-pointer.frame pointer)))
      serial)))

(defun pointer-axis-number (axis)
  "The wl_pointer axis value for AXIS, a keyword, or a number passed through."
  (case axis
    (:vertical +wl-pointer-axis-vertical-scroll+)
    (:horizontal +wl-pointer-axis-horizontal-scroll+)
    (t axis)))

(defun pointer-axis-source-number (source)
  "The wl_pointer.axis_source value for SOURCE.

SOURCE is one of the backend's own spellings (:SCROLL-WHEEL, :SCROLL-FINGER,
:SCROLL-CONTINUOUS) or the protocol's name (:WHEEL, :FINGER, :CONTINUOUS); a
value already numeric is passed through.  The default, :CONTINUOUS, is what a
caller that does not know the device means."
  (case source
    ((:wheel :scroll-wheel) +wl-pointer-axis-source-wheel+)
    ((:finger :scroll-finger) +wl-pointer-axis-source-finger+)
    ((:continuous :scroll-continuous) +wl-pointer-axis-source-continuous+)
    (t source)))

(defun send-pointer-axis (seat axis value &key (time (seat-time)) (source :continuous))
  "Deliver one axis event, with the version-5 framing, to the focused client.

AXIS is :VERTICAL or :HORIZONTAL, VALUE the scroll amount in surface units, TIME
defaults to SEAT-TIME, and SOURCE is the device's kind (:WHEEL, :FINGER or
:CONTINUOUS).  A v5 client hears axis_source, the axis, axis_discrete for a wheel
and then frame, in that order; a v4 client hears only the axis, because
SEND-EVENT skips an event newer than its resource.  A zero-valued finger or
continuous event is the end of a scroll sequence, so it becomes axis_stop rather
than an axis of zero.

Returns true when the seat has a pointer focus, and NIL when it has none."
  (let ((surface (seat-pointer-focus seat))
        (number (pointer-axis-number axis))
        ;; The backend's spelling is :SCROLL-WHEEL and the protocol's is :WHEEL;
        ;; both mean the same device, and only a wheel has discrete clicks.
        (wheel-p (member source '(:wheel :scroll-wheel))))
    (unless surface
      (return-from send-pointer-axis nil))
    (dolist (pointer (seat-pointer-for-client seat (resource-client surface)))
      (when (eq surface (pointer-surface pointer))
        (wl-pointer.axis-source pointer (pointer-axis-source-number source))
        (if (and (zerop value) (not wheel-p))
            (wl-pointer.axis-stop pointer time number)
            (progn
              (wl-pointer.axis pointer time number value)
              ;; A wheel reports its turn in degrees, and one click is 15 of
              ;; them; a client that prefers discrete steps (kitty's GLFW does)
              ;; needs the click count to scroll the same distance as its peers.
              ;; A high-resolution wheel sends a fraction of a click, and a
              ;; discrete event of zero would make such a client prefer that
              ;; zero over the real continuous value: the event is omitted
              ;; instead, so the client falls back to the axis it was given.
              (when wheel-p
                (let ((clicks (round value 15)))
                  (when (plusp (abs clicks))
                    (wl-pointer.axis-discrete pointer number clicks))))))
        (wl-pointer.frame pointer)))
    t))

;;; ---------------------------------------------------------------------------
;;; wl_seat
;;; ---------------------------------------------------------------------------

(defmethod wl-seat.get-pointer ((binding seat-resource))
  "Create a wl_pointer for the binding's client and return it.

Signals a protocol error (+WL-SEAT-ERROR-MISSING-CAPABILITY+) when the seat's
current capability bitmask lacks the pointer bit.  The new pointer takes the
binding's version -- a client that bound the seat at v4 gets a v4 pointer and no
frames -- and it is recorded on the binding.

When the seat already has a pointer focus and that surface belongs to the same
client, the pointer receives enter at once with the seat's recorded position: a
fresh pointer should not have to wait for the next motion to learn where it is.
Object ids mean nothing across connections, so no enter is sent for another
client's surface -- that would name whatever now holds the id in the new
client's table (weston-terminal's shm pool, in the failure that put this guard
here).  Until an enter arrives the pointer is simply blank."
  (let* ((seat (seat-resource-seat binding))
         (client (resource-client binding)))
    (unless (logtest +wl-seat-capability-pointer+ (seat-capabilities seat))
      (protocol-error client (resource-id binding)
                      +wl-seat-error-missing-capability+
                      "this seat has never had the pointer capability"))
    (let ((pointer (allocate-resource client
                                      (resolve-interface "wl_pointer")
                                      ;; The client asks for the version its
                                      ;; seat has; a v4 seat means v4 children.
                                      :version (resource-version binding)
                                      :class 'pointer
                                      :destroy-function #'destroy-pointer)))
      (setf (pointer-seat pointer) seat)
      (push pointer (seat-resource-pointers binding))
      (log-message :debug "client ~D: wl_pointer ~D created"
                   (client-id client) (resource-id pointer))
      ;; Only a surface of *this* client can be named here: an object id means
      ;; nothing across connections.  The docstring records the failure that put
      ;; this guard here.
      (let ((focus (seat-pointer-focus seat)))
        (when (and focus (eq (resource-client focus) client))
          (let ((serial (display-next-serial (seat-display seat))))
            (wl-pointer.enter pointer serial
                              focus (seat-pointer-x seat) (seat-pointer-y seat))
            (wl-pointer.frame pointer)
            (setf (pointer-enter-serial pointer) serial
                  (pointer-surface pointer) focus))))
      pointer)))

(defmethod wl-seat.get-keyboard ((binding seat-resource))
  "Create a wl_keyboard, send it the keymap and repeat info, and return it.

Signals a protocol error (+WL-SEAT-ERROR-MISSING-CAPABILITY+) when the seat's
current capability bitmask lacks the keyboard bit.  The keyboard takes the
binding's version and is recorded on the binding; it then receives
wl_keyboard.keymap and repeat_info.

When the seat's keyboard focus is a surface of the same client, the keyboard
also receives enter straight away.  The rule is the one get-pointer follows: a
surface of another client is an id this client has never seen, so it is never
named."
  (let* ((seat (seat-resource-seat binding))
         (client (resource-client binding)))
    (unless (logtest +wl-seat-capability-keyboard+ (seat-capabilities seat))
      (protocol-error client (resource-id binding)
                      +wl-seat-error-missing-capability+
                      "this seat has never had the keyboard capability"))
    (let ((keyboard (allocate-resource client
                                       (resolve-interface "wl_keyboard")
                                       :version (resource-version binding)
                                       :class 'keyboard
                                       :destroy-function #'destroy-keyboard)))
      (setf (keyboard-seat keyboard) seat)
      (push keyboard (seat-resource-keyboards binding))
      (log-message :debug "client ~D: wl_keyboard ~D created"
                   (client-id client) (resource-id keyboard))
      (send-keymap keyboard)
      ;; The same rule as the pointer above: a keyboard enter names a surface,
      ;; and a surface of another client is an id this client has never seen.
      (let ((focus (seat-keyboard-focus seat)))
        (when (and focus (eq (resource-client focus) client))
          (send-keyboard-enter keyboard focus
                               (display-next-serial (seat-display seat)))))
      keyboard)))

(defmethod wl-seat.get-touch ((binding seat-resource))
  "Create a wl_touch for the binding's client and return it.

Signals a protocol error (+WL-SEAT-ERROR-MISSING-CAPABILITY+) when the seat's
current capability bitmask lacks the touch bit.  The object takes the binding's
version and is recorded on the binding.

No compositor advertises the touch capability yet and no backend injects touch
events, so this object receives nothing; it exists so that a client asking for
one is answered rather than refused.  See the TOUCH class docstring."
  (let* ((seat (seat-resource-seat binding))
         (client (resource-client binding)))
    (unless (logtest +wl-seat-capability-touch+ (seat-capabilities seat))
      (protocol-error client (resource-id binding)
                      +wl-seat-error-missing-capability+
                      "this seat has never had the touch capability"))
    (let ((touch (allocate-resource client
                                    (resolve-interface "wl_touch")
                                    :version (resource-version binding)
                                    :class 'touch
                                    :destroy-function #'destroy-touch)))
      (setf (touch-seat touch) seat)
      (push touch (seat-resource-touches binding))
      (log-message :debug "client ~D: wl_touch ~D created"
                   (client-id client) (resource-id touch))
      touch)))

(defmethod wl-seat.release ((binding seat-resource))
  "The client released its wl_seat (version 5): destroy the binding."
  (destroy-resource binding))

(defun destroy-seat-resource (binding)
  "A client's wl_seat is gone: its pointer/keyboard/touch objects die with it.

BINDING is removed from the seat's binding list.  The seat itself outlives every
binding, so its focus and modifier state are untouched."
  (let ((seat (seat-resource-seat binding)))
    (when seat
      (setf (seat-bindings seat) (remove binding (seat-bindings seat))))))

;;; ---------------------------------------------------------------------------
;;; wl_pointer
;;; ---------------------------------------------------------------------------

(defmethod wl-pointer.set-cursor ((pointer pointer) serial surface hotspot-x hotspot-y)
  "Record the cursor image and announce it through SEAT-CURSOR-CHANGED.

SURFACE is the surface holding the pointer image, or NIL when the client hides
the cursor.  SERIAL is the request's serial, kept for cursor animation and as
proof that the client received the enter that invited the request.  HOTSPOT-X
and HOTSPOT-Y are the image's hot spot in surface-local coordinates.  Returns
NIL.

A surface that already carries a shell role is refused with
+WL-POINTER-ERROR-ROLE+.  Otherwise the image and its hot spot are recorded and
this layer draws nothing: a transport-only server has no cursor to draw.  The
announcement exists because this request is the only place a surface is named
as the pointer's image, and such a surface must never be composited as if it
were a window."
  (when (and surface (surface-shell-surface surface))
    (protocol-error (resource-client pointer) (resource-id pointer)
                    +wl-pointer-error-role+
                    "cursor surface ~D already has the ~(~A~) role"
                    (resource-id surface)
                    (xdg-surface-role-name (surface-shell-surface surface))))
  (setf (pointer-cursor-surface pointer) surface
        (pointer-cursor-hotspot-x pointer) hotspot-x
        (pointer-cursor-hotspot-y pointer) hotspot-y
        (pointer-cursor-serial pointer) serial)
  ;; A surface and a named shape are two answers to the same question, so naming
  ;; one withdraws the other.  The announcement is for a compositor that draws the
  ;; shape and has to go back to the client's surface.
  (when (pointer-cursor-shape pointer)
    (setf (pointer-cursor-shape pointer) nil))
  (pointer-cursor-shape-changed pointer nil)
  (seat-cursor-changed (pointer-seat pointer) pointer surface)
  (log-message :debug "client ~D: cursor ~:[hidden~;surface ~D at ~D,~D~] (serial ~D)"
               (client-id (resource-client pointer))
               surface (if surface (resource-id surface) 0) hotspot-x hotspot-y serial)
  nil)

(defmethod wl-pointer.release ((pointer pointer))
  (destroy-resource pointer))

(defun destroy-pointer (pointer)
  "Drop POINTER from every binding's list.

The seat keeps its focus: another pointer of the same client, or the client's
next pointer, still belongs to the focused surface.  The pointer's surface slot
is cleared."
  (log-message :debug "client ~D: wl_pointer ~D released"
               (client-id (resource-client pointer)) (resource-id pointer))
  (dolist (binding (seat-bindings (pointer-seat pointer)))
    (setf (seat-resource-pointers binding)
          (remove pointer (seat-resource-pointers binding))))
  ;; The cursor-shape devices made for this pointer become inert; their ids stay
  ;; legal so the client can still destroy them.
  (dolist (device (pointer-cursor-shape-devices pointer))
    (setf (wp-cursor-shape-device-v1-pointer device) nil))
  (setf (pointer-cursor-shape-devices pointer) nil
        (pointer-surface pointer) nil
        (pointer-cursor-surface pointer) nil
        (pointer-cursor-shape pointer) nil)
  ;; Constraints, relative pointers and gesture objects made for this pointer
  ;; have nothing left to constrain, describe or follow; they become inert but
  ;; stay destroyable.
  (forget-pointer-pointer-constraints pointer)
  (forget-pointer-relative-pointers pointer)
  (forget-pointer-pointer-gestures pointer))

;;; ---------------------------------------------------------------------------
;;; wl_keyboard
;;; ---------------------------------------------------------------------------

(defmethod wl-keyboard.release ((keyboard keyboard))
  (destroy-resource keyboard))

(defun destroy-keyboard (keyboard)
  "Drop KEYBOARD from every binding's list.

The seat keeps its focus: another keyboard of the same client, or the client's
next keyboard, still belongs to the focused surface."
  (let ((seat (keyboard-seat keyboard)))
    (when seat
      (dolist (binding (seat-bindings seat))
        (setf (seat-resource-keyboards binding)
              (remove keyboard (seat-resource-keyboards binding))))))
  (setf (keyboard-surface keyboard) nil))

;;; ---------------------------------------------------------------------------
;;; wl_touch
;;; ---------------------------------------------------------------------------

(defmethod wl-touch.release ((touch touch))
  (destroy-resource touch))

(defun destroy-touch (touch)
  (let ((seat (touch-seat touch)))
    (when seat
      (dolist (candidate (seat-bindings seat))
        (setf (seat-resource-touches candidate)
              (remove touch (seat-resource-touches candidate))))))
  nil)
