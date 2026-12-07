;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The performance gate (docs/testing.md §9): what a frame costs on a scene of a given
;;;; size, on both renderers, often enough for a percentile, held against the thresholds
;;;; §9 gives for each case.
;;;;
;;;; The frame log answers "what did *this* frame cost", one frame at a time; this answers
;;;; the other question -- what a frame costs on a scene of a given size -- and counts a case
;;;; as a failure when it crosses its threshold.
;;;;
;;;; What it does, and why each number is the one it is:
;;;;
;;;;   1080p, 1 / 5 / 20 opaque windows   a whole-screen repaint (INVALIDATE-OUTPUT), so
;;;;                                       the number is the composite and not a moving
;;;;                                       window's box: the threshold is about a frame
;;;;   4K, 1 opaque window                the same at the mode the card runs at
;;;;   idle                               CPU over two seconds of a compositor with
;;;;                                       nothing to draw: the reactor's own cost
;;;;   roundtrip                          wl_display.sync through a real socket to the
;;;;                                       compositor in this process
;;;;
;;;; The frame cost measured here is the compositor's CPU time to *draw and submit* the
;;;; frame -- what a person waiting for the next frame pays before the card does anything.
;;;; GPU time is not in this file: it needs a timer query around the frame, and that
;;;; measurement lives in the frame log's `gpu=` field (GL_EXT_disjoint_timer_query), where a
;;;; card walk reports it.
;;;;
;;;; The windows are built here rather than by a client process, for the same reason the
;;;; scene gate does it: a benchmark that measures the client's scheduling is a benchmark
;;;; of the client.  Their pixels are real -- a memfd, a mapping and a wl_shm buffer, the
;;;; same objects a client's commit would leave -- so the GL path uploads them and the
;;;; pixman path reads them.

(asdf:load-system "cl-compositor-framework")

(defpackage #:perf-gate
  (:use #:cl)
  (:local-nicknames (#:cf #:cl-compositor-framework)
                    (#:cf.scene #:cf.scene)
                    (#:srv #:wayland.server)
                    (#:render #:cf.render)
                    (#:ffi #:wayland.ffi)
                    (#:wc #:wayland.client)))

(in-package #:perf-gate)

;; The runtime directory the headless compositor puts its socket in, from XDG_RUNTIME_DIR,
;; and the compositor the current case renders into.
(defparameter *directory* nil)
(defparameter *compositor* nil
  "The compositor being measured.

PUMP serves this compositor while it waits on a client, and the roundtrip benchmark is a
client of it.")

(defparameter *checks* 0)
(defparameter *failures* 0)
(defparameter *frames* (or (ignore-errors
                             (parse-integer (uiop:getenv "PERF_GATE_FRAMES")))
                           60)
  "Frames per case after the warm-up; sixty unless PERF_GATE_FRAMES says otherwise.

Sixty frames is a second of a 60 Hz session's work and enough samples for a p95 that means
something; a benchmark that takes minutes is a benchmark nobody runs.")

;;; ---------------------------------------------------------------------------
;;; The scene: N opaque windows with real shared memory behind them
;;; ---------------------------------------------------------------------------
;;
;; Every case starts from a fresh compositor and this scene: opaque windows tiled over a
;; whole output, their pixels in a memfd, so both renderers draw the same thing and the
;; numbers are comparable between cases.

(defun make-mapped-pool (width height)
  "A wl_shm pool over a memfd, mapped read-write, big enough for one WIDTH x HEIGHT buffer.

Buffers are four bytes to the pixel, the format MAKE-WINDOW-BUFFER asks for.  Returns the
pool, with its mapping in place so the pixels can be written through it."
  (let* ((size (* width height 4))
         (fd (ffi:memfd-create "cl-wayland-perf")))
    (ffi:set-file-size fd size)
    (let ((pool (make-instance 'srv:shm-pool :fd fd :size size)))
      (setf (srv:shm-pool-mapping pool)
            (ffi:map-file fd size :protection (logior ffi:+prot-read+
                                                      ffi:+prot-write+)))
      pool)))

(defun make-window-buffer (width height colour)
  "A drawable shm buffer of WIDTH x HEIGHT, filled with COLOUR (0xAARRGGBB).

Returns the buffer, with its pool, offset, stride and format set, so a surface can carry it
as its current buffer with no client on the other end."
  (let* ((pool (make-mapped-pool width height))
         (buffer (make-instance 'srv:shm-buffer :pool pool :offset 0
                                                :width width :height height
                                                :stride (* 4 width) :format 0))
         (mapping (srv:shm-pool-mapping pool)))
    (dotimes (index (* width height))
      (setf (cffi:mem-aref mapping :unsigned-int index) colour))
    buffer))

(defun add-window (compositor buffer x y)
  "A mapped window at (X, Y) whose current buffer is BUFFER; returns its surface.

The client behind it is a stand-in with no socket (fd -1), because nothing here dispatches
a request from it: being mapped, current and placed is all a frame asks of a surface."
  (let* ((display (cf:compositor-display compositor))
         (client (make-instance 'srv:client :id 90 :display display :fd -1))
         (surface (make-instance 'cf:cf-surface :client client :id 91
                                              :interface nil :version 1)))
    (setf (srv:surface-current-buffer surface) buffer
          (srv:surface-current-x surface) 0
          (srv:surface-current-y surface) 0
          (srv:surface-mapped-p surface) t)
    (let ((node (cf:on-new-toplevel compositor surface)))
      (cf.scene:set-node-position node x y)
      surface)))

(defun populate (compositor count)
  "COUNT opaque windows tiled over the whole output, so a full repaint draws all of them.

The tiling is as square as COUNT allows, and each window is a whole cell of it: a frame of
this scene reads every pixel from a client's buffer, which is what makes the number
comparable between one surface and twenty.  Returns the surfaces."
  (let* ((output-width (cf:compositor-width compositor))
         (output-height (cf:compositor-height compositor))
         (columns (ceiling (sqrt count)))
         (rows (ceiling (/ count columns)))
         (cell-width (floor output-width columns))
         (cell-height (floor output-height rows)))
    (loop for index below count
          for column = (mod index columns)
          for row = (floor index columns)
          collect (add-window compositor
                              (make-window-buffer cell-width cell-height
                                                  ;; Opaque, and a different colour per
                                                  ;; window: a frame of translucent windows
                                                  ;; is another cost.
                                                  (logior #xFF000000
                                                          (ldb (byte 24 0)
                                                               (* #x2A3B4C (1+ index)))))
                              (* column cell-width)
                              (* row cell-height)))))

;;; ---------------------------------------------------------------------------
;;; Timing
;;; ---------------------------------------------------------------------------
;;
;; Two clocks, one per question: the monotonic clock around a single frame, and the
;; kernel's own accounting over a span for the idle cost, which no single frame shows.

(defun percentile (sorted fraction)
  "The FRACTION quantile of SORTED, a list of numbers in ascending order, by nearest rank.

Returns the element at rank (FRACTION x length), capped at the last one, so a small sample
yields the largest value instead of running off the end."
  (let* ((count (length sorted))
         (index (min (1- count) (max 0 (floor (* fraction count))))))
    (nth index sorted)))

(defun measure-frames (compositor frames)
  "Render FRAMES whole-screen frames; return (values p50 p95 mean) in milliseconds.

Three frames are drawn before the timed ones, so whatever a renderer sets up on its first
frame stays out of the sample.  INVALIDATE-OUTPUT before each frame asks for the whole
screen, which is the cost the thresholds are about -- a partial frame is the *normal* cost,
and the frame log reports it per frame."
  (dotimes (warmup 3)
    (cf:invalidate-output compositor)
    (cf:render-frame compositor))
  (let ((times '()))
    (dotimes (index frames)
      (declare (ignore index))
      (cf:invalidate-output compositor)
      (let ((started (ffi:monotonic-seconds)))
        (cf:render-frame compositor)
        (push (* 1000.0 (- (ffi:monotonic-seconds) started)) times)))
    (let ((sorted (sort times #'<)))
      (values (percentile sorted 0.5)
              (percentile sorted 0.95)
              (/ (reduce #'+ times) (length times))))))

(defun process-cpu-seconds ()
  "CPU time this process has spent in user and system mode, from /proc/self/stat.

Returns a float.  Only the difference between two readings is used, so the scale matters
and the absolute value does not."
  (with-open-file (stream "/proc/self/stat")
    (let* ((line (read-line stream))
           (close (position #\) line))
           (fields (uiop:split-string (subseq line (+ close 2)) :separator '(#\Space))))
      ;; Counting from the state letter, utime is the 12th field and stime the 13th.
      (/ (+ (parse-integer (nth 11 fields))
            (parse-integer (nth 12 fields)))
         (float internal-time-units-per-second)))))

(defun measure-idle (compositor seconds)
  "Idle cost of COMPOSITOR as a percentage of one core.

SECONDS is how long the display is run with nothing to draw, which is what makes the figure
the reactor's own cost -- the poll loop and its timers -- and not a frame's."
  (let* ((display (cf:compositor-display compositor))
         (started (process-cpu-seconds))
         (deadline (+ (ffi:monotonic-seconds) seconds)))
    (loop while (< (ffi:monotonic-seconds) deadline)
          do (srv:run-once display :timeout 0.02))
    (* 100.0 (/ (- (process-cpu-seconds) started) seconds))))

;;; ---------------------------------------------------------------------------
;;; Roundtrip: a real client socket to the compositor in this process
;;; ---------------------------------------------------------------------------
;;
;; The one number that is about the protocol rather than the renderer, so it is taken over
;; a connection a real client would recognise, alive for the length of the measurement.

(defun pump (display predicate &key (seconds 5))
  "Serve the compositor and the client until PREDICATE returns true.

DISPLAY is the client connection to dispatch and *compositor* supplies the compositor side;
neither call blocks, so both sides make progress in the same loop.  SECONDS bounds the wait,
so a lost event fails the caller rather than hanging it.  Returns true when PREDICATE
returned true, NIL when SECONDS ran out first."
  (let ((compositor-display (cf:compositor-display *compositor*))
        (deadline (+ (ffi:monotonic-seconds) seconds)))
    (loop
      (when (funcall predicate) (return t))
      (when (> (ffi:monotonic-seconds) deadline) (return nil))
      (srv:run-once compositor-display :timeout 0)
      (wc:dispatch display :timeout 0))))

(defun measure-roundtrip (iterations)
  "Median and p95 microseconds of a wl_display.sync roundtrip, through the compositor's
socket.

ITERATIONS syncs are timed; returns (values p50 p95) in microseconds.  The client is this
process, the socket is the one a real client would use, and the compositor is the one under
test: what is measured is the protocol's own cost, not a process switch."
  (let* ((display (wc:connect))
         (times '()))
    (unwind-protect
         (dotimes (index iterations)
           (declare (ignore index))
           (let* ((callback (wc:wl-display.sync display))
                  (done nil)
                  (started 0.0))
             (push (lambda (event &rest arguments)
                     (declare (ignore arguments))
                     (when (eq event :done) (setf done t)))
                   (wc:proxy-hooks callback))
             (setf started (ffi:monotonic-seconds))
             (wc:flush display)
             (unless (pump display (lambda () done))
               (error "a wl_display.sync roundtrip never completed"))
             (push (* 1000000.0 (- (ffi:monotonic-seconds) started)) times)))
      (wc:disconnect display))
    (let ((sorted (sort times #'<)))
      (values (percentile sorted 0.5) (percentile sorted 0.95)))))

;;; ---------------------------------------------------------------------------
;;; One renderer's row
;;; ---------------------------------------------------------------------------
;;
;; The plumbing every case shares: a headless compositor on one renderer, and the report
;; line that turns its numbers into a pass or a fail.

;; A headless WIDTH x HEIGHT compositor with BODY called inside it, which is how every case
;; gets its own scene; RENDERER is a renderer instance, or NIL for the compositor's own
;; default.  *compositor* is bound for BODY, and the display is closed on the way out
;; whichever way BODY leaves, so one case cannot leak into the next.  Returns whatever BODY
;; returns.
(defun call-with-compositor (width height renderer body)
  (let ((*compositor* (cf:make-headless-compositor
                       :width width :height height :scale 1
                       :display-name "perf-0" :runtime-dir *directory*
                       :background #xFF000000 :renderer renderer)))
    (unwind-protect (funcall body)
      (srv:close-display (cf:compositor-display *compositor*)))))

(defun report (name value threshold unit &key (enforce t))
  "Print one benchmark's line; return true when VALUE is within THRESHOLD.

NAME labels the line, and VALUE and THRESHOLD are both in UNIT.  ENFORCE NIL prints the
line as reported and never fails on it.  Every line counts towards *checks*, and a failed
one towards *failures*, which is what the exit status is made of."
  (incf *checks*)
  (let ((ok (or (not enforce) (<= value threshold))))
    (format t "  ~:[FAIL~;ok  ~] ~28A ~8,2F ~A (threshold ~8,2F~@[ ~A~])~%"
            ok name value unit threshold
            (unless enforce " -- reported, not enforced"))
    (unless ok (incf *failures*))
    ok))

(defun renderer-case (width height renderer count)
  "Time COUNT windows on a fresh WIDTH x HEIGHT compositor running RENDERER.

Returns (values p50 p95 mean) in milliseconds, measured as MEASURE-FRAMES does."
  (call-with-compositor
    width height renderer
    (lambda ()
      (populate *compositor* count)
      (measure-frames *compositor* *frames*))))

(defun benchmark-renderer (label renderer &key (4k-threshold-enforced t))
  "Run the frame benchmarks for RENDERER and print one line per case.

LABEL heads the group.  4K-THRESHOLD-ENFORCED NIL reports the 4K row without failing on it.
P95 is what is enforced: a threshold about `a frame' is about the frames a person notices,
and a mean hides them.  The 4K row is the GPU path's promise (docs/testing.md §9), so a
pixman session prints it for the comparison and does not fail on it.  Returns no values."
  (format t "~%~A~%" label)
  (flet ((report-case (name width height count threshold)
           (multiple-value-bind (p50 p95 mean)
               (renderer-case width height renderer count)
             (declare (ignore mean))
             (report (format nil "~A: ~D surface~:P, p95" name count)
                     p95 threshold "ms"
                     :enforce (or 4k-threshold-enforced (/= width 3840)))
             (format t "       ~28A p50 ~8,2F ms~%" "" p50))))
    (report-case "1080p" 1920 1080 1 1.5)
    (report-case "1080p" 1920 1080 5 4.0)
    (report-case "1080p" 1920 1080 20 12.0)
    (report-case "4K" 3840 2160 1 5.0))
  (values))

;;; ---------------------------------------------------------------------------
;;; Main
;;; ---------------------------------------------------------------------------
;;
;; The order is the argument: pixman, the fallback every machine has, first; the GPU path
;; next, skipped with a note rather than a failure when the machine has no renderer; and
;; the two numbers no renderer enters last, in a compositor of their own.

;; Runs every benchmark and exits with status 0 when it printed a line and none failed.
;; A missing XDG_RUNTIME_DIR is a failure of the harness, not of the compositor, and stops
;; the gate before it can measure anything.
(defun main ()
  (setf *directory* (uiop:getenv "XDG_RUNTIME_DIR"))
  (unless (and *directory* (plusp (length *directory*)))
    (format t "  FAIL no XDG_RUNTIME_DIR; the driver script provides one~%")
    (uiop:quit 1))
  (format t "perf-gate: the frame costs phase 5's exit gate names (docs/testing.md §9)~%")
  (format t "~&  frames per case: ~D, after 3 warm-up frames; p95 is what is enforced~%"
          *frames*)
  ;; Pixman first: it is the fallback every machine has, and the number the GPU path is
  ;; compared against.
  (benchmark-renderer "pixman (the fallback; the 4K row is reported, not enforced)" nil
                     :4k-threshold-enforced nil)
  (handler-case
      (let ((gl (cf.render.gles2:make-gles2-renderer)))
        (unwind-protect
             (benchmark-renderer "gles2 (the phase-5 path)" gl)
          (cf.render.gles2:close-gles2-renderer gl)))
    (cf.render.gles2:gles2-error (condition)
      (format t "  skip  no GPU renderer on this machine: ~A~%"
              (cf.render.gles2:gles2-error-detail condition))))
  ;; The two numbers no renderer enters: idle CPU and the roundtrip, both measured in the
  ;; default compositor.
  (call-with-compositor
    1920 1080 nil
    (lambda ()
      (report "idle compositor" (measure-idle *compositor* 2.0) 1.0 "% CPU")
      (multiple-value-bind (p50 p95) (measure-roundtrip 200)
        (declare (ignore p50))
        (report "roundtrip (p95)" p95 200.0 "µs"))))
  (format t "~%  ---- ~D benchmark~:P, ~D failed~%" *checks* *failures*)
  (uiop:quit (if (and (zerop *failures*) (plusp *checks*)) 0 1)))

(main)
