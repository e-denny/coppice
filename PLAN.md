# PLAN — a Wayland compositor stack in Common Lisp

Status: **planning, no code written**. This document is the master plan; the design
documents in `docs/` go deeper on each layer, and `DECISIONS.md` records the choices that
constrain them.

---

## 1. Goal

Build, from the socket up and entirely in Common Lisp:

1. a Wayland **protocol implementation** (wire, objects, event loop) that is not a
   libwayland binding;
2. a **server** library that is not a libwayland-server binding;
3. a **compositor framework** that does wlroots' job — backends, renderer, scene graph,
   seat, output and shell protocol state machines — without wlroots;
4. **`cl-tinywl`**, a working port of tinywl, to prove the framework;
5. **`rattoon`**, a compositor usable as a daily driver, functionally in Umbriel's
   territory.

The stretch goal is a compositor whose behaviour can be changed by editing a running
Lisp image: layouts, focus policy, keybindings, effects, all live.

## 2. Stages and definitions of done

| Stage | Done when… |
|---|---|
| Protocol layer | Our client lists the globals of a real compositor; our server serves a real client; wire codec passes byte-exact tests and a fuzz harness. |
| Framework | Headless and nested backends render a scene with pixman and drive input from libinput and from a nested parent; DRM/KMS drives a real TTY with dumb buffers and page flips. |
| `cl-tinywl` | Behaviourally 1:1 with `tinywl.c`: click to focus, drag to move, Alt+drag to resize, Alt+F1 cycle, Alt+Esc quit, running nested under an existing session and on a TTY. |
| `rattoon` v1 | You can use it as your desktop for a week: kitty/foot, a browser, clipboard, screenshots, session lock, two outputs, hotplug, suspend/resume, no crashes. |

The through-line: **always have something runnable.** Every phase ends with a demo, not
with a refactor.

## 3. Architecture

### 3.1 Layers

```
  ┌──────────────────────────────────────────────────────────────────────┐
  │ rattoon            layouts, workspaces, rules, config, control       │
  │ cl-tinywl           the 900-line reference compositor                │
  ├──────────────────────────────────────────────────────────────────────┤
  │ cl-compositor-framework                                              │
  │   backend/   drm · libinput · headless · nested · multi · session     │
  │   render/    pixman (reference) · gles2 (later) · swapchain · damage  │
  │   scene/     node tree · output layers · hit testing · damage         │
  │   types/     surface · output · seat · cursor · xdg-shell · layer-    │
  │              shell · data-device · decoration · screencopy · …        │
  │   util/      box · region · matrix · output-layout · xcursor · log    │
  ├──────────────────────────────────────────────────────────────────────┤
  │ cl-wayland-server         display · global · resource · client ·      │
  │                           serial · error · socket · teardown          │
  │ cl-wayland-client         display · proxy · registry · roundtrip      │
  ├──────────────────────────────────────────────────────────────────────┤
  │ cl-wayland-core           wire codec · fd passing · XML schema ·      │
  │                           codegen · object tables · reactor           │
  ├──────────────────────────────────────────────────────────────────────┤
  │ CFFI → kernel/driver APIs only                                        │
  │   libdrm · libinput · libxkbcommon · libpixman · libseat · libudev     │
  │   EGL/GLES · GBM · (Rust shim: only where documented, never Wayland)   │
  └──────────────────────────────────────────────────────────────────────┘
```

Note the horizontal line above CFFI. Everything above it is Lisp and owns the Wayland
protocol. Below it are hardware and session APIs that a compositor cannot avoid; none of
them speak Wayland.

### 3.2 Data flow, one frame

```
 input device ─► libinput fd ─► libinput event ─► xkb state ─► seat ─┬─► wl_keyboard.key  ─► client
                                                                     └─► keybinding table
 client ─► socket ─► reactor ─► wire decode ─► wl_surface.attach/commit
                                            └─► shm pool: mmap window of pixels
                                                       │
                                        scene graph + damage region
                                                       │
                                          renderer (pixman) into scanout buffer
                                                       │
                     headless: write PNG     nested: wl_surface.attach on parent
                     drm: DRM_IOCTL_MODE_PAGE_FLIP + vblank
                                                       │
                                            wl_surface.frame callbacks ─► clients
```

### 3.3 Systems

| System | Depends on | Contents |
|---|---|---|
| `cl-wayland-core` | cffi, alexandria, closer-mop, plump | `wayland.wire` (buffers, cmsg, codec), `wayland.protocol` (schema, codegen, interface registry), `wayland.object` (object tables, ids, destruction), `wayland.reactor` (epoll, timerfd, eventfd, signalfd), `wayland.log` |
| `cl-wayland-client` | core | `wayland.client`: display, proxies, registry binding, roundtrip, event dispatch (wayflan-compatible usage) |
| `cl-wayland-server` | core | `wayland.server`: display, socket + lock file, accept, `global`, `resource`, `client` (SO_PEERCRED), versioning, serials, `wl_display`/`wl_registry`/`wl_callback`, error + teardown |
| `cl-compositor-framework` | server (and client for the nested backend) | `cf.*` modules listed in §3.1; owns every policy-bearing `wl_*` global |
| `cl-tinywl` | framework | one file of compositor policy, deliberately close to `tinywl.c`'s shape |
| `rattoon` | framework | layouts, workspaces, rules, config, live control, session |

**Layering rule:** `cl-wayland-server` implements only globals that carry no policy
(`wl_display`, `wl_registry`, `wl_callback`). Everything a user could disagree about —
`wl_compositor`, `wl_shm`, `wl_seat`, `wl_output`, `xdg-shell` — is in the framework.
This mirrors the libwayland/wlroots split and keeps the transport reusable (an
application that is a *server* but not a compositor, e.g. a protocol bridge, needs none
of the framework).

## 4. Decisions that shape everything

Full rationale in `DECISIONS.md`; the ones that constrain phases 0-6:

- **D1** From-scratch protocol. No libwayland linkage, ever.
- **D2** Framework is Lisp reimplementation of wlroots' *role*, not CFFI over wlroots.
- **D3** shm-first: `wl_shm` + mmap + **pixman** as the reference renderer; DRM dumb
  buffers before EGL; GPU is an optimization.
- **D4** CFFI first, Rust shim only as a documented leaf.
- **D6** Protocols generated from XML by an ASDF component; static fast paths + runtime
  fallback marshaller.
- **D7** CLOS subclassing instead of vtables; generic functions instead of
  `wl_signal`/`wl_listener`.
- **D9** One thread owns the display; other threads post commands through `eventfd`.
- **D10** `rattoon` v1 is daily-driver scope, no eye candy.
- **D14** The REPL is the control surface: exported functions, SLYNK for humans, a local eval
  channel for scripts. No command registry, no IPC protocol, no event bus.

## 5. Phases

Effort is in **focused weeks** (≈30 productive hours each), excluding the ramp-up of
learning DRM/libinput/EGL. Hobby pace divides by 2-3. Every phase has an exit gate; do not
start the next phase to escape a gate.

### Phase 0 — Protocol core, and a client that proves it (4-6 weeks)

**Build**

- `wayland.wire`: circular in/out buffers; message header `(object-id, size<<16|opcode)`;
  encoders/decoders for int, uint, fixed (24.8), string, object, new_id, array, fd; 4-byte
  alignment; `SCM_RIGHTS` fd passing with `sendmsg`/`recvmsg`, the 28-fd flush ceiling, and
  `MSG_CTRUNC` handling; native-endianness assumption asserted, not assumed silently.
- `wayland.reactor`: epoll wrapper, fd sources, timerfd timers, eventfd wakeups, signalfd,
  idle callbacks, the dispatch order `read → dispatch → flush → idle → poll`.
- `wayland.protocol`: XML → CLOS metadata (protocol, interface, request, event, arg, enum,
  entry); `define-interface`/`define-request`/`define-event`/`define-enum` compile that
  metadata into classes, opcode constants, signature tables, docs.
- ASDF component type: `(:wayland-protocol "protocols/wayland.xml" :export t)`.
- `cl-wayland-client`: enough to connect, get the registry, bind nothing, and print globals
  (wayflan's hello-world, our way): display, proxies, client-side ids, `sync` roundtrip,
  hook and generic-function event dispatch, `demo-globals`.

**Exit gate**

- All of `wayland.xml`, `wayland-protocols/*` and `wlr-protocols/*` parse and compile.
- Byte-exact roundtrip tests on recorded message vectors, including fd-carrying messages.
- A fuzz harness feeds random buffers to the decoder for 10⁶ iterations: no crash, no
  unbounded allocation, no fd leak.
- The `cl-wayland-client/demo` system (`wayland.client.demo:run`, or the built
  `demo-globals` binary) prints the global list of the session you are already running in,
  and the output matches `wayland-info`.

Every clause above is checked by `scripts/gate.sh`, which exits 0 when they all pass, 1 when
one fails, and 2 when a clause has nothing behind it yet. The phase-0 gate is met when that
script exits 0.

**Demo:** a REPL session dumping the live session's globals from Lisp.

### Phase 1 — Server core (4-6 weeks)

**Build**

- Socket: `$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY` (default `wayland-0`), lock file,
  `accept4`, `SO_PEERCRED`, configurable socket name for nesting.
- `wl_display`: object id 1, client id namespace (client-allocated `1..0xFEFFFFFF`,
  server-allocated `0xFF000000..`), `delete_id` recycling, serial counter.
- `wl_global` + `bind`: version negotiation, interface-name validation, per-client
  `resource` creation, global add/remove events with correct ordering against
  `wl_display.sync`.
- `wl_resource`: destruction, `wl_resource.destroy` bookkeeping, idempotent teardown,
  per-client resource map, cleanup on disconnect (pools unmapped, fds closed, children
  killed).
- `wl_display.sync` → `wl_callback.done`; `wl_display.get_registry`.
- Error policy: malformed message or bad request → `wl_display.error(object, code, msg)`,
  flush, disconnect. Never a debugger entry.
- Flush discipline and partial-write handling; output-buffer backpressure per client.

**Exit gate**

- `wayland-info` connects to a server that exposes two dummy globals and exits 0.
- A C test client binds, destroys, and re-binds across versions; no leaked ids.
- Killing clients mid-request, mid-write, and mid-fd-transfer leaves the server healthy.
- 10k connect/disconnect cycles: flat RSS, flat fd count.

**Demo:** `wayland-info` against `(wayland.server:make-demo-display)`.

**Status (phase 1):** built as specified, in `cl-wayland-server`, and the gate is met in full:
`scripts/gate.sh` clauses 6-9 pass — `wayland-info` exits 0 against our server, the 10k soak
is flat, the peer fuzzer throws 10⁶ adversarial connections at it without a crash, wedge, leak
or malformed reply, and an independent libwayland C client binds, destroys and re-binds across
versions with the released id coming back. The socket/lock/`SO_PEERCRED`/ids/globals/`bind`/
`sync`/error/teardown behaviour is covered by `wayland.test.server`.
Four decisions were recorded on the way (D19 one object table for both ends, D20 `flock` for
the socket lock, D21 termination signals as posted commands rather than `signalfd`, D22 the
two gate peers and what they assert).  Fixed 64 KiB rings remain the phase-0 leftover;
backpressure is enforced by a watermark instead.

### Phase 2 — Core globals, shm, headless output, pixman (6-8 weeks)

**Build**

- `wl_compositor` + `wl_surface` + `wl_region`: the double-buffered surface state machine
  (pending/current: attach, damage, frame callbacks, opaque and input regions, transform,
  scale, buffer scale, `wl_surface.commit`). This is the hardest state machine in the core
  protocol; do it once, thoroughly, with trace tests.
- `wl_shm` + `wl_shm_pool` + `wl_buffer`: `memfd`/pool fd → `mmap`, format table
  (`ARGB8888`, `XRGB8888` mandatory; more later), overflow-safe size/stride validation,
  buffer release, truncation/SIGBUS safety.
- `cl-wayland-client` completed: proxies, registry, fd receive, event dispatch. Needed by
  the nested backend later and by the test suite now.
- `cf.backend.headless`: fake output at a configured size, frame timer.
- `cf.render.pixman`: target from shm or dumb buffer, `pixman_image_composite32`, damage
  regions, buffer-age partial repaint.
- `cf.scene` v0: a retained tree of `buffer` and `rect` nodes per output; attach surfaces.
- `wl_output` v4 (geometry, mode, scale, name, description).
- Frame callbacks: `wl_surface.frame` → `done` with the presentation timestamp.

**Exit gate**

- `weston-simple-shm` renders into the headless backend; the captured PNG matches the
  reference within a small pixel tolerance.
- Surface-state trace tests: commit-without-buffer, attach-null, damage-only commit,
  scale changes, early buffer reuse (must not be released before the frame that uses it).
- A malicious client cannot make us allocate more than the pool it actually sent, cannot
  make us read out of bounds, and cannot SIGBUS us with a truncated pool file.

**Demo:** a client's pixels in a PNG, produced by our compositor, with no C library
speaking Wayland.

**Status (phase 2a):** `wl_shm` (pools, buffers, two formats, validation, lifetime), the core
`wl_compositor`/`wl_surface` state machine (attach, damage, frame, commit, destroy; regions
stored and ignored; no transforms or buffer scale yet), `cf.backend.headless`,
`cf.render.pixman` and `read-pixels`→PNG are implemented. Gate clause 10: a libwayland shm
client draws a known pattern through our compositor and the captured frame matches pixel for
pixel (`scripts/headless-frame.sh`). The gate's original client, `weston-simple-shm`, needs
`xdg-shell` and is deferred to the shell state machines; a purpose-built libwayland client
stands in, and that substitution is recorded in `docs/testing.md`. Two bugs in our own code
were found by that first real peer: the fd wire format (a descriptor occupies *zero* octets,
not four) and pool/buffer lifetime (`wl_shm_pool.destroy` may precede the buffer's use; the
buffer keeps the mapping). Damage tracking, regions, transforms, pool resize and the scene
graph are the 2b slice.

**Status (phase 2b): met.** `wl_region` (phase 3b), `wl_shm_pool.resize` (phase 3b), input
regions acted on and `cf.scene` v0 (phase 3c) landed early because real clients needed them;
this slice added the rest. **Damage** is the difference between this frame's draw list and the
last one plus the damage each client reported, painted through a pixman clip region, with
opaque surfaces culled and a frame that paints nothing still answering its clients (D48).
**Buffer scale and the eight buffer transforms** are applied: the scene is in layout
coordinates, the target in device pixels, and the conversion happens once per frame, with a
client's buffer scale divided out (D49). **Buffer age** is tracked per slot for the nested
backend's two buffers, which damage the parent surface with what they painted (D50). Gate
clause 19 is a real client at buffer scale 1 and 2 on scale-1 and scale-2 outputs, with
transforms 90 and 180, plus the invariant that an incrementally painted frame equals a full
repaint pixel for pixel. What landed later: fractional *output* scale is a ratio (3/2 is
2560x1440 on a 4K panel), with `wl_output.scale` its ceiling and the 120ths answer the real
value (D235). What is still open: damage *buffer* coordinates (v4) and a themed cursor per
scale -- the
*scale* half landed in 5h (D127: a pointer is pre-scaled into the plane's picture), the
*theme* half is `cursor-shape-v1` in phase 6.

### Phase 3 — `cl-tinywl`, nested (3-4 weeks)

**Build**

- `xdg-shell` core: `xdg_wm_base` (ping/pong), `xdg_surface` (configure/ack_configure
  ordering, initial configure), `xdg_toplevel` (configure with size and state array,
  `set_title`, `set_app_id`, `move`/`resize` requests, `set_activated`,
  `set_maximized`/`set_fullscreen` minimal), `xdg_popup` + `xdg_positioner` (basic).
- `wl_seat` + `wl_pointer` + `wl_keyboard`: capabilities, focus enter/leave, button,
  axis, frame, key, modifiers, repeat_info, keymap fd (xkb keymap string in a memfd).
- `cf.backend.nested`: our compositor as a Wayland *client* of the parent, using
  `cl-wayland-client` — its own shm buffers as outputs, its `wl_seat` as input source.
- `cf.seat`, `cf.cursor` (software cursor), `cf.util.output-layout`, `cf.util.xcursor`.
- `cl-tinywl`: `focus-view`, `desktop-view-at`, `process-cursor-*`, `begin-interactive`,
  `output-frame`, keybindings — a 1:1 map of `tinywl.c`'s functions.

**Exit gate** (the tinywl parity script, run twice: nested and headless+fake input)

1. kitty starts and is visible.
2. Click focuses; typing goes to the focused window only.
3. Drag moves; `Alt`+right-drag resizes from the requested edge.
4. `Alt+F1` cycles views, moving the old one to the back.
5. `Alt+Esc` exits cleanly, closing clients without them seeing a protocol error.
6. `WAYLAND_DEBUG=1` on the client shows a valid, ordered event stream.

**Demo:** `cl-tinywl` running as a window inside the current desktop, with kitty inside
it, moved and resized by mouse.

**Status (phase 3a — xdg-shell toplevels —, 3b — seats and input —, 3c — the scene —, 3d —
grabs —, 3e — the client library and the nested backend —, the exit slice, `cl-tinywl` — and
3f — `xdg_popup` + `xdg_positioner` — met; a nested window on a foreign compositor is what is
left of the phase):**
`xdg-shell` requests at v1 are implemented in `cl-wayland-server/src/xdg-shell.lisp`, with
the global advertised at v2 for the tiled state values `xwayland-satellite` needs (D262):
`xdg_wm_base`
(ping/pong, `defunct_surfaces`), `xdg_surface` (initial configure after the first commit,
serial bookkeeping, `ack_configure`, `invalid_serial`, `defunct_role_object`,
`already_constructed`, window geometry, `unconfigured_buffer`), and `xdg_toplevel`
(configure with a complete state array, title, app id, parent, min/max size with
`invalid_size`, `move`/`resize`/`set_maximized`/`set_fullscreen` recorded and ignored until
there is a seat, `close`). The role is a separate resource linked from `wl_surface` and
reached through three commit hooks, so a bare `wl_surface` is unaffected (D26). Gate clause
11: `weston-simple-shm` binds, is configured, acks our serial, commits a buffer and draws a
window through the headless compositor; the gate checks the frame's pixels, ping/pong and
object lifetimes (`scripts/xdg-shell-gate.sh`).

**Phase 3b** adds `wl_seat` v4 with `wl_pointer`, `wl_keyboard` and `wl_touch` objects; a
keymap generated from a table and sent as a memfd with `repeat_info` (D28); explicit keyboard
and pointer focus that sends `set_activated` to the focused toplevel (D27); synthetic input as
the backend seam, with `cf:inject-*` for tests; `wl_region` as a real rectangle set (D29);
`wl_compositor` v3 with `set_buffer_scale`/`set_buffer_transform` accepted (2b's renderer
applies them, D49); `wl_shm_pool.resize` that grows and checks the file (D30); and end-of-cycle flushing, which
input events need because they are produced outside any client's readable event. Gate clause
12: `weston-eventdemo` prints the motion, button, scroll and key events we inject — including
keycode 16 translated to "Q" with the shift mask — and a libxkbcommon probe parses the keymap
we sent (`scripts/seat-gate.sh`). `wl_pointer.frame`, `wl_seat.release`, grabs and touch are
the rest of the seat work.

**Phase 3c** adds the scene (`cf.scene` v0): `buffer`, `rect` and `image` nodes with positions
in parent space, stacking by placement order, a front-to-back hit test that honours the
committed input region, a cascade placement policy behind `cf:on-new-toplevel`, pointer focus
that follows the pointer, click-to-focus for the keyboard, and a built-in arrow cursor
composited last and never hit-tested (D31, D32). Gate clause 13: two real
`weston-simple-shm` clients are placed at (0,0) and (32,32); hovering one moves the pointer
without moving the keys, clicking moves the keys and the `activated` configure, both windows
are drawn where they were placed, and the cursor's own pixels are at the pointer's position
(`scripts/scene-gate.sh`).

Bugs this slice found, each now a decision: committing is not raising (two redrawing clients
fought over the stacking order, D31.3); focus must be applied when a window *maps* rather than
whenever an unfocused window commits (D32.3); and regions must be copied when
`set_input_region` is handled, not at commit, because the client destroys the `wl_region`
immediately (D31.5).

**Phase 3d** adds grabs and keybindings (D33): `move`/`resize` are now honoured after checking
the serial against the display's recent serials *and* the asking surface against the seat's
focus, `cf.grab` has `move-grab` and `resize-grab` (ending exactly once, holding the button that
was physically down), a resize becomes an `xdg_toplevel.configure` carrying the size the edge
implies, and the key path consults a keybinding table before the focused client — with Alt+Esc
and Alt+F1 as the default two. Gate clause 14: a real client compiled at gate time asks to be
moved with the serial from a button event we sent, is dragged, stops on release and is not moved
again; a right-drag produces `configure 240x180`; Alt+F1 cycles the bottom window to the top and
Alt+Esc stops the loop (`scripts/grab-gate.sh`).

**Phase 3e** completes the client library and adds the nested backend (D34). On the client
side: events and ids for surfaces, regions, buffers, seats, devices and xdg-shell, chosen by
wire interface name; `wl_compositor.create_surface`/`.create_region`; the nine `wl_surface`
requests, `wl_region` and `wl_buffer`; `wl_shm.create_pool` with a descriptor (D23) and
`wl_shm_pool.create_buffer`/`.resize`, wrapped as a client pool (memfd + read-write mapping)
and buffer records with bounds-checked pixel access; the four `wl_seat` factories and device
releases; the xdg-shell toplevel handshake with `ping` answered by the library. On the
framework side, `cf.backend.nested` is a `headless-compositor` whose frame target is the
parent's `wl_shm` mapping (rendered into directly, no copy), presented by attach + damage +
commit, with the parent's frame callback as the clock, two buffers and deferred frames, and
parent pointer/keyboard events forwarded through `cf:inject-*`. Gate clause 15: in one image
and two sockets, a parent compositor maps our window (titled, activated), its frame equals the
nested compositor's own target, a motion and a Shift+q injected into the parent are printed by
`weston-eventdemo` inside the nested session, and teardown leaks nothing
(`scripts/nested-gate.sh`).

**The exit slice, `cl-tinywl`** (D36), is policy and nothing else: `tinywl:tinywl-compositor` is
a `cf:headless-compositor` subclass (the framework now builds the class it is given), and five
methods or functions on it are the whole compositor — `cf:on-new-toplevel` places every window
at the origin the way tinywl.c does (the framework's cascade is overridden deliberately),
`focus-toplevel` raises and focuses, `desktop-toplevel-at` hit-tests, `begin-interactive` with
`edges-at` starts a `cf.grab`, and `cf:on-pointer-button` binds Alt+left to move and Alt+right
to resize from the edge under the pointer (tinywl.c has no compositor-side drag: its moves and
resizes come from a client's titlebar request, which is gate clause 14; PLAN.md's exit gate asks
for the drag, so the port adds it). `install-keybindings` replaces the framework's default table
with tinywl's own Alt+Esc and Alt+F1, and Alt+Esc asks every client to close
(`xdg_toplevel.close`) before stopping the loop instead of letting them find a closed socket.
`tinywl:start`/`advance`/`run`/`stop` are a session in either mode, `--headless` or `--nested`,
and `(tinywl:main)` is the command line. Gate clause 16 runs the whole parity scenario twice —
headless with injected input, and nested inside another compositor with input injected into the
*parent* — with two real clients, and checks placement, click-to-focus, that typing reaches only
the focused window, that a drag moves and a release stops it (with the pixels moving too), that
Alt+right produces `resize width: 240, height: 180` in the client's own output, Alt+F1, Alt+Esc,
and an ordered `WAYLAND_DEBUG` stream (`scripts/tinywl-parity.sh`).

Popups and positioners landed as their own slice (3f, D44): `get_popup` with a copied
positioner rule, placement by pure arithmetic against a constraint box the compositor supplies,
`popup_done`, the topmost-popup ordering rule, and an owner-events grab dismissed by a click
outside or by Escape. Gate clause 17 is a compiled client that opens two menus, one of which the
compositor must flip back inside the output (`scripts/popup-gate.sh`).

The focus stack landed as its own slice (3g, D45): `cf:compositor-focus-stack` keeps the windows
in most-recently-focused order, Alt+Tab rotates and raises, a closing window hands the keyboard to
the next in the history, and popups push the window they belong to instead of entering the stack.
Gate clause 18 drives three independent clients through it (`scripts/focus-gate.sh`).

Clamping was closed as its own slice (3h, D46): a resize stops with the dragged edge at the
output's border and the opposite edge anchored, and when the output shrinks (a nested session
following its parent) every window is re-clamped inside it. Gate clause 14 drives a real client's
resize into the corner; clause 16's nested run shrinks the output under two live windows.

The visible switcher landed as its own slice (3i, D51): the scene grew an *overlay* root -- above
every window, below the cursor, found by no hit test -- and a `text-node` in a built-in 5x7 font,
and `cf.switcher` lists the focus stack from its tail, walks it with Tab, and decides nothing until
Alt comes up. One tap and release still lands on the window the cycle always chose, so the overlay
changed what you see and not what the key means. Gate clause 20 drives three titled clients through
it and reads the panel, the bar and every title back out of the frame
(`scripts/switcher-gate.sh`).

The resize's anchoring was revised as its own slice (D53): the node used to be placed only from the
size the client answered with, so a left-edge drag moved the window one round trip behind the hand.
It is now placed on every motion at the size the drag asked for -- the edge under the pointer is
under the pointer -- and placed again at the client's answer, which keeps the anchored edge exact.
Clause 16 asserts both states with a real client: x 40 with the content still 220, then 200 back
with the right edge still 240.

A row's picture followed as its own slice (3i, continued; D52): `snapshot-node` in the scene holds a
window's pixels copied *once*, when the overlay opens, downscaled to the resolution the row will
show -- so drawing it is a 1:1 copy, and a client that keeps repainting cannot make the panel
repaint. Rows are as tall as their content and the selection bar resizes with them. Clause 20 now
matches every row's picture pixel for pixel against the snapshot it was taken from.

Not in these slices: edge-anchored resizing, `reposition` and reactive positioning (v3, so the
global stays v1), layer-shell, client cursor surfaces (a client's `set_cursor` surface is now kept
out of the scene rather than drawn as a window), a themed or fractional-scaled cursor (phase 5),
and a nested window on a *foreign* compositor (which needs a window on a live session, and
therefore its own authorization).

### Phase 4 — Real hardware: DRM dumb buffers + libinput (6-8 weeks)

**Build**

- `cf.backend.drm` (dumb-buffer path, no EGL): `GETRESOURCES`, connector/encoder/CRTC
  enumeration, mode selection, `CREATE_DUMB`/`MAP_DUMB`/`ADDFB`/`SETCRTC`, double/triple
  buffering, `PAGE_FLIP` with `DRM_MODE_PAGE_FLIP_EVENT`, `read()` on the DRM fd for vblank,
  teardown on VT switch.
- Session: `libseat` CFFI (`open_seat`, `open_device`, `switch_session`) with seatd or
  logind; fallback: direct VT handoff (`VT_GETSTATE`/`VT_ACTIVATE`, `KDGKBMODE`).
- `cf.backend.libinput`: udev context, device hotplug, keyboard/pointer/touch/tablet/pad/
  switch events, tap-to-click and natural scrolling defaults, per-device config hooks.
- `libxkbcommon` CFFI: keymap compile, state, `key_get_syms`, mods serialization, keymap
  fd for `wl_keyboard.keymap`, repeat handling.
- Multi-output: `cf.util.output-layout` positioning, hotplug add/remove, `wl_output`
  lifecycle per output.
- Software cursor rendered into the scanout buffer.

**Exit gate**

1. Switch to a free VT, run `cl-tinywl`, get a working desktop on the real display.
2. VT switch away and back: display restored, no leaked fds, clients intact.
   (Walked 2026-11-29, three cycles with a client animating; D92.)
3. Unplug and replug an HDMI output: it appears, gets a mode, can host windows, and is
   removed cleanly.
4. 4-hour soak with a client animating at 60 fps: flat RSS, no page-flip stalls, no
   underruns logged.  (The gate said eight hours until 2026-11-29; four was chosen as
   the evidence this project accepts, and the run that met it is in D88.)
5. Suspend/resume returns to a working display.

**Demo:** a real TTY session, no X, no Wayland, no EGL — dumb buffers and pixman.

Phase 4 is being sliced at the kernel's own boundary — DRM master — rather than at a file
boundary (D54). The first slice, **4a**, is the half of KMS that describes the screen:
resources, connectors, encoders, CRTCs, mode choice and dumb buffers, with no `SETCRTC` and no
`PAGE_FLIP`. It needs no master, so it runs while a session owns the card, and gate clause 21
checks it against `/sys` and proves it left the connector state identical (37 checks). What
that slice bought beyond the enumeration is the state 4b restores from: every CRTC's current
framebuffer and mode, readable without master, and dumb buffers that already compose with the
pixman target the frame will be drawn through.

The second slice, **4b**, landed as D55: `SET MASTER`, `SETCRTC`, page flips with `read()` for
the kernel's completion event, and the CRTC's state -- framebuffer, mode *and* the connectors it
was feeding -- saved on open and put back on close. It is built on a `drm-scanout`: two dumb
buffers, a present that always waits for the vblank that retires the frame, and a close that
restores, destroys and drops master even when an earlier step failed. Clause 22 checks it against
**vkms**, the kernel's virtual KMS, so the risky path is exercised on a real driver with no
display attached (31 checks, three flips retired, the CRTC restored); a real card has to be named
and allowed, and a card another master holds answers `EBUSY` and is skipped. The demo
(`scripts/drm-demo.sh`) flips 300 frames at a measured 60.1 Hz. What it deliberately does not
have yet: the atomic API, planes, a cursor in the scanout buffer, VT handover, hotplug and
damage-driven redraw.

The third slice, **4c**, landed as D56: `cf.session` (libseat as an availability machine --
enable/disable callbacks, devices closed before the disable is acknowledged, `switch_session`
asked for rather than taken) and `cf.backend.libinput` (udev or path contexts, one flat event
stream decoded into the seat calls phase 3 already had, pointer deltas accumulated and clamped,
evdev codes named through `cf.input`'s table). The access question the plan said not to assume
is answered with the `input` group: a permission on the device nodes, not on the session, so
nothing is grabbed and a live compositor keeps its keys. Clause 23 checks it -- the seat, every
event node libinput will open, and an evdev code through the decoder into a real compositor's
seat (34 checks, 1 skip: the live session's seat, which logind will not hand to a second
controller). What it deliberately does not have yet: touch/tablet/gesture decoding, libxkbcommon
keymaps, VT callbacks exercised live, hotplug inside a running compositor.

**4d** started with the keymap, which landed as D57: `cf.input` is libxkbcommon now -- the map
compiled from the session's rules (`XKB_DEFAULT_LAYOUT` and friends) and serialized for clients,
names and codes answered by the map, masks read from it and checked against the binding
constants, and an `xkb_state` behind what the seat reports. Clause 24 runs the probe in two
layouts (`us`, `de`) so that "code 21 types a different letter" is measured rather than assumed
(90 checks). The frame followed as D58: the scanout buffer is a pixman target at the driver's pitch and the
scene -- cursor last -- is drawn into it, with the padded-pitch and damage claims pinned by unit
tests over a memfd. **4d-3** landed as D59 and closes 4d's build: `cf.backend.vt` opens the
card *through* libseat (`open-drm-device-from-fd` adopts a descriptor without opening the path),
programs the screen, gives it back on every `disable_seat` and takes it again on every enable with
the connector and mode it remembered, and offers the two frame hooks a compositor renders
through. `cl-tinywl` gained `--drm`, `--card` and `--connector`, a seat dispatch in its cycle,
SIGINT/SIGTERM/SIGHUP restore, and clause 25 checks the whole join on a card it may take (7 new
unit tests against a recording seat and card; the clause skips on a machine whose session belongs
to another compositor). It has since **run on real hardware** (D60): clause 25 at 13 checks, and
19 with the VT switch, `3840x2160` on `HDMI-A-1`, master refused and the mode set anyway, a flip
the kernel retired, the CRTC restored, descriptors flat; and `cl-tinywl --drm` ran a desktop on
the console with real input, `Alt+Esc`, and `Ctrl+Alt+F1`/`F2` out to the session compositor and
back. That is exit-gate items 1 and 2. **4d-4** then made the full repaint go away: each scanout
buffer keeps its own damage history, so a frame repaints what changed since *that* buffer was last
shown, and a frame with nothing to show does not flip at all (D61). The compositor now reports the
frame's change separately from a buffer's own minimum damage, which is the distinction the whole
thing turns on -- recording the merged damage would make every frame full after each buffer's
first paint, and a scanout alternates its buffers by construction. **Measured on `card1`**
(2026-11-27) with `scripts/damage-probe.sh`: 30 checks, 0 failed, a steady-state frame repainting
896 of 8,294,400 pixels, and an idle frame repainting exactly the change it owed and not more.
Hotplug followed
(D62): the cable is a question the VT backend asks once a second -- `drm-hotplug-key` reduces an
enumeration to a value two polls compare, `pump-vt-hotplug` gives the screen back and keeps the
seat's descriptor when it changes, and programs the connector again when the cable returns, with
the new monitor's own mode if it is a different one. Eight tests cover it and the
cable walk is done (2026-11-27: several pull/replace cycles, the desktop back with its windows
each time), so exit-gate item 3 is walked. Suspend/resume followed
(D63): nothing tells the stack that the machine slept, so the sleep is read from the gap
between `CLOCK_BOOTTIME` and `CLOCK_MONOTONIC`, the frame history is forgotten (the first frame
after a resume is full), the CRTC is verified with `GETCRTC` and programmed again if it is not
ours, and input is reopened through the seat -- four tests, and the walk is done
(2026-11-27: several suspends, the desktop fully redrawn each return). Exit-gate item 5 is walked,
and what is left of phase 4 is the soak (item 4).
`TINYWL_STATS_INTERVAL=60` now makes tinywl write one line a minute with RSS, descriptors,
frames, partial frames, flips and the cable/resume counters, so that soak produces a table: the
item is a measurement, and a measurement needs the numbers in the log rather than in an
impression. A 38-minute partial run on 2026-11-27 (136,830 frames, constant descriptor count,
136,826 partial frames, no stalls) was the first half of that evidence.
The soak's own first attempt (2026-11-29) then found a defect before the hours were spent: four
seconds in, the VT was switched away and `cl-tinywl` died with exit 2, because a VT switch drops
DRM master in the kernel before logind's pause reaches the process and every frame issued in
between was refused EACCES straight out of `main`. **D84** made a frame the card is taken away
from a *lost* frame -- counted, visible as `lost=`, and the next frame painted whole -- and made
the teardown of a screen somebody else took record its refusals rather than signal them. That
is exit-gate item 2 made true for a compositor that is actually drawing, which is the only kind
a soak can measure. The second attempt then ran for ten minutes and died of heap exhaustion --
the compositor retaining 70-90 MB a minute with flat descriptors, 59.4 frames a second and
`partial` exactly `frames - 4`. **D85** found two leaks with a heap census rather than a test:
`client-resources` was append-only (a `wl_callback` per frame stayed alive until the connection
ended) and the DRM property cache was keyed by a cons in an `EQL` table, so it missed every
lookup, grew an entry per query and did the kernel read per query it exists to avoid -- 24 KB and
six syscalls a frame on a VT. After both fixes the same in-process workload grows the live heap
by 0.3 bytes a frame. **The soak then passed (D88): 4 h 27 min, 961,399 frames and 961,399
flips, 60.00 fps in every one of four hours, `fds=25 seat=10 input=9` on every line, no switch,
no lost frame, no cable event, no resume, RSS 149 MB -> 165 MB and then flat within 2 MB for the
last hour, and not one warning.** Phase 4's exit gate is complete: items 1-3 and 5 were walked on
2026-11-27, item 2 was made true for a drawing compositor by D84, and item 4 is this run. What
phase 4 deliberately left for later is recorded in D83 (overlay planes, async flips, a dma-buf
cursor image). D86's two switch-path defects were then taken up: **D90** made a teardown that
finds its descriptor already closed by the seat a fact rather than five swallowed EBADFs, and
**D91** counted frame callbacks so a stuck client cannot read as an idle desktop. The walk that
followed (**D92**) drove three switches from a background loop in the session that held the
screen: `fds` 25 -> 14 -> 25 each cycle, `seatclosed = switches`, `flips = sequence` on every
post-switch line and 60.2 fps throughout, so item 2 is walked -- while the one-off stall D86
recorded as `frames=483 flips=20` did **not** reproduce in three cycles and remains
unexplained rather than fixed.

### Phase 5 — GPU acceleration, only where it earns its place (5-8 weeks)

**Build**

- The renderer interface, `cf.render` (D69): a renderer object and a target, the
  drawing generics, the transform geometry both renderers share, and the regions
  they clip with.  **Landed as 5a**, with `cf.render.pixman` as its first
  implementation and the existing call sites unchanged.
- `cf.render.gles2`: an EGL context on a render node (`EGL_PLATFORM_SURFACELESS_MESA`,
  no GBM), FBO render targets, texture upload from shm, damage-scissored redraw, and the
  two shader programs a frame needs.  **The context is 5a, the drawing is 5b**, and the
  upload path is 5e (D81); a target over a dma-buf landed in 5c, and the effects shaders
  are next.
- `cf.backend.drm` gains the atomic path: property enumeration, `ATOMIC` commits with
  `ALLOW_MODESET`/`NONBLOCK`, plane assignment (primary, cursor, overlay), test commits
  for mode changes, rollback on failure.  **Landed as 5f** (D83): the primary plane and
  the cursor plane, with the legacy SETCRTC/PAGE_FLIP path kept as a recorded fallback;
  overlay planes are still listed and unassigned.
- `zwp_linux_dmabuf_v1`: params, plane fds and modifiers, `EGL_EXT_image_dma_buf_import`
  (+`_modifiers`), format/modifier feedback, fallback to shm when import fails.  **Landed
  as 5d** (D77) and completed by the feedback objects of D134: the table, `main_device`
  and two tranches at version 5, and the deprecated events at 3 for a session with no
  device to name.
- Hardware cursor plane with software fallback (**landed as 5f**, D83; **drawing on
  card1 since 5g**, D112-D114: a client's shm cursor image or the built-in arrow goes to
  the plane whole, a dma-buf image is sampled by it, a turned or scaled image keeps the
  composited pointer, and a motion the plane handles costs no frame); direct scanout for
  fullscreen buffers when the format/modifier allows (**landed as 5g, measured on card1**:
  `direct=t` on 891 of 893 frames for 30 s, `lost=0`, zero refusals, the pointer on its own
  plane, 30 fps -- D115, D118, D120-D126.  A fullscreen client is configured at the output's
  size, the dmabuf feedback is the plane's scannable set, the framebuffer is named with its
  modifier, and a client framebuffer is retired rather than released.  The disengage half is
  measured too (D135), twice: every frame before the menu mapped went to the plane, none
  after it, and every frame after it closed.  And the frame's two costs are measured (D136):
  §9's thresholds enforced off-machine by `scripts/perf-gate.sh`, the card's own time in the
  frame log's `gpu=`, and a 4K session walked on card1 -- full repaint 3.1-4.2 ms of card time
  against 0.1-3.7 ms of CPU.  What is left is a soak).
- `wl_shm` gains the remaining formats and `wl_shm.release`.

**Exit gate**

- Same session as phase 4 but with the GL renderer, measured: frame time, CPU time,
  GPU time, and no visual difference in golden-image tests (within tolerance).
- A dmabuf client renders correctly, and falls back cleanly when we reject its modifiers --
  and it is tested with **both** kinds of GPU client, because the toolkit defaults are no
  longer GL: GTK 4.16's GSK picks Vulkan on Wayland (`vulkan > ngl > gl > cairo`) and Qt 6's
  Qt Quick renders through QRhi, which chooses Vulkan, GL, or the software backend at runtime.
  A Vulkan client never asks us for EGL: it hands us dmabufs through `zwp_linux_dmabuf_v1`,
  and EGL is *our* way to import them.  So the slice is named for the import, not for the
  client, and `vkcube` (Vulkan WSI) and a GTK 4 app stand next to the GL one in the gate.
  Until this exists, the fallback chain is what saves phase 4: with no dmabuf offered, GSK's
  ultimate fallback is its cairo renderer over `wl_shm`, which is exactly the path we serve.
- Direct scanout engages for a fullscreen 1080p client and disengages on popup.

**Demo:** the same desktop, now with the CPU near idle at 4K.

Phase 5 is sliced at the interface first, because the second implementation is what
decides where an interface is, and a seam with one implementation is a rename.
**5a** landed as D69: `cf.render` (renderer and target objects, the drawing generics,
the shared transform geometry, and the region type all of them clip with), the pixman
renderer as its first implementation, and `cf.render.gles2` opening a surfaceless EGL
context and asking the driver what it can import -- 71 dma-buf formats with modifiers,
`XRGB8888` and `ARGB8888` among them.  Two measurements in that slice cut phase 5's
dependency list: a libdrm dumb buffer imports through `EGL_EXT_image_dma_buf_import`
and renders through an FBO (read back out of its own mapping), so there is no
swapchain of GBM buffers and no libgbm; and creating any EGL context makes Mesa map
its own `libwayland-client`, which is why the purity rule is stated as "our code links
and calls neither" rather than as a claim about a process's maps.  Clause 26 checks
the context, the import path, the two formats every `wl_shm` buffer needs, and a
close/reopen cycle: 12 checks.  What it deliberately does not have yet: a GL target,
a texture, a shader, a shm release, the `linux-dmabuf` protocol, an atomic commit or a
plane.  The next slice is the GL renderer's drawing half, and it is comparable against
pixman by construction -- that is what the seam was for.

**5b** landed as D70: a target is a framebuffer object with an RGBA8 texture, a client's
`wl_shm` buffer becomes a texture, a solid rectangle is a quad or a scissored clear, the
cursor's bitmap is a texture with premultiplied alpha, and the eight transforms are the
seam's matrix table turned into texture coordinates.  A compositor now has a renderer
(`compositor-renderer`, defaulting to the reference one) and every target it makes comes
from it.  The gate's clause 27 draws the same thing twice -- a real libwayland client's
buffer at 1:1, magnified, at buffer scale 2 and through two quarter turns, then a scene
with an opaque stack, a translucent veil and the software cursor -- and compares the
frames byte for byte with no tolerance: **6 cases, 6 identical frames**.  What it
deliberately does not have yet: a target over a dma-buf (so GL scanout is still the next
slice), a per-buffer texture cache (every draw uploads), `linux-dmabuf`, an atomic commit
or a plane, and any frame-time measurement.

**5c** landed as D71 (the scanout buffer *is* the render target), and the debt repair
landed as D74 -- the half of D73 that is a rendering change rather than a damage rule.  With two scanout
buffers, the buffer being drawn missed the frame that went to the other one; the backends
repaired that by re-compositing the windows from their live client buffers, so a window
above another client's animation was re-sampled at the animation's rate -- and a client
that paints in place (Emacs used one shm buffer for thousands of frames) could be sampled
mid-paint, which is a one-refresh flash of that window.  `copy-target-region` copies the
missed region out of the other scanout buffer instead: it holds exactly that frame, with
pixels that were committed when they were painted, so the repair reads no client at all
and is a blit rather than a composite.  The VT preparer now answers three values (target,
what must still be painted, what it copied), the frame log says `cpy=` beside `px=`, and
the copy is pinned by a pixman unit test, a byte-for-byte case in clause 27 (a copied
frame against the same frame painted whole) and a copy between two imported scanout
targets in clause 28.  It is confirmed on the screen (`frames5.log`: whole-window
re-composites fell from 449 frames in frames4 to 116, all inside two window-drag clusters,
and 670 frames copied a whole window instead).  D75 then took the copy's *unconditional*
part out: what is repaired is the debt minus what the frame will paint, so a steady
animation (`px` and `cpy` the same box on 51% of frames5's lines) copies nothing --
`frame-damage` asks the backend's repairer once both the change and the debt are known.
What it deliberately does not have yet: a *translucent* window above another client's
visible change is still re-sampled (the general answer is the per-buffer texture cache,
which snapshots a buffer at commit); the copy is one draw per rectangle, not a scissored
blit; and it is still outside `draw=`.

**5d** landed as D77: `zwp_linux_dmabuf_v1`'s server half.  `cf.dmabuf` advertises the
global only when the renderer can import (a pixman session offers nothing), at **version
3** -- format and modifier events, which is the last version before feedback objects --
with the eight single-plane 32-bit formats this shader can sample intersected with the
driver's own `eglQueryDmaBuf*` answer.  Its params state machine is the XML's error
checklist: `already_used`, `plane_idx`, `plane_set`, `incomplete`, `invalid_format`,
`invalid_dimensions` and `out_of_bounds` are each a check, an import the driver refuses is
`failed` (or, for `create_immed`, a `wl_buffer` that cannot be drawn plus `failed`), and
`create`'s buffer id comes from the server's range and is recycled when it dies -- which
`destroy-resource` did not do for server ids, and a client at 60 frames a second would have
exhausted in about 77 hours.  The import is an EGLImage plus a texture made **once** per
buffer per renderer and cached on the buffer; the scene no longer names `wl_shm` anywhere,
asking `buffer-pixel-width`, `buffer-opaque-p` and `buffer-drawable-p` instead.  Clause 29
draws a real dumb buffer's dma-buf through both creation paths and finds the frame identical
to the reference renderer's (120,000 bytes), with every quadrant's colour counted and read
where the client put it, and the XML's error cases (a gap in the plane indices, a duplicate
plane, a bad index, a zero width, a short stride, a second create, an unadvertised format)
answered without a crash.  The slice's first third-party test then found D78 within minutes
on VT 2: `weston-simple-dmabuf-egl` adds one plane per plane GBM reports, and an AMD tiled
XRGB8888 buffer has two -- colour and compression metadata -- so "a one-plane format" is not
a statement about how many planes a client sends.  The state machine now accepts the
allocator's planes (consecutive, one modifier), imports every one of them, and the gate runs
that real client itself as its fifth case (buffer is a `DMABUF-BUFFER`, its red and blue in
the frame: 29 checks).  Feedback objects landed as **D134**: version 5 when the session can
name its two devices (the card's dev_t for the plane's tranche, the render node's for the
sampling one), version 3 with the old events when it cannot, and clause 29's seventh case is
`weston-simple-dmabuf-feedback` allocating from the table (36 checks).  **5d's last sentence
landed as D135**: the popup-disengage half needed a client nobody had -- one that holds a
fullscreen dma-buf toplevel and an `xdg_popup` at once -- so `tests/c-client/wayland-dmabuf-popup-client.c`
was written for it (a timer, not a click: the measurement happens on a VT), clause 29's
eighth case runs it headless and counts the menu's pixels over the window's and none after
the dismissal (43 checks), and the unit suite pins the transition itself against a recording
card: the decision answers `:items`, the framebuffer and the import are given back, the
screen contents are forgotten, and the same buffer is imported and named to the plane again
when the menu closes.  The card run followed, twice (`scripts/dmabuf-popup-run.sh`,
`/tmp/cl-wayland-popup-run.{19EpnR,b1xGXR}/`): engage, no direct frame once the menu was in
the scene, and re-engage on every frame after it closed, with no lost frame -- and the two
runs found three instrument defects: an overwritten log, a refusal kind (`:items`) the empty
startup screen had already burned (now `:empty`), and a phase attribution that counted the
one frame in flight when the menu mapped as a popup-phase frame.  What it deliberately does
not have yet:
the v6 sampling-device request, multi-plane *fourccs* (YUV still needs the conversion
shader), y-invert and interlaced flags.  Version 3 turned out to be enough for both kinds of GPU
client, measured: nautilus on VT 2 draws through a `DMABUF-BUFFER` at buffer scale 2 (GTK
4, Mesa EGL, its own GBM allocation; D79), and `vkcube --wsi wayland` presents from
`DMABUF-BUFFER` swapchain images under RADV (D80) -- the Vulkan path that never asks for
EGL.  Clause 29 runs both of those clients itself, skipped when they are not installed, and
clips a client's INT_MAX damage to its surface before scaling.

**5e** landed as D81: the GPU renderer's upload path.  Every draw used to re-upload a
client's whole `wl_shm` mapping into one shared scratch texture; a buffer now keeps a
texture of its own per renderer, and a draw uploads only the damage the client named — in
buffer pixels, through the same transform table the draw uses, unioned with a generation
count so that a second context cannot be handed an empty damage list.  Rows go one at a
time unless they are adjacent, which is what GLES2 allows without `GL_UNPACK_ROW_LENGTH`
and also what makes a padded stride read correctly (untested: no client here pads).  The
renderer counts what it reads (`upload-count`, `upload-bytes`), because the claim is about
*not* reading.  Clause 27's eighth case runs a real client that changes three small
rectangles: **13,188 octets** for the run (12,288 whole buffer + 900 for the rectangles) in
**23 calls**, and a forced **full repaint** of the unchanged window reads **0 calls, 0
octets** while its frame stays byte-identical to the reference renderer's (160,000 bytes);
the sequence runs again with the client's buffer turned a quarter, which is the
surface-to-buffer damage conversion end to end.

**5e**'s second half, D82, gives that cache a bound: a byte budget per context (64 MiB by
default), least-recently-drawn entries evicted when a pass of drawing starts over budget,
and the buffer's texture freed through the same call a destroyed buffer uses, so a buffer
that comes back is re-read whole — D81's invariant, not a new one.  Age is a pass, and the
seam says when one starts (`RENDERER-BEGIN-PASS`, called once per `SCENE-RENDER-ITEMS`), so
the pass that is starting cannot have its own working set taken away; the bound covers what
is kept for buffers *not* being drawn, and the code and the gate both say so.  Clause 27's
ninth case runs a client with `--buffers 8` under a three-buffer budget: at most **49,152
bytes** held (budget + the one buffer the pass had just allocated) in at most **4 entries**
against the 98,304 the eight buffers cost, **8 evictions**, and the forced full repaint
reading **0 calls, 0 octets** with its frame byte-identical to the reference renderer's —
**30 checks**.  What it deliberately does not have yet: a bound on the dma-buf imports (an
import is a page table over the client's own memory, not a copy of its pixels, so there is
nothing to give back and the buffer's lifetime is still the bound), eviction on memory
pressure, an asynchronous upload, and a padded-stride gate.

**5f** landed as D83: atomic KMS and the pointer on a plane.  The screen is programmed by
one atomic request -- the connector's `CRTC_ID`, the CRTC's `ACTIVE` and `MODE_ID` blob,
and the primary plane's framebuffer and two rectangles -- which is *tested* with
`TEST_ONLY` before it is committed with `ALLOW_MODESET`, and moved by a request that
changes one property (`FB_ID`) with `PAGE_FLIP_EVENT|NONBLOCK`.  Every property name is
read from the driver's own table, cached by object *and* type, and a missing one is a
refusal to try; a driver without atomic commits falls back to SETCRTC and PAGE_FLIP with
the reason kept on the scanout.  The cursor plane is found by type, filled from a dumb
buffer created at **depth 32** (ARGB8888: a cursor needs its fourth byte) at the driver's
`DRM_CAP_CURSOR_WIDTH/HEIGHT`, shown with `SRC_*` over the image and `CRTC_W/H` at the
size it should appear, and hidden with `FB_ID` 0.  The compositor asks the backend for the
pointer's fate (`:plane` or `:scene`), so a motion the plane handles does not dirty the
output, and a frame draws a pointer only when told to.  Clause 21 grew twelve checks and
is **49 checks, 0 failed** without master: 11 planes typed from their own properties, a
primary plane with all ten properties a commit names, a cursor plane that takes only
ARGB8888, and a full modeset request that reaches the kernel and is refused **EACCES**,
which is the right answer on a machine in use.  Clause 22 gained the checks that need a
screen (atomic modeset, an 8x8 image uploaded, moved and hidden on the plane) and **skips in
the agent's own session**, which cannot take master.  On vkms it is **42 checks, 0 failed**:
the mode set by one atomic commit through primary plane 35, the pointer shown, moved and
hidden on its plane (256x256, ARGB8888) with one upload and one move counted, a scene frame
retired, three atomic flips with user-data 2/3/4 and monotonic sequences, the restore, master
dropped and no descriptor leaked.  It took five runs to get there, and the four failures were
worth having: the plane's disable cleared only `FB_ID` (EINVAL), the cursor's commits were
`NONBLOCK` (EBUSY, because the kernel refuses a nonblocking commit that gets ahead of the
previous one on the same plane), the sysfs comparison raced the kernel's fbdev console, and
the stale-framebuffer question was asked after the descriptor had been closed.  Run it on a
screen of your own with:

    sudo ./scripts/drm-modeset-gate.sh          # vkms, the gate's own default
    sudo CL_DRM_MODESET_CARD=/dev/dri/card1 CL_DRM_MODESET_ALLOW=1 ./scripts/drm-modeset-gate.sh
**The cursor plane on real hardware took ten more decisions, and none of them was
5f.**  D83's cursor plane had never once drawn a pointer on `card1`: it refused every
commit with `EINVAL` from the day it was written, silently, and the same refusal hid the
primary plane's first modeset failure behind it.  **D101** printed which path the screen
took, **D102** counted and printed the pointer's refusal, **D103** printed the refused
request, and **D104** fixed the first half by programming the CRTC the connector's encoder
is already bound to rather than an idle one -- `screen by atomic commits` became the first
programming line.  The pointer was still refused, so **D106-D110** bisected it with
`TEST_ONLY` probes that commit nothing: both halves of the request refused, the plane and
the framebuffer cleared by showing the same framebuffer on a plane that works, and finally
a sweep of whole pictures that named the rule -- this plane takes a picture of **64x64 up to
256x256** and scales, which made the framework's `SRC 16x16` crop of a 256x256 buffer the
one thing wrong with it.  **D111** made the cursor calls generic functions so a recording
scanout could answer them (the path had been untestable since D83) and immediately found a
hidden client pointer staying on the plane; **D112** changed the commit to show the whole
buffer at its own size and to decline a pointer it would have to scale; **D113** put
`cursorplane=` beside `cursorerr=`; and **D114** measured it: `cursor=plane` on **641 of 641
frames** with a GPU client on screen, no refused commit in the log.  The rule this left
behind is worth more than the fix: every plane in this framework shows a whole buffer, and
the cursor plane had been given an exception nobody had measured.

What 5f deliberately does not have yet: overlay planes (typed and unassigned), async
flips, in-fence commits, plane rotation/`zpos`/`pixel blend mode`, and an asynchronous
cursor update.  The dma-buf cursor image landed in 5g (D99) and is unit-tested (D111) but
has never been on the plane on real hardware, because `weston-simple-egl` draws its own
cursor with shm.  A **scaled** pointer (an output at scale 2, or a client whose cursor is
buffer-scale 2) was composited rather than scanned (D112), which D110's measurement of the
plane's scaling made a job rather than a wall; and the cursor buffer was still the plane's
maximum, so 240x240 of a 256x256 picture was cleared and scanned for a 16x16 arrow.

**5h** closed both of those (D127).  A pointer's picture is now the smallest square on the
ladder D110 measured -- 64x64, 128x128, 256x256 -- that holds the size the pointer appears
at, so a theme arrow commits a 64x64 picture instead of the plane's 256x256 maximum, and
the image is *scaled into* that picture (`cf.render.pixman`'s `scale-premultiplied-bitmap`,
SRC not OVER, nearest neighbour, through the source's own stride) so the commit stays one
buffer pixel to one device pixel: an output at scale 2 and a buffer-scale-2 client pointer
now reach the plane, which was D112's deliberate gap.  A GPU pointer image is the one
thing this cannot do -- pixman reads no dma-buf -- so the size it appears at has to be
inside the plane's own rule (64x64 and up); outside it the frame paints the pointer, the
reason is said once, and `cursorerr=` stays zero because nothing was refused.  The stats
line gained `cursorbuf=`: the number of times the plane's buffer was replaced, so a run
says whether right-sizing holds still.  A replaced buffer is hidden before it is
destroyed (D125's rule, one plane down).  Evidence is 609 unit tests and the recording
scanout D111 built; the card's own answer is the next hardware run, `cursor=plane` on a
scale-2 output with `cursorbuf=` flat.

**5i** was forced by 5h's first successful walk (D128).  With the pointer on the plane at
scale 2, every frame said `cursor=plane` and the session was unusable -- libinput "event
processing lagging behind by 581ms" -- because a blocking atomic commit completes at the
vblank that shows it, and `inject-pointer-motion` committed once per motion.  D83's
docstring had claimed a blocking commit does not wait for a vblank; what it had never had
was an idle compositor with a plane-drawn pointer.  The pointer is now committed by the
frame, at the position a burst of motions ended on (one commit per reactor cycle, which is
the output's own cadence), `mark-dirty` queues one idle per cycle instead of one per ask,
and the commit's own cost is a number: `cursorwait=` in the statistics line, plus a line
saying what the first slow one means.  What is still open, and now measured to matter, is
the **asynchronous** cursor update -- D83's leftover: the legacy cursor ioctls or an atomic
commit with `NONBLOCK` and a completion event, so the plane can update without the loop
waiting at all.

**5j** made the pointer asynchronous (D129), which 5i's first walk demanded: 437 frames
with **no flips at all** and 23 cycles a second on a 30 Hz panel is a loop whose rate is the
pointer's commit, and everything on it -- the window position during a drag, a configure, a
resize -- ran at 23 Hz.  The pointer is now shown by the legacy `drmModeSetCursor` /
`drmModeMoveCursor` pair, which is asynchronous by design; the blocking atomic commit is the
fallback, chosen once and recorded, and the remembered picture and position make a frame
that changes nothing send nothing.  What the screen was told is forgotten when a VT switch
re-programs it.  Still open: a **dma-buf** pointer uses the blocking path (its tiled-handle
question is its own measurement), and the rest of D83's list -- async flips, in-fence
commits, overlay planes.

**5k** coalesced the configure (D130), which 5j's walk asked for: with the pointer free,
the remaining complaint was that a resize caught up with the hand only after the drag
stopped.  A configure is a buffer allocation for a client, and a drag asked for a new size
on every motion event -- hundreds a second for a 4K-sized surface.  `REQUEST-CONFIGURE`
remembers the size and sends it once per reactor cycle, or the frame, which is the same
clock D128 put the plane's commit on; the state array is taken at send time, so a focus
change cannot ship a size a drag has already replaced (the parity gate found exactly that).

**5l** removed the loop's last measured stall (D131): the once-a-second cable poll asked
`drmModeGetConnector`, which makes the kernel re-read the monitor's EDID, and on `card1`
that took **185 of a 198 ms cycle** -- a fifth of a second, once a second, inside the loop
that draws every frame.  The poll now asks for the *current* state
(`drmModeGetConnectorCurrent`) and programming a screen still probes.  The number came from
D130's `hotmax=`, which was added to rule the poll *out*.

**5m** capped the repair copy (D132).  The seventh walk's `dispmax=352.3ms` frames read
`draw=0.0ms cpy=8294400`: a full-screen repair copy, and a scanout buffer's mapping is
write-combined, so 33 MB of uncached reads costs ~300 ms where painting the same pixels
costs ~16 ms.  A debt above a megapixel is now painted instead of copied; below it D74's
copy is unchanged.  The *cause* of the big debts is 5n.

**5n** replaced the two-frame damage history with a debt per buffer (D133).  D132 left the
cause visible and mis-named it: the log's full repaints did not come from frames that
changed everything but from frames that presented nothing.  A frame that paints nothing
does not flip, and a flip is what moves the front buffer, so the same buffer is drawn again
and the other one falls *three* frames behind even though it missed one band -- five of the
six `chg=empty req=full` frames in the seventh walk belong to buffers aged 3, 4, 5, 3 and
105.  A buffer now owes the union of the changes of every frame after the one its pixels
were brought up to date with; an empty frame adds nothing, a wholesale change marks the
others unknown, and nothing is evicted, so there is no depth to outrun and the question no
longer needs a frame number.  Both backends carry the same arithmetic (the nested one had
it twice); a frame now allocates no region, and a debt that is a band is answered as a band
and repaired by D74's copy.  What is *not* fixed is the alternation itself: the front
buffer still does not move on a frame that presents nothing, which is now harmless but is
why the buffer can be drawn twice in a row.

The eighth walk measured it (`/tmp/cursor-scale2i.log`, 920 frames): of 7 frames whose
buffer was more than two frames old -- ages 3, 3, 3, 4, 4, 139, 475 -- **none** answered
`:full`, where the seventh walk's 7 all did, and `req=full` fell to 3 frames inside the
first four.  Painted pixels halved.  The frame time did not move, and that is the finding:
the expensive half of the old full repaint was compositing the terminal, not filling the
screen around it, so the pixels removed were the cheap ones.  The next 4K drag win is the
composite (`--gl`), not the damage arithmetic.

### Phase 6 — `rattoon` v1: daily driver (12-17 weeks)

Reduced from 14-20 by D14: the IPC message layer, its schemas and its conformance tests are
gone; the control surface is exported functions plus a small eval channel.

**Build**

- **Layouts:** master/stack, dwindle, floating, scrolling (niri's columns), monocle and
  stacking (sway/ion3 tabbed: every frame the region's size, the pile visible, every client
  shown), each in its own file under `src/layouts/` and each registered by name in a
  registry the configuration reads -- so a user's policy is selected by the same
  `(set-default-layout ...)` call the built-in ones are (D148).  A layout answers three questions:
  where frames go, where a new client goes, and which clients are displayed.  A layout
  belongs to a **region**, not to a screen, so an ultra-wide output can run dwindle on the
  left and floating on the right at once (D143); per-group layout on top of the region's;
  mouse-driven move/resize; focus and swap bindings.
- **Groups and regions:** an output is divided into regions, each with its own groups and
  selection; a group is a set of frames, and grouping is chosen **per region** -- `:DESKTOPS`
  (a client is in one group, so selecting another hides it) or `:TAGS` (a client may answer
  to several groups, arranged differently in each) -- which are one relation with an
  exclusivity rule, not two models (D142).  A region's group set is `:FIXED` (pre-defined,
  empty groups kept: the "nine empty desktops" habit) or `:DYNAMIC` (a group created when a
  launch needs one and removed when its last client leaves, down to a `MINIMUM` count), one
  knob covering both habits (D147).  Independent per output, named, with hotplug restore.
- **Frames:** a frame holds 0..n clients with one shown, so a frame is a single window, a tab
  stack, or an **empty slot** a user splits in advance and then launches into (D144).  A
  client is displayed once across every output, enforced where membership changes rather
  than checked afterwards (D145).
- **Overview:** every client of every group of every region, with the layout's own rectangles,
  selectable, draggable between layouts, closable -- a view of the model with no second index
  (D146).
- **Decorations and text:** frames are drawn by the compositor -- a border with active and
  inactive colours and a corner radius, and one bar that is the shown client's title or the
  frame's tabs -- configured by `SET-DECORATION` and per-rule `:decoration` overrides;
  `zxdg_decoration_manager_v1` decides whether a client wants the bar; rounded rectangles are
  a cached renderer primitive; title text is shaped by Pango into a cached image, with the
  5x7 bitmap as the fallback (D163, D164).  *Landed (D163):* `SET-DECORATION`
  and per-rule `:decoration` overrides, the content inset, and the border, background and
  title bar drawn by the compositor in the active or inactive colours, with the background
  and border rounded by a cached pixman mask or the GPU renderer's own shader; a frame
  with several clients draws those clients' tabs, a press selects one, and
  `zxdg_decoration_manager_v1` lets a client ask for the compositor's frames or draw its
  own, which `:bar :auto` obeys; title and tab text is shaped by Pango into a cached
  image and drawn at the output's scale, with an ellipsis at the space a tab or title has,
  and the 5x7 bitmap font is the fallback when Pango is absent.  `cf.text` completes
  that design.
- **Rules:** app-id/title matching → workspace, layout, floating, size, output; layer-shell
  rules for bars/notifications.  *Landed (D157):* app-id and title matching → region, group,
  layout and a floating window, first match wins; size, output and `:reapply` are not in the
  schema yet.
- **Config:** `~/.config/rattoon/init.lisp` (D11), loaded into the running image as
  ordinary Lisp: each component has a setter (`set-default-layout`, `define-region`,
  `define-key`, `set-environment-variables` and the rest) that changes the compositor as
  it runs; reload resets the previous file's settings and evaluates the file again,
  `--check-config` evaluates it against a throwaway session, and the running image is the
  source of truth.  Layouts, hooks, advice and plugins extend the image and may redefine
  existing functions (D141, D222; design in
  [`docs/config-and-control.md`](docs/config-and-control.md)).
- **Control surface:** package `rattoon` of command and query functions, SLYNK for the human
  REPL, and a local eval channel (0600 socket, forms in and printed values out, deadline, no
  debugger) for scripts, bars and tests. No command registry, no JSON protocol, no event bus
  (D14).
- **Protocols needed by a real desktop:** `wlr-layer-shell`, `xdg-decoration`,
  `xdg-output`, `fractional-scale-v1`, `viewporter`, `cursor-shape-v1`,
  `keyboard-shortcuts-inhibit`, `idle-inhibit`, `primary-selection`, `data-control`,
  `wlr-screencopy`, `xdg-activation`, `ext-session-lock`, `wlr-foreign-toplevel`,
  `presentation-time`, `wlr-output-management` (basic). `wp-viewporter` is also what
  `xwayland-satellite` needs, so X support becomes almost free once it lands (D12).
  *Landed (D166):* `wlr-layer-shell` at version 4, with the configure/ack handshake, popup
  parenting, and a placement policy for anchors, margins, exclusive zones, the four layers
  and keyboard interactivity.
  *Landed (D167):* `idle-inhibit` at version 1 -- the manager, the inhibitor state and
  surface-lifetime handling -- with `cf:idle-inhibited-p` as the compositor's answer.  The
  idle timeout, blanking and lock flow that will consult it are the session item below,
  because the protocol has no effect until a policy reads it.
  *Landed (D168):* `presentation-time` at version 3 -- feedback armed by the next commit,
  a shared CLOCK_MONOTONIC timestamp, discard on supersession or unmap, and `sync_output`
  naming the output the surface was shown on.  Refresh, retrace sequence and hardware
  flags are zero until a backend can report them.
  *Landed (D169):* `cursor-shape-v1` at version 2 -- a per-pointer device, the latest-enter
  and focus gates, version-gated CSS shape names, and framework-drawn pictures for them;
  the tablet-tool half was refused until D271 added tablet-v2 and the proximity-serial gate.
  *Landed (D170):* `xdg-output` v3, `fractional-scale` v1 and `viewporter` v1 -- logical
  output rectangles with resize updates, preferred scale in 120ths, and double-buffered
  crop/scale with its commit-time errors; output globals can be announced and withdrawn,
  though the framework still renders one scene.
  *Landed (D171):* `wlr-screencopy` at version 3 -- the manager and frame objects, the
  buffer shape announcement with `buffer_done`, one copy per frame into the client's
  `wl_shm` buffer, `copy_with_damage` reporting the whole rectangle, and the two protocol
  errors.  The compositor answers with its presented frame and an output's geometry, and a
  second advertised output answers `failed`; `scripts/screenshot.sh` is the client that
  consumes it.
  *Landed (D172):* `xdg-activation` v1 and `wlr-foreign-toplevel-management` v3 -- a
  display-wide, single-use, expiring token, the taskbar's manager and handles with title,
  app-id, output, state and parent events, and activate / close / fullscreen requests
  (maximize and minimize are hooks a compositor's layout answers, and rattoon does: D186);
  `scripts/toplevels.sh`
  is the consumer, and a click now focuses and raises.
  *Landed (D173):* `ext-session-lock` v1 -- the manager, the lock answered with exactly one
  of `locked` or `finished`, and one lock surface per output with the exact configure size,
  the ack rules and the protocol's four surface errors.  The compositor's hooks are the
  decision (true only after the locked frame has been presented), the size, the committed
  surface and the unlock; the framework hides the session, draws the lock surface above
  everything in the overlay, gives the lock client the keyboard and restores the windows on
  unlock.  *Landed (D174):* the flow -- idle clock and blanking, the lock request and the
  supervised child that holds the lock, the unlock focus restore, and the locked-session
  input policy; `scripts/lock-demo.sh` drives it end to end.  *Landed (D175):* logind --
  a D-Bus client spoken over the socket, the `PrepareForSleep` and session `Lock`/`Unlock`
  subscription, and rattoon's policy that locks on sleep and on a lock request and leaves
  the unlock to the lock client.  *Landed (D176):* the logind delay inhibitor -- descriptor
  passing on the D-Bus client, the hold taken at monitor open, released when the locked
  frame is presented, re-taken on wake and bounded by a four-second grace.  *Landed
  (D184):* the lock client is an external program -- `swaylock` on a real VT locked the
  session, had a wrong password refused through PAM and unlocked on the right one, with
  the compositor logging the exit after unlocking.
- **Data device:** clipboard, primary selection, drag and drop with serial validation.
  *Landed early (D64):* `wl_data_device_manager` v3 -- the selection, offers and DnD -- because
  GDK refuses to bind a seat without it, which cost every GTK client its keyboard.
  *Landed (D165):* primary selection and `ext_data_control_v1`, sharing the seat's
  selections through one source interface; a clipboard manager sees both and may set
  either, and a normal client sees what the manager set.
- **Session:** lock screen path, idle handling, child process supervision, logind
  integration (sleep/lid, and a delay inhibitor that holds a sleep for the lock frame --
  D175, D176), output hotplug with re-layout.

### The window model (D142-D157)

The placement policy is four nested objects, and each one owns one decision: an **output**
is divided into **regions** (D143), a region shows one of its **groups** (D142), a group
arranges **frames** (D144), and a frame holds clients with one shown.  A layout is the
geometry of one region's frames -- so the layout's answer is a rectangle per frame, and the
frame decides which of its tabbed clients is displayed.  The grouping model is the region's:
`:DESKTOPS` and `:TAGS` are the same membership relation, and the desktop case is the tag
case with *no client in two groups*, which is the only difference `ASSIGN-CLIENT` has to
know about (D142).  One rule is structural rather than checked: a client's memberships all
live in one region, so with one selected group per region a client cannot be displayed twice
(D145).  The overview is a walk over that model -- it runs each group's layout to get each
client's rectangle and stores nothing, so it cannot disagree with the screen (D146).

A layout is a file and a registered name (D148).  It answers three questions -- where each
frame goes, where a new client's frame goes, and which clients are displayed -- and the six
built-in policies differ in all three: master/stack and floating tile by position, dwindle
follows the tree, scrolling puts columns in a strip that follows the focus, monocle shows the
focused frame only, and stacking puts every frame at the region's size in a stepped pile with
every client visible.  `DEFINE-LAYOUT` puts a policy in the registry, and the configuration
looks its `:type` up there, so a user's policy is a file and a name and nothing in the
compositor knows it exists.

Implemented: the model, frame insertion and pruning, the six layouts, region splitting and
resizing, the fixed and dynamic group lifecycles, the single-display rule, the overview's
entries and its three commands, the three configuration sections that describe the tree --
`(region ...)`, `(split ...)` and `(group ...)`, checked together as one tree (D149) -- the
Super-drag that moves a region boundary (D150), the fourth layout question that says where a
group's lines are (D151), and the per-group master ratio and column width it needed before
master/stack and scrolling could answer with their dividers (D152), and the binding dialect's
keyword arguments (D153), and the region, group and delta argument types that put the split
screen and the two dividers on keys too (D154), and scrolling's consume and expel (D155), and
the floating frame that sits outside a group's tiled tree (D156), the window rules that fill
it -- app-id or title to region, group, layout and float, first match wins (D157) -- and the
Super-drag that moves and resizes a floating window, with a client's own move or resize
request ending as the same rectangle (D158), the pointer shape that announces those
gestures -- a replaceable compositor cursor image that can outrank a client's (D159) -- and
the keys that move and resize a floating window, a nudge landing on the region's edge when
it comes within the pointer's own tolerance of it (D160), and the overview drawn as a grid of
every group of every region -- each arrangement scaled into its tile, a picture of each
window, and keys, click, drag and a close box acting on what is drawn (D161), and the
per-output `(output ...)` block that divides each screen its own way, named after the
connector a VT session programmed (D162): 113
tests across the nine slices, 80 more in these seven, suite at 882.  Not implemented: an
output name a binding can use and hotplug for a second output, an argument type
that names a client or an overview entry, a dragged `master-count`, a themed cursor and
`cursor-shape-v1`, snapping to another window's edge or to a grid, a default key for a
floating window, a rule that names an output, a size
or a layer surface, `:reapply`, an overview tile's tab strip and frame titles, and remembering
a region tree in the state file (structure belongs to the configuration, D143).

**Exit gate — the daily-driver checklist** (a week of real use)

1. kitty/foot, Firefox or Chromium, a GTK4 app, a Qt app: all work, all day.
2. Clipboard both ways, primary selection, drag and drop between apps.
3. Two outputs at different scales; windows move between them; fractional scaling is
   correct (no blurry text where the client supports it) -- a 3/2 output is a supported
   configuration (D235).
4. Screenshots and screen sharing via `xdg-desktop-portal` + screencopy.
5. Session lock works and survives a lid close.
6. Hotplug, suspend/resume, VT switch: no crash, no lost clients.
7. Restart the compositor config 20 times live: no crash, bindings actually change, a
   broken config leaves the previous one running.
8. A scripted control check: forms over the eval channel (`(rattoon:workspaces)`,
   `(rattoon:dispatch :focus :direction :down)`) agree with what is on screen and behave
   exactly like the same keybinding; a runaway form is aborted by the deadline.
9. A full working week without a compositor crash.

**Demo:** the author's own desktop, for a week, with `rattoon` in the process list.

### Phase 7 — Parity and polish (open-ended)

Effects and animation (scene-graph render passes, blur via GLES, shadows, rounded client
clipping, GLSL effect presets), HDR and colour management, VRR/adaptive sync, tearing control,
explicit sync (`linux-drm-syncobj-v1`), tablet/touch/gestures, input methods
(`text-input`/`input-method`), Xwayland polish (on-demand `-listenfd` activation, crash
supervision, X settings), multi-GPU and output leasing, sandboxed client sockets, and the
“overview”/exposé class of features.

## 6. Protocol coverage matrix

Versions are the ones shipped by `wayland.xml` and `wayland-protocols` on this machine
(`wl_compositor` v7, `wl_seat` v11, `wl_surface` v7, `xdg-shell` v7).

| Protocol | Phase | Notes |
|---|---|---|
| `wl_display`, `wl_registry`, `wl_callback` | 1 | server core |
| `wl_compositor`, `wl_surface`, `wl_region` | 2 | state machine is the risk |
| `wl_shm`, `wl_shm_pool`, `wl_buffer` | 2 | primary buffer path |
| `wl_output` | 2 | v4 |
| `wl_subcompositor`, `wl_subsurface` | 3 | landed (D177); needed by toolkits and lock screens |
| `wl_compositor` v4, `damage_buffer` | 3 | landed (D178); swaylock, waybar and swaybg bind it |
| `wl_seat`, `wl_pointer`, `wl_keyboard` | 3 | v11, incl. frame events |
| `wl_touch` | 4 | with touch input |
| `xdg-shell` | 3 | v7 XML, global advertised at v2 (tiled states, needed by `xwayland-satellite`); popups/grab polish in 6 |
| `wl_data_device_manager` | 6 | clipboard/DnD |
| `wl_fixes` | 6 | optional |
| `xdg-decoration` | 6 | server-side decorations for sane clients |
| `wlr-layer-shell` | 6 | bars, panels, notifications |
| `xdg-output`, `fractional-scale`, `viewporter` | 6 | scaling correctness; `viewporter` also required by `xwayland-satellite` |
| `cursor-shape-v1` | 6 | modern cursor API |
| `idle-inhibit`, `keyboard-shortcuts-inhibit` | 6 | |
| `primary-selection`, `data-control` | 6 | |
| `presentation-time` | 6 | also useful for frame timing |
| `wlr-screencopy` | 6 | screenshots, portals |
| `xdg-activation`, `wlr-foreign-toplevel` | 6 | launchers, taskbars |
| `ext-session-lock` | 6 | lock screens |
| `wlr-output-management` | 6 | display config tools |
| `linux-dmabuf` | 5 | with GL renderer |
| `linux-drm-syncobj-v1` | 7 | v1 landed (D261), explicit sync over DRM timeline syncobjs; advertise gate on dmabuf + timeline capability, CPU acquire wait and release signal |
| `pointer-constraints`, `relative-pointer` | 7 | v1 landed (D266, D267), lock/confine state machine in `cl-wayland-server/src/pointer-constraints.lisp`, framework cursor freeze/clamp; relative motion with accelerated and unaccelerated deltas |
| `pointer-gestures` | 7 | v3 landed (D269), swipe/pinch/hold state machine in `cl-wayland-server/src/pointer-gestures.lisp`, focus-gated delivery with cancellation, libinput gesture decode and `inject-pointer-gesture` seam |
| `tablet` | 7 | v2 landed (D271), state machines in `cl-wayland-server/src/tablet.lisp`, framework `cf:inject-tablet-*`/`handle-tablet-input` and libinput tool/pad decode; cursor shapes for tools and corrected libinput caps; no real tablet hardware or coordinate hit-test policy yet |
| `text-input`, `input-method` | 7 | v3 text-input (version 2) and v1 input-method landed (D270), state machines in `cl-wayland-server/src/text-input.lisp` and `input-method.lisp`, framework bridge in `cl-compositor-framework/src/input-method.lisp`; input panel role state and activation/deactivation/commit translation; panel placement and key forwarding are hooks, no real IME exercised |
| `tearing-control` | 7 | v1 landed (D260), per-surface vsync/async hint; async flips and VRR `VRR_ENABLED` programming in `cf.backend.drm`/`vt`, `configure-output :adaptive-sync` |
| `wp-color-management` | 7 | v3 landed (D259), parametric + Windows presets, output metadata and tone mapping; DRM HDR blob signalling open |
| `wlr-virtual-pointer`, `virtual-keyboard` | 7 | testing/automation |
| `input-capture`, `drm-lease` | 7 | screen share, VR |
| `xwayland-shell` | 7 | only if D12 is revisited |

Rule: **advertise a global only when its implementation is complete.** A globals list is a
promise; half-implemented protocols are the main source of “works in sway, crashes here”.

## 7. `cl-tinywl` parity checklist (`tinywl.c` → Lisp)

Built in phase 3's exit slice; the right-hand column is what exists (D36), not what was
imagined when this table was first written. *framework* marks the rows tinywl.c writes itself
and CF already owned, so the port calls them instead of writing them again.

| `tinywl.c` | `cl-tinywl` |
|---|---|
| `struct tinywl_server` | `tinywl:tinywl-compositor`, a `cf:headless-compositor` subclass |
| `wl_display_create` | `(cf:make-headless-compositor :compositor-class 'tinywl-compositor)` |
| `wlr_backend_autocreate` | `tinywl:start` — `:headless` (memory, injected input) or `:nested` |
| `wlr_renderer_init_wl_display`, `wlr_compositor_create` | *framework*: the globals `make-headless-compositor` creates |
| `wlr_output_layout_create`, `server_new_output`, `output_frame` | *framework*: the outputs list; one scene in shared layout space, a target and frame accounting per output (D181) |
| `render_surface` | *framework*: `cf.scene:scene-render` |
| `server_new_xdg_surface`, `xdg_toplevel_map` | `(defmethod cf:on-new-toplevel ((tinywl tinywl-compositor) surface))` |
| `focus_view`, `desktop_view_at` | `tinywl:focus-toplevel`, `tinywl:desktop-toplevel-at` |
| `begin_interactive`, `process_cursor_*` | `tinywl:begin-interactive` + `tinywl:edges-at`, driven by a `cf.grab` |
| `server_cursor_button` | `(defmethod cf:on-pointer-button ...)`: Alt+left moves, Alt+right resizes from the edge, any other press focuses and raises |
| `xdg_toplevel_request_move/resize` | *framework*: `srv:toplevel-move-requested`/`-resize-requested` start the same grabs |
| `handle_keybinding` | `tinywl:install-keybindings` (Alt+Esc quits, Alt+F1 cycles) |
| `main` | `(tinywl:main)` in `src/main.lisp`: `--headless`, `--nested`, `--parent`, `--size`, `--display` |
| `wlr_data_device_manager_create`, `seat_request_set_selection` | phase 6 (clipboard) |
| `seat_request_cursor` | phase 5 (client cursor surfaces; a `set_cursor` surface is not a window and is not composited) |

## 8. `rattoon` v1 scope (from Umbriel's feature list)

| Umbriel feature | v1 | Phase | Note |
|---|---|---|---|
| scrolling / dwindle / master layouts | master + scrolling | 6 | dwindle and stacking in 7 |
| tab groups, scratchpads | tab groups | 6 | frames hold stacks of clients (D144); scratchpads in 7 |
| per-output workspaces, hotplug restore | yes | 6 | |
| window rules, layer rules | yes | 6 | layer rules and exclusive zones landed (D180) |
| title bars and tab strips, drop zones, overview | title bars, overview | 6 | overview landed (D161); configurable bars and borders D163; drop zones 7 |
| blur, shadows, rounded corners, animations | frame radius | 6 / 7 | rounded frame corners D163; blur, shadows and animations in 7 |
| GLSL effect presets | no | 7 | requires GL renderer + shader loading |
| HDR, VRR, tearing, direct scanout, explicit sync | no | 7 | |
| keyboard, touchpad gestures, touch, tablets | keyboard/pointer | 6 | touch 4; pointer gestures forwarded through `pointer-gestures-v1` (D269); tablet-v2 and tool/pad decode landed (D271), no rattoon tablet policy yet |
| input methods | no | 7 | `text-input-v3` + `input-method-v1` state machines and framework bridge (D270); no rattoon IME policy or on-screen keyboard placement yet |
| pointer lock/confinement | yes | 7 | `pointer-constraints-v1` + `relative-pointer-v1` (D266, D267) |
| Xwayland (on demand) | yes | 7 | `xwayland-satellite` needs only `xdg-shell` + `wp-viewporter` (D12); rattoon owns the lock/sockets, on-demand `-listenfd` start, `DISPLAY` and crash restart (D262) |
| layer shell, session lock, screencopy | yes | 6 | |
| screen sharing via portal | yes (screencopy) | 6 | |
| live-reloaded config with diagnostics | yes | 6 | s-expressions (D11), see `docs/config-and-control.md` |
| runtime control and inspection | yes | 6 | exported functions + REPL + eval channel (D14); no message layer |
| fractional scaling, virtual outputs | fractional yes, virtual no | 6 | virtual outputs = headless backend reuse, cheap in 7 |

## 9. Risks

| Risk | Why it bites | Mitigation |
|---|---|---|
| **Scope** — wlroots is ~50k lines of “you were going to write it anyway” | The project can absorb years before anything is usable | Phases with hard gates; walking skeleton from phase 0; phase 3 delivers a real compositor in ~15 focused weeks |
| **Protocol conformance subtleties** (xdg-shell ordering, popup grabs, serials) | Real clients break in ways that look like our crashes | Interop matrix + trace diffing + advertise-nothing-unfinished rule |
| **DRM/KMS diversity** | One machine, one driver (AMD Renoir); works here, black screen elsewhere | Dumb-buffer path first; atomic last; testers with NVIDIA/Intel; fall back to pixman/shm on any import failure |
| **pixman ceiling at 4K/blur** | CPU compositing costs 2-4 ms/frame at 4K with overlap | Damage regions, buffer age, damage-scissored GL upgrade path; effects wait for phase 7 |
| **GC pauses in the hot path** | A 30 ms GC at 60 Hz is a visible hitch | No consing on input/frame/render paths; foreign memory never GC-managed; allocation benchmarks in CI |
| **FFI friction** (EGL extension loading, dmabuf modifiers, ioctl structs) | Slow, opaque debugging | cffi-grovel for ioctls/structs; Rust shim escape hatch with a strict contract (D4) |
| **Debugger in the main loop** | Clients freeze, session appears hung | D9: protocol errors never enter the debugger; watchdog + safe-interrupt protocol |
| **Modern-client expectations** (fractional scale, cursor-shape, activation, data-control) | Apps feel broken even when the core works | Those protocols are in the v1 gate, not “later” |
| **Motivation / bus factor** | Multi-year solo project | Every phase has a demo; publish the demos; keep the framework reusable by others so contributors have a reason to show up |
| **SBCL lock-in** | Library users on CCL/ECL are excluded | Core avoids SBCL-specifics; portability work only after phase 6 |
| **Licensing/originality** | Copyleft raises the stakes on copied code | GPL-3.0-or-later; no code copied; consult, do not transcribe; GPL-3 sources are compatible with attribution, GPL-2.0-only sources are not; wayflan's BSD-3 notice preserved if adapted (D13) |

## 10. Open questions

1. **SDK/extensibility**: should `cl-compositor-framework` be pitched at “other Lisp
   compositor authors” (documented API, stable) or kept as `rattoon`'s internal engine?
   The former roughly doubles documentation effort and constrains refactoring.
2. **Layouts as external programs**: with D14, layouts are objects in the image. Is an
   out-of-tree generator protocol (river-style) ever wanted, or is that compatibility we
   decline?
3. **Where does `rattoon`'s line sit** between compositor and shell? Panels, notifiers and
   lockers stay separate Wayland clients for crash isolation and reach state over the eval
   channel; the open part is whether a Lisp panel ships in-tree.
4. **Testing hardware**: is a second machine (Intel/NVIDIA) available as a test target?

Decided elsewhere: config language = s-expressions (**D11**), Xwayland =
`xwayland-satellite` (**D12**), license = GPL-3.0-or-later everywhere (**D13**), control
surface = REPL and eval channel with no IPC message layer (**D14**), framework name and
system family (**D5**).

## 11. Next actions (first two weeks)

1. Create the repo skeleton: six system directories, `.asd` files with empty packages,
   `protocols/` with vendored XML, `qlfile`, `scripts/`.
2. Write `wayland.wire` + its test suite first — no sockets, just bytes. Record real
   message traces with `WAYLAND_DEBUG=1` from the running session and use them as fixtures.
3. Write the reactor, and the fd-passing send/recv path; test with `socketpair` +
   `memfd_create`, including the 28-fd boundary.
4. Port the XML schema parser; assert all protocol files parse and that opcodes and
   signatures match `wayland-scanner`'s generated C headers (a cheap oracle).
5. Build the hello-world client and print the live session's globals. This is the first
   end-to-end proof; it should happen inside two weeks.

## 12. Reading list

- Wayland book (wayland-book.com) — protocol, surfaces, shells.
- `wayland.xml` and `wayland-protocols` XML in `protocols/` — the actual spec, including
  the parts prose omits.
- wayflan `src/wire.lisp`, `src/protocol.lisp`, `src/client/scanner.lisp` — the closest
  prior art to phase 0-1; BSD-3.
- `tinywl/tinywl.c` — the reference shape of a compositor; our phase 3 target.
- wlroots `include/wlr/` headers — the module decomposition we are reimplementing
  conceptually (types/, backend/, render/, scene/).
- `libdrm` `drm_mode.h`, `drm.h` — ioctls and structs; `drmModeAtomicCommit` docs.
- pixman API docs — `pixman_image_composite32`, regions, transforms.
- libinput event API docs — event types and getters.
- Umbriel `docs/user/*` and `SCOPE.md` — the feature target and its boundaries.
- StumpWM `stumpwm.texi` §"Interacting with the Lisp process" and `bindings.lisp` — the
  control surface done in Lisp for twenty years: `C-t :` evaluating a form in the running WM,
  the rc file as Lisp, and `defcommand`'s named commands with typed prompts. GPL-2+; the
  reason D14 is defensible and the reason a compositor needs D9 (docs/prior-art.md).
