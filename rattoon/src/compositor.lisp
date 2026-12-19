;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The compositor: its outputs, their regions, and what a new window joins.
;;;;
;;;; The framework owns the protocol, the scene and the frame.  This file owns the
;;;; answer to "where does a window go": an output is divided into regions, a region
;;;; shows one of its groups at a time, and a group arranges its clients in a tree of
;;;; frames.  A window that maps joins the selected group of the region that has the
;;;; focus, which is the whole placement policy.
;;;;
;;;; Two rules make the combinations safe.  A client is a member of groups in exactly
;;;; one region (ASSIGN-CLIENT moves it instead of copying it), and a region shows
;;;; exactly one group, so no client can be displayed twice across any number of
;;;; outputs.  A :TAGS region can hold the same client in several of its groups; a
;;;; :DESKTOPS region may not, and assigning a client to a second group moves it.
;;;;
;;;; The exported query functions read this model without a message layer: a REPL
;;;; attached to the running image calls WORKSPACES, and a script calls the same
;;;; function through the image.  *COMPOSITOR* is the running one, so the common
;;;; case needs no argument.

(in-package #:cl-user)

(in-package #:rattoon)

(defvar *compositor* nil
  "The running compositor, or NIL outside a session.

The control functions default to it, so a REPL or a script asks about the session
that is running rather than naming it on every call.")

(defclass rattoon-output ()
  ((name :initarg :name :initform "output-1" :accessor output-name)
   (x :initarg :x :initform 0 :accessor output-x)
   (y :initarg :y :initform 0 :accessor output-y)
   (width :initarg :width :initform 1280 :accessor output-width)
   (height :initarg :height :initform 800 :accessor output-height)
   ;; Device pixels per layout coordinate, as the framework output draws it.  Kept here
   ;; too because a mode is chosen in layout terms and a card's mode is in device pixels.
   (scale :initarg :scale :initform 1 :accessor output-scale)
   (regions :initarg :regions :initform nil :accessor output-regions)
   ;; The rectangle the layer shells' exclusive zones last left, as (X Y WIDTH HEIGHT),
   ;; or NIL before the first sync.  The region tree's root is this rectangle, so a
   ;; bar's zone reaches the layout rather than drawing over it.
   (usable-area :initform nil :accessor output-usable-area)
   ;; The framework output this model describes: its target, its scale and its
   ;; exclusive zones.  NIL for an output this compositor only models, which a test
   ;; that wants a second screen without a backend uses.
   (headless :initarg :headless :initform nil :accessor output-headless)
   ;; The card's screen behind it, when a VT session drives this output: the object whose
   ;; connector is programmed and whose mode a configuration may change.  NIL for a
   ;; headless or nested output, which has no connector.
   (screen :initform nil :accessor output-screen))
  (:documentation
   "One output of the compositor and the regions it shows.

NAME is the output's name in queries.  WIDTH and HEIGHT are its size in layout
coordinates, and the region tree is positioned at the output's own place in the
compositor's layout space, so a second output's windows are not at the first one's
coordinates.  REGIONS is a list of top-level REGION-NODEs -- normally one region
covering the screen, or a split of several -- and the first leaf is the primary region,
which is where a window goes when nothing else is asked for.  HEADLESS is the framework
output behind it, or NIL for one only this model knows."))

(defun make-rattoon-output (&key (name "output-1") (x 0) (y 0) (width 1280) (height 800)
                                 (scale 1) (workspace-count 9) (grouping :desktops)
                                 (lifecycle :fixed) (minimum 1) layout headless screen)
  "An output named NAME at X, Y, WIDTH by HEIGHT, with WORKSPACE-COUNT groups.

X and Y place the output in the compositor's layout space and default to the origin, so
a second output beside the first is at its right-hand edge.  HEADLESS is the framework
output this model describes, or NIL for one only this model knows.  The output has one
region covering it, holding WORKSPACE-COUNT groups named \"1\" through the count,
each with the region's LAYOUT.  GROUPING is :DESKTOPS by default, so the output behaves
as a conventional set of virtual desktops; :TAGS makes the groups tags a client may
belong to several of.  LIFECYCLE is :FIXED (the default: every group stays, empty or
not) or :DYNAMIC (a group is created when a launch needs one and removed once its last
client has gone, down to MINIMUM groups).  The two ways to start with empty groups are
the same knob: a :fixed region with a count pre-defines that many, a :dynamic region
with that count as its minimum does the same and then follows the clients.
WORKSPACE-COUNT must be positive.  Returns the output."
  (unless (and (integerp workspace-count) (plusp workspace-count))
    (error "WORKSPACE-COUNT must be a positive integer, not ~S" workspace-count))
  (let ((region (make-region :x x :y y :width width :height height
                             :grouping grouping
                             :lifecycle lifecycle
                             :minimum minimum
                             :layout (or layout (make-master-stack-layout))
                             :workspace-count workspace-count)))
    (let ((output (make-instance 'rattoon-output
                                 :name name :x x :y y :width width :height height
                                 :scale scale
                                 :headless headless
                                 :regions (list region))))
      (setf (region-output region) output
            (output-screen output) screen)
      output)))

(defclass rattoon-compositor (cf:headless-compositor)
  ((outputs :initform nil :accessor compositor-outputs)
   (focused-output :initform nil :accessor focused-output)
   (state-file :initform nil :accessor compositor-state-file)
   ;; What a vanished output's windows were doing, keyed by output name: the group each
   ;; window was in and the group the output was showing.  A monitor that comes back gets
   ;; them again (REMEMBER-OUTPUT-WINDOWS, RESTORE-OUTPUT-WINDOWS).  It is memory, not
   ;; state: a client cannot outlive the session, so a restart has nothing to restore.
   (remembered-outputs :initform nil :accessor compositor-remembered-outputs)
   ;; The file the running configuration came from, and the (KEY . MODIFIERS) pairs
   ;; DEFINE-KEY installed.  The file is what a reload reads and what the watch polls;
   ;; the pairs let the next load remove exactly the keys the previous one added.
   (config-file :initform nil :accessor compositor-config-file)
   (config-bindings :initform nil :accessor compositor-config-bindings)
   ;; What the configuration asked for beyond the running state: a screen's settings,
   ;; the region descriptions and splits each output was given, and the group layouts
   ;; named for it.  A screen plugged in later is built from these, and BEGIN-CONFIGURATION
   ;; clears them before the next load.
   (configured-outputs :initform nil :accessor compositor-configured-outputs)
   (region-definitions :initform nil :accessor compositor-region-definitions)
   (region-splits :initform nil :accessor compositor-region-splits)
   (group-layout-specs :initform nil :accessor compositor-group-layout-specs)
   ;; The layout specs a new group inherits: SET-DEFAULT-LAYOUT's and
   ;; SET-WORKSPACE-LAYOUT's.  A layout is an object on a group, so the spec is what
   ;; lets a group made after the setter run still start with the right rule.
   (default-layout-spec :initform nil :accessor compositor-default-layout-spec)
   (workspace-layout-specs :initform nil :accessor compositor-workspace-layout-specs)
   ;; The window rules the configuration added, in file order.  A rule is a plist
   ;; naming a match and a destination; ON-NEW-TOPLEVEL is what reads them.  They live on
   ;; the compositor because placement is the compositor's question, not a file's.
   (rules :initform nil :accessor compositor-rules)
   ;; The layer rules the configuration added, in file order: a namespace
   ;; matched against the layer a layer surface is drawn in.  EFFECTIVE-LAYER reads
   ;; them, so the stacking and the usable area follow the rule as well as the client's
   ;; own request.
   (layer-rules :initform nil :accessor compositor-layer-rules)
   ;; The decoration every frame starts from, resolved from the configuration's
   ;; SET-DECORATION or the built-in plain default.  A frame's own
   ;; DECORATION is this value, or this value with a window rule's overrides applied.
   (decoration :initform +plain-decoration+ :accessor compositor-decoration)
   ;; Whether this session expects its clients to draw their own decorations, from the
   ;; SET-DECORATION's :CLIENT-SIDE.  A true answer changes what the protocol
   ;; negotiation is told and therefore which frames draw a bar (DECORATION.lisp).
   (client-side-decorations :initform nil
                            :accessor compositor-client-side-decorations)
   ;; The session's spacing, from SET-GAPS: GAPS between neighbouring frames
   ;; and MARGIN between the outer frames and the region's edge, both in layout pixels.
   ;; A layout whose spec names neither inherits these (LAYOUT-FROM-SPEC), so the file
   ;; says "8 everywhere" once instead of in every region.
   (gaps :initform 0 :accessor compositor-gaps)
   (margin :initform 0 :accessor compositor-margin)
   ;; What the session asked of its pointer's picture: its side in layout pixels (16 when
   ;; it says nothing) and an X cursor theme name, or NIL for the built-in shapes
   ;; (CURSOR.lisp).
   (cursor-size :initform 16 :initarg :cursor-size :accessor compositor-cursor-size)
   (cursor-theme :initform nil :initarg :cursor-theme :accessor compositor-cursor-theme)
   ;; The pointer picture this compositor is drawing, as a shape keyword: :ARROW when it
   ;; leaves the pointer to the client's image or to the scene's own arrow (CURSOR.lisp).
   (cursor-shape :initform :arrow :accessor compositor-cursor-shape)
   ;; The modifier that turns a press into a drag of a window or a boundary, as a mask,
   ;; from SET-DRAG-MODIFIER.  Super when the file says nothing,
   ;; because the built-in key map uses Alt and a pointer gesture should not share a
   ;; modifier with the keys that walk windows and groups (DRAG.lisp).
   (drag-modifier :initform input:+modifier-mod4+ :accessor compositor-drag-modifier)
   ;; The variables every program this session starts is given, from
   ;; SET-ENVIRONMENT-VARIABLES, as an alist of (NAME . VALUE).  SPAWN and the lock launcher put them in a
   ;; child's environment, so a toolkit that would rather speak X11 is told to speak
   ;; Wayland without this image's own environment being rewritten under it (SPAWN.lisp,
   ;; SET-ENVIRONMENT-VARIABLES).
   (environment :initform nil :accessor compositor-environment)
   ;; The rendered overview while it is up, or NIL: the tiles, their scene nodes and the
   ;; selection.  It exists only between OVERVIEW-SHOW and OVERVIEW-HIDE, and the keyboard
   ;; and pointer are its while it does (OVERVIEW.lisp).
   (overview :initform nil :accessor compositor-overview)
   ;; Motion: the session's animation settings (the master switch, the default
   ;; duration and curve, and one table per event), the animations in flight, and the
   ;; reactor timer that ticks them.  TRANSITION-GROUPS are groups fading out whose
   ;; windows and chrome are kept visible until the transition finishes; the dim node
   ;; is the scratchpad's backdrop and SHADES are dialog shades attached to windows
   ;; (ANIMATION.lisp).
   (animation-settings :initform nil :accessor compositor-animation-settings)
   (animations :initform nil :accessor compositor-animations)
   (animation-timer :initform nil :accessor compositor-animation-timer)
   (transition-groups :initform nil :accessor compositor-transition-groups)
   (scratchpad-dim :initform nil :accessor compositor-scratchpad-dim)
   (dialog-shades :initform nil :accessor compositor-dialog-shades)
   ;; The program that locks the session, as a list of words, or NIL for a compositor that
   ;; never locks (LOCK.lisp).  The launcher is the seam a test replaces with a recorder:
   ;; the real one starts a child, which a unit-test image must not do.
   (lock-command :initform nil :accessor compositor-lock-command)
   (lock-launcher :initform nil :accessor compositor-lock-launcher)
   ;; Managed Xwayland: whether the configuration asked for it, the satellite command,
   ;; the launcher seam and the running supervisor with its sockets and child
   ;; (XWAYLAND.lisp).  The DISPLAY value is kept separately because every child's
   ;; environment and the published session environment read it without reaching into
   ;; the supervisor.
   (xwayland-enabled :initform nil :accessor compositor-xwayland-enabled)
   (xwayland-command :initform nil :accessor compositor-xwayland-command)
   (xwayland-launcher :initform nil :accessor compositor-xwayland-launcher)
   (xwayland-supervisor :initform nil :accessor compositor-xwayland-supervisor)
   (xwayland-display :initform nil :accessor compositor-xwayland-display)
   ;; The running lock client, or NIL.  Kept so that a second request while the first is
   ;; starting is refused, and so that an exit is noticed exactly once.
   (lock-process :initform nil :accessor compositor-lock-process)
   ;; Whether the running client ever got the lock.  A client that locks and then unlocks
   ;; has done its job, and saying it "exited without locking" when it does would be a
   ;; lie in the log; this is the difference between that and a client that failed.
   (lock-process-locked-p :initform nil
                          :accessor compositor-lock-process-locked-p)
   ;; The scratchpad: windows kept out of every arrangement until a key asks for them.
   ;; The list is the source of truth; whether a window is showing is whether it has a
   ;; frame, so there is no second state to forget.
   (scratchpad :initform nil :accessor compositor-scratchpad)
   ;; Whether the keyboard follows the pointer, and how long the pointer must rest before
   ;; it does: NIL delay means at once.  FOCUS-FOLLOW-TIMER is the pending delay, or NIL
   ;; when the keyboard is already where the pointer is (POINTER.lisp).
   (focus-follows-mouse :initform nil :accessor compositor-focus-follows-mouse)
   (focus-follow-delay :initform nil :accessor compositor-focus-follow-delay)
   (focus-follow-timer :initform nil :accessor compositor-focus-follow-timer)
   ;; When the last scroll command ran and how long one gesture lasts.  A scroll binding
   ;; is fired once per gesture rather than once per axis event, because a touchpad sends
   ;; a stream of them for one flick (POINTER.lisp).
   (scroll-binding-until :initform 0d0 :accessor compositor-scroll-binding-until)
   (scroll-binding-interval :initform 0.15d0
                            :accessor compositor-scroll-binding-interval)
   ;; The configuration watcher: the write date the last look saw, and the timer that
   ;; looks.  Both NIL for a session with no configuration file.
   (config-watch-date :initform nil :accessor compositor-config-watch-date)
   (config-watch-timer :initform nil :accessor compositor-config-watch-timer)
   ;; The logind subscription: sleep and lock signals from the session manager, or NIL
   ;; when this session has no system bus or no logind session (LOGIND.lisp).
   (logind-monitor :initform nil :accessor compositor-logind-monitor))
  (:documentation
   "A headless compositor whose placement policy is regions, groups and frames.

OUTPUTS is the list of RATTOON-OUTPUT objects, and FOCUSED-OUTPUT is the one that has
the keyboard.  STATE-FILE is the file this session remembers its selections in, or NIL
for a session that should not touch the disk.  The framework's headless compositor is
one output; the model here already separates output, region, group and frame so that a
second output or a split screen is another object, not a rewrite."))

(defun initialize-rattoon (compositor &key width height (workspace-count 9)
                                          (grouping :desktops) (lifecycle :fixed)
                                          (minimum 1) state-file restore-workspace
                                          (name "output-1"))
  "Give COMPOSITOR its output, regions, groups, bindings and remembered state.

COMPOSITOR is a RATTOON-COMPOSITOR made by the framework, either directly or by a
backend such as the nested one, which creates the compositor itself.  WIDTH, HEIGHT,
WORKSPACE-COUNT and STATE-FILE have the same meaning as in MAKE-RATTOON, and NAME is
what the output is called -- a backend that knows the connector it programmed passes it,
because that is the name a configuration and the state file use.  When STATE-FILE is
non-NIL and holds a state this build understands, RESTORE-WORKSPACE true shows the group
each output was showing when the file was written; the default is NIL, so a session
starts on the first group of each output unless a caller asks for the remembered one.
Makes COMPOSITOR *COMPOSITOR* and returns it."
  (let ((outputs (loop for headless in (cf:compositor-outputs compositor)
                       for index from 0
                       collect (make-rattoon-output
                                :name (if (zerop index)
                                          name
                                          (cf:output-name headless))
                                :x (cf:output-x headless)
                                :y (cf:output-y headless)
                                :width (cf:output-width headless)
                                :height (cf:output-height headless)
                                :scale (cf:output-scale headless)
                                :workspace-count workspace-count
                                :grouping grouping
                                :lifecycle lifecycle
                                :minimum minimum
                                :headless headless))))
    (setf (compositor-outputs compositor)
          (or outputs
              ;; A compositor made without a framework output -- a test that only
              ;; exercises the model -- still gets the one output it asked for.
              (list (make-rattoon-output :name name :width width :height height
                                         :workspace-count workspace-count
                                         :grouping grouping
                                         :lifecycle lifecycle
                                         :minimum minimum)))
          (focused-output compositor) (first (compositor-outputs compositor))
          (compositor-state-file compositor) state-file)
    (when (and state-file restore-workspace)
      (restore-state compositor))
    (install-keybindings compositor)
    (setf *compositor* compositor)))

(defun make-rattoon (&key (width 1280) (height 800) (scale 1) (workspace-count 9)
                          (grouping :desktops) (lifecycle :fixed) (minimum 1)
                          (output-name "output-1")
                          (background #xFF000000)
                          (display-name "rattoon-1")
                          (runtime-dir (uiop:getenv "XDG_RUNTIME_DIR"))
                          (renderer nil)
                          (scanout-formats nil)
                          (scanout-device nil)
                          (main-device nil)
                          (state-file nil)
                          (restore-workspace nil))
  "A rattoon compositor with one output and WORKSPACE-COUNT groups.

WIDTH and HEIGHT are the output's size in layout coordinates and default to 1280 by
800.  SCALE is device pixels per layout coordinate.  BACKGROUND is the premultiplied
0xAARRGGBB colour the screen is cleared to.  DISPLAY-NAME defaults to \"rattoon-1\"
rather than wayland-0, because a compositor is commonly started inside another
session whose socket already owns wayland-0; RUNTIME-DIR defaults to
$XDG_RUNTIME_DIR, and RENDERER defaults to the reference renderer.  GROUPING is the
output's grouping model: :DESKTOPS (the default) or :TAGS.

SCANOUT-FORMATS, SCANOUT-DEVICE and MAIN-DEVICE describe the primary plane and the
GPU when a session has them; a session that renders into memory passes none of them.
STATE-FILE is where the selections are remembered, and NIL keeps a session from
touching the disk; RESTORE-WORKSPACE true starts on the group the file remembers rather
than on the output's first group (D218).

Installs the default keybindings and makes the new compositor *COMPOSITOR*.  Returns
the compositor."
  (initialize-rattoon
   (cf:make-headless-compositor
    :width width :height height :scale scale
    :background background
    :display-name display-name
    :runtime-dir (or runtime-dir (uiop:getenv "XDG_RUNTIME_DIR"))
    :renderer renderer
    :scanout-formats scanout-formats
    :scanout-device scanout-device
    :main-device main-device
    :compositor-class 'rattoon-compositor)
   :width width :height height :workspace-count workspace-count
   :grouping grouping :lifecycle lifecycle :minimum minimum :state-file state-file
   :restore-workspace restore-workspace
   :name output-name))

;;; ---------------------------------------------------------------------------
;;; Queries
;;; ---------------------------------------------------------------------------

(defun surface-toplevel (surface)
  "SURFACE's xdg_toplevel role, or NIL when it is not a toplevel."
  (let* ((shell (and surface (srv:surface-shell-surface surface)))
         (role (and shell (srv:xdg-surface-role shell))))
    (and (typep role 'srv:xdg-toplevel) role)))

(defun surface-app-id (surface)
  "The application id SURFACE's client set, or NIL.

This is what a client says it is -- \"firefox\", \"org.gnome.Nautilus\" -- and it is
what a window rule is usually written against.  A client that sets none answers NIL,
which matches no rule, rather than the empty string, which would look like a name."
  (let ((toplevel (surface-toplevel surface))
        (app-id (and (surface-toplevel surface)
                     (srv:xdg-toplevel-app-id (surface-toplevel surface)))))
    (and toplevel (stringp app-id) (plusp (length app-id)) app-id)))

(defun surface-title (surface)
  "The title SURFACE's client set, or NIL.

Unlike CF:WINDOW-TITLE this answers only what the client called itself, because a rule
that matches a title must not accidentally match the app id the framework falls back
to when a window has no title."
  (let ((toplevel (surface-toplevel surface))
        (title (and (surface-toplevel surface)
                    (srv:xdg-toplevel-title (surface-toplevel surface)))))
    (and toplevel (stringp title) (plusp (length title)) title)))

(defun rule-matches-p (rule surface)
  "True when RULE names SURFACE.

A rule matches on the keys it gives: :APP-ID compares the client's application id,
:TITLE its title, and both compare case-insensitively, because a title is prose and a
mistyped capital is not worth a window in the wrong place.  A rule that gives neither
matches nothing; the configuration refuses such a rule rather than letting it capture
every launch."
  (let ((app-id (getf rule :app-id))
        (title (getf rule :title)))
    (and (or app-id title)
         (or (null app-id)
             (let ((actual (surface-app-id surface)))
               (and actual (string-equal app-id actual))))
         (or (null title)
             (let ((actual (surface-title surface)))
               (and actual (string-equal title actual)))))))

(defun matching-rule (surface &optional (compositor *compositor*))
  "The first rule COMPOSITOR declares that names SURFACE, or NIL.

Rules are tried in the order the file wrote them, so the first match is the answer and
a later rule never overrides an earlier one; a specific rule belongs above a general
one."
  (and compositor
       (find-if (lambda (rule) (rule-matches-p rule surface))
                (compositor-rules compositor))))

(defun decoration-for-window (window &optional (compositor *compositor*))
  "The decoration WINDOW's frame draws with in COMPOSITOR.

The compositor's decoration is the base -- what SET-DECORATION
section says -- and the first window rule that names WINDOW may replace any of its keys.
A frame holds one decoration, so a tab group draws with the decoration of the tab it is
showing: a frame resolves this again whenever it draws, which is when the shown tab can
have changed.  Returns a DECORATION."
  (let* ((base (or (and compositor (compositor-decoration compositor))
                   +plain-decoration+))
         (rule (and compositor window (matching-rule window compositor)))
         (overrides (and rule (getf rule :decoration))))
    (if overrides
        (decoration-over base overrides)
        base)))

(defun frame-workspace (frame &optional (compositor *compositor*))
  "The group FRAME belongs to in COMPOSITOR, or NIL when it belongs to none.

A frame is a leaf of one group's tree or one of its floating frames, so the first group
that holds it is the answer."
  (when (and frame compositor)
    (dolist (output (compositor-outputs compositor))
      (dolist (region (region-leaves (first (output-regions output))))
        (dolist (group (coerce (region-groups region) 'list))
          (when (or (member frame (container-frames (workspace-frames group))
                            :test #'eq)
                    (member frame (workspace-floating-frames group) :test #'eq))
            (return-from frame-workspace group)))))))

(defun tab-at (compositor x y)
  "The frame and client whose tab in COMPOSITOR contains X, Y; two values or NIL.

Only the groups a region is showing are tested, because a hidden group's bar is hidden
and a press there is a press on whatever is actually drawn.  The tab rectangles are the
ones the bar was drawn with, so a tab cannot look one width and be clicked at another."
  (dolist (output (compositor-outputs compositor))
    (dolist (region (region-leaves (first (output-regions output))))
      (let ((selection (region-selection region)))
        (when selection
          (dolist (frame (append (container-frames (workspace-frames selection))
                                 (workspace-floating-frames selection)))
            (let ((client (frame-tab-at frame x y)))
              (when client
                (return-from tab-at (values frame client))))))))))

(defun select-tab (frame client &optional (compositor *compositor*))
  "Show CLIENT's tab in FRAME, give it the keyboard and return CLIENT.

This is the operation ROTATE-FRAME performs, chosen by the tab a press landed on: the
frame shows that client, the group remembers it as focused, the client is told it is
activated, and the screen is laid out again so the bar's colours follow.  Returns NIL
when CLIENT is not one of FRAME's tabs."
  (let ((group (frame-workspace frame compositor)))
    (when (and group client (member client (frame-stack frame) :test #'eq))
      (frame-show-client frame client)
      (workspace-note-focus group client)
      (cf:focus-surface compositor (and (live-window-p client) client))
      (apply-layout compositor)
      client)))

(defun window-frame (window &optional (compositor *compositor*))
  "The frame WINDOW is a member of in COMPOSITOR, or NIL.

A client belongs to one frame of one group of one region per output, so the first frame
that holds it is the answer; a client that is in no frame -- one being moved, or one
that has just mapped -- answers NIL."
  (when (and window compositor)
    (dolist (output (compositor-outputs compositor))
      (dolist (region (region-leaves (first (output-regions output))))
        (dolist (group (coerce (region-groups region) 'list))
          (let ((frame (workspace-frame-of group window)))
            (when frame (return-from window-frame frame))))))))

(defun rule-destination (compositor rule)
  "Where RULE sends a window: two values, the REGION and the GROUP.

A rule that names a region sends the window there even when another region has the
focus, which is the point of writing a rule; a name the current tree does not have is
ignored, so a rule that outlives a configuration change places the window where it
would have gone anyway rather than failing the launch.  A rule that names an output sends
the window to that output: the region is then that output's, so a :REGION name is looked
up there rather than on whichever output happens to have the focus.  An output name the
session does not have is ignored for the same reason a region name is.  A rule that names
a workspace uses that group of the destination region, and falls back to the group the
region is showing when the name is not there."
  (let* ((output (and rule (getf rule :output)
                      (output-named (getf rule :output) compositor)))
         (region (or (and rule (getf rule :region)
                         (region-named (getf rule :region) compositor output))
                    (and output (output-primary-region output))
                    (current-region compositor)))
         (named (and rule (getf rule :workspace)))
         (group (or (and region named (region-group region named))
                    (and region (region-selection region)))))
    (values region group)))

(defun size-floating-window (client size &optional (compositor *compositor*))
  "Give the floating frame holding CLIENT the SIZE, keeping its place, and return the rect.

A rule that names a size is a rule about a floating window: a tiled window's size is the
arrangement's, which is why the configuration refuses :SIZE without :FLOAT.  The frame keeps
the position the cascade gave it and takes the rule's size, clamped inside the region its
group is on; a client that is not floating, or has gone, answers NIL.  Applying the layout
is what makes the next frame draw at the new size, since the rectangle is the state D156
established."
  (when (and client (live-window-p client))
    (dolist (output (compositor-outputs compositor))
      (dolist (leaf (region-leaves (first (output-regions output))))
        (dolist (group (coerce (region-groups leaf) 'list))
          (dolist (frame (workspace-floating-frames group))
            (when (member client (frame-stack frame) :test #'eq)
              (let* ((current (frame-rect frame))
                     (x (or (first current) (region-x leaf)))
                     (y (or (second current) (region-y leaf)))
                     (rect (clamp-frame-rect (list x y (first size) (second size))
                                             (region-x leaf) (region-y leaf)
                                             (region-width leaf) (region-height leaf))))
                (setf (frame-rect frame) rect)
                (apply-layout compositor)
                (return-from size-floating-window rect))))))))
  nil)

(defun place-new-window (compositor surface)
  "Put SURFACE where COMPOSITOR's rules say, and return it.

With no matching rule this is the default policy: the focused region's selected group.
With one, the rule may name another region, another group, a layout for that group, or
ask for the window to float.  The rule's layout is given to the destination group, which
is per-group state (D152), so the next window the rule sends there is arranged the same
way.  Returns SURFACE."
  (let* ((rule (matching-rule surface compositor))
         (spec (and rule (getf rule :spec))))
    (multiple-value-bind (region group) (rule-destination compositor rule)
      (when (and region group spec)
        (setf (workspace-layout group)
              (layout-from-spec spec :compositor compositor)))
      (when region
        (assign-client :client surface :region region :group group
                       :float (and rule (getf rule :float))
                       :compositor compositor))
      (when (and rule (getf rule :size))
        (size-floating-window surface (getf rule :size) compositor))))
  surface)

(defun output-primary-region (&optional (output (focused-output *compositor*)))
  "The region a window joins when nothing else is asked for: OUTPUT's first leaf.

A single-region output answers that region; a split screen answers its first leaf,
which is the one a binding that does not name a region means."
  (and output (first (region-leaves (first (output-regions output))))))

(defun output-workspaces (&optional (output (focused-output *compositor*)))
  "The groups of OUTPUT's primary region, as a vector, in order.

OUTPUT defaults to the focused output.  A caller that wants every group on the screen
walks the regions (REGION-ALL-GROUPS), because a split output has more than one set."
  (let ((region (output-primary-region output)))
    (if region (region-groups region) #())))

(defun output-current-workspace (&optional (output (focused-output *compositor*)))
  "The group OUTPUT's primary region is showing, or NIL."
  (let ((region (output-primary-region output)))
    (and region (region-selection region))))

(defun current-region (&optional (compositor *compositor*))
  "The region that has the focus, or the focused output's primary region.

The region of the focused client is the one a switch, a launch or a move means when
nothing names a region; a split screen with the pointer in its right half answers the
right half, because the focused window is there."
  (let* ((output (and compositor (focused-output compositor)))
         (focus (and compositor (first (cf:compositor-focus-stack compositor)))))
    (or (and focus
             (loop for region in (and output (region-leaves (first (output-regions output))))
                   when (member focus (region-clients region :all t) :test #'eq)
                     return region))
        (output-primary-region output))))

(defun region-named (name &optional (compositor *compositor*) output)
  "The leaf region of COMPOSITOR called NAME, or NIL.

A region's name is what a configuration calls it; a region made by a command has none.
Names are compared case-insensitively and the search covers every output, so a binding
can name a side of a split without knowing which output it is on.  OUTPUT, when given,
narrows the search to that output, which is what makes (region-named \"main\" c hdmi)
answer HDMI's main rather than the first main there is."
  (and name
       (find name (if output
                      (region-leaves (first (output-regions output)))
                      (screens compositor))
             :key #'region-name :test #'string-equal)))

(defun output-named (name &optional (compositor *compositor*))
  "COMPOSITOR's output called NAME, or NIL.

An output's name comes from the backend -- a DRM session names it after the connector it
programmed, and a headless or nested session calls it \"output-1\" -- and it is what a
configuration's (output ...) section and a rule's :OUTPUT key mean.  Compared
case-insensitively, because a connector name is a label rather than a symbol."
  (and name
       (find name (compositor-outputs compositor)
             :key #'output-name :test #'string-equal)))

(defun output-designator (output &optional (compositor *compositor*))
  "OUTPUT as a RATTOON-OUTPUT: the object itself, or its name.

NIL stays NIL, so a caller can write (and output ...) or hand it straight to
REGION-DESIGNATOR.  A name with no output behind it is an error that lists the outputs,
because a binding that names a monitor the session does not have has made a mistake worth
hearing about."
  (cond
    ((null output) nil)
    ((typep output 'rattoon-output) output)
    (t (let ((name (typecase output
                     (string output)
                     (symbol (string output))
                     (t (error "~S is not an output or an output name" output)))))
         (or (output-named name compositor)
             (error "no output named ~S; the outputs are ~{~A~^, ~}"
                    name (mapcar #'output-name (compositor-outputs compositor))))))))

(defun region-designator (region &optional (compositor *compositor*) output)
  "REGION as a region object: the object itself, or the name of a leaf.

NIL stays NIL, so a caller can write (or (region-designator ...) (current-region ...)).
A name with no region behind it is an error that names the regions there are, because a
binding that names the wrong side of a split has made a mistake worth hearing about.
OUTPUT, an output or its name, narrows a name to that output's regions: two screens may
both call a side of a split \"main\", and a binding that means the HDMI one says so with
:OUTPUT, which is what makes the name mean one region rather than the first of two."
  (cond
    ((null region) nil)
    ((typep region 'region-node) region)
    (t (let* ((name (typecase region
                      (string region)
                      (symbol (string region))
                      (t (error "~S is not a region or a region name" region))))
              (output (output-designator output compositor)))
         (or (region-named name compositor output)
             (error "no region named ~S~@[ on output ~S~]; the regions are ~{~A~^, ~}"
                    name (and output (output-name output))
                    (loop for leaf in (if output
                                          (region-leaves (first (output-regions output)))
                                          (screens compositor))
                          collect (or (region-name leaf) "unnamed"))))))))

(defun group-designator (group &optional (compositor *compositor*))
  "GROUP as a WORKSPACE: the object itself, or the name of one, or NIL.

A name is looked up in COMPOSITOR's focused region, which is the group a binding
means when it says a name; NIL stays NIL so a caller can write
(or (group-designator ...) (current-workspace ...)).  A name with no group behind it is
an error, because a key that names group 4 on a two-group region has made a mistake."
  (cond
    ((null group) nil)
    ((typep group 'workspace) group)
    (t (or (workspace-named group compositor)
           (error "no group named ~S in the focused region" group)))))

(defun current-workspace (&optional (compositor *compositor*)
                                    (region (current-region compositor)))
  "The group REGION is showing, or NIL when it has none.

COMPOSITOR defaults to *COMPOSITOR* and REGION to the focused region, so
(CURRENT-WORKSPACE) answers for the running session."
  (and region (region-selection region)))

(defun workspaces (&optional (compositor *compositor*))
  "The groups of COMPOSITOR's focused region, in order.

COMPOSITOR defaults to *COMPOSITOR*.  Returns a list of WORKSPACE objects; a caller
that wants names maps WORKSPACE-NAME over it."
  (let ((region (and compositor (current-region compositor))))
    (and region (coerce (region-groups region) 'list))))

(defun workspace-named (name &optional (compositor *compositor*))
  "The group of COMPOSITOR's focused region called NAME, or NIL.

NAME is matched as a string, so both \"2\" and a symbol with that name work.  Returns
the WORKSPACE, or NIL when no group of that region has this name."
  (let ((region (and compositor (current-region compositor))))
    (and region (region-group region name))))

(defun add-output (&key (compositor *compositor*) (name nil) (x nil) (y nil)
                        (width nil) (height nil) (scale 1) (description nil)
                        (target t) screen (restore-windows t)
                        (workspace-count 9) (grouping :desktops)
                        (lifecycle :fixed) (minimum 1))
  "Give COMPOSITOR another output, with regions and groups of its own; return it.

The framework output is made first -- it is the thing with a target, a scale and a
wl_output global -- and the model's RATTOON-OUTPUT is built around it, positioned at the
framework output's own place.  NAME defaults to the framework output's name, X to just
right of the last output, and WIDTH, HEIGHT, WORKSPACE-COUNT, GROUPING, LIFECYCLE and
MINIMUM mean what they mean in MAKE-RATTOON-OUTPUT.  DESCRIPTION is what the framework
says the output is, and TARGET is the symbol T for a target the framework makes, an
existing target for a backend that owns one, or NIL for an output whose frames a
backend prepares -- which is what a card driving several connectors needs.  The new
output's usable area is announced like any other's, so a bar that maps on it shrinks
its layout and no other.

Returns the RATTOON-OUTPUT.  A session started with one output can add a second with a
single call, which is what a hotplug announcement will do.

RESTORE-WINDOWS true -- the default -- gives the output back the windows and the shown
group that an output of the same name had when it went away (REMEMBER-OUTPUT-WINDOWS).
A caller that installs a tree of its own first passes NIL and calls RESTORE-OUTPUT-WINDOWS
after it: the region and group names a window goes back to are the installed tree's, and
the default tree a new output starts with may not have them."
  (unless compositor
    (error "ADD-OUTPUT needs a running compositor"))
  (let* ((last (car (last (compositor-outputs compositor))))
         (state (cf:add-output-global
                 compositor
                 :name (or name (format nil "output-~D"
                                        (1+ (length (cf:compositor-outputs compositor)))))
                 :description (or description "rattoon output")
                 :target target
                 :x x
                 :y (or y 0)
                 :width (or width (and last (output-width last)))
                 :height (or height (and last (output-height last)))
                 :scale scale))
         (headless (find state (cf:compositor-outputs compositor)
                         :key #'cf:output-global :test #'eql))
         (output (make-rattoon-output
                  :name (cf:output-name headless)
                  :x (cf:output-x headless)
                  :y (cf:output-y headless)
                  :width (cf:output-width headless)
                  :height (cf:output-height headless)
                  :workspace-count workspace-count
                  :grouping grouping
                  :lifecycle lifecycle
                  :minimum minimum
                  :headless headless
                  :screen screen)))
    (setf (compositor-outputs compositor)
          (append (compositor-outputs compositor) (list output)))
    (sync-usable-area compositor)
    (apply-layout compositor)
    (when restore-windows
      (restore-output-windows compositor output))
    output))

(defun remove-output (output &optional (compositor *compositor*))
  "Take OUTPUT off COMPOSITOR, framework output and model together; return it.

The last output is refused: a compositor always has one to draw into.  The framework
moves the surfaces that were on it to the primary output, and this model drops their
regions with it -- a window on a vanished output has nowhere to be shown, and the
framework's own answer is the output that is left."
  (unless compositor
    (error "REMOVE-OUTPUT needs a running compositor"))
  (when (= 1 (length (compositor-outputs compositor)))
    (error "REMOVE-OUTPUT refused: a compositor keeps at least one output"))
  (let ((headless (output-headless output))
        (primary (output-primary-region (first (compositor-outputs compositor)))))
    ;; What the screen was doing is remembered before its windows are filed away, so a
    ;; monitor that comes back is the screen it was rather than a fresh one.
    (remember-output-windows compositor output)
    ;; A window on a screen that is going away has to arrive somewhere: the primary
    ;; region's group of the same name when there is one, and its selection otherwise.
    ;; The frames' chrome goes with them: a group's decoration would otherwise outlive
    ;; its region as an invisible node in the scene.
    (dolist (leaf (region-leaves (first (output-regions output))))
      (dolist (group (coerce (region-groups leaf) 'list))
        (dolist (client (workspace-windows group))
          (assign-client :client client :region primary
                         :group (or (region-group primary (workspace-name group))
                                    (region-selection primary))
                         :focus nil :compositor compositor))
        (dolist (frame (append (container-frames (workspace-frames group))
                               (workspace-floating-frames group)))
          (hide-frame-decoration frame))))
    (when headless
      (let ((global (cf:output-global headless)))
        (cf:remove-output-global compositor global)))
    (setf (compositor-outputs compositor)
          (remove output (compositor-outputs compositor)))
    (when (eq (focused-output compositor) output)
      (setf (focused-output compositor) (first (compositor-outputs compositor))))
    (sync-usable-area compositor)
    (apply-layout compositor)
    output))

;;; ---------------------------------------------------------------------------
;;; A screen that comes back
;;
;; A cable going out is not a session ending: D192 files a vanished output's windows onto
;; the first screen so nothing is lost, and this is the other half -- the mapping from a
;; group to the screen it was on is remembered and given back when a monitor with the
;; same name appears again.  It is memory and not state, because the clients themselves
;; do not survive a restart; the state file keeps only which group an output shows, which
;; is what a new session can honour (D138).
;; ---------------------------------------------------------------------------

(defun remember-output-windows (compositor output)
  "Remember what OUTPUT's windows were doing, under its name, before it goes away.

Every client of every group of OUTPUT's tree is recorded with the names of the region and
the group it was in, and the group the output was showing is recorded beside them.  The
entry replaces an older one of the same name, so a screen removed twice without coming
back describes its last arrangement.  Returns the entry.  Nothing is written to the state
file: a client cannot be given back by a file that outlives it."
  (let ((entry
          (list :workspace (let ((group (output-current-workspace output)))
                             (and group (workspace-name group)))
                :clients
                (loop for leaf in (region-leaves (first (output-regions output)))
                      append (loop for group across (region-groups leaf)
                                   append (loop for client in (workspace-windows group)
                                                collect (list client
                                                              (region-name leaf)
                                                              (workspace-name group))))))))
    (setf (compositor-remembered-outputs compositor)
          (acons (output-name output) entry
                 (remove (output-name output) (compositor-remembered-outputs compositor)
                         :key #'car :test #'string-equal)))
    entry))

(defun restore-output-windows (compositor output)
  "Give OUTPUT back the windows and the shown group it had before it went away.

The entry REMEMBER-OUTPUT-WINDOWS left under OUTPUT's name is used and then forgotten, so
a second call moves nothing.  The group the output was showing is selected first, because
that is where a window whose recorded group is gone lands; each remembered window then
moves to the same-named region and group, or to whatever that region is showing when the
name no longer exists.  A window that closed while the screen was away is skipped, and a
window the person filed somewhere else in the meantime is moved back: coming back is what
the recording was for.  Returns the number of windows moved."
  (let ((entry (cdr (assoc (output-name output) (compositor-remembered-outputs compositor)
                           :test #'string-equal))))
    (when entry
      (setf (compositor-remembered-outputs compositor)
            (remove (output-name output) (compositor-remembered-outputs compositor)
                    :key #'car :test #'string-equal))
      (let* ((leaves (region-leaves (first (output-regions output))))
             (primary (output-primary-region output))
             (showing (and primary
                           (region-group primary (getf entry :workspace)))))
        (when showing
          (select-group primary showing compositor))
        (loop for (client region-name group-name) in (getf entry :clients)
              when (live-window-p client)
                count (let* ((leaf (or (and region-name
                                            (find region-name leaves
                                                  :key #'region-name
                                                  :test #'string-equal))
                                       primary))
                             (group (and leaf
                                         (or (region-group leaf group-name)
                                             (region-selection leaf)))))
                        (when group
                          (assign-client :client client :region leaf :group group
                                         :focus nil :compositor compositor)
                          t)))))))

(defun screens (&optional (compositor *compositor*))
  "Every leaf region of every output, in output order, as a list.

This is the answer to 'what is on the screen', which with a split area is more than one
region per output."
  (loop for output in (and compositor (compositor-outputs compositor))
        append (region-leaves (first (output-regions output)))))

;;; ---------------------------------------------------------------------------
;;; Placement
;;; ---------------------------------------------------------------------------

(defun live-window-p (window)
  "True when WINDOW is a surface that is still alive and mapped."
  (and window
       (not (srv:resource-destroyed-p window))
       (srv:surface-mapped-p window)))

(defun awaiting-first-frame-p (window)
  "True when WINDOW has been given a slot and has not drawn its first buffer.

A window enters the model at the commit that asks for a size, which is before the client
has committed anything (D246): for one round trip it is in a group with no pixels, and
that is not the same thing as a window that has gone.  PRUNE-WORKSPACES keeps it for that
reason, and PLACE-WINDOW's configure is what the client is about to answer.

A window that has mapped and unmapped is not awaiting anything -- it has been on the
screen, and the group must not keep a slot for it.  A destroyed surface is gone either
way, so a client that asks for a size and then exits empties its slot."
  (and window
       (typep window 'srv:surface)
       (not (srv:resource-destroyed-p window))
       (not (cf:surface-ever-mapped-p window))))

(defun show-workspace (workspace visible)
  "Show or hide the clients of WORKSPACE, one per frame.

VISIBLE true shows each frame's tab and hides the frame's other clients; NIL hides the
group.  Visibility is the scene node's, so a hidden group keeps its clients, their state
and their frame arrangement without drawing them.  A group that knows its region is
shown through REGION-SHOW, which also places the frames; a group on its own (a test's,
or one not yet given a region) has only its nodes to change.  Returns WORKSPACE."
  (let ((region (workspace-region workspace)))
    (if region
        (region-show region workspace visible)
        (let ((clients (and visible (workspace-visible-clients workspace))))
          (dolist (frame (append (container-frames (workspace-frames workspace))
                                 (workspace-floating-frames workspace)))
            (dolist (client (frame-stack frame))
              (let ((node (cf:surface-scene-node client)))
                (when node
                  (setf (scene:node-visible-p node)
                        (and clients (member client clients :test #'eq) t)))))))))
  workspace)

(defun scene-node (window)
  "WINDOW's scene node, tolerating a client that is gone or has none."
  (and window (cf:surface-scene-node window)))

;;; ---------------------------------------------------------------------------
;;; Memberships: who is where, and the one-display rule
;;; ---------------------------------------------------------------------------

(defun client-slots (&optional client (compositor *compositor*))
  "Every (REGION GROUP FRAME) CLIENT is a member of, across every region.

A client may appear in several groups of one region -- that is what a :TAGS region is
for -- but every slot it has is in the same region, which is the invariant the move
operations keep."
  (loop for output in (compositor-outputs compositor)
        append (loop for leaf in (region-leaves (first (output-regions output)))
                     append (loop for group across (region-groups leaf)
                                  for frame = (and client
                                                   (workspace-frame-of group client))
                                  when frame
                                    collect (list leaf group frame)))))

(defun client-region (&optional client (compositor *compositor*))
  "The region CLIENT's memberships all live in, or NIL when it is not placed."
  (first (first (client-slots client compositor))))

(defun client-displayed-p (&optional client (compositor *compositor*))
  "True when CLIENT is the tab of a frame in a selected group of its region.

A :TAGS client has several slots and exactly one of them can be the displayed one, so
the question is whether any slot is in its region's selection with the client shown --
not whether the first one is."
  (some (lambda (slot)
          (and (region-selected-p (first slot) (second slot))
               (eq client (frame-shown-client (third slot)))))
        (client-slots client compositor)))

(defun assign-client (&key client (region nil) group frame (focus t) float
                        (compositor *compositor*))
  "Put CLIENT into a frame of GROUP and keep the one-display rule.

REGION defaults to the focused region and GROUP to its selection -- the frame a launch
means.  The client's memberships in any other region are removed, and in a :DESKTOPS
region its memberships in other groups of the same region are removed too, so the
client is displayed in exactly one place.  In a :TAGS region memberships in other
groups are kept: those are the tags the client also answers to, and only one of them
can be displayed.

FRAME, when given, must be a frame of GROUP and takes the client as a tab; otherwise
WORKSPACE-ADD-WINDOW decides, which fills the selected empty frame or makes a new one.
FLOAT asks for the client to join a new floating frame instead of a tile, which is what
a window rule that floats a dialog means.  GROUP is selected before the client joins,
so a launch into a hidden group shows it.  FOCUS defaults to true and gives the client
the keyboard.  Returns CLIENT."
  (let* ((region (or region (current-region compositor)))
         (group (or group (region-selection region)))
         (tags (eq (region-grouping region) :tags)))
    (unless (region-group-index region group)
      (error "~S is not a group of ~S" (workspace-name group) region))
    (region-select region group)
    (dolist (slot (client-slots client compositor))
      (let ((slot-region (first slot))
            (slot-group (second slot)))
        (unless (and (eq slot-region region)
                     (or tags (eq slot-group group)))
          (workspace-remove-window slot-group client))))
    (when frame
      (unless (or (member frame (container-frames (workspace-frames group)) :test #'eq)
                  (member frame (workspace-floating-frames group) :test #'eq))
        (error "~S is not a frame of group ~S" frame (workspace-name group)))
      ;; A frame holds a client once: a move between frames of the same group takes the
      ;; client out of the frame it was in, and a frame that empties goes as it would
      ;; have if the client had closed.
      (let ((previous (workspace-frame-of group client)))
        (when (and previous (not (eq previous frame)))
          (frame-remove-client previous client)
          (workspace-forget-empty-frame group previous)))
      (frame-add-client frame client))
    (unless (workspace-frame-of group client)
      (workspace-add-window group client :focus focus :float float))
    ;; The frame the client landed in gets its chrome *before* the layout that places it:
    ;; the border and the bar are the client's inset, and a frame that has not been
    ;; synced yet has no decoration -- FRAME-DRAWING-DECORATION falls back to the plain
    ;; one, the client is given the whole rectangle, and the chrome drawn afterwards is
    ;; underneath the client.  That is a new window with square corners and no border,
    ;; which only the *next* layout would repair (and only for the windows that were
    ;; already there).  SYNC-DECORATIONS resolves the same value again; doing it here as
    ;; well is what makes the first frame after a map right.
    (let ((landed (workspace-frame-of group client)))
      (when landed
        (setf (frame-decoration landed)
              (decoration-for-window client compositor))))
    (when focus
      (workspace-focus-window group client)
      (cf:focus-surface compositor (and (live-window-p client) client)))
    (setf (focused-output compositor)
          (or (region-output region) (focused-output compositor)))
    ;; A move empties the group it left as surely as a close does, so a dynamic region
    ;; prunes first and only then keeps an empty group ahead -- the other order would
    ;; prune away the group that was just created for the next launch.
    (dolist (output (compositor-outputs compositor))
      (dolist (leaf (region-leaves (first (output-regions output))))
        (region-prune-groups leaf)))
    (region-ensure-empty-ahead region)
    (apply-layout compositor)
    client))

(defun move-client (client region group &key frame (compositor *compositor*))
  "Move CLIENT to GROUP of REGION, which is what an overview drag does.

The client leaves every group it was in that the destination does not allow: always
when the region changes, and every other group of the destination when it is a
:DESKTOPS region.  FRAME is the frame to drop it into, as ASSIGN-CLIENT takes it.
Returns CLIENT."
  (assign-client :client client :region region :group group :frame frame
                 :compositor compositor))

(defun detach-client (client &optional (compositor *compositor*))
  "Remove CLIENT from every group it is a member of and return CLIENT.

This is what an unmap does to the model: no region, group or frame keeps a slot for a
client that is gone."
  (dolist (slot (client-slots client compositor))
    (workspace-remove-window (second slot) client))
  client)

;;; ---------------------------------------------------------------------------
;;; The overview
;;; ---------------------------------------------------------------------------

(defstruct (overview-entry
             (:constructor make-overview-entry (client region group frame rect displayed)))
  "One client as the overview sees it: where it is, and whether it is on screen.

CLIENT is the surface, REGION/GROUP/FRAME say which slot it occupies, RECT is that
slot's (X Y WIDTH HEIGHT) inside its region, and DISPLAYED is true when the client is
the tab of a selected group.  A member of two tags has two entries with different
RECTs, which is the point: the same client, arranged differently."
  client region group frame rect displayed)

;; A DEFSTRUCT has no per-slot documentation, so the accessors' docstrings are attached here.
(setf (documentation 'make-overview-entry 'function)
      "One client as the overview sees it: (CLIENT REGION GROUP FRAME RECT DISPLAYED)."
      (documentation 'overview-entry-client 'function)
      "The client this entry stands for."
      (documentation 'overview-entry-region 'function)
      "The region whose tree holds the client's group."
      (documentation 'overview-entry-group 'function)
      "The group the client is filed in."
      (documentation 'overview-entry-frame 'function)
      "The frame holding the client's tab."
      (documentation 'overview-entry-rect 'function)
      "The tile's (X Y WIDTH HEIGHT) inside its region."
      (documentation 'overview-entry-displayed 'function)
      "True when the group displays the client, rather than merely holding it.")

(defun overview (&optional (compositor *compositor*))
  "Every client in every group of every region, as a list of OVERVIEW-ENTRY.

The rectangles come from running each group's layout over its region, so a group that
is not selected still reports where its clients would be -- which is why the same
client can appear twice under :TAGS, at two different places, and only one of the two
entries is DISPLAYED.  Empty frames place nothing; OVERVIEW-FRAMES reports those.
Returns the list, in output, region, group and frame order."
  (loop for output in (compositor-outputs compositor)
        append (loop for leaf in (region-leaves (first (output-regions output)))
                     append (loop for group across (region-groups leaf)
                                  append (loop for (frame x y width height)
                                                 in (workspace-frame-rects
                                                     group
                                                     (region-x leaf) (region-y leaf)
                                                     (region-width leaf)
                                                     (region-height leaf))
                                               append (loop for client in (frame-stack frame)
                                                            collect (make-overview-entry
                                                                     client leaf group frame
                                                                     (list x y width height)
                                                                     (and (region-selected-p leaf group)
                                                                          (eq client
                                                                              (frame-shown-client frame))))))))))

(defun overview-frames (&optional (compositor *compositor*))
  "Every frame of every group of every region, as a list of (REGION GROUP FRAME RECT).

Empty frames are included, because an empty frame is where a drag or a launch can put
a client; RECT is where the frame is even though nothing is drawn there."
  (loop for output in (compositor-outputs compositor)
        append (loop for leaf in (region-leaves (first (output-regions output)))
                     append (loop for group across (region-groups leaf)
                                  append (loop for (frame x y width height)
                                                 in (workspace-frame-rects
                                                     group
                                                     (region-x leaf) (region-y leaf)
                                                     (region-width leaf)
                                                     (region-height leaf))
                                               collect (list leaf group frame
                                                             (list x y width height)))))))

(defun overview-select (entry &optional (compositor *compositor*))
  "Show ENTRY's group, focus ENTRY's client and return the client.

This is a click in the overview: the region selects the group, the group focuses the
client's tab, the layout is applied and the keyboard moves there.  The group that was shown
is hidden before the new one appears, because selecting is not showing: a region displays
one group, so leaving the old group's windows visible would put two groups on one region.
An entry whose client has gone is a no-op answered with NIL."
  (let ((client (overview-entry-client entry)))
    (when (live-window-p client)
      (let ((region (overview-entry-region entry))
            (group (overview-entry-group entry)))
        (let ((old (region-selection region)))
          (unless (eq old group)
            (when old (show-workspace old nil))
            (region-select region group)
            (show-workspace group t)))
        (workspace-focus-window group client)
        (setf (focused-output compositor)
              (or (region-output region) (focused-output compositor)))
        (apply-layout compositor)
        (cf:focus-surface compositor client)
        ;; The layout resolved the chrome against the focus stack as it was before the
        ;; keyboard moved, so the frame this click chose would be drawn inactive (D226).
        (sync-decorations compositor)
        client))))

(defun overview-move (entry region &key group frame (compositor *compositor*))
  "Drag ENTRY's client to REGION, GROUP and FRAME, and return it.

GROUP defaults to REGION's selection.  The move is ASSIGN-CLIENT, so a client dragged
from one layout to another leaves the groups it may no longer be in -- the one-display
rule is what makes a drag between a :DESKTOPS region's groups a move and not a copy."
  (move-client (overview-entry-client entry) region
               (or group (region-selection region))
               :frame frame :compositor compositor))

(defun overview-close (entry)
  "Ask ENTRY's client to close, the way its title bar's close button would.

The request goes through XDG-TOPLEVEL.CLOSE; the client decides whether to obey, and
the window leaves its group when it unmaps.  Returns the client, or NIL when it is
already gone."
  (let* ((client (overview-entry-client entry))
         (shell (and client (live-window-p client)
                     (srv:surface-shell-surface client)))
         (toplevel (and shell (srv:xdg-surface-role shell))))
    (when (typep toplevel 'srv:xdg-toplevel)
      (srv:close-toplevel toplevel)
      client)))

;;; ---------------------------------------------------------------------------
;;; Remembered state
;;; ---------------------------------------------------------------------------

(defun compositor-state (compositor)
  "COMPOSITOR's state as a plist the state file can write.

Each output contributes its name and the name of the group its primary region is
showing, so a restart shows the same groups again.  Returns the plist."
  (make-state
   :outputs (loop for output in (compositor-outputs compositor)
                  for workspace = (output-current-workspace output)
                  collect (list (output-name output)
                                (or (and workspace (workspace-name workspace)) "")))))

(defun save-state (&optional (compositor *compositor*) path)
  "Write COMPOSITOR's state to PATH, or to its STATE-FILE, and return the path.

COMPOSITOR defaults to *COMPOSITOR*.  PATH defaults to the compositor's STATE-FILE;
when neither is set, nothing is written and the answer is NIL, which is what a test
session or a session started without a state file wants.  Signals an error when the
write fails; callers that must not stop for a disk problem ignore it."
  (let ((path (or path (and compositor (compositor-state-file compositor)))))
    (when path
      (write-state path (compositor-state compositor)))))

(defun restore-state (&optional (compositor *compositor*) state)
  "Show the groups COMPOSITOR's state file records and return COMPOSITOR.

STATE defaults to the result of reading the compositor's STATE-FILE.  An output whose
recorded group no longer exists keeps the group it has, because a renamed or removed
group is not a reason to refuse to start.  A session start does this only when its
caller asked for it (INITIALIZE-RATTOON's RESTORE-WORKSPACE, the command line's
--restore-workspace), so that a session starts on its first group by default (D218)."
  (let ((state (or state
                   (and compositor
                        (compositor-state-file compositor)
                        (read-state (compositor-state-file compositor))))))
    (when state
      (dolist (output (compositor-outputs compositor))
        (let* ((region (output-primary-region output))
               (name (state-output-workspace state (output-name output)))
               (group (and region name (region-group region name))))
          (when (and group (not (eq group (region-selection region))))
            (show-workspace (region-selection region) nil)
            (region-select region group)
            (show-workspace group t)))))
    compositor))

(defun apply-layout (&optional (compositor *compositor*))
  "Give every region of every output its selected group's layout.

COMPOSITOR defaults to *COMPOSITOR*.  Windows move at once and clients are asked for
their slots' sizes; the frame is requested so the new geometry is drawn even though
no client committed anything.  A region's rectangle is its own, so a split screen has
two of these running with different layouts.  Returns COMPOSITOR."
  (when *animate-layout-changes*
    (cancel-layout-animations compositor))
  (let ((before (and *animate-layout-changes* (capture-visible-frame-rects compositor))))
    (dolist (output (compositor-outputs compositor))
      (dolist (region (region-leaves (first (output-regions output))))
        (region-apply-layout region)))
    (sync-decorations compositor)
    (when before
      (animate-layout-changes compositor before)))
  compositor)

(defun sync-decorations (&optional (compositor *compositor*))
  "Draw the chrome of every visible frame and hide it for a group that is not shown.

Called after a layout, a focus change or a configuration change.  The geometry is the
frame's own; the colours are the active ones for the frame holding the keyboard and the
inactive ones for the rest; and a frame of a hidden group has its nodes hidden with the
group's clients, so switching back finds the chrome where it was.  Each frame's
decoration is resolved from the client it shows, so the rule in force is the shown
tab's.  Requests a frame, because chrome that no client committed is still new pixels.
COMPOSITOR defaults to *COMPOSITOR*.  Returns COMPOSITOR."
  (when compositor
    (let ((scene (cf:compositor-scene compositor))
          (focused (first (cf:compositor-focus-stack compositor)))
          (base (or (compositor-decoration compositor) +plain-decoration+)))
      (dolist (output (compositor-outputs compositor))
        (dolist (region (region-leaves (first (output-regions output))))
          (let ((selection (region-selection region)))
            (dolist (group (coerce (region-groups region) 'list))
              (if (eq group selection)
                  (let ((maximized (find-if #'frame-maximized-p
                                            (append (container-frames
                                                     (workspace-frames group))
                                                    (workspace-floating-frames group)))))
                    (dolist (rect (workspace-frame-rects group
                                                         (region-x region)
                                                         (region-y region)
                                                         (region-width region)
                                                         (region-height region)))
                      (destructuring-bind (frame x y width height) rect
                        (let* ((client (frame-shown-client frame))
                               (decoration (if client
                                               (decoration-for-window client compositor)
                                               base))
                               (old-nodes (frame-decoration-nodes frame))
                               (old-active (and old-nodes (frame-decoration-nodes-active old-nodes)))
                               (old-border-colour
                                 (and old-nodes
                                      (scene:rect-node-color
                                       (frame-decoration-nodes-border old-nodes)))))
                          (setf (frame-decoration frame) decoration)
                          (sync-frame-decoration scene frame x y width height
                                                 :decoration (frame-drawing-decoration frame)
                                                 :active (and client (eq client focused))
                                                 :visible (or (null maximized)
                                                              (eq frame maximized))
                                                 :dim (event-dim compositor :dim-unfocused))
                          (sync-frame-focus-animations compositor frame old-active
                                                       old-border-colour)))))
                  (unless (member group (compositor-transition-groups compositor)
                                  :test #'eq)
                    (dolist (frame (append (container-frames (workspace-frames group))
                                           (workspace-floating-frames group)))
                      (hide-frame-decoration frame))))))))
      (cf:request-frame compositor)))
  compositor)

(defun sync-output-size (&optional (compositor *compositor*))
  "Copy every output's current size and position from the framework, and report a
change.

A nested session's window can be resized by its parent, and the framework updates the
output it resizes while this model's cached layout size stays where it was.  This copies
the geometry to each output, resizes its region tree to match and returns true when
anything changed, so the caller can lay the outputs out again."
  (let ((changed nil))
    (dolist (output (compositor-outputs compositor))
      (let ((headless (output-headless output)))
        (when headless
          (unless (and (= (cf:output-width headless) (output-width output))
                       (= (cf:output-height headless) (output-height output))
                       (= (cf:output-x headless) (output-x output))
                       (= (cf:output-y headless) (output-y output))
                       (= (cf:output-scale headless) (output-scale output)))
            (setf (output-width output) (cf:output-width headless)
                  (output-height output) (cf:output-height headless)
                  (output-x output) (cf:output-x headless)
                  (output-y output) (cf:output-y headless)
                  (output-scale output) (cf:output-scale headless))
            (setf changed t)))))
    (when changed
      ;; The usable area is computed from the output's size, so growing an output
      ;; changes it and the region tree follows here.
      (sync-usable-area compositor)
      (apply-layout compositor))
    changed))

(defun sync-usable-area (&optional (compositor *compositor*))
  "Fit every output's region tree to the area the layer shells' exclusive zones leave.

The tree's root is the usable rectangle, so a bar's zone shrinks the layout instead of
drawing over it, and every placement inside the tree -- tiling, floating, fullscreen --
inherits the answer.  Returns true when an output's area changed, which is when the
caller has to lay out again; an unchanged area costs one comparison."
  (let ((changed nil))
    (dolist (output (compositor-outputs compositor))
      (multiple-value-bind (x y width height)
          (if (output-headless output)
              (cf:layer-usable-area compositor :output (output-headless output))
              (values 0 0 (output-width output) (output-height output)))
        (let ((area (list x y width height)))
          (unless (equal area (output-usable-area output))
            (setf (output-usable-area output) area)
            (dolist (region (output-regions output))
              (region-resize region x y width height))
            (setf changed t)))))
    changed))

(defun set-output-mode (output width height)
  "Make OUTPUT WIDTH by HEIGHT layout coordinates, and the card's mode that size times its
scale; return true when the screen is that size now.

WIDTH and HEIGHT are layout coordinates, which is the space a configuration speaks.  A VT
output asks its connector for exactly (WIDTH x SCALE) by (HEIGHT x SCALE) device pixels and
keeps the size only if the monitor offers that mode: a mode the card does not have leaves
the screen as it was and answers NIL, because naming a mode a monitor cannot show is a
mistake to report rather than a reason to refuse the session.  A headless or nested output
has no connector, so the size is simply the output's.  The model's size, its framework
output and -- through SYNC-OUTPUT-SIZE at the caller -- its region tree follow."
  (let* ((screen (output-screen output))
         (scale (output-scale output))
         ;; A card's mode is whole pixels.  The scale may be fractional, so the
         ;; mode is the layout size times it rounded here, and the layout size
         ;; that comes back from a mode is the ceiling of the division in
         ;; SET-OUTPUT-SCALE -- the two roundings are what make 2560x1440 at 3/2
         ;; and 3840x2160 at 1 the same screen.
         (device-width (round (* width scale)))
         (device-height (round (* height scale))))
    (when (and screen
               (not (vt:set-vt-output-mode screen device-width device-height)))
      (return-from set-output-mode nil))
    (setf (output-width output) width
          (output-height output) height)
    (let ((headless (output-headless output)))
      (when headless
        (cf:resize-output headless width height)))
    t))

(defun layout-size-for-mode (width height scale)
  "Return the layout size a WIDTH by HEIGHT device mode gives at SCALE; two values.

A card's mode is whole device pixels and a layout coordinate may be a fraction of one, so
the mode is divided by the scale and rounded *up*: a screen one device pixel past a whole
multiple still has a layout column for its last pixel, and 3840x2160 at 3/2 is the
2560x1440 desktop a configuration writes.  One answer for every caller, because the
callers that have to ask -- a session starting, a scale being set, a connector coming back
-- are answering the same question, and the one that passed the device size into the
layout space drew a whole session one scale too large (D235)."
  (values (max 1 (ceiling width scale))
          (max 1 (ceiling height scale))))

(defun set-output-scale (output scale)
  "Give OUTPUT SCALE device pixels per layout coordinate; return OUTPUT.

A card's mode is in device pixels, so with a new scale the layout size of a VT output is
its mode over the scale, and that is the size the model and the framework output take.  A
headless or nested output keeps its layout size and draws into a larger or smaller target.
A caller that has also named a mode applies the scale first, so the mode decides the final
size."
  (unless (and (realp scale) (plusp scale))
    (error "SCALE must be a positive number, not ~S" scale))
  (unless (= scale (output-scale output))
    (let ((screen (output-screen output))
          (headless (output-headless output)))
      (setf (output-scale output) scale)
      (when headless
        (cf:set-output-scale headless scale))
      (when screen
        (multiple-value-bind (layout-width layout-height)
            (layout-size-for-mode (vt:vt-output-width screen)
                                  (vt:vt-output-height screen)
                                  scale)
          (setf (output-width output) layout-width
                (output-height output) layout-height)
          (when headless
            (cf:resize-output headless layout-width layout-height))))))
  output)

(defun relayout-outputs (&optional (compositor *compositor*))
  "Place COMPOSITOR's outputs left to right in draw order, and re-fit them; return it.

The first output starts at the origin and each next one begins where the previous ends,
which is where a screen plugged in beside another goes.  The model's position and the
framework output's position are the same number, so a window placed on the second output
is at its own coordinates instead of over the first.  The usable areas, the region trees
and every layout follow from the new positions, and the wl_output and xdg-output events
go out because a client's idea of where the output is has changed."
  (let ((x 0))
    (dolist (output (compositor-outputs compositor))
      (let ((headless (output-headless output)))
        (setf (output-x output) x)
        (when headless
          (setf (cf:output-x headless) x)))
      (incf x (output-width output)))
    (when (compositor-outputs compositor)
      (cf:update-output-events compositor))
    (sync-usable-area compositor)
    (apply-layout compositor)
    compositor))

(defun layer-rule-for (compositor namespace &optional output)
  "The first layer rule of COMPOSITOR matching NAMESPACE on OUTPUT, or NIL.

NAMESPACE is the string the client asked the layer shell for, compared case-sensitively
because namespaces are the client's own protocol identifiers.  A rule's :OUTPUT is a
connector label, or NIL or \"*\" for every output; compare it to the output the surface
is on, so two bars with one namespace can be configured differently.  The first matching
rule wins, as window rules do."
  (when namespace
    (find-if (lambda (rule)
               (and (string= namespace (getf rule :namespace))
                    (let ((wanted (getf rule :output)))
                      (or (null wanted)
                          (string= wanted "*")
                          (and output (string-equal wanted (cf:output-name output)))))))
             (compositor-layer-rules compositor))))

(defun layer-rule-layer (compositor namespace &optional output)
  "The layer a layer rule gives NAMESPACE on OUTPUT, or NIL when no rule names it."
  (let ((rule (layer-rule-for compositor namespace output)))
    (and rule (getf rule :layer))))

(defun layer-rule-output (compositor layer-surface)
  "The output LAYER-SURFACE is on, or NIL when its surface is gone."
  (declare (ignore compositor))
  (let ((surface (srv:zwlr-layer-surface-v1-surface layer-surface)))
    (and surface (cf:surface-output surface))))

(defun model-output-for (compositor headless-output)
  "COMPOSITOR's model output for the framework output HEADLESS-OUTPUT, or NIL."
  (find headless-output (compositor-outputs compositor)
        :key #'output-headless :test #'eq))

(defun output-fullscreen-window-p (compositor output)
  "Whether a visible window on OUTPUT is fullscreen.

OUTPUT is a framework output.  Only the groups a region is showing are looked at: a
fullscreen window in a group nobody can see is not what a bar should hide for.  A window
with no output of its own is on the primary one, so it hides the primary output's
smart-hide bar and no other."
  (let ((model (model-output-for compositor output)))
    (when model
      (dolist (region (region-leaves (first (output-regions model))))
        (let ((group (region-selection region)))
          (when group
            (dolist (window (workspace-windows group))
              (let ((toplevel (window-toplevel window)))
                (when (and toplevel
                           (srv:xdg-toplevel-fullscreen-p toplevel)
                           (srv:surface-mapped-p window)
                           (eq (cf:surface-output window) output))
                  (return-from output-fullscreen-window-p t)))))))))
  nil)

(defmethod cf:effective-layer ((compositor rattoon-compositor)
                               (layer-surface srv:zwlr-layer-surface-v1))
  "The layer a configured rule puts this surface's namespace in, else the client's.

A bar written for one arrangement can then be put where this session wants it -- a
wallpaper forced to the background, a panel to the top -- without patching the client,
and stacking, the usable area and keyboard interactivity all follow the answer.  A rule
that names an output applies only on that output."
  (or (layer-rule-layer compositor
                        (srv:zwlr-layer-surface-v1-namespace layer-surface)
                        (layer-rule-output compositor layer-surface))
      (call-next-method)))

(defmethod cf:effective-exclusive-zone ((compositor rattoon-compositor)
                                        (layer-surface srv:zwlr-layer-surface-v1))
  "The zone this surface reserves, as its rule says and not while it is hidden.

A rule with :EXCLUSIVE NIL draws the surface over the layout rather than beside it -- an
auto-hiding panel's own choice of zone cannot be trusted to describe a session's policy --
and a smart-hidden bar reserves nothing, because the space it would take is the space a
fullscreen window is using."
  (let* ((rule (layer-rule-for compositor
                               (srv:zwlr-layer-surface-v1-namespace layer-surface)
                               (layer-rule-output compositor layer-surface)))
         (hidden (cf:layer-surface-hidden-p compositor layer-surface)))
    (cond
      (hidden 0)
      ((and rule (eq (getf rule :exclusive) :ignore)) 0)
      (t (call-next-method)))))

(defmethod cf:layer-surface-hidden-p ((compositor rattoon-compositor)
                                      (layer-surface srv:zwlr-layer-surface-v1))
  "Whether a smart-hide rule hides this surface: a fullscreen window is on its output.

The rule that says :HIDE T is the compositor's decision, not the client's: the client is
still configured and still owns its buffer, and the bar comes back when fullscreen ends."
  (let* ((output (layer-rule-output compositor layer-surface))
         (rule (layer-rule-for compositor
                               (srv:zwlr-layer-surface-v1-namespace layer-surface)
                               output)))
    (and rule (getf rule :hide) output
         (output-fullscreen-window-p compositor output))))

(defun refresh-layer-layout (&optional (compositor *compositor*))
  "Re-arrange the layers and the area after a policy change, and lay the windows out.

A smart-hide bar appears or disappears with a fullscreen window, and both its pixels and
the space it reserves change together; the layers are arranged, the usable area is
recomputed and the windows are placed again.  Returns COMPOSITOR."
  (when compositor
    (cf:arrange-layer-surfaces compositor)
    (sync-usable-area compositor)
    (apply-layout compositor))
  compositor)

(defmethod cf:usable-area-changed ((compositor rattoon-compositor) output
                                   x y width height)
  "A bar on OUTPUT appeared, grew, shrank or went away: lay that output out again.

The framework calls this from an arrangement, which is the only moment a layer surface's
exclusive zone can change.  X, Y, WIDTH and HEIGHT are the new area; SYNCHRONISE-AREA
reads the same answer and moves the region tree to it.  Returns true when a layout ran."
  (declare (ignore output x y width height))
  (when (sync-usable-area compositor)
    (apply-layout compositor)
    t))

(defun switch-group-by (region step)
  "The group STEP groups after REGION's selection, creating one at the end if needed.

STEP is 1 or -1 and wraps at both ends, so two keys visit every group without a
separate first or last command.  A :DYNAMIC region that is asked to step past a last group
that holds clients grows one instead of wrapping, because the point of a dynamic region
is that the group after the last one exists as soon as it is wanted; stepping past an
empty last group wraps, since the empty group *is* the one that was wanted.  A :FIXED
region always wraps, because its groups were decided when it was made.  Returns the group and selects nothing."
  (let* ((groups (region-groups region))
         (count (length groups))
         (index (or (region-group-index region (region-selection region)) 0))
         (target (mod (+ index step) count)))
    (when (and (= step 1) (= index (1- count)) (= target 0)
               (eq (region-lifecycle region) :dynamic)
               (workspace-windows (region-selection region)))
      (return-from switch-group-by (region-add-group region)))
    (aref groups target)))

(defun switch-workspace (target &key region output (compositor *compositor*))
  "Show TARGET on REGION of COMPOSITOR and return the group.

TARGET is a WORKSPACE, a name or a symbol naming one, a zero-based index into the
region's groups, or :NEXT or :PREVIOUS to step from the group that is shown.  REGION is
a region or the name of one and defaults to the focused region, so (switch-workspace \"code\" :region :left) is a binding that shows the group
called code on the left of a split.  OUTPUT, an output or its name, says which screen the
region is on -- two outputs may both call a side \"main\" -- and with no REGION it means
that output's primary region, so a two-monitor file can put a group on the second screen
without repeating the region's name; with neither, the focused region is the answer.  The
clients of the group being left are hidden, the
new ones are shown and laid out, and the new group's remembered window takes the
keyboard; an empty group clears it.  Signals an error for a name or index that does not
exist, because a binding or a script that asks for group 12 on a nine-group region has
made a mistake worth hearing about."
  (let* ((output (output-designator output compositor))
         (region (or (region-designator region compositor output)
                     (and output (output-primary-region output))
                     (current-region compositor)))
         (group (region-target-group region target)))
    (select-group region group compositor)))

(defun region-target-group (region target)
  "The group of REGION that TARGET names, and an error for one it does not have.

TARGET is a WORKSPACE, a name or a symbol naming one, a zero-based index into the
region's groups, or :NEXT or :PREVIOUS to step one group from the selected one, which
wraps at either end (SWITCH-GROUP-BY).  This is the one place a command turns what a
configuration wrote into a group, so switching to a group and moving a window into one
resolve their arguments the same way.  Returns the WORKSPACE."
  (typecase target
    (workspace target)
    (integer (or (and (<= 0 target (1- (length (region-groups region))))
                      (aref (region-groups region) target))
                 (error "no group at index ~D in ~S" target region)))
    (keyword (ecase target
               (:next (switch-group-by region 1))
               (:previous (switch-group-by region -1))))
    (string (or (region-group region target)
                (error "no group named ~S in ~S" target region)))
    (symbol (or (region-group region (string target))
                (error "no group named ~S in ~S" target region)))))

(defun select-group (region group &optional (compositor *compositor*))
  "Show GROUP on REGION, lay it out, and give its remembered window the keyboard.

The group that was shown is hidden first, so a switch is one arrangement of the screen
rather than two; the state file is written when the session keeps one.  Naming the group
already shown does nothing and is not an error.  Returns GROUP."
  (let ((old (region-selection region)))
    (unless (eq old group)
      ;; A switch that interrupts a crossfade finishes the old one first, so the
      ;; outgoing group is hidden and its nodes are at full opacity before the new
      ;; transition starts.
      (cancel-animation compositor :workspace)
      (let ((animate-p (and old (plusp (compositor-workspace-duration compositor)))))
        ;; A crossfade keeps the outgoing group's nodes visible until the transition
        ;; ends; an instant switch hides them first, as it always did.
        (when (and old (not animate-p)) (show-workspace old nil))
        (when (and old animate-p)
          (setf (compositor-transition-groups compositor)
                (adjoin old (compositor-transition-groups compositor) :test #'eq)))
        (region-select region group)
        (show-workspace group t)
        (apply-layout compositor)
        (let ((focus (or (workspace-focused group)
                         (first (remove nil (workspace-shown-windows group))))))
          (cf:focus-surface compositor (and (live-window-p focus) focus))
          ;; The chrome is resolved from the focus stack, and the layout above ran before
          ;; the keyboard moved: without this the group coming back is drawn entirely
          ;; inactive while its remembered window really has the keys (D226).
          (sync-decorations compositor))
        (when animate-p
          (animate-workspace-transition compositor region old group))
        (when (compositor-state-file compositor)
          (ignore-errors (save-state compositor)))))
    group))

(defun split-region (&key region output (direction :row) (ratio 1/2) grouping layout groups
                          (compositor *compositor*))
  "Split REGION in two, give each side its own groups and return the new tree.

REGION defaults to the focused one, which is what a binding means by splitting the screen
when it names no side.  OUTPUT, an output or its name, says which screen REGION is on,
as SWITCH-WORKSPACE's does, and with no REGION it means that output's primary region.
This is the ultra-wide arrangement: a DWINDLE region on the left, a
FLOATING one on the right, each with its own groups and its own selection.  The new side
copies REGION's group names (empty), or takes GROUPS, GROUPING and LAYOUT when given.  The
focused output's region tree is replaced.  Returns the new tree."
  (let* ((screen (output-designator output compositor))
         (region (or (region-designator region compositor screen)
                     (and screen (output-primary-region screen))
                     (current-region compositor)))
         (output (or (region-output region)
                     (and compositor (focused-output compositor))))
         (tree (first (output-regions output)))
         (new-tree (region-split-area tree
                                      :region region
                                      :direction direction :ratio ratio
                                      :grouping grouping :layout layout
                                      :groups groups)))
    (setf (output-regions output) (list new-tree))
    new-tree))

;;; ---------------------------------------------------------------------------
;;; Focus
;;; ---------------------------------------------------------------------------

(defun region-window-list (region)
  "The clients REGION's selected group holds, live ones first, in layout order."
  (let ((selection (region-selection region)))
    (and selection
         (remove-if-not #'live-window-p (workspace-windows selection)))))

(defun frame-in-direction (group frame direction &key tiled)
  "The frame of GROUP nearest FRAME in DIRECTION, or NIL when nothing is that way.

DIRECTION is :LEFT, :RIGHT, :UP or :DOWN and the rectangles come from the group's own
layout, so the answer follows what is on screen rather than the order the frames were
made in.  Only a frame that lies beyond FRAME along that axis and overlaps it across it
is a neighbour: the window above a stack is the one in the same column, not the tall
master whose middle happens to be nearer.  Of those, the nearest along the axis wins and
among equals the nearest across.  TILED true considers only the frames of the group's
tree, which is what a swap needs: a floating frame has no slot to give.  Returns the
frame, or NIL."
  (let* ((area (workspace-region-rect group))
         (rects (workspace-frame-rects group (first area) (second area)
                                       (third area) (fourth area)))
         (origin (find frame rects :key #'first :test #'eq)))
    (when origin
      (let* ((ox (second origin)) (oy (third origin))
             (ow (fourth origin)) (oh (fifth origin))
             (centre-x (+ ox (floor ow 2)))
             (centre-y (+ oy (floor oh 2)))
             (best nil) (best-along nil) (best-across nil))
        (dolist (entry rects)
          (unless (eq (first entry) frame)
            (when (or (not tiled)
                      (member (first entry) (workspace-tiled-frames group) :test #'eq))
              (let* ((x (second entry)) (y (third entry))
                     (width (fourth entry)) (height (fifth entry))
                     (other-x (+ x (floor width 2)))
                     (other-y (+ y (floor height 2)))
                     (along (ecase direction
                              (:left (- centre-x other-x))
                              (:right (- other-x centre-x))
                              (:up (- centre-y other-y))
                              (:down (- other-y centre-y))))
                     (across (if (member direction '(:left :right))
                                 (abs (- centre-y other-y))
                                 (abs (- centre-x other-x))))
                     (overlaps
                       (if (member direction '(:left :right))
                           (> (min (+ oy oh) (+ y height)) (max oy y))
                           (> (min (+ ox ow) (+ x width)) (max ox x)))))
                (when (and (plusp along) overlaps
                           (or (null best)
                               (< along best-along)
                               (and (= along best-along) (< across best-across))))
                  (setf best (first entry)
                        best-along along
                        best-across across))))))
        best))))

(defun focus-client (group client compositor)
  "Make CLIENT GROUP's shown tab and the keyboard's owner, and return it.

Raises the client with its popups and lays the screen out again, because the focus is
geometry to more than the chrome: the active frame's colours follow the keyboard, and a
layout whose columns are shifted so the focused one starts at the edge -- the scrolling
strip -- moves every window when the focus moves to another column (D247).  The layout
pass ends in SYNC-DECORATIONS, so the chrome follows the same focus the windows did."
  (workspace-focus-window group client)
  (let ((node (scene-node client)))
    (when node (cf:raise-window-with-popups compositor node)))
  (cf:focus-surface compositor client)
  (apply-layout compositor)
  client)

(defun sync-focused-window (&optional (compositor *compositor*))
  "Make the group of the client with the keyboard agree that it is focused; return it.

The model's focused client and the seat's keyboard focus are one fact seen from two
sides.  Every command path keeps them together -- FOCUS-WINDOW and the rest end in
WORKSPACE-NOTE-FOCUS -- but the keyboard also moves where no command runs: the
framework's click-to-focus, follow-the-mouse, and a taskbar's activation all reach
CF:FOCUS-SURFACE directly.  Those three callers call this afterwards, so a key that asks
for \"the focused window\" cannot act on the window that had the keyboard before -- which
is what a maximize did when the window was chosen by a click.

A surface that is not a client of a frame -- a bar, a menu, a lock screen, or a window
that has just mapped -- leaves the model alone, as does a compositor whose seat has no
keyboard focus: a session losing the keys is not a window taking them.  The screen the
client is on becomes the focused output, as it does when a window maps or an overview
tile is chosen, so a key means the screen the person is working on.  Returns the client
now focused, or NIL.

Laying the group out is part of this, because the focus is geometry to a scrolling
strip: its columns are shifted by the focused column's overflow, and the chrome is drawn
from the rectangles that computation gives.  Without the layout the focus change moved a
frame's border and bar to the new offset and left its window at the old one, so a click
between two terminals showed the unfocused terminal inside the focused frame and an empty
frame beside it (D247).  Every other layout is laid out to the rectangles it already had,
which configures no client and moves no window."
  (let* ((seat (and compositor (cf:compositor-seat compositor)))
         (surface (and seat (srv:seat-keyboard-focus seat)))
         (frame (and surface (window-frame surface compositor))))
    (when frame
      (let ((group (frame-workspace frame compositor)))
        (when group
          (workspace-focus-window group surface)
          (let ((region (workspace-region group)))
            (when region
              (setf (focused-output compositor)
                    (or (region-output region) (focused-output compositor)))))
          (apply-layout compositor)
          surface)))))

(defun focus-window (&key (direction :next) (compositor *compositor*))
  "Focus a neighbouring client of the current group and return it.

DIRECTION is :NEXT (the default) or :PREVIOUS, which walks the group's windows in
layout order and wraps at either end, so two keys visit every window without a separate
first or last command; or it is :LEFT, :RIGHT, :UP or :DOWN, which picks the window
whose frame is nearest in that direction on screen, and answers NIL when there is
nothing that way.  A client that is a tab beside the focused one becomes the frame's
shown tab, so the order forms are also how tabs are cycled.  The window is raised with
its popups, takes the keyboard, and a frame is requested.  Returns the focused window, or
NIL when the group has none."
  (let* ((region (current-region compositor))
         (workspace (and region (region-selection region))))
    (when workspace
      (if (member direction '(:left :right :up :down))
          (let* ((current (workspace-focused workspace))
                 (frame (and current (workspace-frame-of workspace current)))
                 (other (and frame (frame-in-direction workspace frame direction)))
                 (target (and other (or (frame-shown-client other)
                                        (first (frame-stack other))))))
            (and target (focus-client workspace target compositor)))
          (let ((windows (region-window-list region)))
            (when windows
              (let* ((current (workspace-focused workspace))
                     (index (or (position current windows :test #'eq) 0))
                     (step (ecase direction (:next 1) (:previous -1)))
                     (target (nth (mod (+ index step) (length windows)) windows)))
                (focus-client workspace target compositor))))))))

(defun focus-next-window (&optional (compositor *compositor*))
  "Focus the next window of the current group and return it.

COMPOSITOR defaults to *COMPOSITOR*.  This is the command a binding calls; it is the
same path as FOCUS-WINDOW with :DIRECTION :NEXT."
  (focus-window :direction :next :compositor compositor))

(defun focus-previous-window (&optional (compositor *compositor*))
  "Focus the previous window of the current group and return it.

COMPOSITOR defaults to *COMPOSITOR*.  This is the command a binding calls; it is the
same path as FOCUS-WINDOW with :DIRECTION :PREVIOUS."
  (focus-window :direction :previous :compositor compositor))

(defun move-window (&key (direction :left) (compositor *compositor*))
  "Swap the focused window's frame with the neighbouring frame in DIRECTION; return it.

DIRECTION is :LEFT, :RIGHT, :UP or :DOWN.  Only the tiled frames of the current group
take part: a floating frame has no slot in the tree to exchange -- MOVE-FLOATING moves
one by pixels -- and a window that is minimized or in the scratchpad is in no frame at
all.  The two frames trade places, so tabs and a maximized state travel with the window,
and the keyboard stays where it was, so pressing the key again moves the same window
further.  Returns the window, or NIL when there was nothing that way to swap with."
  (let* ((region (current-region compositor))
         (group (and region (region-selection region)))
         (window (and group (workspace-focused group)))
         (frame (and window (workspace-frame-of group window))))
    (when (and frame (member frame (workspace-tiled-frames group) :test #'eq))
      (let ((other (frame-in-direction group frame direction :tiled t)))
        (when other
          (setf (workspace-frames group)
                (container-swap-frames (workspace-frames group) frame other))
          (apply-layout compositor)
          window)))))

(defun consume-frame (&key group (compositor *compositor*))
  "Move the focused frame into the column before it, in a scrolling group.

GROUP is a group, its name, or NIL for the focused region's group, and the frame that
moves is the one holding the focused client.  The screen is laid out again and the frame
is returned, or NIL when the frame is already in the first column (there is nothing to
consume into) or the group's layout is not scrolling.  Expelling is the other direction;
together they are how a stack of windows becomes a row of columns and back."
  (let ((group (or (group-designator group compositor)
                   (current-workspace compositor))))
    (when (and group (typep (workspace-effective-layout group) 'scrolling))
      (let ((frame (scrolling-consume-frame group)))
        (when frame
          (apply-layout compositor))
        frame))))

(defun expel-frame (&key group (compositor *compositor*))
  "Give the focused frame a column of its own, after its column, in a scrolling group.

GROUP is a group, its name, or NIL for the focused region's group.  The focused client's
frame leaves its column and becomes the next one, so a stack walks out to the right; a
frame already alone in its column is left alone and NIL is returned.  The screen is laid
out again and the frame is returned, or NIL when nothing moved."
  (let ((group (or (group-designator group compositor)
                   (current-workspace compositor))))
    (when (and group (typep (workspace-effective-layout group) 'scrolling))
      (let ((frame (scrolling-expel-frame group)))
        (when frame
          (apply-layout compositor))
        frame))))

(defun resize-column (delta &key group (compositor *compositor*))
  "Widen (positive DELTA pixels) or narrow GROUP's scrolling columns.

GROUP is a group, the name of one, or NIL for the focused region's group.  The width is
stored as the group's own :COLUMN-WIDTH setting, so the other groups of the region keep
theirs (D148); the value is clamped by ADJUST-COLUMN-WIDTH, which this is the
binding-shaped name for -- a key passes a delta and the focused group, not a group and a
delta.  Returns the new width."
  (adjust-column-width (or (group-designator group compositor)
                           (current-workspace compositor))
                       delta))

(defun adjust-master-ratio (delta &key group (compositor *compositor*))
  "Change the master share of GROUP's region by DELTA and return the new ratio.

GROUP is a group, the name of one, or NIL for the focused region's group.  The ratio is
stored as the group's own :MASTER-RATIO setting (D152), so a binding that widens the
master column in one group leaves the others alone.  It is clamped to 0.1 to 0.9, the
range a master-and-stack layout accepts, and takes effect on the next layout, which a
command that has just run is about to do.  Returns the new ratio."
  (let* ((group (or (group-designator group compositor)
                    (current-workspace compositor)))
         (layout (workspace-effective-layout group))
         (current (or (workspace-layout-setting group :master-ratio)
                      (and (typep layout 'master-stack) (master-ratio layout))
                      0.55))
         (new (coerce (max 0.1 (min 0.9 (+ current delta))) 'single-float)))
    (setf (workspace-layout-setting group :master-ratio) new)
    (apply-layout compositor)
    new))

(defun rotate-frame (&key (direction :next) (compositor *compositor*))
  "Show the next or previous tab of the focused client's frame and return the client.

DIRECTION is :NEXT or :PREVIOUS.  A frame with one client rotates to itself, so the
command is a no-op there rather than an error.  Returns NIL when the focused region
has no focused client."
  (let* ((region (current-region compositor))
         (workspace (and region (region-selection region)))
         (client (and workspace (workspace-focused workspace))))
    (when (and client workspace)
      (let ((shown (workspace-rotate-frame workspace :direction direction)))
        (when shown
          (cf:focus-surface compositor (and (live-window-p shown) shown))
          (apply-layout compositor)
          shown)))))

(defun quit (&optional (compositor *compositor*))
  "Ask COMPOSITOR to stop at the end of the current cycle.

COMPOSITOR defaults to *COMPOSITOR*.  Returns true: the stop is a request queued for
the reactor, not a synchronous teardown, so the loop unwinds through the same path a
signal takes."
  (when compositor
    (cf:stop-compositor compositor))
  t)

;;; ---------------------------------------------------------------------------
;;; Keys
;;; ---------------------------------------------------------------------------

(defun install-keybindings (compositor)
  "Install rattoon's default bindings and return COMPOSITOR.

Alt+Escape stops the compositor.  Alt+j and Alt+k focus the next and previous window.
Alt along with a digit from 1 to 9 shows that group.  The group bindings stop at the
number of groups the focused region actually has, so a key that would name a group
nobody created is never bound.  Alt+Tab is left to the framework's window switcher;
the tab command (ROTATE-FRAME) is a function a configuration binds, not a default,
because which frames are tabbed is a user's structure and not a policy this file can
guess."
  (cf:add-keybinding compositor "Escape"
                     (lambda () (cf:stop-compositor compositor))
                     :modifiers input:+modifier-mod1+
                     :description "quit")
  (cf:add-keybinding compositor "j"
                     (lambda () (focus-window :direction :next :compositor compositor))
                     :modifiers input:+modifier-mod1+
                     :description "focus next window")
  (cf:add-keybinding compositor "k"
                     (lambda () (focus-window :direction :previous :compositor compositor))
                     :modifiers input:+modifier-mod1+
                     :description "focus previous window")
  ;; Maximize is a frame's state and minimize takes a window out of the arrangement;
  ;; both need a default way in and out, because a key that hides a window with no key
  ;; to bring it back is worse than no key at all.
  (cf:add-keybinding compositor "m"
                     (lambda () (toggle-maximized-window compositor))
                     :modifiers input:+modifier-mod4+
                     :description "maximize or restore the frame")
  (cf:add-keybinding compositor "n"
                     (lambda () (minimize-focused-window compositor))
                     :modifiers input:+modifier-mod4+
                     :description "minimize the focused window")
  (cf:add-keybinding compositor "n"
                     (lambda () (unminimize-window :compositor compositor))
                     :modifiers (logior input:+modifier-mod4+ input:+modifier-shift+)
                     :description "bring back the last minimized window")
  ;; Closing asks and killing ends the connection; the second is on a chord of its own
  ;; because it takes every window the client owns, not only the one that was focused.
  (cf:add-keybinding compositor "q"
                     (lambda () (close-window :compositor compositor))
                     :modifiers (logior input:+modifier-mod4+ input:+modifier-shift+)
                     :description "close the focused window")
  (cf:add-keybinding compositor "x"
                     (lambda () (kill-window :compositor compositor))
                     :modifiers (logior input:+modifier-mod4+ input:+modifier-shift+)
                     :description "kill the focused window's client")
  (cf:add-keybinding compositor "minus"
                     (lambda () (scratchpad-toggle compositor))
                     :modifiers input:+modifier-mod4+
                     :description "show or hide the scratchpad")
  (cf:add-keybinding compositor "minus"
                     (lambda () (move-window-to-scratchpad compositor))
                     :modifiers (logior input:+modifier-mod4+ input:+modifier-shift+)
                     :description "move the focused window to the scratchpad")
  (loop for index below (length (region-groups (current-region compositor)))
        for key = (format nil "~D" (1+ index))
        do (let ((index index))
             (cf:add-keybinding compositor key
                                (lambda ()
                                  (switch-workspace index :compositor compositor))
                                :modifiers input:+modifier-mod1+
                                :description (format nil "group ~D" (1+ index)))))
  compositor)

;;; ---------------------------------------------------------------------------
;;; The loop
;;; ---------------------------------------------------------------------------

(defun prune-workspaces (&optional (compositor *compositor*))
  "Drop clients that have been destroyed or unmapped from every group.

The framework prunes its scene during the render pass, so a closed window is gone from
the draw list but still in the group that placed it.  This is the matching half: a
group that remembered a dead surface would keep a slot for it, and the layout would
leave a hole where a window used to be.  Every region's every group is checked,
because a :TAGS client may be in several at once.  Returns true when something was
removed."
  (let ((removed nil))
    (dolist (output (compositor-outputs compositor))
      (dolist (region (region-leaves (first (output-regions output))))
        (dolist (workspace (coerce (region-groups region) 'list))
          (dolist (window (copy-list (workspace-windows workspace)))
            (unless (or (live-window-p window) (awaiting-first-frame-p window))
              (workspace-remove-window workspace window)
              (setf removed t)))
          (dolist (window (copy-list (workspace-minimized workspace)))
            (unless (or (live-window-p window) (awaiting-first-frame-p window))
              (setf (workspace-minimized workspace)
                    (remove window (workspace-minimized workspace) :test #'eq)
                    removed t))))
        (when (plusp (region-prune-groups region))
          (setf removed t))))
    ;; A scratchpad window is in no group, so the loop above never sees it; a closed one
    ;; would otherwise stay on the list and be offered again.
    (let ((alive (remove-if-not #'live-window-p (compositor-scratchpad compositor))))
      (unless (= (length alive) (length (compositor-scratchpad compositor)))
        (setf (compositor-scratchpad compositor) alive
              removed t)))
    (prune-dialog-shades compositor)
    removed))

;;; ---------------------------------------------------------------------------
;;; The framework's placement question
;;; ---------------------------------------------------------------------------

(defmethod cf:initial-window-size ((compositor rattoon-compositor) surface)
  "The size SURFACE's window is about to be given, so its first buffer is that size.

The window is placed here, before the client has drawn: ON-NEW-TOPLEVEL puts it in a frame
and the layout asks its client for the slot's content size, so the pending configure *is*
the answer -- the same number the window would be resized to one round trip later (D246).
Placing it first is what makes this the truth rather than a prediction; answering it is
what makes a terminal appear once, at its slot, instead of at 1011x663 and then at its
slot.

The size is read from the configure rather than recomputed from the frame: a frame's
content rectangle is the decoration's answer and the configure is what the client was
told, and a second derivation here would be a second truth about the same number.
Answers NIL -- \"no opinion\", so the client chooses and the window is placed when it maps
-- for a window that has no toplevel and for one the layout did not place."
  (when (null (cf:surface-scene-node surface))
    (cf:ensure-scene-node compositor surface))
  (let ((toplevel (window-toplevel surface)))
    (when toplevel
      (srv:toplevel-wanted-size toplevel))))

(defmethod cf:on-new-toplevel ((compositor rattoon-compositor) surface)
  "Put a newly mapped window where the configuration's rules say, or in the current region.

With no matching rule the window joins the frame the current region's selected group is
set up to fill -- an empty frame the user focused, or a new one by the layout's rule --
is raised and takes the keyboard.  A window that maps while its group is hidden is
placed by that group when it is next shown.  A matching rule may name another region,
group, layout or floating placement (PLACE-NEW-WINDOW).  Returns its scene node."
  (let ((node (call-next-method)))
    ;; The window belongs to the output the framework put it on -- the one under the
    ;; pointer -- so that is the output whose region it joins and whose layout arranges
    ;; it.  A rule may still name another output or region, and does.
    (let ((output (and (cf:surface-output surface)
                       (find (cf:surface-output surface) (compositor-outputs compositor)
                             :key #'output-headless))))
      (when output (setf (focused-output compositor) output)))
    (when (current-region compositor)
      ;; Raised first: placement syncs the frame's chrome, and the border is drawn above
      ;; the client, so a raise afterwards would leave the border behind it.
      (let ((shown (scene-node surface)))
        (when shown (cf:raise-window-with-popups compositor shown)))
      (place-new-window compositor surface)
      (let ((shown (scene-node surface)))
        (when shown (setf (scene:node-visible-p shown) t)))
      (maybe-animate-window-open compositor surface)
      (attach-dialog-shade compositor surface)
      (cf:request-frame compositor))
    node))

(defmethod srv:toplevel-decoration-mode-answer ((surface cf:cf-surface) toplevel requested)
  "Answer a decoration negotiation from COMPOSITOR's session, not from the request.

A session whose decoration section says :CLIENT-SIDE expects its clients to draw their own
chrome, so every window is told :CLIENT-SIDE whatever it asked for -- the protocol allows
the compositor to answer something else, and a client that asked for server-side
decorations and was answered client-side draws them, because every toolkit that asks also
knows how.  Otherwise the default applies: agree with the client.  Returns the mode to
configure."
  (declare (ignore toplevel))
  (let ((compositor (cf:surface-compositor surface)))
    (if (and compositor (compositor-client-side-decorations compositor))
        :client-side
        (call-next-method))))

(defun answer-decoration-modes (compositor)
  "Configure every negotiated decoration again from COMPOSITOR's current policy.

Applying a configuration that changes the session's decoration expectation has to reach
the windows already on screen: their clients negotiated once, and a client keeps drawing
what it was told.  Each decoration is answered through the same policy the protocol asks,
which also lays its frame out again, so a window that gains or loses the compositor's bar
gets the row back or gives it up.  Returns how many windows were answered."
  (let ((answered 0))
    (dolist (surface (cf:compositor-surfaces compositor))
      (let* ((shell (srv:surface-shell-surface surface))
             (toplevel (and shell (srv:xdg-surface-role shell))))
        (when (typep toplevel 'srv:xdg-toplevel)
          (let ((decoration (srv:xdg-toplevel-decoration toplevel)))
            (when (and decoration (not (srv:resource-destroyed-p decoration)))
              (srv:configure-decoration
               decoration
               (srv:toplevel-decoration-mode-answer
                surface toplevel (srv:xdg-toplevel-decoration-mode toplevel)))
              (incf answered))))))
    answered))

(defmethod srv:toplevel-decoration-mode-changed ((surface cf:cf-surface) toplevel mode)
  "A client has asked for server-side or client-side decorations: lay the frame out again.

The bar the frame draws and the rectangle its client occupies both depend on the answer,
so the screen is laid out again rather than only redrawn: a client that switches to its
own header bar gains the row the compositor's bar was using, and a client that switches
back loses it.  The client sees the new size in the configure that layout sends.  TOPLEVEL
and MODE describe what changed; the window is what identifies the frame."
  (declare (ignore toplevel mode))
  (prog1 (call-next-method)
    (let ((compositor *compositor*))
      (when compositor
        (let ((frame (window-frame surface compositor)))
          (when frame
            (setf (frame-decoration frame) (decoration-for-window surface compositor))
            (apply-layout compositor)))))))

(defmethod cf:on-surface-commit ((compositor rattoon-compositor) surface)
  "Redraw the bar of SURFACE's frame, and put the window back if its geometry moved.

A title or an application id is set on the toplevel and arrives with a commit, and the
bar is the thing that says it.  A client's window geometry can arrive with a commit too,
and the node was placed from the geometry the client had then, so the position is
reconciled with the frame's content origin as well.  Only the window's own frame is
drawn again; whether the rest of the screen changed is the scene's diff to decide.

A window's first mapped commit is also where the framework gives the newly mapped window
the keyboard when its role asks for it, and that is a focus change no command makes: the
group's model and the chrome follow it here, so the frame the keyboard has just entered
wears the active colours and, in a scrolling strip, the columns are laid out around it
(D247).  Returns the framework's answer."
  (let* ((seat (cf:compositor-seat compositor))
         (keyboard (and seat (srv:seat-keyboard-focus seat)))
         (front (first (cf:compositor-focus-stack compositor)))
         (result (call-next-method))
         (frame (window-frame surface compositor))
         (group (and frame (frame-workspace frame compositor)))
         (nodes (and frame (frame-decoration-nodes frame)))
         (drawn-active (and nodes (frame-decoration-nodes-active nodes))))
    (when frame
      ;; An in-flight layout animation owns the frame's geometry; re-syncing it to
      ;; the layout's final rectangle on every client commit would jump the window
      ;; for one refresh in the middle of the motion.  The client's window-geometry
      ;; clip is not part of that motion: the commit answering the resize configure
      ;; carries the new geometry, and the node must follow it or the wider buffer is
      ;; clipped to the old width for good after the animation ends (D254).
      (if (find-if (lambda (animation)
                     (equal (slot-value animation 'key)
                            (list :layout-frame frame)))
                   (compositor-animations compositor))
          (sync-window-geometry-clip surface frame)
          (progn
            (resync-frame-decoration frame)
            (resync-window-position surface frame compositor)))
      ;; The commit is the client's answer to the last configure, and it is the only
      ;; moment the two sizes can be compared.  A client that has not taken the size
      ;; is asked once more (RETRY-TOPLEVEL-SIZE says why, and what bounds it).
      (retry-toplevel-size surface frame)
      (maybe-animate-window-open compositor surface))
    ;; A window that maps takes the keyboard inside SURFACE-COMMITTED, before this
    ;; method runs, and that is a focus change no command makes: the group's model and
    ;; the chrome follow it here -- the newly mapped window's frame wears the active
    ;; colours and, in a scrolling strip, the columns are laid out around the focus
    ;; (D247).  A commit that leaves everything in step costs nothing: the chrome's
    ;; recorded ACTIVE and the focus stack's front already agree.
    (when (and frame (eq keyboard surface)
               (or (not (and group (eq (workspace-focused group) surface)))
                   (not (eq (eq surface front) (and drawn-active t)))))
      (sync-focused-window compositor)
      (apply-layout compositor))
    result))

;;; ---------------------------------------------------------------------------
;;; Configuring outputs, rules and region trees
;;; ---------------------------------------------------------------------------
;;
;; These setters change the running compositor.  A screen's size, a window rule and a
;; layer rule are values on the compositor or the output; installing a region tree
;; replaces the tree and moves the clients that were in the old one by group name.

(defun apply-output-settings-to (compositor output options)
  "Give OUTPUT the mode, scale and adaptive-sync OPTIONS name; return true when changed.

A mode is the size in layout coordinates and the scale how many device pixels each of
them is, so a 4K panel at scale 2 asks for the 1920x1080 layout on its own 3840x2160
mode.  A mode the card does not offer is logged and the screen keeps the one it has.
ADAPTIVE-SYNC turns variable refresh on or off through the framework output's
backend hook; a card that cannot program it leaves the screen alone and says so."
  (let ((changed nil)
        (scale (getf options :scale))
        (mode (getf options :mode))
        (adaptive (if (member :adaptive-sync options) (getf options :adaptive-sync)
                      (if (member :adaptive-sync-p options)
                          (getf options :adaptive-sync-p)
                          :unset))))
    (when (and scale (/= scale (output-scale output)))
      (set-output-scale output scale)
      (setf changed t))
    (when (and mode
               (not (set-output-mode output (getf mode :width) (getf mode :height))))
      (srv:log-message
       :warn "config: ~A offers no ~Dx~D mode; the screen keeps the one it has"
       (output-name output) (getf mode :width) (getf mode :height)))
    (when mode
      (setf changed t))
    (when (and (not (eq adaptive :unset))
               (not (eq (and adaptive t)
                        (and (output-headless output)
                             (cf:output-adaptive-sync-p (output-headless output))))))
      (when (output-headless output)
        (cf:set-output-adaptive-sync (output-headless output) (and adaptive t)))
      (setf changed t))
    (when changed
      (sync-output-size compositor)
      (relayout-outputs compositor))
    changed))

(defun configure-output (name &rest options)
  "Set the screen called NAME's options, such as its mode and scale.

    (configure-output \"eDP-1\" :mode \"1920x1200\" :scale 1)
    (configure-output \"HDMI-A-1\" :scale 3/2)

MODE may be a string such as \"1920x1200\" or a list such as (1920 1200).  SCALE may be
fractional (3/2, 1.5, or a string of either), which is how a 4K panel gets a 2560x1440
layout: :mode is then the layout size, and the card's mode is what that multiplies out
to.  :ADAPTIVE-SYNC t turns variable refresh on for that screen and NIL turns it off.
Regions for this output pass :output NAME to DEFINE-REGION.  The settings are
remembered for a screen with that name that appears later."
  (let* ((compositor (config-compositor))
         (name (config-name-string name :downcase t))
         (options (copy-list options))
         (mode (getf options :mode))
         (scale (getf options :scale)))
    (when (or (member :adaptive-sync options)
              (member :adaptive-sync-p options))
      (let ((value (if (member :adaptive-sync options)
                       (getf options :adaptive-sync)
                       (getf options :adaptive-sync-p))))
        (remf options :adaptive-sync-p)
        (setf (getf options :adaptive-sync) (and value t))))
    (when mode
      (let ((size (parse-size-value mode)))
        (unless size
          (error "~S is not an output mode; write WIDTHxHEIGHT or (WIDTH HEIGHT)" mode))
        (setf (getf options :mode)
              (list :width (first size) :height (second size)))))
    (when scale
      (let ((parsed (parse-scale-value scale)))
        (unless parsed
          (error "~S is not a scale; write a positive number such as 2, 3/2 or 1.5"
                 scale))
        (setf (getf options :scale) parsed)))
    (let ((previous (cdr (assoc name (compositor-configured-outputs compositor)
                                :test #'string-equal))))
      (setf (compositor-configured-outputs compositor)
            (acons name (plist-merged previous options)
                   (remove name (compositor-configured-outputs compositor)
                           :key #'car :test #'string-equal))))
    (let ((output (output-named name compositor)))
      (when output
        (apply-output-settings-to compositor output
                                  (cdr (assoc name (compositor-configured-outputs
                                                    compositor)
                                              :test #'string-equal)))))
    options))

(defun config-decoration-plist (plist)
  "PLIST with a colour written as a string converted to the renderer's value."
  (loop for (key value) on plist by #'cddr
        append (list key
                     (if (and (stringp value) (plusp (length value))
                              (char= (char value 0) #\#))
                         (or (parse-colour value) value)
                         value))))

(defun add-window-rule (&rest options)
  "Add a rule for the windows it names, and return the rule.

OPTIONS take :app-id, :title, :output, :region, :workspace, :float, :size, :reapply,
:decoration (a plist of chrome overrides) and :layout (a layout name, or a list whose
first element is one); every other key is a layout option.  Rules are tried in the
order they were added, so a specific rule belongs above a general one.  A rule with
:reapply t moves the windows it already matches now.

    (add-window-rule :app-id \"firefox\" :workspace \"2\")
    (add-window-rule :title \"Picture-in-Picture\" :float t :size '(640 360))"
  (let* ((compositor (config-compositor))
         (layout-options
           (plist-without-keys options
                               '(:app-id :title :output :region :workspace :float
                                 :size :reapply :decoration :layout :opacity)))
         (spec (config-layout-spec (getf options :layout) layout-options))
         (rule (copy-list options))
         (size (getf rule :size))
         (decoration (getf rule :decoration)))
    (when size
      (setf (getf rule :size) (or (parse-size-value size) size)))
    (when decoration
      (setf (getf rule :decoration) (config-decoration-plist decoration)))
    (when spec
      (setf (getf rule :spec) spec))
    (setf (compositor-rules compositor)
          (append (compositor-rules compositor) (list rule)))
    (reapply-window-rules compositor)
    rule))

(defun add-layer-rule (&rest options)
  "Add a rule for a layer surface's namespace, and return the rule.

OPTIONS are :namespace, :layer (:background, :bottom, :top or :overlay), :output,
:exclusive and :hide.  The first matching rule wins, as a window rule does."
  (let ((compositor (config-compositor))
        (rule (copy-list options)))
    (setf (compositor-layer-rules compositor)
          (append (compositor-layer-rules compositor) (list rule)))
    (cf:arrange-layer-surfaces compositor)
    (refresh-layer-layout compositor)
    rule))

(defun reapply-window-rules (&optional (compositor *compositor*))
  "Move existing windows where a rule with :reapply t says they belong.

A rule is about where a new window goes, which is why adding one does not move the
windows already on screen; :reapply is the exception the file asks for.  Minimized and
hidden windows are not in a group's window list and are left where they are.  Returns
how many windows were moved."
  (let ((moved 0)
        (windows '()))
    (dolist (output (compositor-outputs compositor))
      (dolist (leaf (region-leaves (first (output-regions output))))
        (dolist (group (coerce (region-groups leaf) 'list))
          (dolist (window (workspace-windows group))
            (pushnew window windows :test #'eq)))))
    (dolist (window windows)
      (let ((rule (matching-rule window compositor)))
        (when (and rule (getf rule :reapply))
          (multiple-value-bind (region group) (rule-destination compositor rule)
            (when (and region group)
              (let ((spec (getf rule :spec)))
                (when spec
                  (setf (workspace-layout group)
                        (layout-from-spec spec :compositor compositor))))
              (assign-client :client window :region region :group group
                             :float (getf rule :float) :focus nil
                             :compositor compositor)
              ;; A rule that asks for a float and lands on a window that is already
              ;; tiled: ASSIGN-CLIENT leaves it in the tile it was in, because a
              ;; window that is new to the group is a different case from one that
              ;; has been arranged in it (WORKSPACE-ADD-WINDOW).  :reapply is the
              ;; file saying "do it to this window too", so the window leaves the
              ;; tile here, before :size measures the frame it will get.
              (when (getf rule :float)
                (workspace-float-window group window))
              (when (getf rule :size)
                (size-floating-window window (getf rule :size) compositor))
              (incf moved))))))
    moved))

(defun region-tree-clients (node)
  "Every client of every group of NODE, as (CLIENT REGION-NAME GROUP-NAME)."
  (loop for leaf in (region-leaves node)
        append (loop for group across (region-groups leaf)
                     append (loop for client in (workspace-windows group)
                                  collect (list client (region-name leaf)
                                                (workspace-name group))))))

(defun install-region-tree-object (compositor output tree)
  "Give OUTPUT TREE, moving the clients of the old tree by group name.

A client that was in the old tree moves to the group of the same name in the region of
the same name, or to the primary region's selected group when there is no such group;
nothing is closed.  Returns TREE."
  (let* ((old (first (output-regions output)))
         (clients (and old (region-tree-clients old))))
    (when old
      (dolist (leaf (region-leaves old))
        (dolist (group (coerce (region-groups leaf) 'list))
          (dolist (frame (append (container-frames (workspace-frames group))
                                 (workspace-floating-frames group)))
            (remove-frame-decoration frame)))))
    (setf (output-regions output) (list tree))
    (dolist (leaf (region-leaves tree))
      (setf (region-output leaf) output))
    (dolist (move clients)
      (destructuring-bind (client region-name group-name) move
        (let* ((leaf (or (and region-name
                              (find region-name (region-leaves tree)
                                    :key #'region-name :test #'string-equal))
                         (output-primary-region output)))
               (group (or (and leaf (region-group leaf group-name))
                          (and leaf (region-selection leaf)))))
          (when group
            (assign-client :client client :region leaf :group group
                           :focus nil :compositor compositor)))))
    tree))

(defun install-output-region-tree (compositor output)
  "Give OUTPUT the region tree the configuration describes for it, and return it.

An output-specific description wins; otherwise the description for every output
applies.  With no description at all the output keeps a one-region screen with the
groups it already had, which is what a session with no configuration and a screen
plugged into a file that does not name it both get."
  (let* ((name (string-downcase (output-name output)))
         (regions (or (config-region-descriptions compositor name)
                      (config-region-descriptions compositor nil)))
         (split (or (config-region-split compositor name)
                    (config-region-split compositor nil)))
         (tree (cond
                 ((and split regions)
                  (make-region-tree split regions output compositor))
                 (regions
                  (region-from-description (first regions) output compositor))
                 (t (default-region-tree-for-output output)))))
    (install-region-tree-object compositor output tree)
    (apply-output-settings-to
     compositor output
     (or (cdr (assoc name (compositor-configured-outputs compositor)
                     :test #'string-equal))
         '()))
    (apply-layout compositor)
    (sync-usable-area compositor)
    tree))
