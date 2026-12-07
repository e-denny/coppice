;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The screenshot gate: a real compositor, a real window and the real tool.
;;;;
;;;; scripts/screenshot-gate.sh sets XDG_RUNTIME_DIR and WAYLAND_DISPLAY, checks
;;;; the environment and decodes the PNGs afterwards; this file is the run.
;;;;
;;;; Two connections and two images are involved:
;;;;
;;;;   this image                 the headless compositor, 16x12 at #xFF204060,
;;;;                              and a client connection drawing a white 2x2
;;;;                              window at (4, 3)
;;;;   scripts/screenshot.sh      the tool, as a child process
;;;;
;;;; The compositor is pumped from a timer, so the tool's roundtrips are answered
;;;; while this image waits for the child to exit.  The PNG itself is out of reach
;;;; here, so the wrapper decodes it and checks its pixels; this file checks the
;;;; child's exit status and the file's existence.

;; Quicklisp and the source registry come from scripts/lib.sh, which the wrapper
;; sources before it loads this file.
(asdf:load-system "cl-compositor-framework")

(defpackage #:screenshot-gate
  (:use #:cl)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:cf #:cf)
                    (#:wc #:wayland.client)
                    (#:reactor #:wayland.reactor)
                    (#:ffi #:wayland.ffi)))

(in-package #:screenshot-gate)

(defparameter *background* #xFF204060
  "The opaque ARGB8888 background colour that every capture must contain.")

;; The window's surface position: the wrapper expects white at (5, 4) in the whole
;; frame and at (2, 2) inside the region clipped from (2, 1).
(defparameter *window-x* 4)
(defparameter *window-y* 3)

(defun white-pixels (width height)
  "Returns a WIDTH by HEIGHT opaque white ARGB8888 pixel buffer."
  (let ((octets (make-array (* 4 width height)
                            :element-type '(unsigned-byte 8)
                            :initial-element #xFF)))
    octets))

(defun draw-window (display)
  "Maps a 2x2 white window at (*WINDOW-X*, *WINDOW-Y*) and returns its client connection.

DISPLAY is the compositor's display; the client connects to the same socket and
binds wl_compositor, wl_shm and a 16-byte pool of its own.  The client's reactor
pumps the server while the requests are answered, which is what lets one image
own both ends without threads; the timer is cancelled before returning, so the
pumping afterwards belongs to PUMP-UNTIL."
  (let ((client (wc:connect :path (srv:display-socket-path display))))
    (let ((timer (reactor:add-timer
                  (wc:display-reactor client) 0.001
                  (lambda (timer)
                    (declare (ignore timer))
                    (srv:run-once display :timeout 0))
                  :repeat 0.001)))
      (unwind-protect
           (let* ((registry (wc:wl-display.get-registry client))
                  (globals '()))
             (push (lambda (event &rest arguments)
                     (when (eq event :global)
                       (push arguments globals)))
                   (wc:proxy-hooks registry))
             (wc:roundtrip client)
             (flet ((bind (interface version)
                      (wc:wl-registry.bind
                       registry
                       (first (find interface globals :key #'second :test #'string=))
                       interface version)))
               (let* ((compositor (bind "wl_compositor" 1))
                      (shm (bind "wl_shm" 1))
                      (pool (wc:make-client-pool shm 16))
                      (buffer (wc:allocate-client-buffer pool :width 2 :height 2
                                                         :stride 8 :format 0))
                      (surface (wc:wl-compositor.create-surface compositor))
                      (pixels (white-pixels 2 2)))
                 (ffi:write-mapped-octets (wc:client-buffer-pointer buffer) 0 pixels)
                 (wc:wl-surface.attach surface buffer *window-x* *window-y*)
                 (wc:wl-surface.damage surface 0 0 2 2)
                 (wc:wl-surface.commit surface)
                 (wc:flush client)
                 (wc:roundtrip client)
                 client)))
        (reactor:cancel-timer (wc:display-reactor client) timer)))))

(defun pump-until (compositor process timeout)
  "Runs COMPOSITOR until PROCESS exits or TIMEOUT seconds pass; true on exit.

COMPOSITOR is the compositor that must answer the child's Wayland requests,
PROCESS the child and TIMEOUT the deadline in seconds.  Returns T when PROCESS
exits on its own, and NIL once the deadline passes, after asking PROCESS to
terminate; that request is best-effort, since the child may have exited between
the two checks."
  (let ((display (cf:compositor-display compositor))
        (deadline (+ (get-internal-real-time)
                     (* timeout internal-time-units-per-second))))
    (loop
      (unless (uiop:process-alive-p process)
        (return t))
      (when (> (get-internal-real-time) deadline)
        (ignore-errors (uiop:terminate-process process))
        (return nil))
      (srv:run-once display :timeout 0.01))))

(defun run-tool (compositor tool arguments timeout)
  "Runs TOOL with ARGUMENTS while pumping COMPOSITOR; returns its exit code or NIL.

COMPOSITOR answers the tool's Wayland requests, TOOL is the program to run,
ARGUMENTS is the list of its command-line arguments and TIMEOUT bounds the run in
seconds.  The child writes to this image's standard output and error output, so
its messages reach the wrapper's log.  Returns the exit code once the tool exits,
and NIL when PUMP-UNTIL has to terminate it first."
  (let ((process (uiop:launch-program (cons tool arguments)
                                      :output *standard-output*
                                      :error-output *error-output*)))
    (when (pump-until compositor process timeout)
      (uiop:wait-process process))))

;; The run itself, called from the bottom of the file.  SCREENSHOT_TOOL names the
;; tool under test; SCREENSHOT_PNG and SCREENSHOT_REGION_PNG name the two files it
;; must write, defaulting to /tmp/screenshot-gate.  Returns the number of failed
;; checks.
(defun gate ()
  (let* ((tool (or (uiop:getenv "SCREENSHOT_TOOL")
                   (error "SCREENSHOT_TOOL is not set")))
         (full (or (uiop:getenv "SCREENSHOT_PNG")
                   "/tmp/screenshot-gate/whole.png"))
         (region (or (uiop:getenv "SCREENSHOT_REGION_PNG")
                     "/tmp/screenshot-gate/region.png"))
         (compositor (cf:make-headless-compositor
                      :width 16 :height 12 :background *background*
                      :display-name (uiop:getenv "WAYLAND_DISPLAY")
                      :runtime-dir (uiop:getenv "XDG_RUNTIME_DIR")))
         (display (cf:compositor-display compositor))
         (failures 0)
         (client nil))
    ;; The wrapper asserts plain background and window pixels, so no pointer is drawn.
    (setf (cf:compositor-cursor-visible-p compositor) nil)
    (unwind-protect
         (progn
           (setf client (draw-window display))
           (cf:render-frame compositor)
           (format t "  ok   the compositor drew: (0,0) = #x~8,'0X, (~D,~D) = #xFFFFFFFF~%"
                   (cf:frame-pixel compositor 0 0) *window-x* *window-y*)
           (let ((code (run-tool compositor tool (list full) 30)))
             (if (and code (zerop code) (uiop:file-exists-p full))
                 (format t "  ok   the whole-output screenshot was written~%")
                 (progn
                   (incf failures)
                   (format t "  FAIL the whole-output screenshot: exit ~S~%" code))))
           ;; The region is clipped from (2, 1), which puts the window at (2, 2) in it.
           (let ((code (run-tool compositor tool
                                 (list "--region" "2,1,6,4" region) 30)))
             (if (and code (zerop code) (uiop:file-exists-p region))
                 (format t "  ok   the region screenshot was written~%")
                 (progn
                   (incf failures)
                   (format t "  FAIL the region screenshot: exit ~S~%" code))))
           failures)
      (when client (ignore-errors (wc:disconnect client)))
      (srv:close-display display))))

;; The wrapper only sees this process's exit status, so the failure count is
;; turned into a status here.
(let ((failures (gate)))
  (format t "screenshot-gate: ~[all checks passed~:;~D failed~]~%" failures failures)
  (uiop:quit (if (zerop failures) 0 1)))
