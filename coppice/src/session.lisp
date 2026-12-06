;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Sessions: one compositor and the backend it draws through.
;;;;
;;;; A session is the unit of lifecycle.  It owns the compositor, and it owns whatever
;;;; the backend needed to make one: a nested session owns its parent connection and
;;;; its window in the parent, a session on a VT owns the seat, the card the seat
;;;; handed out, the screen, and the input driver reading the real devices.  STOP
;;;; gives all of it back in the order that keeps the screen correct, and START
;;;; unwinds a half-started session rather than leaving a seat opened or a screen
;;;; taken.
;;;;
;;;; Three modes share the policy in COMPOSITOR.lisp: :HEADLESS draws into memory,
;;;; :NESTED draws into a window of the compositor named by WAYLAND_DISPLAY, and
;;;; :DRM takes a VT and draws on the card's screen.

(in-package #:cl-user)

(in-package #:coppice)

(defclass session ()
  ((mode :initarg :mode :reader session-mode)
   (compositor :initarg :compositor :reader session-compositor)
   (nested :initarg :nested :initform nil :reader session-nested)
   (vt-output :initarg :vt-output :initform nil :reader session-vt-output)
   (seat :initarg :seat :initform nil :reader session-seat)
   (input :initarg :input :initform nil :reader session-input))
  (:documentation
   "A running coppice: its compositor and the backend behind it.

MODE is :HEADLESS, :NESTED or :DRM.  COMPOSITOR is the policy object, and the rest are
what that mode owns.  NESTED is the parent-side backend of a nested session, VT-OUTPUT
is the screen a VT session programmed, SEAT is the seat it opened, and INPUT is the
libinput driver reading the session's devices."))

(defmethod print-object ((session session) stream)
  (print-unreadable-object (session stream :type t)
    (format stream "~A on ~A"
            (string-downcase (symbol-name (session-mode session)))
            (srv:display-socket-path
             (cf:compositor-display (session-compositor session))))))

(defvar *session* nil
  "The running session, or NIL outside one.

START sets it and STOP clears it.  The control functions default to *COMPOSITOR*,
which a session sets too, so a REPL reaches the running compositor without naming it.")

(defun parent-socket-path (name)
  "Resolve NAME, a socket name or an absolute path, to the path a client connects to.

A session's own display is named (\"wayland-0\") and lives in $XDG_RUNTIME_DIR, so a
nested session that took WAYLAND_DISPLAY literally would look in the current
directory.  The rule is WAYLAND.IO:SOCKET-PATH's, because the parent created the
socket this has to find.  Returns the path, or NIL when NAME is NIL."
  (when name
    (wayland.io:socket-path :display-name name)))

(defun parent-socket-p (&optional (name (uiop:getenv "WAYLAND_DISPLAY")))
  "True when NAME names a socket that exists.

This is the default mode's question: a compositor started with no mode nests inside
the session it was started from when that session has a socket, and runs headless
otherwise."
  (let ((path (parent-socket-path name)))
    (and path (probe-file path) t)))

(defun install-vt-bindings (compositor seat)
  "Bind Ctrl+Alt+F1 through Ctrl+Alt+F12 to a VT switch on SEAT, and return COMPOSITOR.

A compositor that holds the keyboard has taken the kernel's console keys with it, so
it has to give the console back with a key of its own.  The switch is a request:
logind decides, and a refusal is logged rather than signalled, because a compositor
that crashed on an unanswerable switch request would lose the screen for good."
  (loop for vt from 1 to 12
        do (let ((vt vt))
             (cf:add-keybinding
              compositor (format nil "F~D" vt)
              (lambda ()
                (handler-case (seat:switch-session-to seat vt)
                  (error (condition)
                    (srv:log-message :warn "coppice: VT ~D was not granted: ~A"
                                     vt condition))))
              :modifiers (logior input:+modifier-control+ input:+modifier-mod1+)
              :description (format nil "switch to VT ~D" vt))))
  compositor)

;;; ---------------------------------------------------------------------------
;;; Watching the configuration file
;;; ---------------------------------------------------------------------------
;;
;; A session with a configuration file watches it: SIGHUP reloads on demand, and a
;; one-second poll notices an edit.  The poll is a write-date comparison rather than
;; inotify, because a date is one stat per second while inotify is a descriptor, a watch
;; set and an event queue for the same answer.  Both triggers run in the reactor, between
;; messages, so neither touches the model from a signal context.

(defparameter *config-poll-interval* 1.0
  "How often a running session asks whether its configuration file changed, in seconds.")

(defun config-watch-path (compositor)
  "The configuration file COMPOSITOR is running, or NIL when it has none."
  (let ((config (current-config compositor)))
    (and config (config-path config))))

(defun reload-config-from-watch (compositor path)
  "Reload COMPOSITOR's configuration from PATH, reporting a failure as a value.

A file that does not validate must not take the session with it: the error is logged and
the previous configuration stays in force.  Returns true when the new file was applied."
  (handler-case
      (progn
        (coppice.init:reload-config-for
         compositor path
         :known-workspaces (workspace-names (length (workspaces))))
        t)
    (error (condition)
      (srv:log-message :warn "config: ~A was not applied: ~A"
                       (namestring path) condition)
      nil)))

(defun poll-config-file (compositor)
  "Reload COMPOSITOR's configuration when the file has changed since the last look.

The date is remembered before the attempt, so a file that does not validate is reported
once rather than every second; editing it again gives it a new date and another try.
Returns true when a reload was applied, NIL when nothing changed or the file was
refused."
  (let ((path (config-watch-path compositor)))
    (when path
      (let ((date (ignore-errors (file-write-date path))))
        (unless (eql date (compositor-config-watch-date compositor))
          (setf (compositor-config-watch-date compositor) date)
          (when (reload-config-from-watch compositor path)
            (srv:log-message :info "config: reloaded after a change on disk")
            t))))))

(defun reload-on-sighup (compositor)
  "Reload COMPOSITOR's configuration on SIGHUP; returns true when one was applied.

A session with no configuration file says so once and does nothing; a file that does not
validate is logged and the session keeps what it had.  This is what the signal handler
runs, and what a test calls instead of signalling the process."
  (let ((path (config-watch-path compositor)))
    (if path
        (let ((applied (reload-config-from-watch compositor path)))
          (when applied (srv:log-message :info "config: reloaded on SIGHUP"))
          applied)
        (progn
          (srv:log-message :info
                           "config: SIGHUP, but this session has no configuration file")
          nil))))

(defun install-config-watch (session)
  "Arrange SIGHUP and the file poll for SESSION; returns SESSION.

The handler and the timer live in the session's reactor, so both are safe points like
any other command; a session without a configuration file gets the SIGHUP handler (which
says there is nothing to reload) and no timer."
  (let* ((compositor (session-compositor session))
         (reactor (srv:display-reactor (cf:compositor-display compositor)))
         (path (config-watch-path compositor)))
    (reactor:add-signal-handler
     reactor (list ffi:+sighup+)
     :on-signal (lambda (message signal)
                  (declare (ignore message signal))
                  (reload-on-sighup compositor)))
    (when path
      (setf (compositor-config-watch-date compositor)
            (ignore-errors (file-write-date path))
            (compositor-config-watch-timer compositor)
            (reactor:add-timer reactor *config-poll-interval*
                               (lambda (timer)
                                 (declare (ignore timer))
                                 (poll-config-file compositor))
                               :repeat *config-poll-interval*)))
    session))

(defun stop-config-watch (session)
  "Take SESSION's configuration timer out of its reactor; returns SESSION."
  (let* ((compositor (session-compositor session))
         (timer (compositor-config-watch-timer compositor)))
    (when timer
      (reactor:cancel-timer (srv:display-reactor
                             (cf:compositor-display compositor))
                            timer)
      (setf (compositor-config-watch-timer compositor) nil)))
  session)

(defun start (&key (mode :headless)
                   width height (scale 1) (workspace-count 9)
                   (grouping :desktops) (lifecycle :fixed) (minimum 1)
                   (background #xFF000000)
                   (output-name "output-1")
                   display-name
                   runtime-dir
                   parent-path
                   pump
                   (card "/dev/dri/card0") connector crtc-id
                   (seat-name "seat0")
                   (renderer nil)
                   (gl nil)
                   (state-file :default)
                   (config-path :default))
  "Start coppice and return its SESSION.

MODE is :HEADLESS (the default), :NESTED or :DRM.  WIDTH and HEIGHT are the output's
layout size and SCALE is device pixels per layout coordinate; each mode supplies a
default when they are NIL.  WORKSPACE-COUNT is how many groups the output starts with, GROUPING is the output's
grouping model (:DESKTOPS or :TAGS), and LIFECYCLE with MINIMUM says whether that set is
fixed or grown and pruned as clients come and go (D142, D147).
BACKGROUND is the premultiplied 0xAARRGGBB colour the frame is cleared to.

OUTPUT-NAME is what the output is called, which is what a configuration's (output ...)
section and a rule's :OUTPUT key match, and what the state file remembers a group under.
A :DRM session names the output after the connector it programmed whatever OUTPUT-NAME
says, because that is the name a person and a configuration know the screen by; the
other modes have no connector, so they keep the default.

DISPLAY-NAME and RUNTIME-DIR name the socket clients connect to.  A nested session
needs a parent, taken from PARENT-PATH or WAYLAND_DISPLAY.  PUMP is the nested
session's escape hatch when the parent runs in the same image.

CARD, CONNECTOR, CRTC-ID and SEAT-NAME are the VT session's choices: the card to take
from the seat, which connector to program (the first connected one by default), the
CRTC to use, and the seat's name.  RENDERER is the renderer to draw with, and GL asks
for the GPU renderer when there is one.

STATE-FILE is where the current workspaces are remembered and defaults to
DEFAULT-STATE-FILE; NIL starts a session that writes no state, which is what a test
wants.  CONFIG-PATH is the configuration file and defaults to DEFAULT-CONFIG-FILE; a
missing default file means the built-in defaults, while a named file that does not
exist or does not validate is an error before any session is created.  NIL starts a
session with no configuration file at all.

Signals an error, after tearing down anything it had already opened, when the parent
is missing, the seat is refused, or the screen cannot be programmed."
  (let* ((state-path (if (eq state-file :default) (default-state-file) state-file))
         (config (coppice.init:config-for-start config-path workspace-count)))
    (let ((session
           (ecase mode
      (:headless
       (let ((compositor (make-coppice
                          :width (or width 1280) :height (or height 800)
                          :scale scale :workspace-count workspace-count
                          :grouping grouping :lifecycle lifecycle :minimum minimum
                          :output-name output-name
                          :background background
                          :display-name (or display-name "coppice-1")
                          :runtime-dir runtime-dir
                          :renderer (or renderer
                                        (when gl (gles2:make-gles2-renderer)))
                          :state-file state-path)))
         (make-instance 'session :mode :headless :compositor compositor)))
      (:nested
       (let* ((parent (parent-socket-path (or parent-path
                                              (uiop:getenv "WAYLAND_DISPLAY"))))
              (backend nil))
         (unless parent
           (error "a nested session needs a parent: --parent PATH, or WAYLAND_DISPLAY in the environment"))
         (handler-case
             (progn
               (setf backend (nested:start-nested
                              :parent-path parent
                              :width (or width 1280) :height (or height 800)
                              :scale scale
                              :display-name (or display-name "coppice-1")
                              :runtime-dir (or runtime-dir
                                               (uiop:getenv "XDG_RUNTIME_DIR"))
                              :compositor-class 'coppice-compositor
                              :pump pump))
               (initialize-coppice (nested:nested-compositor backend)
                                   :width (or width 1280) :height (or height 800)
                                   :workspace-count workspace-count
                                   :grouping grouping :lifecycle lifecycle
                                   :minimum minimum
                                   :name output-name
                                   :state-file state-path)
               (make-instance 'session :mode :nested
                                      :compositor (nested:nested-compositor backend)
                                      :nested backend))
           (error (condition)
             (when backend
               (let ((compositor (ignore-errors (nested:nested-compositor backend))))
                 (when (and compositor (eq compositor *compositor*))
                   (setf *compositor* nil)))
               (ignore-errors (nested:stop-nested backend)))
             (error condition)))))
      (:drm
       (let ((seat nil) (output nil) (input nil) (compositor nil))
         (handler-case
             (progn
               (setf seat (handler-case
                              (seat:open-session :name seat-name)
                            (seat:session-error (condition)
                              (error "a VT session needs a seat this user may take, and this one was refused (~A): run coppice --drm from a text console, not from inside a compositor that already owns the screen"
                                     condition))))
               (setf output (vt:open-vt-output seat :path card :connector connector
                                                    :crtc-id crtc-id :renderer renderer))
               (unless (vt:vt-output-enabled-p output)
                 (error "the seat opened but is not enabled yet (state ~A): a VT session needs a seat that is usable now"
                        (seat:session-state-string seat)))
               (let* ((device-width (vt:vt-output-width output))
                      (device-height (vt:vt-output-height output))
                      (layout-width (or width (max 1 (floor device-width scale))))
                      (layout-height (or height (max 1 (floor device-height scale)))))
                 (setf compositor
                       (make-coppice
                        :width layout-width :height layout-height
                        :scale scale :workspace-count workspace-count
                        :grouping grouping :lifecycle lifecycle :minimum minimum
                        :output-name (or (vt:vt-output-connector-name output)
                                         output-name)
                        :background background
                        :scanout-formats (vt:vt-output-scannable-formats output)
                        :scanout-device (drm:drm-device-number card)
                        :main-device (drm:drm-render-node-number card)
                        :display-name (or display-name "coppice-1")
                        :runtime-dir runtime-dir
                        :renderer (or renderer (cf.render:reference-renderer))
                        :state-file state-path))
                 (vt:install-vt-frame-hooks compositor output)
                 (seat:add-session-enable-hook
                  seat (lambda (session)
                         (declare (ignore session))
                         (cf:request-frame compositor)))
                 (setf input (cf:start-input compositor :session seat))
                 (install-vt-bindings compositor seat)
                 (make-instance 'session :mode :drm :compositor compositor
                                        :vt-output output :seat seat :input input)))
           (error (condition)
             (when input (ignore-errors (cf:stop-input input)))
             (when output (ignore-errors (vt:close-vt-output output)))
             (when compositor
               (when (eq compositor *compositor*) (setf *compositor* nil))
               (ignore-errors (srv:close-display (cf:compositor-display compositor))))
             (when seat (ignore-errors (seat:close-session seat)))
             (error condition))))))))
      (when config
        (apply-config (session-compositor session) config))
      (setf *session* session)
      ;; Startup hooks run once the session can draw and its configuration is in force:
      ;; a hook that maps a window or reads a workspace should see both.
      (coppice.init:run-hooks coppice.init:*startup-hook* (session-compositor session))
      (install-config-watch session)
      session)))

(defun advance (session &key (timeout 0.05))
  "Run one cycle of SESSION and return it.

The cycle waits up to TIMEOUT seconds for work.  A nested session reads its parent and
then runs its own display; every other session runs its display, and a VT session also
dispatches its seat first, because a VT switch that has already been decided has to
apply to this cycle's frame.  After the cycle, a window that went away leaves its
workspace and the remaining windows are laid out again, and a nested window resized by
its parent gets a new layout."
  (let ((compositor (session-compositor session))
        (nested (session-nested session))
        (seat (session-seat session)))
    (cond
      (nested (nested:nested-dispatch nested :timeout timeout))
      (t
       (when seat
         (seat:dispatch-session seat :timeout 0))
       (srv:run-once (cf:compositor-display compositor) :timeout timeout)))
    (let ((changed (or (sync-output-size compositor)
                       (prune-workspaces compositor))))
      (when changed
        (apply-layout compositor)
        (let ((workspace (current-workspace compositor)))
          (when workspace
            (let ((focus (workspace-focused workspace)))
              (cf:focus-surface compositor (and (live-window-p focus) focus)))))))
    ;; A lock client that has exited is noticed here, once per cycle, rather than when
    ;; the next lock is wanted: a lock screen that died has to be in the log.
    (supervise-lock-client compositor)
    ;; And logind's signals are read here, for the same reason: a sleep or a lock request
    ;; that arrived while the compositor was drawing is acted on at the end of the cycle.
    (poll-logind-monitor compositor))
  session)

(defun run (session &key (timeout 0.05))
  "Run SESSION until it is asked to stop, and return it.

It stops on Alt+Escape, on a stop signal, when a nested session's parent closes the
window or goes away, and when REACTOR:REQUEST-STOP is called.  TIMEOUT is how long
each cycle waits for work, in seconds."
  (let ((reactor (srv:display-reactor
                  (cf:compositor-display (session-compositor session))))
        (nested (session-nested session)))
    (loop until (or (reactor:stopped-p reactor)
                    (and nested (nested:nested-closing-p nested)))
          do (advance session :timeout timeout)))
  session)

(defun stop (session)
  "Stop SESSION, give back what it owns and return it.

The state is written first, while the model is still whole.  Then the screen goes
back: the input driver stops, a VT session closes its output -- which restores the
CRTC and gives the seat up -- and a nested session destroys its window in the parent
before its own display and buffers.  The seat and the display close last.  Every step
is independent, so one failing cleanup does not leave the rest undone, and stopping
twice finds the work already done."
  (when session
    (let ((compositor (session-compositor session))
          (input (session-input session))
          (vt-output (session-vt-output session))
          (seat (session-seat session))
          (nested (session-nested session)))
      (ignore-errors (save-state compositor))
      (stop-config-watch session)
      (stop-logind-monitor compositor)
      (when input
        (ignore-errors (cf:stop-input input)))
      (when vt-output
        (ignore-errors (vt:close-vt-output vt-output)))
      (when nested
        (ignore-errors (nested:stop-nested nested)))
      (when seat
        (ignore-errors (seat:close-session seat)))
      (let ((display (cf:compositor-display compositor)))
        (unless (srv:display-closed-p display)
          (ignore-errors (cf:stop-compositor compositor))
          (ignore-errors (srv:close-display display))))
      (when (eq session *session*) (setf *session* nil))
      (when (eq compositor *compositor*) (setf *compositor* nil))
      ;; The shaped-text cache is per process and the session that filled it is
      ;; over; a later session starts with its own titles.
      (ignore-errors (text:clear-cache))))
  session)
