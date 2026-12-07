;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; A screenshot client: ask a running compositor for an output's pixels and
;;;; write them as a PNG.
;;;;
;;;; This is the client wlr-screencopy exists for, and it is deliberately a client
;;;; and nothing more: it connects to whatever is in WAYLAND_DISPLAY, binds
;;;; wl_shm, wl_output and zwlr_screencopy_manager_v1, allocates the buffer the
;;;; compositor asks for, copies one frame into it and writes the pixels out.
;;;; Nothing in it is special to this project's compositor, which is the point of
;;;; exercising the protocol rather than reading the compositor's own target.
;;;;
;;;; Run it through scripts/screenshot.sh, which sets up the Lisp image:
;;;;
;;;;   screenshot.sh                     writes ./screenshot.png
;;;;   screenshot.sh /tmp/shot.png       writes that file
;;;;   screenshot.sh --region 0,0,640,480 /tmp/corner.png
;;;;   screenshot.sh --include-cursor shot.png
;;;;
;;;; Three things a caller should know:
;;;;
;;;;   - The capture is the compositor's presented frame, so a compositor that
;;;;     draws its pointer into the frame includes it whether or not the flag is
;;;;     given, while one that uses a hardware cursor plane cannot include it.
;;;;     The flag is a request, not a promise.
;;;;   - The first advertised wl_output is captured.  Choosing among several is a
;;;;     product decision that needs an output-name option and a compositor that
;;;;     renders more than one output.
;;;;   - The PNG encoder is the framework's readback writer, which is why this
;;;;     script loads the whole framework system: it is the only PNG writer the
;;;;     project has.

(asdf:load-system "cl-compositor-framework")

(defpackage #:coppice-screenshot
  (:use #:cl)
  (:local-nicknames (#:wc #:wayland.client)
                    (#:ffi #:wayland.ffi)
                    (#:png #:cf.backend.headless.png))
  (:export #:capture
           #:main))

(in-package #:coppice-screenshot)

(defparameter +capture-timeout+ 5
  "How long to wait for a frame's answers, in seconds.

A compositor answers a capture request in one event-loop pass, so a wait is only
needed for one that has stopped serving.  A timeout keeps this tool from hanging
on a wedged session and is long enough that a busy one still answers.")

(defstruct capture-request
  "What one invocation asked for."
  (path "screenshot.png")
  (region nil)
  (include-cursor nil))

(defun parse-region (text)
  "Parse a region specification from TEXT.

The text holds X,Y,WIDTH,HEIGHT as four comma-separated integers.  Every part
must be non-negative and both dimensions positive, and a broken specification
signals an error that quotes it.  Returns the four numbers as a list
(X Y WIDTH HEIGHT)."
  (let ((parts (uiop:split-string text :separator ",")))
    (unless (= 4 (length parts))
      (error "~S is not a region; the form is X,Y,WIDTH,HEIGHT" text))
    (let ((numbers (mapcar (lambda (part)
                             (parse-integer part :junk-allowed t))
                           parts)))
      (unless (and (every #'integerp numbers)
                   (every (lambda (number) (not (minusp number))) numbers)
                   (plusp (third numbers))
                   (plusp (fourth numbers)))
        (error "~S is not a region; four non-negative integers with a positive size" text))
      numbers)))

(defun parse-arguments (arguments)
  "Turn the command line into a CAPTURE-REQUEST, or :HELP for --help.

ARGUMENTS is the tail of the command line as strings.  One bare PATH is allowed
and becomes the output file; --region and --include-cursor change what is
captured.  Signals an error on misuse and returns the CAPTURE-REQUEST otherwise."
  (let ((request (make-capture-request))
        (path-given nil))
    (loop while arguments
          do (let ((argument (pop arguments)))
               (cond
                 ((string= argument "--region")
                  (let ((value (pop arguments)))
                    (unless value (error "--region needs X,Y,WIDTH,HEIGHT"))
                    (setf (capture-request-region request) (parse-region value))))
                 ((string= argument "--include-cursor")
                  (setf (capture-request-include-cursor request) t))
                 ((string= argument "--help")
                  (return-from parse-arguments :help))
                 ((and (plusp (length argument)) (char= #\- (char argument 0)))
                  (error "~S is not an option this tool knows" argument))
                 (path-given
                  (error "only one output path may be given"))
                 (t
                  (setf (capture-request-path request) argument
                        path-given t)))))
    request))

;;; ---------------------------------------------------------------------------
;;; The capture
;;; ---------------------------------------------------------------------------

(defun find-global (globals interface)
  "The (NAME INTERFACE VERSION) entry for INTERFACE in GLOBALS, or NIL when the
compositor never announced it."
  (find interface globals :key #'second :test #'string=))

(defun bind-interface (registry globals interface version)
  "Bind INTERFACE at VERSION from REGISTRY and return the proxy.

GLOBALS is what the registry announced, and VERSION is clamped to the version the
compositor offered, so a client written against newer XML still runs against an
older session.  Signals an error when the interface was never announced."
  (let ((global (find-global globals interface)))
    (unless global
      (error "the compositor does not offer ~A" interface))
    (wc:wl-registry.bind registry (first global) interface
                         (min version (third global)))))

(defun wait-for (display predicate description)
  "Dispatch DISPLAY until PREDICATE is true; signal an error when it never is.

DESCRIPTION names what was being waited for, so the failure says which answer
never arrived."
  (let ((deadline (+ (get-internal-real-time)
                     (* +capture-timeout+ internal-time-units-per-second))))
    (loop
      (when (funcall predicate) (return t))
      (when (> (get-internal-real-time) deadline)
        (error "the compositor did not send ~A within ~D seconds"
               description +capture-timeout+))
      (wc:dispatch display :timeout 0.05))))

(defun capture (request)
  "Capture one frame as REQUEST describes and write it; returns the path.

REQUEST is a CAPTURE-REQUEST.  Connects to the session named in the environment,
captures the first advertised output or the requested region of that output, and
writes a PNG to the requested path.  Signals an error when the compositor
refuses the capture or does not answer it within +CAPTURE-TIMEOUT+."
  (let* ((display (wc:connect))
         (registry nil)
         (frame nil)
         (pool nil)
         (buffer nil)
         (globals '()))
    (unwind-protect
         (progn
           (setf registry (wc:wl-display.get-registry display))
           (push (lambda (event &rest arguments)
                   (when (eq event :global)
                     (push arguments globals)))
                 (wc:proxy-hooks registry))
           (wc:roundtrip display)
           (let* ((shm (bind-interface registry globals "wl_shm" 1))
                  (manager (bind-interface registry globals
                                           "zwlr_screencopy_manager_v1" 3))
                  (output (bind-interface registry globals "wl_output" 4))
                  (overlay-cursor (if (capture-request-include-cursor request) 1 0))
                  (region (capture-request-region request))
                  (shape nil)
                  (status nil))
             (setf frame (if region
                             (destructuring-bind (x y width height) region
                               (wc:zwlr-screencopy-manager-v1.capture-output-region
                                manager overlay-cursor output x y width height))
                             (wc:zwlr-screencopy-manager-v1.capture-output
                              manager overlay-cursor output)))
             (push (lambda (event &rest arguments)
                     (case event
                       (:buffer (setf shape arguments))
                       ((:ready :failed) (setf status event))))
                   (wc:proxy-hooks frame))
             (wc:flush display)
             (wait-for display (lambda () (or shape status)) "the frame's buffer shape")
             (when (eq status :failed)
               (error "the compositor cannot capture this frame"))
             (destructuring-bind (format width height stride) shape
               (setf pool (wc:make-client-pool shm (* stride height))
                     buffer (wc:allocate-client-buffer pool
                                                       :width width :height height
                                                       :stride stride
                                                       :format format))
               (wc:zwlr-screencopy-frame-v1.copy frame buffer)
               (wc:flush display)
               (wait-for display (lambda () status) "the captured frame")
               (when (eq status :failed)
                 (error "the compositor failed the copy"))
               (let ((octets (ffi:mapped-octets (wc:client-buffer-pointer buffer)
                                                0 (* stride height))))
                 (png:write-png (capture-request-path request) octets
                                width height)
                 (format t "screenshot: ~A, ~Dx~D~%"
                         (capture-request-path request) width height)
                 (capture-request-path request)))))
      ;; The frame, the buffer and the pool go away however the capture ended: a
      ;; failure must not leave the compositor holding a frame nobody will copy.
      (ignore-errors
        (when frame (wc:zwlr-screencopy-frame-v1.destroy frame)))
      (ignore-errors
        (when buffer (wc:destroy-client-buffer buffer)))
      (ignore-errors
        (when pool (wc:destroy-client-pool pool)))
      (ignore-errors (wc:disconnect display)))))

(defun script-arguments ()
  "The words after -- on the command line.

scripts/screenshot.sh puts this tool's own arguments there, because everything
before -- belongs to SBCL."
  (let ((arguments (uiop:command-line-arguments)))
    (or (cdr (member "--" arguments :test #'string=)) '())))

(defun main (&optional (arguments (script-arguments)))
  "Run the command line and return an exit status.

ARGUMENTS are this tool's arguments as strings.  --help prints the usage and
returns success; a capture failure prints the reason and returns 1."
  (handler-case
      (let ((request (parse-arguments arguments)))
        (if (eq request :help)
            (progn
              (format t "usage: screenshot [--region X,Y,WIDTH,HEIGHT] ~
                         [--include-cursor] [PATH]~%")
              0)
            (progn (capture request) 0)))
    (error (condition)
      (format *error-output* "screenshot: ~A~%" condition)
      1)))
