;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The lock client: who holds the session when it has been left alone too long.
;;;;
;;;; ext-session-lock makes a lock a client's, so a compositor cannot lock itself: it
;;;; starts a program, and that program asks for the lock, draws the lock surfaces and
;;;; asks for the unlock when it is satisfied with the person at the keyboard.  This file
;;;; is the launcher and the supervision, and nothing about the lock protocol, which is
;;;; cl-wayland-server's and the framework's.
;;;;
;;;; The child is started through ENV with this compositor's WAYLAND_DISPLAY and
;;;; XDG_RUNTIME_DIR and the rest of the environment untouched: a lock client started
;;;; with the parent session's socket would lock some other compositor, or none.
;;;;
;;;; A client that exits is noticed once per cycle.  A lock client that dies while the
;;;; session is locked leaves it locked -- that is the protocol's own safe default -- so
;;;; the exit is an error in the log and nothing else can be done about it from here.

(in-package #:coppice)

;;; ---------------------------------------------------------------------------
;;; The child, as far as this file needs to know it
;;; ---------------------------------------------------------------------------
;;
;; Two questions and a seam.  A launcher returns an object that answers them, which is
;; what QLOT's process-info does; a test returns a recorder instead, because a test image
;; must not fork (a child image launched from inside the test process corrupted SBCL's
;; heap).

(defgeneric lock-client-alive-p (process)
  (:documentation
   "Whether PROCESS, a started lock client, is still running.

PROCESS is whatever LAUNCH-LOCK-CLIENT returned.  The default is UIOP's answer for a
child it started, and a test may pass its own object with its own method.")
  (:method (process)
    (uiop:process-alive-p process)))

(defgeneric lock-client-exit-code (process)
  (:documentation
   "The exit code of PROCESS, a lock client that has stopped.

Only meaningful after LOCK-CLIENT-ALIVE-P has answered NIL.  The default waits for the
child, which returns at once because it has already exited, so the code is available
for the log line rather than lost.")
  (:method (process)
    (uiop:wait-process process)))

;;; ---------------------------------------------------------------------------
;;; Starting one
;;; ---------------------------------------------------------------------------

(defun lock-client-environment (compositor)
  "The environment words that point a lock client at COMPOSITOR, as a list of strings.

Both words are needed and neither is optional.  WAYLAND_DISPLAY is this session's socket
name, not the one the compositor was started from, because a nested session's client has
to connect to the inner compositor.  XDG_RUNTIME_DIR is the directory that socket lives
in, taken from the socket's own path rather than from the environment, so a session
started with --runtime-dir hands its client the same directory it is using."
  (let* ((display (cf:compositor-display compositor))
         (socket (srv:display-socket-path display))
         (directory (string-right-trim
                     "/" (namestring (uiop:pathname-directory-pathname socket)))))
    (list (format nil "WAYLAND_DISPLAY=~A" (srv:display-name display))
          (format nil "XDG_RUNTIME_DIR=~A" directory))))

(defun xwayland-environment (compositor)
  "The environment word that points a child at COMPOSITOR's X11 display, or NIL.

The compositor owns the X11 listening socket and its display number while managed
Xwayland is enabled; a child gets DISPLAY only when there is such a display to point
at, so a session with Xwayland off inherits whatever DISPLAY it was started with."
  (let ((display (and compositor (compositor-xwayland-display compositor))))
    (when display
      (list (format nil "DISPLAY=~A" display)))))

(defun spawn-environment (compositor)
  "The environment words a program started for COMPOSITOR is given, as a list of strings.

The session's own variables come last, so a configuration that sets WAYLAND_DISPLAY by
mistake still gets a client that connects to this session, and every variable
SET-ENVIRONMENT-VARIABLES names comes before them.  With managed Xwayland enabled the
child also gets this session's DISPLAY after those, for the same reason.  A compositor
that never called the setter answers just the session's two variables, which is what
every spawn had before the setters existed."
  (append (loop for (name . value) in (compositor-environment compositor)
                collect (format nil "~A=~A" name value))
          (lock-client-environment compositor)
          (xwayland-environment compositor)))

(defun current-spawn-environment ()
  "The environment words for a program started now, or NIL outside a session.

The no-argument face of SPAWN-ENVIRONMENT, so a caller that just wants the current
session's words does not have to reach for the dynamic variable: NIL outside a session
means the child inherits this image's environment unchanged."
  (and *compositor* (spawn-environment *compositor*)))

(defun launch-lock-client (compositor command)
  "Start COMMAND, a program and its arguments, as COMPOSITOR's lock client.

COMMAND is a list of words such as (\"swaylock\" \"-f\").  The child is started through
ENV so that the two variables that name this session are set and nothing else about the
environment changes, and its output is the compositor's, so a lock client's own
diagnostics reach the same place the compositor's do.  Returns the process object that
LOCK-CLIENT-ALIVE-P and LOCK-CLIENT-EXIT-CODE answer for; signals an error when the
program cannot be started at all."
  (uiop:launch-program
   (append (list "/usr/bin/env") (spawn-environment compositor) command)
   :wait nil :output :interactive :error-output :interactive))

(defmethod cf:request-session-lock ((compositor coppice-compositor))
  "Start COMPOSITOR's lock command, unless one is already starting or the session is locked.

Returns true when a client was started, NIL when nothing was done.  The four refusals are
all silent in the sense that matters -- the caller asked for a lock and did not get one
-- but each says why in the log: the session is already locked, a client is still
starting, no program is configured, or the program could not be started at all.  A
command that starts and then fails is SUPERVISE-LOCK-CLIENT's business, not this
function's."
  (let ((command (compositor-lock-command compositor))
        (process (compositor-lock-process compositor)))
    (when (and process (not (lock-client-alive-p process)))
      (setf (compositor-lock-process compositor) nil
            process nil))
    (cond
      ((cf:compositor-locked-p compositor) nil)
      (process
       (srv:log-message :debug "lock: a client is already starting")
       nil)
      ((null command)
       (srv:log-message :info
                        "lock: no lock command is configured, so the session stays unlocked")
       nil)
      (t
       (let ((launcher (or (compositor-lock-launcher compositor)
                           #'launch-lock-client)))
         (handler-case
             (let ((started (funcall launcher compositor command)))
               (setf (compositor-lock-process compositor) started
                     (compositor-lock-process-locked-p compositor) nil)
               (srv:log-message :info "lock: started ~{~A~^ ~}" command)
               t)
           (error (condition)
             (srv:log-message :error "lock: ~{~A~^ ~} did not start: ~A"
                              command condition)
             (setf (compositor-lock-process compositor) nil)
             nil)))))))

(defun release-sleep-hold (compositor)
  "Let a sleep that has been waiting for COMPOSITOR's locked frame proceed.

Returns true when a waiting sleep was released.  The framework's monitor owns the
descriptor and decides nothing; a sleep is only waiting while PREPARE-FOR-SLEEP said a
frame was coming, so a lock taken for its own sake releases nothing and leaves the hold
for the next sleep."
  (let ((monitor (compositor-logind-monitor compositor)))
    (and monitor (cf:release-sleep-inhibitor monitor))))

(defmethod srv:session-lock-requested :after ((compositor coppice-compositor) lock)
  "Remember that the client this compositor started did get the lock, and let a waiting
sleep proceed.

The protocol hook is the one moment that knows the locked frame is on screen, so it is
also where a sleep logind is holding stops waiting.  The reason the supervisor's log line
gets the answer it does: a client that locks and then unlocks has succeeded, and must not
be reported as having exited without locking."
  (declare (ignore lock))
  (when (compositor-lock-process compositor)
    (setf (compositor-lock-process-locked-p compositor) t))
  (release-sleep-hold compositor)
  nil)

(defun lock-now (&optional (compositor *compositor*))
  "Lock the session now, if a program is configured for it; returns true when one started.

The (lock) command a binding may name calls this, so a key can lock the session without
waiting for the idle timeout.  It is the same attempt the timeout makes: the flag that
stops the timer asking again is set, so pressing the key twice starts one client."
  (and compositor (cf:lock-session compositor)))

;;; ---------------------------------------------------------------------------
;;; Noticing one that has gone
;;; ---------------------------------------------------------------------------

(defun supervise-lock-client (compositor)
  "Notice a lock client of COMPOSITOR that has exited, and return true when one had.

Called once per session cycle.  A client that has gone frees the slot, so a later
attempt may start another.  What the exit means depends on the lock: if the session is
locked, the protocol keeps it locked and the log says so at error level, because the
lock screen has died and this compositor will not quietly hand the session back.  If it
is not locked, the attempt failed and the next idle period tries again."
  (let ((process (compositor-lock-process compositor)))
    (when (and process (not (lock-client-alive-p process)))
      (setf (compositor-lock-process compositor) nil)
      (let ((code (ignore-errors (lock-client-exit-code process))))
        (cond
          ((cf:compositor-locked-p compositor)
           (srv:log-message :error
                            "lock: the lock client exited (~A) and the session stays locked"
                            code))
          ((compositor-lock-process-locked-p compositor)
           (srv:log-message :info
                            "lock: the lock client exited (~A) after unlocking" code))
          (t
           (srv:log-message :warn
                            "lock: the lock client exited without locking (~A)" code))))
      (setf (compositor-lock-process-locked-p compositor) nil)
      t)))

;;; ---------------------------------------------------------------------------
;;; Configuring the idle policy
;;; ---------------------------------------------------------------------------

(defun set-idle-policy (&rest options)
  "Set the idle policy: :timeout, :blank and :lock-command.

:TIMEOUT is how long the session may go untouched before a lock is asked for, :BLANK
how long before the screen goes black, and :LOCK-COMMAND the program that holds the
session, as a list of words.  A key left out leaves that part of the policy alone."
  (let* ((compositor (config-compositor))
         (plist (copy-list options)))
    (cf:set-idle-policy compositor
                        :timeout (getf plist :timeout)
                        :blank (getf plist :blank))
    (setf (compositor-lock-command compositor) (getf plist :lock-command))
    plist))
