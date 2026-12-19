;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; input-method version 1 on the server side: zwp_input_method_v1,
;;;; zwp_input_method_context_v1, zwp_input_panel_v1 and
;;;; zwp_input_panel_surface_v1.
;;;;
;;;; This is the input method's half of the two-protocol conversation.  There is
;;;; no manager request in input-method-unstable-v1: a client binds the
;;;; zwp_input_method_v1 global directly, and the compositor activates a
;;;; context object on it when a text input enables.  The context carries the
;;;; state the input method needs -- surrounding text, content type, resets and
;;;; the serial of the text input state it has seen -- and carries back the
;;;; input method's answers: commit strings, preedit strings, styling, deletion
;;;; and cursor moves.  It has no knowledge of text-input-v3 here; the compositor
;;;; (the framework's input-method bridge) links a context to the text-input it
;;;; was activated for and translates between the two protocols.
;;;;
;;;; The panel interfaces are the on-screen keyboard's surfaces: a client asks
;;;; for a panel object for a wl_surface and declares it a toplevel keyboard at
;;;; an output and position, or an overlay panel near the cursor.  The state is
;;;; kept here and the placement policy is a compositor hook.
;;;;
;;;; Like the other protocol modules, the file owns objects, lifetimes, argument
;;;; validation, serials and hooks; the defaults do nothing so a server with no
;;;; input method still speaks the protocol without claiming a policy it lacks.

(in-package #:wayland.server)

(defconstant +input-method-version+ 1
  "The only zwp_input_method_v1 version there has been.")

;;; ---------------------------------------------------------------------------
;;; The hooks a compositor's input method bridge specialises
;;; ---------------------------------------------------------------------------

(defgeneric input-method-commit-string (context serial text)
  (:documentation
   "The input method asked for TEXT to be committed to the text input.

SERIAL is the commit_state serial the input method believes is current; the
bridge checks it against INPUT-METHOD-CONTEXT-SERIAL before applying anything.
The default logs and does nothing.")
  (:method (context serial text)
    (declare (ignore serial text))
    (log-message :debug "input method context ~D: commit_string ignored (no bridge)"
                 (resource-id context))
    nil))

(defgeneric input-method-preedit-string (context serial text commit)
  (:documentation
   "The input method sent a preedit string TEXT and a reset COMMIT string.

SERIAL is the input method's known state serial.  The default logs and does
nothing.")
  (:method (context serial text commit)
    (declare (ignore serial text commit))
    (log-message :debug "input method context ~D: preedit_string ignored (no bridge)"
                 (resource-id context))
    nil))

(defgeneric input-method-preedit-styling (context index length style)
  (:documentation
   "The input method styled LENGTH bytes from INDEX of the preedit with STYLE.

The request is recorded on the context for the next preedit_string; the default
also logs it.")
  (:method (context index length style)
    (declare (ignore context index length style))
    nil))

(defgeneric input-method-preedit-cursor (context index)
  (:documentation
   "The input method placed the preedit cursor at byte INDEX (-1 hides it).

The request is recorded on the context for the next preedit_string; the default
also logs it.")
  (:method (context index)
    (declare (ignore context index))
    nil))

(defgeneric input-method-delete-surrounding-text (context index length)
  (:documentation
   "The input method asked to delete LENGTH bytes from INDEX of surrounding text.

Applied after the next commit_string as the protocol describes; the request is
stored on the context for that commit.  The default does nothing further.")
  (:method (context index length)
    (declare (ignore context index length))
    nil))

(defgeneric input-method-cursor-position (context index anchor)
  (:documentation
   "The input method moved the cursor and selection anchor after commit.

Applied after the next commit_string; the request is stored on the context.
The default does nothing further.")
  (:method (context index anchor)
    (declare (ignore context index anchor))
    nil))

(defgeneric input-method-modifiers-map (context map)
  (:documentation
   "The input method sent its modifier map as the wire array MAP.

The default logs and does nothing.")
  (:method (context map)
    (declare (ignore map))
    (log-message :debug "input method context ~D: modifiers_map ignored"
                 (resource-id context))
    nil))

(defgeneric input-method-keysym
    (context serial time sym state modifiers)
  (:documentation
   "The input method generated a key event for the text input.

SYM is an XKB keysym and STATE a wl_keyboard key_state; MODIFIERS is a mask in
the map the input method sent.  The default logs and does nothing.")
  (:method (context serial time sym state modifiers)
    (declare (ignore serial time sym state modifiers))
    (log-message :debug "input method context ~D: keysym ignored"
                 (resource-id context))
    nil))

(defgeneric input-method-grab-keyboard (context keyboard)
  (:documentation
   "The input method grabbed hardware KEYBOARD (a wl_keyboard resource).

CONTEXT records KEYBOARD so a compositor can route keys to it; the default does
nothing further.")
  (:method (context keyboard)
    (declare (ignore context keyboard))
    nil))

(defgeneric input-method-key (context serial time key state)
  (:documentation
   "The input method forwarded a key event to the text input.

KEY is a wl_keyboard key code and STATE a wl_keyboard key_state.  The default
logs and does nothing.")
  (:method (context serial time key state)
    (declare (ignore serial time key state))
    (log-message :debug "input method context ~D: key ignored"
                 (resource-id context))
    nil))

(defgeneric input-method-modifiers
    (context serial depressed latched locked group)
  (:documentation
   "The input method forwarded a modifiers event to the text input.

The default logs and does nothing.")
  (:method (context serial depressed latched locked group)
    (declare (ignore serial depressed latched locked group))
    (log-message :debug "input method context ~D: modifiers ignored"
                 (resource-id context))
    nil))

(defgeneric input-method-language (context serial language)
  (:documentation
   "The input method announced LANGUAGE for the text input.

The default logs and does nothing.")
  (:method (context serial language)
    (declare (ignore serial language))
    (log-message :debug "input method context ~D: language ignored"
                 (resource-id context))
    nil))

(defgeneric input-method-text-direction (context serial direction)
  (:documentation
   "The input method announced text DIRECTION for the text input.

The default logs and does nothing.")
  (:method (context serial direction)
    (declare (ignore serial direction))
    (log-message :debug "input method context ~D: text_direction ignored"
                 (resource-id context))
    nil))

(defgeneric input-method-context-destroyed (context)
  (:documentation
   "CONTEXT is about to be destroyed.

A compositor's bridge unlinks the context from the text input it was activated
for and drops its own record.  The default does nothing.")
  (:method (context)
    (declare (ignore context))
    nil))

(defgeneric input-panel-surface-toplevel (panel-surface surface output position)
  (:documentation
   "PANEL-SURFACE's wl_surface SURFACE became a toplevel keyboard panel.

OUTPUT is the wl_output resource the client named and POSITION the protocol's
position enum (0 is center_bottom).  The default does nothing.")
  (:method (panel-surface surface output position)
    (declare (ignore panel-surface surface output position))
    nil))

(defgeneric input-panel-surface-overlay (panel-surface surface)
  (:documentation
   "PANEL-SURFACE's wl_surface SURFACE became an overlay input panel.

The default does nothing.")
  (:method (panel-surface surface)
    (declare (ignore panel-surface surface))
    nil))

;;; ---------------------------------------------------------------------------
;;; The input method global
;;; ---------------------------------------------------------------------------

(defun add-input-method-global
    (display &key (version +input-method-version+))
  "Register zwp_input_method_v1 on DISPLAY and return the GLOBAL.

VERSION is the version advertised, one.  There is no manager request in this
protocol: binding the global creates the client's input method object directly,
and the bind adds it to DISPLAY-INPUT-METHODS so a compositor's bridge can find
the live input methods.  The global carries no initial events."
  (add-global display
              :interface "zwp_input_method_v1"
              :version version
              :resource-class 'zwp-input-method-v1
              :bind (lambda (im)
                      (setf (resource-destroy-function im) #'destroy-input-method)
                      (setf (display-input-methods display)
                            (append (display-input-methods display) (list im))))))

(defun input-methods-on-display (display)
  "DISPLAY's live bound zwp_input_method_v1 objects, oldest first.

A disconnected client's input method object is dropped here; the resource table
does not remove the list entry, so pruning is what keeps a bridge from picking a
dead object.  Returns the live list, which is also stored on DISPLAY."
  (let ((live (remove-if #'resource-destroyed-p (display-input-methods display))))
    (setf (display-input-methods display) live)
    live))

(defun destroy-input-method (im)
  "IM's resource is going away: unlink its contexts and drop it from the display.

Returns NIL."
  (dolist (context (copy-list (zwp-input-method-v1-contexts im)))
    (when (eq (input-method-context-im context) im)
      (setf (input-method-context-im context) nil)))
  (setf (zwp-input-method-v1-contexts im) nil)
  (let ((display (client-display (resource-client im))))
    (when display
      (setf (display-input-methods display)
            (remove im (display-input-methods display) :test #'eq))))
  nil)

;;; ---------------------------------------------------------------------------
;;; Activating and deactivating contexts
;;; ---------------------------------------------------------------------------

(defun send-input-method-activate (im &key text-input)
  "Activate a zwp_input_method_context_v1 on IM and return the new context.

TEXT-INPUT, when given, is recorded on the context so the bridge that created it
can find the text-input object again through the context.  The context id is
from the server's range because the input method learns it from the activate
event; the event is sent before the caller sends any context state.  Returns NIL
if IM is gone."
  (when (or (null im) (resource-destroyed-p im))
    (return-from send-input-method-activate nil))
  (let* ((client (resource-client im))
         (context (make-resource
                   client
                   (allocate-server-id (client-objects client))
                   (resolve-interface "zwp_input_method_context_v1")
                   :version 1
                   :class 'zwp-input-method-context-v1
                   :destroy-function #'destroy-input-method-context)))
    (setf (input-method-context-im context) im
          (input-method-context-text-input context) text-input
          (input-method-context-active-p context) t)
    (setf (zwp-input-method-v1-contexts im)
          (append (zwp-input-method-v1-contexts im) (list context)))
    (zwp-input-method-v1.activate im context)
    (log-message :debug "client ~D: input method ~D activated context ~D for ~A"
                 (client-id client) (resource-id im) (resource-id context)
                 (if text-input
                     (format nil "text input ~D" (resource-id text-input))
                     "no text input"))
    context))

(defun send-input-method-deactivate (context)
  "Send deactivate for CONTEXT on its input method and mark it inactive.

A context that is already inactive, destroyed, or whose input method has gone is
left alone and NIL is returned.  After deactivate the protocol expects the
client to destroy the context; requests other than destroy are ignored here.
Returns CONTEXT when the event was sent."
  (let ((im (input-method-context-im context)))
    (when (and im
               (not (resource-destroyed-p im))
               (not (resource-destroyed-p context))
               (input-method-context-active-p context))
      (setf (input-method-context-active-p context) nil)
      (zwp-input-method-v1.deactivate im context)
      (log-message :debug "client ~D: input method ~D deactivated context ~D"
                   (client-id (resource-client context)) (resource-id im)
                   (resource-id context))
      context)))

(defun destroy-input-method-context (context)
  "CONTEXT's id is gone: tell the bridge and unlink it from its input method.

INPUT-METHOD-CONTEXT-DESTROYED runs first, while the context still names the
input method and the text input.  Returns NIL."
  (input-method-context-destroyed context)
  (let ((im (input-method-context-im context)))
    (when im
      (setf (zwp-input-method-v1-contexts im)
            (remove context (zwp-input-method-v1-contexts im) :test #'eq)
            (input-method-context-im context) nil)))
  (setf (input-method-context-text-input context) nil
        (input-method-context-active-p context) nil
        (input-method-context-keyboard context) nil)
  nil)

;;; ---------------------------------------------------------------------------
;;; Events to the input method context
;;; ---------------------------------------------------------------------------

(defun send-input-method-context-surrounding-text (context text cursor anchor)
  "Send surrounding_text to CONTEXT with TEXT and byte CURSOR and ANCHOR.

The protocol's event arguments are unsigned byte offsets; a negative text-input
cursor or anchor is clamped to 0 because there is no representation for it on
this side.  TEXT may be NIL, which the client reads as the empty string in its
own state.  Returns CONTEXT."
  (zwp-input-method-context-v1.surrounding-text
   context (or text "") (max 0 cursor) (max 0 anchor))
  context)

(defun send-input-method-context-reset (context)
  "Send reset to CONTEXT, asking the input method to drop its composition.

A compositor sends this when the surrounding text changed from something other
than the input method, so an old preedit does not apply to new text.  Returns
CONTEXT."
  (zwp-input-method-context-v1.reset context)
  context)

(defun send-input-method-context-content-type (context hint purpose)
  "Send content_type to CONTEXT with the text input's HINT and PURPOSE.

Returns CONTEXT."
  (zwp-input-method-context-v1.content-type context hint purpose)
  context)

(defun send-input-method-context-invoke-action (context button index)
  "Send invoke_action to CONTEXT naming BUTTON and action INDEX.

Returns CONTEXT."
  (zwp-input-method-context-v1.invoke-action context button index)
  context)

(defun send-input-method-context-commit-state (context serial)
  "Send commit_state to CONTEXT carrying SERIAL, and record it as its serial.

The serial is the text input's commit count; the input method echoes it in
commit_string and preedit_string requests, and a request whose serial does not
match the last one sent is treated as stale.  Returns CONTEXT."
  (setf (input-method-context-serial context) serial)
  (zwp-input-method-context-v1.commit-state context serial)
  context)

(defun send-input-method-context-preferred-language (context language)
  "Send preferred_language to CONTEXT with LANGUAGE, a BCP 47 tag.

An empty string asks the input method to forget its current language.  Returns
CONTEXT."
  (zwp-input-method-context-v1.preferred-language context language)
  context)

;;; ---------------------------------------------------------------------------
;;; Requests on the input method context
;;; ---------------------------------------------------------------------------

(defmethod zwp-input-method-context-v1.destroy
    ((context zwp-input-method-context-v1))
  "Destroy CONTEXT; the destroy is legal even after deactivation."
  (destroy-resource context))

(defmethod zwp-input-method-context-v1.commit-string
    ((context zwp-input-method-context-v1) serial text)
  "Handle the input method's commit_string request on CONTEXT.

Ignored on an inactive context.  The pending delete_surrounding_text and
cursor_position requests belong to this commit and are cleared after the hook
runs, as the protocol says they follow the commit string.  Returns CONTEXT."
  (when (and (not (resource-destroyed-p context))
             (input-method-context-active-p context))
    (unwind-protect
         (input-method-commit-string context serial text)
      (setf (input-method-context-pending-delete context) nil
            (input-method-context-pending-cursor context) nil)))
  context)

(defmethod zwp-input-method-context-v1.preedit-string
    ((context zwp-input-method-context-v1) serial text commit)
  "Handle the input method's preedit_string request on CONTEXT.

The pending preedit styling and cursor requests belong to this preedit and are
cleared after the hook runs.  COMMIT is the string to insert if the preedit is
reset, e.g. on unfocus.  Ignored on an inactive context.  Returns CONTEXT."
  (when (and (not (resource-destroyed-p context))
             (input-method-context-active-p context))
    (unwind-protect
         (input-method-preedit-string context serial text commit)
      (setf (input-method-context-preedit-stylings context) nil
            (input-method-context-preedit-cursor context) nil)))
  context)

(defmethod zwp-input-method-context-v1.preedit-styling
    ((context zwp-input-method-context-v1) index length style)
  "Record one preedit styling request on CONTEXT and call its hook.

The styles accumulate in order until the next preedit_string.  Ignored on an
inactive context.  Returns CONTEXT."
  (when (and (not (resource-destroyed-p context))
             (input-method-context-active-p context))
    (setf (input-method-context-preedit-stylings context)
          (append (input-method-context-preedit-stylings context)
                  (list (list index length style))))
    (input-method-preedit-styling context index length style))
  context)

(defmethod zwp-input-method-context-v1.preedit-cursor
    ((context zwp-input-method-context-v1) index)
  "Record the preedit cursor INDEX on CONTEXT and call its hook.

The value is consumed by the next preedit_string.  Ignored on an inactive
context.  Returns CONTEXT."
  (when (and (not (resource-destroyed-p context))
             (input-method-context-active-p context))
    (setf (input-method-context-preedit-cursor context) index)
    (input-method-preedit-cursor context index))
  context)

(defmethod zwp-input-method-context-v1.delete-surrounding-text
    ((context zwp-input-method-context-v1) index length)
  "Record a pending surrounding-text deletion on CONTEXT and call its hook.

INDEX is relative to the cursor and LENGTH is in bytes; the next commit_string
consumes the pair.  Ignored on an inactive context.  Returns CONTEXT."
  (when (and (not (resource-destroyed-p context))
             (input-method-context-active-p context))
    (setf (input-method-context-pending-delete context) (list index length))
    (input-method-delete-surrounding-text context index length))
  context)

(defmethod zwp-input-method-context-v1.cursor-position
    ((context zwp-input-method-context-v1) index anchor)
  "Record a pending cursor position and anchor on CONTEXT and call its hook.

The next commit_string consumes the pair.  Ignored on an inactive context.
Returns CONTEXT."
  (when (and (not (resource-destroyed-p context))
             (input-method-context-active-p context))
    (setf (input-method-context-pending-cursor context) (list index anchor))
    (input-method-cursor-position context index anchor))
  context)

(defmethod zwp-input-method-context-v1.modifiers-map
    ((context zwp-input-method-context-v1) map)
  "Call MODIFIERS-MAP hook on CONTEXT with the wire array MAP.

Ignored on an inactive context.  Returns CONTEXT."
  (when (and (not (resource-destroyed-p context))
             (input-method-context-active-p context))
    (input-method-modifiers-map context map))
  context)

(defmethod zwp-input-method-context-v1.keysym
    ((context zwp-input-method-context-v1) serial time sym state modifiers)
  "Call KEYSYM hook on CONTEXT with the generated key event.

Ignored on an inactive context.  Returns CONTEXT."
  (when (and (not (resource-destroyed-p context))
             (input-method-context-active-p context))
    (input-method-keysym context serial time sym state modifiers))
  context)

(defmethod zwp-input-method-context-v1.grab-keyboard
    ((context zwp-input-method-context-v1))
  "Create the client's grabbed wl_keyboard and call the GRAB-KEYBOARD hook.

The new_id is always claimed even for an inactive context, because a request that
carries a new_id must create the object it promised.  The keyboard is created at
version 1 and stored on the context when the context is active.  Returns the new
keyboard resource."
  (let ((keyboard (allocate-resource (resource-client context)
                                     (resolve-interface "wl_keyboard")
                                     :version 1
                                     :class 'keyboard)))
    (when (and (not (resource-destroyed-p context))
               (input-method-context-active-p context))
      (setf (input-method-context-keyboard context) keyboard)
      (input-method-grab-keyboard context keyboard))
    keyboard))

(defmethod zwp-input-method-context-v1.key
    ((context zwp-input-method-context-v1) serial time key state)
  "Call KEY hook on CONTEXT with the forwarded key event.

Ignored on an inactive context.  Returns CONTEXT."
  (when (and (not (resource-destroyed-p context))
             (input-method-context-active-p context))
    (input-method-key context serial time key state))
  context)

(defmethod zwp-input-method-context-v1.modifiers
    ((context zwp-input-method-context-v1) serial depressed latched locked group)
  "Call MODIFIERS hook on CONTEXT with the forwarded modifier state.

Ignored on an inactive context.  Returns CONTEXT."
  (when (and (not (resource-destroyed-p context))
             (input-method-context-active-p context))
    (input-method-modifiers context serial depressed latched locked group))
  context)

(defmethod zwp-input-method-context-v1.language
    ((context zwp-input-method-context-v1) serial language)
  "Call LANGUAGE hook on CONTEXT with the input method's language.

Ignored on an inactive context.  Returns CONTEXT."
  (when (and (not (resource-destroyed-p context))
             (input-method-context-active-p context))
    (input-method-language context serial language))
  context)

(defmethod zwp-input-method-context-v1.text-direction
    ((context zwp-input-method-context-v1) serial direction)
  "Call TEXT-DIRECTION hook on CONTEXT with the input method's direction.

Ignored on an inactive context.  Returns CONTEXT."
  (when (and (not (resource-destroyed-p context))
             (input-method-context-active-p context))
    (input-method-text-direction context serial direction))
  context)

;;; ---------------------------------------------------------------------------
;;; Input panel
;;; ---------------------------------------------------------------------------

(defun add-input-panel-global
    (display &key (version +input-method-version+))
  "Register zwp_input_panel_v1 on DISPLAY and return the GLOBAL.

VERSION is the version advertised, one.  Only one client is expected to bind the
panel global at a time, because it is the on-screen keyboard; the server does
not refuse a second bind -- the protocol defines no error for it -- and a
compositor that needs exclusivity can check the display's panel objects."
  (add-global display
              :interface "zwp_input_panel_v1"
              :version version
              :resource-class 'zwp-input-panel-v1
              :bind (lambda (panel)
                      (setf (resource-destroy-function panel)
                            #'destroy-input-panel))))

(defun destroy-input-panel (panel)
  "PANEL is gone: drop its surface list.  Returns NIL."
  (setf (zwp-input-panel-v1-surfaces panel) nil)
  nil)

(defmethod zwp-input-panel-v1.get-input-panel-surface
    ((panel zwp-input-panel-v1) surface)
  "Make SURFACE an input panel surface for PANEL and return the object.

SURFACE must be a wl_surface from PANEL's connection with no other role, or the
request is a protocol error.  The object becomes SURFACE's shell role, so a
buffer commit on it is the panel's; its placement is the compositor's hook.
Returns the new object."
  (let ((client (resource-client panel)))
    (unless (and (typep surface 'surface)
                 (eq client (resource-client surface)))
      (protocol-error client (resource-id panel) +error-invalid-object+
                      "get_input_panel_surface needs a wl_surface from this connection"))
    (when (surface-shell-surface surface)
      (protocol-error client (resource-id surface) +error-invalid-object+
                      "wl_surface ~D already has a role" (resource-id surface)))
    (let ((panel-surface (allocate-resource
                          client
                          (resolve-interface "zwp_input_panel_surface_v1")
                          :version (resource-version panel)
                          :class 'zwp-input-panel-surface-v1
                          :destroy-function #'destroy-input-panel-surface)))
      (setf (input-panel-surface-panel panel-surface) panel
            (input-panel-surface-surface panel-surface) surface
            (surface-shell-surface surface) panel-surface)
      (setf (zwp-input-panel-v1-surfaces panel)
            (append (zwp-input-panel-v1-surfaces panel) (list panel-surface)))
      (log-message :debug "client ~D: input panel surface ~D for wl_surface ~D"
                   (client-id client) (resource-id panel-surface)
                   (resource-id surface))
      panel-surface)))

(defun destroy-input-panel-surface (panel-surface)
  "PANEL-SURFACE's id is gone: detach it from its panel and wl_surface.

Returns NIL."
  (let ((panel (input-panel-surface-panel panel-surface)))
    (when panel
      (setf (zwp-input-panel-v1-surfaces panel)
            (remove panel-surface (zwp-input-panel-v1-surfaces panel)
                    :test #'eq)
            (input-panel-surface-panel panel-surface) nil)))
  (let ((surface (input-panel-surface-surface panel-surface)))
    (when surface
      (when (eq (surface-shell-surface surface) panel-surface)
        (setf (surface-shell-surface surface) nil))
      (setf (input-panel-surface-surface panel-surface) nil)))
  (setf (input-panel-surface-role panel-surface) nil
        (input-panel-surface-output panel-surface) nil)
  nil)

(defmethod surface-shell-lost
    ((panel-surface zwp-input-panel-surface-v1) surface)
  "SURFACE died under PANEL-SURFACE: drop the link, keep the object destroyable.

Returns NIL."
  (declare (ignore surface))
  (setf (input-panel-surface-surface panel-surface) nil
        (input-panel-surface-role panel-surface) nil
        (input-panel-surface-output panel-surface) nil)
  nil)

(defmethod xdg-surface-role-name ((panel-surface zwp-input-panel-surface-v1))
  "The role name a surface with a panel object answers as an input panel."
  :input-panel)

(defmethod zwp-input-panel-surface-v1.set-toplevel
    ((panel-surface zwp-input-panel-surface-v1) output position)
  "Declare PANEL-SURFACE a toplevel keyboard on OUTPUT at POSITION.

OUTPUT must be a wl_output from the same connection.  The role and its arguments
are recorded and INPUT-PANEL-SURFACE-TOPLEVEL is called for a compositor that
places panels; an object whose surface is gone is inert.  Returns PANEL-SURFACE."
  (let ((surface (input-panel-surface-surface panel-surface)))
    (when surface
      (unless (and (typep output 'output)
                   (eq (resource-client output) (resource-client panel-surface)))
        (protocol-error (resource-client panel-surface) (resource-id panel-surface)
                        +error-invalid-object+
                        "set_toplevel needs a wl_output from this connection"))
      (setf (input-panel-surface-role panel-surface) :toplevel
            (input-panel-surface-output panel-surface) output
            (input-panel-surface-position panel-surface) position)
      (input-panel-surface-toplevel panel-surface surface output position)))
  panel-surface)

(defmethod zwp-input-panel-surface-v1.set-overlay-panel
    ((panel-surface zwp-input-panel-surface-v1))
  "Declare PANEL-SURFACE an overlay input panel near the cursor.

The role is recorded and INPUT-PANEL-SURFACE-OVERLAY is called for a compositor
that places panels; an object whose surface is gone is inert.  Returns
PANEL-SURFACE."
  (let ((surface (input-panel-surface-surface panel-surface)))
    (when surface
      (setf (input-panel-surface-role panel-surface) :overlay
            (input-panel-surface-output panel-surface) nil)
      (input-panel-surface-overlay panel-surface surface)))
  panel-surface)
