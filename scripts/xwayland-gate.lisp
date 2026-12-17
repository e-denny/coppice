;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Xwayland gate: a real headless coppice session, the real xwayland-satellite, and
;;;; a real X11 client (xprop) exercising on-demand startup, DISPLAY for children,
;;;; crash restart and display cleanup.
;;;;
;;;; Run by scripts/xwayland-gate.sh with a private runtime directory in
;;;; XWAYLAND_GATE_RUNTIME_DIR and the real /tmp/.X11-unix and /tmp display lock
;;;; directories.  The script skips (77) when xwayland-satellite or xprop is absent.
;;;;
;;;; What only a real satellite can answer: that the listening descriptors name the
;;;; X11 sockets Xwayland actually binds (SBCL's launcher closes inherited descriptors
;;;; unless :PRESERVE-FDS names them), that Xwayland accepts a real libxcb client, and
;;;; that killing the satellite leaves the supervisor able to start another one and
;;;; serve another client.

(require :sb-posix)
(asdf:load-system "coppice")

(in-package #:cl-user)

(defparameter *checks* 0)
(defparameter *failures* 0)

(defun check (value description &rest arguments)
  "Count and report one check."
  (incf *checks*)
  (if value
      (format t "  ok   ~A~%" (apply #'format nil description arguments))
      (progn
        (incf *failures*)
        (format t "  FAIL ~A~%" (apply #'format nil description arguments)))))

(defun skip (reason &rest arguments)
  "Exit 77 with the reason this machine cannot run the gate."
  (format t "xwayland-gate: skip ~A~%" (apply #'format nil reason arguments))
  (uiop:quit 77))

(defun pump-until (session predicate seconds)
  "Run SESSION cycles until PREDICATE answers true, or SECONDS elapse."
  (let ((deadline (+ (get-internal-real-time)
                     (* seconds internal-time-units-per-second))))
    (loop
      (let ((value (funcall predicate)))
        (when value (return value))
        (when (> (get-internal-real-time) deadline) (return nil))
        (coppice:advance session :timeout 0.01)))))

(defun read-file-if-present (path)
  "PATH's contents as a string, or an empty string when nothing was written."
  (if (probe-file path) (uiop:read-file-string path) ""))

(defun run-xprop (session display runtime-dir timeout)
  "Run xprop -root against DISPLAY while pumping SESSION; return four values.

Returns finished-p, exit status, stdout and stderr.  The child is killed if it does
not finish within TIMEOUT seconds."
  (let* ((output (format nil "~A/xprop.out" runtime-dir))
         (errors (format nil "~A/xprop.err" runtime-dir)))
    (uiop:delete-file-if-exists output)
    (uiop:delete-file-if-exists errors)
    (let ((process (uiop:launch-program
                    (list "/usr/bin/env" (format nil "DISPLAY=~A" display)
                          "xprop" "-root")
                    :wait nil :output output :error-output errors)))
      (let ((finished (pump-until session
                                  (lambda () (not (uiop:process-alive-p process)))
                                  timeout)))
        (if finished
            (values t (uiop:wait-process process)
                    (read-file-if-present output)
                    (read-file-if-present errors))
            (progn
              (ignore-errors (uiop:terminate-process process))
              (values nil nil (read-file-if-present output)
                      (read-file-if-present errors))))))))

(defun check-restart (session supervisor display runtime-dir process)
  "Kill PROCESS, wait for SUPERVISOR to start another satellite, and run xprop again."
  (let ((pid (uiop:process-info-pid process)))
    (sb-posix:kill pid sb-posix:sigkill)
    (let ((restarted (pump-until
                      session
                      (lambda ()
                        (let ((current (coppice::xwayland-supervisor-process supervisor)))
                          (and current
                               (not (eq current process))
                               (coppice:xwayland-process-alive-p current))))
                      10)))
      (check restarted "the supervisor restarted the satellite after a crash")
      (when restarted
        (multiple-value-bind (finished status output errors)
            (run-xprop session display runtime-dir 20)
          (check finished "xprop connected and finished after the restart")
          (check (eql status 0)
                 "the restarted X server answered (status ~S, stderr ~S)"
                 status (string-right-trim '(#\Newline) errors))
          (check (search "_NET_SUPPORTING_WM_CHECK" output)
                 "and the new root window has the satellite's properties"))))))

(defun main ()
  (let* ((runtime-dir (or (uiop:getenv "XWAYLAND_GATE_RUNTIME_DIR")
                          (error "XWAYLAND_GATE_RUNTIME_DIR is not set")))
         (session nil)
         (compositor nil)
         (supervisor nil)
         (socket-path nil)
         (lock-path nil))
    (unwind-protect
         (progn
           (setf session (coppice:start :mode :headless
                                       :width 320 :height 240
                                       :workspace-count 1
                                       :display-name "wayland-0"
                                       :runtime-dir runtime-dir
                                       :state-file nil :config-path nil))
           (setf compositor (coppice:session-compositor session))
           (coppice:set-xwayland :enabled t)
           (setf supervisor (coppice:compositor-xwayland-supervisor compositor))
           (check supervisor "a supervisor and its X11 listening socket were created")
           (let ((display (coppice:xwayland-display compositor)))
             (check display "a display was allocated (~A)" display)
             (when supervisor
               (let ((number (coppice::xwayland-supervisor-display-number supervisor)))
                 (setf socket-path (coppice::x11-socket-path number)
                       lock-path (coppice::x11-lock-path number))
                 (check (probe-file socket-path)
                        "the filesystem X11 socket exists at ~A" socket-path)
                 (check (probe-file lock-path)
                        "and the display lock exists at ~A" lock-path)
                 (check (null (coppice::xwayland-supervisor-process supervisor))
                        "nothing is running before an X client connects")
                 (check (search (format nil "DISPLAY=~A" display)
                                (format nil "~{~A~^ ~}"
                                        (coppice::spawn-environment compositor)))
                        "a child's environment points at this X display")
                 (multiple-value-bind (finished status output errors)
                     (run-xprop session display runtime-dir 20)
                   (check finished "xprop connected and finished")
                   (check (eql status 0)
                          "xprop exited 0 (status ~S, stderr ~S)"
                          status (string-right-trim '(#\Newline) errors))
                   (check (search "_NET_SUPPORTING_WM_CHECK" output)
                          "xprop read the root window properties set by the satellite")
                   (let ((process (coppice::xwayland-supervisor-process supervisor)))
                     (check (and process (coppice:xwayland-process-alive-p process))
                            "on-demand startup left the satellite running")
                     (when (and process (coppice:xwayland-process-alive-p process))
                       (check-restart session supervisor display runtime-dir process))))))))
      (when session
        (ignore-errors (coppice:stop session)))
      (when socket-path
        (check (not (probe-file socket-path)) "stopping removed the X11 socket"))
      (when lock-path
        (check (not (probe-file lock-path)) "and removed the display lock")))
    (format t "xwayland-gate: ~D checks, ~D failed~%" *checks* *failures*)
    (uiop:quit (if (and (zerop *failures*) (plusp *checks*)) 0 1))))

(main)
