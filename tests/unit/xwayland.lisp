;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Xwayland supervision: the display lock, the listening sockets, on-demand startup,
;;;; DISPLAY for children, the crash restart and configuration/reload behaviour.
;;;;
;;;; The sockets live in a private directory under the test's own tree and the child is
;;;; a recorder, so the suite never touches /tmp/.X11-unix or forks an X server.

(in-package #:cl-user)

(defpackage #:wayland.test.xwayland
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:cf #:cf)
                    (#:ffi #:wayland.ffi)
                    (#:reactor #:wayland.reactor))
  (:documentation
   "Tests for rattoon's managed Xwayland: lock, sockets, satellite lifecycle and DISPLAY."))

(in-package #:wayland.test.xwayland)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)

(defun make-test-root ()
  (let ((path (format nil "/tmp/cl-wayland-xwayland-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-xwayland-session ((session compositor &key (workspace-count 2)) &body body)
  "Run BODY with SESSION and COMPOSITOR in a private X11 socket and lock directory.

The headless session's own runtime directory is inside the same tree, and the X11
socket and lock directories are private to the test so no real display number is
claimed in /tmp."
  (let ((root (gensym "ROOT"))
        (runtime (gensym "RUNTIME"))
        (x11 (gensym "X11"))
        (locks (gensym "LOCKS")))
    `(let* ((,root (make-test-root))
            (,runtime (merge-pathnames "runtime/" ,root))
            (,x11 (merge-pathnames "x11/" ,root))
            (,locks (merge-pathnames "locks/" ,root)))
       (ensure-directories-exist ,runtime)
       (ensure-directories-exist ,x11)
       (ensure-directories-exist ,locks)
       (ffi:chmod-path (string-right-trim "/" (namestring ,runtime)) #o700)
       (ffi:chmod-path (string-right-trim "/" (namestring ,x11)) #o700)
       (ffi:chmod-path (string-right-trim "/" (namestring ,locks)) #o700)
       (let* ((rattoon::*xwayland-socket-directory*
                (string-right-trim "/" (namestring ,x11)))
              (rattoon::*xwayland-lock-directory*
                (string-right-trim "/" (namestring ,locks)))
              (srv:*log-level* :error)
              (,session (rattoon:start :mode :headless
                                       :width 320 :height 200
                                       :workspace-count ,workspace-count
                                       :display-name "rattoon-xwayland-test"
                                       :runtime-dir (namestring ,runtime)
                                       :state-file nil
                                       :config-path nil))
              (,compositor (rattoon:session-compositor ,session)))
         (declare (ignorable ,session ,compositor))
         (unwind-protect (locally ,@body)
           (ignore-errors (rattoon:stop ,session))
           (ignore-errors (uiop:delete-directory-tree (pathname ,root)
                                                      :validate t)))))))

(defclass fake-xwayland-process ()
  ((alive :initarg :alive :initform t :accessor fake-alive)
   (code :initarg :code :initform 0 :accessor fake-code)
   (terminated :initform nil :accessor fake-terminated))
  (:documentation "A started satellite that never forked, so a test can decide when it exits."))

(defmethod rattoon:xwayland-process-alive-p ((process fake-xwayland-process))
  (fake-alive process))

(defmethod rattoon:xwayland-process-exit-code ((process fake-xwayland-process))
  (fake-code process))

(defmethod rattoon:xwayland-terminate-process ((process fake-xwayland-process))
  (setf (fake-terminated process) t
        (fake-alive process) nil)
  t)

(defun install-fake-launcher (compositor &key (fail-first 0))
  "Install a recording launcher on COMPOSITOR and return three closures.

The closures answer the recorded calls (oldest first), the processes started (oldest
first), and the number of launches attempted.  FAIL-FIRST attempts raise an error
before returning a process, which is how a launcher that cannot exec is simulated."
  (let ((calls '())
        (processes '())
        (attempts 0))
    (setf (rattoon:compositor-xwayland-launcher compositor)
          (lambda (compositor command arguments &key preserve-fds)
            (declare (ignore compositor))
            (incf attempts)
            (push (list :command (copy-list command)
                        :arguments (copy-list arguments)
                        :preserve-fds (copy-list preserve-fds)
                        :open (mapcar #'ffi:fd-open-p preserve-fds)
                        :cloexec (mapcar #'ffi:fd-cloexec-p preserve-fds))
                  calls)
            (when (<= attempts fail-first)
              (error "the satellite could not be executed"))
            (let ((process (make-instance 'fake-xwayland-process)))
              (push process processes)
              process)))
    (values (lambda () (reverse calls))
            (lambda () (reverse processes))
            (lambda () attempts))))

(defun connect-x11-socket (number)
  "Connect a client to display NUMBER's filesystem socket and return its descriptor."
  (ffi:connect-unix-socket (rattoon::x11-socket-path number)))

(defun write-config-file (directory text)
  (let ((path (merge-pathnames "init.lisp" (pathname directory))))
    (with-open-file (stream path :direction :output :if-exists :supersede
                                 :if-does-not-exist :create)
      (write-string text stream))
    path))

;;; ---------------------------------------------------------------------------
;;; The configuration setter
;;; ---------------------------------------------------------------------------

(deftest the-xwayland-setting-is-kept-and-validated
  (with-xwayland-session (session compositor)
    (let ((settings (rattoon:set-xwayland :enabled t)))
      (ok (getf settings :enabled) "enabling answers the enabled flag")
      (ok (equal '("xwayland-satellite") (getf settings :command))
          "and the default command")
      (ok (rattoon:compositor-xwayland-enabled compositor)
          "the compositor remembers it is enabled")
      (ok (equal '("xwayland-satellite")
                 (rattoon:compositor-xwayland-command compositor))
          "and the command")
      (ok (rattoon:xwayland-display compositor)
          "a listening display is allocated at once")
      (ok (equal ":0" (rattoon:xwayland-display compositor))
          "starting from display zero in a clean directory")
      (ok (probe-file (rattoon::x11-socket-path 0))
          "the filesystem socket exists")
      (ok (probe-file (rattoon::x11-lock-path 0))
          "and the display lock exists")
      (ok (typep (rattoon:compositor-xwayland-supervisor compositor)
                 'rattoon::xwayland-supervisor)
          "with a supervisor watching the sockets")
      (ok (null (rattoon::xwayland-supervisor-process
                 (rattoon:compositor-xwayland-supervisor compositor)))
          "but no satellite running before the first connection"))
    (ok (signals (rattoon:set-xwayland :enabled t :command '()))
        "an empty command is refused")
    (ok (signals (rattoon:set-xwayland :enabled t :command '("x" 3)))
        "and a non-string word is refused")
    (rattoon:set-xwayland :enabled nil)
    (ok (null (rattoon:compositor-xwayland-supervisor compositor))
        "disabling drops the supervisor")
    (ok (null (rattoon:xwayland-display compositor))
        "and clears DISPLAY")
    (ok (not (probe-file (rattoon::x11-socket-path 0)))
        "removes the socket file")
    (ok (not (probe-file (rattoon::x11-lock-path 0)))
        "and the lock file")))

(deftest a-stale-display-lock-is-replaced-and-a-live-one-is-respected
  (with-xwayland-session (session compositor)
    (let ((live-lock (rattoon::x11-lock-path 0)))
      (ok (ffi:create-exclusive-file live-lock
                                     (format nil "~10D~%" (ffi:process-id))
                                     :mode #o444)
          "a lock naming this live process was created")
      (rattoon:set-xwayland :enabled t)
      (ok (equal ":1" (rattoon:xwayland-display compositor))
          "the live lock makes the allocator skip display zero")
      (ok (probe-file live-lock) "and leaves that lock alone")
      (rattoon:set-xwayland :enabled nil)
      (uiop:delete-file-if-exists live-lock)
      (ok (ffi:create-exclusive-file live-lock "999999999\n" :mode #o444)
          "a stale lock naming no live process was created")
      (rattoon:set-xwayland :enabled t)
      (ok (equal ":0" (rattoon:xwayland-display compositor))
          "the stale lock is replaced and display zero is taken")
      (ok (= (ffi:process-id)
             (parse-integer (uiop:read-file-string live-lock) :junk-allowed t))
          "the lock now carries this process's pid"))))

(deftest the-compositor-offers-xdg-shell-two
  (with-xwayland-session (session compositor)
    (let ((global (find "xdg_wm_base"
                        (srv:display-globals (cf:compositor-display compositor))
                        :key #'srv:global-interface :test #'string=)))
      (ok global "the xdg_wm_base global is advertised")
      (ok (= 2 (srv:global-version global))
          "at version 2, the minimum xwayland-satellite can bind"))))

(deftest a-configuration-file-enables-and-disables-xwayland
  (with-xwayland-session (session compositor)
    (let* ((directory (format nil "~A/" rattoon::*xwayland-lock-directory*))
           (path (write-config-file directory
                                    "(set-xwayland :enabled t :command '(\"xwayland-satellite\"))")))
      (unwind-protect
           (progn
             (rattoon.init:load-config compositor path)
             (ok (rattoon:compositor-xwayland-enabled compositor)
                 "the file's setting enables Xwayland")
             (ok (equal '("xwayland-satellite")
                        (rattoon:compositor-xwayland-command compositor))
                 "with the command it names")
             (ok (rattoon:xwayland-display compositor)
                 "and the running session gets its display")
             (write-config-file directory "(set-gaps :width 4)")
             (rattoon.init:load-config compositor path)
             (ok (not (rattoon:compositor-xwayland-enabled compositor))
                 "a reload without the setter turns it off")
             (ok (null (rattoon:compositor-xwayland-supervisor compositor))
                 "and stops the supervisor")
             (ok (null (rattoon:xwayland-display compositor))
                 "and clears DISPLAY"))
        (ignore-errors (uiop:delete-file-if-exists path))))))

(deftest checking-a-configuration-does-not-claim-a-display
  (with-xwayland-session (session compositor)
    (let* ((directory (format nil "~A/" rattoon::*xwayland-lock-directory*))
           (path (write-config-file directory
                                    "(set-xwayland :enabled t)")))
      (unwind-protect
           (multiple-value-bind (valid throwaway) (rattoon.init:check-config path)
             (ok valid "a configuration enabling Xwayland checks clean")
             (ok (typep throwaway 'rattoon:rattoon-compositor)
                 "against a throwaway compositor")
             (ok (null (uiop:directory-files
                        (pathname (format nil "~A/" rattoon::*xwayland-socket-directory*))))
                 "no X11 socket was created")
             (ok (null (remove-if-not
                        (lambda (file)
                          (uiop:string-prefix-p ".X" (file-namestring file)))
                        (uiop:directory-files (pathname directory))))
                 "and no display lock was claimed"))
        (ignore-errors (uiop:delete-file-if-exists path))))))

;;; ---------------------------------------------------------------------------
;;; On demand
;;; ---------------------------------------------------------------------------

(deftest no-satellite-runs-until-an-x-client-connects
  (with-xwayland-session (session compositor)
    (rattoon:set-xwayland :enabled t)
    (multiple-value-bind (calls processes attempts)
        (install-fake-launcher compositor)
      (declare (ignore processes))
      (loop repeat 3 do (rattoon:advance session :timeout 0))
      (ok (null (funcall calls))
          "cycles with no X client start nothing")
      (ok (not (rattoon::xwayland-supervisor-demand-p
                (rattoon:compositor-xwayland-supervisor compositor)))
          "no previous failed attempt is holding demand")
      (let ((fd (connect-x11-socket 0)))
        (unwind-protect
             (progn
               (rattoon:advance session :timeout 0)
               (let* ((recorded (funcall calls))
                      (call (first recorded))
                      (dups (getf call :preserve-fds))
                      (arguments (getf call :arguments)))
                 (ok (= 1 (funcall attempts))
                     "the first connection starts the satellite once")
                 (ok (= 1 (length recorded))
                     "with one launch recorded")
                 (ok (equal '("xwayland-satellite") (getf call :command))
                     "the configured command")
                 (ok (equal ":0" (first arguments))
                     "the display number is the first argument")
                 (ok (= 2 (count "-listenfd" arguments :test #'string=))
                     "both listening descriptors are passed with -listenfd")
                 (ok (= 2 (length dups))
                     "and named in :preserve-fds")
                 (ok (every (lambda (duplicate)
                              (member (format nil "~D" duplicate) arguments
                                      :test #'string=))
                            dups)
                     "the argument numbers are the preserved descriptors")
                 (ok (every #'identity (getf call :open))
                     "the child receives open duplicates")
                 (ok (every (lambda (flag) (not flag)) (getf call :cloexec))
                     "without close-on-exec")
                 (ok (every (lambda (fd) (not (ffi:fd-open-p fd))) dups)
                     "and the parent closes its copies after the launch")
                 (ok (typep (rattoon::xwayland-supervisor-process
                             (rattoon:compositor-xwayland-supervisor compositor))
                            'fake-xwayland-process)
                     "the running process is remembered")))
          (ffi:close-fd fd)))
      ;; A second cycle while the process is alive does not launch another one.
      (rattoon:advance session :timeout 0)
      (ok (= 1 (funcall attempts))
          "a live satellite is not started a second time"))))

(deftest children-see-this-sessions-display
  (with-xwayland-session (session compositor)
    (rattoon:set-xwayland :enabled t)
    (rattoon:set-environment-variables "DISPLAY" ":55" "RATTOON_TEST" "yes")
    (let ((environment (rattoon::spawn-environment compositor)))
      (ok (member "DISPLAY=:0" environment :test #'string=)
          "the session's own DISPLAY is in a child's environment")
      (ok (member "RATTOON_TEST=yes" environment :test #'string=)
          "beside the configured variables")
      (ok (equal "DISPLAY=:0"
                 (car (last (remove-if-not
                             (lambda (word) (uiop:string-prefix-p "DISPLAY=" word))
                             environment))))
          "and comes after a configured DISPLAY, so it cannot be misdirected"))
    (let* ((recorded nil)
           (rattoon:*spawner* (lambda (&rest arguments)
                                (setf recorded arguments)
                                :fake-process)))
      (ok (eq :fake-process (rattoon:spawn "kitty"))
          "spawn still answers the launcher's process")
      (ok (member "DISPLAY=:0" (first recorded) :test #'string=)
          "and tells the started program about the display"))
    (rattoon:set-xwayland :enabled nil)
    (ok (not (member "DISPLAY=:0" (rattoon::spawn-environment compositor)
                     :test #'string=))
        "disabling Xwayland takes the session's DISPLAY out of new children")))

;;; ---------------------------------------------------------------------------
;;; Crash restart and backoff
;;; ---------------------------------------------------------------------------

(deftest a-crashed-satellite-is-restarted-with-backoff
  (with-xwayland-session (session compositor)
    (rattoon:set-xwayland :enabled t)
    (multiple-value-bind (calls processes attempts)
        (install-fake-launcher compositor)
      (declare (ignore calls))
      (let ((fd (connect-x11-socket 0)))
        (unwind-protect (rattoon:advance session :timeout 0)
          (ffi:close-fd fd)))
      (ok (= 1 (funcall attempts)) "the first connection started a satellite")
      (let* ((supervisor (rattoon:compositor-xwayland-supervisor compositor))
             (first (first (funcall processes)))
             (started (rattoon::xwayland-supervisor-last-start supervisor)))
        (setf (fake-alive first) nil
              (fake-code first) 137)
        (ok (rattoon:supervise-xwayland compositor :now (+ started 0.2))
            "the exit is noticed once")
        (ok (null (rattoon::xwayland-supervisor-process supervisor))
            "the exited process is dropped")
        (ok (= 1 (rattoon::xwayland-supervisor-failures supervisor))
            "and counts as one quick failure")
        (ok (not (rattoon:supervise-xwayland compositor :now (+ started 0.4)))
            "the retry is not due before the backoff")
        (ok (= 1 (funcall attempts))
            "so no child is started before the delay")
        (ok (rattoon:supervise-xwayland compositor :now (+ started 1.5))
            "the backoff elapses")
        (ok (= 2 (funcall attempts))
            "and the satellite is started again")
        (let* ((second (second (funcall processes)))
               (restart-time (+ started 1.5)))
          (ok (typep (rattoon::xwayland-supervisor-process supervisor)
                     'fake-xwayland-process)
              "the new process is remembered")
          (setf (fake-alive second) nil)
          (rattoon:supervise-xwayland compositor :now (+ restart-time 0.1))
          (ok (= 2 (rattoon::xwayland-supervisor-failures supervisor))
              "a second quick exit grows the retry count")
          (ok (> (- (rattoon::xwayland-supervisor-next-start supervisor)
                    (+ restart-time 0.1))
                 0.5)
              "and the next delay is longer than the first")
          (ok (rattoon:supervise-xwayland compositor :now (+ restart-time 3.0))
              "a longer backoff can pass")
          (let ((third (third (funcall processes)))
                (third-time (+ restart-time 3.0)))
            (declare (ignore third))
            (ok (= 3 (funcall attempts)) "a third satellite starts")
            ;; A satellite that ran for a while gets the initial delay again.
            (setf (rattoon::xwayland-supervisor-failures supervisor) 4)
            (setf (fake-alive (third (funcall processes))) nil)
            (rattoon:supervise-xwayland
             compositor
             :now (+ third-time rattoon::*xwayland-stable-seconds* 1.0))
            (ok (= 1 (rattoon::xwayland-supervisor-failures supervisor))
                "a long run resets the backoff count")))))))

(deftest a-satellite-that-cannot-start-is-retried-after-the-backoff
  (with-xwayland-session (session compositor)
    (rattoon:set-xwayland :enabled t)
    (multiple-value-bind (calls processes attempts)
        (install-fake-launcher compositor :fail-first 1)
      (declare (ignore processes))
      (let ((fd (connect-x11-socket 0)))
        (unwind-protect (rattoon:advance session :timeout 0)
          (ffi:close-fd fd)))
      (let ((supervisor (rattoon:compositor-xwayland-supervisor compositor)))
        (ok (= 1 (funcall attempts)) "the launch was attempted")
        (ok (null (rattoon::xwayland-supervisor-process supervisor))
            "a launcher that signals leaves no process")
        (ok (= 1 (rattoon::xwayland-supervisor-failures supervisor))
            "and counts the failure")
        (ok (rattoon::xwayland-supervisor-demand-p supervisor)
            "the pending connection keeps demand alive")
        (ok (rattoon:supervise-xwayland
             compositor
             :now (+ (rattoon::xwayland-supervisor-next-start supervisor) 0.1))
            "the retry is due after the backoff")
        (ok (= 2 (funcall attempts)) "and launches once more")
        (ok (typep (rattoon::xwayland-supervisor-process supervisor)
                   'fake-xwayland-process)
            "this time a process is recorded")
        (ok (= 2 (length (funcall calls))) "both the failed and the successful calls are recorded")
        (ok (equal "DISPLAY=:0"
                   (find-if (lambda (word) (uiop:string-prefix-p "DISPLAY=" word))
                            (rattoon::spawn-environment compositor)))
            "and DISPLAY stayed pointed at the display")))))

;;; ---------------------------------------------------------------------------
;;; Teardown
;;; ---------------------------------------------------------------------------

(deftest stopping-the-session-releases-the-display-and-child
  (with-xwayland-session (session compositor)
    (rattoon:set-xwayland :enabled t)
    (multiple-value-bind (calls processes)
        (install-fake-launcher compositor)
      (declare (ignore calls))
      (let ((fd (connect-x11-socket 0)))
        (unwind-protect (rattoon:advance session :timeout 0)
          (ffi:close-fd fd)))
      (let* ((supervisor (rattoon:compositor-xwayland-supervisor compositor))
             (process (first (funcall processes)))
             (fds (copy-list (rattoon::xwayland-supervisor-listen-fds supervisor)))
             (socket-path (rattoon::x11-socket-path 0))
             (lock-path (rattoon::x11-lock-path 0)))
        (ok process "a satellite is running")
        (ok (probe-file socket-path) "the socket exists while the session runs")
        (ok (probe-file lock-path) "and so does the lock")
        (rattoon:stop session)
        (ok (not (fake-alive process)) "stopping terminates the satellite")
        (ok (fake-terminated process) "through the terminate hook")
        (ok (null (rattoon:compositor-xwayland-supervisor compositor))
            "the supervisor is dropped")
        (ok (null (rattoon:xwayland-display compositor))
            "DISPLAY is cleared")
        (ok (every (lambda (fd) (not (ffi:fd-open-p fd))) fds)
            "both listening descriptors are closed")
        (ok (not (probe-file socket-path)) "the socket file is removed")
        (ok (not (probe-file lock-path)) "and the display lock is removed")))))
