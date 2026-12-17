;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Xwayland: the X11 listening socket, the supervised xwayland-satellite child, and
;;;; the DISPLAY value that points the session's children at it.
;;;;
;;;; The compositor owns the X11 listening socket and the display lock, and starts the
;;;; satellite only when an X client connects.  Until then the connection waits in the
;;;; socket's backlog, so a session with no X client runs no X server at all.  The
;;;; satellite receives the listening descriptors as -listenfd arguments and hands them
;;;; to Xwayland, which means the compositor never has to open X11 sockets after the
;;;; child is alive.
;;;;
;;;; The supervisor notices an exit once per cycle, logs it and restarts the satellite
;;;; with backoff.  A broken installation that dies at once must not become a fork storm,
;;;; while one that ran for a while gets the initial delay again after a crash.  Stopping
;;;; the session stops the child, closes the sockets and removes the display lock and
;;;; socket files.

(in-package #:cl-user)

(in-package #:coppice)

(defparameter *xwayland-default-command* '("xwayland-satellite")
  "The program and arguments that start the Xwayland bridge when none are configured.")

(defparameter *xwayland-socket-directory* "/tmp/.X11-unix"
  "Where X11 listening sockets live; tests bind it to a private directory.")

(defparameter *xwayland-lock-directory* "/tmp"
  "Where the per-display .X<n>-lock files live; tests bind it to a private directory.")

(defparameter *xwayland-restart-delay* 0.5
  "The delay before restarting a satellite that exited, in seconds.")

(defparameter *xwayland-restart-max-delay* 10.0
  "The longest backoff between restart attempts, in seconds.")

(defparameter *xwayland-stable-seconds* 5.0
  "How long a satellite must run before its next exit resets the backoff, in seconds.")

(defvar *xwayland-defer* nil
  "When true, configuration changes do not open sockets or start a child.

A configuration check evaluates the file against a throwaway compositor and must not
claim a real display number or leave a socket in /tmp; the normal session leaves this
NIL and every setter takes effect immediately.")

;;; ---------------------------------------------------------------------------
;;; The child, as far as this file needs to know it
;;; ---------------------------------------------------------------------------
;;
;; The same three-question seam as the lock client: a test replaces the launcher with a
;; recorder and the process with a fake, because a unit-test image must not fork.

(defgeneric xwayland-process-alive-p (process)
  (:documentation
   "Whether PROCESS, a started xwayland-satellite, is still running.

PROCESS is whatever the launcher returned; the default is UIOP's answer for a child it
started.")
  (:method (process)
    (uiop:process-alive-p process)))

(defgeneric xwayland-process-exit-code (process)
  (:documentation
   "The exit code of PROCESS, a satellite that has stopped.

Only meaningful after XWAYLAND-PROCESS-ALIVE-P answered NIL.  The default waits for the
child, which returns at once because it has already exited.")
  (:method (process)
    (uiop:wait-process process)))

(defgeneric xwayland-terminate-process (process)
  (:documentation
   "Ask PROCESS, a running satellite, to stop; a test may record the call instead.")
  (:method (process)
    (uiop:terminate-process process)))

(defun launch-xwayland-program (compositor command arguments &key preserve-fds)
  "Start COMMAND with ARGUMENTS for COMPOSITOR, and return its process object.

The child runs through ENV with this session's WAYLAND_DISPLAY, XDG_RUNTIME_DIR,
DISPLAY and configured variables, and with its output reaching the compositor's so a
satellite that cannot start says why.  PRESERVE-FDS is the list of duplicated listening
descriptors named in ARGUMENTS; SBCL's launcher closes every inherited descriptor that
is not named in :PRESERVE-FDS, so without it the satellite would receive descriptor
numbers pointing at nothing and Xwayland would never listen on the X11 socket."
  (uiop:launch-program
   (append (list "/usr/bin/env") (spawn-environment compositor) command arguments)
   :wait nil :output :interactive :error-output :interactive
   :preserve-fds preserve-fds))

;;; ---------------------------------------------------------------------------
;;; The supervisor
;;; ---------------------------------------------------------------------------

(defclass xwayland-supervisor ()
  ((compositor :initarg :compositor :reader xwayland-supervisor-compositor)
   (display-number :initarg :display-number :reader xwayland-supervisor-display-number)
   (command :initarg :command :reader xwayland-supervisor-command)
   (listen-fds :initarg :listen-fds :reader xwayland-supervisor-listen-fds)
   (path-socket :initarg :path-socket :reader xwayland-supervisor-path-socket)
   (lock-path :initarg :lock-path :reader xwayland-supervisor-lock-path)
   (sources :initform nil :accessor xwayland-supervisor-sources)
   (process :initform nil :accessor xwayland-supervisor-process)
   ;; A connection waiting on the socket is demand for a server even before one has
   ;; ever started; once the first process has started, an exit is enough reason to
   ;; bring it back.
   (demand-p :initform nil :accessor xwayland-supervisor-demand-p)
   (ever-started-p :initform nil :accessor xwayland-supervisor-ever-started-p)
   (failures :initform 0 :accessor xwayland-supervisor-failures)
   (next-start :initform nil :accessor xwayland-supervisor-next-start)
   (last-start :initform nil :accessor xwayland-supervisor-last-start)
   (stopping-p :initform nil :accessor xwayland-supervisor-stopping-p))
  (:documentation
   "One compositor's X11 listening sockets and its xwayland-satellite child.

DISPLAY-NUMBER is the X11 display number the sockets were bound for, COMMAND the
program and arguments, and LISTEN-FDS the compositor's own descriptors (the filesystem
socket and its abstract-namespace twin).  PROCESS is NIL until the first X client
connects; DEMAND-P and EVER-STARTED-P decide whether the supervisor should start a
process again after a failure.  NEXT-START is the monotonic time the next attempt is
allowed, which is the backoff against a satellite that dies immediately."))

(defun xwayland-supervisor-display (supervisor)
  "The DISPLAY value for SUPERVISOR, such as \":1\"."
  (format nil ":~D" (xwayland-supervisor-display-number supervisor)))

(defun xwayland-display (&optional (compositor *compositor*))
  "The DISPLAY value for COMPOSITOR's managed Xwayland, or NIL when none is active.

The value is a string such as \":1\" and is NIL unless Xwayland is enabled and the
session has a supervisor with listening sockets."
  (and compositor (compositor-xwayland-display compositor)))

;;; ---------------------------------------------------------------------------
;;; Display number, lock file and sockets
;;; ---------------------------------------------------------------------------
;;
;; X11 display ownership is a lock file in /tmp plus a socket in /tmp/.X11-unix and its
;; abstract-namespace twin.  The lock is created exclusively and carries this process's
;; pid; a lock whose pid is no longer alive is stale and is replaced, which is what a
;; compositor needs after a crash.  The abstract socket carries the same name with a
;; leading NUL and is what libxcb tries first on Linux; both are passed as -listenfd.

(defun x11-lock-path (number)
  "The path of display NUMBER's lock file."
  (format nil "~A/.X~D-lock"
          (string-right-trim "/" *xwayland-lock-directory*)
          number))

(defun x11-socket-path (number)
  "The filesystem path of display NUMBER's X11 socket."
  (format nil "~A/X~D"
          (string-right-trim "/" *xwayland-socket-directory*)
          number))

(defun x11-abstract-name (number)
  "The abstract-namespace name of display NUMBER's X11 socket."
  (format nil "~A/X~D"
          (string-right-trim "/" *xwayland-socket-directory*)
          number))

(defun x11-lock-holder-alive-p (path)
  "Whether the pid written in PATH's X11 lock file is still a running process.

A missing or malformed lock file answers NIL: it names nobody, so the display is
available to claim.  The check is /proc rather than kill(0) so a pid this process cannot
signal still counts as alive, and a zombie appears alive until its parent reaps it,
which is the conservative answer for choosing a display number."
  (handler-case
      (let* ((text (uiop:read-file-string path))
             (pid (parse-integer text :junk-allowed t)))
        (and pid (plusp pid)
             (probe-file (format nil "/proc/~D" pid))
             t))
    (error () nil)))

(defun claim-display-lock (number)
  "Create display NUMBER's lock file exclusively and return its path, or NIL.

The file is written with this process's pid padded to ten columns, as X servers do.  A
lock already held by a live process refuses the number; a stale one is removed and the
claim is retried a few times in case another process is racing for the same stale
file."
  (let ((path (x11-lock-path number)))
    (loop repeat 3
          do (cond
               ((ffi:create-exclusive-file path
                                           (format nil "~10D~%" (ffi:process-id))
                                           :mode #o444)
                (return-from claim-display-lock path))
               ((x11-lock-holder-alive-p path)
                (return-from claim-display-lock nil))
               (t
                (ignore-errors (uiop:delete-file-if-exists path)))))
    nil))

(defun ensure-x11-socket-directory ()
  "Create the X11 socket directory when it does not exist yet.

The directory is traditionally mode 1777 under /tmp.  An existing directory is left
with its mode alone, because on an ordinary machine it belongs to root and a session
must not try to change it."
  (let ((directory (uiop:ensure-directory-pathname *xwayland-socket-directory*)))
    (unless (uiop:directory-exists-p directory)
      (ensure-directories-exist directory)
      (ignore-errors
       (ffi:chmod-path (string-right-trim "/" (namestring directory)) #o1777)))))

(defun open-x11-sockets (number)
  "Bind display NUMBER's filesystem and abstract X11 sockets and return two values.

Returns the two listening descriptors and the filesystem socket path.  A stale socket
file left by a crashed server is removed first: the display lock is already ours, so
no live server can own it.  On any failure the descriptor already opened is closed
before the condition is signalled."
  (ensure-x11-socket-directory)
  (let ((path (x11-socket-path number))
        (abstract (x11-abstract-name number)))
    (ignore-errors (uiop:delete-file-if-exists path))
    (let ((path-fd (ffi:listen-unix-socket path :mode #o755 :backlog 16)))
      (handler-case
          (let ((abstract-fd (ffi:listen-unix-socket abstract :abstract t :backlog 16)))
            (values (list path-fd abstract-fd) path))
        (error (condition)
          (ffi:close-fd path-fd)
          (ignore-errors (uiop:delete-file-if-exists path))
          (error condition))))))

;;; ---------------------------------------------------------------------------
;;; Starting, stopping and restarting the satellite
;;; ---------------------------------------------------------------------------

(defun schedule-xwayland-restart (supervisor now)
  "Set SUPERVISOR's next start time after a failure and return the delay, in seconds.

The delay doubles per consecutive quick failure, capped at *XWAYLAND-RESTART-MAX-DELAY*,
so a satellite that cannot start at all is retried a few times a minute rather than
on every cycle."
  (let* ((failures (1+ (xwayland-supervisor-failures supervisor)))
         (delay (min *xwayland-restart-max-delay*
                     (* *xwayland-restart-delay*
                        (expt 2 (min (1- failures) 10))))))
    (setf (xwayland-supervisor-failures supervisor) failures
          (xwayland-supervisor-next-start supervisor) (+ now delay))
    delay))

(defun start-xwayland-process (supervisor now)
  "Start SUPERVISOR's satellite now and return its process, or NIL on failure.

Each listening descriptor is duplicated without close-on-exec and made blocking for the
child, because Xwayland accepts on it as if it had created the listener itself; the
duplicates are named in the command line as -listenfd and closed in this process once
the launcher has returned.  The compositor's own descriptors stay close-on-exec and
non-blocking for the reactor."
  (when (xwayland-supervisor-process supervisor)
    (return-from start-xwayland-process (xwayland-supervisor-process supervisor)))
  (let* ((compositor (xwayland-supervisor-compositor supervisor))
         (command (xwayland-supervisor-command supervisor))
         (duplicates '()))
    (unwind-protect
         (handler-case
             (let* ((arguments
                      (append
                       (list (xwayland-supervisor-display supervisor))
                       (loop for fd in (xwayland-supervisor-listen-fds supervisor)
                             for copy = (let ((copy (ffi:dup-fd fd :cloexec nil)))
                                          (ffi:set-fd-blocking copy)
                                          (push copy duplicates)
                                          copy)
                             append (list "-listenfd" (format nil "~D" copy)))))
                    (launcher (or (compositor-xwayland-launcher compositor)
                                  #'launch-xwayland-program))
                    (process (funcall launcher compositor command arguments
                                      :preserve-fds duplicates)))
               (if process
                   (progn
                     (setf (xwayland-supervisor-process supervisor) process
                           (xwayland-supervisor-ever-started-p supervisor) t
                           (xwayland-supervisor-demand-p supervisor) nil
                           (xwayland-supervisor-last-start supervisor) now
                           (xwayland-supervisor-next-start supervisor) nil)
                     (srv:log-message :info "xwayland: started ~{~A~^ ~} on display ~A"
                                      command
                                      (xwayland-supervisor-display supervisor))
                     process)
                   (progn
                     (let ((delay (schedule-xwayland-restart supervisor now)))
                       (srv:log-message :warn
                                        "xwayland: ~{~A~^ ~} returned no process; retrying in ~,1Fs"
                                        command delay))
                     nil)))
           (error (condition)
             (let ((delay (schedule-xwayland-restart supervisor now)))
               (srv:log-message :warn
                                "xwayland: ~{~A~^ ~} did not start: ~A; retrying in ~,1Fs"
                                command condition delay))
             nil))
      (dolist (fd duplicates)
        (ignore-errors (ffi:close-fd fd))))))

(defun xwayland-socket-readable (supervisor)
  "React to an incoming X11 connection on SUPERVISOR's listening socket.

A pending client is demand for a server: if none is running and the backoff has elapsed,
start the satellite so it can accept the connection.  A dead process is noticed through
the ordinary supervisor path, which schedules the restart rather than starting from
inside this callback."
  (unless (xwayland-supervisor-stopping-p supervisor)
    (let ((process (xwayland-supervisor-process supervisor))
          (now (ffi:monotonic-seconds)))
      (unless (and process (xwayland-process-alive-p process))
        (setf (xwayland-supervisor-demand-p supervisor) t)
        (cond
          (process
           (supervise-xwayland (xwayland-supervisor-compositor supervisor) :now now))
          ((or (null (xwayland-supervisor-next-start supervisor))
               (>= now (xwayland-supervisor-next-start supervisor)))
           (start-xwayland-process supervisor now)))))))

(defun attach-xwayland-sources (supervisor)
  "Register SUPERVISOR's listening descriptors with the compositor's reactor and return them.

Both the filesystem socket and its abstract twin are watched, so a client using either
wakes the supervisor.  On a failure the sources already added are removed before the
condition is signalled."
  (let* ((compositor (xwayland-supervisor-compositor supervisor))
         (reactor (srv:display-reactor (cf:compositor-display compositor)))
         (sources '()))
    (handler-case
        (progn
          (dolist (fd (xwayland-supervisor-listen-fds supervisor))
            (push (reactor:add-source
                   reactor fd
                   :interest :read
                   :name (format nil "coppice X11 socket ~A"
                                 (xwayland-supervisor-display supervisor))
                   :on-readable (lambda (source events)
                                  (declare (ignore source events))
                                  (xwayland-socket-readable supervisor)))
                  sources))
          (setf (xwayland-supervisor-sources supervisor) (nreverse sources))
          (xwayland-supervisor-sources supervisor))
      (error (condition)
        (dolist (source sources)
          (ignore-errors (reactor:remove-source reactor source)))
        (error condition)))))

(defun make-xwayland-supervisor (compositor command)
  "Claim an X11 display, bind its sockets and return a XWAYLAND-SUPERVISOR, or NIL.

Display numbers are tried from 0 upward; a display whose lock names a live process is
skipped, and a bind failure releases the lock and moves on.  Returns NIL and logs the
reason when no display can be opened; the caller leaves Xwayland off rather than
advertising a dead DISPLAY."
  (let ((number nil)
        (lock-path nil)
        (fds nil)
        (socket-path nil))
    (loop for candidate from 0 below 1000
          while (null number)
          for lock = (claim-display-lock candidate)
          when lock
            do (handler-case
                   (multiple-value-bind (opened path) (open-x11-sockets candidate)
                     (setf number candidate
                           lock-path lock
                           fds opened
                           socket-path path))
                 (error (condition)
                   (ignore-errors (uiop:delete-file-if-exists lock))
                   (srv:log-message :debug
                                    "xwayland: display :~D unavailable: ~A"
                                    candidate condition))))
    (unless number
      (srv:log-message :error "xwayland: no free X11 display number in 0..999")
      (return-from make-xwayland-supervisor nil))
    (let ((supervisor (make-instance 'xwayland-supervisor
                                     :compositor compositor
                                     :display-number number
                                     :command command
                                     :listen-fds fds
                                     :path-socket socket-path
                                     :lock-path lock-path)))
      (handler-case
          (progn
            (attach-xwayland-sources supervisor)
            (srv:log-message :info "xwayland: listening on display ~A"
                             (xwayland-supervisor-display supervisor))
            supervisor)
        (error (condition)
          (dolist (fd fds)
            (ignore-errors (ffi:close-fd fd)))
          (ignore-errors (uiop:delete-file-if-exists socket-path))
          (ignore-errors (uiop:delete-file-if-exists lock-path))
          (srv:log-message :warn "xwayland: display ~D could not be watched: ~A"
                           number condition)
          nil)))))

(defun stop-xwayland (compositor)
  "Stop COMPOSITOR's managed Xwayland supervision and release its display; return COMPOSITOR.

The reactor sources go first, then the child is asked to stop, then the listening
descriptors are closed and the socket and lock files are removed.  Every step is
independent so a teardown that hits an already-gone socket still releases the rest, and
calling this with no supervisor does nothing."
  (let ((supervisor (compositor-xwayland-supervisor compositor)))
    (when supervisor
      (setf (compositor-xwayland-supervisor compositor) nil
            (compositor-xwayland-display compositor) nil
            (xwayland-supervisor-stopping-p supervisor) t)
      (let ((reactor (ignore-errors
                      (srv:display-reactor (cf:compositor-display compositor)))))
        (when reactor
          (dolist (source (xwayland-supervisor-sources supervisor))
            (ignore-errors (reactor:remove-source reactor source))))
        (setf (xwayland-supervisor-sources supervisor) nil))
      (let ((process (xwayland-supervisor-process supervisor)))
        (when process
          (setf (xwayland-supervisor-process supervisor) nil)
          (when (xwayland-process-alive-p process)
            (handler-case
                (progn
                  (xwayland-terminate-process process)
                  (srv:log-message :info "xwayland: stopped ~{~A~^ ~}"
                                   (xwayland-supervisor-command supervisor)))
              (error (condition)
                (srv:log-message :warn
                                 "xwayland: could not stop the satellite: ~A"
                                 condition))))))
      (dolist (fd (xwayland-supervisor-listen-fds supervisor))
        (ignore-errors (ffi:close-fd fd)))
      (ignore-errors (uiop:delete-file-if-exists
                      (xwayland-supervisor-path-socket supervisor)))
      (ignore-errors (uiop:delete-file-if-exists
                      (xwayland-supervisor-lock-path supervisor)))
      (srv:log-message :info "xwayland: closed display ~A"
                       (xwayland-supervisor-display supervisor)))
    compositor))

(defun supervise-xwayland (compositor &key (now (ffi:monotonic-seconds)))
  "Notice COMPOSITOR's satellite exiting, restart it when due, and return true on change.

Called once per session cycle.  A child that exited frees the process slot and records
the backoff; a supervisor with demand or a previous run starts a child when its next
attempt time has passed.  The exit is logged once, with its code and how long it had
run, because a satellite that dies immediately and one that dies after an hour are
different diagnoses.  NOW is the monotonic clock in seconds, exposed for tests that
should not sleep through the backoff."
  (let ((supervisor (compositor-xwayland-supervisor compositor)))
    (when supervisor
      (let ((changed nil)
            (process (xwayland-supervisor-process supervisor)))
        (when (and process (not (xwayland-process-alive-p process)))
          (setf changed t)
          (let* ((code (handler-case (xwayland-process-exit-code process)
                         (error () nil)))
                 (last (xwayland-supervisor-last-start supervisor))
                 (uptime (and last (- now last))))
            (setf (xwayland-supervisor-process supervisor) nil)
            (when (and uptime (>= uptime *xwayland-stable-seconds*))
              (setf (xwayland-supervisor-failures supervisor) 0))
            (let ((delay (schedule-xwayland-restart supervisor now)))
              (srv:log-message
               (if (eql code 0) :info :warn)
               "xwayland: ~{~A~^ ~} exited (~A) after ~,1Fs; restarting in ~,1Fs"
               (xwayland-supervisor-command supervisor)
               code (or uptime 0d0) delay))))
        (when (and (null (xwayland-supervisor-process supervisor))
                   (not (xwayland-supervisor-stopping-p supervisor))
                   (or (xwayland-supervisor-ever-started-p supervisor)
                       (xwayland-supervisor-demand-p supervisor))
                   (or (null (xwayland-supervisor-next-start supervisor))
                       (>= now (xwayland-supervisor-next-start supervisor))))
          (start-xwayland-process supervisor now)
          (setf changed t))
        changed))))

;;; ---------------------------------------------------------------------------
;;; Configuration
;;; ---------------------------------------------------------------------------

(defun xwayland-command-for (compositor)
  "The satellite command COMPOSITOR should run, falling back to the default."
  (or (compositor-xwayland-command compositor) *xwayland-default-command*))

(defun sync-xwayland (compositor)
  "Make COMPOSITOR's Xwayland supervision match its enabled and command settings.

Does nothing when the enabled flag and the running supervisor already agree on the
command, so a reload that leaves Xwayland alone does not restart a live X server.
Turning it off, changing the command, or a missing program tears down the old
supervision first; a missing program is logged and leaves the display unset rather than
handing children a DISPLAY nothing is listening on."
  (when compositor
    (let* ((enabled (compositor-xwayland-enabled compositor))
           (command (xwayland-command-for compositor))
           (supervisor (compositor-xwayland-supervisor compositor)))
      (cond
        (*xwayland-defer*
         supervisor)
        ((not enabled)
         (when supervisor
           (stop-xwayland compositor))
         nil)
        ((and supervisor
              (equal command (xwayland-supervisor-command supervisor)))
         supervisor)
        (t
         (when supervisor
           (stop-xwayland compositor))
         (unless (program-found-p (first command))
           (srv:log-message :warn
                            "xwayland: ~A is not on PATH; managed Xwayland stays off"
                            (first command))
           (return-from sync-xwayland nil))
         (let ((new (make-xwayland-supervisor compositor command)))
           (when new
             (setf (compositor-xwayland-supervisor compositor) new
                   (compositor-xwayland-display compositor)
                   (xwayland-supervisor-display new)))
           new))))))

(defun set-xwayland (&rest options)
  "Enable or disable managed Xwayland for this session and return the settings.

OPTIONS take :ENABLED, true to run `xwayland-satellite` on demand and NIL (the default)
to leave X11 to the session's environment, and :COMMAND, the program and arguments as a
list of words -- `(\"xwayland-satellite\")` when omitted.  The compositor creates the
X11 listening sockets and display lock at once, exports DISPLAY to children started
afterwards, and starts the satellite only when an X client first connects.  A reload
that omits this setter disables it."
  (let* ((compositor (config-compositor))
         (plist (copy-list options))
         (enabled (and (getf plist :enabled) t))
         (command (if (member :command plist)
                      (getf plist :command)
                      *xwayland-default-command*)))
    (unless (and (consp command) (plusp (length command))
                 (every (lambda (word) (and (stringp word) (plusp (length word))))
                        command))
      (error ":command must be a non-empty list of program words, not ~S" command))
    (setf (compositor-xwayland-enabled compositor) enabled
          (compositor-xwayland-command compositor) command)
    (sync-xwayland compositor)
    (list :enabled enabled :command command)))
