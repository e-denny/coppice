;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; xdg-decoration version 1 on the server side: zxdg_decoration_manager_v1 and
;;;; zxdg_toplevel_decoration_v1.
;;;;
;;;; The protocol is one question asked twice: does the client want the compositor to
;;;; draw the window's decorations, or does it draw them itself?  The client asks with
;;;; set_mode, the compositor answers with configure, and the compositor may answer
;;;; something other than what was asked.  The answer is the compositor's policy, reached
;;;; through TOPLEVEL-DECORATION-MODE-ANSWER, whose default agrees with the client: the
;;;; mode it requests is the mode in force, because a compositor that decorates a client
;;;; which has drawn its own header bar has drawn two.  A compositor whose session expects
;;;; client-side decorations answers that instead, and the mode in force is kept on the
;;;; toplevel so the drawing side follows the answer and not the request.
;;;;
;;;; The preference lives on the xdg_toplevel rather than on the decoration object.  A
;;;; decoration object is a handle a client creates, destroys and may create again, and
;;;; the question "does this window want server-side decorations?" outlives any one
;;;; handle; keeping it on the toplevel is also what lets a compositor answer it while
;;;; placing a window that has already mapped.
;;;;
;;;; No mode is configured until the client asks: a client that never binds the manager
;;;; has no preference and the compositor does what it does by default, which for a
;;;; compositor that draws frames is to draw them.  The first configure announces that
;;;; default (server-side), because a v1 client may attach no buffer before it.

(in-package #:wayland.server)

;;; ---------------------------------------------------------------------------
;;; The hook a compositor answers
;;; ---------------------------------------------------------------------------

(defgeneric toplevel-decoration-mode-answer (surface toplevel requested)
  (:documentation
   "The decoration mode to configure for TOPLEVEL, given what the client REQUESTED.

REQUESTED is :CLIENT-SIDE, :SERVER-SIDE, or NIL when the client has asked for nothing --
it has just created the decoration object, or it has unset its mode.  SURFACE is the
toplevel's wl_surface, which is what a compositor specialises on to answer from its own
policy; TOPLEVEL is the xdg_toplevel itself.

The default agrees with the client and answers :SERVER-SIDE when it asked for nothing,
because a compositor that draws frames and has no policy of its own is the one this
protocol was written for.  A compositor that expects its clients to decorate themselves
answers :CLIENT-SIDE here, whatever was asked, and then draws no bar for those windows.")
  (:method (surface toplevel requested)
    (declare (ignore surface toplevel))
    (or requested :server-side)))

(defgeneric toplevel-decoration-mode-changed (surface toplevel mode)
  (:documentation
   "The decoration mode for TOPLEVEL has been configured as MODE.

SURFACE is the toplevel's wl_surface, or NIL when the toplevel has lost it; MODE is
:CLIENT-SIDE or :SERVER-SIDE, the mode in force after the configure.  Called after the
event is queued, so a compositor that draws its own frames can hide or show them now.
The default does nothing: a transport-only server has no decorations to change.")
  (:method (surface toplevel mode)
    (declare (ignore surface toplevel mode))
    nil))

;;; ---------------------------------------------------------------------------
;;; Sending the answer
;;; ---------------------------------------------------------------------------

(defun decoration-mode-keyword (value)
  "VALUE, a zxdg_toplevel_decoration_v1.mode value, as :CLIENT-SIDE or :SERVER-SIDE.

Returns NIL for a value the enum does not define, which SET_MODE reports as invalid_mode."
  (case value
    (#.+zxdg-toplevel-decoration-v1-mode-client-side+ :client-side)
    (#.+zxdg-toplevel-decoration-v1-mode-server-side+ :server-side)
    (t nil)))

(defun decoration-mode-value (mode)
  "MODE, a keyword, as the wire value of zxdg_toplevel_decoration_v1.mode."
  (ecase mode
    (:client-side +zxdg-toplevel-decoration-v1-mode-client-side+)
    (:server-side +zxdg-toplevel-decoration-v1-mode-server-side+)))

(defun configure-decoration (decoration mode)
  "Send DECORATION's configure with MODE and tell the compositor.

MODE is :CLIENT-SIDE or :SERVER-SIDE and becomes the mode in force, which is remembered
on the toplevel as well as sent to the client.  The event is queued first, then the
compositor is told, because a client that reads the configure and the compositor that
reacts to it must not disagree about what was sent.  Returns DECORATION."
  (send-event decoration +zxdg-toplevel-decoration-v1-configure+
              (decoration-mode-value mode))
  (setf (zxdg-toplevel-decoration-v1-configured-p decoration) t)
  (let ((toplevel (zxdg-toplevel-decoration-v1-toplevel decoration)))
    (when toplevel
      (setf (xdg-toplevel-decoration-mode-in-force toplevel) mode)
      (let ((shell (xdg-toplevel-shell-surface toplevel)))
        (toplevel-decoration-mode-changed
         (and shell (xdg-surface-surface shell)) toplevel mode))))
  decoration)

;;; ---------------------------------------------------------------------------
;;; The manager
;;; ---------------------------------------------------------------------------

(defmethod zxdg-decoration-manager-v1.destroy ((manager zxdg-decoration-manager-v1))
  "Destroy MANAGER; the decoration objects it made stay alive, as the spec says."
  (destroy-resource manager))

(defmethod zxdg-decoration-manager-v1.get-toplevel-decoration
    ((manager zxdg-decoration-manager-v1) toplevel)
  "Create the decoration object for TOPLEVEL and announce the mode in force.

Signals TOPLEVEL's existing decoration object with already_constructed when it has one
of its own already, because one toplevel has one decoration.  A live decoration means the
client is already negotiating; a destroyed one is replaced quietly, and the mode the
toplevel asked for before is kept.  Returns the new decoration."
  (let* ((client (resource-client manager))
         (existing (xdg-toplevel-decoration toplevel)))
    (when (and existing (not (resource-destroyed-p existing)))
      (protocol-error client (resource-id existing)
                      +zxdg-toplevel-decoration-v1-error-already-constructed+
                      "xdg_toplevel ~D already has decoration object ~D"
                      (resource-id toplevel) (resource-id existing)))
    (let ((decoration (allocate-resource
                       client
                       (resolve-interface "zxdg_toplevel_decoration_v1")
                       :version (resource-version manager)
                       :class 'zxdg-toplevel-decoration-v1
                       :destroy-function #'destroy-decoration)))
      (setf (zxdg-toplevel-decoration-v1-toplevel decoration) toplevel
            (zxdg-toplevel-decoration-v1-manager decoration) manager
            (xdg-toplevel-decoration toplevel) decoration)
      (log-message :debug "client ~D: decoration ~D for toplevel ~D"
                   (client-id client) (resource-id decoration) (resource-id toplevel))
      ;; A window that has not asked for anything is server-decorated by default: a
      ;; client that binds this protocol and says nothing is a client whose toolkit has
      ;; not decided yet, and a frame with a title is the safer default.  The
      ;; compositor's policy may answer differently.
      (configure-decoration
       decoration
       (toplevel-decoration-mode-answer (toplevel-surface toplevel) toplevel
                                        (xdg-toplevel-decoration-mode toplevel))))))

;;; ---------------------------------------------------------------------------
;;; The decoration object
;;; ---------------------------------------------------------------------------

(defun destroy-decoration (decoration)
  "DECORATION's id is gone: unlink it from its toplevel and manager."
  (let ((toplevel (zxdg-toplevel-decoration-v1-toplevel decoration)))
    (when (and toplevel (eq (xdg-toplevel-decoration toplevel) decoration))
      (setf (xdg-toplevel-decoration toplevel) nil)))
  (setf (zxdg-toplevel-decoration-v1-toplevel decoration) nil
        (zxdg-toplevel-decoration-v1-manager decoration) nil))

(defmethod zxdg-toplevel-decoration-v1.destroy ((decoration zxdg-toplevel-decoration-v1))
  "Destroy DECORATION and return the toplevel to the mode it had before it asked.

The mode the toplevel asked for is kept on the toplevel, so a client that destroys its
decoration and creates another keeps its preference; what goes is the handle."
  (destroy-decoration decoration)
  (destroy-resource decoration))

(defmethod zxdg-toplevel-decoration-v1.set-mode ((decoration zxdg-toplevel-decoration-v1)
                                                 mode)
  "Answer a client's request for MODE.

MODE is a zxdg_toplevel_decoration_v1.mode value.  The request is recorded on the
toplevel and the compositor's policy answers it; a compositor with no policy of its own
agrees, which is the default.  A value the enum does not define is invalid_mode, and a
toplevel that has already been destroyed is orphaned.  Returns the mode in force."
  (let* ((client (resource-client decoration))
         (toplevel (zxdg-toplevel-decoration-v1-toplevel decoration))
         (keyword (decoration-mode-keyword mode)))
    (when (or (null toplevel) (resource-destroyed-p toplevel))
      (protocol-error client (resource-id decoration)
                      +zxdg-toplevel-decoration-v1-error-orphaned+
                      "this decoration's xdg_toplevel no longer exists"))
    (unless keyword
      (protocol-error client (resource-id decoration)
                      +zxdg-toplevel-decoration-v1-error-invalid-mode+
                      "~D is not a decoration mode; 1 is client-side, 2 is server-side"
                      mode))
    (setf (xdg-toplevel-decoration-mode toplevel) keyword)
    (configure-decoration decoration
                          (toplevel-decoration-mode-answer (toplevel-surface toplevel)
                                                           toplevel keyword))))

(defmethod zxdg-toplevel-decoration-v1.unset-mode ((decoration zxdg-toplevel-decoration-v1))
  "Forget the client's preference and configure the compositor's default.

The default is server-side: the compositor draws frames, so it draws them for a window
that has not said otherwise.  Returns the mode in force."
  (let* ((client (resource-client decoration))
         (toplevel (zxdg-toplevel-decoration-v1-toplevel decoration)))
    (when (or (null toplevel) (resource-destroyed-p toplevel))
      (protocol-error client (resource-id decoration)
                      +zxdg-toplevel-decoration-v1-error-orphaned+
                      "this decoration's xdg_toplevel no longer exists"))
    (setf (xdg-toplevel-decoration-mode toplevel) nil)
    (configure-decoration decoration
                          (toplevel-decoration-mode-answer (toplevel-surface toplevel)
                                                           toplevel nil))))
