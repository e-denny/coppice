;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; presentation-time version 3 on the server side: wp_presentation and
;;;; wp_presentation_feedback.
;;;;
;;;; The protocol answers one question: when did this commit's pixels become
;;;; visible?  A client asks for feedback, the next commit arms it, and the frame
;;;; that presents those pixels answers with a timestamp -- or with discarded when
;;;; a newer commit, an unmap or a destroyed surface means they never will be.
;;;;
;;;; Timestamps are in the presentation clock the manager announces at bind.
;;;; CLOCK_MONOTONIC is the clock the event loop already measures deadlines with,
;;;; so the server can report its own presentation moment without a second time
;;;; base, and a client can call clock_gettime directly as the protocol asks.
;;;;
;;;; What the server cannot know is which output showed the surface, how fast that
;;;; output refreshes, or whether the presentation was vsync'd.  Those are
;;;; compositor answers, so PRESENTATION-SYNC-OUTPUTS and PRESENTATION-REFRESH are
;;;; hooks with conservative defaults; the framework fills in its one output.  A
;;;; headless compositor has no vertical retrace to report, so the flags, the
;;;; refresh interval and the sequence counter are zero: the timestamp is true and
;;;; the claims about hardware are not made.

(in-package #:wayland.server)

(defconstant +presentation-version+ 3
  "The newest wp_presentation version implemented.

Version 2 clarified the refresh argument for variable-rate outputs and version 3
added the fixed_rate and variable_rate flags.  This implementation sends flags 0
and refresh 0, which every version accepts, so advertising 3 promises no more than
is delivered.")

(defconstant +presentation-clock-id+ 1
  "CLOCK_MONOTONIC, the presentation clock announced to clients.

The constants are Linux's; the event loop measures monotonic time through the same
clock, so timestamps and deadlines share one epoch.")

;;; ---------------------------------------------------------------------------
;;; What a compositor knows and the server does not
;;; ---------------------------------------------------------------------------

(defgeneric presentation-sync-outputs (surface)
  (:documentation
   "The wl_output resources to name in SURFACE's sync_output events, or NIL.

The protocol sends sync_output for each bound wl_output instance that matches the
output the surface was presented on.  A transport-only server has no outputs and
answers NIL; a compositor that knows where the surface is specializes this.
Destroyed resources are skipped by the caller.  Returns a list.")
  (:method ((surface surface))
    (declare (ignore surface))
    nil))

(defgeneric presentation-refresh (surface)
  (:documentation
   "SURFACE's output refresh interval in nanoseconds, or 0 when unknown.

Used for a presented event whose flags make no fixed-rate claim.  A headless
compositor has no refresh cycle and answers the default, 0, which the protocol
defines as \"no useful prediction\".  Returns an integer.")
  (:method ((surface surface))
    (declare (ignore surface))
    0))

(defgeneric presentation-vsync-p (surface)
  (:documentation
   "True when SURFACE's last presentation was synchronised to vertical retrace.

Used for the presented event's vsync flag.  The default is NIL: a transport-only
server and a headless compositor have no retrace to claim.  A compositor with a
real scanout answers true for a synchronous flip and false for a tearing one.
Returns a boolean.")
  (:method ((surface surface))
    (declare (ignore surface))
    nil))

;;; ---------------------------------------------------------------------------
;;; The global
;;; ---------------------------------------------------------------------------

(defun add-presentation-global (display &key (version +presentation-version+)
                                               (clock-id +presentation-clock-id+))
  "Register wp_presentation on DISPLAY and return the GLOBAL.

VERSION is the version advertised and CLOCK-ID the time base the presented events
will use.  Each client that binds the global is sent clock_id once, before it can
create feedback."
  (add-global display
              :interface "wp_presentation"
              :version version
              :resource-class 'wp-presentation
              :bind (lambda (resource)
                      (setf (wp-presentation-clock-id resource) clock-id)
                      (wp-presentation.clock-id resource clock-id))))

;;; ---------------------------------------------------------------------------
;;; The presentation object
;;; ---------------------------------------------------------------------------

(defmethod wp-presentation.destroy ((presentation wp-presentation))
  "Destroy PRESENTATION; its feedback objects stay alive, as the spec says."
  (destroy-resource presentation))

(defmethod wp-presentation.feedback ((presentation wp-presentation) surface)
  "Arm a feedback object for SURFACE's next commit and return it.

SURFACE must be a wl_surface from PRESENTATION's connection.  The object answers
the commit that follows this request; several feedbacks for one commit all receive
the same timestamp.  The request takes effect immediately, so a client may ask for
feedback and then submit the frame it wants timed."
  (let ((client (resource-client presentation)))
    (unless (and (typep surface 'surface)
                 (eq client (resource-client surface)))
      (protocol-error client (resource-id presentation) +error-invalid-object+
                      "feedback needs a wl_surface from this connection"))
    (let ((feedback (allocate-resource
                     client
                     (resolve-interface "wp_presentation_feedback")
                     :version (resource-version presentation)
                     :class 'wp-presentation-feedback
                     :destroy-function #'destroy-presentation-feedback)))
      (setf (wp-presentation-feedback-surface feedback) surface
            (wp-presentation-feedback-state feedback) :armed)
      (push feedback (surface-pending-presentation-feedbacks surface))
      (log-message :debug "client ~D: presentation feedback ~D armed for wl_surface ~D"
                   (client-id client) (resource-id feedback)
                   (resource-id surface))
      feedback)))

;;; ---------------------------------------------------------------------------
;;; Commits and presentation
;;; ---------------------------------------------------------------------------

(defmethod surface-commit-noted ((surface surface))
  "Bind armed feedback to this commit and discard what the commit supersedes.

A feedback waiting for an older frame is answered with discarded: the commit just
made its pixels obsolete.  The armed set then becomes this commit's submitted set.
An unmapping commit presents nothing, so its feedback is discarded at once rather
than left for a frame that will never draw it."
  (let ((submitted (surface-submitted-presentation-feedbacks surface)))
    (setf (surface-submitted-presentation-feedbacks surface) nil)
    (dolist (feedback submitted)
      (discard-presentation-feedback feedback)))
  (let ((armed (surface-pending-presentation-feedbacks surface)))
    (setf (surface-pending-presentation-feedbacks surface) nil)
    (if (surface-mapped-p surface)
        (progn
          (dolist (feedback armed)
            (setf (wp-presentation-feedback-state feedback) :submitted))
          (setf (surface-submitted-presentation-feedbacks surface) armed))
        (dolist (feedback armed)
          (discard-presentation-feedback feedback))))
  nil)

(defmethod surface-presented-noted ((surface surface))
  "Answer SURFACE's submitted feedback now that its pixels are visible.

The timestamp is sampled once for the whole set, because every feedback made for
the same commit must deliver the same information.  The submitted set is detached
before any event is queued, so a client that reacts by destroying another feedback
cannot corrupt the walk."
  (let ((feedbacks (surface-submitted-presentation-feedbacks surface)))
    (setf (surface-submitted-presentation-feedbacks surface) nil)
    (when feedbacks
      (multiple-value-bind (seconds nanoseconds) (presentation-timestamp)
        (let ((refresh (presentation-refresh surface)))
          (dolist (feedback feedbacks)
            (deliver-presentation-feedback feedback seconds nanoseconds refresh)))))
  nil))

(defun presentation-timestamp ()
  "The presentation clock as two values: whole seconds and nanoseconds.

The clock is the one announced as CLOCK_MONOTONIC.  MONOTONIC-NOW is a double, so
the fractional part is rounded to nanoseconds and a round that carries into the
next second is folded back; tv_nsec must stay below one thousand million."
  (let* ((now (monotonic-now))
         (seconds (floor now))
         (nanoseconds (round (* (- now seconds) 1000000000))))
    (when (>= nanoseconds 1000000000)
      (incf seconds)
      (decf nanoseconds 1000000000))
    (values seconds nanoseconds)))

(defun deliver-presentation-feedback (feedback seconds nanoseconds refresh)
  "Send FEEDBACK's sync_output events and its presented event, then destroy it.

SECONDS and NANOSECONDS are the shared timestamp for the commit, and REFRESH the
output's predicted interval in nanoseconds.  The sequence counter is zero and the
only flag this server can claim is vsync, answered by PRESENTATION-VSYNC-P; a
headless server answers NIL and a real scanout distinguishes a synchronous flip
from a tearing one.  The event is a destructor, so the object goes away after it
is sent."
  (dolist (output (presentation-sync-outputs
                   (wp-presentation-feedback-surface feedback)))
    (unless (resource-destroyed-p output)
      (wp-presentation-feedback.sync-output feedback output)))
  (wp-presentation-feedback.presented feedback
                                      (ldb (byte 32 32) seconds)
                                      (ldb (byte 32 0) seconds)
                                      nanoseconds
                                      refresh
                                      0
                                      0
                                      (if (presentation-vsync-p
                                           (wp-presentation-feedback-surface feedback))
                                          1
                                          0))
  (setf (wp-presentation-feedback-state feedback) :done)
  (destroy-resource feedback))

(defun discard-presentation-feedback (feedback)
  "Answer FEEDBACK with discarded and destroy it.

A feedback whose commit was superseded, unmapped or left behind by a destroyed
surface is answered this way rather than left waiting for a frame that will never
come.  Returns NIL."
  (unless (resource-destroyed-p feedback)
    (wp-presentation-feedback.discarded feedback)
    (setf (wp-presentation-feedback-state feedback) :done)
    (destroy-resource feedback))
  nil)

;;; ---------------------------------------------------------------------------
;;; Destroying a feedback object
;;; ---------------------------------------------------------------------------

(defun destroy-presentation-feedback (feedback)
  "FEEDBACK's id is gone: take it out of whatever list on its surface holds it.

The client may destroy a feedback before its commit or before presentation, and
the surface may already be gone; both are harmless.  Returns NIL."
  (let ((surface (wp-presentation-feedback-surface feedback)))
    (when surface
      (ecase (wp-presentation-feedback-state feedback)
        (:armed
         (setf (surface-pending-presentation-feedbacks surface)
               (remove feedback
                       (surface-pending-presentation-feedbacks surface)
                       :test #'eq)))
        (:submitted
         (setf (surface-submitted-presentation-feedbacks surface)
               (remove feedback
                       (surface-submitted-presentation-feedbacks surface)
                       :test #'eq)))
        (:done nil))
      (setf (wp-presentation-feedback-surface feedback) nil)))
  nil)

;;; ---------------------------------------------------------------------------
;;; Surface destruction
;;; ---------------------------------------------------------------------------

(defun forget-surface-presentation-feedbacks (surface)
  "Discard every feedback SURFACE still holds, armed or submitted.

Called from the surface teardown hook.  The lists are cleared first so the
feedback destroy methods do not walk them while they are being answered."
  (let ((feedbacks (append (surface-pending-presentation-feedbacks surface)
                           (surface-submitted-presentation-feedbacks surface))))
    (setf (surface-pending-presentation-feedbacks surface) nil
          (surface-submitted-presentation-feedbacks surface) nil)
    (dolist (feedback feedbacks)
      (discard-presentation-feedback feedback)))
  nil)
