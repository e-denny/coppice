;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; tinywl's entry point: read a short command line, start a session, say what draws,
;;;; run it, and stop it.
;;;;
;;;; tinywl.c's main creates the backend, the renderer, the compositor, the seat and
;;;; the shell, then runs the event loop.  The framework's defaults build all of that
;;;; from one call to START, so what is left here is the policy a person sets on a
;;;; command line: which backend the output comes from (a window inside another
;;;; compositor, a target in memory, or a card on a VT), how big and how dense the
;;;; output is, and the names a session needs -- its socket, its runtime directory,
;;;; the card, the connector, and the client to launch.
;;;;
;;;; MAIN is the whole interface.  It returns an exit code for a saved image and can be
;;;; called from a REPL for a session in progress, because a running Lisp image is this
;;;; compositor's control surface.

(in-package #:tinywl)

(defparameter +usage+
  "Usage: tinywl [OPTIONS]

  --headless            render into memory; input must be injected (a test backend)
  --nested              run as a window inside the compositor in WAYLAND_DISPLAY
  --drm                 take a VT: a seat, the card it hands out, and that screen
  --gl                  draw with the GPU (EGL/GLES2) instead of pixman; the scanout
                        buffer is imported as a dma-buf, so nothing is copied.  Needs
                        --drm and a usable GPU; says so if there is none
  --card PATH           the card to take with --drm (default: the first card with a
                        connector plugged into it, which is not card0 on every machine)
  --connector NAME      which output of it to program (default: the first connected)
  --parent PATH         the parent's socket (implies --nested)
  --size WxH            output size in layout pixels (default 1280x800)
  --scale N             device pixels per layout pixel (default 1); 2 draws at
                        the density of a HiDPI output
  --launch CMD [ARG...] start CMD with ARG... (default weston-terminal) as a client of ours,
                        taking the rest of the command line:
                        immediately, and again on Alt+Shift+Return
  --display NAME        the name of our own socket (default wayland-0 headless,
                        tinywl-1 nested and on a VT, where the session compositor
                        very likely owns wayland-0)
  --runtime-dir DIR     where the socket goes (default XDG_RUNTIME_DIR)
  --stats SECONDS       write one line of numbers (rss, fds, frames, partial, flips)
                        every SECONDS to the log, for a soak; 0 (default) is quiet, and
                        TINYWL_STATS_INTERVAL sets the same thing from the environment
  --help                this text

On a VT, TINYWL_FRAME_LOG names a file (or 1 for stderr) that gets one line per
frame -- the frame and its buffer, the three damage boxes, and the flip's own
completion, wait and gap in milliseconds.  It is off by default; it exists to read
a flicker from the console, because a flicker cannot be photographed.

With none of --headless, --nested or --drm, tinywl nests when WAYLAND_DISPLAY
names a live compositor and runs headless otherwise.  --drm needs a seat it may
take, so run it from a text console and not from inside a compositor that already
owns the screen; it gives the screen back on Alt+Esc and on SIGINT, SIGTERM or
SIGHUP.  Press Alt+Esc to quit, Alt+F1 to send the bottom window to the front,
Alt+Shift+Return to start a terminal, Alt+left-drag to move a window and
Alt+right-drag to resize it from the edge under the pointer.
")

;;; ---------------------------------------------------------------------------
;;; The command line
;;; ---------------------------------------------------------------------------

(defun parse-size (text)
  "Parse TEXT as WIDTHxHEIGHT and return the width and height as two values.

TEXT is split at the first #\x, and each side must begin with a positive integer;
characters after a number on either side are ignored.  Signals an error that names
TEXT when the form or either number is wrong, so a mistyped --size can be read and
corrected at the terminal."
  (let ((x (position #\x text)))
    (unless x
      (error "~S is not a size; the form is WIDTHxHEIGHT, for example 512x512" text))
    (let ((width (parse-integer text :end x :junk-allowed t))
          (height (parse-integer text :start (1+ x) :junk-allowed t)))
      (unless (and width height (plusp width) (plusp height))
        (error "~S is not a size; both dimensions must be positive integers" text))
      (values width height))))

(defun parse-arguments (arguments)
  "Translate ARGUMENTS into the keyword arguments START takes, or return :HELP.

ARGUMENTS is a list of command-line strings.  The value is a property list whose :MODE
is :HEADLESS, :NESTED or :DRM; with no mode named it is :NESTED when a parent
compositor answers at WAYLAND_DISPLAY and :HEADLESS otherwise.  --parent implies
:nested and adds :PARENT-PATH, --launch takes the rest of the command line, and :HELP
means the caller prints the usage text.

Signals an error on an unknown option, on an option whose value is missing, and on a
size, a scale or a statistics interval that does not parse.

Deliberately hand-written: the option set is small and fixed, and a compositor's
command line is the one interface that must not need a library to read."
  (let ((options '())
        (mode nil)
        (parent nil)
        (help nil))
    (loop for rest on arguments
          for argument = (first rest)
          do (flet ((value ()
                      (or (second rest)
                          (error "~A needs a value" argument)))
                    (skip ()
                      (setf rest (cdr rest))))
               (cond
                 ((string= argument "--headless") (setf mode :headless))
                 ((string= argument "--nested") (setf mode :nested))
                 ((string= argument "--drm") (setf mode :drm))
                 ((string= argument "--gl") (setf options (list* :gl t options)))
                 ((string= argument "--card")
                  (setf options (list* :card (value) options))
                  (skip))
                 ((string= argument "--connector")
                  (setf options (list* :connector (value) options))
                  (skip))
                 ((string= argument "--parent") (setf parent (value) mode :nested) (skip))
                 ((string= argument "--size")
                  (multiple-value-bind (width height) (parse-size (value))
                    (setf options (list* :width width :height height options)))
                  (skip))
                 ((string= argument "--scale")
                  (let ((scale (parse-integer (value) :junk-allowed t)))
                    (unless (and scale (plusp scale))
                      (error "~A is not a scale; it must be a positive integer" (value)))
                    (setf options (list* :scale scale options)))
                  (skip))
                 ((string= argument "--display") (setf options (list* :display-name (value) options)) (skip))
                 ;; A launcher and its arguments are the rest of the command line.  They
                 ;; stay a list instead of a shell string: what to launch is policy, and
                 ;; a compositor's policy belongs to the running image.  Taking one word
                 ;; would exec "weston-simple-egl -f" as a single file name and log "not
                 ;; found", and a client with options is still a client.
                 ((string= argument "--launch")
                  (unless (rest rest)
                    (error "--launch needs a command"))
                  (setf options (list* :launch (copy-list (rest rest)) options))
                  (return))
                 ((string= argument "--runtime-dir") (setf options (list* :runtime-dir (value) options)) (skip))
                 ((string= argument "--stats")
                  (let ((seconds (parse-integer (value) :junk-allowed t)))
                    (unless (and seconds (not (minusp seconds)))
                      (error "~A is not a statistics interval; it is a number of seconds" (value)))
                    (setf options (list* :stats-interval seconds options)))
                  (skip))
                 ((string= argument "--help") (setf help t))
                 (t (error "unknown option ~S" argument)))))
    (when help
      (return-from parse-arguments :help))
    ;; A socket that exists is the compositor's own announcement that it is there, so
    ;; the probe decides the default mode: nested inside a live compositor, headless
    ;; otherwise.  An explicitly requested nested session whose parent is missing is
    ;; START's error to report, not a silent fallback to a headless output.
    (let ((mode (or mode (if (parent-socket-p) :nested :headless))))
      (list* :mode mode (append (when parent (list :parent-path parent)) options)))))

;;; ---------------------------------------------------------------------------
;;; The entry point
;;; ---------------------------------------------------------------------------

(defun parent-socket-p ()
  "Return true when WAYLAND_DISPLAY names a socket that exists.

The socket file is the parent compositor's own announcement that it is there, and its
presence decides whether a session with no mode named nests.  Existence is all that is
probed, so a socket left behind by a dead compositor answers true and the connection
fails later.  The path comes from PARENT-SOCKET-PATH, which START uses as well, so the
two cannot disagree about where the parent's socket lives."
  (let ((path (parent-socket-path (uiop:getenv "WAYLAND_DISPLAY"))))
    (and path (probe-file path) t)))

(defun format-renderer-line (renderer dmabuf-version)
  "Describe what draws, which dma-buf version it offers, and whether the card is timed.

Returns one line of text carrying three facts a run cannot be diagnosed without.
RENDERER is the renderer to describe; NIL means the reference (CPU) renderer, which is
what a session that names none draws with.  DMABUF-VERSION is the version of the
zwp_linux_dmabuf_v1 global the session advertises -- 3 without a device to name, 5 when
the session can name its own -- or NIL when it advertises none because this renderer
cannot import a dma-buf.  The third fact is whether the frame log will ever have a
`gpu=' column: a driver with no timer query is not a slow card, and a run without that
number must not read as a run with a free frame.

The dma-buf fact is printed before a client tries anything, because a Vulkan client on a
Wayland surface has no way to present without a dma-buf, and the failure it prints says
nothing about the renderer that withheld it."
  (format nil "tinywl: drawing with ~A; zwp_linux_dmabuf_v1 ~A; ~A"
          (cf.render:renderer-name (or renderer (cf.render:reference-renderer)))
          (if dmabuf-version
              (format nil "at version ~D" dmabuf-version)
              (concatenate
               'string
               "is not offered (this renderer cannot import a dma-buf), so a GPU client "
               "has no way to present -- --gl offers it"))
          (if (and renderer (cf.render:gpu-timing-available-p renderer))
              "the card's frame time is measured (GL_EXT_disjoint_timer_query)"
              "the card's frame time is not measured by this renderer")))

(defun main (&optional (arguments (uiop:command-line-arguments)))
  "Run tinywl and return the exit code.

ARGUMENTS is the command line as a list of strings, defaulting to
UIOP:COMMAND-LINE-ARGUMENTS.  --help writes the usage text to *STANDARD-OUTPUT* and
yields 0.  Any other command line is passed to START, whose session is announced in
two lines -- the mode, its socket and its size, then FORMAT-RENDERER-LINE -- and then
run; an UNWIND-PROTECT calls STOP whatever RUN does.

Returns 0 for a session that stopped normally and 2 when an error is signalled, which
is reported to *ERROR-OUTPUT* together with the usage text.  A socket name already in
use is reported with the option that changes it.

Called as `(tinywl:main)' from a saved image, or from a REPL for a session in
progress: the same call either way, because a running Lisp image is this compositor's
control surface."
  (handler-case
      (let ((options (parse-arguments arguments)))
        (cond
          ((eq options :help)
           (write-string +usage+)
           (finish-output)
           0)
          (t
           (let ((session (apply #'start options)))
             (format t "tinywl: ~A session on ~A, ~Dx~D~%"
                     (string-downcase (symbol-name (session-mode session)))
                     (srv:display-socket-path
                      (cf:compositor-display (session-compositor session)))
                     (cf:compositor-width (session-compositor session))
                     (cf:compositor-height (session-compositor session)))
             ;; Printed before any client tries: a Vulkan client on a Wayland surface
             ;; has no way to present without a dma-buf, and the failure it prints says
             ;; nothing about the renderer that withheld it.
             (let* ((compositor (session-compositor session))
                    (renderer (headless:compositor-renderer compositor)))
               (format t "~A~%" (format-renderer-line
                                 renderer (session-dmabuf-version compositor))))
             (finish-output)
             (unwind-protect
                  (progn (run session) 0)
               (stop session)
               (format t "tinywl: stopped~%")
               (finish-output))))))
    (error (condition)
      (format *error-output* "tinywl: ~A~%" condition)
      ;; The first failure a person meets on a VT: the session compositor very likely
      ;; owns wayland-0, so its lock is live and the name is taken.
      (when (typep condition 'srv:socket-in-use)
        (format *error-output*
                "tinywl: that socket name belongs to another compositor; name ours ~
with --display, for example --display tinywl-1, and point clients at it with ~
WAYLAND_DISPLAY=tinywl-1~%"))
      (write-string +usage+ *error-output*)
      2)))
