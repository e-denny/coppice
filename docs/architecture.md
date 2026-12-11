# Architecture

How the pieces fit, what owns what, and where the sharp edges are. Companion to
`PLAN.md` §3 and to `protocol-layer.md`, `memory-and-rendering.md`, `framework.md`.

---

## 1. Repository layout

```
cl-wayland-project/
├── README.md  PLAN.md  DECISIONS.md
├── docs/                        this documentation
├── protocols/                   vendored XML, pinned by commit
│   ├── wayland/                 wayland.xml (core)
│   ├── wayland-protocols/       stable/, unstable/, staging/
│   ├── wlr-protocols/           layer-shell, screencopy, foreign-toplevel, …
│   └── coppice/                 our own protocols, if any (none planned: control is Lisp, D14)
├── cl-wayland-core/
│   ├── cl-wayland-core.asd
│   └── src/  packages.lisp  ffi-util.lisp  wire.lisp  object.lisp  io.lisp
│             epoll.lisp  reactor.lisp  schema.lisp  codegen.lisp
├── cl-wayland-client/
│   ├── cl-wayland-client.asd        (also the demo system)
│   ├── src/  package.lisp  proxy.lisp  display.lisp  registry.lisp
│   │         surface.lisp  shm.lisp  seat.lisp  xdg-shell.lisp
│   └── demo/ demo-globals.lisp
├── cl-wayland-server/
│   ├── cl-wayland-server.asd        (also the demo system)
│   ├── src/  package.lisp  conditions.lisp  objects.lisp  socket.lisp
│   │         resource.lisp  messages.lisp  client.lisp  display.lisp
│   │         global.lisp  events.lisp  registry.lisp  dispatch.lisp
│   │         surface.lisp  region.lisp  xdg-shell.lisp  seat.lisp  demo.lisp
│   └── demo/ server-demo.lisp
├── cl-compositor-framework/
│   ├── cl-compositor-framework.asd
│   └── src/  package.lisp  render.lisp  render-pixman.lisp  render-gles2.lisp
│             scene.lisp  grab.lisp  keybindings.lisp  xkb.lisp  png.lisp
│             headless.lisp  nested.lisp  drm.lisp  session.lisp  vt.lisp
│             libinput.lisp  switcher.lisp  font.lisp
│       ├── backend/   (phase 3+) protocol.lisp headless.lisp nested.lisp drm.lisp
│       │              libinput.lisp multi.lisp session.lisp
│       ├── render/    protocol.lisp pixman.lisp gles2.lisp target.lisp
│       │              damage.lisp swapchain.lisp allocator.lisp dmabuf.lisp
│       ├── scene/     node.lisp tree.lisp buffer.lisp rect.lisp output.lisp
│       │              layers.lisp hit-test.lisp
│       ├── types/     compositor.lisp surface.lisp output.lisp seat.lisp
│       │              cursor.lisp xdg-shell.lisp layer-shell.lisp
│       │              data-device.lisp decoration.lisp screencopy.lisp …
│       ├── util/      box.lisp region.lisp matrix.lisp output-layout.lisp
│       │              xcursor.lisp edges.lisp time.lisp log.lisp
│       └── session/   seat.lisp vt.lisp
├── cl-wayland-asdf/              the :wayland-protocol ASDF component (build time)
├── cl-wayland-protocols/         generated metadata, one component per XML file
├── cl-tinywl/       tinywl.lisp  main.lisp
├── coppice/         package.lisp  layout.lisp  frame.lisp  workspace.lisp
│                    region.lisp  state.lisp  compositor.lisp  cursor.lisp
│                    drag.lisp  overview.lisp  config.lisp  session.lisp  main.lisp
│                    layouts/   master-stack.lisp  dwindle.lisp  floating.lisp
│                               scrolling.lisp  monocle.lisp  stacking.lisp
├── tests/           cl-wayland-tests.asd  runner.lisp  unit/  fuzz/  interop/
│                    golden/  perf/  scripts/
├── scripts/         gate.sh  gate-protocols.lisp  wayland-info-server.sh  soak.sh
│                    soak.lisp  run-tests.sh  fuzz.sh  fuzz-client.sh
│                    c-probe.sh  headless-frame.sh  headless-gate.lisp
│                    xdg-shell-gate.sh  xdg-shell-gate.lisp  seat-gate.sh
│                    seat-gate.lisp  scene-gate.sh  scene-gate.lisp  grab-gate.sh
│                    grab-gate.lisp  nested-gate.sh  nested-gate.lisp  check-loads.sh
│                    purity-check.sh  lib.sh  capture.sh  run-nested.sh  run-tty.sh
└── qlfile           local Quicklisp/qlot project set
```

One ASDF system per directory; each system declares the protocols it needs, so a build
does not compile the world.

The framework's files are flat (`render.lisp`, `render-pixman.lisp`, `render-gles2.lisp`,
`scene.lisp`, `xkb.lisp`, `png.lisp`,
`headless.lisp`) and will move into `render/`, `scene/` and `backend/` when there is more than
one of each; the module tree drawn below the core is the plan for phases 2b-5, and 2b's part of
it (damage, buffer age, scale and transforms) landed inside `render-pixman.lisp`, `scene.lisp`
and the two backends rather than as the separate `cf.render.damage` module the table in
`docs/framework.md` §1 still lists.  Phase 5a split the first of those out: `render.lisp` is
`cf.render`, the renderer interface and the regions both renderers use (D69), and the GLES2
renderer is a second implementation of it.  Phase 5d added the framework's first *protocol*
module since the server's own: `dmabuf.lisp` is `cf.dmabuf`, `zwp_linux_dmabuf_v1`'s global,
params state machine and `wl_buffer`s (D77), while the renderer's half of an import lives on
the buffer (`cf.render`'s `dmabuf-buffer` and its per-renderer `EGLImage`) rather than in a
module of its own.

What is built, so a reader can tell the shape from the plan: the core (`wayland.wire`,
`wayland.ffi`, `wayland.object`, `wayland.io`, `wayland.reactor`, `wayland.protocol`,
`wayland.codegen`), the ASDF component, `wayland.client` — connect, proxies and ids,
`get_registry`, `bind`, `sync` roundtrip, hooks and generic-function event dispatch, plus
`demo-globals` — and `wayland.server` in its phase-1 form: socket and lock, accept with
`SO_PEERCRED`, object tables and both id ranges, globals and `bind`, `sync` and callbacks,
the error policy, flush batching with backpressure, and teardown, plus a demo server that
`wayland-info` can talk to. In phase 2a the server gained `wl_shm` (pools, buffers, formats,
validation, the pool/buffer lifetime rule) and the `wl_compositor`/`wl_surface` state machine
(attach, damage, frame, commit, destroy, regions stored and ignored), and the framework gained
its first code: a pixman renderer, a headless compositor that draws committed surfaces into an
in-memory target, `read-pixels`/`frame-pixel`, and a PNG writer. Phase 3a added `xdg-shell` v1
(`xdg_wm_base`, `xdg_surface`, `xdg_toplevel`) and the three `wl_surface` commit hooks a shell
role needs, so a real client can open a window. Phase 3b added `wl_seat` v4 with `wl_pointer`
and `wl_keyboard`, a generated keymap (`cf.input`), explicit focus with `set_activated` on
focus change, `wl_region` with real set arithmetic, `wl_compositor` v3, `wl_shm_pool.resize`,
and end-of-cycle flushing -- so a real client can be typed and clicked at. Phase 3c added
`cf.scene` v0 -- buffer, rect and image nodes, positions in parent space, stacking by placement
order, a front-to-back hit test that honours input regions, a cascade placement policy behind
`cf:on-new-toplevel`, and a cursor composited last -- so two windows can be placed, hovered and
clicked. Phase 3d added `cf.grab` (move and resize grabs that end exactly once, started from a
serial the display issued and the shell validated) and `cf.keybindings` (a table consulted
before the focused client, with Alt+Esc and Alt+F1 by default), so a window can be moved,
resized and cycled. Phase 3e completed the client library (surfaces and regions, shm pools,
buffers and descriptor sending, seat devices, the xdg-shell toplevel handshake) and added
`cf.backend.nested`: a headless compositor whose frame goes into a parent compositor's shm
buffer and whose input devices are the parent's seat, with two function slots
(`frame-preparer`/`frame-presenter`) as the whole backend seam. Two sockets, one image, a real
client inside the nested session -- clause 15. Phase 4a added `cf.backend.drm` v0: libdrm
through CFFI for resources, connectors, encoders and CRTCs, mode choice, and dumb buffers that
map and compose with the pixman target (D54). It stops at DRM master on purpose -- `SETCRTC`
and `PAGE_FLIP` are phase 4b, because they take the display from whoever has it -- so the
hardware path can be gated while a session is in use. Phase 4b added that half (D55): master,
`SETCRTC`, page flips with the kernel's completion read as an event stream, and a `drm-scanout`
that owns the debt -- the CRTC's framebuffer, mode and connectors, restored on close. It is
verified against vkms, the kernel's virtual KMS, so a real driver and real flips are exercised
with no display attached; a card another client holds answers `EBUSY` and is left alone.
Phase 4c added the input half (D56): `cf.session` wraps libseat as an availability machine --
enable/disable callbacks, devices closed before the disable is acknowledged, a VT switch asked
for rather than taken -- and `cf.backend.libinput` decodes one flat event stream into the seat
calls phase 3 already had: evdev codes named through `cf.input`'s table, pointer deltas
accumulated and clamped into the output, named buttons, scroll values, devices tracked by
sysname. Access is the `input` group rather than a seat protocol (D56): nothing is grabbed and
the session keeps its keyboard, and the gate proves the device path while a live compositor
holds the session. Phase 4d starts with the keymap (D57): `cf.input` is now libxkbcommon -- the keymap
compiled from the session's rules and serialized for clients, names and keycodes answered by the
keymap (keysyms indexed rather than names, so case and shifted keysyms work), modifier masks read
from it and checked against the binding constants at load, and an `xkb_state` behind the
modifiers a client is told about, so Caps Lock is the compatibility rules' business rather than a
special case. The scanout frame followed (D58): the scene drawn into the card's own buffer at the
driver's pitch, cursor last until a cursor plane took it over (D83). **4d-3** closed the build
(D59): `cf.backend.vt` takes the card the way a VT requires -- `libseat` opens it, the compositor
adopts the descriptor without opening the path, and every disable gives the screen and the
descriptor back while every enable reprograms the screen it remembered -- and `cl-tinywl --drm`
is a compositor on a VT with that output behind its frame hooks. The console run then happened
(D60): the card came through logind, `SET MASTER` was refused and the mode was set anyway, a frame
was retired by the kernel, the CRTC was restored, and the compositor took the screen back after a
VT switch -- so master is best effort and the CRTC is the judge, and the VT keys are the
compositor's because libinput holds the keyboard. Of phase 4's exit gate, items 1 (TTY session) and
2 (VT round trip: three switch cycles with a client animating, flat descriptors and no lost
frame, D92) are walked; hotplug is walked (D62: the cable is polled, an unplug gives
the screen back while keeping the card, and a replug programs it again -- several cycles on
2026-11-27), suspend/resume is walked (D63: the sleep is read from the two clocks, the
frame after it is full, and the CRTC is reprogrammed if the kernel did not keep it -- several
suspends on 2026-11-27, fully redrawn each return), and the soak was the last item, measured at 4 h 27 min (D88). `coppice` and a nested window on a foreign compositor are still
their plan.

Phase 5's screen is atomic, and the pointer is on a plane. `cf.backend.drm` programs a mode as
one tested atomic commit (D83) and flips by changing one property; on `card1` the modeset only
started being accepted once it named the CRTC the connector's encoder is already bound to
instead of an idle one (D104). The cursor plane took four `TEST_ONLY` probes to understand
(D106-D110): the card takes a picture of 64x64 up to 256x256 and scales, so the framework now
shows its buffer **whole** at its own size, with the pointer's image in the corner and the rest
transparent, and declines -- answers `:scene` -- when the pointer would need a scale the buffer
does not already carry (D112). Measured: `cursor=plane` on every frame of a run with a GPU
client on screen (D114). What that buys the architecture is the same rule every other plane
already obeyed: the buffer is the picture, and a plane is never asked to cut a piece out of
one. `xdg_toplevel.set_fullscreen` now configures the window at the output's layout size and
the compositor places it at the origin (D115), which makes direct scanout -- the other half of
5g -- reachable: one opaque dma-buf client buffer covering the screen goes straight to the
plane, and anything else (a popup, a second window, a scaled pointer) composites.  The first
walk on card1 showed the configure and the coverage landing and `direct=` still zero, because
the client was a shared-memory one (D116) and the card was never asked -- and the dma-buf client
that replaced it allocated a modifier the plane cannot scan, because the feedback we published
was what the *renderer* can import, not what the screen can show (D117).  The dmabuf global now
offers the primary plane's own table, intersected with the renderer's list (D118), so a client
chooses from layouts that can go straight to the plane.  The refusal is a log line naming the
clause it failed, and the only claim left for the card to make is that it accepts the commit.

## 2. Packages

| Package | Nickname | Contents |
|---|---|---|
| `wayland.wire` | — | buffers, message codec, fd queue (pure: no sockets) |
| `wayland.ffi` | — | libc: socket pairs, `sendmsg`/`recvmsg` with `SCM_RIGHTS`, errno, `FD_CLOEXEC` |
| `wayland.io` | — | transport: flush an out buffer with its descriptors, pump a socket into whole messages |
| `wayland.protocol` | — | XML reader, schema objects (interfaces, messages, args, enums), signatures, interface registry, `define-*` forms |
| `wayland.codegen` | — | schema → Lisp source, one package per protocol |
| `wayland.asdf` | — | the `:wayland-protocol` component type (build time only) |
| `wayland.object` | — | object tables and the two id namespaces, shared by both ends (D19); destruction stays in each dispatch layer |
| `wayland.reactor` | — | epoll sources (level-triggered), timers, idles, posted commands, signalfd; `epoll.lisp` holds the packed-event syscall wrapper |
| `wayland.client` | `wl.client` | display, proxies, client ids, registry, roundtrip, event dispatch; since 3e: surfaces/regions/buffers, shm pools with descriptor sending, seat devices, xdg-shell toplevels; since 5d: `zwp_linux_dmabuf_v1` params and planes (D77) |
| `wayland.server` | `wl.server` | display, globals, resources, clients |
| `cl-compositor-framework` | `cf` | framework, one sub-package per module (`cf.backend`, `cf.scene`, …) |
| `tinywl` | — | the tutorial compositor |
| `coppice` | `coppice` | the daily-driver compositor: outputs, workspaces, layouts and the control surface |

Generated protocol symbols (`wl-surface`, `xdg-toplevel`, `+wl-surface-error-invalid-scale+`,
`wl-surface.attach`) live in a package named after the protocol (`WAYLAND`, `XDG-SHELL`),
created by the generated file, re-exported by the system that implements it.  Generated
sources are written to the ASDF output cache, never next to the XML. No package ever shadows a protocol name with a framework name:
framework objects carry their own prefix (`cf-surface`, `cf-output`).

Mermaid diagrams of the core's classes, id namespaces, message path and
schema/codegen relationships are in
[`core-object-model.md`](core-object-model.md).

## 3. Two kinds of object

This is the central design decision (D7), so it is worth being precise.

**Protocol objects** are generated classes, one per interface, holding exactly the state
the protocol defines:

```lisp
(defclass wl-surface (wl-resource)
  ((pending :initform (make-surface-state) :accessor pending)
   (current :initform (make-surface-state) :accessor current)
   (role     :initform nil :accessor role)
   (buffer-scale :initform 1 :accessor buffer-scale)
   ...))
```

**Framework objects** subclass them and add what the compositor needs to know:

```lisp
(defclass cf-surface (wl-surface)
  ((texture :initform nil :accessor texture)
   (mapped-p :initform nil :accessor mapped-p)
   (outputs  :initform ()  :accessor outputs)     ; which outputs it damaged
   (scene-node :initform nil :accessor scene-node)
   (frame-callbacks :initform '() :accessor frame-callbacks)))
```

When a client binds `wl_compositor` and calls `create_surface`, the server instantiates the
*resource class configured on the global* — `cf-surface` here, `wl-surface` in a transport-
only server. No vtable, no `void *impl`, no `wl_resource_set_implementation`. Overriding
behaviour for one surface is a class or a method, not a struct copy:

```lisp
(defclass my-video-surface (cf-surface) ((always-on-top :initform t)))
```

Roles are mixins rather than a `union` in `wlr_surface`:

```lisp
(defclass cf-toplevel (cf-surface) ((title ...) (app-id ...) (states ...)))
(defclass cf-popup    (cf-surface) ((parent ...) (positioner ...) (grab ...)))
(defclass cf-subsurface (cf-surface) ((parent ...) (synchronized-p ...) (sublayer ...)))
```

A role change (xdg-surface → toplevel) was planned as a class change (`change-class`), which
preserves the object identity that the client's object id refers to; in C, that same transition
is the source of a whole category of "role not yet set" crashes. Phase 3a did something
simpler and less clever (D26): the role is its own *resource* — `xdg_surface` owns the
configure handshake, `xdg_toplevel` owns the window state — and the `wl_surface` holds one link
(`surface-shell-surface`) that the commit path consults through three generic hooks with
do-nothing defaults. The `wl_surface` object never changes class, the client's id never moves,
and a bare surface (every phase-2a client) runs none of the role code. `change-class` stays on
the shelf until two roles genuinely share a class hierarchy worth changing into.

## 4. Dispatch

Three layers, from cheapest to most flexible:

1. **Opcode table** per interface class: a simple-vector of `(function . info)` built at
   class-finalization time. The decoder pulls `(object-id, opcode, args)` off the wire and
   jumps straight to the function.
2. **Generated handler functions**: `(defun wl-surface-attach (resource buffer x y) …)` with
   typed, declared arguments — no keyword parsing, no `apply`, no per-message consing.
3. **Generic functions** for extension: `cf:surface-committed`, `cf:on-new-toplevel`,
   `cf:on-key`. These are called *by* the generated handlers and are where user code and
   per-role mixins attach.

Hot path (pointer motion, key events, commits, frame callbacks) uses (1)+(2) only. Cold
paths (registry binds, output configuration, DnD) may use (3) freely.

Phase 1 dispatches through the generated generic function directly: look up the request by
opcode, decode the arguments, check that a method applies, apply it. That is layer 3's
mechanism on every message, which is fine at this phase's message volume (registry, bind,
sync and a handful of events) and is the honest starting point — the opcode table and typed
handler functions are phase-2 optimisations, to be added when there is a pointer-motion path
to measure. Both ends use the same shape, so a compositor's request method and a client's
event method are the same kind of thing.

Unknown opcode, opcode above the negotiated version, or a wrong argument count is a
protocol error, not a Lisp error.

## 5. Threading

```
┌──────────────────────── main thread ────────────────────────┐
│ reactor: epoll_wait → dispatch → flush → idle → timers      │
│ owns: display, clients, resources, scene, renderer, backends│
└───────────────────────────────▲─────────────────────────────┘
                                │ command queue (mutex) + eventfd wakeup
        ┌───────────────────────┴───────────────────┐
        │ control channel    │ child reaper        │  (any number)
        │ eval socket        │ waitpid loop        │
        └─────────────────────┴─────────────────────┘
```

Rules:

- Only the main thread touches protocol objects, the scene, or backends.
- Other threads submit closures with `(cf:enqueue (lambda () …))`; they run at the top of
  the next dispatch cycle, i.e. between messages, never inside one.
- `SIGCHLD` is handled via `signalfd` in the reactor; `waitpid(-1, WNOHANG)` in a loop.
- No thread is ever joined from the main loop; shutdown posts a stop command and drains.
- Rendering is synchronous with the main loop in phases 2-6. A dedicated render thread is
  explicitly *out of scope* until there is a measured reason (deferred decision).

## 6. Conditions and the debugger

Client-caused failures must never stop the compositor, and never open a debugger:

| Condition | Cause | Policy |
|---|---|---|
| `wl-protocol-error` | malformed message, bad id, version violation, invalid state | send `wl_display.error(object, code, text)`, flush, disconnect, log at `:warn` |
| `wl-connection-error` | EOF, EPIPE, ECONNRESET, failed fd transfer | drop the client, clean up resources, log at `:info` |
| `wl-resource-error` | invalid request for a resource's role/state | same as `wl-protocol-error` with a specific code |
| `cf-internal-error` | bug in our code | log full backtrace + display state dump; continue if the invariant permits, else clean shutdown with state written to disk |

Implemented with `handler-bind` around `dispatch-message` (so the stack is still available
for logging, and no unwinding crosses live protocol state) and `handler-case` at the reactor
boundary. `*debug-on-error*` defaults to `nil` in the dumped binary and `t` in the REPL.

Interactivity is preserved differently: attaching a REPL does **not** interrupt the main
thread. `(coppice:defer (lambda () …))` enqueues work; `(coppice:inspect-surface id)` reads a
consistent snapshot. A watchdog timer logs when a dispatch takes longer than 50 ms, which
is the diagnostic you actually want when a client "hangs".

## 7. Lifecycle and the GC

- **Protocol objects are not GC-managed.** They are reachable from the client's object
  table; destruction is explicit and reference-counted by the protocol, not by Lisp.
- **Foreign memory is never GC-managed.** mmap'd pools, dumb buffers, keymaps, textures:
  each has an owner object with an explicit `release`, plus a *safety-net* finalizer that
  logs loudly when it fires (because that means a leak path exists).
- `finalize` is used only as a leak detector, never for correctness: SBCL finalizers run on
  an arbitrary thread at an arbitrary time, which is exactly wrong for fds and GL objects.
- Client disconnect is a single code path: `(teardown-client client)`, idempotent, used by
  EOF, protocol error, and shutdown. It is the only thing allowed to free per-client state.
- `wl_display` shutdown order: stop accepting → disconnect clients → destroy globals →
  close backend → unmap all pools → release session → close sockets.

## 8. Hot reload

The point of writing this in Lisp. Constraints:

- Redefining a *method* or a *function* is always safe between dispatches.
- Redefining a *class* is safe only if the instance layout is compatible; SBCL will update
  instances lazily via `update-instance-for-redefined-class`. Convention: framework classes
  keep new slots at the end, with initforms, and protocol-generated classes are never
  redefined at runtime.
- Adding a global (protocol) at runtime is supported — `(cf:enable-protocol 'cf:layer-shell)`
  — and must send `wl_registry.global` to every client.
- Changing a backend's configuration (mode, scale, layout) goes through the same commit path
  as a normal reconfigure, so a bad reload cannot leave a half-applied output state.
- The config is Lisp and is evaluated between dispatches, like `init.el`: its setters change
  the running compositor, it defines functions in `coppice-user`, loads plugins into one
  package each, adds hooks, advises named functions and may redefine existing ones.  Call
  sites are symbol calls, so a redefinition is visible on the next event (D141, D222,
  docs/config-and-control.md §5.5).
- Reload resets what the previous file installed and evaluates the new file into the same
  image.  A form that signals stops the load, with the earlier forms' changes in force; code
  is re-evaluated, so a definition the new file no longer contains stays until restart.  A
  package swap would break the closures and bindings that captured the old definitions,
  which is a rollback that does not roll back.

## 9. Dependencies

| Dependency | Why | Notes |
|---|---|---|
| `cffi`, `cffi-grovel` | FFI to kernel/driver APIs | grovel extracts ioctl numbers and struct layouts from headers at build time |
| `alexandria` | the usual | |
| `closer-mop` | metaclass work in the codegen | |
| `plump` | XML parsing of protocol files | build time only |
| `static-vectors` | pinned, GC-safe byte vectors | optional; `sb-posix:mmap` covers most needs |
| `bordeaux-threads` | not used initially | revisit if threads spread |

`cl-compositor-framework` depends on `cl-wayland-client` since phase 3e: the nested backend is
a client of another compositor, and using the same client library our tests use is the point
(two directions of one protocol implementation, not two implementations).

Explicitly *not* dependencies: anything that wraps `libwayland`, any compositor toolkit,
any GUI framework, any JSON library or IPC framework (there is no IPC layer to feed — D14).

## 10. Naming conventions

- Protocol types: `wl-surface`, `xdg-toplevel`, `zwp-linux-dmabuf-v1` (interface name,
  lispified).
- Opcode constants: `+wl-surface.attach+`; enum values: `:buffer`, `:axis-vertical`.
- Request functions: `wl-surface.attach` (client side sends, server side handles).
- Events: keyword `:configure`, dispatched through `on-configure` generic functions.
- Framework: `cf-surface`, `cf-output`, `cf:render-frame`.
- Compositor policy: `coppice:master-count`, `coppice:switch-workspace`, `coppice:layout-rectangles`.
- Predicates end in `-p`; `p`/`mapped-p` written out (`mapped-p`, not `mapped?`).

## 11. What is deliberately absent

| wlroots/libwayland concept | Why we do not have it |
|---|---|
| `struct wl_interface` + signature strings at runtime | schema is compiled into classes and tables; signature strings kept only for debug/parity dumps |
| `wl_list` intrusive lists | ordinary Lisp lists/vectors; ordering is explicit in the container |
| `wl_signal` + `wl_listener` | generic functions with `:before`/`:after`, `call-next-method` |
| implementation vtables | CLOS methods |
| `wl_resource_set_user_data` | slots on the subclass |
| `wlr_scene_node` opaque handles | classes you can subclass and inspect |
| a C ABI | not a goal; the API is Lisp-shaped (keyword args, conditions, multiple values) |
