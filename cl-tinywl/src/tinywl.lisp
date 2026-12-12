;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; tinywl, ported: the smallest compositor, written against the framework.
;;;;
;;;; tinywl.c is nine hundred lines of C whose purpose is to prove that a compositor
;;;; framework works: it places a window, focuses it, moves it, resizes it, quits.
;;;; Everything that is *machinery* there -- xdg-shell state, the seat, the keymap,
;;;; the scene, the renderer, the event loop -- is the framework's here, and what is
;;;; left is this file: policy.
;;;;
;;;;   tinywl.c                          cl-tinywl
;;;;   --------------------------------  ------------------------------------
;;;;   struct tinywl_server              TINYWL-COMPOSITOR (a CF subclass)
;;;;   wlr_backend_autocreate            START (:headless / :nested / :drm)
;;;;   server_new_xdg_surface            CF:ON-NEW-TOPLEVEL (method below)
;;;;   xdg_toplevel_map                  CF's commit hook: focus once per map
;;;;   focus_toplevel                    FOCUS-TOPLEVEL
;;;;   desktop_toplevel_at               DESKTOP-TOPLEVEL-AT
;;;;   begin_interactive                 BEGIN-INTERACTIVE / EDGES-AT
;;;;   server_cursor_button              CF:ON-POINTER-BUTTON (method below)
;;;;   handle_keybinding                 INSTALL-KEYBINDINGS
;;;;   main                              MAIN (src/main.lisp)
;;;;
;;;; Two deliberate differences from tinywl.c, both stated where they are made.
;;;; tinywl.c has no compositor-side drag: a move or a resize must come from the
;;;; client's own titlebar.  This port adds one, so Alt+left moves a window whose
;;;; client offers no titlebar and Alt+right resizes it from the edge under the
;;;; pointer.  And tinywl.c places every view at (0,0) and raises the focused one,
;;;; where the framework's default is a cascade; overriding that default is the
;;;; point of a port.

(in-package #:tinywl)

;;; ---------------------------------------------------------------------------
;;; The compositor
;;; ---------------------------------------------------------------------------

(defclass tinywl-compositor (cf:headless-compositor)
  ((vt-seat :initform nil :accessor tinywl-vt-seat))
  (:documentation
   "A headless compositor with tinywl's policy on it.

A subclass rather than a table of hook functions, because that is how CF asks:
`on-new-toplevel' and `on-pointer-button' dispatch on the compositor, so the class
*is* the policy.  The class has one slot of its own, VT-SEAT (TINYWL-VT-SEAT): the
seat a session on a VT opened.  Every other piece of state tinywl.c keeps -- the
view list, the grabbed toplevel, the grab x/y -- is the framework's scene, grab and
seat already, and a second copy here would be a second thing that can disagree."))

(defun make-tinywl (&key (width 1280) (height 800) (scale 1) (background #xFF000000)
                         (display-name "wayland-0")
                         (runtime-dir (uiop:getenv "XDG_RUNTIME_DIR"))
                         (renderer nil)
                         (reactor nil)
                         (scanout-formats nil)
                         (scanout-device nil)
                         (main-device nil))
  "A tinywl compositor: CF's headless compositor, with tinywl's class and keys.

The display is `(cf:compositor-display ...)`, and clients connect to its socket as
they would to any compositor.

WIDTH and HEIGHT are the layout size in pixels (1280x800 by default), SCALE the
device pixels per layout coordinate (1 by default), and BACKGROUND the clear colour
as #xAARRGGBB (#xFF000000 by default).  RENDERER is a CF renderer, and NIL leaves
the choice to the framework; REACTOR is an existing wayland reactor, or NIL for a
fresh one.

DISPLAY-NAME is the socket name inside RUNTIME-DIR, which defaults to XDG_RUNTIME_DIR
from the environment.  The name defaults to \"wayland-0\" rather than to the
framework's WAYLAND_DISPLAY on purpose: a nested session needs WAYLAND_DISPLAY to
name its *parent*, and a headless session started with one must not take that socket
name.

SCANOUT-FORMATS, SCANOUT-DEVICE and MAIN-DEVICE are the dma-buf feedback the
renderer cannot discover for itself: the formats the session's primary plane can
scan, and the device numbers of the card and of its render node.  All three default
to NIL, which offers no such feedback.

Returns the new TINYWL-COMPOSITOR, with tinywl's keybindings already installed."
  (let ((tinywl (cf:make-headless-compositor :width width :height height
                                             :scale scale
                                             :background background
                                             :display-name display-name
                                             :runtime-dir runtime-dir
                                             :reactor reactor
                                             :renderer renderer
                                             :scanout-formats scanout-formats
                                             :scanout-device scanout-device
                                             :main-device main-device
                                             :compositor-class 'tinywl-compositor)))
    (install-keybindings tinywl)
    tinywl))

;;; ---------------------------------------------------------------------------
;;; What this session can be shown
;;; ---------------------------------------------------------------------------

(defun session-dmabuf-version (compositor)
  "The version at which COMPOSITOR offers zwp_linux_dmabuf_v1, or NIL if it does not.

The dma-buf global is a promise: `ADD-DMABUF-GLOBAL' offers nothing unless the
renderer can import, and offers feedback at version 5 only when the session can name
its devices.  The line MAIN prints from this is the difference between `the client
cannot present' and `the client crashed': a Vulkan client has no wl_shm path, so a
session on the pixman renderer is a session no GPU client can draw in at all, and the
only symptom is `Vulkan not supported on given Wayland surface' followed by an
assertion about having zero surface formats.

COMPOSITOR is the compositor whose globals are searched.  Returns the global's
version as an integer, or NIL when the global is not offered."
  (let* ((display (cf:compositor-display compositor))
         (global (find "zwp_linux_dmabuf_v1" (srv:display-globals display)
                       :key #'srv:global-interface :test #'string=)))
    (and global (srv:global-version global))))

;;; ---------------------------------------------------------------------------
;;; The keys the kernel cannot see
;;; ---------------------------------------------------------------------------
;;
;; libinput grabs the keyboard (EVIOCGRAB), so `Ctrl+Alt+F1' never reaches the
;; kernel's console handler while this compositor holds the devices, and the kernel,
;; seeing nothing, does not switch.  X and sway do the same job themselves: a
;; compositor that takes the keyboard has to give the console back with a key of its
;; own.  Without these bindings Ctrl+Alt+F1 does nothing until tinywl exits.

(defun install-vt-bindings (tinywl seat)
  "Bind Ctrl+Alt+F1..F12 to a VT switch on SEAT, for a session that owns a VT.

The switch is a request, not a promise: logind decides, and if it refuses, the screen
stays here.  A refusal is a log line rather than a signal, because a compositor that
crashed on an unanswerable switch request would lose the screen for good.

SEAT is the seat of the session that owns the VT.  Returns TINYWL."
  ;; LET around each iteration: LOOP's FOR makes one binding, so twelve closures over
  ;; it would all ask for the last VT -- the classic capture bug, and one that would
  ;; look like `Ctrl+Alt+F1 switches to VT 12'.
  (loop for vt from 1 to 12
        do (let ((vt vt))
             (cf:add-keybinding
              tinywl (format nil "F~D" vt)
              (lambda ()
                (handler-case (seat:switch-session-to seat vt)
                  (error (condition)
                    (srv:log-message :warn "tinywl: VT ~D was not granted: ~A"
                                     vt condition))))
              :modifiers (logior input:+modifier-control+ input:+modifier-mod1+)
              :description (format nil "switch to VT ~D" vt))))
  tinywl)

;;; ---------------------------------------------------------------------------
;;; Placement
;;; ---------------------------------------------------------------------------

(defmethod cf:on-new-toplevel ((tinywl tinywl-compositor) surface)
  "Put a new window at the output's origin, on top, as tinywl.c does.

The framework's default cascades; tinywl places nothing at all, and a port that
quietly improved on the original would make the comparison meaningless.  So the
second window lands exactly on the first, and raising is the only thing that tells
them apart -- which is also what makes FOCUS-TOPLEVEL worth having."
  (let ((node (call-next-method)))
    (scene:set-node-position node 0 0)
    node))

;;; ---------------------------------------------------------------------------
;;; Focus and hit testing
;;; ---------------------------------------------------------------------------

(defun desktop-toplevel-at (tinywl x y)
  "The window at (X, Y) in output space, and the point in its own coordinates.

This is tinywl's `desktop_toplevel_at': the frontmost window under a point, which is
why it takes X and Y rather than reading the pointer.  A point over the bare output,
or over a surface with no shell role, finds nothing.

TINYWL is the compositor to hit-test.  Returns the surface under the point and, as
two further values, LOCAL-X and LOCAL-Y, the point in that surface's own coordinates;
returns NIL when there is no window there."
  (multiple-value-bind (node local-x local-y)
      (scene:scene-hit-test (cf:compositor-scene tinywl) x y)
    (when (and node (typep node 'scene:buffer-node))
      (values (scene:buffer-node-surface node) local-x local-y))))

(defun focus-toplevel (tinywl surface)
  "Raise SURFACE's window and give it the keyboard (tinywl's `focus_toplevel').

Two statements, and tinywl.c makes both: the window that was chosen is the window
that was meant, so it comes to the front; and it is the window that hears the
keyboard.  The framework's own focus call sends the keyboard enter and the
toplevel's `activated' configure together, so there is nothing to keep in sync here.

SURFACE is the window to focus, or NIL, which does nothing.  Returns SURFACE."
  (let ((node (and surface (cf:surface-scene-node surface))))
    (when node
      ;; A window's popups come up with it: a menu left behind over another window
      ;; is a menu for the wrong window.
      (cf:raise-window-with-popups tinywl node)
      (cf:focus-surface tinywl surface)
      ;; The stack changed, so the frame changed, and no client committed anything
      ;; to say so.
      (cf:request-frame tinywl))
    surface))

;;; ---------------------------------------------------------------------------
;;; Interaction: who owns the pointer while a button is down
;;; ---------------------------------------------------------------------------

(defun parent-socket-path (name)
  "Resolve NAME -- a path or a bare WAYLAND_DISPLAY name -- to a socket path.

A compositor's own display is named (\"wayland-0\") and lives in XDG_RUNTIME_DIR,
so a nested session that took WAYLAND_DISPLAY literally would try to connect to a
file in the current directory.  The rule is WAYLAND.IO:SOCKET-PATH's, because the
server creates the socket this has to find; duplicating it here is how the two
drift.

Returns the socket path, or NIL when NAME is NIL."
  (when name
    (wayland.io:socket-path :display-name name)))

(defparameter +resize-margin+ 12
  "How close to a window's side a press must be for that side to resize it.

tinywl.c has no margin to choose: every resize begins at the edge the *client* asked
for.  A compositor that decides for itself needs a rule, and twelve pixels is small
enough to reach the middle by aim and large enough to hit a corner with a mouse.")

(defun pointer-reach (node)
  "The window's interactive rectangle in output space, as four values.

The sides a person can aim at are the sides that take input.  A client with
client-side decorations sets an input region that excludes its shadow --
weston-terminal's is (32 32 742 499) inside an 806x563 surface -- so its *visible*
left border is 32 pixels in from the surface's bounding box.  Measuring the grab
margin from the bounding box would put that border outside the margin, and a press on
the visible border would then read as the body of the window and resize from the
bottom-right: the right and bottom edges would move while the one under the pointer
stayed put.  A surface with no input region is its own reach, which covers every
client that does not decorate itself.

NODE is the scene node whose rectangle is wanted; a node that is not a buffer node,
and a buffer node with no surface, are measured by their scene rectangle.  WIDTH and
HEIGHT are never below 1.

Returns LEFT, TOP, WIDTH and HEIGHT: the reachable rectangle in output space."
  (let* ((surface (and (typep node 'scene:buffer-node) (scene:buffer-node-surface node)))
         (region (and surface (srv:surface-input-region surface))))
    (if (and (consp region) (plusp (length region)))
        (let ((x0 (loop for (x y w h) in region minimize x))
              (y0 (loop for (x y w h) in region minimize y))
              (x1 (loop for (x y w h) in region maximize (+ x w)))
              (y1 (loop for (x y w h) in region maximize (+ y h))))
          (declare (ignorable x0))   ; silence an unused-binding warning in some builds
          (values (+ (scene:node-x node) x0)
                  (+ (scene:node-y node) y0)
                  (max 1 (- x1 x0))
                  (max 1 (- y1 y0))))
        (values (scene:node-x node) (scene:node-y node)
                (scene:node-width node) (scene:node-height node)))))

(defun edges-at (node x y)
  "The resize edges a press at (X, Y) on NODE asks for, as an xdg_toplevel edge mask.

The sides within `+resize-margin+' of the point win; a point in the body of the window
means its bottom-right corner, because that is the corner a person drags when the
window has no border to grab.  The rectangle those sides are measured in is the one
the pointer can reach (POINTER-REACH) rather than the surface's bounding box, so a
client's own border is a border and not a body.

X and Y are in output space.  Returns the mask, which is never zero."
  (multiple-value-bind (left top width height) (pointer-reach node)
    (let* ((local-x (- x left))
           (local-y (- y top))
           (edges 0))
      (when (< local-x +resize-margin+)
      (setf edges (logior edges grab:+edge-left+)))
      (when (< local-y +resize-margin+)
        (setf edges (logior edges grab:+edge-top+)))
      (when (> local-x (- width +resize-margin+))
        (setf edges (logior edges grab:+edge-right+)))
      (when (> local-y (- height +resize-margin+))
        (setf edges (logior edges grab:+edge-bottom+)))
      (if (zerop edges)
          (logior grab:+edge-right+ grab:+edge-bottom+)
          edges))))

(defun begin-interactive (tinywl surface mode)
  "Start tinywl's interactive MODE (:move or :resize) on SURFACE.

tinywl.c keeps a `cursor_mode' enum and three grabbed values (the toplevel, the grab
x/y and its geometry); here the interaction is a cf.grab object that the framework
ends and that knows how to move a node or ask for a size.  The button in the grab is
the one physically down, so the drag ends on the button that started it and not on
some other click during it.

MODE is :move or :resize; :resize picks its edges with EDGES-AT from the current
pointer position.  Returns T when a grab was started, and NIL when SURFACE has no
scene node to grab."
  (let* ((node (cf:surface-scene-node surface))
         (x (cf:compositor-cursor-x tinywl))
         (y (cf:compositor-cursor-y tinywl))
         (button (if (eq mode :move) #x110 #x111)))
    (when node
      (ecase mode
        (:move
         (cf:start-grab tinywl (grab:begin-move-grab node x y :button button
                                                     :output-width (cf:compositor-width tinywl)
                                                     :output-height (cf:compositor-height tinywl))))
        (:resize
         (cf:start-grab tinywl (grab:begin-resize-grab node x y
                                                       (edges-at node x y)
                                                       :button button
                                                       ;; A resize stops at the output's
                                                       ;; edge, as a move does.
                                                       :output-width (cf:compositor-width tinywl)
                                                       :output-height (cf:compositor-height tinywl)))))
      t)))

(defun alt-held-p (tinywl)
  "Whether Alt is down, according to the modifier state the key path maintains."
  (logtest input:+modifier-mod1+
           (input:modifiers-depressed (cf:compositor-modifiers tinywl))))

(defmethod cf:on-pointer-button ((tinywl tinywl-compositor) button state)
  "Alt+left moves, Alt+right resizes, any other press focuses and is a click.

A press that starts a drag is **not** forwarded to the client: the grab owns the
pointer from then on, and a client that never saw a press must not see its release
-- the same rule the framework applies to a key a binding consumed.  That is also
what keeps a drag from becoming a click on a titlebar-less window.

The second clause is tinywl's own `server_cursor_button': the press focuses the
window under the pointer (the framework does that, before it sends the button) and
*raises* it, which the framework does not, because a framework cannot know whether
its compositor wants click-to-raise."
  (cond
    ((and (eq state :pressed)
          (member button '(:left :right))
          (alt-held-p tinywl))
     (multiple-value-bind (surface x y)
         (desktop-toplevel-at tinywl (cf:compositor-cursor-x tinywl)
                                     (cf:compositor-cursor-y tinywl))
       (declare (ignore x y))
       (if surface
           (progn
             (focus-toplevel tinywl surface)
             (begin-interactive tinywl surface (if (eq button :left) :move :resize)))
           ;; Alt over the bare output is not a drag: there is nothing to move, and
           ;; swallowing the press would make the output a dead zone.
           nil)))
    (t
     (prog1 (call-next-method)
       (when (eq state :pressed)
         (multiple-value-bind (surface x y)
             (desktop-toplevel-at tinywl (cf:compositor-cursor-x tinywl)
                                         (cf:compositor-cursor-y tinywl))
           (declare (ignore x y))
           (let ((node (and surface (cf:surface-scene-node surface))))
             (when node
               (cf:raise-window-with-popups tinywl node)
               (cf:request-frame tinywl)))))))))

;;; ---------------------------------------------------------------------------
;;; Starting a client
;;; ---------------------------------------------------------------------------
;;
;; A compositor that cannot start anything is a compositor to look at.  tinywl.c has
;; no launcher -- clients are started against it from elsewhere -- but a nested
;; session is exactly the case where that is awkward: the environment's
;; WAYLAND_DISPLAY names the *parent*, so a client started from the shell lands
;; outside the window that was meant.

(defparameter *terminal-command* '("weston-terminal")
  "The command Alt+Shift+Return starts, as a list of the program and its arguments.

weston-terminal by default, because it is the terminal that works on a renderer this
small: toytoolkit over wl_shm, no EGL, no X.  kitty needs an EGL surface and xterm
needs XWayland, so neither can appear here yet; foot, alacritty and the like work if
they are installed and use shm.  This is a normal special variable, so the running
image -- this compositor's control surface -- can change it from the REPL.")

(defvar *clients* '()
  "The processes LAUNCH started, newest first, so STOP-CLIENTS can stop them.

STOP-CLIENTS empties the list again.")

(defun command-line-string (command)
  "COMMAND as one line: the program and the arguments it was given.

COMMAND is a list of strings, the shape *TERMINAL-COMMAND* has.  A launch log that
names only the program answers `which client' and not `with what', and a client's
behaviour -- fullscreen or windowed, opaque or alpha -- is exactly what its arguments
decide.

Returns the joined string."
  (format nil "~{~A~^ ~}" command))

(defun launch (tinywl &key (command *terminal-command*))
  "Start COMMAND as a client of TINYWL's own display.

The child inherits this environment with two things changed.  WAYLAND_DISPLAY is the
session's own socket, because in a nested session the environment names the parent and
a client started against the parent would appear outside the window it was asked for.
XDG_RUNTIME_DIR is that socket's own directory, because a socket name is a name inside
a directory and this compositor can be asked for a private one (--runtime-dir, as the
tests and probes do); a child given the session's runtime directory looks for the
socket where it is not and answers `cannot open display', which reads like a broken
client and is a broken launcher.  The exec goes through /bin/sh so HOME, PATH, TERM and
the locale survive -- passing :environment to RUN-PROGRAM would replace all of it, and a
terminal with no HOME is a terminal that cannot read its own config.

TINYWL is the compositor the client connects to.  COMMAND defaults to
*TERMINAL-COMMAND*.

Returns the started process, which is also pushed onto *CLIENTS*, or NIL when the
program could not be started; a failed start is logged as a warning rather than
signalled."
  (let* ((display (cf:compositor-display tinywl))
         (socket (srv:display-socket-path display))
         (path (pathname socket))
         (name (pathname-name path))
         (runtime-dir (namestring (uiop:pathname-directory-pathname path)))
         (process
           (handler-case
               (sb-ext:run-program
                "/bin/sh"
                (append (list "-c"
                              (concatenate
                               'string
                               "WAYLAND_DISPLAY=$1; export WAYLAND_DISPLAY;"
                               " XDG_RUNTIME_DIR=$2; export XDG_RUNTIME_DIR;"
                               " shift 2; exec \"$@\"")
                              "tinywl-launch" name runtime-dir)
                        command)
                ;; The child's diagnostics come back to whoever is watching this
                ;; compositor: a launcher that swallows "cannot connect" is a
                ;; launcher whose failures look like nothing happening.
                :wait nil :search t :error *error-output*)
             (error (condition)
               (srv:log-message :warn "could not start ~S: ~A"
                                (command-line-string command) condition)
               nil))))
    (when process
      (srv:log-message :info "started ~S (pid ~D) on ~A"
                       (command-line-string command) (sb-ext:process-pid process) name)
      (push process *clients*))
    process))

(defun stop-clients ()
  "Stop the clients LAUNCH started; they have already been told goodbye.

Called from STOP after the display is closed, so a client that honours EOF has
already gone; one that does not is asked with SIGTERM rather than left behind.
*CLIENTS* is emptied.  Returns NIL."
  (dolist (process *clients*)
    (when (sb-ext:process-alive-p process)
      (ignore-errors (sb-ext:process-kill process 15)))
    (ignore-errors (sb-ext:process-close process)))
  (setf *clients* '()))

;;; ---------------------------------------------------------------------------
;;; Keybindings
;;; ---------------------------------------------------------------------------

(defun close-toplevels (tinywl)
  "Ask every mapped window to close (xdg_toplevel.close); how many were asked.

tinywl.c simply terminates, and every client finds its socket closed.  Asking first
is one extra request and the difference between a session that ends and a session
that is cut off: a client that handles `close' flushes what it was doing and exits by
itself.

TINYWL is the compositor whose clients are walked.  Returns the number of mapped
toplevels the close request went to."
  (let ((count 0))
    (dolist (client (srv:display-clients (cf:compositor-display tinywl)))
      (dolist (resource (srv:client-resources client))
        (when (and (typep resource 'srv:xdg-toplevel)
                   (srv:xdg-toplevel-mapped-p resource))
          (srv:close-toplevel resource)
          (incf count))))
    count))

;;; ---------------------------------------------------------------------------
;;; A screenshot, because a pixel difference needs both sides to have one
;;; ---------------------------------------------------------------------------
;;
;; There is no screencopy protocol and no IPC here, but the frame the CRTC is showing
;; is in this process: a VT session's render target *is* the scanout buffer.  So Print
;; writes it out, and the file is what a person compares against another compositor's
;; screenshot instead of describing a colour in prose.

(defvar *screenshot-directory* nil
  "Where screenshots go; NIL means the XDG cache directory under coppice/.

A special rather than an argument, because the binding that calls WRITE-SCREENSHOT
has no arguments to give it, and a test that writes into somebody's cache leaves
rubbish behind for a person to find later.")

(defun screenshot-directory ()
  "Where screenshots go, made if it is missing: *SCREENSHOT-DIRECTORY*, or the cache."
  (let ((directory (or *screenshot-directory*
                       (merge-pathnames "coppice/" (uiop:xdg-cache-home)))))
    (ensure-directories-exist directory)
    directory))

(defun write-screenshot (tinywl)
  "Write the frame on the screen to a PNG under the cache directory and return its path.

The name carries the frame number as well as the time, because two presses in the
same second would otherwise overwrite one another -- and the second one is usually
the one that shows the problem.  The path is printed as well.

TINYWL is the compositor whose whole output is written.  Returns the pathname of the
PNG, or NIL when nothing has been drawn yet (which is reported and is not an error)."
  (let ((target (headless:compositor-target tinywl)))
    (unless target
      (format t "~&screenshot: nothing has been drawn yet~%")
      (return-from write-screenshot nil))
    (let ((path (merge-pathnames
                 (format nil "screenshot-~D-~D.png"
                         (get-universal-time) (cf:compositor-frame-count tinywl))
                 (screenshot-directory))))
      (cf:write-frame-png tinywl path)
      (format t "~&screenshot: ~A (~Dx~D)~%"
              (namestring path) (cf:compositor-device-width tinywl)
              (cf:compositor-device-height tinywl))
      path)))

(defun install-keybindings (tinywl)
  "Install tinywl's bindings on TINYWL and return it.

Alt+Esc quits, Alt+Tab opens the switcher, Alt+Shift+Tab opens it one row back,
Alt+F1 cycles the windows, Alt+Shift+Return starts a terminal, and Print writes a
screenshot.  The framework installs Alt+Esc, Alt+Tab and Alt+F1 on a headless
compositor as its defaults, and this replaces that table rather than adding to it --
deliberately.  A compositor's keymap is a statement about that compositor, and one
that inherits a binding it did not choose is one whose behaviour cannot be read off
its own source.

Alt+Tab is an addition to tinywl.c, not a port of it: tinywl.c has no focus stack at
all (it raises the window it is told to focus and forgets the rest), and the stack is
the framework's.  The binding opens the *visible* switcher rather than calling
FOCUS-STACK-CYCLE directly: one tap and release still lands on the same window,
because the overlay's first row is what the cycle would have chosen, and what changes
is that a person can see it.  Alt+F1 stays tinywl's own rule -- the bottom window *in
draw order* comes to the top -- because a port that quietly replaced it would make
the parity comparison meaningless."
  (setf (cf:compositor-keybindings tinywl) (kb:make-keybinding-table))
  (cf:add-keybinding tinywl "Escape"
                     (lambda ()
                       (close-toplevels tinywl)
                       (cf:stop-compositor tinywl))
                     :modifiers input:+modifier-mod1+
                     :description "quit")
  (cf:add-keybinding tinywl "Tab"
                     (lambda () (cf:start-switcher tinywl))
                     :modifiers input:+modifier-mod1+
                     :description "switcher")
  (cf:add-keybinding tinywl "Tab"
                     (lambda () (cf:start-switcher tinywl :step -1))
                     :modifiers (logior input:+modifier-mod1+ input:+modifier-shift+)
                     :description "switcher backwards")
  (cf:add-keybinding tinywl "F1"
                     (lambda () (cf:cycle-views tinywl))
                     :modifiers input:+modifier-mod1+
                     :description "cycle windows")
  ;; Mod1+Shift+Return rather than Mod1+Return: the latter is every compositor's
  ;; "open a terminal", so a parent session would take the key before this one saw it.
  (cf:add-keybinding tinywl "Return"
                     (lambda () (launch tinywl))
                     :modifiers (logior input:+modifier-mod1+ input:+modifier-shift+)
                     :description "terminal")
  ;; A screenshot with no protocol and no IPC: this compositor *is* the process that
  ;; holds the pixels, so asking it is a keybinding rather than a socket.
  (cf:add-keybinding tinywl "Print"
                     (lambda () (write-screenshot tinywl))
                     :description "screenshot")
  tinywl)

;;; ---------------------------------------------------------------------------
;;; A session
;;; ---------------------------------------------------------------------------
;;
;; "Backend" in the framework means "where the pixels go and where the input comes
;; from", and tinywl has three choices: a target in memory with injected input
;; (:headless), an output inside another compositor (:nested), and a VT with a seat
;; of its own (:drm).  All three are sessions here, so a caller -- main, or a test
;; harness -- drives one the same way whatever is behind it.

(defclass session ()
  ((mode :initarg :mode :reader session-mode)
   (compositor :initarg :compositor :reader session-compositor)
   (nested :initarg :nested :initform nil :reader session-nested)
   ;; The two things a VT session owns and the other two do not: the seat, and the
   ;; card the seat hands out.  A compositor that keeps these alive is a compositor
   ;; that gives the screen back on the way out.
   (vt-output :initarg :vt-output :initform nil :reader session-vt-output)
   (seat :initarg :seat :initform nil :reader session-seat)
   (input :initarg :input :initform nil :reader session-input)
   ;; When this session next asks the card about its cables, in INTERNAL-TIME units.
   ;; Zero means "at the first opportunity".
   (next-hotplug-poll :initform 0 :accessor session-next-hotplug-poll)
   ;; A soak needs numbers rather than impressions: every STATS-INTERVAL seconds one
   ;; line with RSS, descriptors, frames, flips and the cable and resume counters.
   ;; Zero is the default, because a normal run's log should be quiet
   ;; (TINYWL_STATS_INTERVAL).
   (stats-interval :initarg :stats-interval :initform 0 :reader session-stats-interval)
   (next-stats :initform 0 :accessor session-next-stats)
   ;; The stream a VT session writes one line per frame to, or NIL (TINYWL_FRAME_LOG).
   ;; It belongs to the session so that stopping closes it.
   (frame-log :initarg :frame-log :initform nil :reader session-frame-log)
   ;; A frame, written as a PNG once (TINYWL_SCREENSHOT): the only way to see what a
   ;; run on a VT actually put on the glass, because a bench with no X and no other
   ;; compositor has nothing to take a screenshot with.
   (screenshot :initarg :screenshot :initform nil :reader session-screenshot)
   (screenshot-frame :initarg :screenshot-frame :initform 60
                     :reader session-screenshot-frame)
   (screenshot-taken-p :initform nil :accessor session-screenshot-taken-p)
   (started-at :initarg :started-at :initform 0 :reader session-started-at)
   ;; The longest cycle so far, in milliseconds.  A cycle is the loop's unit of
   ;; latency: every subsystem shares it, so a number near a hundred is the answer to
   ;; "why does the pointer feel behind the hand".
   (cycle-max-ms :initform 0.0 :accessor session-cycle-max-ms)
   ;; The same number per part of the cycle: the seat (libseat), the cable poll, and
   ;; the session's own display cycle (dispatch, frame, flush).  One maximum says the
   ;; loop is slow; these say *which* part, which is the difference between a card
   ;; that waits, a client that will not drain, and a compositor that draws too much.
   (seat-max-ms :initform 0.0 :accessor session-seat-max-ms)
   (hotplug-max-ms :initform 0.0 :accessor session-hotplug-max-ms)
   (display-max-ms :initform 0.0 :accessor session-display-max-ms))
  (:documentation
   "A running tinywl: its compositor, and the backend behind it.

MODE is :headless, :nested or :drm, and says what COMPOSITOR renders through.
NESTED is the CF.BACKEND.NESTED handle, NIL outside a nested session.  VT-OUTPUT
and SEAT belong to a :drm session alone: the card's output, and the seat that handed
it out; INPUT is the driver reading that seat's devices.  Keeping them alive until
STOP is what gives the screen back on the way out.

NEXT-HOTPLUG-POLL is when the card is next asked about its cables, in internal time
units, zero meaning the first opportunity.  STATS-INTERVAL is how often the
statistics line is written, in seconds, zero being a quiet log.  FRAME-LOG is the
stream a VT session writes one line per frame to, or NIL; it belongs to the session
so that stopping closes it.  SCREENSHOT, SCREENSHOT-FRAME and SCREENSHOT-TAKEN-P
record the one PNG a run may write and the frame it waits for.  STARTED-AT is when
the session started, in internal time units.

CYCLE-MAX-MS, SEAT-MAX-MS, HOTPLUG-MAX-MS and DISPLAY-MAX-MS are the longest
durations observed so far, in milliseconds, of a whole cycle and of its three
parts."))

(defmethod print-object ((session session) stream)
  (print-unreadable-object (session stream :type t)
    (format stream "~A on ~A"
            (string-downcase (symbol-name (session-mode session)))
            (srv:display-socket-path
             (cf:compositor-display (session-compositor session))))))

(defun start (&key (mode :headless)
                   width height (scale 1)
                   (background #xFF000000)
                   display-name
                   runtime-dir
                   parent-path
                   launch
                   pump
                   (card nil) connector crtc-id
                   (renderer nil)
                   (gl nil)
                   (seat-name "seat0")
                   (stats-interval (stats-interval-from-environment)))
  "Start tinywl and return its SESSION.

MODE picks the backend.  :headless renders into memory and takes input only from
CF:INJECT-*; :nested renders into a window of the compositor at PARENT-PATH and
takes input from that compositor's seat; :drm takes a VT through a seat and renders
straight into the scanout buffer (START-VT).

WIDTH and HEIGHT are the layout size in pixels; NIL means the backend's default,
1280x800 for the two windowed modes and the card's mode divided by SCALE on a VT.
SCALE is device pixels per layout coordinate: 2 makes the session render at the
density of a HiDPI output (crisp text, twice the buffer), 1 draws one device pixel
per layout pixel.  A nested session tells the parent the same scale, so the parent
still gives it the layout size it asked for.  BACKGROUND is the clear colour as
#xAARRGGBB (#xFF000000 by default).

DISPLAY-NAME is the session's own socket name and RUNTIME-DIR the directory it goes
in (XDG_RUNTIME_DIR by default).  The name defaults to \"wayland-0\" for a headless
session -- it is the only compositor on that runtime directory -- and to
\"tinywl-1\" when nested or on a VT, where another compositor very likely owns
wayland-0.

PARENT-PATH is the nested parent's socket, resolved through PARENT-SOCKET-PATH and
defaulting to WAYLAND_DISPLAY; a nested session with no parent at all is an error
worth reporting before a window appears.  PUMP is the nested case's escape hatch for
a parent in the same image (see CF.BACKEND.NESTED).

LAUNCH, when given, is a command list started as the session's first client (see
LAUNCH).  CARD is the DRM device path; NIL asks the cards which of them has something
plugged into it (VT:CHOOSE-CARD), because that is not card0 on every machine (D231).
CONNECTOR and CRTC-ID choose the output on it, NIL picking the first connected one.
SEAT-NAME is the seat to take on a VT (\"seat0\" by default).  RENDERER is a CF
renderer, and GL true asks for the GLES2 renderer.

STATS-INTERVAL is how often the statistics line is written, in seconds; it defaults
to TINYWL_STATS_INTERVAL, or zero for a quiet log.

Returns the SESSION.  A :drm session that cannot take its seat or its screen signals
an error after giving back everything it had already taken."
  (ecase mode
    (:headless
     (let ((tinywl (make-tinywl
                    :width (or width 1280) :height (or height 800) :scale scale
                    :background background
                    :renderer (or renderer
                                  (when gl (cf.render.gles2:make-gles2-renderer)))
                    :display-name (or display-name "wayland-0")
                    :runtime-dir (or runtime-dir (uiop:getenv "XDG_RUNTIME_DIR")))))
       (when launch (launch tinywl :command launch))
       (make-instance 'session :mode :headless :compositor tinywl
                               :stats-interval stats-interval
                               :screenshot (screenshot-path-from-environment)
                               :screenshot-frame (screenshot-frame-from-environment)
                               :started-at (get-internal-real-time))))
    (:nested
     (let* ((parent (parent-socket-path (or parent-path (uiop:getenv "WAYLAND_DISPLAY"))))
            (backend (progn
                       (unless parent
                         (error "a nested session needs a parent: --parent PATH, or ~
WAYLAND_DISPLAY in the environment"))
                       (nested:start-nested
                        :parent-path parent
                        :width (or width 1280) :height (or height 800)
                        :scale scale
                        :display-name (or display-name "tinywl-1")
                        :runtime-dir (or runtime-dir
                                         (uiop:getenv "XDG_RUNTIME_DIR"))
                        ;; The nested session's policy is this compositor's
                        ;; policy: the class goes through, so a parent pointer
                        ;; press lands in TINYWL-COMPOSITOR's ON-POINTER-BUTTON.
                        :compositor-class 'tinywl-compositor
                        :pump pump))))
       (install-keybindings (nested:nested-compositor backend))
       (when launch
         (launch (nested:nested-compositor backend) :command launch))
       (make-instance 'session
                      :mode :nested
                      :compositor (nested:nested-compositor backend)
                      :nested backend)))
    (:drm
     (start-vt :width width :height height :scale scale :background background
               :renderer renderer :gl gl
               :display-name display-name :runtime-dir runtime-dir
               :launch launch :card card :connector connector :crtc-id crtc-id
               :seat-name seat-name :stats-interval stats-interval))))

(defun start-vt (&key width height (scale 1) (background #xFF000000)
                     display-name runtime-dir launch
                     (card nil) connector crtc-id (seat-name "seat0")
                     renderer gl
                     (stats-interval (stats-interval-from-environment)))
  "Start tinywl on a VT: a seat, the card it hands out, and a compositor on it.

The order is the constraint: the seat comes first (the provider enables it inside
the open call), the card comes from the seat, and only then is there a mode to build
a compositor at.  A compositor's width and height are layout coordinates, so a card
programmed at 1920x1080 with SCALE 2 is a 960x540 compositor drawing on a 1920x1080
screen.

The compositor renders through the output's frame hooks (CF.BACKEND.VT): the
preparer answers a target over the scanout buffer, the presenter flips it and waits
for vblank.  A seat enable after a VT switch asks for a frame, because the screen
came back blank and the compositor has to say what is on it again."
  (let* ((renderer (or renderer
                         (when gl
                           ;; Open the GPU before the screen, so a machine with no
                           ;; usable EGL says so instead of taking the VT and then
                           ;; having nothing to draw with.
                           (cf.render.gles2:make-gles2-renderer))))
         ;; A card is not a screen, and the card with the screen on it is not card0 on
         ;; every machine: ask the cards which of them has something plugged in.
         (card (or card (vt:choose-card)))
         (seat (handler-case (seat:open-session :name seat-name)
                 (seat:session-error (condition)
                   ;; The one failure a person will hit first, and the one whose
                   ;; errno means nothing on its own: libseat answers with the last
                   ;; backend's errno, and ENOSYS here means "somebody else owns this
                   ;; session".
                   (error "a VT session needs a seat this user may take, and this
one was refused (~A): run tinywl --drm from a text console, not from inside a
compositor that already owns the screen"
                          condition))))
         (output nil)
         (input nil)
         (tinywl nil)
         (frame-log (frame-log-stream-from-environment)))
    (handler-case
        (progn
          (unless card
            (error "a VT session needs a card, and /dev/dri has no card* node: is the driver
loaded?"))
          (setf output (vt:open-vt-output seat :path card :connector connector
                                                    :crtc-id crtc-id
                                                    :renderer renderer))
          ;; A seat that opened but is not enabled yet is a seat with no card, and a
          ;; compositor built from a zero-size output is a 1x1 screen.  Say so.
          (unless (vt:vt-output-enabled-p output)
            (error "the seat opened but is not enabled yet (state ~A): a VT session
needs a seat that is usable now, which is what dispatch inside OPEN-SESSION is for"
                   (seat:session-state-string seat)))
          (let* ((device-width (vt:vt-output-width output))
                 (device-height (vt:vt-output-height output))
                 (layout-width (or width (max 1 (floor device-width scale))))
                 (layout-height (or height (max 1 (floor device-height scale)))))
            (setf tinywl
                  (make-tinywl :width layout-width :height layout-height
                               :scale scale :background background
                               ;; What the screen's primary plane will scan, so the
                               ;; dmabuf global tells a client to allocate a buffer
                               ;; that can go straight to the plane rather than one
                               ;; that can only ever be composited.
                               :scanout-formats
                               (vt:vt-output-scannable-formats output)
                               ;; The two dev_t values feedback has to name: the card
                               ;; the plane belongs to, and the render node of the same
                               ;; GPU, which is what this stack samples on.  Both come
                               ;; from the kernel, neither is guessed.
                               :scanout-device (drm:drm-device-number card)
                               :main-device (drm:drm-render-node-number card)
                               ;; "tinywl-1" and not "wayland-0": on a VT the
                               ;; session's own compositor may well still be alive on
                               ;; wayland-0, with a live lock.  A compositor that cannot
                               ;; start because somebody else's socket is in the way is
                               ;; a bad first impression; --display still names any
                               ;; socket wanted.
                               :display-name (or display-name "tinywl-1")
                               :runtime-dir (or runtime-dir
                                                (uiop:getenv "XDG_RUNTIME_DIR"))
                               :renderer (or renderer (cf.render:reference-renderer))))
            ;; Three hooks, one call: the repairer that copies a missed frame out of
            ;; the other scanout buffer is the one that is silent when forgotten.
            (vt:install-vt-frame-hooks tinywl output :frame-log frame-log)
            ;; Which way the screen is programmed, said once: atomic commits and the
            ;; legacy fallback keep different state (the plane list, its formats, the
            ;; cursor plane), and a fallback nobody logged is a whole set of features
            ;; -- the pointer on a plane, direct scanout -- quietly gone with nothing
            ;; in the log to say why.
            (log-screen-path output)
            ;; A VT switch back is a screen that must be redrawn, and the seat's
            ;; hook is the only thing that knows it happened.
            (seat:add-session-enable-hook
             seat (lambda (session)
                    (declare (ignore session))
                    (cf:request-frame tinywl)))
            ;; Real devices, which is the difference between a screen with a picture
            ;; on it and a compositor: libinput opens them through the same seat its
            ;; context was given, and a VT switch suspends and resumes it around the
            ;; seat's own disable and enable.
            (let ((driver (cf:start-input tinywl :session seat)))
              (setf input driver)
              (seat:add-session-disable-hook
               seat (lambda (session)
                      (declare (ignore session))
                      (cf:suspend-input driver)))
              (seat:add-session-enable-hook
               seat (lambda (session)
                      (declare (ignore session))
                      (cf:resume-input driver))))
            (setf (tinywl-vt-seat tinywl) seat)
            (install-vt-bindings tinywl seat)
            (install-stop-signals tinywl)
            (cf:request-frame tinywl))
          (when launch (launch tinywl :command launch))
          (make-instance 'session :mode :drm :compositor tinywl
                                  :vt-output output :seat seat :input input
                                  :frame-log frame-log
                                  :stats-interval stats-interval
                                  :screenshot (screenshot-path-from-environment)
                                  :screenshot-frame (screenshot-frame-from-environment)
                                  :started-at (get-internal-real-time)))
      (error (condition)
        ;; A half-started VT session holds the screen: give it back before the error
        ;; reaches the person who typed the command.
        (when output (ignore-errors (vt:close-vt-output output)))
        (when (and frame-log (not (eq frame-log *error-output*)))
          (ignore-errors (close frame-log)))
        (ignore-errors (seat:close-session seat))
        (error condition)))))

(defun install-stop-signals (tinywl)
  "Stop cleanly on SIGINT, SIGTERM and SIGHUP, so the screen is always given back.

The handler runs inside a reactor cycle (REACTOR:ADD-SIGNAL-HANDLER posts rather
than acts in the signal), which is what makes it safe to do more than set a flag:
the reactor stops, RUN returns, and the caller's UNWIND-PROTECT restores the CRTC
and closes the seat.  A compositor killed outright cannot restore anything, which
is why the interactive quit (Alt+Esc) and these three signals are the only ways out."
  (reactor:add-signal-handler
   (srv:display-reactor (cf:compositor-display tinywl))
   (list ffi:+sigint+ ffi:+sigterm+ ffi:+sighup+)
   :on-signal (lambda (message signal)
                (declare (ignore message))
                (srv:log-message :info "tinywl: signal ~D, giving the screen back"
                                 signal)
                (cf:stop-compositor tinywl))))

(defparameter +hotplug-interval+ 1
  "Seconds between asks of the card about its cables.

A poll and not an event: the kernel reports a cable change through udev, and this
project has no udev dependency.  What the card answers without master is GETRESOURCES
plus one GETCONNECTOR per connector, and that -- once a second, per output -- is what
hotplug detection costs here.")

(defun pump-hotplug (session)
  "When the clock says so, ask the card about its cable and repair the screen.

A compositor on a VT is the only thing that can notice a pulled cable: the seat knows
about VT switches and about nothing else on the other side of HDMI.  So this is where
the screen is given back with the card kept, where a returning cable is programmed
and the compositor resized to its new mode, and where the frame that shows either is
asked for -- before the display cycle, so it is this cycle's frame."
  (let ((output (session-vt-output session)))
    (when (and output
               (>= (get-internal-real-time) (session-next-hotplug-poll session)))
      (setf (session-next-hotplug-poll session)
            (+ (get-internal-real-time)
               (round (* +hotplug-interval+ internal-time-units-per-second))))
      (handler-case
          (case (vt:pump-vt-hotplug output)
            (:unplugged
             (srv:log-message :info
                              "tinywl: ~A was unplugged; the screen is given back and the card kept"
                              (or (vt:vt-output-connector-name output) "the connector"))
             (cf:request-frame (session-compositor session)))
            ((:replugged :reprogrammed)
             (log-screen-path output)
             (let* ((compositor (session-compositor session))
                    (scale (cf:compositor-scale compositor))
                    (width (max 1 (floor (vt:vt-output-width output) scale)))
                    (height (max 1 (floor (vt:vt-output-height output) scale))))
               (cf:resize-compositor compositor width height)
               (cf:request-frame compositor)
               (srv:log-message :info
                                "tinywl: ~A is on again at ~Dx~D (~Dx~D layout, scale ~D)"
                                (or (vt:vt-output-connector-name output) "the connector")
                                (vt:vt-output-width output) (vt:vt-output-height output)
                                width height scale)))
            (:failed
             (srv:log-message :warn
                              "tinywl: the card refused the screen after a cable change; ~
the next poll asks again"))
            (otherwise nil))
        (error (condition)
          (srv:log-message :warn "tinywl: asking the card about its cable failed: ~A"
                           condition))))))

;;; ---------------------------------------------------------------------------
;;; Numbers for a soak
;;; ---------------------------------------------------------------------------
;;
;; A soak's claims are numbers -- flat RSS, flat descriptor count, no stalls -- so the
;; compositor writes them itself, at an interval the run chooses, into the same log the
;; other transitions go to.  Reading RSS from /proc is the same one-file read a shell
;; sampler would do, and the counters are the ones this compositor already keeps: frame
;; count, partial frames, flips, the frame sequence, cables and resumes.

(defun stats-interval-from-environment ()
  "TINYWL_STATS_INTERVAL seconds, or 0 for a quiet log (the default)."
  (or (ignore-errors (parse-integer (uiop:getenv "TINYWL_STATS_INTERVAL")))
      0))

;;; ---------------------------------------------------------------------------
;;; One line per frame, for a flicker nobody can photograph
;;; ---------------------------------------------------------------------------
;;
;; The VT presenter can write a line per frame (CF.BACKEND.VT's FORMAT-VT-FRAME-LINE),
;; and this is how a person turns it on: TINYWL_FRAME_LOG=/tmp/frames.log, or 1 for
;; stderr so the lines land between the compositor's own log lines in one pipe.
;; Off is the default, because a log a normal run does not need is a log whose
;; absence a normal run cannot notice.

(defun frame-log-stream-from-environment ()
  "The stream TINYWL_FRAME_LOG names, or NIL when it names nothing.

A path opens a file, truncated so a log is this run's; 1, -, or stderr mean the
process's error stream, which is where a redirected run's log already goes.  Signals
an error when the named path cannot be written: a frame log that silently does not
exist is a flicker hunt with no instrument."
  (let ((named (uiop:getenv "TINYWL_FRAME_LOG")))
    (cond
      ((or (null named) (string= named "")) nil)
      ((member named '("1" "-" "stderr") :test #'string-equal) *error-output*)
      (t (handler-case
             (open named :direction :output :if-exists :supersede
                       :if-does-not-exist :create)
           (error (condition)
             (error "TINYWL_FRAME_LOG=~A cannot be written (~A)" named condition)))))))

(defun screenshot-path-from-environment ()
  "The path TINYWL_SCREENSHOT names, or NIL (the default: no photograph)."
  (let ((named (uiop:getenv "TINYWL_SCREENSHOT")))
    (and named (plusp (length named)) named)))

(defun screenshot-frame-from-environment ()
  "Which frame TINYWL_SCREENSHOT_FRAME asks for; 60 unless it says otherwise.

Sixty is a second at 60 Hz: late enough that the first full repaint and the client's
first commit are in it, early enough that a run does not have to live long to have a
picture."
  (or (ignore-errors (parse-integer (uiop:getenv "TINYWL_SCREENSHOT_FRAME")))
      60))

(defun take-screenshot (session)
  "Write the session's frame as a PNG once its frame has come; otherwise do nothing.

SESSION supplies the path (SCREENSHOT, NIL meaning no screenshot at all), the frame
number to wait for (SCREENSHOT-FRAME) and the flag that keeps a second PNG from being
written (SCREENSHOT-TAKEN-P).  A failed write is logged as a warning and does not
interrupt the loop."
  (let ((path (session-screenshot session)))
    (when (and path
               (not (session-screenshot-taken-p session))
               (>= (cf:compositor-frame-count (session-compositor session))
                   (session-screenshot-frame session)))
      (setf (session-screenshot-taken-p session) t)
      (handler-case
          (progn
            (cf:write-frame-png (session-compositor session) path)
            (srv:log-message :info "tinywl: wrote ~A (frame ~D)"
                             path (cf:compositor-frame-count
                                   (session-compositor session))))
        (error (condition)
          (srv:log-message :warn "tinywl: TINYWL_SCREENSHOT=~A failed: ~A"
                           path condition))))))

(defun close-frame-log (session)
  "Close the frame log if this session opened one; returns nothing.

A stream that came from TINYWL_FRAME_LOG=1 is the process's own error stream and is
left open, because closing it would take the rest of the log with it."
  (let ((log (session-frame-log session)))
    (when (and log (not (eq log *error-output*)))
      (ignore-errors (close log)))))

(defun self-rss-kb ()
  "This process's resident set size in kilobytes, from /proc/self/status.

Zero when that file cannot be read."
  (handler-case
      (with-open-file (stream #p"/proc/self/status" :direction :input)
        (loop for line = (read-line stream nil nil)
              while line
              when (and (>= (length line) 6) (string= "VmRSS:" line :end2 6))
                do (return (or (parse-integer line :start 6 :junk-allowed t) 0))
              finally (return 0)))
    (error () 0)))

(defun self-fd-count ()
  (length (uiop:directory-files #p"/proc/self/fd/")))

(defun self-consed-mb ()
  "Bytes allocated since startup, in megabytes; NIL where the Lisp does not count.

RSS alone cannot tell a leak from a heap high-water mark: a heap that climbs a couple
of megabytes every few minutes and then drops forty in one sample is a collector and
not a leak, and only allocation and collection time can say which."
  #+sbcl (round (sb-ext:get-bytes-consed) (* 1024 1024))
  #-sbcl nil)

(defun self-gc-seconds ()
  "Time spent collecting so far, in seconds; NIL where the Lisp does not count."
  #+sbcl (/ (float sb-ext:*gc-run-time*) internal-time-units-per-second)
  #-sbcl nil)

(defun format-stats (&key uptime rss fds frames partial callbacks flips sequence
                           hotplugs resumes switches lost seatclosed direct cursor-errors
                           cursor-moves cursor-buffers cursor-wait cycle-max seat-max
                           hotplug-max display-max seat input consed gc)
  "One line of numbers; the VT-only fields are omitted when the session has no output.

Pure, so its shape is a test: a soak's log is read by eye and by grep, and a field that
silently disappears is a measurement that looks like a regression.

UPTIME, RSS, FDS, FRAMES and PARTIAL are always present.  CALLBACKS is how many frame
callbacks have been handed to clients, cumulative, and it is here because a client that
never gets one stops drawing and holds its buffer: that reads as an idle desktop in
FDS, FRAMES and FLIPS alike, and as nothing else at all.  FLIPS and SEQUENCE, and
HOTPLUGS and RESUMES, appear only when the session has a VT output to ask.

SWITCHES is how many times the seat took the screen away, and LOST is how many frames
were drawn and never shown because the card was not ours any more -- so a soak's log
says whether its own run was uninterrupted instead of leaving that to be inferred from
a frame rate, and a screen that vanished mid-frame is a number and not a guess.
SEATCLOSED is how many of those teardowns found the card's descriptor already closed by
the seat, which is the ordinary path at a VT switch: a walk whose seatclosed is smaller
than its switches ran teardowns that still had a descriptor, which is worth knowing
before reading anything else.

DIRECT is how many frames went to the plane as a client's own buffer rather than as
ours: a run of them is direct scanout working, and a run that stops is the client having
put something else on the screen.

CURSOR-ERRORS is how many cursor-plane commits the kernel refused: a pointer painted
into every frame with a non-zero count here is a plane that is there and not usable,
which is a different defect from one that was never found.  CURSOR-MOVES is how many
times the cursor plane was given the pointer: a run with a plane pointer and a run whose
pointer is painted both answer cursorerr=0, so the pair is what says the plane is
*drawing* the pointer rather than merely not refusing to.

CURSOR-BUFFERS is how many times the plane's buffer was replaced to hold a different
picture size.  A pointer is padded into the smallest picture the plane takes, which is
64x64 for every theme cursor at scale 1 and 128x128 at scale 2, so a run whose buffer
count keeps climbing is a pointer whose size keeps changing -- right-sizing that churns
is not a saving, and this is the number that says which one happened.

CURSOR-WAIT is the longest a single cursor commit took, in milliseconds.  The scanout
keeps seconds and STATS-LINE does the multiplication, so this argument and the printed
field are in the same unit.  A blocking atomic commit finishes at the vblank that shows
it, so a number near a frame period is the card telling the compositor what a pointer
update costs; the input loop's cadence is what pays it, which is why the pointer is
committed once per frame and not once per motion.

CYCLE-MAX is the longest reactor cycle so far, in milliseconds.  Every subsystem shares
the loop, so this is the number that says whether a pointer that feels behind the hand
is the compositor waiting for something (a commit, a flip, a configure) or the input
arriving late for another reason.  SEAT-MAX, HOTPLUG-MAX and DISPLAY-MAX are the same
maximum for the three parts of a cycle: the seat's own dispatch, the once-a-second
cable poll, and the session's own display cycle (input dispatch, the frame, the
flush).  One slow part answers the question CYCLE-MAX only asks.

SEAT and INPUT split FDS into the two owners a VT session has: devices the seat handed
out (and knows it must take back at a VT switch) and descriptors libinput is holding for
its devices.  FDS alone cannot say which side opened something and left it open, which
is exactly the question a descriptor that survives a switch asks.

CONSED and GC are allocation and collection figures, printed where the Lisp counts
them."
  (concatenate 'string
               (format nil "tinywl: stats uptime=~Ds rss=~DkB fds=~D frames=~D partial=~D~@[ cb=~D~]"
                       uptime rss fds frames partial callbacks)
               (if flips (format nil " flips=~D sequence=~D" flips sequence) "")
               (if hotplugs (format nil " cables=~D resumes=~D" hotplugs resumes) "")
               (if switches
                   (format nil " switches=~D lost=~D seatclosed=~D direct=~D cursorerr=~D cursorplane=~D cursorbuf=~D cursorwait=~,1Fms seat=~@[~D~] input=~@[~D~]"
                           switches lost (or seatclosed 0) (or direct 0)
                           (or cursor-errors 0) (or cursor-moves 0) (or cursor-buffers 0)
                           (or cursor-wait 0.0) seat input)
                   "")
               (format nil " cyclemax=~,1Fms" (or cycle-max 0.0))
               (format nil " seatmax=~,1Fms hotmax=~,1Fms dispmax=~,1Fms"
                       (or seat-max 0.0) (or hotplug-max 0.0) (or display-max 0.0))
               (if consed (format nil " consed=~DMB gctime=~,1Fs" consed gc) "")))

(defun log-screen-path (output)
  "Say how OUTPUT's screen is programmed: atomic commits, or the fallback and why.

The atomic path is what carries the plane list, its IN_FORMATS and the cursor plane;
the legacy one carries none of them, so every plane-shaped feature is simply absent,
and this line is how a run says which path it took."
  (let ((scanout (and output (vt:vt-output-scanout output))))
    (when scanout
      (srv:log-message
       :info "tinywl: screen ~:[by legacy SETCRTC/PAGE_FLIP~;by atomic commits~]~@[ (~A)~]"
       (cf.backend.drm:drm-scanout-atomic-p scanout)
       (cf.backend.drm:drm-scanout-atomic-note scanout)))))

(defun stats-line (session)
  (let* ((compositor (session-compositor session))
         (output (session-vt-output session))
         (seat (session-seat session))
         (input (session-input session))
         (scanout (and output (vt:vt-output-scanout output))))
    (format-stats
     :uptime (round (- (get-internal-real-time) (session-started-at session))
                    internal-time-units-per-second)
     :rss (self-rss-kb)
     :fds (self-fd-count)
     :frames (cf:compositor-frame-count compositor)
     :partial (cf:compositor-partial-frame-count compositor)
     :callbacks (cf:compositor-presented-count compositor)
     :flips (and scanout (cf.backend.drm:drm-scanout-frames scanout))
     :sequence (and output (vt:vt-output-frame-sequence output))
     :hotplugs (and output (vt:vt-output-hotplug-count output))
     :resumes (and output (vt:vt-output-resume-count output))
     :switches (and output (vt:vt-output-disable-count output))
     :lost (and output (vt:vt-output-lost-frames output))
     :seatclosed (and output (vt:vt-output-seat-closed-count output))
     :direct (and output (vt:vt-output-direct-frames output))
     :cursor-errors (and output (vt:vt-output-cursor-errors output))
     :cursor-moves (and scanout (cf.backend.drm:drm-scanout-cursor-moves scanout))
     :cursor-buffers (and scanout (cf.backend.drm:drm-scanout-cursor-buffer-changes scanout))
     :cycle-max (session-cycle-max-ms session)
     :seat-max (session-seat-max-ms session)
     :hotplug-max (session-hotplug-max-ms session)
     :display-max (session-display-max-ms session)
     :cursor-wait (and scanout
                        (* 1000.0
                           (cf.backend.drm:drm-scanout-cursor-commit-max-seconds scanout)))
     :seat (and seat (seat:session-open-device-count seat))
     :input (and input (hash-table-count (cf:input-driver-open-fds input)))
     :consed (self-consed-mb)
     :gc (self-gc-seconds))))

(defun pump-stats (session)
  "Write one statistics line when the clock says so; does nothing by default."
  (let ((interval (session-stats-interval session)))
    (when (plusp interval)
      (let ((now (get-internal-real-time)))
        (when (>= now (session-next-stats session))
          (setf (session-next-stats session)
                (+ now (round (* interval internal-time-units-per-second))))
          (srv:log-message :info "~A" (stats-line session)))))))

(defun resume-hardware (session)
  "Let input reopen its devices after a resume.

libinput's suspend/resume pair is the documented way to say that the devices it holds
may have been through a sleep: suspend closes them through the seat, resume opens them
again.  It is called only while the seat is enabled -- a resume while the VT is
somebody else's would reopen devices the seat no longer grants, and the seat's own
enable hook is what handles that case when the VT comes back."
  (let ((input (session-input session))
        (seat (session-seat session)))
    (when (and input seat (seat:session-enabled-p seat))
      (cf:suspend-input input)
      (cf:resume-input input))))

(defun pump-resume (session)
  "Notice a suspend the machine came back from, and make the screen true again.

Nothing here is told that the machine slept: logind's PrepareForSleep is D-Bus and this
project has no D-Bus client, as it has no udev.  CLOCK_BOOTTIME runs through a suspend
and CLOCK_MONOTONIC does not, so the gap between them is the sleep, and it does not
move for an NTP step.  What the gap buys is one honest thing: the pixels on the screen
belong to memory that may not have survived, so the frame history is forgotten and the
next frame is full -- and if the CRTC is no longer ours, the connector is programmed
again before that frame."
  (let ((output (session-vt-output session)))
    (when output
      (case (vt:pump-vt-resume output)
        (:resumed
         (cf:request-frame (session-compositor session))
         (srv:log-message :info
                          "tinywl: resumed after ~,1Fs asleep; the screen is still ours, ~
so the next frame repaints it in full"
                          (vt:vt-output-sleep-gap output))
         (resume-hardware session))
        (:reprogrammed
         (let* ((compositor (session-compositor session))
                (scale (cf:compositor-scale compositor)))
           (cf:resize-compositor compositor
                                  (max 1 (floor (vt:vt-output-width output) scale))
                                  (max 1 (floor (vt:vt-output-height output) scale)))
           (cf:request-frame compositor)
           (srv:log-message :info
                            "tinywl: resumed after ~,1Fs asleep; the screen was not ours, ~
so ~A was programmed again at ~Dx~D"
                            (vt:vt-output-sleep-gap output)
                            (or (vt:vt-output-connector-name output) "the connector")
                            (vt:vt-output-width output)
                            (vt:vt-output-height output))
           (resume-hardware session)))
        (otherwise nil)))))

(defun note-max (current store function)
  "Call FUNCTION and, when it took longer than CURRENT milliseconds, store the maximum.

A part of the cycle is timed the same way the cycle is, so the statistics line can say
*which* part was slow instead of only that something was.  CURRENT is the present
maximum, STORE is called with the elapsed milliseconds when they are larger, and the
return value is the elapsed time itself."
  (let ((started (ffi:monotonic-seconds)))
    (funcall function)
    (let ((elapsed (* 1000.0 (- (ffi:monotonic-seconds) started))))
      (when (> elapsed current)
        (funcall store elapsed))
      elapsed)))

(defun advance (session &key (timeout 0.01))
  "Advance SESSION one cycle and return it.

One cycle is: the parent connection (nested only), then the session's own display.  A
caller that owns a second loop -- a test harness, another compositor -- calls this in
its own loop; RUN is the loop for a session on its own.

SESSION is the session to advance.  TIMEOUT is the longest the cycle waits for work,
in seconds (0.01 by default).

The parts are timed, and the cycle is timed as a whole: one maximum says the loop is
slow, the three say which part of it."
  (let ((nested (session-nested session))
        (seat (session-seat session))
        (started (ffi:monotonic-seconds)))
    (cond
      (nested
       (nested:nested-dispatch nested :timeout timeout))
      (t
       ;; The machine may have slept and come back while this loop was not running:
       ;; that is noticed first, because it can change what the screen even is.
       (pump-resume session)
       ;; Then the seat: an enable or disable callback applies to this cycle's frame,
       ;; and a display cycle that ran first would draw a frame for a screen the
       ;; provider has already taken away.
       (when seat
         (note-max (session-seat-max-ms session)
                   (lambda (value) (setf (session-seat-max-ms session) value))
                   (lambda () (seat:dispatch-session seat :timeout 0))))
       ;; Then the cable, for the same reason: a screen given back or programmed by a
       ;; hotplug is this cycle's frame, not the next one.
       (note-max (session-hotplug-max-ms session)
                 (lambda (value) (setf (session-hotplug-max-ms session) value))
                 (lambda () (pump-hotplug session)))
       (note-max (session-display-max-ms session)
                 (lambda (value) (setf (session-display-max-ms session) value))
                 (lambda ()
                   (srv:run-once (cf:compositor-display (session-compositor session))
                                 :timeout timeout)))))
    ;; Recorded after the cycle rather than inside it: what a person feels is the time
    ;; from one iteration to the next, whatever the parts are.
    (let ((elapsed (* 1000.0 (- (ffi:monotonic-seconds) started))))
      (when (> elapsed (session-cycle-max-ms session))
        (setf (session-cycle-max-ms session) elapsed)))
    (pump-stats session)
    (take-screenshot session)
    session))

(defun run (session &key (timeout 0.05))
  "Run SESSION until it stops, and return it.

It stops on Alt+Esc, on a client closing the nested window, or on the parent going
away.  SESSION is the session to run; TIMEOUT is how long each cycle waits for work,
in seconds (0.05 by default).  A caller with a loop of its own calls ADVANCE instead."
  (let ((reactor (srv:display-reactor
                  (cf:compositor-display (session-compositor session))))
        (nested (session-nested session)))
    (loop until (or (reactor:stopped-p reactor)
                    (and nested (nested:nested-closing-p nested)))
          do (advance session :timeout timeout))
    session))

(defun stop (session)
  "Tear SESSION down and return it.

A nested session destroys its parent-side window before its own buffers and display,
so the parent unmaps a window instead of noticing a dead socket.  A headless session
just closes its display, which is what tells the clients.  Stopping a compositor twice
must not be an error, because both a signal handler and the caller's UNWIND-PROTECT
can reach this, so a second call finds the work already done."
  (let ((nested (session-nested session))
        (compositor (session-compositor session))
        (vt-output (session-vt-output session))
        (seat (session-seat session))
        (input (session-input session)))
    ;; The screen goes back first, while the descriptor, the buffers and the
    ;; CRTC's saved state are all still here.  Closing the display first would only
    ;; work because nothing else fails; this order is the one that is true.
    (when input
      (ignore-errors (cf:stop-input input)))
    (when vt-output
      (ignore-errors (vt:close-vt-output vt-output)))
    (close-frame-log session)
    (when seat
      (ignore-errors (seat:close-session seat)))
    (cond
      (nested (nested:stop-nested nested))
      ((not (srv:display-closed-p (cf:compositor-display compositor)))
       (cf:stop-compositor compositor)
       (ignore-errors
         (srv:close-display (cf:compositor-display compositor)))))
    (stop-clients))
  session)
