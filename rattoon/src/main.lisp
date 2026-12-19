;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; rattoon's command line: start a session, run it, and stop it on the way out.
;;;;
;;;; The command line is the one interface that must work before there is a REPL to
;;;; attach to, so it stays small and hand-written.  It chooses where the pixels go
;;;; -- memory, a window in the current session, or a VT -- and everything else has a
;;;; default that is right for a compositor started inside another session.

(in-package #:cl-user)

(in-package #:rattoon)

(defparameter +usage+
  "Usage: rattoon [OPTIONS]

  --headless            draw into memory; input comes from injection (a test backend)
  --nested              run as a window inside the compositor in WAYLAND_DISPLAY
  --drm                 take a VT: a seat, the card it hands out, and that screen
  --gl                  draw with the GPU (EGL/GLES2); this is the default, and the flag
                        is accepted so an older command line keeps working
  --no-gl               draw with the reference renderer (pixman) instead of the GPU
  --card PATH           the card to take with --drm (default: the first card with a
                        connector plugged into it, which is not card0 on every machine)
  --connector NAME      which output of it to program; with none, every connected
                        connector becomes a screen, the first one first
  --parent PATH         the parent's socket (implies --nested)
  --size WxH            output size in layout pixels (default 1280x800)
  --scale N             device pixels per layout pixel (default 1); 1.5 or 3/2 is
                        a fractional scale, and a 4K panel at 2 is 1920x1080
  --workspaces N        how many workspaces each output has (default 9)
  --seat NAME           the seat to take with --drm (default seat0)
  --display NAME        the name of our socket (default rattoon-1)
  --runtime-dir DIR     where the socket goes (default XDG_RUNTIME_DIR)
  --state-file PATH     where the current workspace is remembered
                        (default $XDG_STATE_HOME/rattoon/state.sexp; none disables)
  --restore-workspace   start on the workspace the state file remembers, instead of
                        on each output's first workspace
  --config PATH         the configuration file
                        (default $XDG_CONFIG_HOME/rattoon/init.lisp)
  --check-config [PATH] load the configuration (or PATH) and report errors; nothing starts
  --debug-config         let a configuration error into the debugger (a terminal)
  --eval-socket [PATH]  open the eval channel, a 0600 socket that takes Lisp forms
                        (default RATTOON_SOCKET or rattoon-eval.sock beside our socket)
  --eval-read-only      the eval channel refuses forms that name a command
  --eval-deadline SECS  how long one form may run (default 5)
  --slynk [PORT]        start a SLYNK server on 127.0.0.1:PORT (default 4005); needs slynk
  --help                this text

With no mode, rattoon takes the screen: it nests when WAYLAND_DISPLAY names a live
compositor and takes a VT otherwise, so `rattoon` from a text console is a session on
that console.  --headless draws into memory and has to be asked for.  A session draws
with the GPU: --no-gl asks for the reference renderer, and a machine whose EGL cannot be
opened is told so and falls back to it.
A nested session draws into the parent's buffers, so --no-gl is what it gets either way.  Alt+Escape quits, Alt+j and Alt+k focus the next and previous
window, and Alt with a digit from 1 to 9 shows that workspace.  SIGINT and SIGTERM stop
the session as Alt+Escape does, and SIGHUP reloads the configuration; a running session
also reloads when its configuration file changes on disk.  The running image is the
control surface: attach a REPL and call (RATTOON:WORKSPACES),
(RATTOON:SWITCH-WORKSPACE \"2\") and the rest.

A VT session drives every connected connector: each becomes a screen beside the last
one, and a cable plugged in or pulled out is noticed within a second, which adds or
removes a screen and lays the rest out again.
")

(defun parse-size (text)
  "WIDTHxHEIGHT as two integers, or an error a person can act on.

TEXT is the argument as typed.  Both dimensions must be positive integers.  Returns
WIDTH and HEIGHT."
  (let ((x (position #\x text)))
    (unless x
      (error "~S is not a size; the form is WIDTHxHEIGHT, for example 1280x800" text))
    (let ((width (parse-integer text :end x :junk-allowed t))
          (height (parse-integer text :start (1+ x) :junk-allowed t)))
      (unless (and width height (plusp width) (plusp height))
        (error "~S is not a size; both dimensions must be positive integers" text))
      (values width height))))

(defun parse-arguments (arguments)
  "ARGUMENTS as keyword arguments to START, or :HELP.

ARGUMENTS is the command-line tail as a list of strings.  Signals an error naming the
offending argument when an option is unknown or a value is missing.  The value none
for --state-file turns the state file off, and --restore-workspace asks for the
remembered workspace rather than the first one, which is the default.  GL is ON unless
--no-gl says otherwise: a compositor draws with the GPU, and --gl stays accepted because
a command line that names the default it already has is not a mistake (D229).  Returns
:HELP when --help was given."
  (let ((options '())
        (mode nil)
        (gl t)
        (help nil)
        (check nil)
        (check-path nil))
    (loop for rest on arguments
          for argument = (first rest)
          do (flet ((value ()
                      (or (second rest) (error "~A needs a value" argument)))
                    (skip ()
                      (setf rest (cdr rest))))
               (cond
                 ((string= argument "--headless") (setf mode :headless))
                 ((string= argument "--nested") (setf mode :nested))
                 ((string= argument "--drm") (setf mode :drm))
                 ((string= argument "--gl") (setf gl t))
                 ((string= argument "--no-gl") (setf gl nil))
                 ((string= argument "--card")
                  (setf options (list* :card (value) options))
                  (skip))
                 ((string= argument "--connector")
                  (setf options (list* :connector (value) options))
                  (skip))
                 ((string= argument "--parent")
                  (setf mode :nested)
                  (setf options (list* :parent-path (value) options))
                  (skip))
                 ((string= argument "--size")
                  (multiple-value-bind (width height) (parse-size (value))
                    (setf options (list* :width width :height height options)))
                  (skip))
                 ((string= argument "--scale")
                  (let ((scale (parse-scale-value (value))))
                    (unless scale
                      (error "~A is not a scale; it must be a positive number such as 2 or 1.5"
                             (value)))
                    (setf options (list* :scale scale options)))
                  (skip))
                 ((string= argument "--workspaces")
                  (let ((count (parse-integer (value) :junk-allowed t)))
                    (unless (and count (plusp count))
                      (error "~A is not a workspace count; it must be a positive integer"
                             (value)))
                    (setf options (list* :workspace-count count options)))
                  (skip))
                 ((string= argument "--seat")
                  (setf options (list* :seat-name (value) options))
                  (skip))
                 ((string= argument "--display")
                  (setf options (list* :display-name (value) options))
                  (skip))
                 ((string= argument "--runtime-dir")
                  (setf options (list* :runtime-dir (value) options))
                  (skip))
                 ((string= argument "--state-file")
                  (let ((path (value)))
                    (setf options (list* :state-file
                                         (unless (string-equal path "none") path)
                                         options)))
                  (skip))
                 ((string= argument "--restore-workspace")
                  (setf options (list* :restore-workspace t options)))
                 ((string= argument "--config")
                  (setf options (list* :config-path (value) options))
                  (skip))
                 ((string= argument "--check-config")
                  (setf check t)
                  (let ((next (second rest)))
                    (when (and next (plusp (length next))
                               (not (char= #\- (char next 0))))
                      (setf check-path next)
                      (skip))))
                 ((string= argument "--debug-config")
                  ;; Set before START, so a failure while reading or evaluating the file
                  ;; reaches the debugger instead of being reported.
                  (setf rattoon.init:*debug-config* t))
                 ((string= argument "--eval-socket")
                  ;; The value is optional: a path may follow, or nothing and the default.
                  (let ((next (second rest)))
                    (if (and next (plusp (length next))
                             (not (char= #\- (char next 0))))
                        (progn (setf options (list* :eval-socket next options)) (skip))
                        (setf options (list* :eval-socket t options)))))
                 ((string= argument "--eval-read-only")
                  ;; A guard without a channel is a request for the channel: turn it on.
                  (unless (getf options :eval-socket)
                    (setf options (list* :eval-socket t options)))
                  (setf options (list* :eval-read-only t options)))
                 ((string= argument "--eval-deadline")
                  (let ((seconds (let ((*read-eval* nil)) (ignore-errors (read-from-string (value))))))
                    (unless (and (realp seconds) (plusp seconds))
                      (error "~A is not a deadline; it must be a positive number of seconds"
                             (value)))
                    (setf options (list* :eval-deadline (float seconds 1.0) options)))
                  (skip))
                 ((string= argument "--slynk")
                  (let ((next (second rest))
                        (port 4005))
                    (when (and next (plusp (length next))
                               (not (char= #\- (char next 0))))
                      (setf port (or (parse-integer next :junk-allowed t)
                                     (error "~A is not a port" next)))
                      (skip))
                    (setf options (list* :slynk port options))))
                 ((string= argument "--help") (setf help t))
                 (t (error "unknown option ~S" argument)))))
    (cond
      (help :help)
      (check (list :check-config check-path))
      (t (list* :mode (or mode (default-mode)) :gl gl options)))))

(defun install-stop-signals (session)
  "Stop SESSION cleanly on SIGINT and SIGTERM, and return SESSION.

SIGHUP is not a stop signal: it reloads the configuration (SESSION's watcher), which is
what a person editing the file expects.  The reactor's signal handler runs inside a
cycle, so stopping there is safe: RUN returns, the caller's UNWIND-PROTECT gives the
screen back, and clients hear about it.  Signals are how a session started from a script
or a terminal ends when nobody is there to press Alt+Escape."
  (reactor:add-signal-handler
   (srv:display-reactor
    (cf:compositor-display (session-compositor session)))
   (list ffi:+sigint+ ffi:+sigterm+)
   :on-signal (lambda (message signal)
                (declare (ignore message))
                (srv:log-message :info "rattoon: signal ~D, stopping" signal)
                (cf:stop-compositor (session-compositor session))))
  session)

(defun main (&optional (arguments (uiop:command-line-arguments)))
  "Run rattoon from ARGUMENTS and return the exit code.

ARGUMENTS defaults to the process command line.  Returns 0 after a normal stop or after
--help, and 2 when the arguments or the session were refused."
  (handler-case
      (let ((options (parse-arguments arguments)))
        (cond
          ((eq options :help)
           (write-string +usage+) (finish-output) 0)
          ((eq (first options) :check-config)
           (rattoon.init:report-config-check (second options)))
          (t
            (let* ((slynk (getf options :slynk))
                   (options (if (member :slynk options) (remf options :slynk) options))
                   (session (apply #'start options)))
              (when slynk
                (start-slynk :port slynk))
              (start-logind-monitor (session-compositor session))
              ;; The session says which display it is, now that the socket is bound and
              ;; there is a name to say.  This belongs to the program and not to START for
              ;; the same reason the logind monitor does: a compositor built by a test
              ;; must not reach for the user manager, and only a person's session has
              ;; services outside it to tell.
              (publish-display-name
               (srv:display-name
                (cf:compositor-display (session-compositor session)))
               (xwayland-display (session-compositor session)))
              (install-stop-signals session)
              (format t "rattoon: ~A session on ~A, ~Dx~D, ~D workspace~:P~%"
                      (string-downcase (symbol-name (session-mode session)))
                      (srv:display-socket-path
                       (cf:compositor-display (session-compositor session)))
                      (output-width (focused-output (session-compositor session)))
                      (output-height (focused-output (session-compositor session)))
                      (length (output-workspaces
                               (focused-output (session-compositor session)))))
              (finish-output)
              (unwind-protect
                   (progn (run session) 0)
                (stop session)
                (format t "rattoon: stopped~%")
                (finish-output))))))
    (error (condition)
      (format *error-output* "rattoon: ~A~%" condition)
      (write-string +usage+ *error-output*)
      2)))
