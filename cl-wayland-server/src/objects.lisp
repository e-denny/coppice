;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The server's classes, all in one place, so that the other files in this
;;;; package can be read in any order without chasing accessor definitions.
;;;;
;;;; Two kinds of object, as in docs/architecture.md §3:
;;;;
;;;;   RESOURCE    a protocol object the client knows by id: wl_display,
;;;;               wl_registry, wl_callback, and every other interface this
;;;;               server speaks.  A framework or compositor subclasses it and
;;;;               specialises the generated request generic functions on the
;;;;               subclass.
;;;;   DISPLAY     this process's server: the socket, the clients on it and the
;;;;               globals it offers.  A display is neither a resource nor
;;;;               per-client.
;;;;
;;;; A CLIENT is one connection: a socket, its peer's credentials, an object
;;;; table and the two message buffers.  Every id a client learns about lives in
;;;; that client's object table and nowhere else, so teardown is one table walk
;;;; plus a list of resources in creation order.

(in-package #:wayland.server)

;;; ---------------------------------------------------------------------------
;;; Resources
;;; ---------------------------------------------------------------------------

(defclass resource ()
  ((client :initarg :client :reader resource-client)
   (id :initarg :id :reader resource-id)
   (interface :initarg :interface :reader resource-interface)
   (version :initarg :version :initform 1 :reader resource-version)
   ;; A destroyed resource stays allocated until the next GC.  The id leaves the
   ;; client's table at once, but a handler that is still running may hold the
   ;; object, and checking the flag beats dereferencing a tombstone.
   (destroyed-p :initform nil :accessor resource-destroyed-p)
   ;; Called by DESTROY-RESOURCE once the id is gone: a pool unmaps its file and
   ;; closes the descriptor, a buffer drops its reference.  State that owns
   ;; foreign memory has to be released at a defined moment, and destruction of
   ;; the resource is that moment.
   (destroy-function :initarg :destroy-function :initform nil
                     :accessor resource-destroy-function))
  (:documentation
   "A protocol object, identified by its CLIENT and its ID.

Subclass it to give an interface behaviour, and specialise the generated request
generic functions on the subclass:

  (defmethod wl-surface.attach ((surface my-surface) buffer x y) ...)

INTERFACE is the schema object for the interface and VERSION the version the
client bound, which decides which requests are legal on the object.  DESTROYED-P
is true once the id is gone, and DESTROY-FUNCTION, when present, runs at that
moment to release whatever foreign memory the object owns.

Ids, versions and lifetimes are this class's business; what the interface means
is the subclass's."))

;;; ---------------------------------------------------------------------------
;;; Clients
;;; ---------------------------------------------------------------------------

(defclass client ()
  ((id :initarg :id :reader client-id)
   (display :initarg :display :reader client-display)
   (fd :initarg :fd :reader client-fd)
   ;; SO_PEERCRED, kept for log lines and for policy.  The kernel reports the
   ;; credentials once, at accept time (docs/protocol-layer.md §5), so every
   ;; later question about the peer is answered from these three slots.
   (pid :initarg :pid :reader client-pid)
   (uid :initarg :uid :reader client-uid)
   (gid :initarg :gid :reader client-gid)
   (input :initform (make-input-buffer) :reader client-input)
   (output :initform (make-message-buffer :capacity 4096) :reader client-output)
   (objects :initform (make-object-table) :reader client-objects)
   ;; Live resources in creation order, so teardown destroys them in reverse.
   ;; Creation order is the one order the ids do not give: a client-chosen id
   ;; can be reused while a server-chosen id allocated earlier is still live.
   (resources :initform nil :accessor client-resources)
   ;; The client's wl_display resource, which holds id 1.
   (display-resource :initform nil :accessor client-display-resource)
   ;; The reactor source its socket is registered on.
   (source :initform nil :accessor client-source)
   ;; The new_id a request carries is the sender's choice, so the dispatch layer
   ;; stashes it here and the handler claims it with TAKE-NEW-ID.
   (pending-new-ids :initform nil :accessor client-pending-new-ids)
   ;; wl_display.sync callbacks that must fire once this batch of requests is
   ;; done, in the order the syncs arrived.
   (pending-callbacks :initform nil :accessor client-pending-callbacks)
   (closed-p :initform nil :accessor client-closed-p))
  (:documentation
   "One connection: a socket, its peer's credentials, an object table and the
two message buffers.

CLIENT-ID is the display's number for the connection and CLIENT-FD its socket.
CLIENT-OBJECTS maps every id the client knows to its resource; CLIENT-INPUT and
CLIENT-OUTPUT are the wire buffers it is read from and written to;
CLIENT-RESOURCES lists the live resources in creation order, which is the order
teardown walks backwards.  All of it dies together in TEARDOWN-CLIENT, the only
function allowed to free per-client state (docs/architecture.md §7)."))

;;; ---------------------------------------------------------------------------
;;; The display
;;; ---------------------------------------------------------------------------

(defclass display ()
  ((reactor :initarg :reactor :reader display-reactor)
   (name :initarg :name :reader display-name)
   (socket-path :initarg :socket-path :reader display-socket-path)
   (socket-fd :initarg :socket-fd :reader display-socket-fd)
   (lock-fd :initarg :lock-fd :reader display-lock-fd)
   (source :initform nil :accessor display-source)
   ;; Oldest first, so dispatch order is fair and teardown order is defined.
   (clients :initform nil :accessor display-clients)
   ;; Registration order: wl_registry.global events go out in it.
   (globals :initform nil :accessor display-globals)
   (next-global-name :initform 1 :accessor display-next-global-name)
   (next-client-id :initform 1 :accessor display-next-client-id)
   (serial :initform 0 :accessor display-serial)
   ;; The serials this display issued recently, newest first and bounded.  A
   ;; serial exists because a client echoes it back, so two questions have to be
   ;; answerable: whether this display issued it, and how long ago.
   (recent-serials :initform nil :accessor display-recent-serials)
   ;; How many connections one readable event may accept.  Level-triggered
   ;; polling reports the socket again next cycle, so stopping early loses
   ;; nothing, and a connect storm cannot starve the clients already connected.
   (accept-budget :initarg :accept-budget :initform 16 :reader display-accept-budget)
   ;; Activation tokens this display issued and has not seen redeemed, as
   ;; (TOKEN-STRING . EXPIRY) pairs on the monotonic clock.  A token is a
   ;; one-shot capability: issuing it is the answer to a token commit, and
   ;; redeeming it is what an activate request does with the string.
   (activation-tokens :initform nil :accessor display-activation-tokens)
   (activation-token-count :initform 0 :accessor display-activation-token-count)
   ;; The foreign-toplevel managers bound to this display and the toplevels they
   ;; have been told about, so a manager that binds later learns the same list.
   (foreign-toplevel-managers :initform nil
                              :accessor display-foreign-toplevel-managers)
   (foreign-toplevel-toplevels :initform nil
                               :accessor display-foreign-toplevel-toplevels)
   ;; The compositor serving this display, when there is one.  A display is
   ;; created before the compositor object that drives it, so the link is filled
   ;; in afterwards; it exists so a protocol request that names no surface -- a
   ;; session lock, a screen capture -- can still reach the policy object.
   (compositor :initform nil :accessor display-compositor)
   ;; The session lock that is currently in force, or NIL.  One lock at a time
   ;; is the compositor's decision, and this slot is where it is recorded.
   (session-lock :initform nil :accessor display-session-lock)
   ;; The wp_color_management_output_v1 objects alive on this display.  They belong
   ;; to the display rather than to a manager because the manager may be destroyed
   ;; while they stay alive, and a changed output description has to reach every one
   ;; of them.
   (color-outputs :initform nil :accessor display-color-outputs)
   ;; output key -> the wp-image-description record currently cached for that
   ;; output.  A record has a stable identity for as long as the description is
   ;; unchanged, which is what lets clients de-duplicate preferred descriptions.
   (color-output-records :initform (make-hash-table :test #'eql)
                         :accessor display-color-output-records)
   ;; Surfaces that have at least one wp_color_management_surface_feedback_v1
   ;; object.  A surface need not be committed yet, so this list is the
   ;; server's own; it is where an output change finds feedback to notify.
   (color-feedback-surfaces :initform nil :accessor display-color-feedback-surfaces)
   ;; The zwp_input_method_v1 objects a client has bound, so a compositor can
   ;; find the input method client to activate when a text input enables.  The
   ;; interface has no manager request; binding the global is what makes the
   ;; object, and the list is the display's record of them.
   (input-methods :initform nil :accessor display-input-methods)
   (closed-p :initform nil :accessor display-closed-p))
  (:documentation
   "The server: a listening socket, the clients connected to it, the globals it
offers, and the reactor they all run on.

DISPLAY-NAME and DISPLAY-SOCKET-PATH say what the display is called and where
its socket lives, and DISPLAY-REACTOR is the loop that serves it.
DISPLAY-CLIENTS is oldest first, which fixes both dispatch order and teardown
order; DISPLAY-GLOBALS is in registration order, which fixes the order of
wl_registry.global events.  RECENT-SERIALS is the bounded history that makes an
echoed serial checkable.  MAKE-DISPLAY creates the socket and registers the
accept source.  CLOSE-DISPLAY is the single teardown path, and it is
idempotent."))

;;; ---------------------------------------------------------------------------
;;; Globals
;;; ---------------------------------------------------------------------------

(defclass global ()
  ((name :initarg :name :reader global-name)
   ;; The wire name, as a string.  It goes on the wire verbatim and is matched
   ;; against the interface the client asks to bind (docs/protocol-layer.md §8).
   (interface :initarg :interface :reader global-interface)
   (version :initarg :version :reader global-version)
   (resource-class :initarg :resource-class :initform 'resource
                   :reader global-resource-class)
   (bind-function :initarg :bind :initform nil :reader global-bind-function)
   (data :initarg :data :initform nil :reader global-data))
  (:documentation
   "Something the compositor offers to every client: a name, an interface and a
version.

GLOBAL-NAME is the number wl_registry.global carries, GLOBAL-INTERFACE the wire
name a client binds, and GLOBAL-VERSION the highest version offered.
GLOBAL-RESOURCE-CLASS is the class instantiated on bind, and GLOBAL-DATA is the
compositor's own slot for whatever state the global needs.  BIND-FUNCTION, when
present, is called with the newly created resource after a bind succeeds, and is
where a global sends its initial events (wl_output's geometry, wl_seat's
capabilities)."))

;;; ---------------------------------------------------------------------------
;;; The protocol objects
;;;
;;; Thin subclasses of RESOURCE, for the interfaces whose state the transport
;;; need not know about.  They exist as classes so that the dispatch layer has
;;; something to specialise on, and so that state an interface grows later has a
;;; home that leaves the transport alone.
;;; ---------------------------------------------------------------------------

(defclass display-resource (resource)
  ()
  (:documentation "wl_display: always id 1, one per connection."))

(defclass registry (resource)
  ()
  (:documentation
   "wl_registry: one per wl_display.get_registry request.

A client may hold several registries, and each one it holds receives the global
and global_remove events for the globals it was sent."))

(defclass callback (resource)
  ()
  (:documentation
   "wl_callback: created by wl_display.sync, destroyed after it fires once."))

(defclass subcompositor (resource)
  ()
  (:documentation "wl_subcompositor: the factory for wl_subsurface objects.

Its own state is nothing: the objects it makes belong to the client's surfaces and
outlive it, as the protocol says a destroy does."))

(defclass subsurface (resource)
  ((surface :initarg :surface :initform nil :accessor subsurface-surface)
   (parent :initarg :parent :initform nil :accessor subsurface-parent)
   ;; The mode SET_SYNC and SET_DESYNC change, which is immediate state rather
   ;; than double-buffered state.  A sub-surface starts synchronized.
   (synchronized-p :initform t :accessor subsurface-synchronized-p)
   ;; The committed position, in the parent surface's coordinates, and the
   ;; position a parent commit will make current.
   (x :initform 0 :accessor subsurface-x)
   (y :initform 0 :accessor subsurface-y)
   (pending-x :initform 0 :accessor subsurface-pending-x)
   (pending-y :initform 0 :accessor subsurface-pending-y)
   ;; True while a commit by the surface is waiting for its parent's commit,
   ;; because the surface is effectively synchronized.  The pending state is the
   ;; surface's own; this flag says there is any to apply.
   (cached-p :initform nil :accessor subsurface-cached-p))
  (:documentation "wl_subsurface: one wl_surface's place relative to its parent.

The surface's pixels are the surface's; what this object adds is the parent link,
the synchronized/desynchronized mode, the committed position, and the flag that
says a commit is cached for the parent.  The stacking order lives on the parent
surface (SURFACE-SUBSURFACES-BELOW and -ABOVE), because a request changes where
this sub-surface sits among its siblings rather than only its own state."))

(defclass compositor (resource)
  ((surface-class :initarg :surface-class :initform 'surface
                  :accessor compositor-surface-class))
  (:documentation "wl_compositor: the global that makes surfaces and regions.

SURFACE-CLASS is the class create_surface instantiates.  It is a slot, not a
constant, so that a framework subclasses SURFACE and configures the global with
its own class.  Nothing global is redefined to do that: the choice travels with
the bound resource."))

(defclass output (resource)
  ((name :initform "" :accessor output-name)
   (description :initform "" :accessor output-description)
   ;; The logical rectangle: where this output sits in the compositor's space and
   ;; how large it is in layout coordinates.  wl_output has no such events until
   ;; xdg-output, so these are what xdg-output sends and what a hotplug or a
   ;; resize updates.
   (logical-x :initform 0 :accessor output-logical-x)
   (logical-y :initform 0 :accessor output-logical-y)
   (logical-width :initform 0 :accessor output-logical-width)
   (logical-height :initform 0 :accessor output-logical-height)
   ;; Device pixels per layout coordinate.  wl_output.scale carries its ceiling,
   ;; because the protocol's argument is an integer; the real number is kept here
   ;; because a capture converts a layout region into device pixels with it, and
   ;; rounding that up would ask for a buffer the size of a different screen.
   (scale :initform 1 :accessor output-scale)
   ;; The zxdg_output_v1 objects made for this wl_output, so a change can be told
   ;; to every one of them.
   (xdg-outputs :initform nil :accessor output-xdg-outputs))
  (:documentation "wl_output: a global whose content is its events.

The compositor sends geometry and mode on bind.  NAME, DESCRIPTION and the logical
rectangle are kept on the resource because xdg-output sends them and because an
output can change while a client is bound to it."))

;;; ---------------------------------------------------------------------------
;;; Surfaces
;;; ---------------------------------------------------------------------------

(defclass surface (resource)
  ((pending-attach-p :initform nil :accessor surface-pending-attach-p)
   (pending-buffer :initform nil :accessor surface-pending-buffer)
   (pending-x :initform 0 :accessor surface-pending-x)
   (pending-y :initform 0 :accessor surface-pending-y)
   (pending-damage :initform nil :accessor surface-pending-damage)
   ;; Damage in *buffer* coordinates, from wl_surface.damage_buffer (version 4).
   ;; It cannot be mixed with the surface-local list until the commit, because
   ;; the buffer transform and scale may change in between; a compositor converts
   ;; it after the commit has made those current.  PENDING is this commit cycle's,
   ;; BUFFER-DAMAGE the committed list a compositor has not consumed yet.
   (pending-buffer-damage :initform nil :accessor surface-pending-buffer-damage)
   (buffer-damage :initform nil :accessor surface-buffer-damage)
   (pending-frame-callbacks :initform nil :accessor surface-pending-frame-callbacks)
   (current-buffer :initform nil :accessor surface-current-buffer)
   (current-x :initform 0 :accessor surface-current-x)
   (current-y :initform 0 :accessor surface-current-y)
   ;; Callbacks requested by commits that have not been presented yet.
   (committed-callbacks :initform nil :accessor surface-committed-callbacks)
   ;; Committed region state: a list of (x y width height), or NIL for "no
   ;; region".  NIL means "infinitely large" for opaque (nothing is opaque) and
   ;; that the whole surface takes input.  The INPUT region has a third value,
   ;; :EMPTY, for a wl_region with no rectangles (none of the surface takes
   ;; input).  Each pending slot holds a snapshot taken when SET_*_REGION was
   ;; handled, because the client may destroy or mutate a wl_region right after
   ;; sending that request, and weston's clients do; see
   ;; docs/memory-and-rendering.md §3.
   (opaque-region :initform nil :accessor surface-opaque-region)
   (input-region :initform nil :accessor surface-input-region)
   (pending-opaque-region :initform nil :accessor surface-pending-opaque-region)
   (pending-opaque-region-p :initform nil :accessor surface-pending-opaque-region-p)
   (pending-input-region :initform nil :accessor surface-pending-input-region)
   (pending-input-region-p :initform nil :accessor surface-pending-input-region-p)
   (mapped-p :initform nil :accessor surface-mapped-p)
   (committed-p :initform nil :accessor surface-committed-p)
   ;; wl_surface.set_buffer_transform (protocol version 2) and set_buffer_scale
   ;; (version 3).  Validated and stored here; the compositor's renderer reads
   ;; them at frame time and applies the transform and the scale to the buffer.
   (buffer-transform :initform 0 :accessor surface-buffer-transform)
   (buffer-scale :initform 1 :accessor surface-buffer-scale)
   ;; The wl_compositor resource that created this surface.  A framework
   ;; subclasses the compositor and puts its own state behind this.
   (owner :initform nil :accessor surface-owner)
   ;; The shell object that gave this surface a role (an XDG-SURFACE, here), or
   ;; NIL for a bare surface.  A wl_surface has at most one role, and the shell
   ;; object rather than this slot is where the role's state lives.
   (shell-surface :initform nil :accessor surface-shell-surface)
   ;; The zwp_text_input_v3 objects whose keyboard focus is this surface.  A
   ;; client may create several for one seat, and each one is sent enter; the
   ;; list is what SURFACE-TEXT-INPUT-COMMIT walks at commit time for the
   ;; version-2 cursor-rectangle application rule.
   (text-inputs :initform nil :accessor surface-text-inputs)
   ;; The zwp_tablet_tool_v2 resources currently in proximity of this surface
   ;; and the zwp_tablet_pad_v2 resources focused on it.  Both are lists because
   ;; a client may have several tablet-seat objects; surface destruction clears
   ;; the links so no later event names a destroyed surface.
   (tablet-tools :initform nil :accessor surface-tablet-tools)
   (tablet-pads :initform nil :accessor surface-tablet-pads)
   ;; The live zwp_idle_inhibitor_v1 objects made for this surface.  An idle
   ;; inhibitor is not a role: it does not change what the surface is, only what
   ;; the compositor may do to the output while the surface is visible.  More
   ;; than one client object may inhibit the same surface, so this is a list.
   (idle-inhibitors :initform nil :accessor surface-idle-inhibitors)
   ;; wp_presentation_feedback objects armed for the next commit, and those a
   ;; commit has submitted and that are still waiting for their pixels to be
   ;; presented.  A newer commit discards the submitted set; presentation
   ;; delivers it.  Both are lists because a client may ask several times for the
   ;; same submission.
   (pending-presentation-feedbacks
    :initform nil :accessor surface-pending-presentation-feedbacks)
   (submitted-presentation-feedbacks
    :initform nil :accessor surface-submitted-presentation-feedbacks)
   ;; The wp_viewport associated with this surface, or NIL.  One surface has at
   ;; most one, and the object is the client's handle; the crop and scale state
   ;; is double-buffered here and applied by SURFACE-VIEWPORT-COMMIT.
   (viewport :initform nil :accessor surface-viewport)
   (viewport-source :initform nil :accessor surface-viewport-source)
   (viewport-destination :initform nil :accessor surface-viewport-destination)
   (viewport-pending-source :initform nil :accessor surface-viewport-pending-source)
   (viewport-pending-destination :initform nil
                                 :accessor surface-viewport-pending-destination)
   ;; PENDING-P says a request wrote pending state; CLEAR-P says the viewport was
   ;; destroyed and the committed state must go away at the next commit.
   (viewport-pending-p :initform nil :accessor surface-viewport-pending-p)
   (viewport-pending-clear-p :initform nil
                             :accessor surface-viewport-pending-clear-p)
   ;; The wp_fractional_scale_v1 associated with this surface, or NIL.
   (fractional-scale :initform nil :accessor surface-fractional-scale)
   ;; The wl_subsurface that made this surface a sub-surface, or NIL.  Like the
   ;; viewport, it is a role object, not a property: at most one may exist, and
   ;; GET-SUBSURFACE refuses a surface that already has one.
   (subsurface :initform nil :accessor surface-subsurface)
   ;; This surface's sub-surfaces, in the stacking order its commits have made
   ;; current: the ones below it (bottom first) and the ones above it (bottom
   ;; first).  The parent itself sits between the two lists.  The pending copies
   ;; are the state a parent commit will make current, seeded when the first
   ;; request in a commit cycle writes it, because a sub-surface's position and
   ;; stacking requests are double-buffered on the parent rather than on the
   ;; child.
   (subsurfaces-below :initform nil :accessor surface-subsurfaces-below)
   (subsurfaces-above :initform nil :accessor surface-subsurfaces-above)
   (pending-subsurfaces-below :initform nil
                              :accessor surface-pending-subsurfaces-below)
   (pending-subsurfaces-above :initform nil
                              :accessor surface-pending-subsurfaces-above)
   (subsurfaces-pending-p :initform nil :accessor surface-subsurfaces-pending-p)
   ;; Colour management (wp_color_manager_v1): the one wp_color_management_surface_v1
   ;; object this surface may have, the wp_color_management_surface_feedback_v1
   ;; objects made for it, and the double-buffered image description and rendering
   ;; intent.  An image description is a record, not the protocol object, because
   ;; setting one copies the description and the client may destroy its object
   ;; immediately.  NIL means the compositor's sRGB default.
   (color-surface :initform nil :accessor surface-color-surface)
   (color-feedbacks :initform nil :accessor surface-color-feedbacks)
   (color-image-description :initform nil :accessor surface-image-description)
   (color-render-intent :initform nil :accessor surface-render-intent)
   (pending-color-image-description :initform nil
                                    :accessor surface-pending-image-description)
   (pending-color-image-description-p :initform nil
                                      :accessor surface-pending-image-description-p)
   (pending-color-render-intent :initform nil
                                :accessor surface-pending-render-intent)
   ;; Tearing control (wp_tearing_control_v1): the one object this surface may
   ;; have, and the double-buffered presentation hint.  NIL is the protocol's
   ;; default, and the pending copy is made current by SURFACE-TEARING-COMMIT.
   (tearing-control :initform nil :accessor surface-tearing-control)
   (presentation-hint :initform :vsync :accessor surface-presentation-hint)
   (pending-presentation-hint :initform :vsync
                              :accessor surface-pending-presentation-hint)
   (presentation-hint-pending-p :initform nil
                                :accessor surface-presentation-hint-pending-p)
   ;; Explicit synchronization (wp_linux_drm_syncobj_v1): the one surface object
   ;; this surface may have, its double-buffered acquire and release points,
   ;; and the points belonging to the current commit.  A point is a timeline
   ;; handle plus a value; the pending pair is validated and moved to current
   ;; by SURFACE-SYNC-COMMIT.
   (syncobj-surface :initform nil :accessor surface-syncobj-surface)
   (pending-sync-acquire :initform nil :accessor surface-pending-sync-acquire)
   (pending-sync-release :initform nil :accessor surface-pending-sync-release)
   (sync-acquire-point :initform nil :accessor surface-sync-acquire-point)
   (sync-release-point :initform nil :accessor surface-sync-release-point)
   ;; Pointer constraints (zwp_pointer_constraints_v1): the live lock and confine
   ;; objects requested on this surface, at most one per seat.  Each object's
   ;; region and cursor position hint are double-buffered here and applied by
   ;; SURFACE-POINTER-CONSTRAINT-COMMIT.
   (pointer-constraints :initform nil :accessor surface-pointer-constraints))
  (:documentation
   "wl_surface: the pending/current double buffer of everything a client draws.

Requests write only the PENDING-* slots, and COMMIT moves that state across to
the CURRENT-* slots, so an attach or a damage that is never committed changes
nothing on screen.  The opaque and input regions are kept as committed state for
whoever draws or hit-tests the surface.

SHELL-SURFACE is the one hook a role needs.  When it is set, the commit path
calls the role's hooks (see SURFACE.LISP) and the role object owns the protocol
state machine; a surface with no shell surface has no role, and none of the role
checks run."))

(defclass region (resource)
  ((rects :initform nil :accessor region-rects))
  (:documentation
   "wl_region: a set of rectangles, held in REGION-RECTS as a list of
(x y width height).

A region is a set rather than a rectangle: add is union and subtract is
difference, and the representation may hold overlapping or adjacent rectangles.
The protocol defines only the area, so that is legal; a consumer still has to
think in terms of the set and not of one rectangle.  REGION-SUBTRACT gives up to
four pieces per existing rectangle instead of trying to be minimal."))

;;; ---------------------------------------------------------------------------
;;; xdg-shell, version 1
;;;
;;; Five objects, and the job each one does:
;;;
;;;   XDG-WM-BASE     the global.  It makes xdg_surfaces and remembers them, so
;;;                   that destroying it while they are alive is reported as
;;;                   defunct_surfaces.
;;;   XDG-SURFACE     the configure/ack handshake shared by every role: serials
;;;                   sent, serials acked, and whether a buffer has been legal
;;;                   yet.
;;;   XDG-TOPLEVEL    the window: title, app id, size hints, requested states,
;;;                   and the configure that tells the client what to draw.
;;;   XDG-POPUP       the short-lived child: a copied positioner rule, a parent,
;;;                   the geometry the compositor placed it at, and whether it
;;;                   took an explicit grab.
;;;   XDG-POSITIONER  a rule object rather than a surface: size, anchor
;;;                   rectangle, anchor, gravity, constraint adjustment and
;;;                   offset.  A popup takes a copy of it, which is why one
;;;                   positioner can place many popups and can be destroyed as
;;;                   soon as get_popup has been answered.
;;;
;;; The role is a pointer (XDG-SURFACE-ROLE, to a toplevel or a popup), not a
;;; class change: the wl_surface is the same object before and after its role
;;; is set.  A CHANGE-CLASS scheme (see docs/architecture.md §4) pays off only
;;; once the roles share a class hierarchy worth changing into.
;;; ---------------------------------------------------------------------------

(defclass xdg-wm-base (resource)
  ((shell-surfaces :initform nil :accessor xdg-wm-base-shell-surfaces)
   ;; Serials of pings sent and not yet ponged, newest first.
   (pending-pings :initform nil :accessor xdg-wm-base-pending-pings)
   (ping-count :initform 0 :accessor xdg-wm-base-ping-count)
   (pong-count :initform 0 :accessor xdg-wm-base-pong-count))
  (:documentation
   "xdg_wm_base: the global a client binds to make windows.

Its only state is bookkeeping the protocol asks for: the live xdg_surfaces it
created, so that destroying it early is reported as defunct_surfaces, and the
pings it is waiting on, so that a pong can be matched to a ping."))

(defclass zxdg-decoration-manager-v1 (resource)
  ()
  (:documentation
   "zxdg_decoration_manager_v1: the global a client binds to ask for server-side
decorations.

The manager holds no state of its own; the preference lives on the toplevel, which
outlives the decoration object, and the decision lives in the compositor."))

(defclass zxdg-toplevel-decoration-v1 (resource)
  ((toplevel :initarg :toplevel :initform nil
             :accessor zxdg-toplevel-decoration-v1-toplevel)
   (manager :initarg :manager :initform nil
            :accessor zxdg-toplevel-decoration-v1-manager)
   ;; True once a mode has been configured for this object; a v1 client may not
   ;; attach a buffer before the first configure.
   (configured-p :initform nil :accessor zxdg-toplevel-decoration-v1-configured-p))
  (:documentation
   "zxdg_toplevel_decoration_v1: one toplevel's decoration negotiation.

The object is the client's handle on the question; the answer -- the mode in force and
whether the client has asked for one -- is kept on the TOPLEVEL, so destroying the
handle does not lose the preference."))

(defclass xdg-surface (resource)
  ((surface :initarg :surface :initform nil :accessor xdg-surface-surface)
   (wm-base :initarg :wm-base :initform nil :accessor xdg-surface-wm-base)
   ;; ROLE-NAME is :TOPLEVEL or :POPUP once a role object exists; ROLE is that
   ;; object itself.
   (role :initform nil :accessor xdg-surface-role)
   (role-name :initform nil :accessor xdg-surface-role-name)
   ;; The handshake.  CONFIGURED-P is true once a configure has been sent, and
   ;; ACKNOWLEDGED-P once one has been acked, which is the first moment a buffer
   ;; is legal.
   (configured-p :initform nil :accessor xdg-surface-configured-p)
   (acknowledged-p :initform nil :accessor xdg-surface-acknowledged-p)
   (configure-serial :initform nil :accessor xdg-surface-configure-serial)
   ;; Serials sent and not yet consumed by ACK-CONFIGURE, newest first.
   (pending-serials :initform nil :accessor xdg-surface-pending-serials)
   (last-acked-serial :initform nil :accessor xdg-surface-last-acked-serial)
   (ack-count :initform 0 :accessor xdg-surface-ack-count)
   (window-geometry :initform nil :accessor xdg-surface-window-geometry)
   ;; A configure that has been asked for and not sent yet, and whether the idle
   ;; that sends it is queued.  A resize drag asks thousands of times a second
   ;; and the client redraws for each ask, so the asks are coalesced into one
   ;; configure per cycle.
   (pending-configure :initform nil :accessor xdg-surface-pending-configure)
   (configure-queued-p :initform nil :accessor xdg-surface-configure-queued-p)
   (mapped-p :initform nil :accessor xdg-surface-mapped-p)
   ;; NIL once the wl_surface it was created for is gone.  A role that outlives
   ;; its surface then makes every configure a no-op instead of a write to an id
   ;; nobody holds.
   (live-p :initform t :accessor xdg-surface-live-p))
  (:documentation
   "xdg_surface: the configure/ack_configure handshake, independent of the role.

A client's first commit (with no buffer attached) is answered with a configure,
and the client must ack that serial before it may attach a buffer.
PENDING-SERIALS is what makes a stale or invented ack a protocol error instead
of an unnoticed mistake."))

(defclass xdg-toplevel (resource)
  ((shell-surface :initarg :shell-surface :initform nil
                  :accessor xdg-toplevel-shell-surface)
   (title :initform nil :accessor xdg-toplevel-title)
   (app-id :initform nil :accessor xdg-toplevel-app-id)
   (parent :initform nil :accessor xdg-toplevel-parent)
   (min-width :initform 0 :accessor xdg-toplevel-min-width)
   (min-height :initform 0 :accessor xdg-toplevel-min-height)
   (max-width :initform 0 :accessor xdg-toplevel-max-width)
   (max-height :initform 0 :accessor xdg-toplevel-max-height)
   ;; What the compositor is claiming about this window, recomputed into every
   ;; configure instead of echoed back from the client's request: FULLSCREEN-P
   ;; is true only once a compositor has configured the window fullscreen at a
   ;; size, and RESTORE-SIZE is the configure it had before that, so unsetting
   ;; fullscreen puts the earlier size back.  Maximise and minimise are requests
   ;; with no layout behind them, so nothing sets MAXIMIZED-P or MINIMIZED-P.
   (maximized-p :initform nil :accessor xdg-toplevel-maximized-p)
   (fullscreen-p :initform nil :accessor xdg-toplevel-fullscreen-p)
   (restore-size :initform nil :accessor xdg-toplevel-restore-size)
   (activated-p :initform nil :accessor xdg-toplevel-activated-p)
   (minimized-p :initform nil :accessor xdg-toplevel-minimized-p)
   ;; The last configure, for tests and for the REPL.
   (configure-count :initform 0 :accessor xdg-toplevel-configure-count)
   (configure-width :initform 0 :accessor xdg-toplevel-configure-width)
   (configure-height :initform 0 :accessor xdg-toplevel-configure-height)
   (configure-states :initform nil :accessor xdg-toplevel-configure-states)
   (mapped-p :initform nil :accessor xdg-toplevel-mapped-p)
   (closed-p :initform nil :accessor xdg-toplevel-closed-p)
   ;; The live popups of this toplevel, oldest first: creation order *is* the
   ;; stacking order ("a newly created xdg_popup will be stacked on top of all
   ;; previously created xdg_popup surfaces associated with the same xdg_toplevel"),
   ;; and it is what makes "not the topmost popup" answerable.
   (popups :initform nil :accessor xdg-toplevel-popups)
   ;; The decoration object this toplevel has, if any, and the decoration mode it
   ;; asked for: NIL for no preference, :CLIENT-SIDE or :SERVER-SIDE.  The mode
   ;; outlives the decoration object, because a client that destroys and recreates
   ;; its decoration keeps its preference (xdg-decoration v2's rule, applied to v1
   ;; as well because it is the sensible reading).
   (decoration :initform nil :accessor xdg-toplevel-decoration)
   (decoration-mode :initform nil :accessor xdg-toplevel-decoration-mode)
   ;; The mode the compositor last configured, as opposed to the one the client asked
   ;; for: the two differ when the compositor's policy answers something else, and the
   ;; drawing side has to follow the answer rather than the request.  NIL until a
   ;; decoration object has been configured, which is a window nobody negotiated for.
   (decoration-mode-in-force :initform nil :accessor xdg-toplevel-decoration-mode-in-force)
   ;; The zwlr_foreign_toplevel_handle_v1 objects that describe this window to a
   ;; taskbar, one per manager that asked.  Empty until the compositor announces
   ;; the toplevel, which is a statement about the window being shown rather than
   ;; being created.
   (foreign-handles :initform nil :accessor xdg-toplevel-foreign-handles))
  (:documentation
   "xdg_toplevel: a window.

TITLE, APP-ID and the size hints are what a taskbar or a rule engine reads, and
the configure event is what the client reads.  FULLSCREEN-P and RESTORE-SIZE
record what the compositor has already configured instead of what the client
asked for, so that unsetting fullscreen can put back the size the window had.
POPUPS is in creation order, which is stacking order.  Nothing here decides
layout: with a headless output and no scene graph, a mapped toplevel is drawn
where its buffer offset puts it, which is a known limit of this server."))

(defclass xdg-positioner (resource)
  ((size :initform nil :accessor xdg-positioner-size)
   (anchor-rect :initform nil :accessor xdg-positioner-anchor-rect)
   (anchor :initform 0 :accessor xdg-positioner-anchor)
   (gravity :initform 0 :accessor xdg-positioner-gravity)
   (constraint-adjustment :initform 0 :accessor xdg-positioner-constraint-adjustment)
   (offset :initform '(0 0) :accessor xdg-positioner-offset))
  (:documentation
   "xdg_positioner: the rules for placing one child surface, and nothing else.

A positioner is a rule object, so it has no pixels and no place on screen.  SIZE
is (width height), or NIL until set_size is called; ANCHOR-RECT is
(x y width height), or NIL until set_anchor_rect is called.  Those two NILs are
what 'incomplete' means, since a popup may not be created from a positioner that
has neither.  A popup copies the rules at get_popup, so changing or destroying
the positioner afterwards changes nothing."))

(defclass xdg-popup (resource)
  ((shell-surface :initarg :shell-surface :initform nil
                  :accessor xdg-popup-shell-surface)
   ;; The parent xdg_surface, or NIL when the parent is a layer surface (LAYER-PARENT)
   ;; or no other protocol has provided one.
   (parent :initform nil :accessor xdg-popup-parent)
   ;; The parent layer surface when zwlr_layer_surface_v1.get_popup named one.  A
   ;; popup has one parent, so at most one of PARENT and LAYER-PARENT is set.
   (layer-parent :initform nil :accessor xdg-popup-layer-parent)
   ;; The positioner rule as it was when get_popup was called.
   (rule :initform nil :accessor xdg-popup-rule)
   ;; Where the compositor placed it, relative to the parent's window geometry:
   ;; (x y width height), from the xdg_popup.configure that was sent to the
   ;; client.  It is also where the node goes, for the compositor that drew it.
   (geometry :initform nil :accessor xdg-popup-geometry)
   (configure-count :initform 0 :accessor xdg-popup-configure-count)
   (mapped-p :initform nil :accessor xdg-popup-mapped-p)
   ;; An explicit grab: the popup owns the pointer until it is dismissed.
   (grabbed-p :initform nil :accessor xdg-popup-grabbed-p)
   ;; Dismissed by the compositor (or its client): popup_done was sent and the
   ;; surface is unmapped, but the object may still be alive until the client
   ;; destroys it.
   (dismissed-p :initform nil :accessor xdg-popup-dismissed-p))
  (:documentation
   "xdg_popup: a menu, a tooltip, a dropdown.

Its placement is decided once, at the initial configure, from a copy of an
xdg_positioner's rules.  The position is relative to the parent's window
geometry, which is why the arithmetic lives with the protocol (POPUP-POSITION)
and the boundary comes from the compositor (POPUP-CONSTRAINT-BOX), given in the
same space.

PARENT is the xdg_surface it was made against, or NIL when a layer surface adopted
it (LAYER-PARENT); POPUP-PARENT-SURFACE answers either kind.  DISMISSED-P is not the
same as destroyed: the compositor takes a popup off the screen and tells the client
(xdg_popup.popup_done), and the client destroys the object afterwards, in its own time."))

;;; ---------------------------------------------------------------------------
;;; Shared memory
;;; ---------------------------------------------------------------------------

(defclass shm (resource)
  ()
  (:documentation "wl_shm: the global.  It holds no state of its own: the format
list is a constant, and every buffer belongs to a wl_shm_pool."))

(defclass shm-pool (resource)
  ((fd :initarg :fd :initform -1 :accessor shm-pool-fd)
   (size :initarg :size :initform 0 :type integer :accessor shm-pool-size)
   (mapping :initform nil :accessor shm-pool-mapping)
   (mapping-length :initform 0 :type integer :accessor shm-pool-mapping-length)
   ;; The writable view of the same file, made the first time a screen capture
   ;; has pixels to deposit.  NIL means nobody has asked to write yet.
   (write-mapping :initform nil :accessor shm-pool-write-mapping)
   ;; Live buffers, so that destroying the pool can destroy them first.
   (buffers :initform nil :accessor shm-pool-buffers))
  (:documentation "wl_shm_pool: one client file, mapped read-only.

The client keeps writing into the mapping, and the server only reads it at
render time.  The descriptor stays open for the pool's lifetime because a
resize maps the file again, and destroying the pool is the one place that
ownership ends."))

(defclass shm-buffer (resource)
  ((pool :initarg :pool :accessor shm-buffer-pool)
   (offset :initarg :offset :accessor shm-buffer-offset)
   (width :initarg :width :accessor shm-buffer-width)
   (height :initarg :height :accessor shm-buffer-height)
   (stride :initarg :stride :accessor shm-buffer-stride)
   (format :initarg :format :accessor shm-buffer-format)
   ;; A buffer the compositor is drawing from must not be released twice, and a
   ;; buffer still attached to a surface must not be destroyed behind the
   ;; compositor's back.
   (in-use-p :initform nil :accessor shm-buffer-in-use-p)
   (released-p :initform t :accessor shm-buffer-released-p)
   ;; How many surfaces are showing these pixels.  A client may destroy its
   ;; wl_buffer resource once the compositor has released it and then keep the
   ;; picture on screen -- swaylock does exactly that -- so the resource going
   ;; away is not the end of the pixels: the pool's mapping and any renderer's
   ;; copy stay until the last surface stops showing it.  FINISHED-P says the
   ;; buffer has been finished for real, so the work happens once.
   (retained :initform 0 :type integer :accessor shm-buffer-retained)
   (finished-p :initform nil :accessor shm-buffer-finished-p)
   ;; What the client said it changed in these pixels since a renderer last read
   ;; them, in buffer pixels, and how many times it has said so.  Both are
   ;; opaque to the server: the compositor's renderer stores a region it can
   ;; read and compares the count against what it last uploaded, and nothing in
   ;; this layer looks inside either.  A dmabuf buffer splits the same way, with
   ;; the ownership the other way round.
   (damage :initform nil :accessor shm-buffer-damage)
   (damage-generation :initform 0 :type integer :accessor shm-buffer-damage-generation)
   ;; (RENDERER . CACHE), one entry per renderer that has kept something for
   ;; this buffer, a GPU texture in the GPU renderer's case.  It is opaque for
   ;; the same reason: the server owns the buffer's lifetime and the renderer
   ;; owns what it made of the pixels, so each side can free the other's.
   (caches :initform nil :accessor shm-buffer-caches))
  (:documentation "wl_buffer backed by a subrange of a pool.

The pool keeps the buffer alive: destroying the pool destroys its buffers, so a
renderer is never handed a pointer into an unmapped file.

DAMAGE, DAMAGE-GENERATION and CACHES are the renderer's side of that
arrangement.  A shared-memory buffer can change while nothing is drawing it,
because the client writes into the pool between releases, so a renderer that has
copied the pixels somewhere trusted (a texture) needs two facts the server has
and it does not: what changed, and whether anything changed at all."))

;;; ---------------------------------------------------------------------------
;;; Seats and input, wl_seat version 5
;;;
;;; The seat is the one object here that is not a resource: it is a property of
;;; the compositor (a group of devices, with focus), while every client that
;;; binds the global gets its own wl_seat resource beneath it.  Confusing the
;;; two kinds of object is how a compositor ends up with per-client focus:
;;;
;;;   SEAT           one per compositor: capabilities, keymap, focus, pointer
;;;                  position, pressed keys and modifier state.
;;;   SEAT-RESOURCE  one per client bind (wl_seat).  It exists so the client can
;;;                  create the POINTER, KEYBOARD and TOUCH objects, which are
;;;                  the ones events actually travel on.
;;;
;;; Focus lives on the seat, so the question of who gets a key has exactly one
;;; answer.
;;; ---------------------------------------------------------------------------

(defclass seat ()
  ((name :initarg :name :initform "seat0" :accessor seat-name)
   (display :initarg :display :reader seat-display)
   ;; Bitmask of WL-SEAT-CAPABILITY-* values: what this seat can do now.
   (capabilities :initarg :capabilities :initform 0 :accessor seat-capabilities)
   ;; The XKB keymap text every keyboard is given, and the repeat settings that
   ;; follow it.  NIL means there is no keymap yet, which is a valid state while
   ;; a backend is still starting; a keyboard created then gets none.
   (keymap :initform nil :accessor seat-keymap)
   (repeat-rate :initform 25 :accessor seat-repeat-rate)
   (repeat-delay :initform 600 :accessor seat-repeat-delay)
   (bindings :initform nil :accessor seat-bindings)
   ;; Pointer buttons physically down, so a grab can end on the button that
   ;; started it instead of assuming the left one.
   (pressed-buttons :initform nil :accessor seat-pressed-buttons)
   ;; The surface that has keyboard focus, and the one under the pointer.
   (keyboard-focus :initform nil :accessor seat-keyboard-focus)
   (pointer-focus :initform nil :accessor seat-pointer-focus)
   (pointer-x :initform 0 :accessor seat-pointer-x)
   (pointer-y :initform 0 :accessor seat-pointer-y)
   ;; Keycodes physically down, so a focus change can tell the new client
   ;; which presses it is not seeing (wl_keyboard.enter carries the array).
   (pressed-keys :initform nil :accessor seat-pressed-keys)
   ;; Modifier state as the compositor computed it, echoed in
   ;; wl_keyboard.modifiers after every key event.
   (mods-depressed :initform 0 :accessor seat-mods-depressed)
   (mods-latched :initform 0 :accessor seat-mods-latched)
   (mods-locked :initform 0 :accessor seat-mods-locked)
   (group :initform 0 :accessor seat-group)
   ;; The data device.  The selection belongs to the seat for the same reason
   ;; focus does: what the user copied is one answer per seat, not one per
   ;; client, and every client's wl_data_device hears when it changes.  DRAG is
   ;; the one drag in flight, or NIL; a second start_drag cancels the first
   ;; instead of being refused, because a client that lost a button event must
   ;; not be able to wedge the seat.
   (selection :initform nil :accessor seat-selection)
   (data-devices :initform nil :accessor seat-data-devices)
   (drag :initform nil :accessor seat-drag)
   ;; The primary selection, its per-client devices, and the clipboard managers
   ;; that bound data-control.  The primary selection is focus-gated: only the
   ;; client with the keyboard hears a non-null offer, so the devices and their
   ;; current offers are kept here with the focus they answer to.
   (primary-selection :initform nil :accessor seat-primary-selection)
   (primary-selection-devices :initform nil
                              :accessor seat-primary-selection-devices)
   (data-control-devices :initform nil :accessor seat-data-control-devices)
   ;; The zwp_text_input_v3 objects attached to this seat, across clients.
   ;; Text-input focus follows keyboard focus, so a seat-level list is what
   ;; SET-KEYBOARD-FOCUS walks to send enter and leave.
   (text-inputs :initform nil :accessor seat-text-inputs)
   ;; Graphic tablets physically attached to this seat, the tools that have been
   ;; seen on them, and the pads.  These are the compositor's device records, not
   ;; per-client resources: a client learns about them through a
   ;; zwp_tablet_seat_v2, which is materialised for each client from these lists
   ;; so a client that binds late receives the same devices as one that was
   ;; already listening.
   (tablets :initform nil :accessor seat-tablets)
   (tablet-tools :initform nil :accessor seat-tablet-tools)
   (tablet-pads :initform nil :accessor seat-tablet-pads)
   ;; The live zwp_tablet_seat_v2 objects clients have created on this seat.
   ;; They are where later device additions are announced.
   (tablet-seats :initform nil :accessor seat-tablet-seats)
   ;; Functions called after any selection changes, with (SEAT SOURCE PRIMARY-P).
   ;; Data-control registers its mirror here, so a selection set through
   ;; wl_data_device or the primary selection protocol reaches a clipboard
   ;; manager without either module knowing about the other.
   (selection-change-hooks :initform nil :accessor seat-selection-change-hooks))
  (:documentation
   "A seat: capabilities, one keymap, focus, and the modifier state.

SEAT-CAPABILITIES is a bitmask of what the seat can do now, and SEAT-KEYMAP is
the XKB text every keyboard is given.  Keyboard and pointer focus live here,
with the pointer position, the pressed keys and buttons, and the modifier state;
so do the selection, the primary selection, the drag in flight, and the devices
and clipboard managers that mirror them.  The seat is deliberately not a
resource: resources are per client and die with it, while focus and modifier
state outlive any one client, and two clients binding the same global must see
the same seat."))

(defclass seat-resource (resource)
  ((seat :initarg :seat :initform nil :accessor seat-resource-seat)
   (pointers :initform nil :accessor seat-resource-pointers)
   (keyboards :initform nil :accessor seat-resource-keyboards)
   (touches :initform nil :accessor seat-resource-touches))
  (:documentation
   "wl_seat as one client sees it, and the factory for that client's pointer,
keyboard and touch objects.

POINTERS, KEYBOARDS and TOUCHES are lists rather than single slots because the
protocol allows get_pointer to be called twice, so a client that does it gets
two separately identified objects."))

(defclass pointer (resource)
  ((seat :initarg :seat :initform nil :accessor pointer-seat)
   (surface :initform nil :accessor pointer-surface)
   ;; set_cursor's request: the image and its hotspot.  Accepted and recorded,
   ;; though no software cursor is drawn, so nothing reads it.
   (cursor-surface :initform nil :accessor pointer-cursor-surface)
   (cursor-hotspot-x :initform 0 :accessor pointer-cursor-hotspot-x)
   (cursor-hotspot-y :initform 0 :accessor pointer-cursor-hotspot-y)
   ;; The serial of the last set_cursor.  A compositor needs it for cursor
   ;; animation, and a gate needs it as proof that the client received the enter
   ;; that invited the request, which is otherwise invisible from the server's
   ;; side.
   (cursor-serial :initform nil :accessor pointer-cursor-serial)
   ;; The serial of the latest wl_pointer.enter this object was sent.  A cursor
   ;; shape request names the enter that invited it, so this is what set_shape
   ;; compares against; the set_cursor serial above is a different request.
   (enter-serial :initform nil :accessor pointer-enter-serial)
   ;; The named cursor shape the client last set, or NIL when the last request
   ;; named a surface instead.  set_cursor and set_shape replace each other.
   (cursor-shape :initform nil :accessor pointer-cursor-shape)
   ;; The wp_cursor_shape_device_v1 objects made for this pointer.  They become
   ;; inert when the pointer dies, so the pointer keeps the list.
   (cursor-shape-devices :initform nil :accessor pointer-cursor-shape-devices)
   ;; The zwp_locked_pointer_v1 and zwp_confined_pointer_v1 objects made for this
   ;; pointer, the zwp_relative_pointer_v1 objects that read its motion, and the
   ;; gesture objects that follow its focus.  All three lists are walked when the
   ;; pointer dies so the objects become inert.
   (constraints :initform nil :accessor pointer-constraints)
   (relative-pointers :initform nil :accessor pointer-relative-pointers)
   (gestures :initform nil :accessor pointer-gestures))
  (:documentation
   "wl_pointer: enter, leave, motion, button and axis for one client.

CURSOR-SURFACE, CURSOR-HOTSPOT-X, CURSOR-HOTSPOT-Y and CURSOR-SERIAL record the
client's last set_cursor request."))

(defclass keyboard (resource)
  ((seat :initarg :seat :initform nil :accessor keyboard-seat)
   (surface :initform nil :accessor keyboard-surface))
  (:documentation
   "wl_keyboard: the object a client's key events travel on.

Keymap, repeat_info, enter, leave, key and modifiers are the events carried."))

(defclass touch (resource)
  ((seat :initarg :seat :initform nil :accessor touch-seat)
   (surface :initform nil :accessor touch-surface))
  (:documentation
   "wl_touch: the object that exists so a capability-less seat never answers
with an implementation error.

No compositor capability advertises touch and no backend injects it, so the
object exists, receives nothing, and is released normally."))

;;; ---------------------------------------------------------------------------
;;; The data device, wl_data_device_manager version 3
;;;
;;; Four resources, and one object that is deliberately not a resource:
;;;
;;;   DATA-DEVICE-MANAGER  the global.  It is stateless: everything a client
;;;                        can ask it for is a per-client object.
;;;   DATA-SOURCE          what one client offers: a list of mime types, plus
;;;                        send, which asks it to write one, and cancelled,
;;;                        which says the offer was dropped.
;;;   DATA-OFFER           what another client sees: the same mime types and
;;;                        the requests that accept one and receive it.  An
;;;                        offer is the bridge, and it exists so the two
;;;                        clients never name each other.
;;;   DATA-DEVICE          one client's handle on a seat's selection: enter,
;;;                        motion, drop and leave for drags, selection for
;;;                        copies.
;;;   DATA-DRAG            the one drag in flight, with its source, its
;;;                        current target and its position.
;;;
;;; A source is used exactly once, for one selection or one drag.  That is the
;;; protocol's rule rather than a simplification: a second use is `used_source'.
;;; ---------------------------------------------------------------------------

(defclass data-device-manager (resource)
  ()
  (:documentation "wl_data_device_manager: the global, and nothing else.

It carries no state because the protocol gives it none: a source belongs to a
client, an offer to a target, and the selection to a seat."))

(defclass data-source (resource)
  ((mime-types :initform nil :accessor data-source-mime-types)
   ;; The drag-and-drop actions the source would accept (copy, move, ask).  The
   ;; default is the protocol's own: copy and move, with no ask.
   (actions :initform (logior +wl-data-device-manager-dnd-action-copy+
                              +wl-data-device-manager-dnd-action-move+)
            :accessor data-source-actions)
   (used-p :initform nil :accessor data-source-used-p)
   ;; Set when the source is handed to a seat, so that destroying it can undo
   ;; exactly the one thing it was used for.
   (seat :initform nil :accessor data-source-seat)
   (purpose :initform nil :accessor data-source-purpose))
  (:documentation
   "wl_data_source: one client's offer of data.

MIME-TYPES is newest first, because each offer request pushes onto the list; the
offer handed to a target reverses it back into the order the client sent it.
PURPOSE is :SELECTION or :DRAG once the source has been handed to a seat, and
NIL before that.  A second use is the protocol error `used_source', and offering
another type after the source was used is refused."))

(defclass data-offer (resource)
  ((mime-types :initform nil :accessor data-offer-mime-types)
   (source :initarg :source :initform nil :accessor data-offer-source)
   (device :initarg :device :initform nil :accessor data-offer-device)
   ;; A drag's offer is finished by `finish' after the drop; a selection's offer
   ;; lives until the selection changes or either side destroys it.
   (drag-p :initform nil :accessor data-offer-drag-p)
   (accepted-mime :initform nil :accessor data-offer-accepted-mime)
   (accepted-p :initform nil :accessor data-offer-accepted-p)
   (source-actions :initform 0 :accessor data-offer-source-actions)
   ;; What the target said it would accept (set_actions, v3), and whether it has
   ;; finished reading a dropped drag.  NIL actions means it was never asked,
   ;; which is not the same as asking for nothing.
   (actions :initform nil :accessor data-offer-actions)
   (preferred-action :initform nil :accessor data-offer-preferred-action)
   (finished-p :initform nil :accessor data-offer-finished-p))
  (:documentation
   "wl_data_offer: the target's view of a data-source.

It is the only object that names both sides: RECEIVE is forwarded to its source
as wl_data_source.send, which is the one place a descriptor crosses between two
clients' connections."))

(defclass data-device (resource)
  ((seat :initarg :seat :initform nil :accessor data-device-seat))
  (:documentation
   "wl_data_device: a client's handle on one seat's selection and drags.

Its events are the drag protocol: data_offer and enter when a drag arrives over
one of the client's surfaces, motion while it moves, drop when the button comes
up, and leave when it goes elsewhere.  For a copy there is no enter: data_offer
then selection is the whole of it."))

(defclass data-drag ()
  ((seat :initarg :seat :reader data-drag-seat)
   (device :initarg :device :reader data-drag-device)
   (source :initarg :source :initform nil :reader data-drag-source)
   (origin :initarg :origin :initform nil :reader data-drag-origin)
   (icon :initarg :icon :initform nil :reader data-drag-icon)
   (serial :initarg :serial :initform nil :reader data-drag-serial)
   ;; The offer and the surface it was given to: the drag's target, as the
   ;; compositor's hit test last reported it.
   (offer :initform nil :accessor data-drag-offer)
   (target :initform nil :accessor data-drag-target)
   (target-device :initform nil :accessor data-drag-target-device)
   (x :initform 0 :accessor data-drag-x)
   (y :initform 0 :accessor data-drag-y))
  (:documentation
   "The one drag in flight: created by wl_data_device.start_drag, ended by the
drop or by a cancel.

It is not a resource, and deliberately so: nobody binds a drag, nobody may
destroy one, and its lifetime is a button being down.  SOURCE is NIL for a drag
with no source (the protocol allows one, a compositor dragging its own icon).
ORIGIN is the surface the drag started from, ICON the icon surface, which is
recorded and not drawn, and SERIAL the input event that began the drag."))

;;; ---------------------------------------------------------------------------
;;; The primary selection, and data-control
;;;
;;; Both protocols are the same idea as the data device with a different
;;; audience:
;;;
;;;   PRIMARY SELECTION  X11's middle-click clipboard.  It is focus-gated: the
;;;                      client with the keyboard is the only one that hears a
;;;                      non-null offer, and every other device hears null when
;;;                      it loses focus.
;;;
;;;   DATA CONTROL       a clipboard manager's view.  Its client sees both the
;;;                      normal selection and the primary one and may set
;;;                      either, whichever client originally owns it.
;;;
;;; A source is no longer always a wl_data_source.  The shared generics below
;;; let an offer of any kind forward a receive to whatever kind of source is
;;; behind it, which is what makes a selection set through data-control visible
;;; to wl_data_device clients and the other way round.
;;; ---------------------------------------------------------------------------

(defclass primary-selection-device-manager (resource)
  ()
  (:documentation
   "zwp_primary_selection_device_manager_v1: the global, and nothing else.

Like the data device manager it is stateless: a source belongs to a client, an
offer to a target, and the primary selection to a seat."))

(defclass primary-selection-source (resource)
  ((mime-types :initform nil :accessor primary-selection-source-mime-types)
   (seat :initform nil :accessor primary-selection-source-seat))
  (:documentation
   "zwp_primary_selection_source_v1: one client's offer of a primary selection.

MIME-TYPES is newest first, as the offer requests arrive; an offer handed to a
target reverses it into the order the client sent.  SEAT is the seat the source
was set on, so destroying it can clear exactly that selection."))

(defclass primary-selection-device (resource)
  ((seat :initarg :seat :initform nil :accessor primary-selection-device-seat)
   ;; The offer this device was last told about, or NIL.  It is how a focus
   ;; change knows whether the client is still holding a stale offer and needs
   ;; a null selection event, instead of sending null on every change.
   (offer :initform nil :accessor primary-selection-device-offer))
  (:documentation
   "zwp_primary_selection_device_v1: one client's handle on a seat's primary
selection.

Its events are data_offer, the offer's mime types, and selection.  Only the
client with keyboard focus is sent a non-null selection."))

(defclass primary-selection-offer (resource)
  ((mime-types :initform nil :accessor primary-selection-offer-mime-types)
   (source :initarg :source :initform nil :accessor primary-selection-offer-source)
   (device :initarg :device :initform nil :accessor primary-selection-offer-device))
  (:documentation
   "zwp_primary_selection_offer_v1: the target's view of a primary source.

RECEIVE is forwarded to the source's own send event, whichever protocol created
that source."))

(defclass ext-data-control-manager (resource)
  ()
  (:documentation
   "ext_data_control_manager_v1: the global a clipboard manager binds.

The manager holds no state; the devices are per seat and the sources belong to
the client that made them."))

(defclass ext-data-control-source (resource)
  ((mime-types :initform nil :accessor ext-data-control-source-mime-types)
   (used-p :initform nil :accessor ext-data-control-source-used-p)
   (seat :initform nil :accessor ext-data-control-source-seat)
   ;; :SELECTION or :PRIMARY once the source has been handed to a seat.
   (purpose :initform nil :accessor ext-data-control-source-purpose))
  (:documentation
   "ext_data_control_source_v1: a clipboard manager's offer of data.

A source is used once, for either the normal selection or the primary one; a
second use is the protocol error used_source, and an offer after use is
invalid_offer."))

(defclass ext-data-control-device (resource)
  ((seat :initarg :seat :initform nil :accessor ext-data-control-device-seat))
  (:documentation
   "ext_data_control_device_v1: a clipboard manager's handle on one seat.

It hears selection and primary_selection, each preceded by a data_offer and that
offer's mime types, and may set either from a source of its own."))

(defclass ext-data-control-offer (resource)
  ((mime-types :initform nil :accessor ext-data-control-offer-mime-types)
   (source :initarg :source :initform nil :accessor ext-data-control-offer-source)
   (device :initarg :device :initform nil :accessor ext-data-control-offer-device))
  (:documentation
   "ext_data_control_offer_v1: a clipboard manager's view of a source.

It is the same bridge a wl_data_offer is: RECEIVE forwards to the source's send
event, and the two clients never name each other."))

;;; ---------------------------------------------------------------------------
;;; The layer shell
;;;
;;; A layer surface is a role object of the same kind an xdg_surface is: it is
;;; linked from the wl_surface's SHELL-SURFACE slot and the commit path calls its
;;; role hooks.  What it is not is a window: it has no title, no app id and no
;;; place in the focus stack.  Its state -- layer, anchor, desired size, margins,
;;; exclusive zone and keyboard interactivity -- is double-buffered by this
;;; protocol, so the class keeps the committed state and the pending one; the
;;; state itself is a struct in LAYER-SHELL.LISP.
;;; ---------------------------------------------------------------------------

(defclass zwlr-layer-shell-v1 (resource)
  ((surfaces :initform nil :accessor zwlr-layer-shell-v1-surfaces))
  (:documentation
   "zwlr_layer_shell_v1: the global a panel, wallpaper or notification binds.

The manager remembers the layer surfaces it made only so that destroying it can say
what survived, which the protocol already says: the surfaces stay alive.  It holds no
placement policy; where a surface goes is the compositor's answer."))

(defclass zwlr-layer-surface-v1 (resource)
  ((manager :initarg :manager :initform nil :accessor zwlr-layer-surface-v1-manager)
   (surface :initarg :surface :initform nil :accessor zwlr-layer-surface-v1-surface)
   (output :initarg :output :initform nil :accessor zwlr-layer-surface-v1-output)
   (namespace :initarg :namespace :initform "" :accessor zwlr-layer-surface-v1-namespace)
   ;; The committed state and the state a commit will apply, both layer-surface-state
   ;; structs (LAYER-SHELL.LISP).  Requests write the pending one.
   (state :initform nil :accessor zwlr-layer-surface-v1-state)
   (pending :initform nil :accessor zwlr-layer-surface-v1-pending)
   ;; The configure/ack handshake, as for an xdg_surface: a buffer is legal only
   ;; after the first configure has been acked, and every serial sent is kept until
   ;; an ack consumes it.
   (configured-p :initform nil :accessor zwlr-layer-surface-v1-configured-p)
   (acknowledged-p :initform nil :accessor zwlr-layer-surface-v1-acknowledged-p)
   (configure-serial :initform nil :accessor zwlr-layer-surface-v1-configure-serial)
   (pending-serials :initform nil :accessor zwlr-layer-surface-v1-pending-serials)
   (last-acked-serial :initform nil :accessor zwlr-layer-surface-v1-last-acked-serial)
   (ack-count :initform 0 :accessor zwlr-layer-surface-v1-ack-count)
   ;; The size last configured, so a compositor can avoid repeating a configure that
   ;; says nothing new, and the tests can read what the client was told.
   (configure-width :initform 0 :accessor zwlr-layer-surface-v1-configure-width)
   (configure-height :initform 0 :accessor zwlr-layer-surface-v1-configure-height)
   (configure-count :initform 0 :accessor zwlr-layer-surface-v1-configure-count)
   (mapped-p :initform nil :accessor zwlr-layer-surface-v1-mapped-p)
   ;; CLOSED-P is the compositor's closed event: the surface will not be shown again,
   ;; and every later request that would change it is ignored rather than refused.
   (closed-p :initform nil :accessor zwlr-layer-surface-v1-closed-p)
   ;; NIL once the wl_surface it was made for is gone.
   (live-p :initform t :accessor zwlr-layer-surface-v1-live-p))
  (:documentation
   "zwlr_layer_surface_v1: one surface's role as a layer of the desktop.

The state is double-buffered by the protocol itself, unlike xdg-shell's immediate
properties: set_size, set_anchor, set_exclusive_zone, set_margin,
set_keyboard_interactivity and set_layer all write PENDING, and the next wl_surface
commit applies it.  CONFIGURED-P and PENDING-SERIALS make the configure/ack exchange
mean something; MAPPED-P follows the wl_surface's buffer."))

;;; ---------------------------------------------------------------------------
;;; Idle inhibition
;;;
;;; zwp_idle_inhibit_manager_v1 creates a zwp_idle_inhibitor_v1 for a wl_surface.
;;; The inhibitor is a separate object, not a role: any surface may have one, a
;;; surface may have several, and destroying one says nothing about the others.
;;; The live set is kept on the surface, because that is the question the
;;; compositor asks: "may this surface keep the output awake?".
;;; ---------------------------------------------------------------------------

(defclass zwp-idle-inhibit-manager-v1 (resource)
  ((inhibitors :initform nil :accessor zwp-idle-inhibit-manager-v1-inhibitors))
  (:documentation
   "zwp_idle_inhibit_manager_v1: the global a client binds to inhibit idle.

The manager remembers the inhibitor objects it made only so that destroying it can
unlink them from it; the inhibitors themselves survive their manager, as the objects
made by a Wayland manager outlive the manager's own destructor."))

(defclass zwp-idle-inhibitor-v1 (resource)
  ((manager :initarg :manager :initform nil
            :accessor zwp-idle-inhibitor-v1-manager)
   (surface :initarg :surface :initform nil
            :accessor zwp-idle-inhibitor-v1-surface)
   ;; NIL once the wl_surface it named is gone.  The object stays alive because
   ;; the client still owns the id; it simply stops inhibiting anything.
   (live-p :initform t :accessor zwp-idle-inhibitor-v1-live-p))
  (:documentation
   "zwp_idle_inhibitor_v1: one surface's request to keep the output awake.

The protocol has no events and no double-buffered state.  Creating the object is
the request taking effect; destroying it is the request ending.  Whether the
compositor honours it also depends on the surface being visible, which is the
query SURFACE-IDLE-INHIBITED-P answers."))

;;; ---------------------------------------------------------------------------
;;; Presentation feedback
;;;
;;; wp_presentation hands out wp_presentation_feedback objects.  A feedback
;;; request is armed for the next wl_surface.commit, that commit submits it, and
;;; the frame that presents the commit's pixels answers with sync_output events
;;; and one presented event.  A newer commit, an unmapping commit or a destroyed
;;; surface answers discarded instead.  The state lives on the surface, next to
;;; the other objects that refer to it without being roles.
;;; ---------------------------------------------------------------------------

(defclass wp-presentation (resource)
  ((clock-id :initform 1 :accessor wp-presentation-clock-id))
  (:documentation
   "wp_presentation: the global a client binds for presentation timing.

CLOCK-ID is the clock domain the presented timestamps are expressed in; the
default is CLOCK_MONOTONIC, the clock the server's event loop already uses.  The
manager holds no feedback objects of its own: a feedback belongs to a surface, and
the protocol says destroying the manager does not affect objects it made."))

(defclass wp-presentation-feedback (resource)
  ((surface :initarg :surface :initform nil
            :accessor wp-presentation-feedback-surface)
   ;; :ARMED until the next commit submits it, then :SUBMITTED until presentation
   ;; or discard, then :DONE.  The state decides which of the surface's two lists
   ;; holds the object when its id is destroyed.
   (state :initform :armed :accessor wp-presentation-feedback-state))
  (:documentation
   "wp_presentation_feedback: one commit's promise of a presentation timestamp.

The object delivers exactly one event, presented or discarded, and that event is
its destructor.  It is armed by the feedback request and bound to a commit by
SURFACE-COMMIT-NOTED; the compositor's presentation of that commit answers it."))

;;; ---------------------------------------------------------------------------
;;; Named cursor shapes
;;;
;;; wp_cursor_shape_manager_v1 hands a client a wp_cursor_shape_device_v1 for one
;;; wl_pointer.  The device is the client's handle: set_shape names one of the
;;; protocol's enumerated cursors, and the compositor draws its own picture for
;;; it.  The requested shape lives on the pointer, beside the cursor surface that
;;; wl_pointer.set_cursor names, because a pointer draws exactly one image and the
;;; two requests replace each other.
;;; ---------------------------------------------------------------------------

(defclass wp-cursor-shape-manager-v1 (resource)
  ((devices :initform nil :accessor wp-cursor-shape-manager-v1-devices))
  (:documentation
   "wp_cursor_shape_manager_v1: the global a client binds to use named cursors.

The manager remembers the devices it made only so destroying it can unlink them.
A device survives its manager, as the objects a Wayland manager creates generally
do."))

(defclass wp-cursor-shape-device-v1 (resource)
  ((manager :initarg :manager :initform nil
            :accessor wp-cursor-shape-device-v1-manager)
   (pointer :initarg :pointer :initform nil
            :accessor wp-cursor-shape-device-v1-pointer)
   ;; The zwp_tablet_tool_v2 this device was made for, or NIL for a pointer
   ;; device.  At most one of POINTER and TABLET-TOOL is set.
   (tablet-tool :initarg :tablet-tool :initform nil
                :accessor wp-cursor-shape-device-v1-tablet-tool))
  (:documentation
   "wp_cursor_shape_device_v1: one wl_pointer or zwp_tablet_tool_v2 handle on
the named-cursor protocol.

The device becomes inert when its pointer or tablet tool is destroyed; set_shape
on an inert device is ignored rather than refused.  Destroying the device leaves
the cursor shape in force, as the protocol says."))

;;; ---------------------------------------------------------------------------
;;; Logical outputs, fractional scale, and crop-and-scale viewports
;;;
;;; Three protocol objects that describe or change a surface's geometry.  The
;;; output manager objects live on a wl_output so a change can be sent to every
;;; client that asked; the fractional-scale and viewport objects live on a
;;; surface because that is the object whose geometry they change.
;;; ---------------------------------------------------------------------------

(defclass zxdg-output-manager-v1 (resource)
  ((outputs :initform nil :accessor zxdg-output-manager-v1-outputs))
  (:documentation
   "zxdg_output_manager_v1: the global that turns a wl_output into logical geometry.

The manager remembers the objects it made so destroying it can unlink them, as
every manager here does; the objects survive."))

(defclass zxdg-output-v1 (resource)
  ((manager :initarg :manager :initform nil
            :accessor zxdg-output-v1-manager)
   (output :initarg :output :initform nil
           :accessor zxdg-output-v1-output))
  (:documentation
   "zxdg_output_v1: one client's view of a wl_output's logical rectangle.

The state lives on the wl_output; this object is the handle that receives the
logical_position, logical_size, name and description events."))

(defclass wp-fractional-scale-manager-v1 (resource)
  ((objects :initform nil :accessor wp-fractional-scale-manager-v1-objects))
  (:documentation
   "wp_fractional_scale_manager_v1: the global that offers fractional scales."))

(defclass wp-fractional-scale-v1 (resource)
  ((manager :initarg :manager :initform nil
            :accessor wp-fractional-scale-v1-manager)
   (surface :initarg :surface :initform nil
            :accessor wp-fractional-scale-v1-surface))
  (:documentation
   "wp_fractional_scale_v1: one surface's preferred scale, in 120ths.

The object has no state of its own beyond its surface: the value is the
compositor's answer, read from SURFACE-PREFERRED-SCALE when the object is made
and whenever the compositor says it changed."))

(defclass wp-viewporter (resource)
  ((viewports :initform nil :accessor wp-viewporter-viewports))
  (:documentation
   "wp_viewporter: the global that lets a surface crop and scale its buffer.

The manager remembers its viewports for unlinking only; the state lives on the
surface and is applied at commit."))

(defclass wp-viewport (resource)
  ((manager :initarg :manager :initform nil
            :accessor wp-viewport-manager)
   (surface :initarg :surface :initform nil
            :accessor wp-viewport-surface))
  (:documentation
   "wp_viewport: one surface's source rectangle and destination size.

Both are double-buffered by the protocol: SET-SOURCE and SET-DESTINATION write
pending state, and the next wl_surface.commit validates and applies it.  The
object becomes inert, not destroyed, when its surface dies."))

;;; ---------------------------------------------------------------------------
;;; Screen capture
;;;
;;; A capture is a request and an answer, not a persistent object: the manager
;;; makes a frame, the frame announces the buffer it needs, and one copy request
;;; fills it.  The state therefore lives on the frame, and nothing needs a list
;;; on the manager for the objects to outlive it.
;;; ---------------------------------------------------------------------------

(defclass zwlr-screencopy-manager-v1 (resource)
  ()
  (:documentation
   "zwlr_screencopy_manager_v1: the global a screenshot or recorder binds.

The manager holds no state: a frame is answered from the output it names and
the compositor's current pixels, so destroying the manager leaves every frame
it made valid, as the protocol requires."))

(defclass zwlr-screencopy-frame-v1 (resource)
  ((output :initarg :output :initform nil
           :accessor zwlr-screencopy-frame-v1-output)
   ;; Whether the request asked for the pointer to be composited in.  The
   ;; framework answers what its frame contains; see WLR-SCREENCOPY.LISP.
   (overlay-cursor-p :initform nil
                     :accessor zwlr-screencopy-frame-v1-overlay-cursor-p)
   ;; The clipped capture rectangle in the output's layout coordinates, as
   ;; (X Y WIDTH HEIGHT), and the device pixels per layout coordinate it was
   ;; computed with.  Both are fixed when the frame is made, so a resize after
   ;; the frame exists cannot make the announced buffer size a lie.
   (region :initform nil :accessor zwlr-screencopy-frame-v1-region)
   (scale :initform 1 :accessor zwlr-screencopy-frame-v1-scale)
   ;; The buffer shape the client is told to allocate, in device pixels.
   (buffer-width :initform 0 :accessor zwlr-screencopy-frame-v1-buffer-width)
   (buffer-height :initform 0 :accessor zwlr-screencopy-frame-v1-buffer-height)
   ;; :WAITING until the copy request is answered, then :DONE; :FAILED when
   ;; there is nothing to copy.  One copy per frame is the protocol's rule.
   (state :initform :waiting :accessor zwlr-screencopy-frame-v1-state))
  (:documentation
   "zwlr_screencopy_frame_v1: one requested capture of an output or a region.

OUTPUT is the wl_output the frame captures and REGION the clipped rectangle in
its layout coordinates.  BUFFER-WIDTH and BUFFER-HEIGHT are the size the client
must allocate, already multiplied by SCALE.  The frame answers exactly one copy
request: STATE says whether it is still waiting, has been filled, or has
nothing to give."))

;;; ---------------------------------------------------------------------------
;;; Activation and the taskbar's view of the windows
;;;
;;; An activation token is a one-shot capability made by a client and redeemed by
;;; another; a foreign-toplevel handle is one client's view of a window, created
;;; by the server when the compositor says the window is shown.
;;; ---------------------------------------------------------------------------

(defclass xdg-activation-v1 (resource)
  ()
  (:documentation
   "xdg_activation_v1: the global a launcher binds to ask for an activation token.

It holds no state of its own: the tokens live on the display, because a token is
handed from the client that made it to a different client that redeems it."))

(defclass xdg-activation-token-v1 (resource)
  ((serial :initform 0 :accessor xdg-activation-token-v1-serial)
   (seat :initform nil :accessor xdg-activation-token-v1-seat)
   (surface :initform nil :accessor xdg-activation-token-v1-surface)
   (app-id :initform nil :accessor xdg-activation-token-v1-app-id)
   (committed-p :initform nil :accessor xdg-activation-token-v1-committed-p))
  (:documentation
   "xdg_activation_token_v1: one client's request for an activation token.

The setters write fields the commit turns into a token string, or into the empty
string when the serial is not one this display issued.  SEAT and SURFACE are
there for a compositor that wants to weigh the request; the token string itself
is all a later activate request needs."))

(defclass zwlr-foreign-toplevel-manager-v1 (resource)
  ((handles :initform nil :accessor zwlr-foreign-toplevel-manager-v1-handles))
  (:documentation
   "zwlr_foreign_toplevel_manager_v1: a taskbar or dock's list of windows.

The manager remembers the handles it made so destroying it can unlink them; the
handles are resources of their own and the client destroys them."))

(defclass zwlr-foreign-toplevel-handle-v1 (resource)
  ((manager :initform nil :accessor zwlr-foreign-toplevel-handle-v1-manager)
   ;; NIL once the window is gone, which is what makes the handle inert: after
   ;; closed only destroy is legal, and every other request is ignored.
   (toplevel :initform nil :accessor zwlr-foreign-toplevel-handle-v1-toplevel)
   ;; The state values last sent, so a notification that changes nothing sends
   ;; nothing; the array itself is rebuilt per version.
   (state :initform nil :accessor zwlr-foreign-toplevel-handle-v1-state)
   ;; The rectangle a taskbar asked the compositor to use for this window, as
   ;; (X Y WIDTH HEIGHT) in surface coordinates, or NIL.
   (rectangle :initform nil :accessor zwlr-foreign-toplevel-handle-v1-rectangle))
  (:documentation
   "zwlr_foreign_toplevel_handle_v1: one taskbar's view of one window.

TITLE and APP-ID come from the xdg_toplevel and are sent when they change; the
state array is computed from what the compositor has configured.  A handle whose
window is gone keeps its id until the client destroys it, and its requests become
no-ops."))

;;; ---------------------------------------------------------------------------
;;; The session lock
;;;
;;; A lock is a client's claim that the session should be locked, and a lock
;;; surface is one output's picture of the locked session.  The lock object owns
;;; the surfaces and outlives them; the display remembers the lock in force so a
;;; second client's request can be refused.  What a lock means -- blanking, what
;;; is drawn, who has the keyboard -- is the compositor's, through the hooks in
;;; SESSION-LOCK.LISP.
;;; ---------------------------------------------------------------------------

(defclass ext-session-lock-manager-v1 (resource)
  ()
  (:documentation
   "ext_session_lock_manager_v1: the global a lock client binds.

The manager holds no state: a session lock is an object of its own, and
destroying the manager leaves the locks it made valid."))

(defclass ext-session-lock-v1 (resource)
  ((manager :initarg :manager :initform nil :accessor ext-session-lock-v1-manager)
   ;; The compositor the request was answered by, kept so the unlock hook can
   ;; reach the same policy object without another lookup.
   (compositor :initform nil :accessor ext-session-lock-v1-compositor)
   ;; The lock surfaces this lock made, newest first.  Destroying a lock does not
   ;; destroy them: the client still owns their ids.
   (surfaces :initform nil :accessor ext-session-lock-v1-surfaces)
   ;; LOCKED-P is true once the locked event has been sent, and it is what makes
   ;; unlock_and_destroy legal and destroy a protocol error.
   (locked-p :initform nil :accessor ext-session-lock-v1-locked-p)
   ;; FINISHED-P is true once the finished event has been sent, which is the
   ;; compositor's refusal: the lock will never be in force.
   (finished-p :initform nil :accessor ext-session-lock-v1-finished-p))
  (:documentation
   "ext_session_lock_v1: one client's attempt to lock the session.

A lock is answered with exactly one of locked or finished.  While LOCKED-P is
true the session is locked and the client owns what is drawn; FINISHED-P says the
compositor refused, and the client destroys the object."))

(defclass ext-session-lock-surface-v1 (resource)
  ((lock :initarg :lock :initform nil :accessor ext-session-lock-surface-v1-lock)
   (surface :initarg :surface :initform nil
            :accessor ext-session-lock-surface-v1-surface)
   (output :initarg :output :initform nil
           :accessor ext-session-lock-surface-v1-output)
   ;; The configure/ack handshake.  A lock surface is configured once when it is
   ;; made and may be configured again when the output changes; every serial sent
   ;; is kept until an ack consumes it.
   (configure-serial :initform nil
                     :accessor ext-session-lock-surface-v1-configure-serial)
   (configure-width :initform 0
                    :accessor ext-session-lock-surface-v1-configure-width)
   (configure-height :initform 0
                     :accessor ext-session-lock-surface-v1-configure-height)
   (configure-count :initform 0
                    :accessor ext-session-lock-surface-v1-configure-count)
   (pending-serials :initform nil
                    :accessor ext-session-lock-surface-v1-pending-serials)
   (last-acked-serial :initform nil
                      :accessor ext-session-lock-surface-v1-last-acked-serial)
   (acknowledged-p :initform nil
                   :accessor ext-session-lock-surface-v1-acknowledged-p)
   ;; The size the client acknowledged, which the next commit's buffer must
   ;; match; zero before the first ack.
   (acked-width :initform 0 :accessor ext-session-lock-surface-v1-acked-width)
   (acked-height :initform 0 :accessor ext-session-lock-surface-v1-acked-height)
   (mapped-p :initform nil :accessor ext-session-lock-surface-v1-mapped-p)
   ;; NIL once the wl_surface it was made for is gone.
   (live-p :initform t :accessor ext-session-lock-surface-v1-live-p))
  (:documentation
   "ext_session_lock_surface_v1: one output's surface while the session is locked.

OUTPUT is the wl_output the surface covers, and the configure names the exact
size it must be.  A commit before the first ack_configure is a protocol error, and
so is a commit with a null buffer or a buffer of the wrong size.  MAPPED-P follows
the wl_surface's buffer, and LIVE-P is false once the wl_surface is gone."))

;;; A role object that is not an xdg_surface has no xdg role.  The framework asks
;;; every surface's role object whether it is a window, and a layer surface is a
;;; role object too: the answer is no, rather than a type error on the commit path.

(defmethod xdg-surface-role ((shell resource)) nil)
(defmethod xdg-surface-role-name ((shell resource)) nil)
(defmethod xdg-surface-window-geometry ((shell resource)) nil)

;;; A layer surface does have a name, and the one place that benefits is the error a
;;; client gets for trying to give a second role to a surface: "already has the NIL
;;; role" would be true but useless.
(defmethod xdg-surface-role-name ((shell zwlr-layer-surface-v1)) :layer-surface)
(defmethod xdg-surface-role-name ((shell ext-session-lock-surface-v1))
  :session-lock-surface)

(defgeneric popup-parent-surface (popup)
  (:documentation
   "The wl_surface POPUP is placed against, or NIL when it has no parent yet.

An xdg_popup's parent is an xdg_surface or, as the layer shell allows, a layer
surface; this is the one question placement asks of either.")
  (:method ((popup xdg-popup))
    (let ((shell (xdg-popup-parent popup)))
      (or (and shell (xdg-surface-surface shell))
          (let ((layer (xdg-popup-layer-parent popup)))
            (and layer (zwlr-layer-surface-v1-surface layer)))))))

;;; ---------------------------------------------------------------------------
;;; The shared source interface
;;; ---------------------------------------------------------------------------
;;
;; A seat's selection can be a wl_data_source, a primary selection source or an
;; ext data-control source.  These four generics are all an offer needs from it;
;; the default methods make an unknown source inert rather than an error.

(defgeneric selection-source-mime-types (source)
  (:documentation
   "The mime types SOURCE offers, oldest first, as the target hears them.

SOURCE is any of the selection source objects.  The answer is a fresh list so a
target cannot alter the source's own order.  Returns a list of strings."))

(defgeneric selection-source-send (source mime-type fd)
  (:documentation
   "Ask SOURCE to write MIME-TYPE to FD, closing FD when it cannot.

Each protocol has its own send event; this is the one call an offer of any kind
makes.  Returns true when the event was queued, NIL when the descriptor was
closed instead."))

(defgeneric selection-source-cancelled (source)
  (:documentation
   "Tell SOURCE's client that it no longer owns the selection.

The event name differs between the protocols and this is where that difference
stays.  Returns the event's value."))

(defgeneric selection-source-target (source mime-type)
  (:documentation
   "Tell SOURCE that a target accepted MIME-TYPE, when its protocol has target.

wl_data_source has a target event; the primary and data-control sources do not,
so their method does nothing.  Returns MIME-TYPE."))

(defmethod selection-source-mime-types ((source t))
  (declare (ignore source))
  nil)

(defmethod selection-source-send ((source t) mime-type fd)
  (declare (ignore source mime-type))
  (when (and fd (not (minusp fd)))
    (close-fd fd))
  nil)

(defmethod selection-source-cancelled ((source t))
  (declare (ignore source))
  nil)

(defmethod selection-source-target ((source t) mime-type)
  (declare (ignore source))
  mime-type)

;;; ---------------------------------------------------------------------------
;;; Selection changes, and who mirrors them
;;; ---------------------------------------------------------------------------

(defun note-selection-change (seat source primary-p)
  "Tell SEAT's selection-change hooks that SOURCE is now the selection.

PRIMARY-P says which of the seat's two selections changed.  The hooks are how
data-control mirrors both of them without the data device or the primary
selection protocol knowing that data-control exists.  Returns SOURCE."
  (dolist (hook (seat-selection-change-hooks seat))
    (funcall hook seat source primary-p))
  source)

(defun note-data-control-device (seat device)
  "Register DEVICE on SEAT for both selections, installing the mirror hook.

Returns DEVICE.  The hook is a symbol rather than a closure so it can be tested
for membership: one per seat is enough however many devices the client makes."
  (pushnew device (seat-data-control-devices seat))
  (pushnew 'notify-data-control-selection-change
           (seat-selection-change-hooks seat))
  device)

(defgeneric primary-selection-focus-changed (seat old-surface new-surface)
  (:documentation
   "The keyboard focus on SEAT moved from OLD-SURFACE to NEW-SURFACE.

The primary selection is focus-gated, so the client that lost focus is told its
offer is gone and the client that gained focus is given the current one.  The
method lives in PRIMARY-SELECTION.LISP; SEAT.LISP calls it after the keyboard
enter and leave events are out.  Returns NIL."))

;;; ---------------------------------------------------------------------------
;;; Colour management
;;;
;;; wp_color_manager_v1, its output and surface handles, the image-description
;;; objects and the parametric creator.  The protocol state machine lives in
;;; COLOR-MANAGEMENT.LISP; these classes hold the per-object slots it needs.
;;; ---------------------------------------------------------------------------

(defclass wp-color-manager-v1 (resource)
  ())

(defclass wp-color-management-output-v1 (resource)
  ((key :initarg :key :initform nil :accessor wp-color-management-output-v1-key)
   (output :initarg :output :initform nil
           :accessor wp-color-management-output-v1-output))
  (:documentation
   "wp_color_management_output_v1: one client's handle on an output's colour description.

KEY identifies the output behind the handle independently of the wl_output resource,
which the client may destroy while this object stays alive."))

(defclass wp-color-management-surface-v1 (resource)
  ((surface :initarg :surface :initform nil
            :accessor wp-color-management-surface-v1-surface))
  (:documentation
   "wp_color_management_surface_v1: one surface's colour management handle.

SURFACE is NIL once the wl_surface dies or the handle is destroyed, which is what
makes the object inert."))

(defclass wp-color-management-surface-feedback-v1 (resource)
  ((surface :initarg :surface :initform nil
            :accessor wp-color-management-surface-feedback-v1-surface))
  (:documentation
   "wp_color_management_surface_feedback_v1: asks for a surface's preferred image
description.  SURFACE is NIL when the object is inert."))

(defclass wp-image-description-v1 (resource)
  ((record :initarg :record :initform nil :accessor wp-image-description-v1-record)
   (ready-p :initarg :ready-p :initform nil :accessor wp-image-description-v1-ready-p)
   (failed-p :initform nil :accessor wp-image-description-v1-failed-p)
   (allow-information-p :initarg :allow-information-p :initform nil
                        :accessor wp-image-description-v1-allow-information-p))
  (:documentation
   "wp_image_description_v1: an immutable description of pixel colour encoding.

RECORD is the shared description value; READY-P is true once the ready event has
been sent.  ALLOW-INFORMATION-P records whether get_information is legal for the
request that created this object."))

(defclass wp-image-description-creator-params-v1 (resource)
  ((tf-set-p :initform nil :accessor creator-params-tf-set-p)
   (tf-name :initform nil :accessor creator-params-tf-name)
   (tf-power :initform nil :accessor creator-params-tf-power)
   (primaries-set-p :initform nil :accessor creator-params-primaries-set-p)
   (primaries-name :initform nil :accessor creator-params-primaries-name)
   (primaries :initform nil :accessor creator-params-primaries)
   (luminances-set-p :initform nil :accessor creator-params-luminances-set-p)
   (min-lum :initform nil :accessor creator-params-min-lum)
   (max-lum :initform nil :accessor creator-params-max-lum)
   (reference-lum :initform nil :accessor creator-params-reference-lum)
   (mastering-primaries-set-p :initform nil
                              :accessor creator-params-mastering-primaries-set-p)
   (mastering-primaries :initform nil :accessor creator-params-mastering-primaries)
   (mastering-luminance-set-p :initform nil
                              :accessor creator-params-mastering-luminance-set-p)
   (mastering-min-lum :initform nil :accessor creator-params-mastering-min-lum)
   (mastering-max-lum :initform nil :accessor creator-params-mastering-max-lum)
   (max-cll :initform nil :accessor creator-params-max-cll)
   (max-cll-set-p :initform nil :accessor creator-params-max-cll-set-p)
   (max-fall :initform nil :accessor creator-params-max-fall)
   (max-fall-set-p :initform nil :accessor creator-params-max-fall-set-p)))

(defclass wp-image-description-info-v1 (resource)
  ())

(defclass wp-image-description-reference-v1 (resource)
  ((record :initarg :record :initform nil
           :accessor wp-image-description-reference-v1-record)
   (allow-information-p :initarg :allow-information-p :initform t
                        :accessor wp-image-description-reference-v1-allow-information-p))
  (:documentation
   "wp_image_description_reference_v1: a reference to an image-description record.

This protocol creates no reference objects itself; another protocol may, and
get_image_description turns one back into a wp_image_description_v1."))

;;; ---------------------------------------------------------------------------
;;; Tearing control
;;;
;;; wp_tearing_control_manager_v1 and wp_tearing_control_v1.  The protocol state
;;; machine lives in TEARING-CONTROL.LISP; the surface owns the hint because it
;;; is double-buffered with the surface's other state.
;;; ---------------------------------------------------------------------------

(defclass wp-tearing-control-manager-v1 (resource)
  ((objects :initform nil :accessor wp-tearing-control-manager-v1-objects))
  (:documentation
   "wp_tearing_control_manager_v1: the global that makes per-surface tearing objects.

The manager remembers the objects it made so destroying it can unlink them; the
objects and their hints survive, as the protocol requires."))

(defclass wp-tearing-control-v1 (resource)
  ((manager :initarg :manager :initform nil
            :accessor wp-tearing-control-v1-manager)
   (surface :initarg :surface :initform nil
            :accessor wp-tearing-control-v1-surface))
  (:documentation
   "wp_tearing_control_v1: one surface's request for asynchronous presentation.

SURFACE is NIL once the wl_surface dies or the object is destroyed, which makes
the object inert; the hint itself lives on the surface's double-buffered slots."))

;;; ---------------------------------------------------------------------------
;;; Explicit synchronization
;;;
;;; wp_linux_drm_syncobj_manager_v1, timeline and surface objects.  The state
;;; machine is SYNC-DRM.lisp; the timeline handle itself belongs to the backend
;;; the manager global was registered with, so this layer never touches DRM.
;;; ---------------------------------------------------------------------------

(defclass wp-linux-drm-syncobj-manager-v1 (resource)
  ((backend :initarg :backend :initform nil
            :accessor wp-linux-drm-syncobj-manager-v1-backend))
  (:documentation
   "wp_linux_drm_syncobj_manager_v1: the factory global for explicit sync.

BACKEND is the DRM (or recording) implementation of the timeline calls.  The
manager may be destroyed while its timeline and surface objects stay alive, so
each object copies what it needs rather than keeping a link back to it."))

(defclass wp-linux-drm-syncobj-timeline-v1 (resource)
  ((timeline :initarg :timeline :initform nil
             :accessor wp-linux-drm-syncobj-timeline-v1-timeline))
  (:documentation
   "wp_linux_drm_syncobj_timeline_v1: one client's imported DRM syncobj timeline.

TIMELINE is the reference-counted handle wrapper from SYNC-DRM.LISP.  Destroying
the resource drops one reference; timeline points set by surface objects keep
their own reference so the handle outlives the resource until those points are
replaced or released, as the protocol requires."))

(defclass wp-linux-drm-syncobj-surface-v1 (resource)
  ((surface :initarg :surface :initform nil
            :accessor wp-linux-drm-syncobj-surface-v1-surface))
  (:documentation
   "wp_linux_drm_syncobj_surface_v1: the per-surface explicit-sync object.

SURFACE is NIL once the wl_surface dies, which makes requests on the object
report no_surface.  The pending and committed points live on the wl_surface,
double-buffered with its other state."))

;;; ---------------------------------------------------------------------------
;;; Pointer constraints and relative pointer
;;;
;;; zwp_pointer_constraints_v1, zwp_locked_pointer_v1, zwp_confined_pointer_v1,
;;; zwp_relative_pointer_manager_v1 and zwp_relative_pointer_v1.  The protocol
;;; state machines live in POINTER-CONSTRAINTS.LISP and RELATIVE-POINTER.LISP;
;;; the surface owns the live constraints because they are per-surface, and the
;;; pointer owns the relative pointers because they share its focus.
;;; ---------------------------------------------------------------------------

(defclass zwp-pointer-constraints-v1 (resource)
  ((constraints :initform nil :accessor zwp-pointer-constraints-v1-constraints))
  (:documentation
   "zwp_pointer_constraints_v1: the global that makes pointer constraint objects.

The manager remembers the objects it made so destroying it can unlink them; the
constraints themselves survive, as the protocol requires."))

(defclass pointer-constraint (resource)
  ((manager :initarg :manager :initform nil
            :accessor pointer-constraint-manager)
   (surface :initarg :surface :initform nil
            :accessor pointer-constraint-surface)
   (pointer :initarg :pointer :initform nil
            :accessor pointer-constraint-pointer)
   (seat :initarg :seat :initform nil
         :accessor pointer-constraint-seat)
   ;; :ONESHOT or :PERSISTENT.  A oneshot constraint never activates again once it
   ;; has deactivated, which SPENT-P records.
   (lifetime :initarg :lifetime :initform :oneshot
             :accessor pointer-constraint-lifetime)
   (active-p :initform nil :accessor pointer-constraint-active-p)
   (spent-p :initform nil :accessor pointer-constraint-spent-p)
   ;; Committed region and pending copy: NIL means the surface's input region,
   ;; :EMPTY an empty wl_region, and a list the rectangles.  The region is
   ;; snapshotted at request time because the client may destroy the wl_region
   ;; immediately, as it may with wl_surface.set_input_region.
   (region :initform nil :accessor pointer-constraint-region)
   (pending-region :initform nil :accessor pointer-constraint-pending-region)
   (pending-region-p :initform nil :accessor pointer-constraint-pending-region-p))
  (:documentation
   "The shared state of zwp_locked_pointer_v1 and zwp_confined_pointer_v1.

SURFACE and POINTER are NIL once either dies, which makes the object inert: its
requests are ignored and it may still be destroyed.  SEAT is the pointer's seat,
kept so the object can still find its seat when the pointer link is cleared."))

(defclass zwp-locked-pointer-v1 (pointer-constraint)
  ((cursor-position-hint :initform nil
                         :accessor zwp-locked-pointer-v1-cursor-position-hint)
   (pending-cursor-position-hint :initform nil
                                 :accessor zwp-locked-pointer-v1-pending-cursor-position-hint)
   (cursor-position-hint-pending-p :initform nil
                                   :accessor zwp-locked-pointer-v1-cursor-position-hint-pending-p))
  (:documentation
   "zwp_locked_pointer_v1: the pointer frozen at its current position.

The cursor position hint is (X Y) in surface-local coordinates, double-buffered
and applied at the surface's next commit.  A compositor may use it to warp the
pointer when the lock is destroyed."))

(defclass zwp-confined-pointer-v1 (pointer-constraint)
  ()
  (:documentation
   "zwp_confined_pointer_v1: the pointer kept inside a region of the surface.

Everything it carries is the shared constraint state; confinement clamps the
pointer on every motion rather than freezing it."))

(defclass zwp-relative-pointer-manager-v1 (resource)
  ((objects :initform nil :accessor zwp-relative-pointer-manager-v1-objects))
  (:documentation
   "zwp_relative_pointer_manager_v1: the global that makes relative pointer objects.

It remembers the objects it made so destroying it can unlink them; the relative
pointers themselves survive."))

(defclass zwp-relative-pointer-v1 (resource)
  ((manager :initarg :manager :initform nil
            :accessor zwp-relative-pointer-v1-manager)
   (pointer :initarg :pointer :initform nil
            :accessor zwp-relative-pointer-v1-pointer))
  (:documentation
   "zwp_relative_pointer_v1: relative motion events for one wl_pointer.

POINTER is NIL once the pointer dies, which makes the object inert: it receives
no events and may still be destroyed."))

;;; ---------------------------------------------------------------------------
;;; Pointer gestures
;;;
;;; zwp_pointer_gestures_v1 and its swipe, pinch and hold objects.  The state
;;; machine lives in POINTER-GESTURES.LISP; the pointer owns the gesture objects
;;; because they follow its focus and die with it.
;;; ---------------------------------------------------------------------------

(defclass zwp-pointer-gestures-v1 (resource)
  ((objects :initform nil :accessor zwp-pointer-gestures-v1-objects))
  (:documentation
   "zwp_pointer_gestures_v1: the global that makes swipe, pinch and hold objects.

It remembers the objects it made so releasing it can unlink them; the gesture
objects themselves survive, as the protocol requires."))

(defclass pointer-gesture (resource)
  ((manager :initarg :manager :initform nil
            :accessor pointer-gesture-manager)
   (pointer :initarg :pointer :initform nil
            :accessor pointer-gesture-pointer)
   ;; The serial of the begin event of the gesture in flight, or NIL between
   ;; gestures.  The end event carries the begin's serial, so a client can pair the
   ;; two, and a NIL slot is also what makes update or end without begin a no-op.
   (begin-serial :initform nil :accessor pointer-gesture-begin-serial))
  (:documentation
   "The shared state of zwp_pointer_gesture_swipe_v1, zwp_pointer_gesture_pinch_v1
and zwp_pointer_gesture_hold_v1.

POINTER is NIL once the pointer dies, which makes the object inert: it receives
no events and may still be destroyed."))

(defclass zwp-pointer-gesture-swipe-v1 (pointer-gesture)
  ()
  (:documentation
   "zwp_pointer_gesture_swipe_v1: multi-finger swipe begin, update and end."))

(defclass zwp-pointer-gesture-pinch-v1 (pointer-gesture)
  ()
  (:documentation
   "zwp_pointer_gesture_pinch_v1: two-finger pinch begin, update and end."))

(defclass zwp-pointer-gesture-hold-v1 (pointer-gesture)
  ()
  (:documentation
   "zwp_pointer_gesture_hold_v1: fingers held still, begin and end."))

;;; ---------------------------------------------------------------------------
;;; Text input
;;;
;;; zwp_text_input_manager_v3 and zwp_text_input_v3.  The state machine lives in
;;; TEXT-INPUT.LISP; the seat owns the list of text inputs because focus follows
;;; the seat's keyboard focus, and the surface keeps the focused objects for the
;;; version-2 cursor-rectangle commit rule.
;;; ---------------------------------------------------------------------------

(defclass zwp-text-input-manager-v3 (resource)
  ((objects :initform nil :accessor zwp-text-input-manager-v3-objects))
  (:documentation
   "zwp_text_input_manager_v3: the global that makes text-input objects.

It remembers the objects it made so destroying it can unlink them; the text
input objects themselves survive, as the protocol requires."))

(defclass zwp-text-input-v3 (resource)
  ((manager :initarg :manager :initform nil
            :accessor text-input-manager)
   (seat :initarg :seat :initform nil :accessor text-input-seat)
   ;; The surface the seat's keyboard focus currently gives this object, or NIL
   ;; after leave.  Requests are ignored without one.
   (surface :initform nil :accessor text-input-surface)
   ;; Number of commit requests received: the serial done carries.  It is the
   ;; object's lifetime count, not reset by focus changes.
   (commit-count :initform 0 :accessor text-input-commit-count)
   ;; Pending (double-buffered) state, modified by the set_* and enable/disable
   ;; requests and applied atomically by commit.  Pending and current both start
   ;; at the protocol's initial values; the pending copy is reset by enter/leave
   ;; and by enable/disable, while the current copy is replaced at commit.
   (pending-enabled-p :initform nil :accessor text-input-pending-enabled-p)
   ;; True when an enable or disable request arrived in this commit cycle, so
   ;; commit knows to invalidate the two cursor-rectangle stages even if the
   ;; enabled value itself did not change.
   (pending-enable-request-p :initform nil
                             :accessor text-input-pending-enable-request-p)
   (pending-surrounding-text :initform nil
                             :accessor text-input-pending-surrounding-text)
   (pending-surrounding-cursor :initform 0
                               :accessor text-input-pending-surrounding-cursor)
   (pending-surrounding-anchor :initform 0
                               :accessor text-input-pending-surrounding-anchor)
   (pending-change-cause :initform 0
                         :accessor text-input-pending-change-cause)
   (pending-content-hint :initform 0
                         :accessor text-input-pending-content-hint)
   (pending-content-purpose :initform 0
                            :accessor text-input-pending-content-purpose)
   (pending-cursor-rect :initform (list 0 0 0 0)
                        :accessor text-input-pending-cursor-rect)
   (pending-available-actions :initform nil
                              :accessor text-input-pending-available-actions)
   (current-enabled-p :initform nil :accessor text-input-current-enabled-p)
   (current-surrounding-text :initform nil
                             :accessor text-input-current-surrounding-text)
   (current-surrounding-cursor :initform 0
                               :accessor text-input-current-surrounding-cursor)
   (current-surrounding-anchor :initform 0
                               :accessor text-input-current-surrounding-anchor)
   (current-change-cause :initform 0
                         :accessor text-input-current-change-cause)
   (current-content-hint :initform 0
                         :accessor text-input-current-content-hint)
   (current-content-purpose :initform 0
                            :accessor text-input-current-content-purpose)
   (current-available-actions :initform nil
                              :accessor text-input-current-available-actions)
   ;; The cursor rectangle has two stages at version 2: commit moves the pending
   ;; rectangle into COMMITTED, and the focused surface's next commit moves it
   ;; into APPLIED.  A version-1 client's commit goes straight to APPLIED.
   (committed-cursor-rect :initform (list 0 0 0 0)
                          :accessor text-input-committed-cursor-rect)
   (applied-cursor-rect :initform (list 0 0 0 0)
                        :accessor text-input-applied-cursor-rect)
   ;; The last show_input_panel/hide_input_panel hint (immediate, not
   ;; double-buffered).
   (panel-shown-p :initform nil :accessor text-input-panel-shown-p))
  (:documentation
   "zwp_text_input_v3: one client's text-input object for one seat.

SURFACE is the seat's keyboard focus as this object sees it, or NIL; pending
state becomes current at COMMIT and the current state is what a compositor
reads through the TEXT-INPUT-CURRENT-* accessors.  CURSOR-RECTANGLE is the
applied rectangle: it follows the two-stage rule at version 2 and is exposed
by TEXT-INPUT-CURSOR-RECTANGLE."))

;;; ---------------------------------------------------------------------------
;;; Input method
;;;
;;; zwp_input_method_v1 and zwp_input_method_context_v1.  The state machine
;;; lives in INPUT-METHOD.LISP; the display keeps the bound input methods and
;;; each context links back to the one that activated it.
;;; ---------------------------------------------------------------------------

(defclass zwp-input-method-v1 (resource)
  ((contexts :initform nil :accessor zwp-input-method-v1-contexts))
  (:documentation
   "zwp_input_method_v1: one input method client's handle on the seat.

The protocol has no manager request; binding the global makes this object.
It remembers the contexts activated on it so destroying it can unlink them."))

(defclass zwp-input-method-context-v1 (resource)
  ((im :initarg :im :initform nil :accessor input-method-context-im)
   ;; The text-input object this context was activated for, set by the compositor
   ;; through SEND-INPUT-METHOD-ACTIVATE.  NIL when none is attached.
   (text-input :initarg :text-input :initform nil
               :accessor input-method-context-text-input)
   (active-p :initform t :accessor input-method-context-active-p)
   ;; The latest commit_state serial sent to this context.  Requests carrying a
   ;; different serial describe an outdated state and are ignored.
   (serial :initform 0 :accessor input-method-context-serial)
   ;; Pending local input method operations, consumed by the next commit_string
   ;; or preedit_string request: delete_surrounding_text and cursor_position are
   ;; applied after the next commit_string, and preedit styling/cursor belong to
   ;; the next preedit_string.
   (pending-delete :initform nil :accessor input-method-context-pending-delete)
   (pending-cursor :initform nil :accessor input-method-context-pending-cursor)
   (preedit-stylings :initform nil :accessor input-method-context-preedit-stylings)
   (preedit-cursor :initform nil :accessor input-method-context-preedit-cursor)
   ;; The wl_keyboard grabbed by grab_keyboard, or NIL.
   (keyboard :initform nil :accessor input-method-context-keyboard))
  (:documentation
   "zwp_input_method_context_v1: one activation of an input method.

IM is the zwp_input_method_v1 object that received activate.  TEXT-INPUT is
the text-input object the compositor linked when it activated the context.
ACTIVE-P becomes NIL when deactivate is sent; requests other than destroy are
ignored afterwards.  SERIAL is the latest commit_state serial, and pending
delete/cursor/styling state is what the next commit_string or preedit_string
consumes."))

;;; ---------------------------------------------------------------------------
;;; Input panel
;;;
;;; zwp_input_panel_v1 and zwp_input_panel_surface_v1: an on-screen keyboard's
;;; surfaces.  The state machine lives in INPUT-METHOD.LISP.
;;; ---------------------------------------------------------------------------

(defclass zwp-input-panel-v1 (resource)
  ((surfaces :initform nil :accessor zwp-input-panel-v1-surfaces))
  (:documentation
   "zwp_input_panel_v1: the global that turns a wl_surface into an input panel.

Only one client should bind it at a time; the compositor chooses which client
is the on-screen keyboard and this object records the surfaces it made."))

(defclass zwp-input-panel-surface-v1 (resource)
  ((panel :initarg :panel :initform nil :accessor input-panel-surface-panel)
   (surface :initarg :surface :initform nil
            :accessor input-panel-surface-surface)
   ;; :TOPLEVEL once set_toplevel was called, :OVERLAY once set_overlay_panel
   ;; was called, NIL before either.  A surface keeps its role object alive
   ;; across the calls; set_toplevel also records output and position.
   (role :initform nil :accessor input-panel-surface-role)
   (output :initform nil :accessor input-panel-surface-output)
   (position :initform 0 :accessor input-panel-surface-position))
  (:documentation
   "zwp_input_panel_surface_v1: one surface's role as an input panel.

ROLE is :TOPLEVEL after set_toplevel, :OVERLAY after set_overlay_panel, and
NIL before either.  OUTPUT and POSITION are the arguments of set_toplevel."))


;;; ---------------------------------------------------------------------------
;;; Tablets
;;;
;;; tablet-v2 has two layers.  TABLET-DEVICE, TABLET-TOOL-DEVICE and
;;; TABLET-PAD-DEVICE are the compositor's device records on a seat: they exist
;;; once per physical device or tool and describe what the protocol calls the
;;; tablet, the tool and the pad.  The ZWP-* classes below are the per-client
;;; resources created from those records; a client that binds after a device
;;; appeared is told about it just as one that was already listening is.  The
;;; state machine lives in TABLET.LISP.
;;; ---------------------------------------------------------------------------

(defclass tablet-device ()
  ((seat :initarg :seat :reader tablet-device-seat)
   (name :initarg :name :initform "" :accessor tablet-device-name)
   (vid :initarg :vid :initform nil :accessor tablet-device-vid)
   (pid :initarg :pid :initform nil :accessor tablet-device-pid)
   (paths :initarg :paths :initform nil :accessor tablet-device-paths)
   (bustype :initarg :bustype :initform nil :accessor tablet-device-bustype)
   (removed-p :initform nil :accessor tablet-device-removed-p)
   ;; The zwp_tablet_v2 resources made for this device, across clients.  They
   ;; outlive the device record when it is removed; REMOVED-P tells them no more
   ;; events will come.
   (resources :initform nil :accessor tablet-device-resources))
  (:documentation
   "A physical tablet on a seat, as the compositor knows it.

NAME, VID, PID, PATHS and BUSTYPE are the static description sent through
zwp_tablet_v2.name, id, path and bustype before done.  RESOURCES is every live
per-client zwp_tablet_v2 made from this record."))

(defclass tablet-tool-device ()
  ((seat :initarg :seat :reader tablet-tool-device-seat)
   (name :initarg :name :initform "" :accessor tablet-tool-device-name)
   ;; One of the protocol's tool types: :pen, :eraser, :brush, :pencil,
   ;; :airbrush, :finger, :mouse or :lens.
   (tool-type :initarg :tool-type :initform :pen
              :accessor tablet-tool-device-tool-type)
   (hardware-serial :initarg :hardware-serial :initform nil
                    :accessor tablet-tool-device-hardware-serial)
   (hardware-id :initarg :hardware-id :initform nil
                :accessor tablet-tool-device-hardware-id)
   (capabilities :initarg :capabilities :initform nil
                 :accessor tablet-tool-device-capabilities)
   (removed-p :initform nil :accessor tablet-tool-device-removed-p)
   (resources :initform nil :accessor tablet-tool-device-resources))
  (:documentation
   "A physical tablet tool, independent of the tablet it is used on.

HARDWARE-SERIAL is the 64-bit unique serial when the tool reports one, and
HARDWARE-ID is the Wacom-format hardware id when it has one.  CAPABILITIES is a
list of keywords from :tilt, :pressure, :distance, :rotation, :slider and
:wheel, sent as one capability event each before done."))

(defclass tablet-pad-device ()
  ((seat :initarg :seat :reader tablet-pad-device-seat)
   (path :initarg :path :initform "" :accessor tablet-pad-device-path)
   ;; The tablet the pad is physically attached to, or NIL for a standalone pad.
   (tablet :initarg :tablet :initform nil :accessor tablet-pad-device-tablet)
   (buttons :initarg :buttons :initform 0 :accessor tablet-pad-device-buttons)
   ;; A list of group plists: :buttons (indices), :rings N, :strips N, :dials N,
   ;; :modes N and :mode N.
   (groups :initarg :groups :initform nil :accessor tablet-pad-device-groups)
   (removed-p :initform nil :accessor tablet-pad-device-removed-p)
   (resources :initform nil :accessor tablet-pad-device-resources))
  (:documentation
   "A physical tablet pad and the groups, rings, strips and dials it offers.

GROUPS is the normalised group description a zwp_tablet_pad_v2 announces: one
entry per group, each with the button indices in the group, how many rings,
strips and dials it has, how many modes, and the starting mode."))

(defclass zwp-tablet-manager-v2 (resource)
  ()
  (:documentation
   "zwp_tablet_manager_v2: the global that makes per-seat tablet objects.

The manager itself carries no state; destroying it leaves the tablet seats and
everything below them alive, as the protocol requires."))

(defclass zwp-tablet-seat-v2 (resource)
  ((manager :initarg :manager :initform nil :accessor tablet-seat-manager)
   ;; The wl_seat resource the client named, and the server seat behind it.
   (wl-seat :initarg :wl-seat :initform nil :accessor tablet-seat-wl-seat)
   (core :initarg :core :initform nil :accessor tablet-seat-core))
  (:documentation
   "zwp_tablet_seat_v2: one client's view of a seat's tablets, tools and pads.

The objects for devices already present are created and announced when this
object is created, and later additions are announced here too."))

(defclass zwp-tablet-v2 (resource)
  ((tablet-seat :initarg :tablet-seat :initform nil :accessor zwp-tablet-v2-tablet-seat)
   (device :initarg :device :initform nil :accessor zwp-tablet-v2-device))
  (:documentation
   "zwp_tablet_v2: one client's handle on a physical tablet.

DEVICE is the physical tablet record; it becomes NIL if only the client's
resource outlives the seat, not when the tablet is removed -- removed is an
event and the client is still expected to destroy the object."))

(defclass zwp-tablet-tool-v2 (resource)
  ((tablet-seat :initarg :tablet-seat :initform nil :accessor zwp-tablet-tool-v2-tablet-seat)
   (device :initarg :device :initform nil :accessor zwp-tablet-tool-v2-device)
   ;; Proximity state: the surface this tool is in proximity of, the tablet
   ;; resource proximity_in named, and the serial that request carried.  NIL
   ;; surface means the tool is out of proximity and receives no axis events.
   (proximity-surface :initform nil :accessor zwp-tablet-tool-v2-proximity-surface)
   (proximity-tablet :initform nil :accessor zwp-tablet-tool-v2-proximity-tablet)
   (proximity-serial :initform nil :accessor zwp-tablet-tool-v2-proximity-serial)
   ;; The cursor surface set_cursor named, and its hot spot and serial.
   (cursor-surface :initform nil :accessor zwp-tablet-tool-v2-cursor-surface)
   (cursor-serial :initform nil :accessor zwp-tablet-tool-v2-cursor-serial)
   (cursor-hotspot-x :initform 0 :accessor zwp-tablet-tool-v2-cursor-hotspot-x)
   (cursor-hotspot-y :initform 0 :accessor zwp-tablet-tool-v2-cursor-hotspot-y)
   ;; The named cursor shape from wp_cursor_shape_device_v1.set_shape, or NIL
   ;; when a surface image is in use.
   (cursor-shape :initform nil :accessor zwp-tablet-tool-v2-cursor-shape)
   (cursor-shape-devices :initform nil
                         :accessor zwp-tablet-tool-v2-cursor-shape-devices))
  (:documentation
   "zwp_tablet_tool_v2: one client's handle on a physical tool.

PROXIMITY-SURFACE is the surface the tool entered on, or NIL out of proximity;
PROXIMITY-SERIAL is the serial proximity_in carried, which set_cursor and
wp_cursor_shape_device_v1.set_shape must echo.  CURSOR-SURFACE and CURSOR-SHAPE
are the two mutually exclusive cursor images the client may name."))

(defclass zwp-tablet-pad-v2 (resource)
  ((tablet-seat :initarg :tablet-seat :initform nil :accessor zwp-tablet-pad-v2-tablet-seat)
   (device :initarg :device :initform nil :accessor zwp-tablet-pad-v2-device)
   (groups :initform nil :accessor zwp-tablet-pad-v2-groups)
   ;; Pad focus: the surface enter named and the tablet resource that event
   ;; carried.  Button, ring, strip and dial events go only to a focused pad.
   (focus-surface :initform nil :accessor zwp-tablet-pad-v2-focus-surface)
   (focus-tablet :initform nil :accessor zwp-tablet-pad-v2-focus-tablet)
   (focus-serial :initform nil :accessor zwp-tablet-pad-v2-focus-serial)
   ;; button index -> (description . serial) from set_feedback.
   (button-feedback :initform nil :accessor zwp-tablet-pad-v2-button-feedback))
  (:documentation
   "zwp_tablet_pad_v2: one client's handle on a physical pad.

GROUPS are the zwp_tablet_pad_group_v2 resources announced for this pad, and
FOCUS-SURFACE is the surface it is currently focused on, or NIL."))

(defclass zwp-tablet-pad-group-v2 (resource)
  ((pad :initarg :pad :initform nil :accessor zwp-tablet-pad-group-v2-pad)
   (index :initarg :index :initform 0 :accessor zwp-tablet-pad-group-v2-index)
   (buttons :initarg :buttons :initform nil
            :accessor zwp-tablet-pad-group-v2-buttons)
   (rings :initform nil :accessor zwp-tablet-pad-group-v2-rings)
   (strips :initform nil :accessor zwp-tablet-pad-group-v2-strips)
   (dials :initform nil :accessor zwp-tablet-pad-group-v2-dials)
   (modes :initarg :modes :initform 1 :accessor zwp-tablet-pad-group-v2-modes)
   (mode :initarg :mode :initform 0 :accessor zwp-tablet-pad-group-v2-mode)
   ;; The serial of the last mode_switch sent for this group, which ring/strip/
   ;; dial set_feedback requests must echo to be accepted.
   (mode-serial :initform nil
                :accessor zwp-tablet-pad-group-v2-mode-serial))
  (:documentation
   "zwp_tablet_pad_group_v2: a group of a pad's buttons, rings, strips and dials.

MODE is the current mode and MODE-SERIAL the serial of the last mode_switch
event sent for this group."))

(defclass zwp-tablet-pad-ring-v2 (resource)
  ((group :initarg :group :initform nil :accessor zwp-tablet-pad-ring-v2-group)
   (index :initarg :index :initform 0 :accessor zwp-tablet-pad-ring-v2-index)
   (feedback :initform nil :accessor zwp-tablet-pad-ring-v2-feedback))
  (:documentation
   "zwp_tablet_pad_ring_v2: one ring on a pad group."))

(defclass zwp-tablet-pad-strip-v2 (resource)
  ((group :initarg :group :initform nil :accessor zwp-tablet-pad-strip-v2-group)
   (index :initarg :index :initform 0 :accessor zwp-tablet-pad-strip-v2-index)
   (feedback :initform nil :accessor zwp-tablet-pad-strip-v2-feedback))
  (:documentation
   "zwp_tablet_pad_strip_v2: one strip on a pad group."))

(defclass zwp-tablet-pad-dial-v2 (resource)
  ((group :initarg :group :initform nil :accessor zwp-tablet-pad-dial-v2-group)
   (index :initarg :index :initform 0 :accessor zwp-tablet-pad-dial-v2-index)
   (feedback :initform nil :accessor zwp-tablet-pad-dial-v2-feedback))
  (:documentation
   "zwp_tablet_pad_dial_v2: one dial on a pad group (protocol version 2)."))
