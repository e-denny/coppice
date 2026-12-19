;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The input-method bridge: text-input-v3 on the application side and
;;;; input-method-v1 on the input method side, joined for one compositor.
;;;;
;;;; The two protocols do not know each other.  The application's text input
;;;; commits its state and receives preedit, commit and delete events; the input
;;;; method binds zwp_input_method_v1 and gets a context activated for it when a
;;;; text input enables.  This file is the policy between them:
;;;;
;;;;   - when the focused text input commits enabled, activate a context on a
;;;;     live input method and send surrounding text, content type and the
;;;;     commit-count serial;
;;;;   - when it commits disabled or loses focus, deactivate the context;
;;;;   - when the input method sends a preedit or commit string with the current
;;;;     serial, translate it into text-input events and flush with done.
;;;;
;;;; The server owns both protocol state machines and the context object; the
;;;; association between a context and the text input it was activated for is
;;;; kept in the context by the server and the compositor's list of active
;;;; associations is a slot on HEADLESS-COMPOSITOR.  Only the first live input
;;;; method client is used: a session has one keyboard and one input method, and
;;;; choosing among several is policy this framework does not need yet.

(in-package #:cf.backend.headless)

;;; ---------------------------------------------------------------------------
;;; Finding the compositor and the input method
;;; ---------------------------------------------------------------------------

(defun compositor-of-text-input (object)
  "The framework compositor that owns OBJECT's seat, or NIL.

A text input belongs to a seat, the seat to the display, and the display to the
compositor serving it.  The compositor can be NIL for a display built without
the framework, which is the signal to leave this text input alone."
  (let* ((seat (srv:text-input-seat object))
         (client (and seat (srv:resource-client object)))
         (display (and client (srv:client-display client))))
    (and display (srv:display-compositor display))))

(defun live-input-method (compositor)
  "The first live input method bound on COMPOSITOR's display, or NIL."
  (first (srv:input-methods-on-display (compositor-display compositor))))

(defun bridge-context (compositor object)
  "The active input-method context linked to text-input OBJECT, or NIL.

A mapping whose context has been destroyed or deactivated is dropped before
deciding there is none, so a stale entry can never be mistaken for an active
context."
  (let ((entry (find object (compositor-input-method-contexts compositor)
                     :key #'cdr :test #'eq)))
    (when entry
      (let ((context (car entry)))
        (if (and (not (srv:resource-destroyed-p context))
                 (srv:input-method-context-active-p context))
            context
            (progn
              (setf (compositor-input-method-contexts compositor)
                    (remove entry (compositor-input-method-contexts compositor)
                            :test #'eq))
              nil))))))

(defun bridge-remove-context (compositor context)
  "Drop CONTEXT from COMPOSITOR's active list and return the list.

Returns the new list, which is also stored on COMPOSITOR."
  (let ((remaining
         (remove-if (lambda (entry)
                      (or (eq context (car entry))
                          (srv:resource-destroyed-p (car entry))))
                    (compositor-input-method-contexts compositor))))
    (setf (compositor-input-method-contexts compositor) remaining)
    remaining))

;;; ---------------------------------------------------------------------------
;;; Sending the text input state to the input method
;;; ---------------------------------------------------------------------------

(defun send-input-method-state (context object &key reset)
  "Send OBJECT's committed state to CONTEXT and return CONTEXT.

RESET true asks the input method to drop its composition first, which is what
the change cause `other` means: the surrounding text changed for a reason the
input method did not produce.  Surrounding text, content type and the serial go
out after it, with commit_state last so the serial names the state just sent."
  (when (and context
             (not (srv:resource-destroyed-p context))
             (srv:input-method-context-active-p context))
    (srv:send-input-method-context-surrounding-text
     context
     (or (srv:text-input-current-surrounding-text object) "")
     (srv:text-input-current-surrounding-cursor object)
     (srv:text-input-current-surrounding-anchor object))
    (srv:send-input-method-context-content-type
     context
     (srv:text-input-current-content-hint object)
     (srv:text-input-current-content-purpose object))
    (when reset
      (srv:send-input-method-context-reset context))
    (srv:send-input-method-context-commit-state
     context (srv:text-input-commit-count object)))
  context)

(defun bridge-activate (compositor object)
  "Activate a new input-method context for OBJECT and send its state.

Returns the context, or NIL when no input method client is bound or no context
could be created (a destroyed input method).  The association is recorded before
the state events go out so a subsequent commit finds it."
  (let ((im (live-input-method compositor)))
    (when im
      (let ((context (srv:send-input-method-activate im :text-input object)))
        (when context
          (setf (compositor-input-method-contexts compositor)
                (cons (cons context object)
                      (compositor-input-method-contexts compositor)))
          (send-input-method-state context object)
          context)))))

(defun bridge-deactivate (compositor object)
  "Deactivate and forget the context linked to OBJECT, if there is one.

The server sends deactivate and marks the context inactive; the association is
removed whether or not the context was still active.  Returns true when a
context was deactivated."
  (let ((context (bridge-context compositor object)))
    (setf (compositor-input-method-contexts compositor)
          (remove-if (lambda (entry)
                       (or (eq object (cdr entry))
                           (eq context (car entry))))
                     (compositor-input-method-contexts compositor)))
    (when context
      (not (null (srv:send-input-method-deactivate context))))))

;;; ---------------------------------------------------------------------------
;;; The text-input side of the bridge
;;; ---------------------------------------------------------------------------

(defmethod srv:text-input-committed ((object srv:zwp-text-input-v3))
  "Reflect OBJECT's commit in the input method: activate, update or deactivate.

A text input that is focused and enabled gets a context (activating one when
there was none) and its state resent; one that is not enabled or not focused
causes any existing context to be deactivated.  Returns NIL."
  (let ((compositor (compositor-of-text-input object)))
    (when (typep compositor 'headless-compositor)
      (if (and (srv:text-input-surface object)
               (srv:text-input-current-enabled-p object))
          (let ((context (bridge-context compositor object)))
            (if context
                (send-input-method-state
                 context object
                 :reset (= (srv:text-input-current-change-cause object)
                           srv:+zwp-text-input-v3-change-cause-other+))
                (bridge-activate compositor object)))
          (bridge-deactivate compositor object))))
  nil)

(defmethod srv:text-input-focus-noted ((object srv:zwp-text-input-v3) surface)
  "Deactivate OBJECT's input-method context when its focus is lost.

SURFACE is NIL after leave.  Entering a surface leaves state invalidated and
disabled, so there is nothing to activate until the client commits enable; only
the leave needs to end the context.  Returns NIL."
  (when (null surface)
    (let ((compositor (compositor-of-text-input object)))
      (when (typep compositor 'headless-compositor)
        (bridge-deactivate compositor object))))
  nil)

(defmethod srv:text-input-gone ((object srv:zwp-text-input-v3))
  "Deactivate OBJECT's input-method context because OBJECT is being destroyed.

The object still knows its seat while this runs, so the compositor can be found
and the input method told its context is over.  Returns NIL."
  (let ((compositor (compositor-of-text-input object)))
    (when (typep compositor 'headless-compositor)
      (bridge-deactivate compositor object)))
  nil)

;;; ---------------------------------------------------------------------------
;;; The input-method side of the bridge
;;; ---------------------------------------------------------------------------

(defun bridge-target-text-input (context)
  "The text input CONTEXT may deliver to, or NIL if it is not live and enabled.

A frozen or disabled text input has no current state to edit; an event sent to
it would be ignored by the protocol's own rules, so the bridge drops the input
method's request instead of queueing events nobody acts on."
  (let ((object (srv:input-method-context-text-input context)))
    (and object
         (not (srv:resource-destroyed-p object))
         (srv:text-input-surface object)
         (srv:text-input-current-enabled-p object)
         object)))

(defun input-method-delete-before-after (index length)
  "Turn input-method's delete (INDEX, LENGTH) into text-input's two lengths.

INDEX is relative to the current cursor and LENGTH is in bytes.  Text-input
version 3 splits the request into bytes before and after the cursor, so a span
entirely before the cursor is a before-length, one entirely after is an
after-length, and one crossing the cursor splits between the two.  Returns two
non-negative values.  A negative LENGTH yields zeros: the protocol has no
meaning for it and the deletion is dropped rather than inverted."
  (if (<= length 0)
      (values 0 0)
      (let ((start index)
            (end (+ index length)))
        (cond
          ((<= end 0) (values length 0))
          ((>= start 0) (values 0 length))
          (t (values (- start) end))))))

(defmethod srv:input-method-commit-string
    ((context srv:zwp-input-method-context-v1) serial text)
  "Translate a commit_string request from CONTEXT into text-input events.

The serial must match the context's latest commit_state, or the request is
stale and dropped.  A pending delete_surrounding_text becomes the text-input
delete event; commit_string follows and done flushes the batch.  Returns true
when the application was told."
  (let ((object (bridge-target-text-input context)))
    (when (and object (= serial (srv:input-method-context-serial context)))
      (let ((delete (srv:input-method-context-pending-delete context)))
        (when delete
          (multiple-value-bind (before after)
              (input-method-delete-before-after (first delete) (second delete))
            (srv:send-text-input-delete-surrounding-text object before after))))
      (srv:send-text-input-commit-string object text)
      (srv:send-text-input-done object)
      t)))

(defmethod srv:input-method-preedit-string
    ((context srv:zwp-input-method-context-v1) serial text commit)
  "Translate a preedit_string request from CONTEXT into text-input events.

The preedit cursor recorded by preedit_cursor becomes the text-input cursor
begin and end; -1 hides it.  The reset commit string is not sent here because
text-input-v3 has no reset-commit event; it is a known limit of the old
protocol's translation.  Returns true when the application was told."
  (declare (ignore commit))
  (let ((object (bridge-target-text-input context)))
    (when (and object (= serial (srv:input-method-context-serial context)))
      (let* ((cursor (srv:input-method-context-preedit-cursor context))
             (position (if (and cursor (>= cursor 0)) cursor -1)))
        (srv:send-text-input-preedit-string object text position position)
        (srv:send-text-input-done object)
        t))))

(defmethod srv:input-method-context-destroyed
    ((context srv:zwp-input-method-context-v1))
  "Drop the compositor's association with CONTEXT, which is being destroyed.

The context still names its text input while its destroy function runs, so the
association can be removed from the right compositor; a context whose text input
is already gone has no framework list left to clean.  Returns NIL."
  (let* ((object (srv:input-method-context-text-input context))
         (compositor (and object (compositor-of-text-input object))))
    (when (typep compositor 'headless-compositor)
      (bridge-remove-context compositor context)))
  nil)
