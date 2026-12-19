# `cl-compositor-framework`

A Lisp framework that does what wlroots does for C compositors: it owns the boring,
error-prone, hardware-and-protocol plumbing so that a compositor is a few hundred lines of
policy. It is **not** a binding to wlroots and it does not link it (D2).

This document defines what the framework provides, the contracts each module upholds, and
what a compositor author actually writes.

---

## 1. Module map

Names are ours; the right-hand column states the correspondence openly, because the
decomposition is the part worth copying.

| Module | Corresponds to | Phase | Responsibility |
|---|---|---|---|
| `cf.backend` | `wlr_backend` + autocreate | 2 | one interface over headless, nested, DRM; outputs and input device events |
| `cf.backend.headless` | `wlr_backend_headless` | 2 | fake output(s), frame timer, deterministic pixels |
| `cf.backend.nested` | `wlr_backend_wayland` | 3 | our compositor as a client of a parent compositor |
| `cf.backend.drm` | `wlr_backend_drm` (dumb path) | 4 | the card, connectors, encoders, CRTCs, mode choice, dumb buffers (D54), and the screen: master, SETCRTC, page flips and restore (D55); the cursor is in the scanout (D58); adopting a descriptor somebody else opened is here too (D59) |
| `cf.backend.vt` | `wlr_backend_session` + the DRM half of `BACKEND_DRM` | 4 | the card a seat hands out: a `vt-output` that enables itself from the seat's callbacks, programs the screen on every enable and gives it back on every disable, plus the two frame hooks a compositor renders through (D59); one card drives every connector, each screen with its own buffers, flip and signal switch (D192) |
| `cf.backend.libinput` | `wlr_backend_libinput` | 4 | device enumeration and hotplug (udev), one flat event stream decoded into seat calls, pointer accumulation and clamping, key naming (D56) |
| `cf.backend.multi` | `wlr_backend_multi` | 4 | several backends in one session (DRM + nested for debugging) |
| `cf.backend.xcursor` | `wlr_util`'s xcursor reader | 2 | X cursor theme files read without a library: the little-endian container, premultiplied pixels, the picture nearest the size asked for, and the theme's directories (D197) |
| `cf.session` | `wlr_session` (libseat) | 4 | seat availability, device open and close, acknowledging a disable, switching VT (D56), and a hook *list* so more than one module can want the same enable (D59) |
| `cf.render` | `wlr_renderer` | 2, 5a | the renderer interface: renderer and target objects, the drawing generics, the shared transform geometry, and the regions every renderer clips with (D69) |
| `cf.render.pixman` | `wlr_renderer_pixman` | 2 | CPU reference renderer: pixman images over foreign memory, the definition of correct |
| `cf.render.gles2` | `wlr_renderer_gles2` | 5 | the GPU renderer: a surfaceless EGL context and dma-buf import (5a), FBO targets, shm textures, two shader programs, scissor clips — the same frame as pixman byte for byte (5b), and the scanout buffer as its target through a dma-buf import (5c, D69-D71) |
| `cf.render.damage` | `wlr_damage_ring` | 2 | damage regions, buffer age — landed inside `cf.scene` and `cf.backend.*` (D48, D50) rather than as a module of its own: a region wrapper in the renderer, the diff in the scene, the buffer ring in the backend |
| `cf.dmabuf` | `wlr_linux_dmabuf_v1` | 5d | the server half of `zwp_linux_dmabuf_v1` (D77, D134): the global advertised only when the renderer can import, the params state machine with the XML's eight error codes, the driver's format/modifier list -- as feedback objects at version 5 (table, device, tranches) and as the deprecated events at 3, where the session has no device to name -- and the `wl_buffer` resources whose pixels are imported once per renderer |
| `cf.render.allocator`, `cf.render.swapchain` | same names | 5 | GPU buffer lifecycle; `cf.render.dmabuf` is not a separate module because the import lives on the buffer and in the renderer (D72) |
| `cf.scene` | `wlr_scene` | 2, 5, 7 | retained node tree, output layers, hit testing, damage |
| `cf.font` | (none) | 3i | a 5x7 bitmap font and its rasteriser: wlroots draws no text, so every compositor brings its own (D51); the fallback font and the switcher's |
| `cf.text` | (none) | 6 | shaped single-line text behind a cached image: Pango lays out and shapes, PangoCairo rasterises, fontconfig/FreeType/HarfBuzz do the rest; an ellipsis at a maximum width, the 5x7 bitmap as the no-Pango fallback, and the scene composites the image (D164) |
| `cf.switcher` | (none) | 3i | the visible Alt+Tab overlay over the focus stack, a picture and a title per row (D51, D52) |
| `cf.output` | `wlr_output` | 2 | mode/scale/transform state, commit, frame scheduling |
| `cf.util.output-layout` | `wlr_output_layout` | 2 | arrangement in layout coordinates |
| `cf.types.compositor`, `.surface`, `.region` | `wlr_compositor`, `wlr_surface` | 2 | core protocol objects + surface state machine; advertised at version 4, so `damage_buffer` is converted at commit and a buffer a surface still shows outlives its resource (D178) |
| `cf.types.output` | `wlr_output` protocol side | 2 | `wl_output`, `zxdg_output_v1` |
| `cf.types.seat`, `.cursor` | `wlr_seat`, `wlr_cursor` | 3 | focus, capabilities, pointer/keyboard/touch, cursor |
| `cf.types.xdg-shell` | `wlr_xdg_shell` | 3 | policy over the v1 state machine in `cl-wayland-server`; popups and positioners in 3f (D44); the global is advertised at v2, whose only addition is the tiled state values xwayland-satellite requires (D262) |
| `cf.types.subcompositor` | `wlr_subcompositor` | 3 | the state machine and commit rule are `cl-wayland-server/src/subcompositor.lisp` (D177); the scene gathers a surface's sub-surfaces around its node every frame, so a window's place stays the compositor's |
| `cf.types.layer-shell` | `wlr_layer_shell_v1` | 6 | panels, notifications, exclusive zones; the state machine is `cl-wayland-server/src/layer-shell.lisp`, the placement policy `cf.backend.headless`'s `src/layer-shell.lisp`, with the two policy seams a compositor answers -- `effective-layer`, `effective-exclusive-zone` and `layer-surface-hidden-p` (D180, D189) |
| `cf.types.data-device` | `wlr_data_device_manager` | 6 | the v3 protocol (selection + DnD) lives in `cl-wayland-server/src/data-device.lisp` and is published by the compositor (D64); primary selection and data-control are beside it in `primary-selection.lisp` and `data-control.lisp` (D165), sharing one source interface; a drawn drag icon is still phase 6 |
| `cf.types.decoration` | `wlr_xdg_decoration` | 6 | server-side decoration negotiation |
| `cf.types.screencopy` | `wlr_screencopy` | 6 | capture, portals |
| `cf.types.session-lock` | `wlr_session_lock` | 6 | lock screens; the state machine is `cl-wayland-server/src/session-lock.lisp`, the policy `cf.backend.headless`'s `src/session-lock.lisp` (D173), and the flow -- idle clock, blank (and a VT screen's DPMS through the CRTC's ACTIVE property, D182/D185), lock request, child supervision, unlock restore -- is `src/idle.lisp` and rattoon's `src/lock.lisp` (D174); logind's sleep and session lock signals arrive through `src/dbus.lisp` and `src/logind.lisp` (D175) |
| `cf.dbus` | (none) | 6 | the D-Bus wire protocol, spoken rather than linked: authenticate, negotiate descriptor passing, call, and listen for logind's signals (D175, D176) |
| `cf.types.activation`, `.foreign-toplevel`, `.output-management`, `.idle-inhibit`, `.shortcuts-inhibit` | same | 6 | desktop integration |
| `cf.types.color` | `wlr_color_management` / output colour metadata | 7 | `wp_color_manager_v1` state machine in `cl-wayland-server/src/color-management.lisp`, the framework's output description and preference hooks in `src/color.lisp`, and the renderer's gamut/transfer tone mapping in `cf.render` (D259); the DRM connector's `HDR_OUTPUT_METADATA`/`Colorspace` programming is still open |
| `cf.types.tearing` | `wlr_tearing_control` / output VRR | 7 | `wp_tearing_control_manager_v1` state machine in `cl-wayland-server/src/tearing-control.lisp`, output `adaptive-sync-p` metadata and its backend hook in `src/tearing.lisp`, and asynchronous flips through `drm-scanout-present`'s `:async-p` (D260) |
| `cf.types.syncobj` | `wlr_linux_drm_syncobj_v1` | 7 | `wp_linux_drm_syncobj_manager_v1` state machine in `cl-wayland-server/src/sync-drm.lisp`, DRM timeline calls in `cf.backend.drm` and the backend/advertise gate in `src/syncobj.lisp` (D261) |
| `cf.types.pointer-constraints` | `wlr_pointer_constraints_v1` | 7 | `zwp_pointer_constraints_v1` state machine in `cl-wayland-server/src/pointer-constraints.lisp` (lock/confine activation over pointer focus, motion and commit); the framework's `src/headless.lisp` freezes the scene cursor under a lock and clamps it into a confine region (D266) |
| `cf.types.relative-pointer` | `wlr_relative_pointer_v1` | 7 | `zwp_relative_pointer_manager_v1` state machine in `cl-wayland-server/src/relative-pointer.lisp`, `send-relative-motion` as the backend seam, and libinput's unaccelerated deltas in `src/libinput.lisp` (D267) |
| `cf.types.gestures` | `wlr_pointer_gestures_v1` | 7 | `zwp_pointer_gestures_v1` state machine in `cl-wayland-server/src/pointer-gestures.lisp` (swipe, pinch and hold objects, focus cancellation, inert objects) with libinput's gesture decode and `cf:inject-pointer-gesture` in `src/libinput.lisp`/`src/headless.lisp` (D269) |
| `cf.types.ime` | `wlr_text_input_v3`, `wlr_input_method_v1` | 7 | `zwp_text_input_manager_v3` (version 2) and `zwp_input_method_v1` state machines in `cl-wayland-server/src/text-input.lisp` and `input-method.lisp` (text-input focus following the keyboard, double-buffered state, commit serial and staged cursor rectangle; input-method contexts, serials and panel roles), with the framework bridge in `src/input-method.lisp` activating/updating/deactivating contexts and translating preedit, commit and delete requests (D270) |
| `cf.types.tablet` | `wlr_tablet_v2` | 7 | `tablet-v2` state machines in `cl-wayland-server/src/tablet.lisp` (manager, per-seat tablet seat, tablet, tool, pad, group, ring, strip, dial), virtual injection and libinput translation in `src/tablet.lisp`, and tool/pad event decode in `src/libinput.lisp`; cursor shapes for tools are served by `src/cursor-shape.lisp` (D271) |
| `cf.util` | `wlr_util` | 2 | box, region, matrix, edges, time, log, xcursor |
| (none) | `wlr_xwayland` | 7 | deliberately absent as a framework module: `xwayland-satellite` needs only `xdg-shell` + `wp-viewporter` (D12), and rattoon supervises it on demand in `src/xwayland.lisp` (D262) |

## 2. Backends

```lisp
(defclass backend () ())

(defgeneric start (backend display)   "Attach to DISPLAY, create globals, begin emitting events.")
(defgeneric stop (backend))
(defgeneric fds (backend)             "Alist of (fd . kind) for the reactor to poll.")
(defgeneric outputs (backend))
(defgeneric name (backend))
```

Events are generic functions on the compositor object:

```lisp
(defgeneric on-new-output (compositor backend output))
(defgeneric on-output-removed (compositor backend output))
(defgeneric on-new-input (compositor backend device))
(defgeneric on-input-event (compositor backend device event))
(defgeneric on-session-switch (compositor backend active-p))
```

Phase 2a implements the headless case as one object rather than a backend/compositor pair:
`cf:make-headless-compositor` creates a display with `wl_compositor`, `wl_shm` and `wl_output`
globals, a pixman target, and a scene (§4). Phase 3e added the second backend, and the seam it
needed turned out to be two function slots rather than a class hierarchy — the compositor owns
everything except *where the frame goes* and *what presenting it means*:

```lisp
(setf (cf.backend.headless:compositor-frame-preparer c)
      (lambda (compositor) ...))   ; -> the target to draw into, and its minimum damage
                                   ;    (:full, a region, or NIL), or NIL to defer
(setf (cf.backend.headless:compositor-frame-presenter c)
      (lambda (compositor target damage) ...))  ; after the draw, before frame callbacks
```

The presenter is handed a target that already holds the frame it is presenting: fill (clipped to
the damage), prune, draw, present, then release the clients' buffers and fire their callbacks.
`damage` is `:full` or a region in device pixels — what the frame actually painted — and a
nested presenter turns exactly that into `wl_surface.damage`, so a nested frame costs its damage
rather than its size (D48, D50). Separately, `cf.backend.headless:compositor-frame-change` is the
frame's *change* — its difference from the frame before — computed before the backend's minimum
damage is merged in: `:full` or a region the compositor reuses. A backend whose buffers each need
their own history records the change, because a buffer that must repaint whole for its own reasons
(say, its first paint) has not thereby changed anything on the screen (D61). A nested target is the parent's `wl_shm` mapping and the parent
reads it when it likes, so presenting before the draw commits the background paint and nothing
else — a flickering, half-drawn window in the parent (D38). An empty frame is presented too, with
an empty region: the backend decides that there is nothing to send, and returns the buffer it was
holding.

`cf.backend.nested` is a `nested-backend` object that *owns* a headless compositor and sets
those two slots:

```lisp
(cf:start-nested :parent-path "/run/user/1000/wayland-0"   ; the parent's socket
                 :width 256 :height 256
                 :display-name "wayland-1")                 ; the nested socket
```

It connects to the parent as a client (`cl-wayland-client`), maps an `xdg_toplevel` (or a
roleless surface when the parent has no xdg-shell), allocates two `wl_shm` buffers, and makes
each buffer's mapping a pixman target — so the nested compositor draws **straight into the
parent's buffer** and presenting is attach + damage + commit. The parent's frame callback is
the frame clock: at most one frame is in flight, and a frame that finds both buffers owned by
the parent is deferred until a `wl_buffer.release` arrives. Input goes the other way: the
parent's pointer and keyboard events become the same `cf:inject-pointer-motion`,
`cf:inject-pointer-button` and `cf:inject-key` calls a test makes, with evdev key codes
translated through our key table and modifier state recomputed from our keymap.

Standalone, `cf:run-nested` polls the parent connection and the nested compositor's reactor;
in one image (the gate, a test), `cf:nested-dispatch` advances both once. The two reactors are
not merged into a single epoll wait in v0 — that is phase-4 work, when a third backend makes it
worth doing. The nested output's size follows the parent's `xdg_toplevel.configure`: the output,
its scene and its shm buffers become the size the parent offers, and a configure of 0x0 (or none
at all) leaves the size we chose (D37). Inner clients are not resized -- a client's size is its
own statement -- so a window can be larger than the output, exactly as on a small screen.

The pointer's *image* is the parent's: it already draws its cursor over our surface, so the
nested session sets `compositor-cursor-visible-p` to NIL rather than drawing a second arrow in
the same place (D39). `render-frame` projects that flag onto the scene immediately before
drawing, so a compositor states the fact once and the renderer obeys it. A client's own cursor
surface (`wl_pointer.set_cursor`) is recorded by the seat and still not drawn — phase 5.

`cf.backend.drm` is the third backend, and it comes in the two halves the kernel itself splits.
The first describes the card and changes nothing on it, so it runs while another session owns the
screen (D54). The second owns the screen -- master, `SETCRTC`, page flips, the events they retire
with, and the state needed to give it back (D55) -- and it is still not a `backend` object: it has
a scanout, not an output, and it does not know about seats, VTs or clients. That is 4c and 4d.

```lisp
(let ((device (cf.backend.drm:open-drm-device "/dev/dri/card1")))
  (unwind-protect
       (let* ((inventory (cf.backend.drm:drm-inventory device))
              (connector (cf.backend.drm:drm-inventory-connector inventory "HDMI-A-1"))
              (mode (cf.backend.drm:drm-pick-mode connector))
              (buffer (cf.backend.drm:drm-create-dumb
                       device
                       (cf.backend.drm:drm-mode-hdisplay mode)
                       (cf.backend.drm:drm-mode-vdisplay mode))))
         (cf.backend.drm:drm-map-dumb device buffer)
         ;; a pixman target over the mapping, at the driver's pitch, is a frame
         (let ((target (cf:make-target-over-pointer
                        (cf.backend.drm:dumb-buffer-mapping buffer)
                        (cf.backend.drm:dumb-buffer-width buffer)
                        (cf.backend.drm:dumb-buffer-height buffer)
                        :stride (cf.backend.drm:dumb-buffer-pitch buffer))))
           (cf:fill-target target #xFF101820)
           (cf:destroy-target target))
         (cf.backend.drm:drm-add-framebuffer device buffer)
         (cf.backend.drm:drm-destroy-dumb device buffer))
    (cf.backend.drm:close-drm-device device)))
```

What it provides: a device with its driver name, version, whether it is master and its
capabilities; an inventory of CRTCs, connectors, encoders and framebuffers as Lisp structs with
no C memory behind them; `drm-pick-mode` (exact size, then the monitor's preferred mode, then the
largest, then the fastest) and integer millihertz refresh rates; dumb buffers with the driver's
own pitch and size, mapped read-write, given a framebuffer id, and released in the order KMS
requires. Every release is one call, `drm-destroy-dumb`, because the order is the contract
(framebuffer, mapping, memory).

Two things the module does on purpose. The kernel's twelve calls are generic functions
(`drm-claim-dumb`, `drm-map-dumb-memory`, `drm-unmap-dumb-memory`, `drm-allocate-framebuffer`,
`drm-release-framebuffer`, `drm-release-dumb`, `drm-query-master`, `drm-request-master`,
`drm-release-master`, `drm-program-crtc`, `drm-queue-page-flip`, `drm-read-events`) and everything
above them is plain functions over those, so a test can hand in a recording device and check the
arguments and the order with no card. And the structs are transcribed from the headers with their
sizes asserted at load time, so a build needs libdrm's library and not its headers or a C compiler.

The screen half in three calls:

```lisp
(let* ((device (cf.backend.drm:open-drm-device "/dev/dri/card0"))
       (inventory (cf.backend.drm:drm-inventory device))
       (connector (first (cf.backend.drm:drm-inventory-connected-connectors inventory)))
       ;; master, saved CRTC state, saved connectors, two buffers, SETCRTC
       (scanout (cf.backend.drm:drm-open-scanout device :connector connector)))
  (unwind-protect
       (dotimes (frame 300)
         (let ((buffer (cf.backend.drm:drm-scanout-next-buffer scanout)))
           ;; ... draw into the buffer's mapping through a pixman target ...
           ;; flips and waits for the kernel's completion before returning
           (cf.backend.drm:drm-scanout-present scanout buffer)))
    ;; restore the CRTC, destroy the buffers, drop master
    (cf.backend.drm:drm-close-scanout scanout)))
```

The frame the CRTC scans out is the scene, drawn by `drm-scanout-render` into the buffer's
mapping at the driver's pitch (D58).  Since D83 there are two ways a session is programmed: an
atomic commit of named properties with the primary plane, or the legacy `SETCRTC`/`PAGE_FLIP`
path with the reason for the fallback kept on the scanout.  On the atomic path the pointer is
usually *not* in that frame at all -- a cursor plane draws it, the compositor asks the backend
for its fate (`compositor-cursor-mover`) and a motion costs a plane commit rather than a frame;
where there is no cursor plane, or the image is one the plane cannot take, the scene draws the
pointer last, as before.

What gives it its manners: `EBUSY` from `SET MASTER` means another client owns the card and is
where the story ends, not a problem to work around; `DRM-CLOSE-SCANOUT` attempts every step even
if an earlier one failed; presenting always waits; and restoring names the connectors again,
because `SETCRTC` with a mode and no connectors is `EINVAL`. Which cards a *program* is willing to
take is that program's policy: the gate and the demo take a virtual one (`vkms`) unless a person
names a card and sets `CL_DRM_MODESET_ALLOW=1`.

### The VT: a card a seat hands out

On a VT the compositor never opens `/dev/dri/cardN`. `libseat` opens it, hands over a
descriptor, and revokes it when the VT goes away, so the descriptor is the only handle that
outlives a switch -- and the seat is the only thing entitled to close it. `cf.backend.vt` is
that join, and the whole of a compositor's VT story is holding one object.

```lisp
(let* ((session (cf.session:open-session :name "seat0"))
       (output (cf.backend.vt:open-vt-output session :path "/dev/dri/card0")))
  ;; the seat was already enabled, so the output is lit: this is where a compositor
  ;; learns its size, from the mode the card was programmed with
  (let* ((width (cf.backend.vt:vt-output-width output))
         (height (cf.backend.vt:vt-output-height output))
         (compositor (make-my-compositor :width width :height height)))
    (multiple-value-bind (preparer presenter) (cf.backend.vt:make-vt-frame-hooks output)
      (setf (cf.backend.headless:compositor-frame-preparer compositor) preparer
            (cf.backend.headless:compositor-frame-presenter compositor) presenter))
    (unwind-protect
         (loop (cf.session:dispatch-session session :timeout 0)
               (run-once (cf:compositor-display compositor)))
      ;; the screen back, then the seat: restoring needs the descriptor
      (cf.backend.vt:close-vt-output output)
      (cf.session:close-session session))))
```

Four things are worth knowing about it.

* **Enable and disable are callbacks, and the output registers itself.** `open-vt-output` adds
  an enable hook and a disable hook to the session, enables straight away when the seat is
  already enabled, and from then on survives every switch without the compositor touching it: a
  disable restores the CRTC, destroys the buffers, drops master and gives the descriptor back; an
  enable opens a descriptor, adopts it with `open-drm-device-from-fd` (no path is opened), and
  programs the *same* connector, CRTC and mode it programmed last time.
* **The cable is asked about, not announced.** Nothing about a cable reaches a Lisp process
  without udev, which this project does not link (D4, D62), so `pump-vt-hotplug` asks: an
  enumeration -- `GETRESOURCES` and one `GETCONNECTOR` per connector, allowed without master -- is
  reduced to a key per connector and compared with what the card said when the screen was last
  programmed. A cable that goes gives the screen back and *keeps the descriptor*, because that
  descriptor is the only way to ask whether it came back; `render-frame` already answers NIL with
  no target, so the desktop keeps running and draws nothing. The cable returning programs the
  connector again -- with the new monitor's own mode, if it is a different one -- and the
  compositor is resized to it in *layout* coordinates: the mode is device pixels, so the
  compositor divides by the output's scale (`LAYOUT-SIZE-FOR-MODE`), which is the
  arithmetic a session's first screen and a scale being set already use (D235). A connector
  named on the command line is waited for; one the card
  chose follows whatever is connected now. `cl-tinywl --drm` pumps this once a second from its own
  loop, because the compositor owns the clock (D59).
* **The seat closes what the seat opened.** Giving a descriptor back is
  `close-session-device`, and the DRM device is told its number is gone rather than closing it a
  second time: after a disable the provider already closed it, and a second `close(2)` on a
  reused number would close somebody else's file.
* **A re-probe is not a cable change.** The kernel re-probes a connector on the way back from
  every VT switch, and a probe lies three ways: it answers `:unknown` while it runs, it answers
  `disconnected` when its first EDID read fails and `connected` on the retry, and it rewrites
  the mode list it reports -- which changes the hotplug key. Acting on any of those tears a
  working screen down, so `pump-vt-hotplug` is patient (D239): `:unknown` is not news at all,
  the screen is given back only on the second consecutive poll that says the connector is gone,
  and a changed key programs the CRTC again only when the mode the screen is showing is no
  longer on offer (or the card moved an automatic screen to another socket). A cable pulled on
  purpose is still noticed within two seconds.
* **A screen programmed again holds black.** A re-program is the one time the CRTC holds
  nothing but the black its mode was set with, so the compositor requests the frame rather than
  waiting for a layout to move; a card that refuses the re-program is remembered on the output
  and logged once per reason (`vt-note-reprogram-failure`), because the poll retries every
  second and a dark screen with a silent log is not a report. A hook on the seat's availability
  that fails is logged too -- that is the same moment failing one layer up (D238).
* **One card, several connectors.** A seat grants DRM master to one descriptor per activation,
  so a session that drives more than one connector opens the card once and every further screen
  borrows that descriptor (`open-vt-output :share`): a sharing screen never opens or closes the
  card, and on a switch back it enables the screen it borrows from first. Each screen has its
  own frame seam -- the hooks belong to the framework output (`install-vt-frame-hooks ... :state`),
  not to the compositor -- so each connector has its own scanout buffers, its own debt, its own
  flip and its own signal switch: a blank switches every connector off, not the first one. The
  compositor's own slots stay the primary screen's seam, which is what a one-screen backend
  installs. The pointer is an honest exception: the cursor plane hook is the compositor's, so a
  second screen draws the pointer into its frames instead of moving a plane (D192).
* **The frame hooks are the compositor seam, and each scanout buffer keeps its own damage.** The
  preparer answers a target over the buffer the next flip will show, at the driver's pitch (D58),
  and the least that buffer may still be trusted to keep: a buffer the card has never been given
  is whole, and so is one whose pixels are unknown because a wholesale change happened while it
  was not being drawn; otherwise it owes the union of the changes of every frame since its
  pixels were last brought up to date, accumulated frame by frame, so an empty frame adds
  nothing and no debt goes stale for being old (D61, D133). The presenter flips and waits for
  the kernel's completion, records the *compositor's* change for the other buffers (never the
  merged region -- that would record a buffer's first paint as a screen-wide change and make
  every following frame full, D61), and does not flip at all when nothing changed. Drawing and presenting stay separate, and
  one frame is one vblank.
* **A resume is a gap between two clocks.** Nothing here is told that the machine slept:
  `PrepareForSleep` is D-Bus and there is no D-Bus client (as there is no udev, D62), and
  libseat's listener carries enable and disable only. `CLOCK_BOOTTIME` counts through a suspend
  and `CLOCK_MONOTONIC` does not, so `pump-vt-resume` -- two `clock_gettime` calls per loop
  iteration -- calls a jump between them a resume (D63). The pixels are then the thing that is
  wrong, not the state: the frame history is forgotten and the next frame is full, and if
  `GETCRTC` says the CRTC is no longer scanning out this output's front buffer, the remembered
  connector and mode are programmed again first. `cl-tinywl --drm` reopens input through the
  seat on the same signal, and logs one line per resume with the gap in seconds.
* **Master is best effort, and the CRTC is the judge.** A descriptor from logind does not
  arrive with the right to be master: on this machine `SET MASTER` answers `EACCES` while
  `SETCRTC`, `PAGE_FLIP` and a restore all succeed, so a refusal is recorded and the
  modeset decides (D60). Nothing asks the card whether it is master -- libdrm's
  `drmIsMaster` is a `SET MASTER` in disguise, so a "probe" takes what it measures.
* **The VT keys belong to the compositor, so the release cannot.** libinput grabs the
  keyboard, so the kernel never sees `Ctrl+Alt+F1` -- nor `Ctrl+Alt+Del`, nor Magic SysRq,
  which the grab takes with it at the input core (`evdev_grab` calls `input_grab_device`,
  and from then on only the grabbing handle is delivered). `cl-tinywl --drm` binds
  `Ctrl+Alt+F1..F12` to `switch-session-to`, and a session's socket is `tinywl-1` rather
  than the `wayland-0` the session's own compositor holds. That binding runs in the
  single reactor thread, so a cycle that wedges takes the way out with it and leaves a
  keyboard grabbed by a process that has stopped listening: `rattoon` answers that with a
  thread outside the loop (`RATTOON:START-STALL-GUARD`), which ends the process when no
  cycle has finished for `RATTOON:*STALL-SECONDS*` -- the death is what closes the grabbed
  descriptors and hands the console back to the kernel (D240).
* **The screen goes back on the way out.** `Alt+Esc` stops the reactor; `SIGINT`, `SIGTERM` and
  `SIGHUP` are posted into a reactor cycle and do the same. A `SIGKILL` cannot restore anything.

The gate's clause 25 asserts exactly this on a card it is allowed to take, and skips with a
sentence when the seat is somebody else's -- which, on a machine with a compositor running, it
always is.

### The seat and the devices

Phase 4's third slice is the other end of phase 3's input: what a device reports, and who is
allowed to open it. Two modules, because they fail for different reasons.

`cf.session` is libseat and very little else, and what it wraps is an *availability
subscription*, not a file: the provider calls `enable_seat` and `disable_seat`, every device
fd it handed out may be revoked when the VT goes away, and a disable has to be acknowledged
after the devices are closed or the provider closes them itself. The module is therefore a
state machine (`:opening`, `:enabled`, `:disabled`, `:closed`) over eight generics
(`%open-seat`, `%close-seat`, `%acknowledge-disable`, `%open-device`, `%close-device`,
`%dispatch`, `%switch-session`, `%seat-fd`), so the machine has tests and the library has a
seam.

```lisp
(let ((session (cf.session:open-session
                :on-enabled (lambda (s) (declare (ignore s)) (reopen-my-devices))
                :on-disabled (lambda (s) (declare (ignore s)) (suspend-my-devices)))))
  (unwind-protect
       (progn
         ;; the seat connection is a reactor source like any other
         (cf.session:dispatch-session session :timeout 0)
         (multiple-value-bind (fd id) (cf.session:open-session-device session "/dev/input/event3")
           (declare (ignore id))
           ;; ... use fd ...
           ))
    (cf.session:close-session session)))
```

`cf.backend.libinput` is the decode path. libinput does the hard part -- acceleration, taps,
disable-while-typing -- and hands back one flat stream: a key with an evdev code, a motion
*delta*, a button, a scroll value. Above it everything is output coordinates, keysym names and
Wayland serials, so this module owns exactly the translation plus the two pieces of state it
needs: where the pointer is, and which devices are open. Its interface struct is how it opens
devices, so it asks the seat when there is one and `open(2)` when there is not -- which is why
the same code runs under logind and under a plain `input`-group login.

```lisp
(let ((driver (cf:start-input compositor)))       ; a reactor source over libinput's fd
  (unwind-protect
       (loop (cf:compositor-run-once compositor))
    (cf:stop-input driver)))
```

Three rules it keeps. A `libinput_get_event` event is always destroyed, in an
`unwind-protect`. A pointer delta is *clamped when accumulated*, not when reported, or a mouse
pushed past the right edge and brought back jumps from 5000 pixels out. And a key the phase-3
table does not name is reported (`:unknown-key` with its code), never dropped: "nothing
happened" and "no such key" are different reports.

`LIBINPUT_EVENT_POINTER_AXIS` (403) is deliberately not decoded: since libinput 1.19 every
scroll is also delivered as `SCROLL_WHEEL`/`SCROLL_FINGER`/`SCROLL_CONTINUOUS`, and the legacy
event is documented as sent *in addition* -- decoding both scrolls twice.

Tablet tool events 600-603 and tablet pad events 700-704 are decoded into raw events: the
tool's static description (type, serial, Wacom tool id, capability flags), only the axes
the event says changed, proximity/tip/button state, and the pad's button, ring, strip, key
and dial values plus its mode group. Device info also carries the bus type and, for a pad,
the button/ring/strip/dial counts and mode-group partition libinput reports. The driver's
capability constants follow libinput's enum (`TABLET_TOOL` 3, `TABLET_PAD` 4, `GESTURE` 5),
and `compositor-sink` routes the four tablet sink kinds to `cf:handle-tablet-input`
(D271).

Per-device settings are the compositor's, not the module's: `cf:set-pointer-settings` keeps
them on the compositor and writes them to every device open now and to every device that
arrives later. A device pointer from a `DEVICE_ADDED` event belongs to that event, so the
driver keeps a reference of its own per sysname and gives it back when the device is removed
or the context closes; without the reference a reload could only configure the next mouse
plugged in. A setting a device cannot take -- acceleration on a keyboard, a profile it does
not list -- is skipped rather than reported.

Access is the decision the plan said not to assume. `/dev/input/event*` is `root:input 0660`
with no ACL here, so this project's answer (D56) is the `input` group, which is a permission
on the device nodes and not on the session: nothing enters the seat protocol, nothing is
grabbed, and the compositor that already reads those nodes keeps its keys. The gate says which
of the two worlds it is in, and skips the device part with that sentence when the group is not
in the process's effective set.

A driver created with `:session` is parked across the seat's disables and resumed after its
enables by `start-input` itself (D238). That wiring cannot be the compositor's: a VT switch
closes every descriptor the seat handed out *before* any hook runs, so a driver that is not
suspended across the moment holds descriptors the kernel has already closed -- libinput keeps
them in its event loop, nothing reopens them, and the pointer and the keyboard are dead for
the rest of the session. With the pair wired, a switch back is one disable and one enable, and
the devices libinput loses through `close_restricted` come back through `open_restricted`.

Contracts:

- A backend only ever *reports*; it never calls into the scene, seat or shell. A compositor
  that ignores an event must still behave sanely. (The nested backend reports by calling the
  compositor's own public reporting functions — `inject-*`, `request-frame` — which is the
  same path a test and a future libinput backend take.)
- `outputs` is stable within a call; outputs are destroyed only after
  `on-output-removed` returns.
- Nested and headless backends must be usable with no privileges and no hardware, because
  they are the entire test strategy.
- The DRM backend must survive: no connected outputs, a connector with no modes, a CRTC
  already in use, a page-flip `EINVAL`, and a VT switch at any point.

Autocreation for `cl-tinywl`/`rattoon` follows wlroots' spirit: `WAYLAND_DISPLAY` set and
`--nested` requested → nested; a DRM device openable → DRM; otherwise headless. Explicit is
better than magic, so the default is a flag, and autocreate is a convenience wrapper.

## 3. Outputs and frame pacing

```lisp
(defclass output ()
  ((backend :reader backend)
   (width 0 :accessor width) (height 0 :accessor height)
   (physical-width-mm …) (physical-height-mm …)
   (mode …) (scale 1 :accessor scale)   ; device px per layout px, any positive ratio
   (transform :normal :accessor transform)
   (enabled-p t) (adaptive-sync-p nil)
   (damage :initform (make-region) :reader damage)
   (frame-clock …)                 ; vblank or timer driven
   (pending-state …) (current-state …)))   ; phase 5: atomic commit
```

- **Commit is all-or-nothing.** `(commit-output output &key mode scale transform enable)`
  validates, applies, and on failure leaves the previous configuration intact. Clients see
  one `wl_output` update sequence, never a half-applied state.
- **`on-frame` is driven by the display.** DRM: page-flip completion (`read()` on the DRM
  fd). Headless: timer, or — phase 2a — an idle that runs once per reactor cycle when a
  surface committed, which is the zero-latency degenerate case of the same rule. A compositor must not
  render "as fast as possible": the output's clock is the only producer of frames.
- **Frame callbacks** for a surface are sent after the frame containing it is presented, with
  the presentation timestamp. Never at commit time, never for surfaces that were not
  rendered.
- **Damage** is accumulated per output, scanned out once, then cleared. Buffer age is tracked
  per swapchain slot.
- **Scheduling policy** in the framework: if nothing is damaged and no client requested a
  frame callback, skip the frame entirely (and do not spin). This one rule is worth a lot of
  battery.
- **Colour output metadata** (D259). An output carries a `color-description`: its expected
  colour encoding, advertised through `wp_color_management_output_v1`. The framework default
  is BT.709 primaries with the sRGB `compound_power_2_4` curve and the protocol's 0.2/80/80
  cd/m2 luminances; `make-headless-output` and `add-output-global` accept
  `:color-description`, and `set-output-color-description` changes a live output. A change
  tells every colour-output object and surface feedback on that output and invalidates the
  frame so the renderer recomputes its tone mapping.
- **VRR and tearing** (D260). An output carries `adaptive-sync-p` (default NIL), set by
  `cf:set-output-adaptive-sync` or `(configure-output ... :adaptive-sync t)`. The framework
  calls the output's backend hook, which on a VT screen programs the connector's
  `VRR_ENABLED` property and remembers the request across a VT switch. A surface's
  tearing-control hint is double-buffered by `wp_tearing_control_v1`; `render-output-frame`
  records `output-frame-tearing-p` when the frame is not blank and every surface it drew
  asked for `:async`. A VT presenter reads that flag and passes `:async-p` to the DRM flip,
  which adds the driver's asynchronous-flip flag on both the atomic and legacy paths. The
  presentation feedback's `vsync` flag follows the same answer on a real retrace.
- **Explicit sync** (D261). `wp_linux_drm_syncobj_manager_v1` is offered only when the
  session has both a `zwp_linux_dmabuf_v1` path and a card whose driver advertises
  `DRM_CAP_SYNCOBJ_TIMELINE`. Each surface may have one `wp_linux_drm_syncobj_surface_v1`;
  its acquire and release points are double-buffered, validated at `wl_surface.commit`
  with the XML's `unsupported_buffer`, `no_buffer`, `no_acquire_point`,
  `no_release_point` and `conflicting_points` errors, and attached to the current
  commit. `render-output-frame` waits on a committed acquire point once before the
  renderer samples the buffer; `render-frame` finishes the target when a drawn surface
  has a release point pending and `release-surface-buffer` signals the release point
  once, so the client hears it only after the compositor is done with that commit.

## 4. Scene graph

*Phase 3c implemented v0, in `cl-compositor-framework/src/scene.lisp` (D31): nodes, positions,
stacking, hit testing and the cursor. Phase 2b added damage, clipping, opaque culling and the
scale between layout coordinates and device pixels (D48, D49). The Alt+Tab switcher added the
overlay root and a text node (`cf.font`, D51), and the picture in each of its rows (a
`snapshot-node`, D52); layers landed in D166 and several outputs in D181, below.*

*One frame is one list.* `scene-draw-list` turns the tree into draw items in device pixels, back
to front, with the cursor last; `scene-render-items` draws them, each through a clip that is its
rectangle minus everything opaque above it and minus everything undamaged; and the compositor
diffs this frame's list against the last one to get the damage, so a moved node, a moved popup
and a moved pointer need no bookkeeping of their own. A surface's damage from its commits is the
*content* half of the damage, carried on its item.

```
scene
├── root (tree-node)
│   ├── buffer-node   ← a mapped toplevel, placed by the compositor
│   └── rect-node     ← background, border, letterboxing
├── overlay (tree-node)        ← the switcher: above every window, never hit-tested
│   ├── rect-node              ← the panel, the outline, the selection bar
│   ├── snapshot-node          ← one picture per row: the window, taken once (D52)
│   └── text-node              ← one row per window, in the built-in font
└── cursor (image-node)   ← drawn after the root, never hit-tested
```

A buffer item carries the `color-transform` from its surface's current image description
to the output's, computed when the draw list is built and part of the item's signature so a
description change damages the item (D259).  Items for ordinary sRGB surfaces carry NIL.
Node types: `tree` (a group; the root and the overlay are two), `buffer` (a mapped surface, sized
by its buffer), `rect` (solid premultiplied colour, with a corner radius, an optional stroked
outline and an optional backdrop blur so a background is a rounded shape and a border is that
shape's band), `shadow` (a soft shadow around a rounded shape, D251), `bitmap`
(pixels we own: `image`, today the
cursor, and `snapshot`, a window's picture taken once, D52), and `text` (a string drawn by
`cf.text` or the 5x7 font, D51). Every node has a position in its parent's space, a
visibility flag, an opacity from 0 to 1 inherited by its subtree, a per-axis scale
(about its own top-left, inherited by its subtree, D252), an output-local clip rectangle
(or NIL, D253), an optional named effect and its 0..1 progress (inherited by picture
leaves in its subtree, D258), and a parent.  A bitmap or shadow node may also carry a mesh
grid, which draws its picture or shadow through a deformed quad mesh instead of a bounding
rectangle.

- **Several outputs, one tree** (D181).  A node's position is in its parent's space and a root
  child's is in the compositor's *layout space* -- the union of the outputs' rectangles, which
  is the space xdg-output already declares.  Each output keeps its own target, damage history,
  usable area, cascade and scale, and draws the part of the tree inside its own rectangle:
  `scene-draw-list` takes `:origin-x`/`:origin-y` (subtract the output's position before the
  item is built) and `:clip` (a device rectangle outside which nothing is returned), and
  translating an item moves every rectangle it carries -- its own, its surface origin, its
  opaque regions, its content damage and a viewport's destination.  A window on the second
  output is therefore a window at its global coordinates that only the second output's list
  contains; the frame's damage is diffed against the list *that output* drew last.  The
  alternative -- a scene per output -- would put an output parameter on every position, policy
  and hit test, so it was not taken.
- **The scale may be fractional** (D235).  It is a positive ratio, not an integer:
  3/2 on a 3840x2160 panel is a 2560x1440 layout.  `scene-draw-list` multiplies each
  coordinate by it and rounds, which is the rule wlroots' scene uses, so adjacent rectangles
  share an edge; a device size that the ratio does not make whole (`round` of the layout
  size times the scale) is rounded once, in `output-device-width`.  Clients hear two answers
  from the same number: `wl_output.scale` is its ceiling -- 2 for 3/2 -- so a client that
  cannot draw fractionally renders at 2x and is sampled down, and `surface-preferred-scale`
  is `round(120 * scale)` = 180.  An item whose draw ratio is not whole is composited
  bilinearly (`scale-filter`), because nearest-neighbour at a fractional ratio drops rows;
  a whole ratio stays a pixel copy.  A nested session is the exception: its parent's
  `wl_surface` carries an integer buffer scale, so `START` rounds the requested `--scale`
  and says so in the log.
- **Coordinates**: a node's position is in its parent's space, which is layout space: the
  target's pixels are layout times the output's scale, and the conversion happens once per
  frame in `scene-draw-list`. A node's width is the *layout* size of its
  surface — its buffer divided by the client's buffer scale, axes swapped for a quarter turn —
  so hit testing, configure sizes and grabs are all in the same units the client was told about
  (D49). A node's own position
  and its surface's `attach` offset are *different* things and are added at draw time: the
  compositor says where the window is, the client says where its content sits inside it. A
  surface with no shell role keeps the origin of the scene and is drawn at its attach offset —
  the phase-2a behaviour, unchanged — **except** a surface a client has named as the pointer's
  image (`wl_pointer.set_cursor`), which is never drawn: it is a cursor picture, not a window,
  and a roleless surface given a node puts it at the output's origin for good (D40).
- **Stacking** is the order nodes were placed in, not the order they committed in: committing
  is not raising (D31.3). `scene:node-raised` is the call a click-to-raise policy makes, and
  `scene:scene-place-node-below` and `scene:scene-place-node-above` put a node directly beneath
  or above a sibling. Rattoon draws a frame's background and bar beneath the client they belong
  to and its border above it, so the border's rounded corners are not covered by the client's
  square ones (D224). A node whose `node-hit-test-p` is NIL is drawn but passed through by the
  hit test, which is what keeps a border drawn above its client from swallowing the press meant
  for the window.
- **A buffer node can be clipped to part of its buffer**: `buffer-node-clip` is a rectangle in
  surface-local coordinates, or NIL for the whole buffer.  A compositor that draws its own
  chrome sets it to the client's window geometry (`xdg_surface.set_window_geometry`), so the
  shadow around a client-side decoration is not drawn over the frame's border or the window
  beside it.  The clip is intersected with a viewport's destination, and the node's opaque
  rectangles are clipped with it, so pixels that are not drawn cannot hide anything above them.
  `buffer-node-clip-radii` adds four corner radii, in `(top-left top-right bottom-right
  bottom-left)` layout pixels, for a rounded clip of the clip rectangle (or the whole layout
  rectangle when `buffer-node-clip` is NIL); `collect-draw-items` turns the clip into a
  device rounded shape and both renderers mask the buffer's corners, with opaque rectangles
  trimmed by the corner squares so opaque culling never claims a hidden pixel (D257).
  The declaration is therefore also the size that is drawn, so a client that has not taken the
  size it was configured for is drawn smaller than its slot -- a configure is a request, and a
  compositor asks again on the commit that disagrees instead of trusting it to have been
  honoured (`rattoon`'s `retry-toplevel-size`, D241).
- **A sub-surface is a sibling root node, gathered around its parent's**: a
  `wl_subsurface` gives a second surface a place relative to its parent, and the framework
  keeps the two as separate root nodes because `surface-scene-node` is a buffer node
  everywhere else (grabs, hit testing, lock and layer policy).  `sync-subsurface-nodes`
  runs once per frame, places each child at its parent's position plus its committed
  offset, sets its visibility from the parent's and the protocol's mapping rule, and
  reorders the run -- children below, the parent, children above -- with
  `scene-order-nodes`, which moves the children and leaves the parent's node where the
  compositor put it.  The protocol's commit rule is the server's: a synchronized
  sub-surface's own commit only caches state, and the parent's commit is what reaches
  `cf:on-surface-commit`, so damage and frame callbacks stay honest (D177).
- **Layers and the usable area**: a layer surface's exclusive zone reserves an edge -- the
  zone and whether the surface is drawn at all are policy seams
  (`effective-exclusive-zone`, `layer-surface-hidden-p`), so a compositor can ignore a
  zone or hide a bar for a fullscreen window (D189) -- and
  `layer-usable-area` is what the rest of the policy reads -- the cascade starts inside it
  and a fullscreen window fills it (D180).  `effective-layer` lets a compositor override the
  layer a surface asked for (a rule by namespace), and stacking, the usable area and keyboard
  interactivity all read the answer; `usable-area-changed` is announced when an arrangement
  finds the area different, which is rattoon's cue to rebuild its region tree.
- **Placement** is a policy hook, not a framework rule:
  `(defmethod cf:on-new-toplevel ((c my-compositor) surface) ...)`. The default is a cascade
  at 32-pixel steps from the origin, which is enough to make two windows two windows.
  It runs at the commit that asks for the window's size -- before the client has a buffer and
  before the surface is mapped -- and `cf:initial-window-size` is the hook that answers with
  the size the window is about to be given, which is what the initial configure carries
  (D246). A compositor with no opinion answers NIL and the client chooses, as before; a
  window that has been placed and has not drawn is not a window that has gone, so a compositor
  that prunes has to say so (`cf:surface-ever-mapped-p` is the fact that separates them).
- **A commit is a policy hook too**: `(defmethod cf:on-surface-commit ((c my-compositor)
  surface) ...)` runs after a mapped surface's damage is recorded. It is how drawn chrome
  learns that a window's title or application id changed, which is a commit with no pixels
  of its own to show for it.
- **The cursor is drawn last** — literally last in the draw list, after every window, because a
  pointer drawn under a window is a pointer nobody can see (a bug this slice had, and the scene
  gate's cursor check found it). At output scale 2 it is drawn 32x32 device pixels rather than
  resampled from a 16x16 theme image; a themed, per-size cursor is phase 5.
- **Hit testing**: `(cf.scene:scene-hit-test scene x y)` walks front to back and returns
  `(values node local-x local-y)`; a `buffer-node` is hit only where it is mapped, inside its
  buffer, and inside its committed **input region** (an empty region makes it click-through),
  and a node whose `node-hit-test-p` is NIL is passed through to what it covers.
  `cf:surface-under-cursor` is the framework's `desktop_view_at`: it turns the node into a
  surface. A popup is hit-testable like any other node, and its node is placed from its
  *parent's* node plus the configure the protocol layer computed (`sync-popup-node`), asked for
  every frame because the parent can move (D44); it is not a window (`window-node-p` demands
  the toplevel role), and a raise takes a window's popups with it.
- **The cursor is drawn last, and it is whoever's picture it is**: the client's cursor image
  (`wl_pointer.set_cursor`) at pointer minus hotspot when the client has installed one, otherwise
  the session's own arrow. A client's image is never a scene node (D40) but is drawn from the
  recording the seat keeps, and a nested session owns the picture inside its own window: it blanks
  its parent and draws the client's image, or its own arrow when there is none (D41).
- **A named shape's picture is the session's** (`cursor-shape-image-for`): `cursor-shape-v1`
  names a shape, and a compositor that draws a themed or larger pointer answers from its own
  art; the default is the framework's 16-pixel table, so a session with no cursor settings
  draws exactly what it always drew (D197).
- **The compositor's own image can be replaced, and can outrank a client's** (D159).
  `scene:set-scene-cursor-image` swaps the pixels of the scene's cursor node and sets the image's
  own hotspot, which is what a compositor does when it draws a resize arrow chosen from what is
  under the pointer; `scene-cursor-override-p` says the compositor's picture is the one to draw
  even when the client installed one, which is what a gesture that belongs to the compositor
  asks for. The VT cursor plane reads the same three facts, so a plane and the frame paint the
  same pointer.
- **A motion without a grab is a policy hook**: `(defmethod cf:on-pointer-motion ((c my-compositor))
  ...)`, the motion counterpart of `on-pointer-button`, called before the seat learns who is under
  the pointer. A grab owns its own motions, so a drag keeps saying what it is doing.
- **A scroll is a policy hook too**: `(defmethod cf:on-pointer-axis ((c my-compositor) axis value))`
  is asked before the focused client hears the event, with `:vertical` or `:horizontal` and the
  amount (positive down or right, as `wl_pointer` means the sign). A true answer consumes it, and
  `cf:inject-pointer-axis` answers true for a scroll the compositor took; the default answer is
  NIL, so the client scrolls its content. The policy is a method rather than a table because what
  a scroll *means* is the compositor's: rattoon reads it as one of the binding names `ScrollUp`,
  `ScrollDown`, `ScrollLeft` and `ScrollRight` in the same table the keys use, so a scroll binding
  is checked and reloaded like any other.
- **A resize moves the edge it grabbed, and the dragged edge leads**: `cf.grab` records the edge
  opposite the dragged one and puts the node back so that edge stays still. The placement happens
  twice, on purpose: on every motion at *the size the drag asked for* (`place-anchored`), so the
  edge under the hand is under the hand now rather than one configure round trip later (D53), and
  when the client's answer arrives at *the size the client chose* (`grab-anchored`), which keeps the
  anchored edge exact however a client answers (D42). What is inside the window is the client's, so
  during that round trip the content is either short of the far edge or overlapping it — the hand
  leads and the pixels follow. An edge is where the pointer can reach: a client-side decoration's
  input region, not its surface's bounding box (D42, `tinywl:pointer-reach`).
- **Resize arithmetic speaks window geometry, and both directions have bounds**: `node-geometry`
  reads `xdg_surface.set_window_geometry`, so a configure asks for the size a client means rather
  than its buffer (a decorated window is otherwise off by its decoration). `clamp-to-output` keeps
  a window of a given size inside an output of a given size — fully inside if it fits, always
  covering it if it does not; `clamp-node-to-output` applies that to a node *by its geometry*, and
  a pointer that leaves the output ends the grab rather than dragging unseen (D43). A **move** is
  clamped on every motion; a **resize** is clamped by `resize-grab-max-size`, which is the
  distance from the anchored edge to the output's border on the axis being dragged, so the edge
  under the pointer stops at the border with the opposite edge still (D46); and when the *output*
  changes size — a nested session following its parent (D37) — `reclamp-windows` applies the same
  rule to every window, because a window left outside a shrunken output cannot be seen or clicked.
- **A grab clamps the pointer; a leave ends it** (D47). A pointer position outside the output is
  clamped for the grab, so a corner drag past the bottom edge keeps resizing the width, while the
  drawn cursor stays where the device says (D43). `cf:inject-pointer-leave` is the *statement*
  that the pointer is gone — a nested session's parent `leave` is exactly that, and it ends the
  grab, which is what stops a nested session swallowing the mouse. In a nested session leaving
  the window therefore still stops the drag: the parent sends no coordinates afterwards.
- **Retained, not immediate**: the tree survives frames, which is what makes rules,
  workspaces, animations and overview possible without a rewrite (D10).
- **Damage, clipping and culling** are per frame and per item: the diff of two draw lists plus
  the damage clients reported, painted through a pixman region; an item that is opaque hides
  what is under it; a translucent one hides nothing (D48). **An opaque item is a promise the
  renderer has to keep** (D232): the scene builds an item for every buffer it believes is
  usable, and reads the item's opaque rectangle as "nothing is painted under this", so a
  renderer that declines to draw one leaves a hole that neither the item nor the background
  fills — the strip a window vacated keeps the previous frame's pixels for ever.
- **The overlay is a second root** (D51): `scene-overlay` is drawn after the tree and before the
  cursor, and `scene-add-overlay-node` puts a node in it. Nothing that hit-tests, raises, cycles
  or clamps walks it, so an overlay node cannot be clicked, focused or moved by accident — the
  rule the cursor already followed (D31), applied to the second thing that must be visible and
  untouchable. It is not a layer: a layer is layer-shell's namespace owned by another client
  (phase 6); an overlay has no owner and no protocol. Opening or closing one changes the draw
  list's *order*, which the damage diff rightly reads as a full repaint; moving one selection
  bar damages two rectangles.
- **Text has two paths, and the bitmap is the one that is always there** (D51, D164):
  `cf.font` holds printable ASCII as 95 glyphs of seven rows of five, validated at load;
  `text-node` measures itself in layout pixels (five cells per glyph plus one of gap) and is
  rasterised at the output's scale, so a glyph at scale 2 is 10x14 device pixels *drawn*
  rather than a small picture upscaled. The raster is cached on the text, the colour, the
  font, the maximum width and the scale, so a frame that redraws the same title allocates
  nothing for it. No shaping, no kerning, no BiDi, one size, and a character outside ASCII
  draws as `?`. `cf.text` is the other path: Pango lays out and shapes a plain string,
  PangoCairo rasterises it into an ARGB32 cairo image, and the scene composites that image
  like any image node. It renders at the output's resolution (a scale-2 title is shaped at
  192 dpi, and a 3/2 one at 144 dpi, so it is sharp rather than resampled), ellipsises at a
  maximum width instead of wrapping, and caches on (text, font, colour, scale, maximum
  width).  The bitmap fallback has whole-pixel cells, so at a fractional scale it is
  rasterised at the next whole scale and drawn smaller by the scene, with the same bilinear
  filter. Titles and tab strips
  use `cf.text` when it is available; the 5x7 font remains the fallback when Pango is
  missing, and the headless tests bind *PANGO-ENABLED* off so their pixels are the bitmap's
  and do not depend on the host's fonts.
- **Rounded rectangles are a renderer primitive** (D163): `FILL-ROUNDED-RECT` and
  `STROKE-ROUNDED-RECT` build or draw an antialiased mask -- cached per size and radius in
  pixman, a signed-distance shader in GLES2 -- and radius 0 takes the existing rectangle path,
  so every current pixel test stays byte-identical. The pixman mask is built band by band,
  because a pixel's coverage depends on the shape only through its distance to the outline
  and that distance is zero between the corners: a frame-sized shape costs its corners, not
  its area (D228).
- **A row's picture is a snapshot, taken once** (D52). `cf:snapshot-window` renders a window --
  the surface *and its sub-surfaces*, in the protocol's order -- into premultiplied ARGB8888 at
  *the resolution it will be drawn at* (the layout box times the output scale), from the same
  draw items a frame draws, and `make-snapshot-node` draws those octets as a box. A window is not
  one buffer: a client may paint its content into a sub-surface and leave its toplevel buffer as
  chrome with a transparent hole where the content goes, so a picture of one buffer is a frame
  with nothing in it (D245).
  Drawing is then a 1:1 copy -- no filter, no per-frame resample -- and the picture is a constant,
  which is what makes it honest with the damage diff: the item's signature carries the octets,
  and a vector we allocated does not change, so a client that keeps repainting its window does
  not keep repainting its thumbnail. It is a `bitmap-node`, not a `buffer-node`, for exactly that
  reason: a buffer node's size and content are the client's, a snapshot's are ours. The single
  downscale happens at open, bilinear -- pictures, unlike glyphs, do not want nearest. A window
  with no buffer gets no picture rather than a placeholder. `snapshot-window` takes the session's
  renderer, because a client's buffer is drawn by the one that imported it: the reference renderer
  refuses a dma-buf outright, and a picture item the renderer cannot draw is that same no-picture
  answer rather than an error, so one client can never take an overlay's draw with it (D242).
- **`set-node-size` resizes what the compositor owns**: a rectangle (a selection bar is as tall as
  the row it selects, D52) and a bitmap's drawn size. A buffer node's size is the client's answer,
  a text node's is its font's, and a snapshot's is the box it was taken for; setting those would
  be a second truth about the same pixels (D10).

`cl-tinywl` uses every node type: a buffer, the rectangles of the switcher's panel, outline and
bar, one snapshot per row, one title per row, and the cursor's image. `rattoon` uses opacity
and node scale for workspace, overview, window open/close, move/resize, minimize, focus,
scratchpad, dialog and layer transitions, and draws its frame shadows, blurred backdrops,
unfocused shades and scratchpad dim through the scene (D251, D252).  A node's scale is applied
while the draw list is built -- destination rectangles, bitmaps, text and children -- so no
renderer primitive has to know about it; hit testing divides back through the same scale.
A node's clip rectangle is likewise resolved into a device rectangle on its draw items and
intersected with the renderer's item clip (D253).  Mesh nodes carry a `cf.scene:mesh` grid,
which `collect-draw-items` transforms into the draw item the renderer warps with its mesh
primitive; the workspace reveal uses the node clip to wipe an incoming group in, and drag
physics uses meshes for the content snapshot and the frame shadow (D253).  Layout
move/resize animations keep the client node at native scale and clip it to the animating
content rectangle while the chrome scales, so a resized terminal's text stays undistorted
until the client commits its new buffer (D253).  `node-effect` and `node-effect-progress`
are resolved into the draw item and carried in its signature; after an item's picture is
drawn, `cf.render:apply-effect` transforms that item's device rectangle through the same
item clip; rect and shadow items do not carry effects, so a transition's named shader
preset reaches the picture-bearing leaves of the tree (D258).

## 5. Seat, focus and grabs

```lisp
(defclass seat ()                       ; lives in cl-wayland-server: it is the
  ((capabilities …) (keyboard-focus …)  ; protocol state machine, not policy
   (pointer-focus …) (keymap …) (repeat …)))
```

*Phase 3b implements the seat, the keymap, focus and the pointer/keyboard events. Phase 3c adds
pointer focus that follows the pointer, click-to-focus and a drawn cursor (D32). Grabs, the
focus stack, cursor shapes and touch are still ahead.*

- **Focus** is explicit: `(set-keyboard-focus seat surface serial)`,
  `(set-pointer-focus seat surface x y serial)`. Enter/leave, `set_activated` on the toplevel,
  and keyboard `enter`/`leave` events all follow from one call, so they cannot drift apart.
  `cf:focus-surface` is that call for a compositor, and the headless backend makes it **once per
  map** — the condition is "this surface's node was just created", not "this surface is not
  focused", because the second rule hands the keyboard to whichever of two redrawing clients
  committed last (D32.3).
- **Two focus questions, two answers.** Pointer focus follows the *pointer*: motion hit-tests
  through the scene, enters the surface under it, leaves the one that had it, or sends motion if
  it is the same surface, in surface-local coordinates. Keyboard focus moves on a **press**:
  `cf:inject-pointer-button :pressed` focuses the window under the pointer before the button
  event goes out, so the click lands on an already-activated window. A hover never steals the
  keys and a press on the bare output changes nothing (D32.1–2).
- **Coordinates**: the cursor node's position is output space; `seat-pointer-x/y` is
  surface-local. `cf:compositor-cursor-x/y` read the node, so there is no second copy to drift.
- **Injection** moves the pointer and marks the output dirty, because the frame changed even if
  no client did. That is why `cf:inject-pointer-motion` produces a new frame with no commit
  behind it.
- **Touchpad gestures** (D269): libinput's swipe, pinch and hold events are decoded in
  `src/libinput.lisp` (finger count, timestamp, swipe/pinch deltas, absolute pinch scale
  and clockwise angle delta, end cancellation) and injected through
  `cf:inject-pointer-gesture`. The seat delivers begin/update/end to the gesture objects
  of the client whose wl_pointer has focus; a hold has only begin and end, an end shares
  its begin's serial, and a focus change cancels any gesture in flight with end's
  `cancelled` set. The gesture manager and objects live in
  `cl-wayland-server/src/pointer-gestures.lisp` and are advertised at version 3.
- **Text input** (D270): `srv:set-keyboard-focus` also moves text-input focus in
  `cl-wayland-server/src/text-input.lisp`: every text-input object of the client
  that gains focus hears `enter`, the old client's objects hear `leave`, and
  `srv:surface-text-inputs` is what applies a version-2 committed cursor rectangle
  at `wl_surface.commit`.  The compositor sees commits through
  `text-input-committed` and focus through `text-input-focus-noted`, which is
  where the framework's input-method bridge reacts.
- **Tablets** (D271): `cl-wayland-server/src/tablet.lisp` owns the tablet-v2
  devices and per-client objects.  Device records live on the seat so a tablet
  seat created after a device appeared gets the same `tablet_added`/`tool_added`/
  `pad_added` sequences; tool axis/tip/button events are delivered only while the
  tool has a proximity surface, and pad events only while the pad has focus.
  `cf:inject-tablet-*` in `src/tablet.lisp` creates virtual tablets/tools/pads and
  sends protocol events, `cf:handle-tablet-input` translates libinput device and
  tool/pad payloads into the same calls, and `set_cursor` / the cursor-shape tool
  half are gated on the tool's proximity serial.
- **Pointer constraints and relative motion** (D266, D267): the constraint state machine
  lives in `cl-wayland-server/src/pointer-constraints.lisp`, and the seat evaluates a
  surface's constraint at the three moments its answer can change -- pointer focus, motion,
  and `wl_surface.commit`, where a pending region or cursor position hint becomes current
  and a region that no longer holds the pointer deactivates.  A locked pointer emits no
  `wl_pointer.motion`, and `cf:inject-pointer-motion` leaves the scene cursor node where it
  is so hit testing and drawing agree; a confined pointer's requested position is clamped
  into the constraint's region (its own region intersected with the surface's input
  region) before the cursor node moves.  `wp_relative_pointer_v1` shares its pointer's
  focus: `cf:inject-pointer-motion` passes the device's own deltas (`:dx`/`:dy` and the
  unaccelerated pair, which libinput reads from
  `libinput_event_pointer_get_dx_unaccelerated`/`_dy_unaccelerated`), unclipped, to
  `srv:send-relative-motion` after the focus change, so a locked or confined pointer still
  reports the real motion.
- **Serials** are validated: `(valid-serial-p seat serial)` is true only for a serial this
  display issued recently (the last 64), so a client cannot move another client's window by
  inventing a number or replaying one from a previous interaction (D33). `move`/`resize` are
  checked for the serial *and* for the focus, and refused silently when they fail: xdg-shell
  defines no error for this, and silence is the honest answer.
- **Grabs** are objects, not modal flags (`cf.grab`): `grab-motion`, `grab-button`, `grab-key`,
  and `grab-end`, which is idempotent — a release racing a cancel ends the grab once. Three
  exist: `move-grab` (the node follows the pointer's delta from a remembered origin),
  `resize-grab` (the size an edge implies is computed by the pure `resize-target-size` and
  *configured*, because a compositor cannot resize a buffer it does not own) and `popup-grab`
  (owner-events: it decides who *ends* the interaction — a press outside the menu, or Escape —
  not who hears it). A grab holds the button that was physically down when it started, and the
  compositor learns about frames and configures through two hooks, `grab-changed` and
  `grab-resize`. DnD arrives with its protocol.
- **Focus is history, not draw order** (D45). `cf:compositor-focus-stack` is the list of windows
  in most-recently-focused order; the scene's children stay *draw* order, which is a different
  claim (D31). Every focus goes through `cf:focus-surface`, which is where the stack is updated,
  so keyboard `enter`/`leave`, the toplevel's `activated` configure and the history cannot drift
  apart. Windows only: a popup takes the keyboard while it is up but pushes the window it belongs
  to, and a roleless surface is nobody's window. When the focused window is destroyed or
  unmapped it leaves both the scene and the stack, and the keys go to the most recently focused
  window that is left — "the window that mapped last" cannot answer that.
- **Alt+Tab rotates the stack** (D45): `cf:focus-stack-cycle` takes the least recently focused
  window, focuses it, rotates it to the front and raises it, so a full cycle visits every window
  once and two windows toggle. Focus and raise stay separate calls: the framework's
  click-to-focus does not raise, because a framework cannot know whether its compositor wants
  click-to-raise.
- **The switcher is that cycle, drawn** (D51, `cf.switcher`). `cf:start-switcher` opens an
  overlay listing the focus stack from its *tail* -- so row 0 is what one tap of the cycle would
  choose -- and `cf:advance-switcher` walks it, wrapping; releasing Alt calls the same
  focus-and-raise the cycle calls, and `cf:cancel-switcher` takes the overlay down without
  touching anything. A row is a picture of the window and its title (D52): the picture is taken
  once, when the overlay opens, at the size the row will show it, which is why a client that
  repaints while a person is choosing cannot make the panel repaint. Nothing is decided while it
  is open: not the stack, not the keyboard, not the stacking order. A window that closed while it
  was up is not chosen. The modal part is two
  generic functions with no-op defaults -- `switcher-key`, asked before grabs and bindings, and
  `switcher-pointer-press` -- so a compositor with no switcher pays one dispatch per key.
  `switcher-key` is exported from `cf` as well as from the backend package, because a
  compositor's own modal overlay (rattoon's rendered overview, D161) answers the same seam
  rather than being handed the keys twice. The
  *rules* are the key list below: Tab walks (Shift walks backwards), a modifier press cancels
  nothing, Escape cancels and is consumed (Alt is down and Alt+Escape quits), any other press
  cancels and is not consumed, and the release that commits is not consumed either -- a client
  that saw Alt go down must see it come up.
- **Keybindings** come before the client (D33): the key path is grab, then table, then focused
  window. `(add-keybinding compositor key function :modifiers mask)` — exact mask match, so
  Alt+Escape does not fire with Alt+Shift held. A consumed press never reaches the client and its
  release is swallowed; an unbound modifier is still forwarded, which is a v0 simplification
  (there is no device to suppress it from). The framework's defaults are Alt+Esc (stop the loop),
  Alt+Tab (cycle the focus stack) and Alt+F1 (the bottom window in draw order to the top, and
  focus it); the default Alt+Tab deliberately keeps the invisible cycle, because an overlay is a
  compositor's statement about its own screen (D51). cl-tinywl binds six: Alt+Esc, Alt+Tab
  (`start-switcher`), Alt+Shift+Tab (`start-switcher :step -1`), Alt+F1, Alt+Shift+Return, and
  bare **Print**, which writes the frame to a PNG under `$XDG_CACHE_HOME/rattoon/` (D76) --
  a screenshot without a screencopy protocol, because the frame the CRTC is showing is in this
  process's own memory, and comparing two compositors' pixels needs both sides to have a file.
- **Capabilities** are recomputed from actual devices and re-advertised on change. Today the
  headless backend advertises `pointer|keyboard`; touch is not advertised and `get_touch` is
  refused with `missing_capability`, which is what the protocol asks for.
- **Keymap**: one keymap per seat, compiled with libxkbcommon and sent via
  `wl_keyboard.keymap` as a sealed memfd, with `repeat_info` after it (D28). The keymap is
  compiled from the *rules* — `evdev` model, and the layout, variant and options the session
  asked for through `XKB_DEFAULT_*` — and serialized with `xkb_keymap_get_as_string`, so what a
  client receives is the merged layout (four levels per key, dead keys and all) with no need for
  `/usr/share/X11/xkb` of its own (D57). Everything a compositor asks about a keyboard is then a
  question to the keymap: `key-name-for-code` names an evdev code from its unshifted level,
  `keycode` turns a binding's keysym name back into a code (case-insensitively, and a shifted
  keysym like `"asciitilde"` finds the key that types it), `key-modifier-mask` presses a key in a
  throwaway `xkb_state` to see what it sets, and `modifiers` *is* an `xkb_state`: the modifiers a
  client is told about are the library's serialization of depressed, latched, locked and the
  effective group. The `+modifier-*+` masks a binding table writes are checked against the
  compiled keymap when it is compiled, because a reordered keymap otherwise mis-dispatches every
  Alt binding silently. A layout the session names but the rules do not have is signalled by
  `compile-keymap`; the *session's* keymap falls back to `evdev`/`pc105`/`us` with a line on
  stderr rather than stopping a compositor over a preference.
- **Input without a device**: `send-key-event` and `send-pointer-motion`/`-button`/`-axis` are
  the seam a backend calls; the headless backend wraps them as `cf:inject-*` so a test can type
  at a real client, and `cf.backend.libinput` calls the same four functions from real events
  (D56).
- **Version**: `wl_seat` is offered at 5 (D27, D237).  Version 5's `wl_pointer.frame`,
  `axis_source`, `axis_stop`, `axis_discrete` and `wl_seat.release` are implemented; the
  seat sends a frame after every pointer event group, and SEND-EVENT's version gate skips
  it for a v4 client, so an older client sees exactly what it saw before.  The frame is
  not decoration: kitty's GLFW accumulates a scroll until the frame arrives, so a v4 seat
  left its wheel with no effect (D237).  High-resolution scroll's `axis_value120` (v8) and
  the "repeated" key state (v10) are not implemented, which is why the ceiling is still 5.
- **Flushing**: the display's `run-once` flushes every client at the end of each cycle, because
  input is produced outside any client's readable event (D27).
- **Cursor**: v0 draws a built-in 16x16 arrow (`cf.scene:make-cursor-image`) as the scene's
  `image-node`, composited **last** and after everything else, at the pointer's position, with
  `PIXMAN_OP_OVER` so its transparent pixels do not erase what is under it. It is a sibling of
  the root, not a child, so it can never be hit-tested: the pointer cannot stand on the pointer.
  Client-provided cursor *surfaces* (`wl_pointer.set_cursor`, accepted and recorded since
  phase 3b), hotspots, theme lookup via `wp_cursor_shape_v1` and a hardware plane are phase 5;
  the node, the position and the composite-last rule do not change.

## 6. Shell state machines

These are the modules where "looks done" and "correct" diverge most, so the contracts are
written down and tested:

**xdg-shell** — *v1 requests implemented in phase 3, in `cl-wayland-server/src/xdg-shell.lisp`, with the global advertised at version 2 (D262).* The
protocol state machine lives with the protocol, next to `wl_surface` and `wl_shm`, because it is
wire semantics and every compositor built on the server needs it; `cf.types.xdg-shell` is the
part still to come, and it will hold *policy* (map/unmap events, layout, activation) as a
subclass that specialises the same hooks. What is implemented:

- `xdg_surface.configure` is sent only after the initial commit; a toplevel that commits a
  buffer before acking its initial configure is a protocol error (`unconfigured_buffer`).
- `xdg_toplevel.configure` carries the size the client should use (0×0 = "you choose") and a
  *complete* state array; states are recomputed, never patched. The initial configure asks the
  compositor for the size through `initial-toplevel-size` (default 0×0), so a compositor that
  knows where a window will go tells the client *before* it draws instead of resizing it after
  it maps (D246).
- `ack_configure` consumes the serial it names and every older one; a serial we never sent, or
  one already consumed, is `invalid_serial` (the XML says this is an error, so we do not ignore
  it — see D26).
- Role and object destruction are ordered and enforced: `defunct_role_object` for an
  `xdg_surface` destroyed before its role, `defunct_surfaces` for an `xdg_wm_base` destroyed
  with surfaces alive, `already_constructed` for a second role, `role` for a second
  `xdg_surface` on one `wl_surface` or for an `xdg_surface` on a surface that already
  has a buffer.  A roleless bufferless commit (a null attach) is accepted, because
  `xwayland-satellite` 0.8.3 forwards Xwayland's empty commit before it creates the
  `xdg_surface` (D263).
- `set_activated`, `set_maximized`, `set_fullscreen`, `set_tiled`, `set_suspended` are driven
  by compositor policy, not by the client's request alone.  Fullscreen, maximize and minimize
  each ask a compositor hook (`toplevel-fullscreen-requested`, `toplevel-maximize-requested`,
  `toplevel-minimize-requested`) and the protocol layer sends the configure those hooks name
  with `set-toplevel-fullscreen`, `set-toplevel-maximized` or, for minimize, records the state
  that a taskbar reads.  A compositor with no layout answers the default, which logs and does
  nothing.  `close-toplevel` and `set-toplevel-activated` are the remaining hooks a window
  manager calls.
- Titles, app ids, parents and min/max size hints are stored and validated (`invalid_size`,
  `invalid_parent`, `invalid_resize_edge`), so a rule engine or taskbar has something true to
  read.
- **Decorations** are negotiated rather than assumed: `zxdg_decoration_manager_v1` version 1
  is advertised, a client asks for client-side or server-side with `set_mode`, and the
  compositor answers with `configure` for the mode in force, recording the preference on the
  toplevel so a new handle keeps it. One toplevel has one decoration object
  (`already_constructed` for a second), a mode the enum does not define is `invalid_mode`,
  and a decoration whose toplevel has gone is `orphaned`. The answer is the compositor's:
  `toplevel-decoration-mode-answer` is asked first, its default agrees with the client (and
  answers server-side when the client asked for nothing), and a compositor whose session
  expects client-side decorations specialises it to answer `client-side` whatever was asked.
  `toplevel-decoration-mode-changed` is told afterwards, the default does nothing, and a
  compositor that draws frames uses it to lay them out again. The mode in force is kept on
  the toplevel next to the requested one, so the drawing side follows the answer rather than
  the request.
- **Popups and positioners** are implemented at version 1; the global advertises version 2
  for the tiled state values only, with no newer request supported. `get_popup` copies the positioner's rules (so the client may reuse or destroy the
  positioner at once), refuses an incomplete one (`invalid_positioner`), a parent with no role
  or the popup's own surface (`invalid_popup_parent`), and a second role
  (`already_constructed`). The placement arithmetic is pure (`positioner-place`): anchor point,
  gravity, then the constraint adjustment in the order the spec fixes — flip (kept only if the
  flipped position is inside), slide, resize — against a box the *compositor* supplies
  (`popup-constraint-box`, expressed in the parent's window-geometry space, because that is the
  space `xdg_popup.configure`'s x and y are in). A v1 popup is configured once.
- **Popup stacking and lifetime**: creation order is stacking order (`xdg-toplevel-popups`),
  which is what makes "the client may only destroy the topmost popup"
  (`not_the_topmost_popup`) answerable. A popup that is taken off the screen gets
  `popup_done` and its surface is unmapped by the compositor; `destroy-popup-chain` dismisses a
  stack topmost first, which is the only order a client can answer.
- **Popup grabs** are owner-events grabs (`cf.grab:popup-grab`): the popup's client hears the
  pointer as usual, a press inside any popup of the same toplevel is delivered, and a press
  outside dismisses the stack and is swallowed — including its release, so a client never sees
  the release of a press it was not sent. Escape dismisses (the keyboard half of the dialog in
  `xdg_popup.grab`), and a grab is refused — and therefore the popup dismissed — when its serial
  is not one this display issued.
- **Not yet**: `reposition` and reactive positioning (v3+, so the request is refused and the
  version ceiling remains 2), decoration negotiation, configure bounds and `wm_capabilities`
  (v4/v5).  A popup whose parent
  is supplied by another protocol is supported for the layer shell: `zwlr_layer_surface_v1.get_popup`
  adopts it and `popup-parent-surface` gives placement the layer surface's wl_surface.
- `move`/`resize` requests start grabs only if the serial is valid and the surface has focus.

**layer-shell**: anchors, margins, exclusive zones (reserve space before placing content),
keyboard interactivity (none/on-demand/exclusive), popup parenting, per-output layers.

The protocol's double-buffered state and the configure/ack exchange are the server's
(`cl-wayland-server/src/layer-shell.lisp`), because they are the same kind of thing as
xdg-shell's handshake.  What needs the framework is the one question the state machine cannot
answer: a zero size means "compositor assigns it", and only the compositor knows the output.
`cf.backend.headless`'s `src/layer-shell.lisp` therefore answers `layer-surface-committed` with
`configure-layer-surface` and owns the placement:

- a positive exclusive zone, with a single edge or a bar's edge plus both perpendicular ones,
  reserves its distance plus the margin; a corner, parallel, all-edge or unanchored zone reserves
  nothing, as the protocol says;
- an exclusive zone of zero places the surface inside the usable area, so a notification moves
  down for a bar without its client doing anything; -1 stretches to the output's edges;
- a zero dimension is the span between opposite anchors, margins and exclusive zones included;
- the four layers stack below and above ordinary windows (background, bottom, top, overlay), and
  a node is inserted at its layer's boundary rather than raised over everything;
- keyboard interactivity decides focus: `exclusive` on the top or overlay layer holds the
  keyboard, `on-demand` is focusable by click, and `none` never is.  A window cannot take the
  keyboard from an exclusive surface, which is the lock-screen and password-prompt rule.

One output is the framework's model today, so an exclusive zone is the whole output's.  Full
layer rules -- a namespace choosing a layer, a named bar's placement -- remain the roadmap's
"layer rules" item and need a configuration consumer.

**idle-inhibit**: a client creates a `zwp_idle_inhibitor_v1` for one of its surfaces, and
while it lives the compositor should not blank, dim, lock or power down the output showing
that surface.  The protocol has no events, no error enum and no double-buffered state; its
objects and lifetime handling are in `cl-wayland-server/src/idle-inhibit.lisp`.  An
inhibitor is not a role -- any surface may have one, and a surface may have several -- so
the live set is a list on the `wl_surface`.  An inhibitor whose surface is destroyed,
unmapped or hidden is not honoured, but the client's object stays alive and destroyable;
`surface-destroyed` is how the surface tells it to let go.  The compositor-facing answer is
`cf:idle-inhibited-p`: true when a mapped surface of the compositor holds a live inhibitor.
Occlusion is not modelled, since the framework has no occluded-surface state.  The idle clock in `src/idle.lisp` asks it on every tick (D174): an inhibitor keeps
the session awake, restarts the countdown from the moment it goes away, and wakes a
blanked screen.

**presentation-time**: a client asks for a `wp_presentation_feedback`, the next commit is
the submission it times, and the frame that paints that commit answers with `presented` --
a CLOCK_MONOTONIC timestamp shared by every feedback made for the submission -- or with
`discarded` when a newer commit, an unmapping commit or a destroyed surface means the
pixels will never be seen.  The state machine is `cl-wayland-server/src/presentation-time.lisp`;
the object has no destroy request, and `presented`/`discarded` are its destructor events.
The server samples the timestamp and leaves the output question to the compositor through
`presentation-sync-outputs`; the framework answers with the `wl_output` resource the client
bound.  The `vsync` flag comes from `presentation-vsync-p`: a VT output with a real retrace
claims it for a synchronous flip and not for a tearing flip; a headless or nested output
still sends flags 0.  `refresh`, the retrace sequence and the hardware-timing flags remain
zero.  Occlusion is not modelled, so a mapped surface that is drawn is answered even if
another window covers it.

**tearing-control-v1** (D260): a client asks for a `wp_tearing_control_v1` per surface and
sets a `presentation_hint` of `vsync` (0) or `async` (1).  The state machine is
`cl-wayland-server/src/tearing-control.lisp`: one live object per surface
(`tearing_control_exists`), a double-buffered hint applied at `wl_surface.commit`, and a
destroy that queues a revert to `vsync` for the next commit rather than changing the
current hint.  A destroyed surface leaves the object inert and destroyable.  The framework
reads `surface-presentation-hint` when deciding `output-frame-tearing-p`, and a VT backend
passes that decision to the DRM flip as `:async-p`.  Whether the card accepts an
asynchronous flip is queried from `DRM_CAP_ASYNC_PAGE_FLIP` (legacy) or
`DRM_CAP_ATOMIC_ASYNC_PAGE_FLIP` (atomic); a refused async flip falls back to a normal
flip and stops being asked for on that scanout.

**linux-drm-syncobj-v1** (D261): explicit synchronization for linux-dmabuf buffers.
`cl-wayland-server/src/sync-drm.lisp` owns `wp_linux_drm_syncobj_manager_v1` version 1,
`wp_linux_drm_syncobj_timeline_v1` and `wp_linux_drm_syncobj_surface_v1`: timeline import
closes the request descriptor, raises `invalid_timeline` when the backend refuses it, and
reference-counts the timeline handle so destroying the resource does not unset committed
points; one surface object per wl_surface makes a second `get_surface` raise
`surface_exists`; and `set_acquire_point`/`set_release_point` fill a pending pair that
commit validation checks (a shm buffer is `unsupported_buffer`, a point without a buffer
is `no_buffer`, a dmabuf without both points is `no_acquire_point`/`no_release_point`,
and equal points on one timeline are `conflicting_points`). The backend contract is four
generics: import, destroy, wait and signal. `cf.backend.drm` implements them with
libdrm's `drmSyncobj*` helpers -- plain C ABI calls, so no Rust shim was needed -- and
`cf.syncobj` binds them to a DRM device, marks linux-dmabuf buffers as supported and
`ensure-syncobj-global` advertises the manager only when linux-dmabuf and timeline
syncobjs both exist. A VT backend resolves its current device on each call so a reopened
card does not receive a stale handle number. The acquire wait is a bounded CPU wait
(1000 ms) before the frame is drawn or flipped; the release point is signalled when the
surface's buffer is released, after the renderer finishes any explicit-sync frame. Known
limits: two separate imports of the same client syncobj are not compared as one timeline
for `conflicting_points`, and explicit sync uses a CPU wait rather than an EGL native
fence.

**pointer-constraints-v1** (D266): `cl-wayland-server/src/pointer-constraints.lisp` owns
`zwp_pointer_constraints_v1`, `zwp_locked_pointer_v1` and `zwp_confined_pointer_v1`.  One
constraint per surface and seat (a second raises `already_constrained`), the region is
snapshotted at request time and intersected with the surface's input region, the lifetime
is oneshot (spent by the first deactivation) or persistent, `set_region` and the locked
pointer's cursor position hint are double-buffered and applied at `wl_surface.commit`, and
`locked`/`unlocked` and `confined`/`unconfined` fire from the seat's focus and motion path.
Destroying the constraint, its surface or its pointer leaves the object inert and
destroyable; destroying an active constraint releases the pointer without an event on the
destroyed id.  The framework freezes the cursor node for a lock and clamps it for a
confine; the pointer is not warped to the cursor position hint on unlock.

**relative-pointer-v1** (D267): `cl-wayland-server/src/relative-pointer.lisp` owns
`zwp_relative_pointer_manager_v1` and `zwp_relative_pointer_v1`; a relative pointer shares
its `wl_pointer`'s focus and receives `relative_motion` with a 64-bit microsecond timestamp
and accelerated and unaccelerated deltas.  `srv:send-relative-motion` is the seam a backend
or compositor calls with the deltas, and the framework's pointer path calls it with the
device's own motion (libinput's `get_dx`/`get_dy` and
`get_dx_unaccelerated`/`get_dy_unaccelerated`, or the difference between injected absolute
positions), unclipped.  A destroyed pointer or manager leaves the relative pointer inert or
working respectively, as the protocol says.

**pointer-gestures-v1** (D269): `cl-wayland-server/src/pointer-gestures.lisp` owns
`zwp_pointer_gestures_v1` and the swipe, pinch and hold objects.  The manager is
advertised at version 3, so the destructor `release` and the hold object exist; releasing
the manager leaves its gesture objects working, destroying a pointer or gesture object
leaves or stops the object as the protocol says.  `srv:send-pointer-gesture-begin`,
`-update` and `-end` deliver events to the gesture objects of the pointer-focused client
and return how many heard them; begin carries a fresh display serial and the focused
surface, the end repeats the begin's serial, and an update or end without a begin is
dropped.  A focus change on the seat cancels every gesture in flight with end
`cancelled` set, and a second begin on an object still in a gesture sends a cancelled end
first.  The framework decodes libinput's gesture event types 800-807 in
`src/libinput.lisp`, including finger count, timestamp, swipe/pinch deltas, pinch
absolute scale and angle delta, and end cancellation; `cf:inject-pointer-gesture` is the
seam tests and a compositor use to inject the same events.

**tablet-v2** (D271): `cl-wayland-server/src/tablet.lisp` owns
`zwp_tablet_manager_v2` at version 2, `zwp_tablet_seat_v2`, `zwp_tablet_v2`,
`zwp_tablet_tool_v2`, `zwp_tablet_pad_v2`, `zwp_tablet_pad_group_v2`,
`zwp_tablet_pad_ring_v2`, `zwp_tablet_pad_strip_v2` and
`zwp_tablet_pad_dial_v2`.  Physical `tablet-device`, `tablet-tool-device` and
`tablet-pad-device` records on the seat are materialised into per-client
resources on announcement, so a client binding late sees the devices that
already exist.  `srv:send-tablet-tool-proximity-in` sends a fresh serial and
`proximity_out` for the old surface/client; `-proximity-out`, `-motion`,
`-pressure`, `-distance`, `-tilt`, `-rotation`, `-slider`, `-wheel`, `-down`,
`-up`, `-button` and `-frame` deliver only to tools in proximity.
`srv:send-tablet-pad-enter`/`-leave` move pad focus and send each group's
`mode_switch`, and `-button`/`-ring`/`-ring-stop`/`-strip`/`-strip-stop`/`-dial`/
`-mode-switch` deliver only to focused pads; feedback requests record only on
the group's current mode serial.  `set_cursor` requires the proximity serial,
takes a `:tablet-tool-cursor` surface role (refusing another role with the
tool's `role` error), and is withdrawn when `wp_cursor_shape_device_v1.set_shape`
names a shape; cursor-shape devices for tools exist and gate on the proximity
serial.  The framework's `src/tablet.lisp` implements `cf:inject-tablet-*`
(devices, tools, pads and events) and `cf:handle-tablet-input`, which turns
libinput device/tool/pad payloads into announcements and events; libinput's
decode is in `src/libinput.lisp`.  Known limits: no real tablet hardware or
toolkit client has been exercised; framework proximity goes to the
pointer-focused surface (falling back to keyboard focus) with no tablet
coordinate hit-testing or grab policy; a standalone pad focuses lazily on that
surface; libinput pad-key events are dropped because tablet-v2 has no event for
them; totem tools map to `:pen`; the framework draws neither tablet cursor
surfaces nor tool shapes; and no compositor bindings switch pad modes.

**text-input-v3 and input-method-v1** (D270): `cl-wayland-server/src/text-input.lisp`
owns `zwp_text_input_manager_v3` at version 2 and `zwp_text_input_v3`: one object per
seat, pending state applied atomically at `commit`, `done` carrying the object's commit
count, state invalidation on enter/leave and committed enable/disable, only one
enabled text input per seat, validation of `available_actions` (`invalid_action`), the
version-2 action/language/preedit-hint events and panel hints, and a cursor rectangle
whose committed copy is applied on the focused surface's next commit.  The framework
sends text-input events through `srv:send-text-input-preedit-string`,
`-commit-string`, `-delete-surrounding-text`, `-done`, `-action`, `-language` and
`-preedit-hint`.

`cl-wayland-server/src/input-method.lisp` owns `zwp_input_method_v1` (a global rather
than a manager: binding it makes the input method object), `zwp_input_method_context_v1`
and the input panel's `zwp_input_panel_v1`/`zwp_input_panel_surface_v1` roles.  A
context is created by `srv:send-input-method-activate` (with server-chosen id and
`activate` event), receives surrounding_text, content_type, reset, invoke_action,
commit_state and preferred_language through the `send-input-method-context-*` seams, and
has a `serial` checked against the `commit_string`/`preedit_string` requests it makes.
Context requests are hooks (`input-method-commit-string` and friends) whose defaults do
nothing; the pending delete/cursor/styling state is recorded on the context and consumed
by the next commit or preedit.  The framework's `src/input-method.lisp` bridge is the
policy: when the focused text input commits enabled it activates a context on the first
live input method and sends its state (with reset when the change cause is `other`); on
disable, focus loss or text-input destruction it deactivates the context; preedit and
commit requests whose serial matches are translated into text-input events and `done`,
with delete_surrounding_text's cursor-relative span split into before and after lengths.
Known limits: no real input method client or on-screen keyboard is exercised; the
panel role state is exposed through `input-panel-surface-toplevel`/`-overlay` hooks
with no placement policy; key, modifiers, keysym and language requests are hooks only;
preedit styling and the old reset-commit string are not translated.

**xdg-output, fractional-scale and viewporter**: one geometry slice.  `xdg-output`
describes an output's logical rectangle and name; the state is kept on the `wl_output`
resource and a resize updates it, with v3 ending in `wl_output.done` and v1/v2 in their
own done.  `fractional-scale` answers each surface's preferred density in 120ths through
`surface-preferred-scale`, sent once at creation and again on a change.  The output
itself may now be fractional (D235): `wl_output.scale` is its ceiling and the 120ths
answer is the real value, so a 3/2 output tells a 1x-only client 2 and a fractional-scale
client 180.  `viewporter`
double-buffers a source rectangle and a destination size on the surface; a fractional
source without a destination is `bad_size`, a source outside the buffer is
`out_of_buffer`, and the scene applies the result as a destination size.  A cropped item
is drawn by stretching the whole buffer into an expanded rectangle and clipping it to the
destination, so the existing renderer scale path does the work.  A second output is a
full participant: `add-output-global` announces it *and* gives it a target, and
`make-headless-output` is the same thing without a global.  See §4 for how one scene is
drawn into several targets (D181).

**cursor-shape-v1**: a manager hands a client a device for one `wl_pointer`;
`set_shape` names one of the CSS cursors, and the compositor draws its own picture instead
of accepting a cursor surface.  The state is on the pointer, beside the surface
`wl_pointer.set_cursor` names, because the two requests replace each other.  A request is
ignored unless its serial is the latest `wl_pointer.enter` and the pointer is over the
client's own surface; a value the device's version does not define is `invalid_shape`.
The server (`cl-wayland-server/src/cursor-shape.lisp`) announces
`pointer-cursor-shape-changed`; the framework's `src/cursor-shape.lisp` draws the default
pictures, and the scene keeps a named-shape image beside the client's surface and the
compositor's gesture image, with the gesture override still winning.  The tablet-tool half
of the manager serves a `zwp_tablet_tool_v2` (D271): its `set_shape` is gated on the tool's
proximity serial and surface, and it withdraws any cursor surface the tool had set.  The
framework draws pointer shapes only; tablet cursor drawing remains a compositor policy.
Not every CSS name has unique art -- aliases share the nearest picture -- and a compositor
with its own theme is expected to replace the default.

**color-management-v1** (D259): a client can query an output's image description, declare
a surface's colour encoding, and ask for the preferred encoding with `surface_feedback`.
`wp_color_manager_v1` v3 is implemented in `cl-wayland-server/src/color-management.lisp`:
parametric image descriptions (named primaries and transfer functions, a pure power curve,
luminances, mastering-display metadata and CTA-861 light levels), the predefined Windows
scRGB and BT.2100 encodings, description information events, and the protocol's errors
(including graceful `failed` with `low_version` for a client that cannot express an output
description). ICC creation is refused with `unsupported_feature` because the feature is not
advertised. The surface's description and rendering intent are double-buffered and become
current at `wl_surface.commit`; description objects have copy semantics. The framework
answers the two compositor questions -- `color-output-description` and
`surface-preferred-image-description` -- and the renderer maps a differing surface encoding
into the output's through a per-item colour transform (D259).

**wlr-screencopy**: a screenshot tool asks for an output's next frame, is told the
`wl_shm` buffer shape it must allocate (`buffer`, then `buffer_done` at version 3), and one
`copy` request fills it from the compositor's presented frame.  The state machine is
`cl-wayland-server/src/wlr-screencopy.lisp`; the compositor answers two questions, both
implemented here from the target: `screencopy-output-geometry` (layout size and scale, so
the buffer is the target's device size) and `screencopy-frame-octets` (the pixels, after a
due frame is rendered).  Writing into a client's pixels is the one place this server maps a
`wl_shm` pool read-write, on demand and dropped on a resize or release.  Two limits are the
protocol's own answers rather than omissions: `copy_with_damage` reports the whole
rectangle because there is no per-manager damage log, and `overlay_cursor` cannot be
honoured in the exclusion direction because the frame is the composited frame.  A second
advertised output has no frame behind it and answers `failed`.

**xdg-activation and wlr-foreign-toplevel**: one asks the compositor to bring a window
forward, the other lets a bar see the windows and ask for things.  The activation token
is a display-wide, single-use, expiring string: a launcher makes it from an input
serial (or from nothing, for a launch), and the client to be activated redeems it.  The
taskbar's manager and handles are the protocol layer's
(`cl-wayland-server/src/foreign-toplevel.lisp`); which windows exist is this framework's,
announced on the first mapped commit and withdrawn on unmap, and the state array is
recomputed from the toplevel's slots.  `activate` reaches a compositor hook, `close`
sends `xdg_toplevel.close`, and `set_fullscreen`, `set_maximized` and `set_minimized`
go through the same hooks a client's own request uses, so a bar cannot get a different
answer from the layout than the client does.  The framework's answers are in
`headless.lisp` (`activation-requested`, `foreign-toplevel-activate-requested`,
`foreign-toplevel-outputs`): show the window, raise it with its popups, give it the
keyboard -- and, through `show-and-focus-surface`, let a compositor with a window model
put a minimized window back into its group rather than showing an unmanaged node.  The same policy is what a click now does: `on-pointer-button` raises the
window it focuses, so click-to-focus and a bar's activate agree about what "bring
forward" means.

**data-device**: sources/offers with mime types, `set_selection`/`set_primary_selection`
serial validation, DnD with `enter`/`motion`/`drop`/`leave` and cursor surfaces, and the
awkward part — offers must be created on the target client's connection, not the source's.

**decoration**: negotiate server-side vs client-side per toplevel, and if server-side, draw
borders in a scene node (not in the renderer).

**session-lock**: a privileged client asks to take the session over, and while the lock is
in force the compositor shows nothing but the client's lock surfaces.  The state machine is
`cl-wayland-server/src/session-lock.lisp`: one manager, one lock answered with exactly one
of `locked` or `finished`, and one lock surface per output, configured with the exact size
it must be.  The protocol's locked event may not be sent until a frame that hides the
unlocked session has been presented, so the compositor's decision and its frame are one
act: `session-lock-requested` returns true only after drawing that frame, and the server
then sends `locked`.  The framework's policy is `cl-compositor-framework/src/session-lock.lisp`:

- `session-lock-surface-size` answers the output's layout rectangle; there is no
  "you choose" value, which is what makes the three commit errors checkable -- a commit
  before the first ack, a null buffer, and a buffer of another size;
- the framework hides every surface that is not a lock surface by visibility, clears the
  output to opaque black, and presents the frame inside the lock request; a surface that
  maps while locked is hidden the same way;
- a lock surface is drawn through a node in the scene's overlay at the output's origin, so
  it is above every window without being in the window stack or the layer arrangement;
- the keyboard is cleared when the lock is accepted and given to the lock surface when it
  maps, through `shell-takes-keyboard-focus`; no window and no layer surface takes it while
  the session is locked;
- `unlock_and_destroy` shows the windows again, takes the lock surfaces' pictures out of the
  scene, and gives the keyboard back to the window that had it when the lock was accepted,
  if that window is still mapped; a window that closed while locked leaves it unowned.

A second client's lock request is answered `finished` while a lock is in force, and a lock
client that dies while locked leaves the session locked: the display keeps naming the dead
lock and refuses every later request, which the protocol permits and which is the only safe
default.

**The lock flow** (D174) is `src/idle.lisp` plus the policy above.  Two absolute delays are
measured from the last input: `:BLANK` turns the screen black and `:TIMEOUT` asks for a
lock.  `idle-tick` is a function of the timestamp it is given, so a test advances it without
sleeping, and the reactor timer only calls it once a second.  Blanking empties the frame's
item list: the background is painted the blank's own opaque colour, the pointer is hidden,
and a frame that follows while blank draws nothing but still releases every mapped
surface's buffer and fires its callback.  The timeout calls `request-session-lock`, whose
default explains in the log that no lock client is configured; a compositor names the
program that will hold the session.  While the session is locked the key path skips the
switcher, grabs and bindings, a press is delivered to the lock surface, the pointer is
hidden, and a drag in flight is cancelled.  An idle inhibitor keeps the session awake and
wakes a blanked screen; a locked session does not blank or ask again, and the unlock
restarts the clock.

**logind** (D175) is the session's other voice.  `src/dbus.lisp` is a D-Bus client, spoken
rather than linked: it authenticates on the system bus, calls, and reads signals, with the
wire's three sharp edges -- header fields aligned within the message, a body length with no
trailing padding, and replies matched by serial because `NameAcquired` arrives first -- held
in one place.  `src/logind.lisp` subscribes to `PrepareForSleep` and the session's `Lock`
and `Unlock`, and turns them into `prepare-for-sleep`, `logind-session-lock-requested` and
`logind-session-unlock-requested`.  The defaults log; a compositor with a lock program
answers the sleep and the lock through the idle timeout's own path, and leaves the unlock to
the lock client, because D173 makes the release the client's.  The monitor is best-effort:
no system bus and no logind session are a session with fewer signals, said once in the log,
not a failure to start.  The session is found by `XDG_SESSION_ID`, with `GetSessionByPID` as
the fallback.

**The sleep hold** (D176).  A monitor also asks logind for a *delay inhibitor* for sleep:
`Inhibit("sleep", …)` answers with a descriptor, and the machine waits while it is open.  The
descriptor is taken when the monitor opens, because a hold has to exist before the sleep
starts; `prepare-for-sleep` answers whether a frame is coming, and the lock protocol's own
moment -- the locked frame presented -- releases the hold.  A session that is already locked,
or that has no lock program, answers NIL and the sleep is not held at all; waking takes a new
descriptor for the next one.  The hold is bounded by `*sleep-inhibitor-grace-seconds*` (four
seconds, below logind's own five), so a lock client that never paints cannot keep the machine
awake.  The descriptor rides the bus as `SCM_RIGHTS` ancillary data, which is why the
handshake negotiates `NEGOTIATE_UNIX_FD`; a bus that refuses leaves the monitor without a
hold, and everything else works as it did before D176.

## 7. Declaring globals

A compositor declares what it speaks, once, and the framework derives binds, version
ranges, initial events and the protocol set to compile:

```lisp
(cf:define-compositor rattoon (cf:compositor)
  (:globals
   (wl-compositor     :version 6)
   (wl-subcompositor)
   (wl-shm            :formats '(:argb8888 :xrgb8888 :abgr8888 :xbgr8888))
   (wl-seat           :version 9)
   (wl-output         :version 4)
   (xdg-wm-base       :version 6)
   (wlr-layer-shell   :version 4)
   (idle-inhibit      :version 1)
   (presentation-time :version 3)
   (tearing-control   :version 1)
   (cursor-shape      :version 2)
   (xdg-output        :version 3)
   (fractional-scale  :version 1)
   (viewporter        :version 1)
   (wlr-screencopy    :version 3)
   (xdg-activation    :version 1)
   (wlr-foreign-toplevel :version 3)
   (ext-session-lock  :version 1)
   (xdg-decoration    :version 1)
   …))
```

Rule from the plan: a global is declared only when complete. The declaration list is also the
input to a test that asserts every declared global's requests are implemented and every
advertised version is exercised.

## 8. Utilities

| Utility | What it is |
|---|---|
| `box`, `edges` | integer rectangles and edge bitfields; no float geometry in layout |
| `region` | pixman regions, wrapped; union/intersect/subtract/translate |
| `matrix` | 3×3 affine for pixman and GL projections |
| `output-layout` | arrangement, nearest-output queries, scale-aware geometry |
| `xcursor` | theme loading (`libxcursor` via CFFI), image at scale, hotspot |
| `time` | monotonic clock in µs, vblank timestamps, deadline arithmetic |
| `log` | structured, levelled, per-object prefixes; `WAYLAND_DEBUG`-compatible mode |

## 9. What a compositor author writes

This is the sketch this document was written around, and `cl-tinywl` now exists in that shape
(D36). The real thing is `cl-tinywl/src/tinywl.lisp`; what it comes down to is a class and two
methods — the framework owns everything else:

```lisp
(defclass tinywl-compositor (cf:headless-compositor) ())

;; Placement: tinywl.c puts every window at the origin, so the stack is the layout.
(defmethod cf:on-new-toplevel ((tinywl tinywl-compositor) surface)
  (let ((node (call-next-method)))          ; the framework made the node
    (scene:set-node-position node 0 0)      ; the compositor decides where it goes
    node))

;; A press: Alt+left moves, Alt+right resizes, anything else focuses and is a click.
(defmethod cf:on-pointer-button ((tinywl tinywl-compositor) button state)
  (if (and (eq state :pressed) (member button '(:left :right)) (alt-held-p tinywl))
      (multiple-value-bind (surface) (desktop-toplevel-at tinywl (cursor-x tinywl) (cursor-y tinywl))
        (when surface
          (focus-toplevel tinywl surface)
          (begin-interactive tinywl surface (if (eq button :left) :move :resize))))
      (call-next-method)))                  ; the framework's rule, unchanged
```

Keys are a table, not a method:

```lisp
(cf:add-keybinding tinywl "Escape" (lambda () (quit tinywl))
                   :modifiers cf.input:+modifier-mod1+ :description "quit")

;; The visible switcher is one binding and no code: the overlay, the keys held down
;; and the decision on release are the framework's (D51).
(cf:add-keybinding tinywl "Tab" (lambda () (cf:start-switcher tinywl))
                   :modifiers cf.input:+modifier-mod1+ :description "switcher")
```

A compositor that wants a switcher of its own shape calls `cf:advance-switcher` from its own
policy instead of binding `start-switcher`: the state machine does not care who moves the
selection, and the overlay is drawn from the state, not from the keys.

And a session — a display of its own, in memory or as a window in another compositor:

```lisp
(tinywl:main '("--nested" "--size" "1024x768"))
```

`rattoon` adds layouts, workspaces, rules, config and control on top of the same surface
area; it does not reimplement protocol plumbing.

## 10. Extensibility model

| Need | Mechanism |
|---|---|
| React to an event | specialize a generic function (`defmethod cf:on-…`) |
| React to *every* event of a kind | `:before`/`:after` methods |
| Veto or modify an action | `:around` method + `call-next-method` |
| New surface role | subclass `cf-surface`, register the role with the shell module |
| New protocol | generate it, implement its requests on a resource subclass, declare the global |
| Per-object override | change the resource class on a global, or `change-class` a surface |
| Live behaviour change | redefine methods in the running image (safe between dispatches) |
| External control | eval channel / REPL → the same functions keybindings call |

The last two matter: because a script, a keybinding and the REPL make the same function
call, anything the compositor can do interactively is scriptable, and vice versa.

## 11. Contracts worth stating twice

1. A surface has at most one role, forever. `change-class` at role assignment, error on
   reassignment.
2. A buffer is released exactly once, after the frame that used it is presented.
3. `configure` serials are acked in order; unacked configures do not accumulate.
4. Focus changes are serial-bearing, and serials are validated before acting on client
   requests.
5. Output commits are atomic; failure leaves the previous state.
6. An output resize/mode change invalidates buffer age and forces one full repaint.
7. Client disconnect removes the client from every seat, scene node, grab and selection, in
   that order, before its resources are freed.
8. No module calls `wl_display.flush` directly; flushing is the reactor's job.

## 12. What is deliberately *not* copied from wlroots

- Opaque structs and `void *` user data → subclasses and slots.
- `wl_list` intrusive lists → Lisp sequences, with ordering explicit.
- `wl_signal`/`wl_listener` → generic functions.
- Function-pointer vtables → methods.
- Type-tagged scene nodes (`enum wlr_scene_node_type`) → classes.
- Stringly-typed configuration and `wlr_output_layout`'s global singleton → explicit
  compositor-owned objects, so two compositors (or a test and a session) can coexist in one
  image.
- `wlr_xwayland`'s XWM → an external, well-scoped process that needs two protocols we
  implement anyway (D12); rattoon owns the display lock, the X11 listening sockets, the
  on-demand satellite supervision and `DISPLAY` (D262).
