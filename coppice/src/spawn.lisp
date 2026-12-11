;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; SPAWN: start a program in this session, the way a configuration's startup hook and
;;;; bindings want to.
;;;;
;;;; A spawned program is not supervised, unlike the lock client: a terminal, a bar or a
;;;; wallpaper outlives a configuration reload, and a compositor that remembered every
;;;; process it had ever started would be a process manager.  The returned process object
;;;; is the caller's to ignore.
;;;;
;;;; The environment is the lock client's -- this session's WAYLAND_DISPLAY and
;;;; XDG_RUNTIME_DIR -- so a nested session's terminal connects to the inner compositor
;;;; rather than to the parent it was started from -- plus whatever the configuration's
;;;; SET-ENVIRONMENT-VARIABLES adds: a program started by a binding or a bar inherits the
;;;; variables that tell its toolkit to speak Wayland, which on a compositor with no
;;;; Xwayland is the only way it can run at all.  A program that cannot be started is
;;;; logged and answered with NIL: a bar that is not installed must not stop a startup
;;;; hook that also starts other things.

(in-package #:cl-user)

(in-package #:coppice)

(defvar *spawner* nil
  "The call SPAWN uses to start a program, or NIL for UIOP:LAUNCH-PROGRAM.

A function of a command -- the list of words to run -- followed by UIOP's launch
keywords, answering a process object; that is, exactly the arguments UIOP:LAUNCH-PROGRAM
takes.  A test replaces it to record what a configuration asked for without forking the
test image.")

(defun program-found-p (program)
  "Whether PROGRAM names a file on PATH, or a path that exists.

A configuration checks this before spawning an optional program -- a bar or a wallpaper
that a fresh machine may not have -- so a missing one costs a silent skip rather than a
warning in the log.  A name with a slash is a path and is probed as it is; a bare name is
looked for in each PATH directory.  Returns true or NIL."
  (and (stringp program) (plusp (length program))
       (if (find #\/ program)
           (and (probe-file program) t)
           (loop for directory in (uiop:split-string (or (uiop:getenv "PATH") "")
                                                     :separator ":")
                 for path = (and (plusp (length directory))
                                 (merge-pathnames program
                                                  (uiop:ensure-directory-pathname directory)))
                 when (and path (probe-file path))
                   return t))))

(defun spawn (program &rest arguments)
  "Start PROGRAM with ARGUMENTS in this session's environment; return its process or NIL.

PROGRAM is the executable's name, looked up on PATH, and ARGUMENTS are the words after it.
The program is started through ENV with this session's WAYLAND_DISPLAY and
XDG_RUNTIME_DIR and the rest of the environment untouched, and is not waited for.  A
failure to start is logged at warning level and answered with NIL, because one missing
program must not stop the rest of a startup hook."
  (handler-case
      (let ((launcher (or *spawner* #'uiop:launch-program))
            (environment (current-spawn-environment)))
        ;; The whole word list is one argument: UIOP's launcher takes its command first
        ;; and its keywords after it, so a flattened list would read ENV's words as
        ;; keywords and refuse the call.
        (apply launcher
               (append (list (append (list "/usr/bin/env") environment
                                     (list program) arguments))
                       (list :wait nil :output :interactive
                             :error-output :interactive))))
    (error (condition)
      (srv:log-message :warn "spawn: ~A did not start: ~A" program condition)
      nil)))

(defun spawn-command (command)
  "Start COMMAND, a non-empty list of words, and return its process or NIL.

This is the SPAWN command a binding may name, so a configuration can launch a program
without defining a command for it:

    (define-key \"Super+Return\" (spawn \"kitty\"))
    (define-key \"Super+e\"      (spawn \"emacsclient\" \"-c\"))"
  (apply #'spawn command))

;;; ---------------------------------------------------------------------------
;;; Configuring the environment of started programs
;;; ---------------------------------------------------------------------------

(defun set-environment-variables (&rest pairs)
  "Set the variables every program this session starts is given.

PAIRS are alternating names and values:

    (set-environment-variables \"MOZ_ENABLE_WAYLAND\" \"1\"
                               \"GDK_BACKEND\" \"wayland\")

A single alist of (NAME . VALUE) is accepted too.  The variables belong to the session,
not to this Lisp process: SPAWN and the lock launcher put them in the environment of
the programs they start."
  (let* ((compositor (config-compositor))
         (alist (if (and (= (length pairs) 1)
                         (config-proper-list-p (first pairs))
                         (every #'consp (first pairs)))
                    (copy-tree (first pairs))
                    (progn
                      (when (oddp (length pairs))
                        (error "SET-ENVIRONMENT-VARIABLES takes name/value pairs"))
                      (loop for (name value) on pairs by #'cddr
                            collect (cons name value))))))
    (setf (compositor-environment compositor) alist)
    alist))
