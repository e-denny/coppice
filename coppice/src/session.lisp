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
   ;; Every connector this session drives, the first one first.  A card may offer more
   ;; than one, so a VT session owns screens rather than a screen; VT-OUTPUT is the
   ;; first of them, kept because that is the one a single-screen session names.
   (screens :initform nil :accessor session-screens)
   ;; When the connector poll may next read the card, in monotonic seconds: a cable
   ;; does not move often enough to be worth an inventory per cycle.
   (connector-poll-at :initform nil :accessor session-connector-poll-at)
   (seat :initarg :seat :initform nil :reader session-seat)
   (input :initarg :input :initform nil :reader session-input)
   ;; When a cycle last finished, on the monotonic clock, and the guard that watches it
   ;; ("The stall guard" below).  The beat is the loop's own answer to "are you alive?",
   ;; and it is the only state the guard shares with the thread it watches.
   (beat :initform nil :accessor session-beat)
   (stall-guard :initform nil :accessor session-stall-guard)
   (guard-stop :initform nil :accessor session-guard-stop)
   ;; The opt-in eval socket (docs/config-and-control.md §2.2), or NIL.  It belongs to
   ;; the session rather than the compositor because it is a thing the session opened and
   ;; must give back, like a seat or a parent connection.
   (eval-channel :initform nil :accessor session-eval-channel))
  (:documentation
   "A running coppice: its compositor and the backend behind it.

MODE is :HEADLESS, :NESTED or :DRM.  COMPOSITOR is the policy object, and the rest are
what that mode owns.  NESTED is the parent-side backend of a nested session, VT-OUTPUT
is the first screen a VT session programmed and SCREENS every screen it drives -- one per
connected connector -- SEAT is the seat it opened, and INPUT is the libinput driver
reading the session's devices."))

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

This is the default mode's question: a compositor started with no mode nests inside the
session it was started from when that session has a socket, and takes a VT otherwise.
"
  (let ((path (parent-socket-path name)))
    (and path (probe-file path) t)))

(defun default-mode (&optional (parent-p (parent-socket-p)))
  "The mode a command line that names none starts in: :NESTED beside a parent, :DRM on a VT.

PARENT-P is the answer to `is there a session around me', and defaults to whether
WAYLAND_DISPLAY names a socket that exists.  Two modes and no third: a session either runs
inside the compositor it was started from or takes the screen, because those are the two
things a person starting a compositor means.  :HEADLESS draws into memory and exists for
tests and for a machine with no screen at all, so it has to be asked for by name -- a
default that quietly drew nothing is what a console start used to get (D230)."
  (if parent-p :nested :drm))

;;; ---------------------------------------------------------------------------
;;; Where the session's services look for it
;;; ---------------------------------------------------------------------------

(defun publish-display-name (name &optional x-display)
  "Tell the user manager and D-Bus activation that this session is on display NAME.

Anything started outside the compositor -- a portal, a passphrase prompter, a systemd
user unit -- reads the environment of the user manager and of the session bus, not this
process's.  A session that does not publish itself leaves them addressing whatever
compositor was there before it: the one on the VT it was started from, or, for a nested
session, the parent.  That is a dialog belonging to this session opening on another
screen, and it is how a user manager comes to say WAYLAND_DISPLAY=wayland-0 while the
session in front of a person is coppice-1.

X-DISPLAY, when given, is published as DISPLAY in the same assignment list, because a
service that starts an X11 program reads its environment from the session bus rather
than from this process.  Both calls are best effort, and a missing command is skipped
rather than signalled: a machine with no user manager, no session bus, or no
DBUS-UPDATE-ACTIVATION-ENVIRONMENT has services that are addressed by hand, which is
not a reason to refuse a session.  A command that is there and fails is one warning in
the log, because the alternative is a session whose dialogs quietly appear on the other
screen and no record of why.  Returns NAME."
  (let* ((words (append (list (format nil "WAYLAND_DISPLAY=~A" name))
                        (when x-display
                          (list (format nil "DISPLAY=~A" x-display)))))
         (commands (list (append (list "systemctl" "--user" "set-environment") words)
                         (append (list "dbus-update-activation-environment" "--systemd")
                                 words))))
    (dolist (command commands)
      (when (program-found-p (first command))
        (handler-case
            (uiop:run-program command :output nil :error-output nil
                                      :ignore-error-status t)
          (error (condition)
            (srv:log-message :warn "session: ~A was not told about ~{~A~^ ~}: ~A"
                             (first command) words condition)))))
    name))

;;; ---------------------------------------------------------------------------
;;; The stall guard
;;; ---------------------------------------------------------------------------
;;
;; libinput grabs every device it opens, and that grab is exclusive in the kernel's
;; input core rather than at the tty: `evdev_grab' calls `input_grab_device', and from
;; then on `input_pass_values' delivers events only to the grabbing handle.  The
;; console's own keys -- Ctrl+Alt+F1..F12, Ctrl+Alt+Del as logind would see it, Magic
;; SysRq -- are the kernel's, so while a session runs the kernel never sees them, and
;; the chord that gives the console back is INSTALL-VT-BINDINGS above: a userspace
;; binding in the reactor, which is how niri, sway and umbriel do it too.
;;
;; The reactor is one thread, so a cycle that wedges takes the escape hatch with it, and
;; what is left is a keyboard grabbed by a process that has stopped listening, on a VT
;; that cannot be left by any key that reaches either the compositor or the kernel.  On
;; this machine that ended in a power cycle.  There is nothing to copy from the
;; compositors above -- they have the same shape -- so the release has to stop depending
;; on the loop, and a thread is the thing that runs when a loop does not.
;;
;; The release *is* the process's death.  The kernel closes the grabbed descriptors with
;; it, the input core drops the grab, and Ctrl+Alt+F1 answers the kernel again; the
;; screen keeps the last frame until the console is next entered, which a keypress
;; does.  The exit is deliberately abrupt, because unwinding a stack that is stuck is
;; the one thing that must not be attempted from here.  What this does *not* cover is a
;; wedged runtime: SBCL's GC is stop-the-world, so a heap that deadlocks takes this
;; thread down with the loop, and that case belongs to a launcher's watchdog rather than
;; to the compositor.

(defparameter *stall-seconds* 10
  "How long a session's loop may go without finishing a cycle before the guard ends the
process, in seconds.

Long enough that a slow frame, a layout over many windows or one evaluation carried out
in a cycle is not mistaken for a hang, and short enough that nobody stands pressing keys
at a dead screen.  It is a limit on being trapped, not on being slow, so it is measured
from the end of one cycle to the end of the next: a cycle that starts and never returns
is exactly what it is waiting to see.")

(defun note-cycle (session)
  "Record that SESSION has made progress, and return the timestamp.

ADVANCE calls it once per iteration, after everything that iteration does, so the beat
is the loop's own word that it came back.  START calls it too, at the end of the steps
between taking the keyboard and running the loop (the configuration file is the
unbounded one), because a session whose startup is still working has not stalled.  The
time is the monotonic clock, so a clock step can neither make a healthy loop look
stalled nor a stalled one look alive."
  (setf (session-beat session) (ffi:monotonic-seconds)))

(defun report-stall (seconds)
  "Say that the loop has been in one cycle for SECONDS, and what happens next.

One line, written before the process ends: it is the only account of what a session that
vanished was doing, and the number is what tells a wedged frame from a wedged callback."
  (srv:log-message
   :error
   (concatenate
    'string
    "session: no cycle finished for ~,1Fs, so the keyboard is still grabbed and this "
    "VT cannot be left; ending the process, which is what gives the keyboard back")
   seconds))

(defun start-stall-guard (session &key (seconds *stall-seconds*) (on-stall nil))
  "Watch SESSION's heartbeat and act when the loop stops, and return the guard thread.

ON-STALL, when given, is called once with (SESSION SECONDS) instead of the default
action, which is a log line followed by `(SB-EXT:EXIT :code 70 :abort t)`.  A test needs
to see the guard fire without the test image leaving, and 70 is the code a session that
ended this way can be recognised by.  The guard answers once and then stops watching: a
world that has not moved in SECONDS is not going to start moving again under this
timestamp.

The beat is set to now rather than trusted, so a session whose loop has not started yet
is not guilty of not running.  Returns NIL without threads: the guard is the one thing
that cannot be emulated in-process, and a build without them has no escape hatch."
  #-sb-thread
  (declare (ignore session seconds on-stall))
  #+sb-thread
  (let ((guard-stop (sb-thread:make-semaphore :name "coppice stall guard")))
    (setf (session-guard-stop session) guard-stop
          (session-beat session) (ffi:monotonic-seconds)
          (session-stall-guard session)
          (sb-thread:make-thread
           (lambda ()
             (loop
               ;; A clean stop signals the semaphore: the loop is not stalled and the
               ;; guard must not outlive the session it was watching.
               (when (sb-thread:wait-on-semaphore guard-stop :timeout 0.25)
                 (return))
               (let* ((beat (session-beat session))
                      (age (and beat (- (ffi:monotonic-seconds) beat))))
                 (when (and age (>= age seconds))
                   (if on-stall
                       (funcall on-stall session age)
                       (progn
                         (report-stall age)
                         (sb-ext:exit :code 70 :abort t)))
                   (return)))))
           :name "coppice stall guard")))
  #-sb-thread
  nil)

(defun stop-stall-guard (session)
  "Stop SESSION's stall guard and return SESSION.

Called first in STOP.  A teardown is allowed to take a while -- a card that has to be
given back, a lock client that has to be waited for -- and none of it is a hang, so the
watch has to end before it starts."
  #-sb-thread
  (declare (ignore session))
  #+sb-thread
  (let ((guard (session-stall-guard session)))
    (when guard
      (sb-thread:signal-semaphore (session-guard-stop session))
      (ignore-errors (sb-thread:join-thread guard :timeout 2))
      (setf (session-stall-guard session) nil
            (session-guard-stop session) nil)))
  session)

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
  (compositor-config-file compositor))

(defun reload-config-from-watch (compositor path)
  "Reload COMPOSITOR's configuration from PATH, reporting a failure as a value.

A file that does not validate must not take the session with it: the error is logged and
the previous configuration stays in force.  Returns true when the new file was applied."
  (handler-case
      (progn
        (coppice.init:reload-config-for compositor path)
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

;;; ---------------------------------------------------------------------------
;;; The screens of a VT session
;;; ---------------------------------------------------------------------------
;;
;; A card offers connectors, and a session drives every connected one: the first screen
;; is the one the compositor was made with, and each further connector gets a framework
;; output of its own with its own buffers, its own flip and its own model output.  One
;; descriptor serves them all, because DRM master belongs to the descriptor rather than
;; to the connector, which is why every screen after the first borrows the first one's
;; card (docs/framework.md §2).

(defparameter *connector-poll-interval* 1.0
  "How often a VT session asks the card which connectors are connected, in seconds.

A cable change is a person's action, so a second of latency is invisible, and an
inventory is a handful of ioctls rather than a frame's work.")

(defstruct (vt-screen (:constructor make-vt-screen (&key vt-output output)))
  "One connector of a VT session: the backend's screen and the model's output."
  (vt-output nil)
  (output nil))

;; A DEFSTRUCT has no per-slot documentation, so the accessors' docstrings are attached here.
(setf (documentation 'make-vt-screen 'function)
      "One connector of a VT session, as (:VT-OUTPUT ... :OUTPUT ...)."
      (documentation 'vt-screen-vt-output 'function)
      "The backend's VT output -- the descriptor and CRTC this screen programs -- or NIL on a backend without one."
      (documentation 'vt-screen-output 'function)
      "The framework output this screen renders into.")

(defun vt-connected-connectors (vt-output)
  "The connector names VT-OUTPUT's card lists as connected, or NIL with no card.

The answer is what the card says now, so a caller comparing it with the names its screens
hold learns what was plugged in and what went away."
  (let ((device (vt:vt-output-device vt-output)))
    (and device
         (ignore-errors
           (mapcar (function drm:drm-connector-name)
                   (drm:drm-inventory-connected-connectors
                    (drm:drm-inventory device)))))))

(defun sync-screen-cursor-plane (session)
  "Give SESSION's compositor a cursor plane only while one screen can hold it; returns SESSION.

A card's cursor plane belongs to one CRTC.  With two screens the pointer moves between
two rectangles that one plane cannot address, so the plane is not used at all and the
frame paints the pointer instead -- whichever screen it is over draws it, at the cost of
a frame's latency on that screen and of a plane's absence from this one.  A session that
goes back to a single screen asks the backend for the plane again."
  (let* ((compositor (session-compositor session))
         (screens (session-screens session))
         (primary (first screens)))
    (setf (cf.backend.headless:compositor-cursor-mover compositor)
          (and primary
               (= 1 (length screens))
               (vt:vt-output-cursor-mover (vt-screen-vt-output primary) compositor)))
    session))

(defun add-vt-screen (session vt-output)
  "Add VT-OUTPUT to SESSION -- a model output, a framework output, hooks -- and return the SCREEN.

The new screen's groups start as the first screen's do: the same count, grouping model,
lifecycle and minimum, read from the first screen's primary region, so a second monitor
is a second area rather than a second policy.  The configuration's tree for that connector
is installed if the file has one, and the output is placed beside the last one.  The
backend's hooks are installed on this output alone, because each screen has its own
scanout buffers and its own flip."
  (let* ((compositor (session-compositor session))
         (first-output (first (compositor-outputs compositor)))
         (primary (output-primary-region first-output))
         (scale (if (output-headless first-output)
                    (cf:output-scale (output-headless first-output))
                    1))
         (name (or (vt:vt-output-connector-name vt-output) "output"))
         (mode-width (vt:vt-output-width vt-output))
         (mode-height (vt:vt-output-height vt-output))
         ;; The mode is device pixels and the scale may be fractional, so the layout size
         ;; is the mode over the scale, rounded up (LAYOUT-SIZE-FOR-MODE).
         (layout-width (nth-value 0 (layout-size-for-mode mode-width mode-height scale)))
         (layout-height (nth-value 1 (layout-size-for-mode mode-width mode-height scale)))
         (output (add-output
                  :compositor compositor
                  :name name
                  :description (format nil "coppice output ~A" name)
                  :target nil
                  :width layout-width
                  :height layout-height
                  :scale scale
                  :workspace-count (region-group-count primary)
                  :grouping (region-grouping primary)
                  :lifecycle (region-lifecycle primary)
                  :minimum (region-minimum primary)
                  :screen vt-output
                  ;; The file's tree, not the default one, is what a returning window
                  ;; goes back to, so the restore waits until it is installed.
                  :restore-windows nil))
         (screen (make-vt-screen :vt-output vt-output :output output)))
    (vt:install-vt-frame-hooks compositor vt-output
                               :state (output-headless output))
    (install-output-region-tree compositor output)
    (restore-output-windows compositor output)
    (setf (session-screens session)
          (append (session-screens session) (list screen)))
    (sync-screen-cursor-plane session)
    (relayout-outputs compositor)
    (srv:log-message :info "session: connector ~A is screen ~D of ~D"
                     name
                     (length (session-screens session))
                     (length (session-screens session)))
    screen))

(defun remove-vt-screen (session screen)
  "Take SCREEN off SESSION: its windows to the first screen, its output and card screen gone.

Removing a screen is a cable going away, not the session ending, so the windows that were
on it are filed into the first screen rather than closed, the connector's signal is given
back, and the remaining screens take its place in the layout."
  (let* ((compositor (session-compositor session))
         (vt-output (vt-screen-vt-output screen))
         (output (vt-screen-output screen)))
    (setf (session-screens session) (remove screen (session-screens session)))
    (when (> (length (compositor-outputs compositor)) 1)
      (remove-output output compositor))
    (ignore-errors (vt:close-vt-output vt-output))
    (sync-screen-cursor-plane session)
    (relayout-outputs compositor)))

(defun poll-connectors (session)
  "Notice cables arriving and leaving, and give the screens their new arrangement.

Returns true when anything changed, which is when the caller has to lay out again.  Only a
VT session has connectors, and only once a second: the poll costs an inventory per screen
and a cable change can wait that long.  A screen that comes back gets its new mode, and
the connector's name when the card moved an automatic screen to another socket; a screen
that goes away is removed with its windows filed onto the first one; a connector no screen
holds becomes a new screen.  The first screen is never removed -- a session keeps one to
draw into -- and waits for its own socket instead of taking another screen's."
  (let ((screens (session-screens session)))
    (unless (and (eq (session-mode session) :drm) screens)
      (return-from poll-connectors nil)))
  (let ((now (ffi:monotonic-seconds)))
    (when (< now (or (session-connector-poll-at session) 0))
      (return-from poll-connectors nil))
    (setf (session-connector-poll-at session) (+ now *connector-poll-interval*)))
  (let ((compositor (session-compositor session))
        (changed nil)
        (gone '()))
    (dolist (screen (session-screens session))
      (let ((verdict (handler-case (vt:pump-vt-hotplug (vt-screen-vt-output screen))
                       (error (condition)
                         (srv:log-message
                          :warn "session: the connector of ~A could not be read: ~A"
                          (output-name (vt-screen-output screen)) condition)
                         :failed))))
        (case verdict
          ((:replugged :reprogrammed)
           (setf changed t)
           (let* ((vt-output (vt-screen-vt-output screen))
                  (output (vt-screen-output screen))
                  (name (or (vt:vt-output-connector-name vt-output)
                            (output-name output))))
             ;; A connector's mode is device pixels and RESIZE-OUTPUT speaks layout
             ;; coordinates, so the mode is divided by the screen's scale here.  A screen
             ;; that came back from a VT switch went through this branch with the device
             ;; size as its layout and the whole desktop was drawn one scale too large:
             ;; a 3840x2160 panel at 3/2 laid out 3840x2160 and drew 5760x3240 into it
             ;; (D235).
             (multiple-value-bind (layout-width layout-height)
                 (layout-size-for-mode (vt:vt-output-width vt-output)
                                       (vt:vt-output-height vt-output)
                                       (output-scale output))
               (cf:resize-output (output-headless output) layout-width layout-height))
             (unless (string-equal name (output-name output))
               ;; An automatic screen followed the card to another socket, so the name
               ;; a configuration and a rule match has to follow it.
               (setf (output-name output) name)
               (install-output-region-tree compositor output))
             ;; A screen that was programmed again holds nothing but the black its mode
             ;; was set with, so the frame that paints it is requested here and not left
             ;; to the layout below: a re-program is not a layout change, and a session
             ;; whose repaint depends on the layout having moved is a black screen.
             (cf:request-frame compositor)
             ;; Said out loud because it is a black frame: a screen that comes back is a
             ;; second of no picture, and a log that does not say when is a log that
             ;; cannot explain one.  A VT switch back is *not* supposed to reach here --
             ;; the poll keeps a screen whose connector the kernel has merely re-probed
             ;; (D239) -- so a session that logs this line after a switch has found
             ;; something else.
             (srv:log-message :info "session: ~A is ~A at ~Dx~D"
                              name
                              (if (eq verdict :replugged) "back" "programmed again")
                              (vt:vt-output-width vt-output)
                              (vt:vt-output-height vt-output))))
          (:unplugged
           (srv:log-message :info "session: ~A went away; its screen is given back"
                            (or (vt:vt-output-connector-name (vt-screen-vt-output screen))
                                (output-name (vt-screen-output screen))))
           (unless (eq screen (first (session-screens session)))
             (setf changed t)
             (push screen gone))))))
    (dolist (screen gone)
      (remove-vt-screen session screen))
    ;; A connector nobody drives is a screen that was just plugged in.  The first screen's
    ;; card is the one to ask: every screen of the session shares it.
    (let* ((first-vt (vt-screen-vt-output (first (session-screens session))))
           (held (loop for screen in (session-screens session)
                       for name = (vt:vt-output-connector-name
                                   (vt-screen-vt-output screen))
                       when name collect name)))
      (dolist (name (vt-connected-connectors first-vt))
        (unless (member name held :test #'string-equal)
          (handler-case
              (let ((vt-output
                      (vt:open-vt-output (session-seat session)
                                         :path (vt:vt-output-path first-vt)
                                         :connector name
                                         :share first-vt
                                         :renderer (vt:vt-output-renderer first-vt))))
                (add-vt-screen session vt-output)
                (setf changed t))
            (error (condition)
              (srv:log-message
               :warn "session: connector ~A could not be programmed: ~A"
               name condition))))))
    (when changed
      (sync-output-size compositor)
      (relayout-outputs compositor))
    changed))

(defun gpu-renderer-or-reference ()
  "The GPU renderer when this machine can draw with it, the reference renderer when not.

Signals nothing.  A machine with no libEGL, a driver that cannot take a client's byte
order, or a GPU stack somebody broke is still a machine this compositor runs on: shm and
dumb buffers are the ground floor, and the GPU is the faster way to the same pixels.  The
warning is what keeps that fallback honest -- a session that quietly drew with the
reference renderer would make a broken GPU stack look like a slow one -- and --no-gl is
how a person asks for the fallback on purpose."
  (handler-case
      (gles2:make-gles2-renderer)
    (gles2:gles2-error (condition)
      (srv:log-message
       :warn
       "session: the GPU could not be opened (~A); drawing with the reference renderer. Pass --no-gl to ask for this."
       condition)
      (cf.render:reference-renderer))))

(defun start (&key (mode :headless)
                   width height (scale nil) (workspace-count 9)
                   (grouping :desktops) (lifecycle :fixed) (minimum 1)
                   (background #xFF000000)
                   (output-name "output-1")
                   display-name
                   runtime-dir
                   parent-path
                   pump
                   (card nil) connector crtc-id
                   (seat-name "seat0")
                   (renderer nil)
                   (gl nil)
                   (state-file :default)
                   (restore-workspace nil)
                   (config-path :default)
                   (eval-socket nil)
                   (eval-read-only nil)
                   (eval-deadline 5.0))
  "Start coppice and return its SESSION.

MODE is :HEADLESS (the default), :NESTED or :DRM.  WIDTH and HEIGHT are the output's
layout size and SCALE is device pixels per layout coordinate, which may be a fraction
such as 3/2; a mode supplies a default when they are NIL -- 1 for a headless session and
a VT, and the parent output's own scale for a nested one, so a window inside a scale-2
compositor is not stretched.  A nested session rounds a fractional SCALE because its
parent's wl_surface carries an integer buffer scale, and says so in the log.  WORKSPACE-COUNT is how many groups the output starts with, GROUPING is the output's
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
from the seat, the connector to program, the CRTC to use, and the seat's name.  CARD NIL
asks the cards which of them has a screen and takes that one (VT:CHOOSE-CARD), because the
screen is not card0 on an ordinary desktop and a default that guessed was a session that
refused to start on a machine with its GPU enumerated as card1 (D231).  CONNECTOR
names the first screen; with no CONNECTOR every connected connector of the card becomes a
screen of its own, the first connected one first, placed left to right in the compositor's
layout space.  A connector plugged in or pulled out later is noticed within a second:
the new screen appears, the vanished one is removed with its windows filed onto the first
screen, and every screen keeps its own buffers, its own flip and its own region tree.  RENDERER is the renderer to draw with, and GL asks
for the GPU renderer when there is one.  GL is not START's default -- the command line is
where `the GPU unless told otherwise' lives (D229) -- because a caller that builds a
compositor for a test wants the reference renderer and no driver in the way.

STATE-FILE is where the current workspaces are remembered and defaults to
DEFAULT-STATE-FILE; NIL starts a session that writes no state, which is what a test
wants.  RESTORE-WORKSPACE true starts on the group the state file remembers instead of
on each output's first group, which is what --restore-workspace asks for (D218).  CONFIG-PATH is the configuration file and defaults to CONFIG-FILE-FOR-START; a
missing default file means the built-in defaults.  The session is created first and the
file is then loaded into it, because the setters change a running compositor; a named
file that does not exist or that signals is an error and the session is torn down.  NIL
starts a session with no configuration file at all.

EVAL-SOCKET turns on the eval channel: T takes the default path beside the Wayland
socket, a string names one, and NIL leaves the channel closed.  EVAL-READ-ONLY refuses
forms that name a command or a definition, and EVAL-DEADLINE is the wall-clock bound on
one form in seconds.

Signals an error, after tearing down anything it had already opened, when the parent
is missing, the seat is refused, or the screen cannot be programmed."
  (let* ((state-path (if (eq state-file :default) (default-state-file) state-file))
         (config-file (cond
                        ((eq config-path :default) (coppice:config-file-for-start))
                        (t config-path))))
    (let ((session
           (ecase mode
      (:headless
       (let ((compositor (make-coppice
                          :width (or width 1280) :height (or height 800)
                          :scale (or scale 1) :workspace-count workspace-count
                          :grouping grouping :lifecycle lifecycle :minimum minimum
                          :output-name output-name
                          :background background
                          :display-name (or display-name "coppice-1")
                          :runtime-dir runtime-dir
                          :renderer (or renderer
                                        (when gl (gpu-renderer-or-reference)))
                          :restore-workspace restore-workspace
                          :state-file state-path)))
         (make-instance 'session :mode :headless :compositor compositor)))
      (:nested
       (let* ((parent (parent-socket-path (or parent-path
                                              (uiop:getenv "WAYLAND_DISPLAY"))))
              ;; A nested session presents itself through its parent's wl_surface, and
              ;; that protocol has an integer buffer scale: a 3/2 inner output could not
              ;; be described without the parent showing a window of the wrong size.
              ;; The nearest whole scale is the honest answer, and the parent still
              ;; does no stretching -- its own answers (wl_output.scale's ceiling) are
              ;; already the density it asked for.
              (nested-scale (and scale
                                 (if (integerp scale)
                                     scale
                                     (max 1 (round scale)))))
              (backend nil))
         (unless parent
           (error "a nested session needs a parent: --parent PATH, or WAYLAND_DISPLAY in the environment"))
         (when (and scale (/= scale nested-scale))
           (srv:log-message
            :info
            "session: a nested window draws at the parent's whole-number scale, so ~A is ~D here"
            scale nested-scale))
         (handler-case
             (progn
               (setf backend (nested:start-nested
                              :parent-path parent
                              :width (or width 1280) :height (or height 800)
                              :scale nested-scale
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
                                   :restore-workspace restore-workspace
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
       (let ((seat nil) (output nil) (input nil) (compositor nil) (session nil)
             (extra-outputs '()))
         (handler-case
             (progn
               ;; The GPU is opened before the seat, so a machine that cannot draw with
               ;; it says so on a terminal somebody can read, rather than after taking
               ;; the screen away from the text console this was started from.  What it
               ;; answers on failure is the reference renderer, not an error: a VT
               ;; session that drew with pixman yesterday still draws with pixman.
               (when (and gl (null renderer))
                 (setf renderer (gpu-renderer-or-reference)))
               (setf seat (handler-case
                              (seat:open-session :name seat-name)
                            (seat:session-error (condition)
                              (error "a VT session needs a seat this user may take, and this one was refused (~A): start coppice from a text console, not from inside a compositor that already owns the screen (--headless draws into memory and takes no seat)"
                                     condition))))
               ;; The card is chosen after the seat and before the screen: a card is not
               ;; a screen, the card with the screen on it is not card0 on an ordinary
               ;; desktop, and --card is how a person overrules the guess (D231).
               (setf card (or card (vt:choose-card)))
               (unless card
                 (error "a VT session needs a card, and ~A has no card* node: is the driver loaded, and is /dev/dri there?"
                        "/dev/dri"))
               (setf output (vt:open-vt-output seat :path card :connector connector
                                                    :crtc-id crtc-id :renderer renderer))
               (unless (vt:vt-output-enabled-p output)
                 (error "the seat opened but is not enabled yet (state ~A): a VT session needs a seat that is usable now"
                        (seat:session-state-string seat)))
               ;; A session that drives every connected connector pins the screen the
               ;; card chose for it: without that a pulled cable would move the first
               ;; screen to whatever socket is still plugged in, which is another
               ;; screen's.
               (when (and (null connector)
                          (rest (vt-connected-connectors output)))
                 (setf (vt:vt-output-connector-explicit-p output) t))
               (let* ((device-width (vt:vt-output-width output))
                      (device-height (vt:vt-output-height output))
                      (layout-scale (or scale 1))
                      (derived-width (nth-value 0 (layout-size-for-mode
                                                   device-width device-height layout-scale)))
                      (derived-height (nth-value 1 (layout-size-for-mode
                                                    device-width device-height layout-scale)))
                      (layout-width (or width derived-width))
                      (layout-height (or height derived-height)))
                 (setf compositor
                       (make-coppice
                        :width layout-width :height layout-height
                        :scale layout-scale :workspace-count workspace-count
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
                        :restore-workspace restore-workspace
                        :state-file state-path))
                 (vt:install-vt-frame-hooks compositor output)
                 (seat:add-session-enable-hook
                  seat (lambda (session)
                         (declare (ignore session))
                         (cf:request-frame compositor)))
                 (setf input (cf:start-input compositor :session seat))
                 ;; Input's own suspend and resume hooks came with START-INPUT: the
                 ;; driver is the only thing that can reopen what the seat took away, and
                 ;; a compositor that has to remember the pair is a compositor with no
                 ;; pointer and no keyboard after its first VT switch (D238).  What is
                 ;; added here runs after them and says what happened, because a VT switch
                 ;; was completely silent in this session's log and a session that came
                 ;; back wrong has to be diagnosed from what it said at the moment it did.
                 (seat:add-session-disable-hook
                  seat (lambda (session)
                         (declare (ignore session))
                         (srv:log-message
                          :info
                          "session: the seat is disabled; the screen and the devices are gone")))
                 (seat:add-session-enable-hook
                  seat (lambda (session)
                         (declare (ignore session))
                         (srv:log-message
                          :info "session: the seat is enabled; the screen is ~A"
                          (if (vt:vt-output-screen-p output)
                              "programmed again"
                              "still waiting for a connector"))))
                 (install-vt-bindings compositor seat)
                 (setf session
                       (make-instance 'session :mode :drm :compositor compositor
                                              :vt-output output :seat seat
                                              :input input))
                 ;; The keyboard stopped reaching the kernel a few lines above, when the
                 ;; input driver opened the seat's devices; from here until the loop runs
                 ;; there is no cycle to beat, so the watchdog starts with the session and
                 ;; START closes each step of its own tail with a beat.
                 (start-stall-guard session)
                 (setf (session-screens session)
                       (list (make-vt-screen
                              :vt-output output
                              :output (first (compositor-outputs compositor))))
                       (output-screen (first (compositor-outputs compositor))) output)
                 ;; Every other connected connector becomes a screen of its own.  A
                 ;; connector that refuses is a monitior that stays dark, not a session
                 ;; that refuses to start.
                 (dolist (name (rest (vt-connected-connectors output)))
                   (handler-case
                       (let ((vt-output
                               (vt:open-vt-output seat :path card
                                                       :connector name
                                                       :share output
                                                       :renderer renderer)))
                         (push vt-output extra-outputs)
                         (add-vt-screen session vt-output))
                     (error (condition)
                       (srv:log-message
                        :warn "session: connector ~A could not be programmed: ~A"
                        name condition))))
                 (sync-screen-cursor-plane session)
                 session))
           (error (condition)
             ;; The guard may already be watching this session, and a start that failed
             ;; has to end its watch here or a process that is about to report an error
             ;; would be killed by its own watchdog ten seconds later.
             (when session (ignore-errors (stop-stall-guard session)))
             (when input (ignore-errors (cf:stop-input input)))
             (when output (ignore-errors (vt:close-vt-output output)))
             (dolist (extra extra-outputs)
               (ignore-errors (vt:close-vt-output extra)))
             (when compositor
               (when (eq compositor *compositor*) (setf *compositor* nil))
               (ignore-errors (srv:close-display (cf:compositor-display compositor))))
             (when seat (ignore-errors (seat:close-session seat)))
             (error condition))))))))
      (setf *session* session)
      (handler-case
          (when config-file
            (coppice.init:load-config (session-compositor session) config-file))
        (error (condition)
          (ignore-errors (stop session))
          (error condition)))
      ;; Loading the configuration is the one unbounded step between the guard's start
      ;; and the loop: a file that compiles for a while is progress, not a hang.
      (note-cycle session)
      ;; A configuration may have enabled managed Xwayland; its sockets and DISPLAY must
      ;; exist before startup hooks spawn programs, because those programs inherit them.
      (sync-xwayland (session-compositor session))
      ;; Startup hooks run once the session can draw and its configuration is in force:
      ;; a hook that maps a window or reads a workspace should see both.
      (coppice.init:run-hooks coppice.init:*startup-hook* (session-compositor session))
      (install-config-watch session)
      (when eval-socket
        (setf (session-eval-channel session)
              (start-eval-channel session
                                  :path (and (stringp eval-socket) eval-socket)
                                  :read-only eval-read-only
                                  :deadline eval-deadline)))
      (note-cycle session)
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
    (let ((changed (or (poll-connectors session)
                       (sync-output-size compositor)
                       (prune-workspaces compositor))))
      (when changed
        (apply-layout compositor)
        (let ((workspace (current-workspace compositor)))
          (when workspace
            (let ((focus (workspace-focused workspace)))
              (cf:focus-surface compositor (and (live-window-p focus) focus))
              ;; The chrome was drawn before the keyboard was put back on the window;
              ;; the active frame is read from the focus stack (D226).
              (sync-decorations compositor))))))
    ;; A lock client that has exited is noticed here, once per cycle, rather than when
    ;; the next lock is wanted: a lock screen that died has to be in the log.
    (supervise-lock-client compositor)
    ;; The Xwayland satellite is supervised the same way, and a crash that happened while
    ;; the compositor was busy is restarted on the first cycle whose backoff has elapsed.
    (supervise-xwayland compositor)
    ;; And logind's signals are read here, for the same reason: a sleep or a lock request
    ;; that arrived while the compositor was drawing is acted on at the end of the cycle.
    (poll-logind-monitor compositor))
  ;; The cycle is over, whatever it did, and that is what the stall guard listens for.
  (note-cycle session)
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
          (screens (session-screens session))
          (seat (session-seat session))
          (nested (session-nested session)))
      ;; Before anything else: the teardown below is allowed to be slow, and a slow
      ;; teardown is not a hang.
      (stop-stall-guard session)
      (ignore-errors (save-state compositor))
      (ignore-errors (stop-eval-channel (session-eval-channel session)))
      (stop-config-watch session)
      (stop-logind-monitor compositor)
      (ignore-errors (stop-xwayland compositor))
      (when input
        (ignore-errors (cf:stop-input input)))
      ;; The connector screens go first and the first screen last: it is the one
      ;; holding the descriptor every other screen borrows.
      (when screens
        (dolist (screen (reverse screens))
          (ignore-errors (vt:close-vt-output (vt-screen-vt-output screen)))))
      (when (and vt-output (null screens))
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

;;; ---------------------------------------------------------------------------
;;; Configuring the keyboard
;;; ---------------------------------------------------------------------------

(defun set-keyboard (&rest options)
  "Set the keyboard: :rules, :model, :layout, :variant, :options, :repeat-rate,
:repeat-delay.

The XKB names are the ones a keymap is compiled from, so a German layout is one setting
rather than two.  :OPTIONS may be a list of XKB options as well as the comma-separated
string XKB itself takes.  A layout the library refuses is logged and leaves the previous
keymap working, because a typo in a layout should not cost the keyboard; returns true
when a keymap was installed."
  (let* ((compositor (config-compositor))
         (plist (copy-list options)))
    (when (config-proper-list-p (getf plist :options))
      (setf (getf plist :options)
            (format nil "~{~A~^,~}" (getf plist :options))))
    (handler-case
        (let ((keymap (input:compile-keymap
                       :rules (getf plist :rules)
                       :model (getf plist :model)
                       :layout (getf plist :layout)
                       :variant (getf plist :variant)
                       :options (getf plist :options))))
          (cf:install-keymap compositor keymap
                             :repeat-rate (getf plist :repeat-rate)
                             :repeat-delay (getf plist :repeat-delay))
          t)
      (input:keymap-error (condition)
        (srv:log-message :warn "config: the keyboard was not installed: ~A" condition)
        nil))))
