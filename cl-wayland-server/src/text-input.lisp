;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; text-input version 3 on the server side: zwp_text_input_manager_v3 and
;;;; zwp_text_input_v3.
;;;;
;;;; This is the application half of an input method.  A client creates one
;;;; text-input object per seat, learns through enter and leave when its surface
;;;; has keyboard focus, and commits the state of its focused text field --
;;;; enabled, surrounding text, content type, cursor rectangle -- in one atomic
;;;; request.  The compositor and its input method answer with preedit_string,
;;;; commit_string and delete_surrounding_text, flushed by done carrying the
;;;; number of the client's commit requests.
;;;;
;;;; What lives here is that state machine: the double-buffered pending and
;;;; current state, focus following the seat's keyboard focus, the commit count
;;;; that done echoes, and the version-2 additions (actions, language, preedit
;;;; hints, the panel show/hide hints, and the two-stage cursor rectangle whose
;;;; committed value is applied on the focused surface's next commit).  The
;;;; bridge that connects a committed text input to an input method client is
;;;; the framework's, because which client is the input method is compositor
;;;; policy; the hooks at the bottom are where it observes commits and focus.

(in-package #:wayland.server)

(defconstant +text-input-version+ 2
  "The newest zwp_text_input_v3 version implemented.

Version 2 added actions, language and preedit hints, the available-actions
request, the input panel show/hide hints, and the two-stage cursor rectangle;
every request and event of version 2 is implemented here.")

;;; ---------------------------------------------------------------------------
;;; The global and the manager
;;; ---------------------------------------------------------------------------

(defun add-text-input-manager-global
    (display &key (version +text-input-version+))
  "Register zwp_text_input_manager_v3 on DISPLAY and return the GLOBAL.

VERSION is the version advertised, two.  Binding the global lets a client make
one text-input object per seat; the global carries no initial events."
  (add-global display
              :interface "zwp_text_input_manager_v3"
              :version version
              :resource-class 'zwp-text-input-manager-v3))

(defmethod zwp-text-input-manager-v3.destroy ((manager zwp-text-input-manager-v3))
  "Destroy MANAGER; the text-input objects it made stay alive.

Each object drops its pointer to the manager because the manager's id is gone.
The objects keep receiving focus events and committing state until their client
destroys them or the session ends."
  (dolist (object (zwp-text-input-manager-v3-objects manager))
    (when (eq (text-input-manager object) manager)
      (setf (text-input-manager object) nil)))
  (setf (zwp-text-input-manager-v3-objects manager) nil)
  (destroy-resource manager))

;;; ---------------------------------------------------------------------------
;;; The state machine's small helpers
;;; ---------------------------------------------------------------------------

(defun text-input-reset-pending (object)
  "Reset OBJECT's pending state to the protocol's initial values and return it.

Does not touch pending-enabled-p or the commit count: enable and disable decide
whether the pending state is enabled, and the commit count is the object's
lifetime count."
  (setf (text-input-pending-surrounding-text object) nil
        (text-input-pending-surrounding-cursor object) 0
        (text-input-pending-surrounding-anchor object) 0
        (text-input-pending-change-cause object) 0
        (text-input-pending-content-hint object) 0
        (text-input-pending-content-purpose object) 0
        (text-input-pending-cursor-rect object) (list 0 0 0 0)
        (text-input-pending-available-actions object) nil)
  object)

(defun text-input-reset-current (object)
  "Reset OBJECT's current and applied state to the initial values; return it.

This is the invalidation after enter, leave or a committed disable: the
compositor must no longer read a surrounding text, content type or cursor
rectangle from the previous focus.  Pending state is reset alongside it by the
caller so a later enable starts clean."
  (setf (text-input-current-enabled-p object) nil
        (text-input-current-surrounding-text object) nil
        (text-input-current-surrounding-cursor object) 0
        (text-input-current-surrounding-anchor object) 0
        (text-input-current-change-cause object) 0
        (text-input-current-content-hint object) 0
        (text-input-current-content-purpose object) 0
        (text-input-current-available-actions object) nil
        (text-input-committed-cursor-rect object) (list 0 0 0 0)
        (text-input-applied-cursor-rect object) (list 0 0 0 0))
  object)

(defun text-input-reset-all (object)
  "Invalidate both pending and current state on OBJECT and return it.

Used when focus enters or leaves: the protocol says every state field is
invalidated at an enter event, and a leave clears the current surface.  The
object's identity, seat, manager and commit count survive."
  (setf (text-input-pending-enabled-p object) nil
        (text-input-pending-enable-request-p object) nil)
  (text-input-reset-pending object)
  (text-input-reset-current object)
  object)

(defun text-input-live-p (object)
  "True when OBJECT has keyboard focus and may process state requests.

After leave the protocol says requests from a text input are ignored until the
next enter; this predicate is that rule in one place, so destroy can stay legal
without every state request repeating it."
  (and (not (resource-destroyed-p object))
       (text-input-surface object)
       t))

(defun text-input-enabled-on-seat-p (seat except)
  "True when a text input on SEAT other than EXCEPT is currently enabled.

The protocol allows only one enabled text input per seat, and an enable request
from another must be ignored.  Walking the seat's list is cheap: it holds the
live text inputs of every client bound to that seat, usually one or two."
  (loop for object in (seat-text-inputs seat)
        thereis (and (not (eq object except))
                     (not (resource-destroyed-p object))
                     (text-input-current-enabled-p object))))

;;; ---------------------------------------------------------------------------
;;; Focus: enter and leave follow the seat's keyboard focus
;;; ---------------------------------------------------------------------------

(defun text-input-give-focus (object surface)
  "Give text-input OBJECT keyboard focus on SURFACE and tell its client.

SURFACE is the seat's new keyboard-focus surface and belongs to OBJECT's
client.  The object becomes current for that surface, its state is invalidated
and its client receives enter.  TEXT-INPUT-FOCUS-NOTED lets a compositor's
input-method bridge react; returns OBJECT."
  (setf (text-input-surface object) surface)
  (pushnew object (surface-text-inputs surface))
  (text-input-reset-all object)
  (zwp-text-input-v3.enter object surface)
  (log-message :debug "client ~D: text input ~D entered surface ~D"
               (client-id (resource-client object)) (resource-id object)
               (resource-id surface))
  (text-input-focus-noted object surface)
  object)

(defun text-input-drop-focus (object surface)
  "Take keyboard focus away from text-input OBJECT on SURFACE and tell its client.

OBJECT's state is invalidated before TEXT-INPUT-FOCUS-NOTED runs, so a bridge
that deactivates an input-method context sees the same cleared state the client
does.  Returns OBJECT."
  (setf (surface-text-inputs surface)
        (remove object (surface-text-inputs surface) :test #'eq)
        (text-input-surface object) nil)
  (text-input-reset-all object)
  (zwp-text-input-v3.leave object surface)
  (log-message :debug "client ~D: text input ~D left surface ~D"
               (client-id (resource-client object)) (resource-id object)
               (resource-id surface))
  (text-input-focus-noted object nil)
  object)

(defun text-input-focus-changed (seat old-surface new-surface)
  "Move the text-input focus of SEAT from OLD-SURFACE to NEW-SURFACE.

Called by SET-KEYBOARD-FOCUS after the keyboard's own leave and enter events.
Every text input on the seat whose current surface is OLD-SURFACE hears leave,
and every text input of the client that owns NEW-SURFACE hears enter, because
the protocol requires multiple text-input objects of one client to receive the
same focus events.  State is invalidated on both transitions.  Returns the
number of text-input objects whose focus changed."
  (let ((changed 0))
    (when old-surface
      (dolist (object (copy-list (seat-text-inputs seat)))
        (when (and (not (resource-destroyed-p object))
                   (eq (text-input-surface object) old-surface))
          (text-input-drop-focus object old-surface)
          (incf changed))))
    (when new-surface
      (let ((client (resource-client new-surface)))
        (dolist (object (copy-list (seat-text-inputs seat)))
          (when (and (not (resource-destroyed-p object))
                     (eq (resource-client object) client))
            (text-input-give-focus object new-surface)
            (incf changed)))))
    changed))

(defun text-input-surface-committed (surface)
  "Apply committed cursor rectangles for SURFACE's focused text inputs.

Called from WL-SURFACE.COMMIT after the surface's other committed state is
current.  Text-input version 2 deliberately delays a committed cursor rectangle
until the application commits its surface, so the input method popup and the
text it accompanies become ready in the same frame.  Returns the number of
text-input objects whose applied rectangle changed."
  (let ((applied 0))
    (dolist (object (copy-list (surface-text-inputs surface)))
      (unless (resource-destroyed-p object)
        (when (eq (text-input-surface object) surface)
          (let ((committed (text-input-committed-cursor-rect object)))
            (unless (equal committed (text-input-applied-cursor-rect object))
              (setf (text-input-applied-cursor-rect object) (copy-list committed))
              (incf applied))))))
    applied))

;;; ---------------------------------------------------------------------------
;;; The text-input object
;;; ---------------------------------------------------------------------------

(defmethod zwp-text-input-v3.destroy ((object zwp-text-input-v3))
  "Destroy OBJECT; its client stops hearing focus and state events at once."
  (destroy-resource object))

(defun destroy-text-input (object)
  "OBJECT's id is gone: unlink it from its manager, seat and surface.

TEXT-INPUT-GONE runs first, while the object still knows its seat and surface,
so a compositor can tear down an input-method context linked to it.  Returns
NIL."
  (text-input-gone object)
  (let ((manager (text-input-manager object)))
    (when manager
      (setf (zwp-text-input-manager-v3-objects manager)
            (remove object (zwp-text-input-manager-v3-objects manager)
                    :test #'eq)
            (text-input-manager object) nil)))
  (let ((seat (text-input-seat object)))
    (when seat
      (setf (seat-text-inputs seat)
            (remove object (seat-text-inputs seat) :test #'eq)
            (text-input-seat object) nil)))
  (let ((surface (text-input-surface object)))
    (when surface
      (setf (surface-text-inputs surface)
            (remove object (surface-text-inputs surface) :test #'eq)
            (text-input-surface object) nil)))
  (text-input-reset-all object)
  nil)

(defmethod zwp-text-input-manager-v3.get-text-input
    ((manager zwp-text-input-manager-v3) seat)
  "Create a zwp_text_input_v3 for SEAT and return it.

SEAT must be a wl_seat from MANAGER's connection, or the request is
invalid_object on the manager.  The new object joins its seat's text-input list;
if the seat's keyboard focus already belongs to this client it receives enter
immediately, because focus on its surface is a state it must not have to wait
for another focus move to learn."
  (let ((client (resource-client manager)))
    (unless (and (typep seat 'seat-resource)
                 (eq client (resource-client seat)))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "get_text_input needs a wl_seat from this connection"))
    (let* ((seat-state (seat-resource-seat seat))
           (object (allocate-resource
                    client
                    (resolve-interface "zwp_text_input_v3")
                    :version (resource-version manager)
                    :class 'zwp-text-input-v3
                    :destroy-function #'destroy-text-input)))
      (setf (text-input-manager object) manager
            (text-input-seat object) seat-state)
      (push object (seat-text-inputs seat-state))
      (setf (zwp-text-input-manager-v3-objects manager)
            (append (zwp-text-input-manager-v3-objects manager) (list object)))
      (let ((focus (seat-keyboard-focus seat-state)))
        (when (and focus (eq client (resource-client focus)))
          (text-input-give-focus object focus)))
      (log-message :debug "client ~D: text input ~D for seat ~A"
                   (client-id client) (resource-id object)
                   (seat-name seat-state))
      object)))

(defmethod zwp-text-input-v3.enable ((object zwp-text-input-v3))
  "Request that OBJECT's text input be enabled; takes effect at commit.

Ignored while the object has no focused surface, and ignored when another text
input on the same seat is already enabled.  Otherwise the previous pending state
is reset, as the protocol requires of enable, and pending-enabled is set for the
next commit.  Returns OBJECT, or NIL when the request was ignored."
  (unless (text-input-live-p object)
    (return-from zwp-text-input-v3.enable nil))
  (when (text-input-enabled-on-seat-p (text-input-seat object) object)
    (log-message :debug "client ~D: text input ~D enable ignored, another is enabled"
                 (client-id (resource-client object)) (resource-id object))
    (return-from zwp-text-input-v3.enable nil))
  (text-input-reset-pending object)
  (setf (text-input-pending-enabled-p object) t
        (text-input-pending-enable-request-p object) t)
  object)

(defmethod zwp-text-input-v3.disable ((object zwp-text-input-v3))
  "Request that OBJECT's text input be disabled at the next commit.

Ignored without focus.  Resets the pending state, as the protocol says a
disable invalidates its state, and leaves the current enabled state to be
replaced at commit.  Returns OBJECT."
  (unless (text-input-live-p object)
    (return-from zwp-text-input-v3.disable nil))
  (text-input-reset-pending object)
  (setf (text-input-pending-enabled-p object) nil
        (text-input-pending-enable-request-p object) t)
  object)

(defmethod zwp-text-input-v3.set-surrounding-text
    ((object zwp-text-input-v3) text cursor anchor)
  "Stage surrounding TEXT and its byte CURSOR and ANCHOR for the next commit.

CURSOR and ANCHOR are signed in the protocol and kept as received; a negative
value is passed through for the compositor to interpret.  Returns OBJECT."
  (when (text-input-live-p object)
    (setf (text-input-pending-surrounding-text object) text
          (text-input-pending-surrounding-cursor object) cursor
          (text-input-pending-surrounding-anchor object) anchor))
  object)

(defmethod zwp-text-input-v3.set-text-change-cause
    ((object zwp-text-input-v3) cause)
  "Stage CAUSE for the next commit; it resets to input_method after commit.

Returns OBJECT."
  (when (text-input-live-p object)
    (setf (text-input-pending-change-cause object) cause))
  object)

(defmethod zwp-text-input-v3.set-content-type
    ((object zwp-text-input-v3) hint purpose)
  "Stage the content HINT bitmask and PURPOSE for the next commit.

Returns OBJECT."
  (when (text-input-live-p object)
    (setf (text-input-pending-content-hint object) hint
          (text-input-pending-content-purpose object) purpose))
  object)

(defmethod zwp-text-input-v3.set-cursor-rectangle
    ((object zwp-text-input-v3) x y width height)
  "Stage the cursor rectangle (X, Y, WIDTH, HEIGHT) for the next commit.

At version 2 a commit moves it to the committed rectangle and the focused
surface's next commit applies it; a version-1 client's commit applies it
directly.  Returns OBJECT."
  (when (text-input-live-p object)
    (setf (text-input-pending-cursor-rect object) (list x y width height)))
  object)

(defun available-actions-from-wire (object octets)
  "Parse and validate OCTETS from set_available_actions, returning a list of u32s.

Wayland's array is a little-endian u32 vector for this request.  The protocol
rejects the `none' action and any repeated action with invalid_action; an
unknown value is rejected the same way because it names no action the protocol
defines.  A malformed length is also invalid_action: there is no other error the
object can report.  Signals a protocol error through PROTOCOL-ERROR on OBJECT."
  (let* ((client (resource-client object))
         (length (if octets (length octets) 0)))
    (unless (zerop (mod length 4))
      (protocol-error client (resource-id object)
                      +zwp-text-input-v3-error-invalid-action+
                      "available_actions is ~D bytes, not a u32 vector"
                      length))
    (let ((actions '()))
      (loop for position from 0 below length by 4
            for value = (+ (aref octets position)
                           (ash (aref octets (+ position 1)) 8)
                           (ash (aref octets (+ position 2)) 16)
                           (ash (aref octets (+ position 3)) 24))
            do (cond
                 ((zerop value)
                  (protocol-error client (resource-id object)
                                  +zwp-text-input-v3-error-invalid-action+
                                  "available_actions contains the none action"))
                 ((> value 1)
                  (protocol-error client (resource-id object)
                                  +zwp-text-input-v3-error-invalid-action+
                                  "action ~D is not defined by the protocol" value))
                 ((member value actions)
                  (protocol-error client (resource-id object)
                                  +zwp-text-input-v3-error-invalid-action+
                                  "action ~D appears more than once" value))
                 (t (push value actions))))
      (nreverse actions))))

(defmethod zwp-text-input-v3.set-available-actions
    ((object zwp-text-input-v3) available-actions)
  "Stage AVAILABLE-ACTIONS for the next commit, validating it now.

AVAILABLE-ACTIONS is the wire octet vector of little-endian u32 action values.
Validation happens at the request, as the protocol requires the error there
rather than at commit.  Returns OBJECT."
  (when (text-input-live-p object)
    (setf (text-input-pending-available-actions object)
          (available-actions-from-wire object available-actions)))
  object)

(defmethod zwp-text-input-v3.show-input-panel ((object zwp-text-input-v3))
  "Record that the client asks for an input panel; repeated calls are ignored.

The hint is not double-buffered and no state event answers it.  TEXT-INPUT-PANEL-
REQUESTED is called only when the value changes.  Returns OBJECT."
  (when (and (text-input-live-p object)
             (not (text-input-panel-shown-p object)))
    (setf (text-input-panel-shown-p object) t)
    (text-input-panel-requested object t))
  object)

(defmethod zwp-text-input-v3.hide-input-panel ((object zwp-text-input-v3))
  "Record that the client asks for the input panel to hide; repeated calls are
ignored.  Calls TEXT-INPUT-PANEL-REQUESTED only when the value changes.
Returns OBJECT."
  (when (and (text-input-live-p object)
             (text-input-panel-shown-p object))
    (setf (text-input-panel-shown-p object) nil)
    (text-input-panel-requested object nil))
  object)

(defmethod zwp-text-input-v3.commit ((object zwp-text-input-v3))
  "Apply OBJECT's pending state atomically and send done with the commit serial.

Every commit request while the object has focus counts, even one that changes
nothing, because done's serial is the number of commit requests issued on the
object.  An enable that races another enabled text input on the seat is ignored
here too: the client's enable request was legal when it was sent, but the other
commit may have won in between.  After commit the change cause resets to
input_method as the protocol requires; the other pending fields stay as set
until the next enable, disable or focus change.  Returns OBJECT."
  (unless (text-input-live-p object)
    (return-from zwp-text-input-v3.commit nil))
  (let ((seat (text-input-seat object))
        (enable-request-p (text-input-pending-enable-request-p object)))
    (incf (text-input-commit-count object))
    (setf (text-input-pending-enable-request-p object) nil)
    ;; A committed enable or disable invalidates the two cursor-rectangle stages
    ;; at version 2, whether or not the enabled value actually changed.
    (when enable-request-p
      (setf (text-input-committed-cursor-rect object) (list 0 0 0 0)
            (text-input-applied-cursor-rect object) (list 0 0 0 0)))
    (let ((enabled (and (text-input-pending-enabled-p object)
                        (not (text-input-enabled-on-seat-p seat object)))))
      (when (and (text-input-pending-enabled-p object) (not enabled))
        ;; The enable request is ignored; clear the pending bit so a later
        ;; commit after the other text input disables does not wake it up.
        (setf (text-input-pending-enabled-p object) nil))
      (setf (text-input-current-enabled-p object) enabled))
    (setf (text-input-current-surrounding-text object)
          (text-input-pending-surrounding-text object)
          (text-input-current-surrounding-cursor object)
          (text-input-pending-surrounding-cursor object)
          (text-input-current-surrounding-anchor object)
          (text-input-pending-surrounding-anchor object)
          (text-input-current-change-cause object)
          (text-input-pending-change-cause object)
          (text-input-current-content-hint object)
          (text-input-pending-content-hint object)
          (text-input-current-content-purpose object)
          (text-input-pending-content-purpose object)
          (text-input-current-available-actions object)
          (text-input-pending-available-actions object))
    (if (>= (resource-version object) 2)
        (setf (text-input-committed-cursor-rect object)
              (copy-list (text-input-pending-cursor-rect object)))
        (setf (text-input-applied-cursor-rect object)
              (copy-list (text-input-pending-cursor-rect object))))
    ;; The cause is single-shot: it describes the change that led to this
    ;; commit, and the next commit without a new request is back to input_method.
    (setf (text-input-pending-change-cause object) 0)
    (zwp-text-input-v3.done object (text-input-commit-count object))
    (text-input-committed object)
    (log-message :debug
                 "client ~D: text input ~D commit ~D (enabled ~:[no~;yes~])"
                 (client-id (resource-client object)) (resource-id object)
                 (text-input-commit-count object)
                 (text-input-current-enabled-p object))
    object))

(defun text-input-cursor-rectangle (object)
  "OBJECT's applied cursor rectangle as (X Y WIDTH HEIGHT).

Version 2 delays application to the focused surface's next commit; version 1
applies it at the text-input commit.  Returns the initial (0 0 0 0) when no
rectangle has been applied."
  (copy-list (text-input-applied-cursor-rect object)))

(defun text-input-focused-enabled (seat)
  "The text input on SEAT whose surface has focus and that is enabled, or NIL.

There is at most one enabled text input per seat; a compositor's input-method
bridge asks this to decide whether an input method context should be active."
  (let ((focus (seat-keyboard-focus seat)))
    (and focus
         (find-if (lambda (object)
                    (and (not (resource-destroyed-p object))
                         (eq (text-input-surface object) focus)
                         (text-input-current-enabled-p object)))
                  (seat-text-inputs seat)))))

;;; ---------------------------------------------------------------------------
;;; Sending text-input events
;;; ---------------------------------------------------------------------------

(defun send-text-input-preedit-string (object text cursor-begin cursor-end)
  "Send preedit_string to OBJECT with TEXT and byte offsets CURSOR-BEGIN/-END.

TEXT may be NIL for the protocol's null string; -1 for both offsets hides the
cursor.  The event is double-buffered by the client until a done event.  Returns
OBJECT."
  (zwp-text-input-v3.preedit-string object text cursor-begin cursor-end)
  object)

(defun send-text-input-commit-string (object text)
  "Send commit_string to OBJECT with TEXT, which may be NIL for a null string.

The event is double-buffered by the client until a done event.  Returns OBJECT."
  (zwp-text-input-v3.commit-string object text)
  object)

(defun send-text-input-delete-surrounding-text
    (object before-length after-length)
  "Send delete_surrounding_text to OBJECT with BOTH byte lengths.

The client applies it after replacing any pending preedit and before inserting a
pending commit string when the done event arrives.  Returns OBJECT."
  (zwp-text-input-v3.delete-surrounding-text object before-length after-length)
  object)

(defun send-text-input-done (object)
  "Send done to OBJECT carrying its current commit count.

A compositor sends the text events it produced in response to one commit and
then calls this; the serial is the object's latest committed state, so a client
can tell a matching done from a stale one.  Returns OBJECT."
  (zwp-text-input-v3.done object (text-input-commit-count object))
  object)

(defun send-text-input-action (object action serial)
  "Send action to OBJECT with ACTION and SERIAL, double-buffered until done.

ACTION is 0 (none) or 1 (submit); the action is applied by the client with the
rest of the done batch.  Returns OBJECT."
  (zwp-text-input-v3.action object action serial)
  object)

(defun send-text-input-language (object language)
  "Send language to OBJECT with the input method's BCP 47 LANGUAGE tag.

An empty string resets the known language to the default unknown state.  Returns
OBJECT."
  (zwp-text-input-v3.language object language)
  object)

(defun send-text-input-preedit-hint (object start end hint)
  "Send preedit_hint to OBJECT covering byte START..END with HINT.

A compositor sends it in the same commit batch as the preedit_string it
describes; it is double-buffered until done.  Returns OBJECT."
  (zwp-text-input-v3.preedit-hint object start end hint)
  object)

;;; ---------------------------------------------------------------------------
;;; Hooks a compositor's input-method bridge specialises
;;; ---------------------------------------------------------------------------

(defgeneric text-input-committed (object)
  (:documentation
   "OBJECT has just committed its state; a compositor may update its input method.

Called after the done event has been queued.  The bridge reads the current
accessors to decide whether the text input became enabled, changed its
surrounding text or content type, or disabled, and activates, updates or
deactivates its input-method context.  The default does nothing.")
  (:method (object)
    (declare (ignore object))
    nil))

(defgeneric text-input-focus-noted (object surface)
  (:documentation
   "OBJECT's focused SURFACE changed, or is NIL after leave.

Called after the enter or leave event has been sent and the object's state has
been invalidated, so a bridge that deactivates an input-method context on leave
sees the same cleared state the client does.  The default does nothing.")
  (:method (object surface)
    (declare (ignore object surface))
    nil))

(defgeneric text-input-gone (object)
  (:documentation
   "OBJECT is about to be destroyed.

Called from its destroy function while its seat and surface are still known, so
a compositor can deactivate or forget an input-method context linked to it.  The
default does nothing.")
  (:method (object)
    (declare (ignore object))
    nil))

(defgeneric text-input-panel-requested (object shown-p)
  (:documentation
   "OBJECT's client asked to SHOWED-P (true) or hide its input panel.

The request is a hint from the text input and repeated identical hints are not
forwarded.  The default does nothing.")
  (:method (object shown-p)
    (declare (ignore object shown-p))
    nil))
