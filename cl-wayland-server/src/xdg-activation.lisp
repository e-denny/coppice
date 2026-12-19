;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; xdg-activation version 1 on the server side: xdg_activation_v1 and
;;;; xdg_activation_token_v1.
;;;;
;;;; The protocol is a one-shot capability passed between clients.  A client that
;;;; wants to bring another client's window forward asks for a token, fills in the
;;;; serial and seat of the input event that caused it, names an application id or
;;;; a requesting surface, and commits.  The compositor answers with a token string,
;;;; or with the empty string when the request is not acceptable.  The string is
;;;; then handed to the client to be activated -- through the environment, a D-Bus
;;;; activation, or any other channel -- which redeems it with an activate request.
;;;;
;;;; The token table lives on the display, not on the object: the whole point is
;;;; that a different client redeems it.  A token is single-use, expires, and is
;;;; only issued for a serial the display still recognises.  What "activate" means
;;;; for a surface is the compositor's answer, and ACTIVATION-REQUESTED is the hook
;;;; it answers through.
;;;;
;;;; An empty token is the protocol's way of saying "this request is not acceptable
;;;; and nothing will come of it": a client is expected to keep going, so the
;;;; request is not an error and the connection stays up.

(in-package #:wayland.server)

(defconstant +xdg-activation-version+ 1
  "The newest xdg_activation_v1 version implemented.  There is only one.")

(defparameter +activation-token-lifetime+ 30
  "How long an issued activation token stays redeemable, in seconds.

A token is meant to be passed to a child process as it starts, so the window for
using it is short in practice.  Expiry is what keeps the table bounded in a
session that creates tokens it never uses.")

;;; ---------------------------------------------------------------------------
;;; The global
;;; ---------------------------------------------------------------------------

(defun add-activation-global (display &key (version +xdg-activation-version+))
  "Register xdg_activation_v1 on DISPLAY and return the GLOBAL.

VERSION is advertised to every client; there is only one version."
  (add-global display
              :interface "xdg_activation_v1"
              :version version
              :resource-class 'xdg-activation-v1))

;;; ---------------------------------------------------------------------------
;;; What a compositor knows and the server does not
;;; ---------------------------------------------------------------------------

(defgeneric activation-requested (activation surface)
  (:documentation
   "SURFACE has been activated with a token issued by ACTIVATION.

ACTIVATION is the xdg_activation_v1 the request arrived on and SURFACE the
wl_surface it named, already checked to belong to the same client.  A compositor
answers by showing the surface's window and giving it focus; the token has
already been redeemed, so the request is not repeated.

The default does nothing and logs it, which is the honest answer for a server
with no windows to raise.")
  (:method (activation surface)
    (declare (ignore activation))
    (log-message :debug "surface ~D activated, but this server has no windows to show"
                 (resource-id surface))
    nil))

;;; ---------------------------------------------------------------------------
;;; The activation object
;;; ---------------------------------------------------------------------------

(defmethod xdg-activation-v1.destroy ((activation xdg-activation-v1))
  "Destroy ACTIVATION; the tokens it made stay valid, as the protocol says."
  (destroy-resource activation))

(defmethod xdg-activation-v1.get-activation-token ((activation xdg-activation-v1))
  "Make a token object for ACTIVATION's client and return it.

The object inherits the activation global's version and holds the fields the
setters write until commit turns them into a token string."
  (allocate-resource (resource-client activation)
                     (resolve-interface "xdg_activation_token_v1")
                     :version (resource-version activation)
                     :class 'xdg-activation-token-v1))

(defmethod xdg-activation-v1.activate ((activation xdg-activation-v1) token surface)
  "Redeem TOKEN for SURFACE, and let the compositor show it.

TOKEN is the string a previous token commit answered with; an unknown, expired
or already redeemed string is ignored, which the protocol allows and which is
what a client passing on a stale token looks like.  SURFACE must be a wl_surface
from this connection.  Returns the value of ACTIVATION-REQUESTED."
  (let ((client (resource-client activation)))
    (unless (and (typep surface 'surface)
                 (eq client (resource-client surface)))
      (protocol-error client (resource-id activation) +error-invalid-object+
                      "activate needs a wl_surface from this connection"))
    (if (redeem-activation-token (client-display client) token)
        (activation-requested activation surface)
        (progn
          (log-message :debug "client ~D: activation token rejected" (client-id client))
          nil))))

;;; ---------------------------------------------------------------------------
;;; The token object
;;; ---------------------------------------------------------------------------

(defmethod xdg-activation-token-v1.set-serial ((token xdg-activation-token-v1)
                                               serial seat)
  "Record the input event TOKEN is being made for: SERIAL on SEAT.

SEAT must be a wl_seat from the same connection.  The serial is checked at
commit, so a client may set it in any order.  Returns NIL."
  (let ((client (resource-client token)))
    (unless (and (typep seat 'seat-resource)
                 (eq client (resource-client seat)))
      (protocol-error client (resource-id token) +error-invalid-object+
                      "set_serial needs a wl_seat from this connection"))
    (setf (xdg-activation-token-v1-serial token) serial
          (xdg-activation-token-v1-seat token) seat))
  nil)

(defmethod xdg-activation-token-v1.set-app-id ((token xdg-activation-token-v1) app-id)
  "Record the application id the token is being made for.  Returns NIL."
  (setf (xdg-activation-token-v1-app-id token) app-id)
  nil)

(defmethod xdg-activation-token-v1.set-surface ((token xdg-activation-token-v1)
                                                surface)
  "Record the surface the activation was requested from, when there is one.

SURFACE must be a wl_surface from the same connection.  Returns NIL."
  (let ((client (resource-client token)))
    (unless (and (typep surface 'surface)
                 (eq client (resource-client surface)))
      (protocol-error client (resource-id token) +error-invalid-object+
                      "set_surface needs a wl_surface from this connection"))
    (setf (xdg-activation-token-v1-surface token) surface))
  nil)

(defmethod xdg-activation-token-v1.commit ((token xdg-activation-token-v1))
  "Answer TOKEN's request with a token string, or with the empty string.

The serial, when one was given, has to be in the display's recent window; a
request without a serial is a launch rather than a reaction to input and is
accepted, as the protocol describes.  A second commit on one object is
already_used.  Returns the token string, or NIL for an invalid request."
  (let* ((client (resource-client token))
         (display (client-display client)))
    (when (xdg-activation-token-v1-committed-p token)
      (protocol-error client (resource-id token)
                      +xdg-activation-token-v1-error-already-used+
                      "this token object has already been committed"))
    (setf (xdg-activation-token-v1-committed-p token) t)
    (let* ((seat (xdg-activation-token-v1-seat token))
           (serial (xdg-activation-token-v1-serial token))
           (acceptable (or (null seat)
                           (valid-serial-p (seat-resource-seat seat) serial)))
           (string (and acceptable (issue-activation-token display))))
      (xdg-activation-token-v1.done token (or string ""))
      (log-message :debug "client ~D: activation token ~:[refused~;issued~]"
                   (client-id client) string)
      string)))

(defmethod xdg-activation-token-v1.destroy ((token xdg-activation-token-v1))
  "Destroy TOKEN; a token string it already answered with stays valid."
  (destroy-resource token))

;;; ---------------------------------------------------------------------------
;;; The token table
;;; ---------------------------------------------------------------------------

(defun issue-activation-token (display)
  "Record a new token string for DISPLAY and return it.

The string mixes a per-display counter with a random part, so it is unique and
not guessable; nothing else about it is meaningful, because the table is the only
place it is looked up.  The lifetime counts from now.  Returns the string."
  (let ((string (format nil "rattoon-~8,'0X-~8,'0X"
                        (incf (display-activation-token-count display))
                        (random #x100000000))))
    (setf (display-activation-tokens display)
          (acons string (+ (monotonic-now) +activation-token-lifetime+)
                 (prune-activation-tokens (display-activation-tokens display))))
    string))

(defun prune-activation-tokens (tokens)
  "TOKENS without the ones whose lifetime has run out.

TOKENS is the display's (STRING . EXPIRY) list and the clock is the monotonic one.
Returns the surviving list."
  (let ((now (monotonic-now)))
    (remove-if (lambda (entry) (<= (cdr entry) now)) tokens)))

(defun redeem-activation-token (display string)
  "Remove STRING from DISPLAY's table and return true if it was there.

Expired entries are dropped on the way through, so a table nobody redeems from
still shrinks.  Returns NIL for an empty string, which is what an unacceptable
token commit answered with."
  (when (and (stringp string) (plusp (length string)))
    (let ((tokens (prune-activation-tokens (display-activation-tokens display))))
      (setf (display-activation-tokens display) tokens)
      (let ((entry (assoc string tokens :test #'string=)))
        (when entry
          (setf (display-activation-tokens display)
                (remove entry tokens :test #'eq))
          t)))))
