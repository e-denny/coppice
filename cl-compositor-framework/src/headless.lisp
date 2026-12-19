;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The headless backend: a compositor that needs no display, no privileges and no
;;;; hardware (docs/memory-and-rendering.md §8.1).
;;;;
;;;; It owns an in-memory target the size of the output, a list of mapped surfaces in
;;;; commit order, a scene, a seat, the globals a client binds, and a frame clock.  The
;;;; clock is an idle callback: a commit or a pointer motion marks the compositor dirty
;;;; and one render happens at the end of that reactor cycle, which is the presented
;;;; moment for frame callbacks.  A real output clock (a timer or vblank) replaces the
;;;; idle without changing the renderer or the surfaces.
;;;;
;;;; A frame repaints its damage and nothing else: the difference between two draw
;;;; lists plus the damage clients reported, with the background painted only where no
;;;; opaque item covers it.  Readback (FRAME-PIXEL, FRAME-OCTETS, WRITE-FRAME-PNG) and
;;;; the INJECT-* entry points stand in for a screen and for an input device, which is
;;;; what makes a session reproducible and a frame comparable pixel by pixel.

(in-package #:cf.backend.headless)

;;; ---------------------------------------------------------------------------
;;; A compositor, not just a backend
;;; ---------------------------------------------------------------------------
;;
;; A backend in the wlroots sense only provides the output; something has to own the
;; display, the globals and the frame loop, and here that something is
;; HEADLESS-COMPOSITOR.  It stays deliberately small: the scene, the seat and the
;; input translation live in their own modules, and this file wires them together.

(defclass cf-surface (srv:surface)
  ;; Whether wl_surface.enter has been sent to this surface's client yet, and for
  ;; which outputs.  A surface can be on more than one output, so the answer is a
  ;; list of HEADLESS-OUTPUT states rather than a flag.
  ((entered-outputs :initform nil :accessor surface-entered-outputs)
   ;; The one output this surface belongs to: where a window is placed, what scale
   ;; it is drawn at, and whose exclusive zones its frame must fit into.  NIL until
   ;; it maps, and for a roleless surface that is only ever drawn where its attach
   ;; offset says.
   (output :initform nil :accessor surface-output-state)
   ;; The scene node this surface is drawn and hit-tested through, once it maps.
   ;; NIL before the first mapped commit and after the surface is forgotten.
   (scene-node :initform nil :accessor surface-scene-node)
   ;; Whether this surface has ever been on the screen, i.e. committed a buffer and
   ;; mapped.  A window is placed *before* that, at the commit that asks for a size,
   ;; so "has a node" and "has mapped" are two different questions now (D246): this
   ;; one is what tells a window that has not drawn yet from a window that has gone.
   (ever-mapped-p :initform nil :accessor surface-ever-mapped-p)
   ;; Whether a client ever named this surface as its pointer's image.  Once set it
   ;; stays set: the protocol cannot give the surface another role, and drawing it
   ;; would put a cursor image at the output's origin.
   (pointer-image-p :initform nil :accessor surface-pointer-image-p)
   ;; The damage this surface has reported since a frame last painted it, in
   ;; surface-local coordinates.  Accumulated at every commit and cleared by the
   ;; frame that drew those pixels: it is the *content* half of a frame's damage,
   ;; the geometry half being the difference between two draw lists.
   (damage-since-frame :initform nil :accessor surface-content-damage)
   ;; Where a fullscreen window sat before it took the screen, so leaving
   ;; fullscreen puts a cascaded window back instead of at the origin.  NIL when
   ;; the window is not fullscreen.
   (fullscreen-origin :initform nil :accessor surface-fullscreen-origin))
  (:documentation
   "A server surface plus the state this backend keeps about it.

The slots are all internal bookkeeping: the scene node it is drawn and hit-tested
through, whether it has ever mapped, the content damage it has reported since the last
frame, whether it was ever named as a client's pointer image, and where a fullscreen
window sat before it took the screen.  A compositor reads them through
SURFACE-SCENE-NODE, SURFACE-EVER-MAPPED-P, SURFACE-CONTENT-DAMAGE and
SURFACE-POINTER-IMAGE-P."))

(defmethod srv:surface-damage-since-frame ((surface cf-surface))
  (surface-content-damage surface))

(defmethod (setf srv:surface-damage-since-frame) (damage (surface cf-surface))
  (setf (surface-content-damage surface) damage))

(defclass cf-compositor (srv:compositor)
  ((headless :initarg :headless :initform nil :accessor cf-compositor-headless))
  (:documentation
   "The per-client wl_compositor, pointing back at the compositor that made it.

The HEADLESS slot answers which HEADLESS-COMPOSITOR this resource serves, which is how
a method reached through a client's surface finds its way back to the compositor.

The surface class is set at bind time, rather than by re-specifying the inherited
slot: a DEFCLASS in this package would name a *new* symbol SURFACE-CLASS in
CF.BACKEND.HEADLESS, and CLOS identifies slots by symbol rather than by name.  The
symptom is an accessor that returns the parent's value while SLOT-VALUE shows a
different one."))

(defclass cf-output (srv:output)
  ((compositor :initarg :compositor :initform nil
               :accessor cf-output-compositor)
   ;; The output this resource is a view of.  A wl_output is a per-client object; the
   ;; pixels, the scale and the exclusive zones belong to the compositor's own state,
   ;; and this is the link from one to the other.
   (state :initarg :state :initform nil :accessor cf-output-state)
   ;; True for the output the compositor was made with.  Kept because a capture or a
   ;; frame readback asked through the compositor rather than through an output is
   ;; about that one.
   (primary-p :initform nil :accessor cf-output-primary-p))
  (:documentation
   "A wl_output that knows the compositor and the output state behind it.

The resource itself says what the output is: its name, its logical rectangle and its
scale.  COMPOSITOR is how a method reached through a client's output finds the
compositor, and STATE is the HEADLESS-OUTPUT whose target, damage and exclusive zones
answer for it.  PRIMARY-P says whether this is the output the compositor was made
with."))

(defclass headless-output ()
  ((compositor :initarg :compositor :reader output-compositor)
   ;; The wl_output global this output is announced through, or NIL for an output
   ;; that is only part of the model.
   (global :initarg :global :initform nil :accessor output-global)
   (name :initarg :name :initform "HEADLESS-1" :accessor output-name)
   (description :initarg :description
                :initform "cl-compositor-framework headless output"
                :accessor output-description)
   ;; The output's rectangle in the compositor's layout space.  Two outputs side by
   ;; side are (0, 0) and (width, 0); the scene is one tree in that space and each
   ;; output draws the part of it inside its own rectangle.
   (x :initarg :x :initform 0 :accessor output-x)
   (y :initarg :y :initform 0 :accessor output-y)
   (width :initarg :width :initform 256 :accessor output-width)
   (height :initarg :height :initform 256 :accessor output-height)
   ;; Device pixels per layout coordinate.  Per output rather than per compositor: a
   ;; laptop panel and a television are allowed to disagree, and each output's frame
   ;; is built at its own scale.
   (scale :initarg :scale :initform 1 :accessor output-scale)
   ;; Where this output draws, and what its last frame held.  The diff that decides a
   ;; frame's damage is against *this* output's previous draw list, which is why the
   ;; accounting is here rather than on the compositor.
   (target :initarg :target :initform nil :accessor output-target)
   (last-items :initform nil :accessor output-last-items)
   (frame-history-p :initform nil :accessor output-frame-history-p)
   (damage-region :initform nil :accessor output-damage-region)
   ;; A backend with a screen of its own may give each output its own frame seam: one
   ;; scanout buffer pair, one flip and one cursor plane per connector.  NIL is the
   ;; framework's own answer -- the output draws into TARGET and nothing presents --
   ;; and the primary output falls back to the compositor's slots, which is what a
   ;; backend with one output installs.
   (frame-preparer :initform nil :accessor output-frame-preparer)
   (frame-presenter :initform nil :accessor output-frame-presenter)
   (frame-repairer :initform nil :accessor output-frame-repairer)
   (power-hook :initform nil :accessor output-power-hook)
   ;; The area this output's exclusive zones last left, as (X Y WIDTH HEIGHT) in the
   ;; compositor's layout space, announced once per change.
   (usable-area :initform nil :accessor output-usable-area)
   ;; Where the next window on this output goes: its own cascade, so two outputs do
   ;; not push each other's windows down the screen.
   (placement-x :initform 0 :accessor output-placement-x)
   (placement-y :initform 0 :accessor output-placement-y)
   ;; client -> the wl_output resource that client bound for this output.
   (resources :initform (make-hash-table) :reader output-resources)
   ;; The colour encoding this output expects: the image description clients see
   ;; through wp_color_management_output_v1 and the target the renderer tone-maps
   ;; surfaces into.  The default is the protocol's sRGB/80 cd/m2 description.
   (color-description :initarg :color-description
                      :initform (srv:color-description-srgb)
                      :accessor output-color-description)
   ;; Whether variable refresh rate (VRR / adaptive sync) is requested for this
   ;; output.  The backend hook programs the connector when the backend can; the
   ;; metadata stays here because policy and configuration are the framework's.
   (adaptive-sync-p :initarg :adaptive-sync-p :initform nil
                    :accessor output-adaptive-sync-p)
   (adaptive-sync-hook :initform nil :accessor output-adaptive-sync-hook)
   ;; Whether the last frame drew any surface asking for asynchronous presentation
   ;; (wp_tearing_control_v1).  Set by RENDER-OUTPUT-FRAME before the presenter
   ;; runs: a presenter that has no retrace to pace does not need in-degree, and a
   ;; VT backend reads this to decide whether the flip may be asynchronous.
   (frame-tearing-p :initform nil :accessor output-frame-tearing-p)
   ;; Whether this output presents on a real vertical retrace.  Headless and nested
   ;; outputs have no retrace to report in presentation feedback; the VT backend
   ;; sets this when it installs its frame hooks.
   (vertical-retrace-p :initform nil :accessor output-vertical-retrace-p)
   (primary-p :initarg :primary-p :initform nil :accessor output-primary-p))
  (:documentation
   "One output the compositor renders into.

The geometry is in layout coordinates and SCALE is device pixels per layout
coordinate; TARGET is where this output's frames go.  The damage accounting lives
here because each output draws its own part of the shared scene and diffs against its
own previous frame.  USABLE-AREA is the rectangle this output's exclusive zones leave,
PLACEMENT-X and PLACEMENT-Y are its cascade, and RESOURCES maps a client to the
wl_output it bound for this output -- a client binds each output separately.

Outputs are made by ADD-HEADLESS-OUTPUT and by MAKE-HEADLESS-COMPOSITOR for the first
one, and they are what OUTPUTS on the compositor holds."))

(defclass headless-compositor ()
  ((display :initarg :display :reader compositor-display)
   ;; The outputs this compositor renders into, in draw order: the first is the one
   ;; it was made with.  Each has its own target, damage history and usable area.
   (output-list :initform nil :accessor compositor-outputs-list)
   (primary-output :initform nil :accessor compositor-primary-output)
   ;; What the last frame drew, so the next frame can diff against it, and the
   ;; region that diff (plus the clients' own damage) produces.  These are the
   ;; *primary* output's, reached through COMPOSITOR-LAST-ITEMS and friends; every
   ;; output keeps its own on its HEADLESS-OUTPUT.
   ;; Whether a frame has been drawn at all.  The flag is separate from LAST-ITEMS
   ;; because the item list of an empty scene is NIL, which would otherwise look
   ;; like "no frame yet" and turn every frame into a full repaint.  An empty output
   ;; is a real state, and repainting it costs nothing, but knowing the difference is
   ;; what makes the damage accounting honest.
   ;; What the last frame changed on the screen -- its difference from the frame
   ;; before -- before any backend's own buffer staleness is merged in: :FULL, or a
   ;; region this compositor reuses, so a backend that records it must copy it before
   ;; the next frame.
   (frame-change :initform :full :accessor compositor-frame-change)
   (frame-change-region :initform nil :accessor compositor-frame-change-region)
   ;; What the *clients* said they repainted this frame, with none of the compositor's
   ;; own geometry inference: the number that tells "the client repainted a band" from
   ;; "the client swapped buffers and the whole window was inferred".  :FULL is only
   ;; ever the compositor's answer, never a client's, so a client that damages nothing
   ;; yields an empty box rather than a guess.
   (client-damage :initform nil :accessor compositor-client-damage)
   (client-damage-region :initform nil :accessor compositor-client-damage-region)
   ;; What this frame repaired by *copying* from the other buffer instead of painting:
   ;; a region, or NIL.  It is the backend's answer, not the scene's, because the
   ;; backend owns both buffers, and it is a third fact beside CHANGE (what the screen
   ;; gained) and DAMAGE (what this frame had to paint): a frame can gain nothing,
   ;; paint nothing, and still have copied a frame's worth of pixels.
   (frame-copy :initform nil :accessor compositor-frame-copy)
   ;; A backend's way to switch the output's signal off and on again: called with TRUE
   ;; to wake and NIL to blank, after the blank frame is on the screen and before the
   ;; waking frame is drawn.  NIL when the backend has no such switch, which is the
   ;; headless and nested case: there, a blank is exactly the black frame.
   (output-power :initarg :output-power :initform nil
                 :accessor compositor-output-power)
   ;; A third hook a backend may supply: given the target and what this frame will
   ;; paint, repair the part of the buffer's debt the paint will *not* cover -- for the
   ;; VT backend, by copying it out of the other scanout buffer.  It runs after the
   ;; damage is known and before the draw, the only order that lets the repair skip
   ;; what is about to be painted anyway.  It returns the region it repaired, or NIL.
   (frame-repairer :initform nil :accessor compositor-frame-repairer)
   ;; How long the last frame's pixels took to draw, in milliseconds: the number that
   ;; tells a backend painting too much from a client repainting too often.  The flip
   ;; wait belongs to the backend, so it is measured there and not here.
   (draw-ms :initform 0.0 :accessor compositor-draw-ms)
   ;; Where the last frame painted its background: (X Y WIDTH HEIGHT), or NIL when
   ;; nothing opaque left room for it.  Evidence, so that "no background is painted
   ;; under opaque windows" is a number a test reads rather than a claim in a comment.
   (background-bounds :initform :full :accessor compositor-background-bounds)
   ;; How many frames repainted less than the whole output, and the bounding box of
   ;; the last frame's damage (:FULL or (X Y WIDTH HEIGHT)): evidence a test can read
   ;; instead of inferring it from timing.
   (partial-frame-count :initform 0 :accessor compositor-partial-frame-count)
   ;; Frame callbacks handed to clients, cumulative.  It is not the frame count: a
   ;; frame fires one callback per mapped surface, and the two are counted apart
   ;; because a client whose callback is never sent stops drawing and holds its
   ;; buffer, which otherwise looks exactly like a client with nothing to draw.
   (presented-count :initform 0 :accessor compositor-presented-count)
   (last-damage :initform :full :accessor compositor-last-damage)
   (background :initarg :background :initform #xFF000000 :reader compositor-background)
   ;; A backend supplies the frame's destination and its presentation.  NIL is the
   ;; headless case: the target is COMPOSITOR-TARGET and presenting is nothing.
   ;; The nested backend sets both: the destination is a wl_shm buffer it owns, and
   ;; presenting is attach + damage + commit to a parent compositor.  Two function
   ;; slots keep this file from knowing what a parent is (docs/framework.md §2).
   (frame-preparer :initarg :frame-preparer :initform nil
                   :accessor compositor-frame-preparer)
   (frame-presenter :initarg :frame-presenter :initform nil
                    :accessor compositor-frame-presenter)
   ;; The session lock in force, or NIL, and whether the session is hidden.  The
   ;; lock object says who owns the lock; LOCKED-P is this compositor's own answer,
   ;; because hiding the session and restoring it must be one decision, taken
   ;; where the frame is drawn.
   (session-lock :initform nil :accessor compositor-session-lock)
   (locked-p :initform nil :accessor compositor-locked-p)
   ;; What the output is cleared to while locked: opaque black, so a screenshot of a
   ;; locked session shows nothing of what is behind it.
   (session-lock-background :initarg :session-lock-background
                            :initform #xFF000000
                            :reader compositor-session-lock-background)
   ;; What a blanked screen is cleared to.  Its own slot rather than the lock's, because
   ;; a blank and a lock are different states and a compositor may want them to look
   ;; different; opaque black is the default for both.
   (blank-background :initarg :blank-background
                     :initform #xFF000000
                     :reader compositor-blank-background)
   ;; The window that had the keyboard when the session was locked, so that unlocking
   ;; can give it back.  A slot rather than a second focus stack: one lock is in force
   ;; at a time, and the answer is a single surface.
   (lock-restore-focus :initform nil :accessor compositor-lock-restore-focus)
   ;; The idle clock (IDLE.LISP): how long the session has been untouched, and what
   ;; has already happened because of it.  IDLE-SINCE is a monotonic timestamp, or NIL
   ;; before the policy starts; the two timeouts are seconds from the last input, and
   ;; NIL means "never".  A compositor with neither never starts the timer.
   (idle-timeout :initarg :idle-timeout :initform nil :accessor compositor-idle-timeout)
   (idle-blank-timeout :initarg :idle-blank-timeout :initform nil
                       :accessor compositor-idle-blank-timeout)
   (idle-since :initform nil :accessor compositor-idle-since)
   (idle-blanked-p :initform nil :accessor compositor-idle-blanked-p)
   (idle-lock-requested-p :initform nil :accessor compositor-idle-lock-requested-p)
   (idle-timer :initform nil :accessor compositor-idle-timer)
   ;; Why the pointer is hidden without the backend having asked for that: a keyword per
   ;; reason, so a blank and a lock can overlap and the pointer comes back when the last
   ;; of them ends.  The value to restore is saved once, when the first reason arrives.
   (cursor-hidden-by :initform nil :accessor compositor-cursor-hidden-by)
   (cursor-restore-visible-p :initform t :accessor compositor-cursor-restore-visible-p)
   ;; In commit order, which is also draw order: back to front.
   (surfaces :initform nil :accessor compositor-surfaces)
   ;; The xdg_wm_base globals this compositor created, one per client that bound it,
   ;; newest first: a test asks them whether the ping/pong round trip and the configure
   ;; handshake really happened.
   (shells :initform nil :accessor compositor-shells)
   ;; One seat, one keymap, one modifier state (srv:seat, cf.input:modifiers).
   ;; There is no input device: a backend or a test injects what a device would
   ;; have reported, which is why the seat is reachable from the compositor.
   (seat :initarg :seat :initform nil :accessor compositor-seat)
   ;; The keyboard layout this session reads and hands to clients.  One keymap, one
   ;; answer for both sides: the name a key produces and the keymap a client parses
   ;; come from the same object, which is what makes a configured layout one setting
   ;; rather than two that can disagree.  NIL means the session's own default.
   (keymap :initform nil :accessor compositor-keymap)
   ;; What the session asks of its pointer devices: acceleration speed and profile, and
   ;; whether they scroll naturally.  A plist rather than a struct of NILs, because an
   ;; absent key means "the device's own answer" and a setting written as NIL must not
   ;; read the same.  SET-POINTER-SETTINGS writes it to the devices open now, and a
   ;; device that arrives later is configured from it.
   (pointer-settings :initform nil :accessor compositor-pointer-settings)
   (modifiers :initform (input:make-modifiers) :accessor compositor-modifiers)
   ;; The windows, most recently focused first.  *History*, not draw order: it answers
   ;; who gets the keys when the focused window goes away, and what Alt+Tab visits.
   ;; Popups are never in it; a cursor surface never is.
   (focus-stack :initform nil :accessor compositor-focus-stack)
   ;; The scene: one root, one cursor, and a node per mapped surface.  Positions live
   ;; in the nodes, not in the surface: moving a window is the compositor's statement,
   ;; and the client's attach offset is its own.
   (scene :initarg :scene :accessor compositor-scene)
   ;; The pointer's position lives in the scene's cursor node, because that is where it
   ;; is drawn; COMPOSITOR-CURSOR-X/Y read it from there rather than keeping a second
   ;; copy that can disagree.  The seat's pointer position is surface-local, which is a
   ;; different number by design.
   (cursor-visible-p :initform t :accessor compositor-cursor-visible-p)
   ;; The last device position the pointer motion seam was told, in output space.  A
   ;; locked pointer does not move the cursor node, but relative motion still reports
   ;; the device's own deltas, so the previous position is remembered here rather than
   ;; read from the frozen node; when a backend passes explicit deltas (libinput) they
   ;; are used instead and this is only the fallback for absolute injectors.
   (pointer-device-x :initform 0 :accessor compositor-pointer-device-x)
   (pointer-device-y :initform 0 :accessor compositor-pointer-device-y)
   ;; A backend function that draws the pointer itself, such as a DRM cursor plane, or
   ;; NIL when the scene draws it.  Installed and removed by the backend that owns the
   ;; plane; one slot rather than a flag plus a hook, because "the pointer is on a
   ;; plane" and "here is how to move it" are the same statement.
   (cursor-mover :initform nil :accessor compositor-cursor-mover)
   ;; What the mover answered last time.  A pointer that changes hands -- from a plane
   ;; to a composited one or back -- leaves a stale image on the screen if nothing
   ;; repaints it, so the change is recorded and forces the next frame to be full.
   (cursor-plane-p :initform nil :accessor compositor-cursor-plane-p)
   ;; Where the next toplevel goes: a cascade, so two windows are two windows.  The
   ;; primary output's cascade; every output has its own.
   ;; The interaction that owns the pointer, if any.  One at a time: a second grab
   ;; supersedes the first, which is how a move that starts during a move ends the old
   ;; one exactly once.
   (grab :initform nil :accessor compositor-grab)
   ;; Keys a binding consumed, so their releases are swallowed too: a client that
   ;; never saw the press must not see the release.
   (consumed-keys :initform nil :accessor compositor-consumed-keys)
   ;; The overlay switcher's state, if one is installed and open.  An object rather
   ;; than a flag because it owns the nodes it added to the scene's overlay, and a
   ;; compositor that never binds START-SWITCHER never allocates one.
   (switcher :initform nil :accessor compositor-switcher)
   ;; The input-method contexts this compositor activated, as (CONTEXT . TEXT-INPUT)
   ;; pairs.  The server owns each context's protocol state; this list is how the
   ;; bridge finds the one linked to a text input and tears it down with the
   ;; input method or the text input.
   (input-method-contexts :initform nil :accessor compositor-input-method-contexts)
   ;; The tablet devices libinput has announced, keyed by sysname, and the tools
   ;; seen on them, keyed by libinput's tool pointer address.  Each value is the
   ;; server's physical record (and, for a tool, the sysname it came from) so a
   ;; later event finds the object the client was told about.  The pad mode map
   ;; remembers the last mode announced per (pad . group) so a libinput mode
   ;; change sends mode_switch only when it actually changes.
   (tablet-devices :initform (make-hash-table :test #'equal)
                   :accessor compositor-tablet-devices)
   (tablet-pads :initform (make-hash-table :test #'equal)
                :accessor compositor-tablet-pads)
   (tablet-tools :initform (make-hash-table :test #'eql)
                 :accessor compositor-tablet-tools)
   (tablet-pad-modes :initform (make-hash-table :test #'equal)
                     :accessor compositor-tablet-pad-modes)
   ;; Alt+Esc, Alt+F1 and Alt+Tab by default: the smallest table that exercises the
   ;; path, which a compositor adds to with CF:ADD-KEYBINDING.
   (keybindings :initform nil :accessor compositor-keybindings)
   (dirty-p :initform t :accessor compositor-dirty-p)
   ;; Whether a frame has been asked for and the idle that draws it is still queued.
   ;; A pointer motion asks for a frame, and a 1000 Hz mouse would otherwise push a
   ;; thousand idle closures into one cycle to do one render: this flag is what makes
   ;; asking again free.
   (frame-idle-queued-p :initform nil :accessor compositor-frame-idle-queued-p)
   (frame-count :initform 0 :accessor compositor-frame-count)
   ;; What the frame is drawn with.  The reference renderer unless a caller names
   ;; another, so a compositor that passes none is a CPU session and a GPU session
   ;; passes its own; every target this compositor makes is made from this one, which
   ;; is what keeps a session's targets and its renderer from disagreeing.
   (renderer :initform nil :initarg :renderer :accessor compositor-renderer))
  (:documentation
   "A whole compositor over an in-memory target, not an output behind one.

It owns a display offering wl_compositor, wl_shm, wl_output, xdg_wm_base,
xdg-decoration, a seat and wl_data_device_manager, a target of WIDTH x HEIGHT layout
coordinates at SCALE device pixels each, a scene, the surfaces committed to it, and one
frame clock.  A caller
reads the output through COMPOSITOR-WIDTH, COMPOSITOR-HEIGHT and COMPOSITOR-SCALE, the
pixels through FRAME-PIXEL and FRAME-OCTETS, and the frame's accounting through
COMPOSITOR-FRAME-CHANGE, COMPOSITOR-CLIENT-DAMAGE, COMPOSITOR-BACKGROUND-BOUNDS and
COMPOSITOR-DRAW-MS.

A compositor subclasses this class and passes it as MAKE-HEADLESS-COMPOSITOR's
COMPOSITOR-CLASS to add policy: ON-NEW-TOPLEVEL and ON-NEW-POPUP for placement,
ON-POINTER-BUTTON for what a press means, and the keybinding table for what a key
does.  The frame loop, the scene wiring, the focus stack and the grab belong to the
framework."))

;;; ---------------------------------------------------------------------------
;;; Outputs
;;;
;;; A compositor has one or more outputs.  The scene is one tree in a shared layout
;;; space -- a window on the second output sits at its global coordinates -- and each
;;; output draws the part of the tree inside its own rectangle, at its own scale, into
;;; its own target.  The accessors below are the primary output's, so the single-output
;;; code that asks "the" width or "the" target keeps working and keeps meaning the
;;; output the compositor was made with.
;;; ---------------------------------------------------------------------------

(defun compositor-width (compositor)
  "The primary output's width in layout coordinates."
  (output-width (compositor-primary-output compositor)))

(defun (setf compositor-width) (value compositor)
  (setf (output-width (compositor-primary-output compositor)) value))

(defun compositor-height (compositor)
  "The primary output's height in layout coordinates."
  (output-height (compositor-primary-output compositor)))

(defun (setf compositor-height) (value compositor)
  (setf (output-height (compositor-primary-output compositor)) value))

(defun compositor-scale (compositor)
  "The primary output's device pixels per layout coordinate."
  (output-scale (compositor-primary-output compositor)))

(defun (setf compositor-scale) (value compositor)
  ;; Through SET-OUTPUT-SCALE rather than a poke at the slot: a scale that changes after
  ;; the session was made -- a nested session adopting its parent's density
  ;; (ADOPT-PARENT-SCALE) -- has to reach the scene, forget the frame history and rebuild
  ;; a target the framework owns.  Setting the number alone left the scene converting
  ;; layout to device pixels with the scale the session started with (D221).
  (set-output-scale (compositor-primary-output compositor) value)
  value)

(defun compositor-target (compositor)
  "Where the primary output draws, or NIL before it has one."
  (output-target (compositor-primary-output compositor)))

(defun (setf compositor-target) (value compositor)
  (setf (output-target (compositor-primary-output compositor)) value))

(defun compositor-last-items (compositor)
  "The primary output's previous draw list, for the damage diff."
  (output-last-items (compositor-primary-output compositor)))

(defun (setf compositor-last-items) (value compositor)
  (setf (output-last-items (compositor-primary-output compositor)) value))

(defun compositor-frame-history-p (compositor)
  "Whether the primary output has been drawn at least once."
  (output-frame-history-p (compositor-primary-output compositor)))

(defun (setf compositor-frame-history-p) (value compositor)
  (setf (output-frame-history-p (compositor-primary-output compositor)) value))

(defun compositor-damage-region (compositor)
  "The primary output's scratch region for this frame's damage."
  (output-damage-region (compositor-primary-output compositor)))

(defun (setf compositor-damage-region) (value compositor)
  (setf (output-damage-region (compositor-primary-output compositor)) value))

(defun compositor-usable-area (compositor)
  "The primary output's usable area as (X Y WIDTH HEIGHT), or NIL before one is known."
  (output-usable-area (compositor-primary-output compositor)))

(defun (setf compositor-usable-area) (value compositor)
  (setf (output-usable-area (compositor-primary-output compositor)) value))

(defun compositor-placement-x (compositor)
  "Where the primary output's next cascaded window goes, horizontally."
  (output-placement-x (compositor-primary-output compositor)))

(defun (setf compositor-placement-x) (value compositor)
  (setf (output-placement-x (compositor-primary-output compositor)) value))

(defun compositor-placement-y (compositor)
  "Where the primary output's next cascaded window goes, vertically."
  (output-placement-y (compositor-primary-output compositor)))

(defun (setf compositor-placement-y) (value compositor)
  (setf (output-placement-y (compositor-primary-output compositor)) value))

(defun compositor-outputs (compositor)
  "Every output COMPOSITOR renders into, in draw order; the primary one first."
  (compositor-outputs-list compositor))

(defun output-device-width (output)
  "OUTPUT's width in device pixels: its layout width times its scale, rounded.

A fractional scale means the product is not always an integer -- 1001 layout pixels at
3/2 is 1501.5 -- and a render target has whole pixels.  Rounding here rather than in
every caller is what keeps the target, the damage rectangles and the cursor plane
agreeing about one number."
  (round (* (output-width output) (output-scale output))))

(defun output-device-height (output)
  "OUTPUT's height in device pixels: its layout height times its scale, rounded."
  (round (* (output-height output) (output-scale output))))

(defun output-device-rect (output)
  "OUTPUT's own device rectangle as (X Y WIDTH HEIGHT): the clip its frames use."
  (list 0 0 (output-device-width output) (output-device-height output)))

(defun output-contains-p (output x y)
  "Whether layout point X, Y is inside OUTPUT's rectangle."
  (and (<= (output-x output) x) (< x (+ (output-x output) (output-width output)))
       (<= (output-y output) y) (< y (+ (output-y output) (output-height output)))))

(defun output-at (compositor x y)
  "The output whose rectangle contains layout point X, Y, else the primary one.

A pointer outside every output -- which a stale injected event can produce -- answers
the primary output rather than nothing: placement has to put a window somewhere."
  (or (find-if (lambda (output) (output-contains-p output x y))
               (compositor-outputs compositor))
      (compositor-primary-output compositor)))

(defun output-client-resource (output client)
  "CLIENT's wl_output resource for OUTPUT, or NIL when it did not bind it.

A released resource is forgotten and NIL is answered: a client may release an output
-- toytoolkit does, after reading the scale -- and its id is then free to be reused
for whatever it creates next.  Remembering the resource is not enough."
  (let ((resource (gethash client (output-resources output))))
    (cond
      ((null resource) nil)
      ((srv:resource-destroyed-p resource)
       (remhash client (output-resources output))
       nil)
      (t resource))))

(defun surface-output (surface)
  "The output SURFACE belongs to, defaulting to its compositor's primary one."
  (or (surface-output-state surface)
      (let ((owner (srv:surface-owner surface)))
        (and owner (cf-compositor-headless owner)
             (compositor-primary-output (cf-compositor-headless owner))))))

(defun (setf surface-output) (value surface)
  "Record that SURFACE now belongs to VALUE; returns VALUE."
  (setf (surface-output-state surface) value))

(defun surface-output-of (compositor surface)
  "The output SURFACE is on in COMPOSITOR, falling back to its primary one.

A surface with no owner -- a test's surface, or one whose client is gone -- still has
to be drawn and clamped somewhere, and the compositor is the answer where the surface's
own record is not."
  (or (surface-output-state surface)
      (compositor-primary-output compositor)))

(defmethod initialize-instance :after ((compositor headless-compositor)
                                       &key width height (scale 1) &allow-other-keys)
  "A compositor made directly with WIDTH and HEIGHT gets a primary output.

MAKE-HEADLESS-COMPOSITOR builds its own output, with a wl_output global on it; a caller
that makes an instance itself -- a test whose subject never opens a display -- still
means the size it passed, so the output exists without being announced anywhere."
  (when (and width height)
    (let* ((scale (max 1 scale))
           (output (make-instance 'headless-output
                                  :compositor compositor
                                  :name "HEADLESS-1"
                                  :width width :height height :scale scale
                                  :primary-p t
                                  :target (render:make-render-target
                                           (or (compositor-renderer compositor)
                                               (render:reference-renderer))
                                           (round (* width scale))
                                           (round (* height scale))))))
      (setf (compositor-primary-output compositor) output
            (compositor-outputs-list compositor) (list output))
      (render:fill-target (output-target output) (compositor-background compositor)))))

(defun send-output-events (output width height &key (scale 1) (x 0) (y 0)
                                                (name "HEADLESS-1")
                                                (description
                                                 "cl-compositor-framework headless output"))
  "Send the output events for a WIDTH x HEIGHT output, ending with wl_output.done.

WIDTH and HEIGHT are layout coordinates and SCALE is device pixels per layout
coordinate, so the advertised mode is the hardware size, WIDTH x SCALE by HEIGHT x
SCALE.  X and Y are the output's logical position and NAME and DESCRIPTION are what
xdg-output sends.  A client uses wl_output.scale to choose its buffer scale, which is
what makes a scale-2 output crisp instead of upscaled.  The order is the protocol's:
a client applies nothing about the output until wl_output.done.

The same state is recorded on the resource, because xdg-output reads it and an output
can change while a client is bound."
  (setf (srv:output-name output) name
        (srv:output-description output) description
        (srv:output-logical-x output) x
        (srv:output-logical-y output) y
        (srv:output-logical-width output) width
        (srv:output-logical-height output) height
        ;; The resource keeps the real number, because a screen capture converts a
        ;; layout region into device pixels with it; only the protocol's scale event
        ;; is a whole number, and that is rounded up below.
        (srv:output-scale output) scale)
  (wl-output.geometry output 0 0 0 0 0 "rattoon" "headless" 0)
  (wl-output.mode output 1 (round (* width scale)) (round (* height scale)) 60000)
  ;; wl_output.scale is an integer, and the ceiling is the useful one: a client without
  ;; fractional-scale draws at that density and this compositor samples it down, which
  ;; keeps the text sharp; the floor would upscale a 1x buffer and blur it.  A client
  ;; that can draw at 3/2 hears 180 from wp_fractional_scale_v1 (D235).
  (wl-output.scale output (ceiling scale))
  (wl-output.name output name)
  (wl-output.description output description)
  (wl-output.done output))

(defun update-output-events (compositor)
  "Tell every bound output, and every fractional-scale surface, what changed.

Called after a resize: the wl_output events go out with a new mode and done, the
xdg-output handles follow with their logical size and position, and each
fractional-scale object is told the preferred scale again (the scale itself may not
have changed, but the message is idempotent and the size has).  Returns COMPOSITOR."
  (dolist (state (compositor-outputs compositor))
    (loop for resource being the hash-values of (output-resources state)
          do (unless (srv:resource-destroyed-p resource)
               (send-output-events resource (output-width state) (output-height state)
                                   :scale (output-scale state)
                                   :x (output-x state) :y (output-y state)
                                   :name (output-name state)
                                   :description (output-description state))
               (srv:notify-xdg-output-changed resource))))
  (dolist (surface (compositor-surfaces compositor))
    (srv:notify-fractional-scale-changed surface))
  compositor)

(defun make-headless-output (compositor &key (name "HEADLESS-1")
                                           (description
                                            "cl-compositor-framework headless output")
                                           (x 0) (y 0) width height (scale 1)
                                           (primary-p nil) (target t)
                                           (color-description nil)
                                           (adaptive-sync-p nil))
  "Make one output on COMPOSITOR, announce it, and return it.

NAME and DESCRIPTION are what wl_output and xdg-output say, X and Y are the output's
position in the compositor's layout space, and WIDTH, HEIGHT and SCALE are its size and
its device pixels per layout coordinate.  TARGET may be a render target the caller owns
-- a backend with a screen -- or the symbol T, which makes a memory target of the
output's device size; NIL leaves the output without one, which a compositor that only
models outputs may want.

A PRIMARY-P output also becomes the compositor's own, which is what COMPOSITOR-WIDTH,
COMPOSITOR-TARGET and the frame readback answer about.  The output is announced through
the display immediately; a client that binds it later is told its geometry at bind time
rather than at announcement time, because an output can be resized in between.

SCALE is device pixels per layout coordinate and may be fractional; the target is the
layout size times it, rounded to whole device pixels."
  (let* ((target (if (eq target t)
                     (render:make-render-target
                      (or (compositor-renderer compositor) (render:reference-renderer))
                      (round (* width scale)) (round (* height scale)))
                     target))
         (output (make-instance 'headless-output
                                :compositor compositor
                                :name name :description description
                                :x x :y y :width width :height height :scale scale
                                :target target
                                :color-description (or color-description
                                                       (srv:color-description-srgb))
                                :adaptive-sync-p (and adaptive-sync-p t)
                                :primary-p primary-p))
         (global (srv:add-global
                  (compositor-display compositor)
                  :interface "wl_output"
                  :version 4
                  :resource-class 'cf-output
                  :bind (lambda (resource)
                          (setf (cf-output-compositor resource) compositor
                                (cf-output-state resource) output
                                (cf-output-primary-p resource) (output-primary-p output)
                                (gethash (srv:resource-client resource)
                                         (output-resources output))
                                resource)
                          ;; Read at bind time, not captured at start: a client that
                          ;; binds after the output was resized (a nested session
                          ;; following its parent) must be told the size it has now.
                          (send-output-events resource
                                              (output-width output)
                                              (output-height output)
                                              :scale (output-scale output)
                                              :x (output-x output)
                                              :y (output-y output)
                                              :name (output-name output)
                                              :description (output-description output))))))
    (setf (output-global output) global
          (compositor-outputs-list compositor)
          (append (compositor-outputs-list compositor) (list output)))
    (when primary-p
      (setf (compositor-primary-output compositor) output))
    (when (and target (not (output-primary-p output)))
      (render:fill-target target (compositor-background compositor)))
    output))

(defun add-output-global (compositor &key (name "HEADLESS-2")
                                          (description "cl-compositor-framework headless output")
                                          (x nil) (y 0) width height (scale 1) (target t)
                                          (color-description nil)
                                          (adaptive-sync-p nil))
  "Advertise and render an extra output on COMPOSITOR; return its wl_output GLOBAL.

WIDTH, HEIGHT and SCALE default to the primary output's, and X defaults to the primary
output's right-hand edge, so a plain ADD-OUTPUT-GLOBAL puts the new output beside the
first one rather than on top of it.  The output is a full participant: it gets a target
of its own, windows can be placed on it, its exclusive zones are its own and a screen
capture of it returns its pixels.  TARGET is T for a memory target the framework owns,
an existing target for a backend that has one (the caller keeps presenting it), or NIL
for an output whose frames a backend prepares each time.  Remove it with
REMOVE-OUTPUT-GLOBAL.

Returns the GLOBAL, which is what REMOVE-OUTPUT-GLOBAL takes; the output state itself
is also on COMPOSITOR-OUTPUTS."
  (let ((primary (compositor-primary-output compositor)))
    (output-global
     (make-headless-output compositor
                           :name name
                           :description description
                           :x (or x (+ (output-x primary) (output-width primary)))
                           :y y
                           :width (or width (output-width primary))
                           :height (or height (output-height primary))
                           :scale scale
                           :target target
                           :color-description color-description
                           :adaptive-sync-p adaptive-sync-p))))

(defun remove-output-global (compositor global)
  "Withdraw a wl_output GLOBAL from COMPOSITOR's display and stop drawing it.

Clients receive wl_registry.global_remove, as a hotplug removal does; clients that
already bound it keep their resource until they release it, and a surface that was on
the removed output is moved to the primary one rather than left at coordinates nobody
renders.  The primary output is not removed: a compositor always has one.  Returns
GLOBAL."
  (let ((output (find global (compositor-outputs compositor)
                      :key #'output-global :test #'eql)))
    (when (and output (not (output-primary-p output)))
      (setf (compositor-outputs-list compositor)
            (remove output (compositor-outputs-list compositor)))
      (let ((target (output-target output)))
        (when target
          (render:destroy-target target)
          (setf (output-target output) nil)))
      (dolist (surface (compositor-surfaces compositor))
        (when (eq (surface-output-state surface) output)
          (setf (surface-output surface) (compositor-primary-output compositor))))
      (srv:remove-global (compositor-display compositor) global)
      (setf (compositor-dirty-p compositor) t))
    global))

(defmethod srv:surface-preferred-scale ((surface cf-surface))
  "The scale of the output SURFACE is on, in 120ths.

A surface whose owner is not a framework compositor, or one that has no output yet,
answers the identity scale so a client is never told zero."
  (if (srv:surface-owner surface)
      (round (* 120 (output-scale (surface-output surface))))
      120))

;;; ---------------------------------------------------------------------------
;;; Activation and the taskbar's view of the windows
;;;
;;; Two protocols answer the same question from two sides: may this client bring a
;;; window forward, and what may a taskbar see and ask for?  What "bring forward"
;;; means is this compositor's: show the window's group if it is hidden, raise it
;;; with its popups, and give it the keyboard.
;;; ---------------------------------------------------------------------------

(defun toplevel-wl-surface (toplevel)
  "The wl_surface a toplevel draws through, or NIL when its shell is gone."
  (let ((shell (srv:xdg-toplevel-shell-surface toplevel)))
    (and shell (srv:xdg-surface-surface shell))))

(defgeneric show-and-focus-surface (compositor surface)
  (:documentation
   "Raise SURFACE's window, give it the keyboard, and draw the frame; returns true.

NIL for a compositor that is not this framework's or a surface that is gone: there is
nothing to show, and pretending otherwise would send focus events about a surface
nobody can see.  A compositor whose model can hide a window -- an iconified or
minimized one -- specialises this so an activation brings it back into the layout
rather than merely making a hidden node visible; the default below is the scene's
half, which is all a compositor without a window model needs.")
  (:method ((compositor headless-compositor) surface)
    (when (and compositor surface (srv:surface-mapped-p surface))
      (let ((node (surface-scene-node surface)))
        (when node
          (setf (scene:node-visible-p node) t)
          (raise-window-with-popups compositor node)))
      (focus-surface compositor surface)
      (request-frame compositor)
      t)))

(defmethod srv:activation-requested ((activation srv:xdg-activation-v1)
                                     (surface cf-surface))
  "A token was redeemed for SURFACE: bring its window forward.

The token has already been checked and used up by the server; what is left is what
an activation means here.  A surface that is not mapped is left alone: raising a
window nobody can see is not an activation.  Returns true when the surface was
shown."
  (declare (ignore activation))
  (show-and-focus-surface (fullscreen-compositor-of surface) surface))

(defmethod srv:foreign-toplevel-activate-requested ((toplevel srv:xdg-toplevel) seat)
  "A taskbar asked for TOPLEVEL to be activated on SEAT; SEAT is only logged.

A taskbar's activate is an activation without a token: the bar is the person
choosing, and refusing it would make the bar's window list decorative.  Returns true
when the window was shown."
  (declare (ignore seat))
  (let ((surface (toplevel-wl-surface toplevel)))
    (show-and-focus-surface (and surface (fullscreen-compositor-of surface)) surface)))

(defmethod srv:foreign-toplevel-outputs ((toplevel srv:xdg-toplevel) client)
  "The wl_outputs CLIENT bound that TOPLEVEL is on, or NIL.

A window is on one output, and that output's resource is the answer when the taskbar
bound it.  A taskbar that never bound wl_output is told about no output, because an
event can only name objects the client owns."
  (let* ((surface (toplevel-wl-surface toplevel))
         (compositor (and surface (fullscreen-compositor-of surface)))
         (output (and surface (surface-output surface)))
         (resource (and compositor output
                          (output-client-resource output client))))
    (when resource
      (list resource))))

;;; ---------------------------------------------------------------------------
;;; Screen capture
;;;
;;; A screenshot client asks for an output's pixels.  The output it named is the one
;;; whose frame answers: every output has a target of its own, so a capture of the
;;; second output is its pixels rather than a copy of the first's.
;;; ---------------------------------------------------------------------------

(defmethod srv:screencopy-output-geometry ((output cf-output))
  "The frame size of OUTPUT, or NIL when it has no target behind it.

Answers WIDTH and HEIGHT in layout coordinates and the output's SCALE, so a
capture's buffer is the target's own device size.  NIL for an output that was
announced but never given a target by a backend."
  (let ((state (cf-output-state output)))
    (when (and state (output-target state))
      (values (output-width state)
              (output-height state)
              (max 1 (output-scale state))))))

(defmethod srv:screencopy-frame-octets ((output cf-output) &key overlay-cursor)
  "The pixels of the frame this compositor last drew for OUTPUT, or NIL.

A frame that is due is drawn first, so a capture taken between a client's commit
and the next idle render reports the committed pixels rather than the previous
ones.  The octets are that output's target, packed row by row, with its own width
and height in device pixels; a nested session's target is the parent's buffer,
which is exactly what the parent is showing.

OVERLAY-CURSOR is accepted and not acted on: the frame contains the pointer
exactly when the scene drew the pointer there, so a capture cannot remove what the
screen is showing.  The argument is part of the seam because a compositor that
renders a capture into a scratch target can honour it."
  (declare (ignore overlay-cursor))
  (let* ((compositor (cf-output-compositor output))
         (state (cf-output-state output)))
    (when (and state (output-target state))
      (when (compositor-dirty-p compositor)
        (render-frame compositor))
      (let ((target (output-target state)))
        (when target
          (values (render:target-octets-copy target)
                  (render:target-width target)
                  (render:target-height target)
                  (* 4 (render:target-width target))))))))

(defun make-headless-compositor (&key (width 256) (height 256) (scale 1)
                                      (display-name (uiop:getenv "WAYLAND_DISPLAY"))
                                      (runtime-dir (uiop:getenv "XDG_RUNTIME_DIR"))
                                      (background #xFF000000)
                                      (reactor nil)
                                      (renderer nil)
                                      (scanout-formats nil)
                                      (scanout-device nil)
                                      (main-device nil)
                                      (compositor-class 'headless-compositor))
  "A display offering wl_compositor, wl_shm, wl_output and xdg_wm_base, rendering
into memory.

Returns the compositor.  The display is `(compositor-display ...)` and
`(render-frame ...)` draws the current state.

WIDTH and HEIGHT are the output's layout size, in layout coordinates, and default to
256 by 256; SCALE is device pixels per layout coordinate and defaults to 1.  The
target is WIDTH x SCALE by HEIGHT x SCALE device pixels.  BACKGROUND is the
premultiplied 0xAARRGGBB colour the target is cleared to, #xFF000000 by default.
DISPLAY-NAME and RUNTIME-DIR name the socket the compositor listens on and default to
the WAYLAND_DISPLAY and XDG_RUNTIME_DIR environment variables.  REACTOR is the
wayland.reactor to drive the frame clock on, and a new one is made when it is NIL.
RENDERER is the renderer to draw with, and the reference renderer is made when it is
NIL; every target this compositor makes, now or after a resize, comes from it.

COMPOSITOR-CLASS is the class of the object returned: a compositor (cl-tinywl,
rattoon) subclasses HEADLESS-COMPOSITOR and passes its own class, which is how policy
-- placement, what a pointer press means, what a key does -- is added to the framework
without a hook table (classes, not vtables).

SCANOUT-FORMATS is the primary plane's (FOURCC . MODIFIERS) table when the caller has
a screen.  It narrows what a client is told it may allocate to what that plane will
scan, so the client's own choice decides between direct scanout and compositing
instead of the difference being discovered after the buffer arrives.

SCANOUT-DEVICE and MAIN-DEVICE are two dev_t values -- the card's and its render
node's -- and what they buy is dma-buf feedback objects at v5 in place of the v3
format events.  A caller with no screen and no GPU device passes neither, and the
global stays at version 3 rather than naming a device that does not exist."
  (let* ((display (srv:make-display :display-name display-name
                                               :runtime-dir runtime-dir
                                               :reactor (or reactor
                                                             (wayland.reactor:make-reactor))))
         (seat (srv:make-seat display
                              :name "seat0"
                              :capabilities (logior srv:+wl-seat-capability-pointer+
                                                    srv:+wl-seat-capability-keyboard+)))
         (scale (max 1 scale))
         (renderer (or renderer (render:reference-renderer)))
         (compositor (make-instance compositor-class
                                    :display display
                                    :background background
                                    :seat seat
                                    :renderer renderer
                                    :scene (scene:make-scene width height :scale scale))))
    (setf (srv:display-compositor display) compositor)
    ;; The first output, announced through its own wl_output global.  It is the one
    ;; COMPOSITOR-WIDTH, COMPOSITOR-TARGET and the frame readback answer about; more
    ;; outputs are ADD-HEADLESS-OUTPUT's job.
    (make-headless-output compositor
                          :name "HEADLESS-1"
                          :x 0 :y 0
                          :width width :height height :scale scale
                          :primary-p t)
    ;; wl_compositor version 4: v3 is the lowest version that lets a real
    ;; pointer-using client connect (weston's window.c binds 3 unconditionally) and
    ;; adds set_buffer_scale, which is honoured.  v4 adds damage_buffer, which this
    ;; compositor converts to surface coordinates at commit time; waybar, swaybg and
    ;; swaylock all bind 4 and refuse anything lower.
    (srv:add-global display
                               :interface "wl_compositor"
                               :version 4
                               :resource-class 'cf-compositor
                               :bind (lambda (resource)
                                       ;; Surfaces this client creates are
                                       ;; CF-SURFACE, whose commits reach the
                                       ;; renderer (configured classes).
                                       (setf (srv:compositor-surface-class resource)
                                             'cf-surface)
                                       (setf (cf-compositor-headless resource) compositor)))
    ;; Sub-surface compositing: a client's own surface tree inside one of its
    ;; windows -- a video surface beside its decorations, a bar's popup.  The state
    ;; machine and the commit rule are the server's SUBCOMPOSITOR.LISP; placing the
    ;; children and ordering them in the scene is this file.
    (srv:add-subcompositor-global display)
    (srv:add-global display
                               :interface "wl_shm"
                               :version 1
                               :resource-class 'srv:shm
                               :bind #'srv:send-shm-formats)
    ;; The dma-buf path.  A global is a promise: a pixman session cannot import a
    ;; dma-buf, so it must not offer the interface at all, and ADD-DMABUF-GLOBAL answers
    ;; NIL rather than registering one.  SCANOUT-FORMATS, when the caller has a screen,
    ;; narrows what a client is told it may allocate to what that screen's primary plane
    ;; will scan: a client chooses from this list, so a layout it cannot pick is a
    ;; buffer that can only ever be composited.
    (dmabuf:add-dmabuf-global display renderer
                               :scanout-formats scanout-formats
                               :scanout-device scanout-device
                               :main-device main-device)
    ;; xdg_wm_base version 2 adds only the tiled_left/right/top/bottom state values,
    ;; with no new request or event; xwayland-satellite 0.8 requires at least 2.
    (srv:add-global display
                               :interface "xdg_wm_base"
                               :version 2
                               :resource-class 'srv:xdg-wm-base
                               :bind (lambda (resource)
                                       (setf (compositor-shells compositor)
                                             (cons resource
                                                   (compositor-shells compositor)))))
    ;; Server-side decoration negotiation.  A client that binds it can ask for the
    ;; compositor's frames or its own; one that never binds it has no preference, and
    ;; the policy default applies.  The compositor is told through
    ;; TOPLEVEL-DECORATION-MODE-CHANGED, which is a no-op here.
    (srv:add-global display
                    :interface "zxdg_decoration_manager_v1"
                    :version 1
                    :resource-class 'srv:zxdg-decoration-manager-v1)
    ;; Layer surfaces: panels, wallpapers, notifications and lock screens.  The
    ;; protocol's state machine is the server's; where a surface goes is this
    ;; compositor's placement policy, in LAYER-SHELL.LISP.
    (srv:add-layer-shell-global display)
    ;; Idle inhibition: a client asking that the output not blank or lock while
    ;; it shows something that needs watching.  Nothing consults the answer yet
    ;; because there is no idle timer; IDLE-INHIBITED-P is the state one will
    ;; read.  The protocol lives in the server's IDLE-INHIBIT.LISP.
    (srv:add-idle-inhibit-manager-global display)
    ;; Presentation timing: a client asks when a commit's pixels became visible and
    ;; this compositor answers from the frame that drew them, naming the output the
    ;; client bound.  The protocol state machine is the server's.
    (srv:add-presentation-global display)
    ;; Colour management: clients declare their content's encoding and learn the
    ;; output's description, which the renderer tone-maps between.
    (srv:add-color-management-global display)
    ;; Tearing control: a client marks a surface as suitable for asynchronous
    ;; presentation, and the renderer/backend honours it when the surface's frame
    ;; fills the output and the card allows an async flip.
    (srv:add-tearing-control-manager-global display)
    ;; Pointer constraints: a client locks its pointer or confines it to a region of
    ;; one of its surfaces, and the state machine is the server's.  The framework's
    ;; pointer path freezes or clamps the scene cursor; relative motion shares the
    ;; pointer's focus and carries the device's own deltas (D266, D267).
    (srv:add-pointer-constraints-global display)
    (srv:add-relative-pointer-manager-global display)
    ;; Pointer gestures: semantic touchpad swipe, pinch and hold events reach the
    ;; client whose pointer has focus, through the gesture objects it made for it.
    (srv:add-pointer-gestures-global display)
    ;; Tablets, their tools and their pads: tablet-v2's per-seat objects and
    ;; the events the framework delivers from libinput or a virtual device.
    (srv:add-tablet-manager-global display)
    ;; Text input and input methods: the application's text field state, the
    ;; input method client's context, and the on-screen keyboard's panel surfaces.
    ;; The bridge that activates a context and translates its commit and preedit
    ;; strings into text-input events lives in INPUT-METHOD.LISP.
    (srv:add-text-input-manager-global display)
    (srv:add-input-method-global display)
    (srv:add-input-panel-global display)
    ;; Named cursor shapes: a client names a CSS cursor and this compositor draws its
    ;; own picture for it.  The state machine is the server's; the art is
    ;; CURSOR-SHAPE.LISP.
    (srv:add-cursor-shape-manager-global display)
    ;; Logical output geometry, fractional scale and crop-and-scale viewports.
    ;; All three describe the same surface/output geometry the renderer already
    ;; knows; their state machines are the server's.
    (srv:add-xdg-output-manager-global display)
    (srv:add-fractional-scale-manager-global display)
    (srv:add-viewporter-global display)
    ;; Screen capture: a screenshot or recorder asks for an output's pixels and gets
    ;; the frame this compositor last drew, in a wl_shm buffer it allocated.  The
    ;; protocol lives in the server's WLR-SCREENCOPY.LISP; the pixels and the output's
    ;; geometry are the two methods above.
    (srv:add-screencopy-manager-global display)
    ;; Activation tokens: a launcher hands another client the right to raise itself,
    ;; and this compositor shows and focuses the window it names.  The state machine
    ;; is the server's XDG-ACTIVATION.LISP.
    (srv:add-activation-global display)
    ;; The taskbar's view of the windows: a list, their titles and application ids,
    ;; and requests to activate, close, fullscreen, maximize or minimize one.  The
    ;; objects are the server's FOREIGN-TOPLEVEL.LISP; what a request does is here.
    (srv:add-foreign-toplevel-manager-global display)
    ;; The session lock: a privileged client asks to take the session over, hides
    ;; everything but its own surfaces, and decides when to unlock.  The state
    ;; machine is the server's SESSION-LOCK.LISP; blanking, drawing and focus are
    ;; this framework's policy, in SESSION-LOCK.LISP here.
    (srv:add-session-lock-manager-global display)
    ;; The seat is advertised at version 4: capabilities and name, keymap and
    ;; repeat_info, pointer and keyboard events.  The keymap is generated from the
    ;; framework's own table, so nothing here links libxkbcommon.
    (srv:add-seat-global display seat)
    ;; The data device.  It is not a nicety: GDK binds wl_seat only once it has seen
    ;; wl_compositor *and* wl_data_device_manager, so a compositor without this global
    ;; hands every GTK client a window it cannot type into.
    (srv:add-data-device-manager-global display)
    ;; Primary selection is X11's middle-click clipboard; a toolkit that offers
    ;; it binds this global and a click pastes without Ctrl+V.  Data-control is
    ;; the clipboard manager's view of both selections; this server has no
    ;; privilege separation yet, so the global is offered to every client.
    (srv:add-primary-selection-manager-global display)
    (srv:add-data-control-manager-global display)
    (setf (compositor-keymap compositor) (input:default-keymap))
    (srv:set-seat-keymap seat (input:keymap-text (compositor-keymap compositor))
                         :repeat-rate 25 :repeat-delay 600)
    ;; Three default bindings, installed here because this compositor is the
    ;; tinywl-shaped default.  A compositor removes them or adds its own.
    (setf (compositor-keybindings compositor) (kb:make-keybinding-table))
    (add-keybinding compositor "Escape" (lambda () (stop-compositor compositor))
                    :modifiers input:+modifier-mod1+
                    :description "quit")
    (add-keybinding compositor "F1" (lambda () (cycle-views compositor))
                    :modifiers input:+modifier-mod1+
                    :description "cycle views")
    (add-keybinding compositor "Tab" (lambda () (focus-stack-cycle compositor))
                    :modifiers input:+modifier-mod1+
                    :description "cycle focus")
    (render:fill-target (compositor-target compositor) background)
    compositor))

;;; ---------------------------------------------------------------------------
;;; The scene: placement, stacking, and the node behind a surface
;;; ---------------------------------------------------------------------------
;;
;; Every committed surface is a node in the scene, and the scene is what gets drawn: a
;; node per mapped surface, with a position the compositor chooses.  The commit-order
;; list is kept for reporting, not for drawing, because commit order is not stacking --
;; treating it as stacking makes two redrawing clients change places several times a
;; second.

(defparameter +placement-step+ 32
  "How far a new toplevel steps down and right from the previous one.

A cascade is the simplest placement that is visibly a cascade, and it starts at the
origin so the first window lands where a client and a test both expect it; a policy
that puts every window at (0,0) makes hit testing impossible to demonstrate.  A real
placement policy belongs to a compositor's ON-NEW-TOPLEVEL, not to the framework's
default.")

(defun advance-placement (compositor output)
  "Move OUTPUT's cascade one step down and right, within the area the layers leave.

The area is the one exclusive zones leave rather than the output: a cascade that walks
under a bar puts the next window where nobody can see it.  Each output has its own
cascade, so a window on the second output does not chase one on the first."
  (multiple-value-bind (x y width height)
      (layer-usable-area compositor :output output)
    (declare (ignore x y))
    (let ((limit-x (max 1 (- width 64)))
          (limit-y (max 1 (- height 64))))
      (setf (output-placement-x output)
            (mod (+ (output-placement-x output) +placement-step+) limit-x)
            (output-placement-y output)
            (mod (+ (output-placement-y output) +placement-step+) limit-y)))))

(defun output-for-new-window (compositor)
  "The output a newly mapped window goes on: the one under the pointer.

That is the placement a person expects -- the window appears where they are looking --
and it needs no configuration.  A pointer outside every output, which a synthetic
event can produce, answers the primary output."
  (let ((cursor (scene:scene-cursor (compositor-scene compositor))))
    (output-at compositor (scene:node-x cursor) (scene:node-y cursor))))

(defgeneric initial-window-size (compositor surface)
  (:documentation
   "The size, as two values, that COMPOSITOR is about to give SURFACE's window, or NIL.

Asked once per window, before the client has drawn anything and while the window's
initial configure is being written: the answer goes into that configure, so the client's
first buffer is already the size its slot will be (D246).  A compositor that answers
places the window here first -- ENSURE-SCENE-NODE is the framework's placement, and it
runs the compositor's own ON-NEW-TOPLEVEL -- because the slot comes from the layout and
the layout cannot place a window it does not have.

The default answers NIL, \"no opinion\": the client is then told 0x0, chooses a size of
its own, and is resized after it maps.  That is one round trip of a window drawn at the
wrong size, so a compositor with a slot to offer should answer.")
  (:method ((compositor headless-compositor) surface)
    (declare (ignore compositor surface))
    (values nil)))

(defgeneric on-new-toplevel (compositor surface)
  (:documentation
   "SURFACE is a window that needs a place: give it a node and a place, and return that
node.

Usually that is its first mapped commit.  A compositor that sizes a window before it draws
calls ENSURE-SCENE-NODE from its INITIAL-WINDOW-SIZE instead, and this runs one commit
earlier -- with no buffer, and in a group that will show it when it draws (D246).

The default method gives it the next cascade position and puts it on top of the
stack.  Creating the node and remembering it on the surface stays the framework's
job, so a compositor specialises this to choose *where* a window belongs -- a
workspace, a layout or a rule (docs/framework.md §9) -- and CALL-NEXT-METHOD still
places a window that needs no special treatment.")
  (:method ((compositor headless-compositor) surface)
    ;; A window belongs to one output, and it is the one it was placed on: a
    ;; window that is dragged to the other side of a gap keeps its output unless a
    ;; policy moves it, because "which output" decides its scale and its zones.
    (let ((output (or (surface-output-state surface)
                      (output-for-new-window compositor))))
      (setf (surface-output surface) output)
      (multiple-value-bind (usable-x usable-y usable-width usable-height)
          (layer-usable-area compositor :output output)
        (declare (ignore usable-width usable-height))
        (let ((x (+ usable-x (output-placement-x output)))
              (y (+ usable-y (output-placement-y output))))
          (advance-placement compositor output)
          (let ((node (scene:scene-add-node (compositor-scene compositor)
                                            (scene:make-buffer-node surface)
                                            :x x :y y)))
            (setf (surface-scene-node surface) node)
            ;; A window that asked to be fullscreen before its first commit has already
            ;; been configured at the output's size, so the cascade must not undo that:
            ;; the node goes to the usable origin.  Nothing is remembered as a place to
            ;; return to, because the window has never been anywhere else (a request
            ;; after the first commit does record one, in the hook below).
            (let* ((shell (srv:surface-shell-surface surface))
                   (role (and shell (srv:xdg-surface-role shell))))
              (when (and (typep role 'srv:xdg-toplevel)
                         (srv:xdg-toplevel-fullscreen-p role))
                (scene:set-node-position node usable-x usable-y)))
            ;; A window maps after the panels that were already there, so the top of
            ;; the stack would put it over them.  It joins the windows' band instead.
            (raise-window-with-popups compositor node)
            (srv:log-message :debug "client ~D: surface ~D placed at (~D, ~D) on ~A"
                             (srv:client-id (srv:resource-client surface))
                             (srv:resource-id surface) x y (output-name output))
            ;; A window that is now on screen is a toplevel a taskbar should know
            ;; about.  The announcement is idempotent, so a compositor that overrides
            ;; this and calls CALL-NEXT-METHOD gets exactly one.
            (let* ((shell (srv:surface-shell-surface surface))
                   (role (and shell (srv:xdg-surface-role shell))))
              (when (typep role 'srv:xdg-toplevel)
                (srv:announce-foreign-toplevel (compositor-display compositor) role)))
            node))))))

(defgeneric on-new-layer-surface (compositor surface layer-surface)
  (:documentation
   "SURFACE has just mapped as LAYER-SURFACE: give it a node and return it.

The default creates the node at the scene origin.  A compositor with a placement
policy -- layers, anchors, margins and exclusive zones -- specialises this to put the
node where the protocol's state says; the framework still owns the node, its record on
the surface and the pruning when the surface goes away.")
  (:method ((compositor headless-compositor) surface layer-surface)
    ;; A layer surface belongs to the output its client named, or to the one under the
    ;; pointer: its exclusive zone shrinks that output and no other.
    (setf (surface-output surface)
          (or (let ((named (srv:layer-surface-output layer-surface)))
                (and named (cf-output-state named)))
              (output-for-new-window compositor)))
    (let ((node (scene:scene-add-node (compositor-scene compositor)
                                      (scene:make-buffer-node surface)
                                      :x (output-x (surface-output surface))
                                      :y (output-y (surface-output surface)))))
      (setf (surface-scene-node surface) node)
      (srv:log-message :debug "client ~D: surface ~D mapped as a layer surface (~A ~S) on ~A"
                       (srv:client-id (srv:resource-client surface))
                       (srv:resource-id surface)
                       (srv:layer-surface-layer layer-surface)
                       (srv:zwlr-layer-surface-v1-namespace layer-surface)
                       (output-name (surface-output surface)))
      node)))

(defgeneric on-new-lock-surface (compositor surface lock-surface)
  (:documentation
   "SURFACE has just mapped as LOCK-SURFACE: give it a node and return that node.

A lock surface covers an output, so the default places its node at the scene
origin; the policy that covers the output's rectangle and draws it above everything
is in SESSION-LOCK.LISP.  The framework still owns the node, its record on the
surface, and the pruning when the surface goes away.")
  (:method ((compositor headless-compositor) surface lock-surface)
    ;; A lock surface covers exactly the output it names, so it belongs to that output
    ;; and starts at its origin; the locked session's policy draws it above everything.
    (let* ((named (srv:ext-session-lock-surface-v1-output lock-surface))
           (output (or (and named (cf-output-state named))
                       (output-for-new-window compositor))))
      (setf (surface-output surface) output)
      (let ((node (scene:scene-add-node (compositor-scene compositor)
                                        (scene:make-buffer-node surface)
                                        :x (output-x output) :y (output-y output))))
        (setf (surface-scene-node surface) node)
        node))))

(defgeneric on-new-subsurface (compositor surface subsurface)
  (:documentation
   "SURFACE has mapped as SUBSURFACE's surface: give it a node and return that node.

A sub-surface is placed relative to its parent rather than by the compositor's window
policy, so the default node starts at the parent's position plus the sub-surface's
committed offset.  The real placement, the visibility and the stacking order are
SYNC-SUBSURFACE-NODES's job once per frame, because the parent may move and the state
only becomes current at the parent's commit.  The framework owns the node, its record
on the surface, and the pruning when the surface goes away.")
  (:method ((compositor headless-compositor) surface subsurface)
    (let ((node (scene:scene-add-node (compositor-scene compositor)
                                      (scene:make-buffer-node surface))))
      (setf (surface-scene-node surface) node)
      (let* ((parent (srv:subsurface-parent subsurface))
             (parent-node (and parent (surface-scene-node parent))))
        (if parent-node
            (multiple-value-bind (x y) (srv:subsurface-position subsurface)
              (scene:set-node-position node
                                       (+ (scene:node-x parent-node) x)
                                       (+ (scene:node-y parent-node) y)))
            ;; No parent node yet: the frame that knows where the parent is places
            ;; it, and until then it must not be drawn at the origin.
            (setf (scene:node-visible-p node) nil)))
      (srv:log-message :debug
                       "client ~D: surface ~D mapped as a sub-surface of ~D"
                       (srv:client-id (srv:resource-client surface))
                       (srv:resource-id surface)
                       (srv:resource-id (srv:subsurface-parent subsurface)))
      node)))

;;; ---------------------------------------------------------------------------
;;; Fullscreen: the window is the screen
;;; ---------------------------------------------------------------------------
;;
;; cf knows its one output's size, so it can answer the half of a fullscreen request
;; the protocol layer cannot: the window goes to the output's origin and the configure
;; asks for the output's *layout* size, COMPOSITOR-WIDTH, which is the mode divided by
;; the output scale.  Nothing here resizes a client's buffer, because the buffer is the
;; client's: the configure is the only way to ask for a bigger one, and a client that
;; ignores it stays small and is simply composited.  Direct scanout's refusal list
;; covers the same case from the other side.

(defun surface-compositor (surface)
  "The HEADLESS-COMPOSITOR that owns SURFACE, or NIL while it has no owner.

The link is the one WL_COMPOSITOR.CREATE_SURFACE makes: a surface's owner is the
client, and the client's headless slot is the compositor it connected to.  A surface
made without a session -- a test's -- answers NIL, which is why every caller treats the
answer as \"no policy to ask\"."
  (let ((owner (srv:surface-owner surface)))
    (and owner (cf-compositor-headless owner))))

(defun fullscreen-compositor-of (surface)
  "The HEADLESS-COMPOSITOR that owns SURFACE, or NIL while it has no owner."
  (surface-compositor surface))

(defmethod srv:toplevel-fullscreen-requested ((surface cf-surface) toplevel output)
  "A client asked for the screen: put its window in the usable area of its output.

OUTPUT is the wl_output the client named, or NIL for 'the one it is on'.  A fullscreen
window fills the area the layer shells leave on that output, so a bar stays visible and
the window's top row is not under it.  A compositor that would rather give the whole
output to the client specialises this and asks for the output's size instead."
  (let ((compositor (fullscreen-compositor-of surface)))
    (if (null compositor)
        (call-next-method)
        (let ((state (or (and output (cf-output-state output))
                         (surface-output surface))))
          (setf (surface-output surface) state)
          (multiple-value-bind (usable-x usable-y usable-width usable-height)
              (layer-usable-area compositor :output state)
            (let ((node (surface-scene-node surface)))
              (when (and node (null (surface-fullscreen-origin surface)))
                (setf (surface-fullscreen-origin surface)
                      (multiple-value-list (scene:node-position node)))
                (scene:set-node-position node usable-x usable-y))
              (srv:set-toplevel-fullscreen toplevel usable-width usable-height)
              (srv:log-message :info "client ~D: surface ~D fullscreen at ~Dx~D~@[ (~D, ~D)~] on ~A"
                               (srv:client-id (srv:resource-client surface))
                               (srv:resource-id surface)
                               usable-width usable-height
                               (unless (and (zerop usable-x) (zerop usable-y))
                                 usable-x)
                               (unless (and (zerop usable-x) (zerop usable-y))
                                 usable-y)
                               (output-name state))
              (srv:notify-foreign-toplevel-state toplevel)
              (request-frame compositor)
              t))))))

(defmethod srv:toplevel-fullscreen-ended ((surface cf-surface) toplevel)
  (let ((compositor (fullscreen-compositor-of surface))
        (origin (surface-fullscreen-origin surface))
        (node (surface-scene-node surface)))
    (when (and node origin)
      (scene:set-node-position node (first origin) (second origin)))
    (setf (surface-fullscreen-origin surface) nil)
    (srv:notify-foreign-toplevel-state toplevel)
    (when compositor (request-frame compositor))
    nil))

(defun popup-parent-geometry (popup)
  "Where POPUP's parent geometry starts, in output space; two values or NIL.

NIL when the parent has no scene node yet: a popup whose parent has not mapped has
nothing to be placed against, and guessing (0, 0) would draw a menu in the corner.  The
parent is an xdg_surface or a layer surface; POPUP-PARENT-SURFACE answers either."
  (let* ((parent-surface (srv:popup-parent-surface popup))
         (parent-node (and parent-surface (surface-scene-node parent-surface))))
    (when parent-node
      (multiple-value-bind (geometry-x geometry-y width height)
          (grab:node-geometry parent-node)
        (declare (ignore width height))
        (values (+ (scene:node-x parent-node) geometry-x)
                (+ (scene:node-y parent-node) geometry-y))))))

(defun sync-popup-node (surface)
  "Put SURFACE's popup node where its configure and its parent say it belongs.

Asked every frame (SYNC-POPUP-POSITIONS) rather than only when the configure arrives:
the parent can move under the popup -- a drag, a resize, a cycle -- and a menu that
does not follow its window is a menu over the wrong thing.  The pointer's image is
answered the same way: the frame asks, rather than waiting for an event that may never
come."
  (let* ((node (surface-scene-node surface))
         (shell (srv:surface-shell-surface surface))
         (popup (and shell (srv:xdg-surface-role shell))))
    (when (and node (typep popup 'srv:xdg-popup))
      (let ((geometry (srv:xdg-popup-geometry popup)))
        (when geometry
          (multiple-value-bind (parent-x parent-y) (popup-parent-geometry popup)
            (when parent-x
              (destructuring-bind (x y width height) geometry
                (declare (ignore width height))
                ;; The configure's (x, y) is the popup's *window geometry* origin;
                ;; the node draws the buffer, which may start earlier (a shadow).
                (multiple-value-bind (own-x own-y) (grab:node-geometry node)
                  (scene:set-node-position node
                                           (- (+ parent-x x) own-x)
                                           (- (+ parent-y y) own-y)))))))))))

(defun sync-popup-positions (compositor)
  "Re-place every mapped popup.  Runs once per frame, before the draw."
  (dolist (surface (compositor-surfaces compositor))
    (when (srv:surface-mapped-p surface)
      (let ((shell (srv:surface-shell-surface surface)))
        (when (and shell (eq :popup (srv:xdg-surface-role-name shell)))
          (sync-popup-node surface))))))

(defun sync-subsurface-node (compositor subsurface parent-x parent-y parent-visible-p)
  "Place one sub-surface and its own children; returns the flat node run bottom to top.

PARENT-X and PARENT-Y are the parent surface's origin in output space, so the
sub-surface's committed offset is added to them.  A sub-surface is visible only when
its parent is and it has a buffer of its own, which is the protocol's mapping rule
applied to a tree.  Returns NIL when the surface has no node."
  (let* ((surface (srv:subsurface-surface subsurface))
         (node (and surface (surface-scene-node surface))))
    (if (null node)
        nil
        (multiple-value-bind (offset-x offset-y) (srv:subsurface-position subsurface)
          (let ((x (+ parent-x offset-x))
                (y (+ parent-y offset-y))
                (visible (and parent-visible-p
                              (srv:surface-mapped-p surface))))
            (scene:set-node-position node x y)
            (setf (scene:node-visible-p node) visible)
            (sync-subsurface-tree compositor surface x y visible))))))

(defun sync-subsurface-tree (compositor surface origin-x origin-y visible-p)
  "Place SURFACE's sub-surfaces and return the node run they form with SURFACE's own.

The run is the nodes of the sub-surfaces below SURFACE, then SURFACE's node, then the
sub-surfaces above it, each with its own descendants in the protocol's order.  It is
handed to SCENE-ORDER-NODES so the run is contiguous in the scene's root and SURFACE's
node keeps the place the compositor gave it.  A surface with no node is invisible, and
so are its children."
  (let* ((node (surface-scene-node surface))
         (visible-p (and visible-p node))
         (below (srv:surface-subsurfaces-below surface))
         (above (srv:surface-subsurfaces-above surface)))
    (if (and (null below) (null above))
        (if node (list node) nil)
        (let ((run nil))
          (dolist (subsurface below)
            (setf run (append run (sync-subsurface-node compositor subsurface
                                                        origin-x origin-y visible-p))))
          (when node (setf run (append run (list node))))
          (dolist (subsurface above)
            (setf run (append run (sync-subsurface-node compositor subsurface
                                                        origin-x origin-y visible-p))))
          (when (and node (> (length run) 1))
            (scene:scene-order-nodes (compositor-scene compositor) run node))
          run))))

(defun sync-subsurface-nodes (compositor)
  "Place every surface tree's sub-surfaces where the protocol's state says.

Runs once per frame before the draw, for the same reason SYNC-POPUP-POSITIONS does:
a sub-surface's position is a function of its parent's, and the parent may have moved
(by policy, a drag or a layout) since the last frame.  It also sets each sub-surface's
visibility from its parent's and orders the run in the scene, which is what makes a
sub-surface draw above the surface it belongs to rather than at the top of the stack."
  (dolist (surface (compositor-surfaces compositor))
    (when (and (null (srv:surface-subsurface surface))
               (or (srv:surface-subsurfaces-below surface)
                   (srv:surface-subsurfaces-above surface)))
      (let ((node (surface-scene-node surface)))
        (if node
            (multiple-value-bind (x y) (scene:node-position node)
              (sync-subsurface-tree compositor surface x y (scene:node-visible-p node)))
            ;; The parent is not on screen: its children must not be either.
            (sync-subsurface-tree compositor surface 0 0 nil))))))

;;; ---------------------------------------------------------------------------
;;; A window's picture is its surface tree
;;; ---------------------------------------------------------------------------
;;
;; A window is not one buffer.  A client may paint its content into a sub-surface --
;; a browser does, and leaves its toplevel buffer as chrome with a transparent hole
;; where the page goes -- so a picture of the surface's own buffer is a title bar over
;; nothing.  What the screen shows is the run SYNC-SUBSURFACE-NODES orders: the
;; sub-surfaces below, the surface's node, the sub-surfaces above.
;;
;; A picture is that run drawn into a target of its own, and it is built from the same
;; draw items a frame draws (SCENE:COLLECT-DRAW-ITEMS then SCENE:DRAW-ITEM), which is
;; what keeps it from becoming a second opinion about the same window.  The copy has to
;; exist because a thumbnail is a constant: a picture drawn straight from the client's
;; buffer changes whenever the client draws, and repaints the panel with it (D52).

(defun collect-window-items (surface origin-x origin-y scale items)
  "Push SURFACE's tree's draw items onto ITEMS, bottom to top; return ITEMS.

ORIGIN-X and ORIGIN-Y are the window's own top-left in layout coordinates, so every item
comes out relative to it, and SCALE is the ratio of device pixels to layout coordinates
for the picture -- not the output's scale, because a picture is smaller than the window it
shows.

The order is the protocol's, the same one SYNC-SUBSURFACE-TREE gives the frame.  A node's
visibility is ignored: a window on a workspace that is not showing is what an overlay is
for, and what it would look like is what its nodes say."
  (dolist (subsurface (srv:surface-subsurfaces-below surface))
    (setf items (collect-window-items (srv:subsurface-surface subsurface)
                                      origin-x origin-y scale items)))
  (let ((node (surface-scene-node surface)))
    (when node
      (setf items (scene:collect-draw-items node (- origin-x) (- origin-y) scale items
                                           :include-hidden t))))
  (dolist (subsurface (srv:surface-subsurfaces-above surface))
    (setf items (collect-window-items (srv:subsurface-surface subsurface)
                                      origin-x origin-y scale items)))
  items)

(defun drawable-picture-item-p (item renderer)
  "True when ITEM can be drawn by RENDERER: a picture is only drawn from pixels it can read.

A buffer that is not drawable, or a dma-buf under a renderer that cannot import one, is
left out rather than signalled.  A frame trusts BUFFER-USABLE-P because it draws only what
the session advertised; a snapshot is asked for a specific renderer, which may be the
reference one, and a window whose every item was left out has no picture at all."
  (if (eq (scene:draw-item-kind item) :buffer)
      (let ((buffer (scene:draw-item-buffer item)))
        (and (render:buffer-drawable-p buffer)
             (or (not (typep buffer 'render:dmabuf-buffer))
                 (render:renderer-dmabuf-p renderer))))
      t))

(defun snapshot-window (surface width height &key (scale 1) renderer)
  "Return SURFACE's window -- the surface and its sub-surfaces -- into a WIDTH x HEIGHT box.

SURFACE is the window's toplevel surface, WIDTH and HEIGHT the layout box the picture is
drawn in, SCALE the output scale and RENDERER the renderer the session draws its frames
with, which defaults to the reference renderer (NIL means that too).  A 72x48 box on a
scale-2 output becomes a 144x96 picture: the resolution it will be drawn at, never more
and never less, so drawing it later is a 1:1 copy with no filter.

RENDERER is not a detail.  A client's buffer is drawn by the renderer that imported it, and
the two answer differently: the reference renderer draws wl_shm and refuses a dma-buf, a
GPU renderer draws both.  A buffer RENDERER cannot draw is the same answer as no pixels,
which is why the capability is asked of each item before it is drawn.

Returns (values OCTETS PIXEL-WIDTH PIXEL-HEIGHT), premultiplied ARGB8888 at the output's
resolution for that box, or NIL when there is nothing to draw."
  (let ((node (and surface (surface-scene-node surface))))
    (when node
      (let* ((renderer (or renderer (render:reference-renderer)))
             (device-width (max 1 (round (* width scale))))
             (device-height (max 1 (round (* height scale))))
             (item-scale (/ device-width (max 1 (scene:node-width node))))
             (target (render:make-target device-width device-height :renderer renderer)))
        (unwind-protect
             (multiple-value-bind (origin-x origin-y) (scene:node-position node)
               (let ((items (collect-window-items surface origin-x origin-y
                                                  item-scale nil)))
                 (let ((drawn 0))
                   (dolist (item (nreverse items))
                     (when (drawable-picture-item-p item renderer)
                       (scene:draw-item target item)
                       (incf drawn)))
                   (when (plusp drawn)
                     (values (render:target-octets-copy target)
                             device-width device-height)))))
          (render:destroy-target target))))))

(defmethod srv:surface-subsurface-lost ((surface cf-surface))
  "The sub-surface role went away: stop drawing SURFACE at its old place.

Called when the wl_subsurface is destroyed or the parent surface died, both of which
unmap the surface immediately.  The surface keeps its id and its pixels; what is gone
is the association that decided where they were drawn.  Returns NIL."
  (let ((compositor (fullscreen-compositor-of surface)))
    (when compositor
      (forget-surface compositor surface)))
  nil)

(defun popup-nodes-of (compositor node)
  "The nodes of NODE's window's popups, bottom to top (the protocol's stacking)."
  (declare (ignore compositor))
  (let* ((surface (and (typep node 'scene:buffer-node) (scene:buffer-node-surface node)))
         (shell (and surface (srv:surface-shell-surface surface)))
         (toplevel (and shell (srv:xdg-surface-role shell))))
    (when (typep toplevel 'srv:xdg-toplevel)
      (loop for popup in (srv:xdg-toplevel-popups toplevel)
            for popup-surface = (let ((popup-shell (srv:xdg-popup-shell-surface popup)))
                                  (and popup-shell (srv:xdg-surface-surface popup-shell)))
            for popup-node = (and popup-surface (surface-scene-node popup-surface))
            when popup-node collect popup-node))))

(defun layer-above-windows-node (compositor)
  "The lowest root child in a layer above ordinary windows, or NIL.

The top and overlay layers are drawn above windows by the protocol, so a window and its
popups belong directly below the first such node.  NIL means there is no layer surface
above the windows, so the top of the stack is the windows' own."
  (find-if (lambda (node) (>= (layer-node-rank compositor node) 3))
           (scene:node-children (scene:scene-root (compositor-scene compositor)))))

(defun raise-window-with-popups (compositor node)
  "Raise NODE and keep its window's popups above it; returns NODE.

A menu is not a window with its own place in the stack: it belongs to the window it
dropped from.  Raising the window alone would bury its menu; raising the menu alone
would be true only until the next click raised the window.  The whole run stops below
the top and overlay layers rather than at the top of the stack: the root's order is
only a list, so raising a window is what would otherwise put it over a panel, and a
click is not allowed to do that.  Layers of the same rank keep their order."
  (let* ((scene (compositor-scene compositor))
         (boundary (layer-above-windows-node compositor))
         (run (cons node (popup-nodes-of compositor node))))
    (if boundary
        ;; Insert last member first, each directly below the boundary, so the run
        ;; ends up in order with the window at its bottom.
        (dolist (member (reverse run))
          (scene:scene-place-node-below scene member :below boundary
                                        :x (scene:node-x member)
                                        :y (scene:node-y member)))
        (progn
          (scene:node-raised node)
          (dolist (popup-node (cdr run))
            (scene:node-raised popup-node))))
    node))

(defgeneric on-new-popup (compositor surface popup)
  (:documentation
   "SURFACE has just mapped with the popup role: give it a node where its configure
and its parent say it goes.

The default places it at the parent's window-geometry origin plus the configure's
(x, y), the position the protocol layer already computed and sent, and puts it on top
of the stack.  Creating the node and remembering it stays the framework's job; a
compositor specialises this only to change *where* a child window belongs
(docs/framework.md §9).")
  (:method ((compositor headless-compositor) surface popup)
    (let ((node (scene:scene-add-node (compositor-scene compositor)
                                      (scene:make-buffer-node surface))))
      (setf (surface-scene-node surface) node)
      (sync-popup-node surface)
      ;; A menu belongs above the window it drops from, and a new popup is above
      ;; every older one (the protocol's own stacking rule).
      (raise-window-with-popups compositor node)
      (srv:log-message :debug "client ~D: popup ~D placed at (~D, ~D)"
                       (srv:client-id (srv:resource-client surface))
                       (srv:resource-id surface)
                       (scene:node-x node) (scene:node-y node))
      node)))

(defun cursor-surface-p (compositor surface)
  "Is SURFACE the pointer image some client has installed right now?

The scene draws a client's cursor image through its cursor node, at the pointer's
position, so such a surface must never get an ordinary node of its own.  Two of its
properties make that necessary: it has no shell role, so it takes the roleless path
and would get a node at the scene origin, drawn wherever its attach offset says; and
it is hit-testable and early in stack order, so a cycling or click-to-focus policy
would find it and raise a tiny arrow instead of a window.

This answers 'is it the cursor *now*'.  SURFACE-POINTER-IMAGE-P is the durable
version, and the pair covers the ordering hole: a client may commit a cursor surface
before it names it, at which point nothing here can know yet."
  (let ((seat (compositor-seat compositor)))
    (loop for binding in (srv:seat-bindings seat)
          thereis (loop for pointer in (srv:seat-resource-pointers binding)
                        thereis (eq (srv:pointer-cursor-surface pointer) surface)))))

(defmethod srv:pointer-cursor-shape-changed ((pointer srv:pointer) shape)
  "A client named a cursor shape; ask for the frame that shows it.

The scene asks for the shape each frame, so there is nothing to store here, but a
shape can be set without a motion or a commit: the request itself is the only event
that says the pointer's picture changed.  The compositor is found through the
focused surface, because the protocol only accepts a shape while the pointer is over
the client's own surface.  SHAPE is ignored beyond that."
  (declare (ignore shape))
  (let* ((seat (srv:pointer-seat pointer))
         (focus (srv:seat-pointer-focus seat))
         (owner (and focus (srv:surface-owner focus)))
         (compositor (and (typep owner 'cf-compositor)
                          (cf-compositor-headless owner))))
    (when compositor (request-frame compositor)))
  nil)

(defmethod srv:seat-cursor-changed ((seat srv:seat) pointer (surface cf-surface))
  "Record that SURFACE is a cursor image, and take back any node it already has.

wl_pointer.set_cursor is the only moment a surface is named as the pointer's image,
and it can arrive *after* that surface's first mapped commit: the protocol applies
the image at the next commit, so both orders are legal.  A client that commits first
gets a node from the roleless path, and a node is a permanent invitation to be drawn,
so the image would sit at the output's origin and update whenever the client changes
its cursor.  This method sets the flag for good and withdraws the node."
  (declare (ignore pointer))
  (setf (surface-pointer-image-p surface) t)
  (let ((compositor (and (srv:surface-owner surface)
                         (cf-compositor-headless (srv:surface-owner surface)))))
    (when (and compositor (surface-scene-node surface))
      (forget-surface compositor surface)))
  nil)

(defun ensure-scene-node (compositor surface)
  "The node SURFACE is drawn through, created the first time it is needed.

A compositor that sizes a window before it draws calls this from its INITIAL-WINDOW-SIZE,
which places the window one commit earlier than its map: the node is the compositor's slot
for it, and the frame's chrome is hidden until the client's first buffer (D246).  A
surface with a shell role is placed by ON-NEW-TOPLEVEL, ON-NEW-POPUP or
ON-NEW-LAYER-SURFACE.  A bare wl_surface has no role and no compositor policy about
where it goes, so its node stays at the scene origin and its attach offset -- the
client's own statement about its content -- puts its pixels where the client asked.  A
cursor surface gets no node at all (CURSOR-SURFACE-P, SURFACE-POINTER-IMAGE-P)."
  (let ((node (surface-scene-node surface)))
    (unless node
      (unless (or (surface-pointer-image-p surface)
                  (cursor-surface-p compositor surface))
        (let* ((shell (srv:surface-shell-surface surface))
               (role-name (and shell (srv:xdg-surface-role-name shell))))
          (setf node
                (cond
                  ;; A layer surface is a role of its own, not a window: its place
                  ;; comes from anchors, margins and exclusive zones rather than
                  ;; from the cascade.
                  ((typep shell 'srv:zwlr-layer-surface-v1)
                   (on-new-layer-surface compositor surface shell))
                  ;; A lock surface covers an output rather than sitting in the
                  ;; window stack; its place is the locked session's policy.
                  ((typep shell 'srv:ext-session-lock-surface-v1)
                   (on-new-lock-surface compositor surface shell))
                  ;; A sub-surface is a role without a shell object: its place comes
                  ;; from its parent's node, which only the frame can know.
                  ((srv:surface-subsurface surface)
                   (on-new-subsurface compositor surface (srv:surface-subsurface surface)))
                  ;; A window is placed by policy; a popup is placed by the
                  ;; protocol's own answer (ON-NEW-POPUP); a bare surface is
                  ;; where its attach offset says.
                  ((eq role-name :toplevel)
                   (on-new-toplevel compositor surface))
                  ((eq role-name :popup)
                   (on-new-popup compositor surface (srv:xdg-surface-role shell)))
                  (t
                   ;; A roleless surface records its own node here.  The record
                   ;; is what makes the node reachable from the surface: without
                   ;; it, PRUNE-SURFACES could not remove the node when the
                   ;; surface unmapped, and a cursor image that had been given one
                   ;; could not be taken back.
                   (setf (surface-scene-node surface)
                         (scene:scene-add-node (compositor-scene compositor)
                                               (scene:make-buffer-node surface)))))))))
    ;; Committing is not raising.  Stacking is the compositor's decision, and the
    ;; default decision is the order windows were placed in;
    ;; RAISE-WINDOW-WITH-POPUPS is what a click-to-raise policy calls.  Drawing in
    ;; commit order instead would flip two redrawing clients between each other several
    ;; times a second.
    node))

;;; ---------------------------------------------------------------------------
;;; The initial configure: a window can be sized before it draws
;;; ---------------------------------------------------------------------------
;;
;; A client's first commit carries no buffer: it is the client saying "tell me my size".
;; The answer used to be 0x0 -- "you choose" -- for every compositor, so a client picked a
;; size of its own and was resized after it mapped: a terminal drawn at 1011x663 for one
;; round trip (~70 ms) and then snapped to its slot (measured; D246).  A compositor that
;; knows where a window will go answers here instead, and places the window first so that
;; the answer is its slot rather than a guess: CF:ENSURE-SCENE-NODE is what it calls, and
;; the window is on no screen yet -- it has no buffer -- so nothing is drawn for it.

(defmethod srv:initial-toplevel-size ((shell srv:xdg-surface) (surface cf-surface))
  "Answer the size SURFACE's window is about to be given, as two values.

This runs at the commit whose whole purpose is the size, before the client has drawn
anything, and answers 0x0 -- the protocol's \"you choose\" -- unless the compositor has an
opinion.  A compositor that has one answers through INITIAL-WINDOW-SIZE *and* places the
window there, which is what makes the answer the size its layout gives it rather than a
second derivation (D246).  A compositor with no opinion leaves the window where it was:
it is placed when it maps, exactly as before this hook existed, so a demo, a test and
cl-tinywl are unchanged."
  (let* ((compositor (and (srv:surface-owner surface)
                          (cf-compositor-headless (srv:surface-owner surface))))
         (role (srv:xdg-surface-role shell)))
    (if (and compositor
             (typep role 'srv:xdg-toplevel)
             (not (srv:surface-mapped-p surface))
             (null (surface-scene-node surface)))
        (multiple-value-bind (width height) (initial-window-size compositor surface)
          (if (and width height (plusp width) (plusp height))
              (values width height)
              (values 0 0)))
        (values 0 0))))

(defun mark-dirty (compositor)
  "The output needs a frame; arrange one render at the end of this cycle.

One render per cycle however many commits or pointer moves arrived in it, plus the
flush after it, because frame callbacks and cursor moves produce events outside any
client's readable event.  Asking twice in one cycle queues one frame: the flag is
cleared when that idle runs, not when it is queued, so a motion that arrives while
the frame is still pending costs a store and nothing else."
  (setf (compositor-dirty-p compositor) t)
  (unless (compositor-frame-idle-queued-p compositor)
    (setf (compositor-frame-idle-queued-p compositor) t)
    (reactor:add-idle
     (srv:display-reactor (compositor-display compositor))
     (lambda ()
       (setf (compositor-frame-idle-queued-p compositor) nil)
       (when (compositor-dirty-p compositor)
         (render-frame compositor)
         (srv:flush-all (compositor-display compositor)))))))

(defun request-frame (compositor)
  "Ask for a frame at the end of this reactor cycle.

MARK-DIRTY's public name: a backend that owns the frame clock (nested: a parent
buffer came free, or the parent's frame callback arrived) uses it to say that there is
something to draw now, without reaching into the compositor's state."
  (mark-dirty compositor))

;;; ---------------------------------------------------------------------------
;;; Commit: what a compositor does about it
;;; ---------------------------------------------------------------------------

(defgeneric on-surface-commit (compositor surface)
  (:documentation
   "SURFACE, a mapped surface of COMPOSITOR, has committed, and the commit is seen.

Called after the framework has recorded the damage and before it marks the output
dirty, so a compositor can notice what a commit changed that is not pixels -- a
window's title or application id, which a bar draws -- and arrange a frame if it
needs one.  The default does nothing, because a compositor without drawn chrome has
nothing to notice.  Returns COMPOSITOR.")
  (:method ((compositor headless-compositor) surface)
    (declare (ignore surface))
    nil))

(defmethod srv:surface-committed ((surface cf-surface) damage)
  "Mark the output dirty, remember what the client damaged, arrange one render.

DAMAGE is the rectangles the client itself said changed, in surface-local coordinates.
They are kept on the surface until a frame paints them, because a frame is the only
thing that knows where the surface is *now*: the mapping to output pixels happens once
per frame, in the scene.  A commit that damages nothing -- a client that only changed
a region or destroyed a callback -- damages the output not at all, so the frame that
follows has nothing to draw.  Returns SURFACE."
  (let* ((compositor (cf-compositor-headless (srv:surface-owner surface))))
    (unless (member surface (compositor-surfaces compositor))
      (setf (compositor-surfaces compositor)
            (append (compositor-surfaces compositor) (list surface))))
    (when (srv:surface-mapped-p surface)
      ;; Whether this is the surface's first *mapped* commit is what decides focus,
      ;; not whether it happens to be focused now: with two windows, a "focus if not
      ;; focused" rule hands the keyboard to whichever client committed last, which
      ;; is a fight rather than a policy.  A window was placed at the commit before
      ;; this one, so "it has no node" would answer the wrong question (D246).
      (let ((first-map (not (surface-ever-mapped-p surface))))
        (setf (surface-ever-mapped-p surface) t)
        (ensure-scene-node compositor surface)
        ;; A surface that asks for the keyboard when it maps takes it, so the client
        ;; learns it is activated and the keys it asked for arrive.  Once per map;
        ;; what "asks" means is the role's own policy.
        (when (and first-map
                   (shell-takes-keyboard-focus
                    compositor (srv:surface-shell-surface surface)))
          (focus-surface compositor surface)))
      ;; A surface that maps while the session is locked is not shown: only the lock
      ;; client's own surfaces are, and they are placed by SESSION-LOCK.LISP.
      (when (and (compositor-locked-p compositor)
                 (not (typep (srv:surface-shell-surface surface)
                             'srv:ext-session-lock-surface-v1)))
        (let ((node (surface-scene-node surface)))
          (when node (setf (scene:node-visible-p node) nil)))))
    ;; A resize from the top or left edge keeps the *opposite* edge still, and what
    ;; decides where the node goes is the size the client actually came back with, so
    ;; this is the moment to place it.
    (let ((grab (compositor-grab compositor)))
      (when (and grab
                 (typep (grab:grab-node grab) 'scene:buffer-node)
                 (eq (scene:buffer-node-surface (grab:grab-node grab)) surface))
        (grab:grab-anchored grab)))
    ;; wl_surface.damage_buffer speaks in the buffer's own pixels, and the commit
    ;; just made the buffer, its scale and its transform current, so this is the
    ;; moment the two kinds of damage can be turned into one space.  The conversion
    ;; lives here because the transform table and the surface's layout size do;
    ;; the protocol layer carries the rectangles and nothing else.
    (let ((buffer-damage (srv:surface-buffer-damage surface)))
      (when buffer-damage
        (setf (srv:surface-buffer-damage surface) nil)
        (let ((buffer (srv:surface-current-buffer surface)))
          (when buffer
            (multiple-value-bind (layout-width layout-height)
                (scene:surface-layout-size surface)
              (let ((buffer-width (render:buffer-pixel-width buffer))
                    (buffer-height (render:buffer-pixel-height buffer))
                    (transform (or (srv:surface-buffer-transform surface) 0)))
                (when (and (plusp buffer-width) (plusp buffer-height)
                           (plusp layout-width) (plusp layout-height))
                  (setf damage
                        (append damage
                                (loop for rect in buffer-damage
                                      collect (render:buffer-rect-to-surface-rect
                                               rect layout-width layout-height
                                               buffer-width buffer-height
                                               transform)))))))))))
    ;; What the client says it changed, unioned with what it said before: two
    ;; commits between frames are two damages, and the frame owes both.
    (when damage
      (setf (surface-content-damage surface)
            (append damage (surface-content-damage surface)))
      ;; The same rectangles, in the buffer's own pixels, for a renderer that keeps a
      ;; copy of them.  Said here rather than at draw time because this is the only
      ;; moment the client's statement exists: the frame that follows may paint the
      ;; whole output, and the pixels that changed are still these.
      (let ((buffer (srv:surface-current-buffer surface)))
        (when buffer
          (render:note-buffer-damage buffer surface damage))))
    (when (srv:surface-mapped-p surface)
      (on-surface-commit compositor surface))
    (mark-dirty compositor)
    surface))

;;; ---------------------------------------------------------------------------
;;; Focus and synthetic input
;;; ---------------------------------------------------------------------------
;;
;; There is no libinput here: a *backend* reports what a device did, and a compositor
;; decides who hears it.  These functions are that seam, and they are also how a test
;; drives real clients, which is why they are exported rather than kept behind a
;; test-only door.  The pointer's position is output space, the seat's is
;; surface-local, and the scene converts one into the other.

(defun compositor-cursor-x (compositor)
  "The pointer's X in output space: the cursor node's position."
  (scene:node-x (scene:scene-cursor (compositor-scene compositor))))

(defun compositor-cursor-y (compositor)
  "The pointer's Y in output space: the cursor node's position."
  (scene:node-y (scene:scene-cursor (compositor-scene compositor))))

(defun surface-under-cursor (compositor)
  "The surface under the pointer, and the position in its own coordinates.

Returns three values: the surface, and the pointer's X and Y in that surface's own
coordinates.  Returns NIL when the pointer is over the bare output -- including over a
RECT-NODE, since a background is not something that can be clicked.  This is the
framework's `desktop_view_at' (docs/framework.md §4), one layer deep."
  (multiple-value-bind (node x y)
      (scene:scene-hit-test (compositor-scene compositor)
                            (compositor-cursor-x compositor)
                            (compositor-cursor-y compositor))
    (when (and node (typep node 'scene:buffer-node))
      (values (scene:buffer-node-surface node) x y))))

(defun update-pointer (compositor)
  "Point the seat at whatever is under the cursor.

Pointer focus follows the *pointer*, not the keyboard: moving across a window sends
it enter and motion without moving the keys, because a hover must not steal focus and
a click must not require one.  The compositor's policy hears the motion first
(ON-POINTER-MOTION), so a pointer whose picture depends on what is under it is decided
before the client is told anything.

While the session is locked the answer is the lock surface and nobody else.  A hidden
window is still in the scene's tree, so a hit test would name it and a locked session
would send pointer enter, motion and clicks to windows the lock was hiding."
  (on-pointer-motion compositor)
  (let ((seat (compositor-seat compositor)))
    (if (compositor-locked-p compositor)
        (let ((lock-surface (lock-pointer-surface compositor))
              (x (compositor-cursor-x compositor))
              (y (compositor-cursor-y compositor)))
          ;; The lock surface covers the output from its origin, so output coordinates
          ;; and its own coordinates are the same numbers.
          (cond ((null lock-surface)
                 (when (srv:seat-pointer-focus seat)
                   (srv:set-pointer-focus seat nil 0 0)))
                ((eq lock-surface (srv:seat-pointer-focus seat))
                 (srv:send-pointer-motion seat x y))
                (t (srv:set-pointer-focus seat lock-surface x y))))
        (multiple-value-bind (surface x y) (surface-under-cursor compositor)
          (cond
            ;; A drag owns the pointer while it is in flight: no client hears wl_pointer,
            ;; and the surface under the pointer hears wl_data_device instead -- enter,
            ;; motion and drop, which is how a drop target learns what is being dragged
            ;; over it.
            ((srv:data-drag-active-p seat)
             (when (srv:seat-pointer-focus seat)
               (srv:set-pointer-focus seat nil 0 0))
             (srv:update-data-drag seat surface x y))
            ((null surface)
             (when (srv:seat-pointer-focus seat)
               (srv:set-pointer-focus seat nil 0 0)))
            ((eq surface (srv:seat-pointer-focus seat))
             (srv:send-pointer-motion seat x y))
            (t
             (srv:set-pointer-focus seat surface x y)))))))

(defun seat-pointer-cursor-image (seat)
  "The cursor image of the pointer whose client has pointer focus.

Returns three values -- the surface, its hotspot X and its hotspot Y -- or NIL when no
client with pointer focus has installed an image.  Focus is what decides this, rather
than 'any pointer with an image': every client installs a cursor when the pointer
enters it and may keep it, so the only image that means anything is the one belonging
to the client the pointer is over."
  (let ((focus (srv:seat-pointer-focus seat)))
    (when focus
      (let ((client (srv:resource-client focus)))
        (loop for binding in (srv:seat-bindings seat)
              do (loop for pointer in (srv:seat-resource-pointers binding)
                       when (and (eq client (srv:resource-client pointer))
                                 (srv:pointer-cursor-surface pointer))
                         do (return-from seat-pointer-cursor-image
                              (values (srv:pointer-cursor-surface pointer)
                                      (srv:pointer-cursor-hotspot-x pointer)
                                      (srv:pointer-cursor-hotspot-y pointer))))))))
  nil)

(defun seat-pointer-cursor-shape (seat)
  "The named cursor shape the focused client last set, or NIL.

Only a shape belonging to the client that owns the pointer focus counts, for the
same reason a surface image does: every client may keep a shape installed, and the
only one that means anything is the one the pointer is over.  Returns a keyword such
as :TEXT, or NIL."
  (let ((focus (srv:seat-pointer-focus seat)))
    (when focus
      (let ((client (srv:resource-client focus)))
        (loop for binding in (srv:seat-bindings seat)
              do (loop for pointer in (srv:seat-resource-pointers binding)
                       when (and (eq client (srv:resource-client pointer))
                                 (srv:pointer-cursor-shape pointer))
                         do (return-from seat-pointer-cursor-shape
                              (srv:pointer-cursor-shape pointer)))))))
  nil)

(defun sync-cursor-image (compositor)
  "Point the scene's cursor at the image the focused client has installed.

There is no event that says \"the pointer's picture changed and a frame is due\": a
client may name an image and never commit anything, and a client that hides its cursor
sends nothing at all.  So the frame path asks instead of being told.  That is one
comparison per frame, and it cannot go stale the way a missed event would: a motion
always produces the next frame, and the next frame is the one that would have shown the
wrong picture.

Two pictures are asked for: the surface wl_pointer.set_cursor named, and the shape
cursor-shape-v1 named.  They replace each other in the protocol, and the scene keeps
them apart because a shape's pixels are the compositor's and a gesture the compositor
owns may still override it."
  (let ((scene (compositor-scene compositor))
        (changed nil))
    (multiple-value-bind (surface hotspot-x hotspot-y)
        (seat-pointer-cursor-image (compositor-seat compositor))
      (unless (and (eq surface (scene:scene-cursor-surface scene))
                   (eql (or hotspot-x 0) (scene:scene-cursor-hotspot-x scene))
                   (eql (or hotspot-y 0) (scene:scene-cursor-hotspot-y scene)))
        (setf (scene:scene-cursor-surface scene) surface
              (scene:scene-cursor-hotspot-x scene) (or hotspot-x 0)
              (scene:scene-cursor-hotspot-y scene) (or hotspot-y 0))
        (setf changed t)))
    (let ((shape (seat-pointer-cursor-shape (compositor-seat compositor))))
      (unless (eq shape (scene:scene-cursor-shape scene))
        (if shape
            (multiple-value-bind (octets width height shape-x shape-y
                                  source-width source-height)
                (cursor-shape-image-for compositor shape)
              (scene:set-scene-cursor-shape-image scene shape octets width height
                                                  :hotspot-x shape-x
                                                  :hotspot-y shape-y
                                                  :source-width source-width
                                                  :source-height source-height))
            (scene:set-scene-cursor-shape-image scene nil nil 0 0))
        (setf changed t)))
    (when changed
      (setf (compositor-dirty-p compositor) t))))

(defun sync-hardware-cursor (compositor)
  "Ask the backend to put the pointer where the scene says it is: :PLANE or :SCENE.

:PLANE means a cursor plane owns the pointer now -- it moved it, showed it or hid it --
so the frame about to be drawn must not paint one.  :SCENE means the frame must paint
it: there is no mover, no output, or an image the plane cannot sample.  The answer is
always one of those two.

Called before the draw (RENDER-FRAME, next to SYNC-CURSOR-IMAGE), and only there: a
motion asks for a frame instead of calling this, because a cursor plane's commit is
synchronous -- on card1 it finishes at the vblank that shows it -- and one commit per
motion event let a 1000 Hz mouse outrun the loop by half a second in every second,
while one commit per frame is the cadence the output has anyway.  A frame is already
coalesced to one per cycle, so a burst of motions costs one commit at the last
position, and a drag that no client damaged still gets its frame."
  (let ((mover (compositor-cursor-mover compositor)))
    (let ((answer (if (null mover) :scene (or (funcall mover) :scene))))
      (unless (eq answer (compositor-cursor-plane-p compositor))
        (setf (compositor-cursor-plane-p compositor) answer)
        ;; The pointer changed hands: whatever frame is on screen may hold the other
        ;; kind of pointer, at the other position.  Repaint it all once.
        (setf (compositor-dirty-p compositor) t)
        (invalidate-output compositor))
      answer)))

;;; ---------------------------------------------------------------------------
;;; The focus stack
;;;
;;; Two orders that are not the same order.  The scene's children are *draw* order:
;;; what covers what.  The focus stack is *history*: who had the keyboard, most
;;; recently first.  A compositor needs both, and conflating them leaves it without an
;;; answer to "who gets the keys when this window closes"; "the one that mapped last"
;;; stops being an answer as soon as a second window exists.
;;;
;;; What goes in it: windows, meaning the toplevel role.  Popups never do: a popup is
;;; transient and takes the keyboard while it is up (the spec says the topmost
;;; grabbing popup always has focus), and a menu in the stack would be something
;;; Alt+Tab could return to after it had gone.  Focusing a popup therefore pushes the
;;; window it belongs to, because that window is the active window.
;;; ---------------------------------------------------------------------------

(defun focus-stack-window (surface)
  "The window a focus event about SURFACE is really about, or NIL.

A window is itself; a popup is the window its toplevel belongs to; a roleless surface
-- a cursor image, or a bare surface a client mapped for itself -- is nobody's window."
  (let* ((shell (and surface (srv:surface-shell-surface surface)))
         (role (and shell (srv:xdg-surface-role shell))))
    (cond
      ((null shell) nil)
      ((window-surface-p surface) surface)
      ((typep role 'srv:xdg-popup)
       (let* ((toplevel (srv:xdg-popup-toplevel role))
              (toplevel-shell (and toplevel (srv:xdg-toplevel-shell-surface toplevel))))
         (and toplevel-shell (srv:xdg-surface-surface toplevel-shell))))
      (t nil))))

(defun focus-stack-note (compositor surface)
  "SURFACE was just focused: move its window to the front of the stack."
  (let ((window (focus-stack-window surface)))
    (when window
      (setf (compositor-focus-stack compositor)
            (cons window (remove window (compositor-focus-stack compositor) :test #'eq))))
    window))

(defun focus-stack-forget (compositor surface)
  "Drop SURFACE from the stack; returns the stack's remaining front, or NIL."
  (setf (compositor-focus-stack compositor)
        (remove surface (compositor-focus-stack compositor) :test #'eq))
  (first (compositor-focus-stack compositor)))

(defun focusable-window-p (surface)
  "Whether SURFACE can take the keyboard right now: alive, mapped, and a window."
  (and surface
       (not (srv:resource-destroyed-p surface))
       (srv:surface-mapped-p surface)
       (focus-stack-window surface)))

(defgeneric layer-exclusive-focus-held-p (compositor)
  (:documentation
   "Whether COMPOSITOR currently has a layer surface with exclusive keyboard focus.

The layer shell's `exclusive' interactivity means the top-most surface on the top or
overlay layer that asks for it always has the keyboard; a window must not take it away
while such a surface exists.  The default answers no, because a compositor without the
layer shell has no such surface.")
  (:method (compositor)
    (declare (ignore compositor))
    nil))

(defgeneric shell-takes-keyboard-focus (compositor shell)
  (:documentation
   "Whether the surface with role object SHELL may take the keyboard from COMPOSITOR.

This is the single question the map and click paths ask, so a role cannot be focused
on one path and not the other.  SHELL is NIL for a surface with no role.  The default
answers no; the xdg-shell method allows windows and popups, and the layer shell method
in LAYER-SHELL.LISP reads the surface's keyboard interactivity.")
  (:method (compositor shell)
    (declare (ignore compositor shell))
    nil)
  (:method ((compositor headless-compositor) (shell srv:xdg-surface))
    (let ((role (srv:xdg-surface-role-name shell)))
      (cond
        ;; A menu takes the keyboard while it is up, whatever layer it belongs to.
        ((eq role :popup) t)
        ;; A window does not take the keyboard from an exclusive layer surface: a
        ;; lock screen or a password prompt is exactly what that rule is for.  While
        ;; the session is locked no window takes it at all.
        ((eq role :toplevel)
         (and (not (compositor-locked-p compositor))
              (not (layer-exclusive-focus-held-p compositor))))
        (t nil)))))

(defun window-title (surface)
  "SURFACE's window title: the client's title, else its app id, else NIL.

The title is what a person reads, in a switcher or a bar.  The app id is what the
client says it *is*, and it is the honest second choice: a client that sets no title --
every toy-toolkit example, and weston-simple-shm -- still has a name.  NIL means the
surface has no window name: a popup, a roleless surface, or a surface whose role is
not a toplevel.  Deciding what to draw for NIL is the caller's job, and the switcher's
answer is a stand-in word."
  (let* ((shell (and surface (srv:surface-shell-surface surface)))
         (role (and shell (srv:xdg-surface-role shell))))
    (when (typep role 'srv:xdg-toplevel)
      (flet ((named (string) (and (stringp string) (plusp (length string)) string)))
        (or (named (srv:xdg-toplevel-title role))
            (named (srv:xdg-toplevel-app-id role)))))))

(defun focus-surface (compositor surface)
  "Give keyboard focus to SURFACE, or clear it when SURFACE is NIL; returns SURFACE.

One call, because keyboard enter/leave and the toplevel's activated configure must not
drift apart.  The pointer is moved onto SURFACE only when the cursor is actually over
it: keyboard focus and pointer focus answer different questions, and a window that
maps under a resting pointer must not teleport it.  A compositor that wants
hover-to-focus calls UPDATE-POINTER from its motion handling instead."
  (let ((seat (compositor-seat compositor)))
    (srv:set-keyboard-focus seat surface)
    ;; Whatever the focus was *about* -- a window, or the window a menu belongs to --
    ;; is now the most recently focused one.
    (focus-stack-note compositor surface)
    (multiple-value-bind (under x y) (surface-under-cursor compositor)
      (cond ((null surface)
             (srv:set-pointer-focus seat nil 0 0))
            ((eq under surface)
             (srv:set-pointer-focus seat surface x y))))
    surface))

(defmethod srv:seat-focus-changed ((seat srv:seat) surface has-focus)
  "Tell an xdg_toplevel it is activated, or no longer activated.

The state array is recomputed on every configure and never patched, so a losing
toplevel gets an empty array rather than a stale `activated`.  A popup has no activated
state and no xdg_toplevel object: asking one for its activated configure would be a
type error at the worst possible moment, the click that focuses a menu.  Returns NIL."
  (let* ((shell (and surface (srv:surface-shell-surface surface)))
         (role (and shell (srv:xdg-surface-role shell))))
    (when (typep role 'srv:xdg-toplevel)
      (srv:set-toplevel-activated role has-focus)
      ;; The taskbar draws the same fact: which window is active.
      (srv:notify-foreign-toplevel-state role)))
  nil)

;;; ---------------------------------------------------------------------------
;;; Keybindings
;;; ---------------------------------------------------------------------------
;;
;; The key path is the backend seam plus one rule: a binding is consulted before the
;; focused client, and a consumed key never reaches it.  No device reports a modifier
;; on its own here, so a modifier that is not itself bound still goes to the client;
;; a client that never saw the Alt release would think Alt was still held.

(defun add-keybinding (compositor key function &key (modifiers 0) description)
  "Bind KEY with MODIFIERS to FUNCTION in COMPOSITOR's table, and return that table.

KEY is a key name as CF.INPUT spells it, MODIFIERS the exact mask that must be
depressed (0 by default), and FUNCTION is called with no arguments.  DESCRIPTION is an
optional human-readable label.  A binding for the same KEY and MODIFIERS is replaced."
  (kb:add-keybinding (compositor-keybindings compositor) key function
                     :modifiers modifiers :description description))

(defun remove-keybinding (compositor key &key (modifiers 0))
  "Drop COMPOSITOR's binding for KEY with MODIFIERS; returns true when one was there.

KEY is a key name as CF.INPUT spells it and MODIFIERS is the exact mask, 0 by default."
  (kb:remove-keybinding (compositor-keybindings compositor) key :modifiers modifiers))

(defun stop-compositor (compositor)
  "Ask the main loop to stop at the end of this cycle."
  (reactor:request-stop (srv:display-reactor (compositor-display compositor))))

;;; ---------------------------------------------------------------------------
;;; The switcher's two seams
;;; ---------------------------------------------------------------------------
;;
;; A switcher is modal while a key is *held*, which a binding table cannot express: a
;; binding fires on a press, and a switcher has to see the release that commits it and
;; every key in between.  So the key path asks the compositor's switcher first -- in
;; front of grabs and bindings, because a held Alt+Tab is the compositor's decision and
;; no menu may take it away -- and the state behind the answer lives in CF.SWITCHER's
;; object in COMPOSITOR-SWITCHER.
;;
;; Two generic functions with no-op defaults, so a compositor with no switcher pays one
;; dispatch per key and keeps none of this code in its key path.

(defgeneric switcher-key (compositor name state)
  (:documentation
   "Whether COMPOSITOR's switcher takes the key called NAME, in STATE.

NAME is a key name as CF.INPUT spells it and STATE is :pressed or :released.  The
question is asked before grabs, bindings and the focused client.  A true answer means
the key was consumed -- by the switcher, or by the release that committed it -- so the
client must not see it.  The default has no switcher and takes nothing.")
  (:method (compositor name state)
    (declare (ignore compositor name state))
    nil))

(defgeneric switcher-pointer-press (compositor)
  (:documentation
   "A pointer button went down over COMPOSITOR, so an overlay it was showing is now the
wrong thing to be showing.

The default has no overlay, so it does nothing.  A switcher that ignored the press
would leave two things believing they are choosing the window at once.")
  (:method (compositor)
    (declare (ignore compositor))
    nil))

(defun window-surface-p (surface)
  "Whether SURFACE is a window: a wl_surface with the *toplevel* role.

Not every surface is a window.  A client's cursor image has no role at all, a popup has
a role but no window of its own, and a surface a client maps for itself has no role
either.  Cycling, click-to-raise or re-clamping that treated those as windows would
raise an arrow or move a menu."
  (let ((shell (and surface (srv:surface-shell-surface surface))))
    (and shell (eq :toplevel (srv:xdg-surface-role-name shell)))))

(defun window-node-p (node)
  "Whether NODE is a window: a mapped surface with the toplevel role."
  (and (typep node 'scene:buffer-node)
       (window-surface-p (scene:buffer-node-surface node))))

(defun cycle-views (compositor)
  "Bring the bottom window to the top and give it the keyboard; returns its node.

The bottom is draw order, so cycling visits every window once and the old one ends up
at the back, the same rule tinywl's view list has.  A window's popups travel with it,
or a menu would be left behind over whatever is now on top.  Returns NIL when the
scene holds no window node."
  (let* ((root (scene:scene-root (compositor-scene compositor)))
         (windows (remove-if-not #'window-node-p (scene:node-children root))))
    (when windows
      (let ((node (first windows)))
        (raise-window-with-popups compositor node)
        (focus-surface compositor (scene:buffer-node-surface node))
        (mark-dirty compositor)
        node))))

(defun focus-stack-cycle (compositor)
  "Focus and raise the *least* recently focused window.

The tail of the stack, rotated to the front, so a full cycle visits every window
exactly once and two windows toggle.  A rotating cycle beats an MRU toggle: with three
windows a toggle can never reach the third, and a hold-Tab-release switcher needs an
overlay to show what is selected, which the same list serves.

The raise belongs to this function's contract and not to FOCUS-SURFACE's: a focus
cycle that does not show the window it chose is invisible, and stacking is policy, so
the policy function raises while the primitive only focuses.  Returns the window it
focused, or NIL when there is nothing to cycle to."
  (let* ((live (remove-if-not #'focusable-window-p (compositor-focus-stack compositor)))
         (next (car (last live))))
    ;; A window can be in the stack and no longer mapped for one frame (a commit and
    ;; a key in the same batch); drop those rather than focus something invisible.
    (setf (compositor-focus-stack compositor) live)
    (when next
      (focus-surface compositor next)
      (let ((node (surface-scene-node next)))
        (when node (raise-window-with-popups compositor node)))
      (mark-dirty compositor)
      next)))

(defun end-active-grab (compositor &key reason)
  "End COMPOSITOR's grab, if it has one; returns true when a grab was ended.

REASON is the keyword the grab records for why it ended, :REQUESTED by default.  A
compositor with no grab keeps none, so calling this twice is harmless."
  (let ((grab (compositor-grab compositor)))
    (if grab
        (grab:grab-end grab :reason (or reason :requested))
        nil)))

(defun start-grab (compositor grab)
  "Make GRAB the interaction that owns the pointer, ending any previous one.

GRAB's owner is set to COMPOSITOR, so the grab can answer GRAB-CHANGED and
GRAB-RESIZE without being handed the compositor.  Returns GRAB."
  (let ((old (compositor-grab compositor)))
    (when old
      (grab:grab-end old :reason :superseded)))
  (setf (grab:grab-owner grab) compositor
        (compositor-grab compositor) grab)
  (srv:log-message :debug "grab started: ~A" (class-name (class-of grab)))
  grab)

(defmethod grab:grab-ended ((grab grab:grab) reason)
  "The compositor forgets a grab that ended, whoever ended it."
  (declare (ignore reason))
  (let ((compositor (grab:grab-owner grab)))
    (when (and compositor (eq grab (compositor-grab compositor)))
      (setf (compositor-grab compositor) nil))))

(defmethod grab:grab-changed ((grab grab:grab))
  (let ((compositor (grab:grab-owner grab)))
    (when compositor (mark-dirty compositor))))

(defmethod grab:grab-resize ((grab grab:resize-grab) width height)
  "Ask the client for a new size, which for a shm client is what resizing is.

WIDTH and HEIGHT are the size the grab wants.  A grab whose node is not a surface -- a
rectangle in a test, or a node kind without a client behind it -- has no one to ask, so
it asks nothing."
  (let ((node (grab:grab-node grab)))
    (when (typep node 'scene:buffer-node)
      (let* ((surface (scene:buffer-node-surface node))
             (shell (and surface (srv:surface-shell-surface surface)))
             (toplevel (and shell (srv:xdg-surface-role shell))))
        (when (typep toplevel 'srv:xdg-toplevel)
          (srv:request-toplevel-size toplevel width height))))))

(defun install-keymap (compositor keymap &key repeat-rate repeat-delay)
  "Give COMPOSITOR KEYMAP, the layout its seat and its pointer path read; returns COMPOSITOR.

KEYMAP is a CF.INPUT keymap, which is what COMPILE-KEYMAP answers.  The seat's keymap
text goes to every keyboard now present and to every keyboard a client binds later, and
the compositor's own key handling uses the same object, so a binding and the key a client
sees cannot disagree about the layout.  REPEAT-RATE and REPEAT-DELAY are keys per second
and the milliseconds before the first repeat; either may be NIL, which leaves the seat's
current value.  A keymap the compositor installed before is freed unless it is the
session's shared default, which is still in use everywhere else."
  (let ((previous (compositor-keymap compositor)))
    (setf (compositor-keymap compositor) keymap)
    (when (and previous (not (eq previous keymap)) (not (eq previous (input:default-keymap))))
      (ignore-errors (input:unref-keymap previous))))
  (let ((seat (compositor-seat compositor)))
    (when (and seat keymap)
      (srv:set-seat-keymap seat (input:keymap-text keymap)
                           :repeat-rate repeat-rate :repeat-delay repeat-delay)))
  (setf (compositor-dirty-p compositor) t)
  compositor)

(defun compositor-effective-keymap (compositor)
  "The keymap COMPOSITOR reads keys with: its own, or the session's default.

NIL, a driver that has no compositor yet and a compositor made without a display all
answer the default keymap, so a decoder never has to ask whether there is a session."
  (or (and compositor (compositor-keymap compositor))
      (input:default-keymap)))

(defun handle-key (compositor name state &key code)
  "Press or release the key called NAME, in STATE.

NAME is a key name as CF.INPUT spells it and STATE is :pressed or :released.  The
modifier mask is updated from the keymap's own table first, so a binding sees the mask
this press produced; after that the order is a switcher, a grab, a binding, and finally
the focused client.  Returns true when the key was consumed, in which case nothing is
sent to a client; otherwise returns the result of sending the key event.

CODE, when given, is the evdev code the device reported.  It is what a client is sent,
because a keysym can sit on more than one key and a layout is the client's too; without
it the code is looked up by name in the session's keymap, which is what an injected key
has to do.  A lock short-circuits the order below: the key goes to the lock client and
nowhere else.  A switcher, a grab or a binding that ran behind a lock would let a lock be
ended, a window moved or the compositor quit by whoever is at the keyboard, which is the
one thing the lock exists to prevent."
  (let* ((seat (compositor-seat compositor))
         (modifiers (compositor-modifiers compositor))
         (pressed-p (eq state :pressed))
         (grab (compositor-grab compositor)))
    (input:update-modifiers modifiers name pressed-p)
    (cond
      ((compositor-locked-p compositor)
       (srv:send-key-event seat (or code (input:keycode name (compositor-effective-keymap compositor))) state
                           :mods-depressed (input:modifiers-depressed modifiers)
                           :mods-latched (input:modifiers-latched modifiers)
                           :mods-locked (input:modifiers-locked modifiers)
                           :group (input:modifiers-group modifiers)))
      ;; Escape abandons a drag, before a grab or a binding can claim it: a drag that
      ;; cannot be cancelled by the key everybody expects ends up dropped somewhere
      ;; nobody meant.
      ((and pressed-p (srv:data-drag-active-p seat)
            (string-equal name "Escape"))
       (srv:cancel-data-drag seat)
       (push name (compositor-consumed-keys compositor))
       t)
      ;; A held-switcher key is compositor state, not a client's input, so it is asked
      ;; first: a menu that swallowed Alt+Tab would make the switcher unreachable
      ;; exactly when a menu is up.
      ((switcher-key compositor name state)
       ;; The same bookkeeping a binding does: a key the switcher consumed must not
       ;; have its release delivered to a client that never saw its press.
       (if pressed-p
           (push name (compositor-consumed-keys compositor))
           (setf (compositor-consumed-keys compositor)
                 (remove name (compositor-consumed-keys compositor)
                         :test #'string-equal)))
       t)
      ((and grab (grab:grab-key grab name state))
       t)
      ((and pressed-p
            (kb:dispatch-keybinding (compositor-keybindings compositor)
                                    name (input:modifiers-depressed modifiers)))
       (push name (compositor-consumed-keys compositor))
       t)
      ((and (not pressed-p)
            (member name (compositor-consumed-keys compositor) :test #'string-equal))
       (setf (compositor-consumed-keys compositor)
             (remove name (compositor-consumed-keys compositor) :test #'string-equal))
       t)
      (t
       (srv:send-key-event seat (or code (input:keycode name (compositor-effective-keymap compositor)))
                           state
                           :mods-depressed (input:modifiers-depressed modifiers)
                           :mods-latched (input:modifiers-latched modifiers)
                           :mods-locked (input:modifiers-locked modifiers)
                           :group (input:modifiers-group modifiers))))))

(defun inject-key (compositor name state &key code)
  "Inject a key press or release: NAME in STATE, the same path a real device takes.

CODE, when given, is the evdev code the device reported; a caller that has one passes it
so a client is sent the key the person pressed rather than the first key that carries
that keysym in the session's layout."
  (note-input-activity compositor)
  (handle-key compositor name state :code code))

(defun clamp-pointer (compositor x y)
  "A grab's copy of the pointer position, clamped into the outputs; two values.

X and Y are the device's position, which may lie outside the outputs.  The clamp is the
bounding box of every output -- the space a pointer can be on -- rather than one
output's, so a drag on the second output is not pulled back to the first.  A drag past
an edge still means something on the other axis: a person dragging a window's
bottom-right corner past the bottom of the screen expects it to keep growing to the
right rather than to stop growing at all.  Only the *grab* sees the clamped position;
the cursor node keeps the coordinates the device reported.  Returns the clamped X and Y."
  (let ((right 0) (bottom 0))
    (dolist (output (compositor-outputs compositor))
      (setf right (max right (+ (output-x output) (output-width output)))
            bottom (max bottom (+ (output-y output) (output-height output)))))
    (values (max 0 (min x (max 0 (1- right))))
            (max 0 (min y (max 0 (1- bottom)))))))

(defun node-scene-transform (node)
  "NODE's local (0, 0) in output space and the scale mapping local to output.

Returns four values: the origin X and Y in output/scene layout coordinates, then
the cumulative scale factors X and Y.  The walk applies the same arithmetic
COLLECT-DRAW-ITEMS uses for drawing and SCENE-HIT-TEST uses in reverse, so a
point moved with these numbers lands where the hit test expects it."
  (let ((chain '())
        (ox 0.0) (oy 0.0) (sx 1.0) (sy 1.0))
    (loop for current = node then (scene:node-parent current)
          while current
          do (push current chain))
    (dolist (ancestor chain)
      (let ((nsx (if (plusp (scene:node-scale-x ancestor))
                     (scene:node-scale-x ancestor) 1.0))
            (nsy (if (plusp (scene:node-scale-y ancestor))
                     (scene:node-scale-y ancestor) 1.0)))
        (setf ox (+ ox (* sx (scene:node-x ancestor)))
              oy (+ oy (* sy (scene:node-y ancestor)))
              sx (* sx nsx)
              sy (* sy nsy))))
    (values ox oy sx sy)))

(defun clamp-pointer-to-constraint (compositor constraint x y)
  "Clamp the output-space point (X, Y) into CONSTRAINT's region; two values.

The seated pointer's position on the constrained surface is computed from the
device position through the surface's scene node, clamped in surface-local
coordinates (the units the protocol's region is in), and mapped back to output
space.  Returns the clamped output-space X and Y; the surface's layout size is
passed for a constraint whose region is the whole surface."
  (let* ((seat (compositor-seat compositor))
         (focus (srv:seat-pointer-focus seat))
         (node (and focus (surface-scene-node focus))))
    (if (null node)
        (values x y)
        (multiple-value-bind (ox oy sx sy) (node-scene-transform node)
          (let* ((local-x (if (plusp sx) (/ (- x ox) sx) (- x ox)))
                 (local-y (if (plusp sy) (/ (- y oy) sy) (- y oy))))
            (multiple-value-bind (cx cy)
                (srv:pointer-constraint-clamp-point
                 constraint local-x local-y
                 :width (scene:node-width node)
                 :height (scene:node-height node))
              (values (+ ox (* sx cx)) (+ oy (* sy cy)))))))))

(defun inject-pointer-motion (compositor x y &key dx dy dx-unaccel dy-unaccel)
  "Move the pointer to (X, Y) in output space and let the scene decide who hears it.

While a grab holds the pointer the grab decides: a client is not sent motion events
for a drag it is not doing.  A position outside the output is *clamped* for the grab
rather than ending it (CLAMP-POINTER): the device still belongs to this compositor, so
a drag whose pointer is past one edge keeps tracking the other.  What ends a grab is
the backend saying the pointer is gone -- INJECT-POINTER-LEAVE, which is what a nested
session learns when its parent takes the pointer away, and the one case where nothing
can continue.

DX, DY and the unaccelerated pair are the device's own deltas when a backend has them
(libinput does); NIL means compute them from the previous device position, which is
what an absolute injector -- a test, a nested session's parent motion -- can honestly
report.  They travel to the focused client's wp_relative_pointer_v1 objects once the
new focus is known, so a relative pointer always shares the focus its wl_pointer has
now.

An active pointer constraint changes the motion.  A locked pointer leaves the cursor
node where it is -- the scene's pointer is frozen, so hit testing and drawing agree --
and still reports the device's deltas to relative pointers.  A confined pointer has
the requested position clamped into the constraint's region and the cursor node moved
there, so the pointer stops at the region's edge rather than leaving the surface."
  (note-input-activity compositor)
  (let* ((seat (compositor-seat compositor))
         (last-x (compositor-pointer-device-x compositor))
         (last-y (compositor-pointer-device-y compositor))
         (raw-dx (if (numberp dx) dx (- x last-x)))
         (raw-dy (if (numberp dy) dy (- y last-y)))
         (raw-dx-unaccel (if (numberp dx-unaccel) dx-unaccel raw-dx))
         (raw-dy-unaccel (if (numberp dy-unaccel) dy-unaccel raw-dy))
         (grab (compositor-grab compositor))
         (focus (srv:seat-pointer-focus seat))
         (constraint (and (null grab) focus
                          (srv:active-pointer-constraint seat focus))))
    (setf (compositor-pointer-device-x compositor) x
          (compositor-pointer-device-y compositor) y)
    (cond
      (grab
       (scene:set-node-position (scene:scene-cursor (compositor-scene compositor)) x y)
       (multiple-value-bind (grab-x grab-y) (clamp-pointer compositor x y)
         (grab:grab-motion grab grab-x grab-y)))
      ((and constraint (eq :lock (srv:pointer-constraint-kind constraint)))
       ;; The lock freezes the pointer: no wl_pointer.motion and no cursor move;
       ;; the client still hears the device's relative motion.
       (srv:send-relative-motion seat raw-dx raw-dy raw-dx-unaccel raw-dy-unaccel))
      (t
       (when (and constraint (eq :confine (srv:pointer-constraint-kind constraint)))
         (multiple-value-setq (x y) (clamp-pointer-to-constraint compositor constraint x y)))
       (scene:set-node-position (scene:scene-cursor (compositor-scene compositor)) x y)
       (update-pointer compositor)
       (srv:send-relative-motion seat raw-dx raw-dy raw-dx-unaccel raw-dy-unaccel))))
  ;; The pointer moved, so ask for a frame -- always, even when a plane will draw the
  ;; pointer and the frame ends up painting nothing.  That is the point: the plane is
  ;; asked once, at the end of the cycle, with the position the burst of motions ended
  ;; on, rather than once per event, which its synchronous commit cannot afford.  A
  ;; frame with nothing to paint costs a prepare pass and no flip.
  (mark-dirty compositor))

(defun inject-pointer-leave (compositor)
  "The pointer is no longer over the output at all: park it, drop the focus, end a grab.

This is a backend's *statement* rather than an inference from a coordinate: a nested
session receives wl_pointer.leave from its parent when the outer pointer walks off its
window, and after that event it gets no coordinates at all, so a drag cannot continue
however much of it was still meaningful.  Ending the grab here is what stops a nested
session from swallowing the mouse, and it is the one case where 'the pointer is
outside' really does mean 'there is no pointer any more'."
  (scene:set-node-position (scene:scene-cursor (compositor-scene compositor)) -1 -1)
  (when (compositor-grab compositor)
    (end-active-grab compositor :reason :pointer-left-output))
  (update-pointer compositor)
  ;; Whether a plane is told or the frame erases it, the frame is where it happens, at
  ;; the same cadence a motion uses.
  (mark-dirty compositor))

(defparameter +pointer-buttons+
  '((:left . #x110) (:right . #x111) (:middle . #x112)))

;;; ---------------------------------------------------------------------------
;;; Who a pointer press belongs to
;;; ---------------------------------------------------------------------------
;;
;; The framework's rule is "the window under the pointer takes the keyboard on a press,
;; and then the client hears the click".  That is one policy among several: a
;; compositor that binds Alt+drag to move has to see the press first, and a
;; click-to-raise compositor has to raise before the client redraws.  So the decision
;; is a generic function dispatched on the compositor, like ON-NEW-TOPLEVEL, and a
;; policy is added by subclassing.

(defgeneric on-pointer-motion (compositor)
  (:documentation
   "The pointer moved over COMPOSITOR while no grab is active.

This is the motion counterpart of ON-POINTER-BUTTON: a policy that changes what the
pointer looks like, or what a hover means, gets one call per motion rather than having
to watch the seat.  The pointer's position is COMPOSITOR-CURSOR-X and -Y, and the seat
has not been told who is under it yet, so a policy may still change the answer.  The
default method does nothing.

A motion that a grab owns does not come here: the grab decides, and a grab that owns
the pointer's picture says so itself.")
  (:method ((compositor headless-compositor))
    (declare (ignore compositor))
    nil))

(defgeneric on-pointer-axis (compositor axis value)
  (:documentation
   "The pointer scrolled over COMPOSITOR while no grab is active.

AXIS is :VERTICAL or :HORIZONTAL and VALUE is the amount, positive being down or right.
A true answer means the compositor used the event -- a scroll with a modifier held is a
command in a compositor that binds one -- and the focused client must not hear it; NIL
means the client's, which is what ordinary scrolling is.  The default answer is NIL, so a
compositor with no scroll bindings pays one dispatch per event and changes nothing.

This is the axis counterpart of ON-POINTER-BUTTON: the framework decides who a scroll
belongs to, and the policy is a method rather than a table here because the meaning of a
scroll is the compositor's.")
  (:method ((compositor headless-compositor) axis value)
    (declare (ignore compositor axis value))
    nil))

(defgeneric on-pointer-button (compositor button state)
  (:documentation
   "Handle BUTTON pressed or released over COMPOSITOR while no grab is active.

BUTTON is :left, :right, :middle, or a numeric evdev code when a backend reports a
button with no name here.  STATE is :pressed or :released.  A true answer means the
event was handled.

The default method is click-to-focus: a press focuses the window under the pointer,
raises it with its popups, and forwards the event to the client.  A compositor
specialises this for the presses it wants for itself (a modifier drag, its own
stacking rule) and calls CALL-NEXT-METHOD for the ones it does not: an event this
method does not send is an event the client never sees, and a client that never saw a
press must not see its release.")
  (:method ((compositor headless-compositor) button state)
    (let ((seat (compositor-seat compositor))
          (code (or (cdr (assoc button +pointer-buttons+)) button)))
      ;; A drag in flight swallows the button: the release is the drop, and the press
      ;; that is still down belongs to whoever started the drag.
      (when (srv:data-drag-active-p seat)
        (when (eq state :released)
          (srv:finish-data-drag seat))
        (return-from on-pointer-button t))
      (when (eq state :pressed)
        (multiple-value-bind (surface x y) (surface-under-cursor compositor)
          (when surface
            (unless (eq surface (srv:seat-pointer-focus seat))
              (srv:set-pointer-focus seat surface x y))
            ;; A layer surface or a window takes the keyboard only if its role says
            ;; so: a click on a notification must not steal it from a password prompt.
            (when (and (not (eq surface (srv:seat-keyboard-focus seat)))
                       (shell-takes-keyboard-focus
                        compositor (srv:surface-shell-surface surface)))
              (focus-surface compositor surface)))
          ;; Click-to-focus includes click-to-raise: a window you have just clicked is
          ;; the one you are working in, and leaving it under the window it overlaps
          ;; would focus something the person cannot see.  Popups travel with it.  A
          ;; layer surface is deliberately not raised: layers are the compositor's
          ;; arrangement, not the click's.
          (when (window-surface-p surface)
            (let ((node (surface-scene-node surface)))
              (when node (raise-window-with-popups compositor node))))))
      (srv:send-pointer-button seat code state))))

;;; ---------------------------------------------------------------------------
;;; A client asking to be moved or resized
;;; ---------------------------------------------------------------------------
;;
;; The shell has already checked the serial and the focus, so what is left is this
;; compositor's policy, and the policy is "start a grab".
;;
;; The grab holds the button that is *physically down* rather than assuming the left
;; one: a client may ask from a middle-button drag, and a grab that ends on the wrong
;; button would either end immediately or never.

(defun dragged-button (compositor)
  "The button that is physically down, or NIL when none is.

A move or resize request is only meaningful while its button is held: the grab ends
on that button's release.  A request that arrives with nothing down describes an
interaction that is already over -- a click whose press and release were read in one
dispatch, which is exactly what injected input does -- and starting a grab for it
leaves the pointer owned by a drag nobody is making, so the next click goes to the
grab instead of to the window."
  (first (srv:seat-pressed-buttons (compositor-seat compositor))))

(defmethod srv:toplevel-move-requested ((surface cf-surface) toplevel serial seat)
  "A validated xdg_toplevel.move: start an interactive move of this window.

SERIAL is the request's serial, which the shell has already checked, so it is only
logged.  A grab covers the move and ends on the release of the button that is
physically down.  Returns true when the grab started, and NIL when the window has no
scene node or no button is down."
  (declare (ignore seat))
  (let* ((compositor (cf-compositor-headless (srv:surface-owner surface)))
         (node (surface-scene-node surface))
         (button (dragged-button compositor)))
    (cond
      ((null node)
       (srv:log-message :debug "toplevel ~D asked to move but has no scene node"
                        (srv:resource-id toplevel))
       nil)
      ((null button)
       (srv:log-message :debug "toplevel ~D asked to move with no button down"
                        (srv:resource-id toplevel))
       nil)
      (t
       (start-grab compositor
                   (grab:begin-move-grab node
                                         (compositor-cursor-x compositor)
                                         (compositor-cursor-y compositor)
                                         :button button
                                         ;; A move is clamped to the output: a window
                                         ;; dragged out of reach is a window lost.
                                         :output-width (compositor-width compositor)
                                         :output-height (compositor-height compositor)))
       (srv:log-message :debug "toplevel ~D: interactive move (serial ~D)"
                        (srv:resource-id toplevel) serial)
       t))))

(defmethod srv:toplevel-resize-requested ((surface cf-surface) toplevel serial seat edges)
  "A validated xdg_toplevel.resize: start an interactive resize from EDGES.

EDGES is the xdg_toplevel.resize edge mask and SERIAL is the request's serial, which
the shell has already checked.  The minimum size is the client's own, with a floor of
one pixel.  Returns true when the grab started, and NIL when the window has no scene
node or no button is down."
  (declare (ignore seat))
  (let* ((compositor (cf-compositor-headless (srv:surface-owner surface)))
         (node (surface-scene-node surface))
         (button (dragged-button compositor)))
    (cond
      ((null node)
       (srv:log-message :debug "toplevel ~D asked to resize but has no scene node"
                        (srv:resource-id toplevel))
       nil)
      ((null button)
       (srv:log-message :debug "toplevel ~D asked to resize with no button down"
                        (srv:resource-id toplevel))
       nil)
      (t
       (start-grab compositor
                   (grab:begin-resize-grab node
                                           (compositor-cursor-x compositor)
                                           (compositor-cursor-y compositor)
                                           edges
                                           :button button
                                           :min-width (max 1 (srv:xdg-toplevel-min-width toplevel))
                                           :min-height (max 1 (srv:xdg-toplevel-min-height toplevel))
                                           ;; A resize stops at the output, like a move.
                                           :output-width (compositor-width compositor)
                                           :output-height (compositor-height compositor)))
       (srv:log-message :debug "toplevel ~D: interactive resize (serial ~D, edges ~D)"
                        (srv:resource-id toplevel) serial edges)
       t))))

(defun inject-pointer-button (compositor button state)
  "Inject a pointer button event: BUTTON in STATE, as a device would report it.

BUTTON is :left, :right or :middle, and STATE is :pressed or :released.  Three rules,
in this order.  A press ends an overlay the compositor was showing, because a click
says the switcher was not what was wanted.  A grab owns the pointer while one is
active: the grab decides, and the event is not also delivered as a click to the client
under it.  With no grab, the compositor's own policy decides (`on-pointer-button`),
which by default means a press focuses the window under the pointer -- the click that
makes clicking another window work at all -- and the client then hears it.  A press on
the bare output changes nothing, since there is no click-to-dismiss policy.

A locked session has none of those rules: the press is the lock client's, delivered to
the surface the pointer is over, which UPDATE-POINTER made the lock surface.  The
compositor's own policy is not consulted, because a policy that focused or raised a
window would be acting on pixels the lock is hiding."
  (note-input-activity compositor)
  (if (compositor-locked-p compositor)
      (srv:send-pointer-button (compositor-seat compositor)
                               (or (cdr (assoc button +pointer-buttons+)) button)
                               state)
      (progn
        (when (eq state :pressed)
          (switcher-pointer-press compositor))
        (let ((grab (compositor-grab compositor)))
          (if grab
              (grab:grab-button grab (or (cdr (assoc button +pointer-buttons+)) button)
                                state)
              (on-pointer-button compositor button state))))))

(defun inject-pointer-gesture (compositor gesture phase
                               &key (fingers 3) time (dx 0) (dy 0)
                                 (scale 1) (rotation 0) cancelled)
  "Inject one touchpad gesture event: GESTURE in PHASE, as a device would report it.

GESTURE is :SWIPE, :PINCH or :HOLD and PHASE is :BEGIN, :UPDATE or :END.  A hold
has no update step.  FINGERS is the gesture's finger count, TIME the millisecond
timestamp (SEAT-TIME when NIL), DX and DY the surface-local deltas, and SCALE and
ROTATION the absolute pinch scale and clockwise degrees of a pinch update.
CANCELLED marks an end that the compositor cancelled rather than the fingers
lifting.  The seat delivers the event to the gesture objects of the client whose
pointer has focus, and returns how many objects heard it; with no pointer focus,
or no matching object, nothing is sent and 0 is returned.  A begin on an object
that is still in a gesture sends a cancelled end first, and a focus change cancels
every gesture in flight."
  (note-input-activity compositor)
  (let ((seat (compositor-seat compositor)))
    (ecase gesture
      (:swipe
       (ecase phase
         (:begin (srv:send-pointer-gesture-begin seat :swipe
                                                :fingers fingers :time time))
         (:update (srv:send-pointer-gesture-update seat :swipe
                                                   :time time :dx dx :dy dy))
         (:end (srv:send-pointer-gesture-end seat :swipe
                                             :time time :cancelled cancelled))))
      (:pinch
       (ecase phase
         (:begin (srv:send-pointer-gesture-begin seat :pinch
                                                :fingers fingers :time time))
         (:update (srv:send-pointer-gesture-update seat :pinch
                                                   :time time :dx dx :dy dy
                                                   :scale scale :rotation rotation))
         (:end (srv:send-pointer-gesture-end seat :pinch
                                             :time time :cancelled cancelled))))
      (:hold
       (ecase phase
         (:begin (srv:send-pointer-gesture-begin seat :hold
                                                :fingers fingers :time time))
         (:end (srv:send-pointer-gesture-end seat :hold
                                             :time time :cancelled cancelled)))))))

(defun inject-pointer-axis (compositor axis value &key (source :continuous))
  "Inject a scroll of AXIS by VALUE, as a device would report it.

AXIS is :VERTICAL or :HORIZONTAL and VALUE is the amount in surface units, positive
being down or right.  SOURCE is the device's kind -- :WHEEL, :FINGER or :CONTINUOUS --
and is what the client's version-5 axis framing reports; the default is :CONTINUOUS,
which is the honest answer for a caller that does not know.  The compositor's own
policy is asked first (ON-POINTER-AXIS), and a true answer means the scroll was the
compositor's and the focused client must not hear it; otherwise the client gets it.  A
locked session has no policy: the scroll is the lock client's, like every other input
event.  Returns true when the client did not hear it, which is what a test of a scroll
binding reads."
  (note-input-activity compositor)
  (if (or (compositor-locked-p compositor)
          (not (on-pointer-axis compositor axis value)))
      (srv:send-pointer-axis (compositor-seat compositor) axis value :source source)
      t))

(defun client-output (compositor client)
  "The primary output's wl_output resource that CLIENT bound, or NIL.

CLIENT is the wayland client whose output is wanted.  A client may release the output
-- toytoolkit does, after reading the scale -- and the id is then free to be reused for
anything the client creates next.  Remembering the resource is not enough: sending
`wl_surface.enter' with a released output's id is an object reference to whatever now
holds it, which is how weston-terminal reported \"invalid object (3), type
(wl_shm_pool), message enter(uoff)\" and exited."
  (output-client-resource (compositor-primary-output compositor) client))

(defun enter-surface (compositor surface)
  "Tell the client which outputs SURFACE is on, once per output.

SURFACE is the mapped surface and COMPOSITOR knows every output it could be on.  A
client hears wl_surface.enter once per output per surface, because the enter is what
tells it which output's scale to honour; when a surface stops being drawn on an output
it hears leave.  A surface that is on two outputs hears both, which is how a client
spanning a gap learns that its pixels are split.

Sending is skipped for a client that released its wl_output for the output: an event
can only name objects the client still owns."
  (let* ((client (srv:resource-client surface))
         (now (loop for output in (surface-outputs compositor surface)
                    when (output-client-resource output client)
                      collect output)))
    (let ((before (surface-entered-outputs surface)))
      (dolist (output now)
        (unless (member output before)
          (let ((resource (output-client-resource output client)))
            (when resource (wl-surface.enter surface resource)))))
      (dolist (output before)
        (unless (member output now)
          (let ((resource (output-client-resource output client)))
            (when resource (wl-surface.leave surface resource))))))
    (setf (surface-entered-outputs surface) now))
  surface)

(defun surface-reaches-output-p (surface output)
  "Whether SURFACE has any pixel inside OUTPUT's rectangle.

A buffer node knows its surface's layout size, which is what makes a window that
straddles two outputs belong to both: the client is told its pixels are split, and the
output that only shows an edge still draws that edge."
  (let ((node (surface-scene-node surface)))
    (and node
         (multiple-value-bind (geometry-x geometry-y width height)
             (grab:node-geometry node)
           ;; The geometry is in the node's own space, so the node's position is what
           ;; puts it on an output.
           (let ((x (+ (scene:node-x node) geometry-x))
                 (y (+ (scene:node-y node) geometry-y)))
             (and (< x (+ (output-x output) (output-width output)))
                  (< (output-x output) (+ x width))
                  (< y (+ (output-y output) (output-height output)))
                  (< (output-y output) (+ y height))))))))

(defun surface-outputs (compositor surface)
  "The outputs SURFACE is drawn on: those one of its pixels reaches.

This is the geometry half of wl_surface.enter, kept apart from the sending so a
compositor can ask the question without a client: a window that straddles a gap is on
both outputs, and one that is wholly inside a rectangle is on one."
  (when (and (srv:surface-mapped-p surface) (surface-scene-node surface))
    (remove-if-not (lambda (output) (surface-reaches-output-p surface output))
                   (compositor-outputs compositor))))

(defun sync-surface-outputs (compositor)
  "Bring every mapped surface's wl_surface.enter/leave up to date.

Run once per frame, after the scene has placed everything: a window does not move
outputs by committing anything, so the only moment at which the answer can change is
the frame that moved it."
  (dolist (surface (compositor-surfaces compositor))
    (enter-surface compositor surface)))

(defun forget-surface (compositor surface)
  "Drop SURFACE's node and any focus it held.

Called when a surface is destroyed or unmapped, from the render loop, because that is
where the scene is walked.  Events are only sent when the client is still connected: a
destroyed surface's client is on its way out, and enter or leave to it would be a
message about an object it no longer has."
  (let* ((shell (srv:surface-shell-surface surface))
         (role (and shell (srv:xdg-surface-role shell))))
    (when (typep role 'srv:xdg-toplevel)
      (srv:withdraw-foreign-toplevel (compositor-display compositor) role)))
  (let ((node (surface-scene-node surface)))
    (when node
      (scene:scene-remove-node node)
      (setf (surface-scene-node surface) nil))
    (setf (surface-entered-outputs surface) nil)
    (let ((seat (compositor-seat compositor)))
      (let ((had-focus (eq surface (srv:seat-keyboard-focus seat))))
        ;; The window leaves the history whether or not it had the keys: an unmapped
        ;; window is not something Alt+Tab may return to.
        (focus-stack-forget compositor surface)
        (when had-focus
          ;; Clear the seat's claim first, without events when the surface is gone
          ;; ("a destroyed surface's client is on its way out"), and then hand the keys
          ;; to the most recently focused window that is still there -- which is the
          ;; whole reason the stack exists.
          (if (srv:resource-destroyed-p surface)
              (setf (srv:seat-keyboard-focus seat) nil)
              (srv:set-keyboard-focus seat nil))
          (let ((next (and (not (compositor-locked-p compositor))
                           (find-if #'focusable-window-p
                                    (compositor-focus-stack compositor)))))
            (when next (focus-surface compositor next)))))
      (when (eq surface (srv:seat-pointer-focus seat))
        (if (srv:resource-destroyed-p surface)
            ;; The pointers that pointed here died with the client; dropping the
            ;; seat's claim is all that is left to do.
            (setf (srv:seat-pointer-focus seat) nil)
            (srv:set-pointer-focus seat nil 0 0))))))

(defgeneric on-surface-pruned (compositor surface)
  (:documentation
   "SURFACE is about to leave COMPOSITOR's scene because it was destroyed or unmapped.

Called from PRUNE-SURFACES before FORGET-SURFACE removes the node, so a compositor that
wants a closing transition can take the node over first (D252).  The default does
nothing.")
  (:method ((compositor headless-compositor) surface)
    (declare (ignore compositor surface))
    nil))

(defun prune-surfaces (compositor)
  "Forget surfaces that are gone or no longer on the screen, before drawing.

A client that closed its window leaves a destroyed surface behind.  Dropping it here,
rather than at destroy time, keeps the destroy mid-dispatch from touching a scene the
render loop is walking, and keeps a long session from accumulating tombstones.

A window that has been given its slot and has not drawn yet is not what this is about: it
was placed at the commit that asked for its size (D246), so its node is the compositor's
slot for it, and forgetting it here would take the window out of the scene for a cycle
and place it a second time when it maps."
  (dolist (surface (compositor-surfaces compositor))
    (when (or (srv:resource-destroyed-p surface)
              (and (not (srv:surface-mapped-p surface))
                   (surface-ever-mapped-p surface)))
      (on-surface-pruned compositor surface)
      (forget-surface compositor surface))))

(defun compositor-device-width (compositor)
  "The target's width in device pixels: the layout width times the output scale, rounded."
  (round (* (compositor-width compositor) (compositor-scale compositor))))

(defun compositor-device-height (compositor)
  "The target's height in device pixels: the layout height times the output scale, rounded."
  (round (* (compositor-height compositor) (compositor-scale compositor))))

(defun invalidate-output (compositor)
  "Repaint every output in full on the next frame; returns COMPOSITOR.

The honest escape hatch, and a REPL function in its own right: a mode change, a scale
change, a rearranged stacking order, or a person who suspects the screen is stale calls
it instead of waiting for something to be damaged.  The next frame repaints everything,
and the frame after that goes back to repainting damage."
  (dolist (output (compositor-outputs compositor))
    (setf (output-last-items output) nil
          (output-frame-history-p output) nil))
  (mark-dirty compositor)
  compositor)

(defun client-reported-damage (items into)
  "Union into INTO the damage ITEMS carry: what the clients said they painted.

ITEMS is a draw list (SCENE-DRAW-LIST) and INTO is the region that receives the boxes.
This is the *only* honest answer to 'what did the clients repaint': the compositor's
change region also contains rectangles inferred from a node moving or a buffer being
swapped, and a backend that mistakes those for paint has to repaint pixels nobody
touched.  Returns INTO."
  (render:region-clear into)
  (dolist (item items)
    (dolist (rect (scene:draw-item-damage item))
      (render:region-add-box into rect)))
  into)

(defun frame-damage (compositor output items required &key target repairer)
  "The device region OUTPUT's frame has to repaint, or :FULL.

ITEMS is this output's draw list, already translated into its own device space and
clipped to it, and REQUIRED is what a backend with its own buffers says those buffers
can still be trusted to hold: :FULL, a region, or NIL for a target that keeps its
pixels, as the headless target does.

Two answers are merged here.  The *difference* between this frame's draw list and the
last one on OUTPUT, plus the damage clients reported since (SCENE-DAMAGE-BETWEEN), says
what changed; REQUIRED is the floor under it.  The change is kept on the compositor
(COMPOSITOR-FRAME-CHANGE) *before* REQUIRED is merged into it, because the two are
different facts: what changed on the screen is a property of the frame, and what a
buffer has to repaint because it is whole is a property of that buffer.  A backend that
keeps per-buffer damage history records the former; recording the latter would make
every following frame full after a buffer's first paint.

REPAIRER and TARGET, when a backend supplies them, answer the part of REQUIRED this
frame will *not* paint -- the copy the VT backend makes from the other scanout buffer.
The repairer runs here because this is the one place where both halves are known: what
the frame paints, and what the buffer owes.  Its answer is all-or-nothing: a region
means the whole remaining debt was repaired by copying it, NIL means it was not offered,
and then the debt is painted as it always was.  That fallback matters: a resume forgets
the frame history because the pixels cannot be trusted, and copying from a buffer that
may not have survived a sleep would put garbage on the screen, so the copy declines and
the frame repaints."
  (let ((previous (output-last-items output)))
    ;; Recorded first, for every path below: the clients' own damage is a fact about
    ;; this frame whatever the compositor then has to repaint because of it.
    (setf (compositor-client-damage compositor)
          (render:region-bounds
           (client-reported-damage
            items
            (or (compositor-client-damage-region compositor)
                (setf (compositor-client-damage-region compositor)
                      (render:make-region))))))
    ;; Cleared with the frame, so a frame that copied nothing cannot inherit the last
    ;; frame's answer in the log or in the presenter's decision to flip.
    (setf (compositor-frame-copy compositor) nil)
    (cond
      ((not (output-frame-history-p output))
       (setf (compositor-frame-change compositor) :full)
       :full)
      (t
       (let ((change (or (compositor-frame-change-region compositor)
                         (setf (compositor-frame-change-region compositor)
                               (render:make-region))))
             (damage (or (output-damage-region output)
                         (setf (output-damage-region output)
                               (render:make-region)))))
         (render:region-clear change)
         (cond
           ((eq (scene:scene-damage-between previous items change) :full)
            (setf (compositor-frame-change compositor) :full)
            :full)
           (t
            (setf (compositor-frame-change compositor) change)
            (when (and repairer target)
              (setf (compositor-frame-copy compositor)
                    (funcall repairer compositor target change)))
            (cond
              ;; A buffer whose pixels cannot be trusted at all, and no copy: paint
              ;; everything.  This is the resume-after-sleep path.
              ((and (eq required :full) (null (compositor-frame-copy compositor)))
               :full)
              (t
               (render:region-copy damage change)
               ;; What was copied is already in the buffer; only an unrepaired debt is
               ;; this frame's to paint.
               (when (and required (null (compositor-frame-copy compositor)))
                 (render:region-union damage damage required))
               (render:region-intersect-rect
                damage damage 0 0 (output-device-width output)
                (output-device-height output))
               damage)))))))))

(defun render-frame (compositor)
  "Draw the scene, present the frame, and fire the callbacks; returns the target.

Returns NIL when there is nothing to draw into (a nested backend whose parent has not
released a buffer yet).  The output stays dirty in that case, and the backend re-arms
the frame when a buffer comes free.

Frame callbacks fire here, after the draw and the presentation, which is the only
moment the protocol allows (docs/framework.md §3).  Buffers are released after
compositing and before the callbacks, for the clients whose surfaces were mapped with
a buffer: a double-buffered client that never gets its buffer back stops drawing.

The presenter runs after the scene is drawn, never before.  It attaches and commits
the target, and a target can be shared memory another process is compositing from (the
nested backend's parent).  Committing a target that holds only the background paint
makes every frame arrive blank, and the parent then shows a window that is black or
half-drawn depending on when it happens to read.

A frame repaints its damage and nothing else.  A frame with no damage at all draws
nothing and presents nothing, but still releases buffers and fires callbacks, because
those are answers to clients rather than to pixels.

Every output draws its own part of the shared scene: the scene is one tree in the
compositor's layout space, and RENDER-OUTPUT-FRAME translates and clips it into one
output's target at that output's scale.  A surface that spans two outputs is drawn on
both and gets one release and one frame callback, not two."
  (let ((scene (compositor-scene compositor))
        (surfaces '())
        (painted '())
        (target nil))
    ;; The compositor decides whether an output draws a pointer image; the scene draws
    ;; what it is told.  Two questions are projected onto the scene here rather than
    ;; duplicated.  CURSOR-VISIBLE-P is whether a pointer should be seen at all (a
    ;; nested session sets it to NIL because its parent draws one).
    ;; CURSOR-DRAWN-ELSEWHERE-P is whether a plane is drawing it, in which case the
    ;; frame must contain neither the built-in arrow nor a client's image.
    ;;
    ;; The client's pointer image is not a thing a frame is told about; it is a thing a
    ;; frame asks for.  Asked before the draw, so the frames that are about to be
    ;; presented already have the right picture.
    (sync-cursor-image compositor)
    ;; A backend that draws the pointer itself answers here too, and may give up (see
    ;; SYNC-HARDWARE-CURSOR), which is why the scene is told afterwards.
    (setf (scene:scene-cursor-visible-p scene)
          (compositor-cursor-visible-p compositor)
          (scene:scene-cursor-drawn-elsewhere-p scene)
          (eq :plane (sync-hardware-cursor compositor)))
    (prune-surfaces compositor)
    ;; A popup's place is a function of its parent's place, and its parent may have
    ;; moved since the last frame (a drag, a resize, a cycle).  Asked here, before the
    ;; draw, for the same reason the pointer's image is.
    (sync-popup-positions compositor)
    ;; A sub-surface's place is a function of its parent's too, and its stacking among
    ;; its siblings is the protocol's rather than the window's, so the run is gathered
    ;; around the parent's node here as well.
    (sync-subsurface-nodes compositor)
    ;; The tree is final now, so each output reads one list for both its damage and its
    ;; draw: they cannot disagree about what that output's frame contains.
    (dolist (output (compositor-outputs compositor))
      (multiple-value-bind (drawn frame-target)
          (render-output-frame compositor output)
        (when frame-target (push output painted))
        (when (eq output (compositor-primary-output compositor))
          (setf target frame-target))
        (dolist (surface drawn)
          (pushnew surface surfaces :test #'eq))))
    ;; The clients' damage is consumed for the outputs that painted it, and only for
    ;; those.  An output that could not draw -- a nested session whose parent has not
    ;; released a buffer yet -- has painted nothing, so nothing has been paid: the
    ;; surfaces still owe it, and clearing their damage here throws a client's repaint
    ;; away with no frame left that knows about it.  A menu whose highlight moved
    ;; during that window then keeps the old highlight for ever, which is a stale patch
    ;; a full repaint does not have (D220).  The frame also stays due, so the callback
    ;; that frees a buffer draws it instead of waiting for the client to change
    ;; something else.
    (if (null painted)
        (setf (compositor-dirty-p compositor) t)
        (progn
          (dolist (output painted)
            (scene:scene-consume-damage (output-last-items output)))
          (setf (compositor-dirty-p compositor) nil)))
    ;; The pixels are in the targets now, so the clients may have their buffers back --
    ;; before the frame callbacks, so a client that redraws on the callback already
    ;; knows which buffer is free.  A double-buffered client deadlocks without this.
    ;; An explicit-sync release point is only truthful once the GPU has finished
    ;; reading the client's buffer; when any drawn surface has one waiting, finish the
    ;; target first, and pay that wait only on frames that actually use explicit sync.
    (when (some #'srv:surface-sync-release-pending-p surfaces)
      (dolist (output painted)
        (let ((target (output-target output)))
          (when target
            (ignore-errors (render:flush-target target))))))
    (dolist (surface surfaces)
      (srv:release-surface-buffer surface)
      (srv:surface-presented surface)
      (incf (compositor-presented-count compositor)))
    ;; A window that moved between outputs this frame is announced as such once, after
    ;; the frame that moved it.
    (sync-surface-outputs compositor)
    (incf (compositor-frame-count compositor))
    (setf (compositor-surfaces compositor)
          (remove-if #'srv:resource-destroyed-p (compositor-surfaces compositor)))
    target))

(defun render-output-frame (compositor output)
  "Draw OUTPUT's part of the scene into its target; return the surfaces it drew.

NIL when OUTPUT has nothing to draw into: a nested backend whose parent has not
released a buffer yet, or an output a backend never gave a target.  The output stays
dirty in that case, and the backend re-arms the frame when a buffer comes free.

The draw list is the shared scene translated into OUTPUT's own device space and
clipped to it, at OUTPUT's scale, so a window on another output is not drawn at a
negative coordinate.  The damage is this output's own: it is diffed against the list
this output drew last, which is what keeps a frame on the second output from repainting
the first one.

The frame preparer, presenter and repairer are the output's own when it has them, and
otherwise the compositor's for the primary output.  That is the seam a backend with a
screen -- a nested parent buffer, a VT's pair of scanout buffers -- uses: a backend
with one output installs it on the compositor, and a backend driving several
connectors installs it on each output, so every connector has its own buffers, its own
repairer and its own flip.  An output with neither draws into its TARGET and presents
nothing, which is what the framework itself owns."
  (let* ((primary-p (eq output (compositor-primary-output compositor)))
         (preparer (or (output-frame-preparer output)
                       (and primary-p (compositor-frame-preparer compositor))))
         (scene (compositor-scene compositor))
         (target nil)
         (required nil)
         (copied nil))
    (if preparer
        (multiple-value-setq (target required copied) (funcall preparer compositor))
        (setf target (output-target output)))
    (unless target
      (return-from render-output-frame nil))
    (setf (output-target output) target)
    ;; What the backend copied into TARGET before the scene ran.  It is recorded here
    ;; rather than derived from DAMAGE because it is the opposite claim: DAMAGE is what
    ;; this frame painted, and a copied region is what it deliberately did not paint.
    ;; The presenter reads it to decide whether there is anything to present at all.
    (setf (compositor-frame-copy compositor) copied)
    (let* ((scale (output-scale output))
           (rect (output-device-rect output))
           (scene-items (scene:scene-draw-list scene
                                               :scale scale
                                               :origin-x (output-x output)
                                               :origin-y (output-y output)
                                               :clip rect
                                               :output-color-description
                                               (output-color-description output)))
           ;; A blanked screen holds no items.  The diff against the last frame then
           ;; removes every item once, the background is painted over the whole of that,
           ;; and a client that keeps committing while the screen is blank costs a buffer
           ;; release and a callback rather than a repaint.  The items are still the list
           ;; the release walk uses, so no client stalls waiting for a buffer back.
           (blanked (compositor-idle-blanked-p compositor))
           (items (unless blanked scene-items))
           ;; FRAME-DAMAGE asks the repairer itself, because the question it answers --
           ;; what of the debt the paint will not cover -- needs the change as well as
           ;; the debt.  A backend without one gets its debt merged, as before.
           (damage (frame-damage compositor output items required
                                 :target target
                                 :repairer (or (output-frame-repairer output)
                                               (and primary-p
                                                    (compositor-frame-repairer
                                                     compositor)))))
           (full (eq damage :full))
           (empty (and (not full) (render:region-empty-p damage)))
           (drawn '()))
      ;; Explicit synchronization waits once per committed point, before any
      ;; renderer samples the surface's buffer -- compositing and direct scanout
      ;; both read from this same draw list.
      (dolist (item scene-items)
        (let ((surface (scene:draw-item-surface item)))
          (when (and surface (eq :buffer (scene:draw-item-kind item)))
            (srv:ensure-surface-sync-acquire surface))))
      (let ((draw-start (ffi:monotonic-seconds))
            (renderer (compositor-renderer compositor)))
        (unless empty
          ;; The card's own cost of this frame, if the renderer can ask for it: opened
          ;; before the first draw and closed after the last, so the answer is the GPU's
          ;; time for *this* frame's commands and not for the flip or the vblank that
          ;; follows them.
          (when renderer (render:begin-gpu-timing renderer))
          ;; The background is the bottom layer, so it is painted only where no item
          ;; paints over it opaquely: a client's opaque region covers its whole window,
          ;; and filling under it is a write the next composite overwrites anyway.
          (let ((background (scene:scene-background-region
                             scene items (unless full damage) :rect rect)))
            (setf (compositor-background-bounds compositor)
                  (render:region-bounds background))
            (unless (render:region-empty-p background)
              (render:target-set-clip target background)
              (render:fill-target target
                                  (cond ((compositor-locked-p compositor)
                                         (compositor-session-lock-background compositor))
                                        (blanked
                                         (compositor-blank-background compositor))
                                        (t
                                         (compositor-background compositor))))
              (render:target-clear-clip target))))
        ;; Even an empty frame walks the items: no pixel is touched, but every mapped
        ;; surface comes back in DRAWN, so its buffer is released and its frame callback
        ;; fires.  A client that asks for a frame without damaging anything is waiting
        ;; for exactly that, and a nested backend needs it to give back the parent buffer
        ;; it was holding.  A blanked frame walks them the same way and draws none of
        ;; them.
        (setf drawn (scene:scene-render-items scene target :items scene-items
                                                    :damage (unless full damage)
                                                    :blank blanked))
        ;; Tearing is allowed only when the frame is not blank and every surface the
        ;; output drew asked for it; a desktop with one game and a panel stays
        ;; synchronised because the panel's content is not the game's to tear.
        (setf (output-frame-tearing-p output)
              (and (not blanked)
                   (not (null drawn))
                   (every (lambda (surface)
                            (eq :async (srv:surface-presentation-hint surface)))
                          drawn)))
        (when renderer (render:end-gpu-timing renderer))
        (setf (compositor-draw-ms compositor)
              (* 1000 (- (ffi:monotonic-seconds) draw-start))))
      ;; The pixels are in the target now, so this is the first moment at which
      ;; presenting them is truthful; see RENDER-FRAME's docstring for what presenting
      ;; first cost.  An empty frame is still announced, and the backend decides whether
      ;; that means anything to present (a nested buffer that already holds these pixels
      ;; has nothing to send).
      (let ((presenter (or (output-frame-presenter output)
                           (and primary-p (compositor-frame-presenter compositor)))))
        (when presenter
          (funcall presenter compositor target (if full :full damage))))
      ;; The damage has been paid; the next frame on this output starts from this list.
      (setf (output-frame-history-p output) t
            (output-last-items output) items)
      (unless full
        (incf (compositor-partial-frame-count compositor)))
      (setf (compositor-last-damage compositor)
            (if full :full (render:region-bounds damage)))
      (values (nreverse drawn) target))))

(defun reclamp-windows (compositor)
  "Keep every window inside its own output after the output changed size; returns how
many moved.

A parent configure that shrinks a nested session would otherwise leave its windows
where they were, half of them outside the new output and unreachable.  The rule is the
one CLAMP-TO-OUTPUT applies to a drag -- a window that fits stays fully inside, and a
window larger than the output covers it -- so this is the same helper the move grab
uses, applied to every window at once.  Popups are not moved here: their node follows
its parent on the next frame, which is where their placement lives."
  (let ((moved 0))
    (dolist (surface (compositor-surfaces compositor))
      (when (and (srv:surface-mapped-p surface) (window-surface-p surface))
        (let ((node (surface-scene-node surface)))
          (when node
            (let ((output (surface-output-of compositor surface)))
              (multiple-value-bind (old-x old-y) (scene:node-position node)
                (grab:clamp-node-to-output node
                                           (output-width output)
                                           (output-height output)
                                           :origin-x (output-x output)
                                           :origin-y (output-y output))
                (multiple-value-bind (new-x new-y) (scene:node-position node)
                  (unless (and (= old-x new-x) (= old-y new-y))
                    (incf moved)
                    (srv:log-message :debug "window ~D re-clamped from (~D, ~D) to (~D, ~D)"
                                     (srv:resource-id surface) old-x old-y new-x new-y)))))))))
    moved))

(defun output-prepared-p (output)
  "Whether a backend supplies OUTPUT's frames -- the output's own preparer, or the
compositor's for the primary output.

That is the question RESIZE-OUTPUT asks before rebuilding a target: a backend's target
belongs to the backend's buffers and a new one would be a target nobody presents."
  (let ((compositor (output-compositor output)))
    (or (output-frame-preparer output)
        (and (eq output (compositor-primary-output compositor))
             (compositor-frame-preparer compositor)))))

(defun set-output-scale (output scale)
  "Give OUTPUT SCALE device pixels per layout coordinate; returns OUTPUT.

SCALE is a positive number and may be fractional: 3/2 is a 4K panel laid out as
2560x1440.  A screen whose scale changed keeps its layout size and draws into a larger
or smaller target (or, when a backend prepares the frames, into whatever the backend
prepares next).  The target is rebuilt only when the framework owns it, the output's
history is forgotten because the new target holds nothing, the wl_output scale goes out
as its ceiling, the fractional answer in 120ths follows through UPDATE-OUTPUT-EVENTS,
and the next frame is a full repaint."
  (unless (and (realp scale) (plusp scale))
    (error "SCALE must be a positive number, not ~S" scale))
  (unless (= scale (output-scale output))
    (let ((compositor (output-compositor output)))
      (setf (output-scale output) scale)
      ;; The scene converts a layout coordinate into device pixels with one number, and it
      ;; is the primary output's scale.  A scene that keeps the number the session was
      ;; made with draws a HiDPI frame against the wrong density everywhere it is asked
      ;; for the default -- the background region without a clip, a snapshot, a hit test
      ;; -- and the caller that passes the scale explicitly is the only one that stays
      ;; right (D221).
      (when (eq output (compositor-primary-output compositor))
        (setf (scene:scene-scale (compositor-scene compositor)) scale))
      (unless (output-prepared-p output)
        (let ((target (output-target output)))
          (when target
            (render:destroy-target target))
          (setf (output-target output)
                (render:make-render-target
                 (or (compositor-renderer compositor) (render:reference-renderer))
                 (output-device-width output)
                 (output-device-height output)))
          (render:fill-target (output-target output)
                              (compositor-background compositor))))
      (setf (output-frame-history-p output) nil
            (output-last-items output) nil)
      (update-output-events compositor)
      (setf (compositor-dirty-p compositor) t)
      (request-frame compositor)))
  output)

(defun resize-output (output width height)
  "Make OUTPUT WIDTH by HEIGHT layout coordinates, and announce it; return OUTPUT.

A screen whose mode changed is the caller: the VT backend reprograms a connector after
a cable change or a different monitor and knows the new size, and this makes the model
agree.  The output's own target is rebuilt only when the framework owns it; an output a
backend prepares gets the next frame's target from that backend's preparer, which is
sized from the new scanout.  Windows on the output are brought back inside it, the
wl_output and xdg-output events go out, and the next frame is a full repaint because
the new target holds nothing that can be trusted."
  (unless (and (= width (output-width output)) (= height (output-height output)))
    (let ((compositor (output-compositor output)))
      (setf (output-width output) width
            (output-height output) height)
      (unless (output-prepared-p output)
        (let ((target (output-target output)))
          (when target
            (render:destroy-target target))
          (setf (output-target output)
                (render:make-render-target
                 (or (compositor-renderer compositor) (render:reference-renderer))
                 (round (* width (output-scale output)))
                 (round (* height (output-scale output)))))
          (render:fill-target (output-target output)
                              (compositor-background compositor))))
      (setf (output-frame-history-p output) nil
            (output-last-items output) nil)
      (reclamp-windows compositor)
      (update-output-events compositor)
      (setf (compositor-dirty-p compositor) t)
      (request-frame compositor)))
  output)

(defun resize-compositor (compositor width height)
  "Make COMPOSITOR a WIDTH x HEIGHT output; returns it.

WIDTH and HEIGHT are layout coordinates; the target keeps its device-pixel scale.  The
scene and the compositor's own memory target are rebuilt, because both are sized by the
output.  A backend with a frame preparer keeps its own destination -- the nested
backend's is the parent's shm buffer, which that backend rebuilds itself -- so only the
parts the framework owns change here.

Windows are kept on the output (RECLAMP-WINDOWS) and the next frame is a full
repaint, because the new target holds nothing that can be trusted."
  (unless (and (= width (compositor-width compositor))
               (= height (compositor-height compositor)))
    (setf (compositor-width compositor) width
          (compositor-height compositor) height
          (scene:scene-width (compositor-scene compositor)) width
          (scene:scene-height (compositor-scene compositor)) height)
    (unless (compositor-frame-preparer compositor)
      (render:destroy-target (compositor-target compositor))
      (setf (compositor-target compositor)
            (render:make-render-target
             (or (compositor-renderer compositor) (render:reference-renderer))
             (round (* width (compositor-scale compositor)))
             (round (* height (compositor-scale compositor)))))
      (render:fill-target (compositor-target compositor)
                          (compositor-background compositor)))
    ;; The windows are the size they are; the output is not.  Anything that no longer
    ;; fits is brought back inside, each into the output it belongs to.
    (reclamp-windows compositor)
    ;; The target is new (headless) or the parent's buffer is (nested), so nothing it
    ;; holds can be trusted: every output repaints in full.
    (setf (compositor-last-items compositor) nil
          (compositor-frame-history-p compositor) nil)
    (dolist (output (compositor-outputs compositor))
      (setf (output-frame-history-p output) nil))
    (setf (compositor-dirty-p compositor) t)
    (update-output-events compositor))
  compositor)

(defun write-frame-png (compositor path)
  "Write the current target to PATH as a PNG: the screenshot, and a test's artefact.

PATH is the file to write.  The image is the target's own size, so a scale-2 output
writes twice the layout size: a screenshot of what a screen would show, rather than of
the coordinate space behind it."
  (let ((target (compositor-target compositor)))
    (png:write-png path (render:target-octets-copy target)
                   (render:target-width target)
                   (render:target-height target))))

(defun frame-pixel (compositor x y)
  "The premultiplied 0xAARRGGBB pixel at layout coordinates (X, Y) of the current
target.

X and Y are output-local *layout* coordinates, the space every policy and every test
speaks; on a scale-2 output the pixel read is that coordinate's top-left device pixel.
A caller that wants a device pixel calls FRAME-PIXEL-DEVICE."
  (render:target-pixel (compositor-target compositor)
                        (round (* x (compositor-scale compositor)))
                        (round (* y (compositor-scale compositor)))))

(defun frame-octets (compositor)
  "A copy of the current target's pixels (BGRA octets): a screenshot, or evidence.

Copied out of the mapping, so a caller may keep it while the next frame is drawn,
which is how a test compares an incremental frame with a full one."
  (render:target-octets-copy (compositor-target compositor)))

(defun frame-pixel-device (compositor x y)
  "The premultiplied 0xAARRGGBB pixel at device coordinates (X, Y) of the current target."
  (render:target-pixel (compositor-target compositor) x y))

(defun output-damage-bounds (compositor)
  "What the last frame repainted: :FULL, or (X Y WIDTH HEIGHT) of the damage."
  (compositor-last-damage compositor))

;;; ---------------------------------------------------------------------------
;;; Popups: placement, the grab, and the way back
;;;
;;; The protocol layer (wayland.server) owns the popup state machine; what is left for
;;; a compositor is the three things it alone can know: where the output is, so the
;;; position can be constrained; what the pointer does while a popup holds an explicit
;;; grab; and what to do when the popup goes away.
;;; ---------------------------------------------------------------------------

(defun popup-compositor (surface)
  "The compositor a wl_surface's popup belongs to, or NIL.

SURFACE is the popup's own wl_surface; NIL means it has no owner, or its owner is not
a HEADLESS-COMPOSITOR."
  (let ((owner (and surface (srv:surface-owner surface))))
    (and owner (cf-compositor-headless owner))))

(defmethod srv:popup-constraint-box ((surface cf-surface) popup)
  "The output, expressed in the space of POPUP's parent's window geometry.

The configure's (x, y) is relative to the upper-left corner of the parent's window
geometry, so the output's bounds are that same origin taken *negative*: a parent whose
geometry starts at (32, 32) of a 1280x800 output constrains its popups to the box
(-32 -32 1280 800).  Returns NIL when the parent has no place yet."
  (let ((compositor (popup-compositor surface)))
    (when compositor
      (multiple-value-bind (parent-x parent-y) (popup-parent-geometry popup)
        (when parent-x
          (list (- parent-x) (- parent-y)
                (compositor-width compositor) (compositor-height compositor)))))))

(defmethod srv:popup-grab-requested ((surface cf-surface) popup seat serial)
  "A validated xdg_popup.grab: the popup owns the pointer until it is dismissed.

POPUP is the popup, and SEAT and SERIAL are the grab request's seat and serial, which
the protocol layer has already checked.  Returns true when a compositor was found to
start the grab on."
  (declare (ignore seat serial))
  (let ((compositor (popup-compositor surface)))
    (when compositor
      (start-grab compositor (grab:begin-popup-grab popup))
      (srv:log-message :debug "popup ~D: explicit grab" (srv:resource-id popup))
      t)))

(defmethod srv:popup-dismissed ((surface cf-surface) popup reason)
  "POPUP is off the screen: end its grab, and give the keyboard back to its parent.

REASON is the dismissal's cause, which this method does not need.  The node is not
removed here: the surface is already unmapped, so PRUNE-SURFACES drops the node on the
next frame, and doing it here would remove a node from a scene the render loop may be
walking.  Returns NIL."
  (declare (ignore reason))
  (let ((compositor (popup-compositor surface)))
    (when compositor
      (let ((grab (compositor-grab compositor)))
        ;; A grab that swallowed the press that dismissed it stays until that button's
        ;; release has been swallowed too: ending it here would deliver the release to a
        ;; client that never saw the press (GRAB-BUTTON does it).
        (when (and (typep grab 'grab:popup-grab)
                   (eq popup (grab:popup-grab-popup grab))
                   (null (grab:popup-grab-swallowed grab)))
          (grab:grab-end grab :reason :popup-dismissed)))
      ;; Keyboard focus goes back to the window the menu belonged to; a menu that
      ;; kept the keys after closing would type into nothing.
      (when (eq surface (srv:seat-keyboard-focus (compositor-seat compositor)))
        (let* ((parent-shell (srv:xdg-popup-parent popup))
               (parent-surface (and parent-shell (srv:xdg-surface-surface parent-shell))))
          (focus-surface compositor parent-surface))))
    nil))

(defun popup-keeps-pointer-p (compositor popup x y)
  "Whether a press at (X, Y) belongs to POPUP's stack: the popup or one of its siblings.

COMPOSITOR is consulted for the hit test, and X and Y are in output space.  A press
inside any popup of the same toplevel keeps the stack open: submenus are popups of
their own, and clicking a submenu must not read as a click outside the menu it belongs
to."
  (multiple-value-bind (node local-x local-y)
      (scene:scene-hit-test (compositor-scene compositor) x y)
    (declare (ignore local-x local-y))
    (let* ((surface (and node (typep node 'scene:buffer-node)
                              (scene:buffer-node-surface node)))
           (shell (and surface (srv:surface-shell-surface surface)))
           (role (and shell (srv:xdg-surface-role shell))))
      (and (typep role 'srv:xdg-popup)
           (eq (srv:xdg-popup-toplevel role) (srv:xdg-popup-toplevel popup))))))

(defmethod grab:grab-motion ((grab grab:popup-grab) x y)
  "A popup grab is an owner-events grab: the pointer is delivered as usual.

X and Y are where the pointer now is, which this method does not need.  What the grab
changes is who *ends* the interaction, not who hears it, so motion and hover behave
exactly as they would with no grab at all."
  (declare (ignore x y))
  (let ((compositor (grab:grab-owner grab)))
    (when compositor (update-pointer compositor))))

(defmethod grab:grab-button ((grab grab:popup-grab) button state)
  "Inside the stack the client hears the press; outside, the popup is dismissed.

The press that dismisses is swallowed, and so is its release: it was a click on
\"away\" rather than a click on whatever is under the pointer, and a client that acted
on it would be acting on a menu that had already closed.  Returns true in every case,
because a button a popup grab sees is one the client must not also see."
  (let* ((compositor (grab:grab-owner grab))
         (popup (grab:popup-grab-popup grab)))
    (cond
      ((eq state :pressed)
       (if (popup-keeps-pointer-p compositor popup
                                  (compositor-cursor-x compositor)
                                  (compositor-cursor-y compositor))
           (progn (on-pointer-button compositor button state) t)
           (progn
             (pushnew button (grab:popup-grab-swallowed grab))
             (srv:dismiss-popup-chain popup :reason :click-outside)
             t)))
      ((member button (grab:popup-grab-swallowed grab))
       (setf (grab:popup-grab-swallowed grab)
             (remove button (grab:popup-grab-swallowed grab)))
       ;; The dismissal's own release is the last thing this grab has to do.
       (when (null (grab:popup-grab-swallowed grab))
         (grab:grab-end grab :reason :dismissed))
       t)
      (t (on-pointer-button compositor button state) t))))

(defmethod grab:grab-key ((grab grab:popup-grab) key-name state)
  "Plain Escape dismisses the stack, the keyboard half of 'or using the keyboard'.

KEY-NAME is the key and STATE is :pressed or :released.  Alt+Escape is deliberately
*not* consumed: it is the compositor's quit binding, and a menu that swallowed the way
out of the session would be a trap.  Any other key falls through too, so the bindings
and the focused client see what they would without the grab."
  (let ((compositor (grab:grab-owner grab)))
    (when (and (eq state :pressed)
               (string-equal key-name "Escape")
               (not (and compositor
                         (logtest input:+modifier-mod1+
                                  (input:modifiers-depressed
                                   (compositor-modifiers compositor))))))
      (srv:dismiss-popup-chain (grab:popup-grab-popup grab) :reason :keyboard)
      t)))
