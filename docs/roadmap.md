# Roadmap — task-level checklists

`PLAN.md` §5 states scope and gates. This file is the working list: ordered tasks, the
demo that closes each phase, and the rules for re-planning when reality intervenes.

Effort is in focused weeks (≈30 productive hours). Treat the numbers as a hypothesis to
revise after each phase, not a promise.

---

## Principles

1. **Walking skeleton.** From phase 0 there is always something runnable: a client that
   lists globals, a server that serves a client, a compositor that shows a window.
2. **Gate before next phase.** A phase is done when its gate passes on a clean checkout,
   not when the interesting part is written.
3. **One demo per phase**, recorded, because motivation is a resource.
4. **Every bug fixed at the layer that owns it.** No protocol workarounds in `rattoon`.
5. **No speculative abstraction.** The framework grows because a compositor needed a
   module, not because wlroots has one.

---

## Phase 0 — Protocol core and a hello-world client (4-6 weeks)

**Skeleton** (`scripts/`): `run-tests.sh`, `capture.sh`, `purity-check.sh`; `qlfile`;
empty `.asd` per system; `protocols/` populated with pinned XML.

`wayland.wire`
- [ ] 64 KiB in/out rings with partial-message handling (partial-message handling
      and buffer growth are done in `wayland.io:pump`; the fixed-size rings and the
      out-buffer high-water mark belong with the reactor)
- [x] header encode/decode; size/opcode split; alignment assertions
- [x] encoders/decoders: int, uint, fixed, string, object, new_id, array
      (fd argument bookkeeping included)
- [x] `sendmsg`/`recvmsg` with `SCM_RIGHTS`; fd queue; 28-fd flush ceiling; `MSG_CMSG_CLOEXEC`
- [ ] `MSG_CTRUNC`, missing-fd, surplus-fd handling (all ⇒ error + close)
      (`MSG_CTRUNC` and missing-fd are done and tested; surplus-fd waits for the
      protocol layer that knows how many descriptors a message declares)
- [ ] `WAYLAND_DEBUG`-compatible trace logging
- [x] unit tests: byte-exact vectors, roundtrip property tests, boundary sizes
- [x] fuzz harness: 10^6 cases through the header decoder, real message schemas and a
      `socketpair`; no crash, hang, unbounded allocation or descriptor leak (`scripts/fuzz.sh`)

`wayland.reactor`
- [x] epoll wrapper (`epoll_create1`, `epoll_ctl`, `epoll_wait`) via CFFI; level-triggered
- [x] fd sources with read/write interest toggling; hangup and error reach the callback
- [x] timerfd timers with nearest-deadline timeout computation; repeating timers
- [x] eventfd wakeups + command queue (for threads, REPL and the control channel later)
- [x] signalfd for `SIGCHLD`/`SIGTERM`/`SIGUSR1`; `SIGPIPE` ignored
      (SBCL's process objects reap children; rattoon's Xwayland supervisor uses them, D262)
- [x] idle callbacks; dispatch-order tests
- [ ] re-entrancy guard is tested; the 50 ms watchdog log and the per-cycle dispatch
      budget arrive with the connection layer that can attribute a slow cycle

`wayland.protocol`
- [x] XML → CLOS schema (protocol, interface, request, event, arg, enum, entry)
- [x] interface registry, version/since metadata, opcode assignment, libwayland signatures
- [x] parse every vendored XML file (69); compare opcodes, signatures and object types
      against `wayland-scanner private-code` as an oracle
- [x] `define-interface`, `define-request`, `define-event`, `define-enum` macros
- [x] ASDF component `:wayland-protocol` generating those forms from XML at build time
      (`cl-wayland-asdf`), used by `cl-wayland-protocols`
- [x] a change to the schema or the generator re-generates every declared protocol
      (`input-files` includes `schema.lisp`/`codegen.lisp`, D16)

`cl-wayland-client` (minimal)
- [x] connect (`WAYLAND_DISPLAY`, absolute paths, `$XDG_RUNTIME_DIR` default)
- [x] proxy table, ids, `wl_display.get_registry`, `sync`/roundtrip
- [x] `demo-globals` that prints the live session's globals
      (system `cl-wayland-client/demo`; output is byte-identical to `wayland-info`
      on a live session, verified 2026-11-25: 55 globals)

- [x] `scripts/gate.sh`: runs the Rove suite, compiles every vendored protocol,
      diffs `demo-globals` against `wayland-info`, runs the fuzzer for 10^6 cases
      and reports purity; exit 0 pass, 1 fail, 2 clauses unmet. All five clauses
      pass (2026-11-25).

**Gate:** unit + fuzz suites green; all protocols compile; `demo-globals` output equals
`wayland-info`; fuzz 10⁶ iterations with no crash/hang/leak.

**Demo:** globals of the running session, dumped from a Lisp REPL.

---

## Phase 1 — Server core (4-6 weeks)

- [x] socket creation: `$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY`, lock file, perms, `accept4`
      (`flock` on `<socket>.lock`, socket 0700, lock 0600, stale socket removed under the lock;
      D20)
- [x] `SO_PEERCRED` capture and validation; structured client log
      (uid checked at accept; pid/uid/gid kept and logged per client)
- [x] `wl_display` object, id 1; client id allocation; server id range
      (one table per connection in `wayland.object`, lowest free id, both ranges; D19)
- [x] per-client object table; `new_id` validation
      (range, unused, and only in a request that declares one)
- [x] `wl_global` add/remove; `bind` with version negotiation; initial-event ordering vs
      `sync` (globals in registration order; `done` queued when the batch ends)
- [x] resource lifecycle: destroy request, destructor events, `delete_id`, id reuse
- [x] `wl_display.sync` → `wl_callback.done` after batch
- [x] `wl_display.error` + disconnect policy; all error codes
      (0 invalid_object, 1 invalid_method, 2 no_memory, 3 implementation; never a debugger)
- [x] flush batching, backpressure, `EPOLLIN` gating
      (one `sendmsg` per flush over the whole buffer; above a 64 KiB watermark interest drops
      to write-only until it drains.  `writev` proper is not needed for one contiguous buffer)
- [x] `teardown-client`, idempotent, reverse-order destruction
- [x] fd hygiene: everything `CLOEXEC`, nothing leaked on teardown
- [x] tests: dummy globals + `wayland-info`; bind/destroy/rebind across versions; kill-mid-request;
      10k connect/disconnect with flat RSS and fd count
      (`wayland.test.server`, 27 tests; `scripts/soak.sh`)
- [x] an independent C client that binds, destroys and re-binds
      (`tests/c-client/wayland-probe.c`, `scripts/c-probe.sh`: libwayland-client, version
      gating, and `delete_id` proven by the released id coming back)
- [x] a fuzz *client* against the server: random and adversarial messages over 10^6
      connections, asserting the server never crashes, wedges, leaks or answers malformed
      (`tests/fuzz/client-fuzz.lisp`, `scripts/fuzz-client.sh`, 42 s for 10^6)

**Gate:** `wayland-info` exits 0 against our server; soak test flat; fuzz client cannot
crash or wedge the server.  All three are `gate.sh` clauses (6, 7, 8) and pass, plus an
independent C client as clause 9.

**Demo:** `wayland-info` talking to a Lisp server.  Done: `./scripts/wayland-info-server.sh`,
or `(wayland.server:make-demo-display)` from the REPL plus
`(wayland.server:run display)`.

---

## Phase 2 — Core globals, shm, headless, pixman (6-8 weeks)

**Status: phases 2a and 2b landed.** `wl_shm`, the `wl_compositor`/`wl_surface` core state
machine, the headless compositor, the pixman renderer, readback, regions, transform and buffer
scale, damage tracking with buffer age and opaque culling are in, as is the scene graph (PHASE
3c landed it early). Gate clause 10: a libwayland shm client draws through our compositor and
the captured frame matches, pixel for pixel; gate clause 19: the same client at buffer scale 1
and 2, with 90- and 180-degree transforms, and an incremental frame that equals a full repaint.
The ticks below say which is which.

`cf.types.compositor`
- [x] `wl_compositor.create_surface`; the surface state machine's core
- [x] `create_region` and `wl_region` ops (phase 3b: real clients create regions before they
      map; the set arithmetic is in `wayland.server` and tested)
- [x] surface pending/current state: attach, damage, commit, frame callbacks
- [x] input regions acted on: hit testing honours them, and an empty region makes a surface
      click-through (phase 3c, D31.4)
- [x] opaque regions acted on: an opaque surface culls what is under it (phase 2b, D48)
- [x] transform, scale, buffer scale (phase 2b, D49)
- [x] `commit`: apply, release the replaced buffer, hand damage to the compositor
- [x] `wl_surface.frame` → `done` after presentation, never at commit
- [ ] error cases: no role, invalid scale, invalid transform, bad size (2b)

`cf.types.shm`
- [x] pool fd → `mmap` (`PROT_READ`), descriptor closed with the pool object; buffers keep the
      mapping alive, the last buffer unmaps it
- [x] `wl_shm_pool.resize` (phase 3b)
- [x] `create_buffer` with the §3 validation (stride, offset, 64-bit bounds, dimensions)
- [x] format table + `wl_shm.format` ordering (`argb8888`, `xrgb8888`)
- [x] `wl_buffer.destroy` / `release` exactly-once
- [ ] truncation/SIGBUS study + opportunistic `F_SEAL_SHRINK` (phase 6)
- [x] the first real client found two of our bugs here: the fd wire format (zero octets, not
      four) and the pool/buffer lifetime rule

`cf.backend.headless`, `cf.render.pixman`, `cf.render.damage`, `cf.scene` v0
- [x] headless output at configured size; frames driven by commit (an idle per reactor cycle)
- [x] pixman target, `OVER`/`SRC` chosen by format, premultiplied ARGB, buffers read in place
- [ ] clip regions, scaling, transforms (2b)
- [ ] damage region per output, buffer age, partial repaint (2b)
- [x] scene v0: `buffer`, `rect` and `image` nodes, a root per output, stacking order and hit
      test (phase 3c, D31); damage and culling stay 2b
- [x] window placement: a cascade by default, `cf:on-new-toplevel` to replace it (D31.2)
- [x] a drawn cursor: an arrow as an `image` node composited last, moved by injected motion,
      never hit-tested (D31.6)
- [x] `read-pixels` (`frame-pixel`, the target's octets) → PNG writer

`cl-wayland-client` (complete)
- [ ] all argument types incl. fd receive; event dispatch; hooks
- [ ] connect to a real compositor; bind `wl_compositor`/`wl_shm`; allocate a pool; draw

**Gate:** `weston-simple-shm` renders into the headless backend and the PNG matches the
reference within tolerance; surface-state trace tests pass; malicious-pool tests pass.
Done in phase 3a for the first half (a real client draws through us; the pixel assertions are
structural rather than hashes, which is still the choice after 2b -- clause 19 asserts the
quadrants each scale and transform implies), and completed by clause 10's frame and clause 19's
scale/transform/damage checks; surface-state trace tests and the malicious-pool cases are in
`wayland.test.server`.

**Demo:** a client's pixels in a PNG, produced with no libwayland in the process.

---

## Phase 3 — `cl-tinywl`, nested (3-4 weeks)

**Status: phase 3a landed (xdg-shell toplevels), 3b landed (seats and input), 3c landed (the
scene: placement, hit testing, click-to-focus, a drawn cursor), 3d landed (grabs and
keybindings), 3e landed (the client library completed, and a nested session that draws and
takes input), and the exit slice landed (`cl-tinywl` itself: the parity script runs it headless
and nested).** The v1 state machine is in
`cl-wayland-server/src/xdg-shell.lisp` and the policy seam is `cf:on-new-toplevel`. Gates:
clause 11 `./scripts/xdg-shell-gate.sh`, clause 12 `./scripts/seat-gate.sh`, clause 13
`./scripts/scene-gate.sh`, clause 14 `./scripts/grab-gate.sh`, clause 15
`./scripts/nested-gate.sh`, clause 16 `./scripts/tinywl-parity.sh`, clause 17
`./scripts/popup-gate.sh`, clause 18 `./scripts/focus-gate.sh`. A nested window on a foreign
compositor is open below.

`cf.types.subcompositor`
- [x] `wl_subcompositor` and `wl_subsurface` (D177): the role, the parent link and the
      protocol's two error codes, the committed position and the stacking order among
      siblings and the parent
- [x] the commit rule: a sub-surface that behaves as synchronized -- its own mode, or a
      parent's -- caches its state and waits for the parent's commit, recursively; a
      desynchronized surface applies at once, and `set_desync` applies what was waiting
- [x] the double buffer on the *parent*: `set_position`, `place_above` and `place_below`
      take effect at the parent's commit, and a new sub-surface is added there too
- [x] destruction: the role object, the parent and the surface each unmap or detach
      immediately, and a surface's node is forgotten with the role
- [x] the framework's scene: a sub-surface is a root-level node whose run is gathered
      around its parent's node every frame, so the window's place stays the compositor's
      and the child's is the protocol's; visibility follows the parent's
- [x] `scripts/subsurface-demo.sh` draws a window with a child surface inside it, above
      or below, synchronized or not
- [x] swaylock runs: `wl_compositor` v4 landed with D178, so the lock surface and its
      indicator sub-surface are drawn by a third-party C client

`cf.types.xdg-shell` (core)
- [x] `xdg_wm_base` ping/pong; error conditions (`role`, `defunct_surfaces`)
- [x] `xdg_surface.get_toplevel`, initial configure after initial commit, `ack_configure`
      (serial bookkeeping, `invalid_serial`, `unconfigured_buffer`, `already_constructed`,
      `defunct_role_object`)
- [x] `xdg_toplevel` configure size/states, title, app_id, min/max, close
      (`configure_bounds`/`wm_capabilities` wait for a higher version; the global is v2,
      whose only addition is the tiled state values, D262)
- [x] `move`/`resize` requests with serial validation, and grabs behind them (phase 3d, D33)
- [x] `set_activated` driving a configure with the `activated` state (focus and click-to-focus
      call `set-toplevel-activated`, and the gate asserts the state array either way)
- [x] `xdg_popup` + `xdg_positioner` at v1 (phase 3f, D44): placement by the positioner's
      rules against a compositor-supplied box, `popup_done`, topmost-popup ordering, and an
      explicit grab dismissed by a click outside or by Escape. `reposition`/reactive positioning
      and v3+ wait for a version bump (phase 6)
- [ ] `cf.types.xdg-shell`: map/unmap events, layout placement, activation policy

`cf.types.seat`
- [x] capabilities; keyboard/pointer objects; enter/leave (`wl_seat` v5, D27, D237)
- [x] keymap memfd + `repeat_info`; modifiers; key events (D28)
- [x] pointer motion/button/axis; `set_cursor` accepted and recorded
- [x] a cursor actually drawn (phase 3c: the built-in arrow; client cursor *surfaces* and
      theme shapes are phase 5)
- [x] focus, and `set_activated` on focus change (`cf:focus-surface` → `seat-focus-changed`)
- [x] click-to-focus, and pointer focus that follows the pointer (phase 3c, D32)
- [x] interactive move and resize grabs, started from a validated serial (phase 3d, D33)
- [x] a keybinding table consulted before the client; Alt+Esc and Alt+F1 as defaults (D33)
- [x] focus stack (phase 3g, D45): `cf:compositor-focus-stack` is history in
      most-recently-focused order, Alt+Tab rotates it (and raises), a closing window hands the
      keys to the next in it, and popups push the window they belong to rather than entering
- [x] a *visible* switcher (phase 3i, D51): the scene's overlay root plus a text node in a
      built-in 5x7 font (`cf.font`), `cf.switcher` listing the focus stack from its tail, Tab
      walking it, and the release making the one focus-and-raise call the cycle makes
- [x] a thumbnail in a switcher row (D52): a snapshot of the window taken once, at the
      resolution the row shows it at, so a repainting client cannot repaint the panel
- [ ] `xdg_activation`-style "demands attention", and a live preview rather than a snapshot
- [x] clamping: a resize stops with the dragged edge at the output's border and the opposite
      edge anchored, and every window is re-clamped when the output shrinks (D46)
- [x] edge-anchored resizing (D53): the dragged edge is placed from the size the drag asked for
      on every motion, so a top/left drag follows the pointer, and the anchor is made exact again
      when the client answers; Escape-to-cancel bound by default is still open
- [x] popup grabs: owner-events, dismissed by a press outside the stack or by Escape (phase 3f)
- [x] grabs: `begin-move`/`begin-resize` from `move`/`resize`, serial validation (phase 3d, D33)
- [x] `wl_pointer.frame`, `axis_source`, `axis_stop`, `axis_discrete` and
      `wl_seat.release` (D237): the version-5 half of the pointer, so a client that
      batches a gesture until the frame applies it -- kitty's wheel was the one that did not
- [x] the key table covers the keys a session needs, and `tests/unit/input.lisp` asserts it: TLDE
      (between Escape and 1) was missing, so `` ` `` and `~` could not be typed at all until 3h
- [ ] F5–F12 and the numeric keypad are not in the table either (no terminal needs them, and a
      key that is absent cannot be bound either)

`cl-wayland-client` (phase 3e, D34)
- [x] event classes for surfaces, regions, buffers, seats, devices and xdg-shell, chosen by
      wire interface name on `bind` and on server-chosen ids
- [x] `wl_compositor.create_surface`/`.create_region`; `attach`/`damage`/`frame`/commit/
      `set_*_region`/`set_buffer_scale`/`set_buffer_transform`/`destroy`; `wl_region`; `wl_buffer`
- [x] `wl_shm.create_pool` with a descriptor (D23), `wl_shm_pool.create_buffer`/`.resize`,
      a client pool (memfd, mapping) and buffer records with bounds-checked pixel access
- [x] `wl_seat.get_pointer`/`.get_keyboard`/`.get_touch`/`.release`;
      `wl_pointer.set_cursor`/`.release`; `wl_keyboard.release`; `wl_touch.release`
- [x] `xdg_wm_base.get_xdg_surface`/`.pong`/`.destroy`; `xdg_surface.get_toplevel`/
      `.set_window_geometry`/`.ack_configure`/`.destroy`; `xdg_toplevel.set_title`/`.set_app_id`/
      `.destroy`; `ping` answered with `pong` by the library
- [ ] a client-side cursor surface and theme shapes (phase 5)
- [ ] an event-driven nested demo binary (needs a window on a live session, so it needs its own
      authorization)

`cf.backend.nested` (phase 3e, D34)
- [x] output = parent `wl_surface` (xdg_toplevel when the parent offers xdg-shell) + two shm
      buffers, rendered into directly and attached with a full damage
- [x] input = parent `wl_seat` pointer/keyboard events → the same `cf:inject-*` calls a test uses;
      evdev codes translated through our key table, modifiers recomputed from our keymap
- [x] parent `wl_surface.frame` → our frame clock; a frame with no free buffer is deferred, not
      queued; `wl_buffer.release` re-arms
- [x] teardown: destroy the parent's window, unmap, close both displays, no descriptor leak
- [x] resize when the parent configures (D37: output, scene and buffers follow it)
- [x] scale from the parent output: its `wl_output.scale` is read after the first
      roundtrip and becomes the inner output's scale, so a nested session on a scale-2
      parent draws at density 2 instead of presenting a scale-1 buffer to be stretched
      (the "blurry nested window", D208).  The adopted scale is told to the parent's
      `wl_surface` before the buffers are made, which is what keeps the window the size
      it was configured at and its damage whole -- missing that was D213's two
      regressions, a doubled waybar and cursor trails -- and the registry is read to the
      end before the binds are chosen, so a parent that announces `wl_output` late still
      yields a scale and a seat.  Still open: more than two buffers; a merged reactor
      wait; fractional scale from the parent

`cl-tinywl` (the exit slice, D36)
- [x] the parity table in `PLAN.md` §7, as built — the table now records the real names
- [x] policy: `on-new-toplevel` (origin placement), `focus-toplevel`, `desktop-toplevel-at`,
      `begin-interactive` + `edges-at`, `on-pointer-button` (Alt+left moves, Alt+right resizes)
- [x] keybindings: `Alt+Esc` (closes the clients, then quits), `Alt+F1`
- [x] a session in either mode (`tinywl:start`/`advance`/`run`/`stop`) and `(tinywl:main)` with
      `--headless`/`--nested`/`--parent`/`--size`/`--display`
- [x] a client's `set_cursor` surface is not drawn as a window (phase 5 draws it properly)
- [ ] a `save-lisp-and-die` binary and an `sbcl --script` launcher (packaging, not behaviour)
- [ ] kitty as the demo client: it needs the EGL/GLES path, so it arrives with phase 4; the
      parity gate uses weston's clients, which draw through shm

**Gate:** clause 16, `./scripts/tinywl-parity.sh` — the parity script run twice, headless with
injected input and nested inside another compositor, with two real clients and the clauses
PLAN §5 lists (placement, click-to-focus, typing to the focused window only, drag, edge resize,
Alt+F1, Alt+Esc, an ordered `WAYLAND_DEBUG` stream).

**Demo:** `cl-tinywl` in a window, with a client inside, moved/resized with the mouse. The
parity gate does exactly this in one image. Running it on a live session is a separate,
explicitly authorized step (it maps a window on the user's desktop).

---

## Phase 4 — DRM dumb buffers, libinput, sessions (6-8 weeks)

`cf.session`, `cf.backend.drm`
- [x] libseat: `open_seat`, `open_device`, `close_device`, `disable_seat` acknowledgement,
      enable/disable state machine; seatd and logind both compiled in (D56)
- [x] switch callbacks: a card opened through the seat, given back on disable and taken again
      on enable with the screen it remembered (D59)
- [x] switch callbacks exercised live: VT away/back from a compositor that owns one --
      live on 2026-11-27 with `Ctrl+Alt+F1`/`F2` and in clause 25's round trip (D60)
- [ ] fallback direct VT path (`VT_GETSTATE`/`VT_ACTIVATE`, `KDGKBMODE`)
- [x] resources/connectors/encoders/CRTCs; preferred mode; each CRTC's current scanout (D54)
- [x] `SETCRTC`, `SET MASTER`, and the saved state put back on close (D55)
- [x] dumb buffers: create/map/addfb (D54)
- [x] double buffering: two buffers, present waits for the flip that retires the frame (D55)
- [x] per-buffer damage history: each scanout buffer repaints what changed since it was last
      shown, and a frame with nothing to show does not flip (D61; measured on `card1` 2026-11-27:
      896 of 8,294,400 pixels on a steady frame, 30 checks, 0 failed)
- [ ] triple buffering
- [x] `PAGE_FLIP` + `read()` of the kernel's completion event; monotonic sequences and
      timestamps checked (D55)
- [ ] frame callbacks with the kernel's real timestamps
- [x] VT teardown and restore on every way out (`Alt+Esc`, SIGINT/SIGTERM/SIGHUP) (D59)
- [x] VT switch away/back observed live: 19 checks with `CL_DRM_SWITCH_VT=1`, then by hand
      with the compositor's own keys (D60)
- [x] hotplug: a pulled cable gives the screen back and keeps the card, a returned one is
      reprogrammed with its own mode (D62, polled -- no udev). Walked 2026-11-27 on `card1`:
      several pull/replace cycles, the desktop back with its windows each time. The poll is
      patient with the kernel's own re-probe (D239): an undecided connector is not news, the
      screen is given back on the second consecutive "gone" rather than the first, and a
      rewritten mode list does not re-program a screen whose mode is still on offer -- a VT
      switch back used to be a second of black for exactly those three reasons. A refusal
      that used to be swallowed is one log line per reason (`vt-note-reprogram-failure`,
      D238)
- [x] multi-output in the framework: several outputs sharing one scene, each with its own
      target, damage, scale, usable area and cascade; windows placed on the output under the
      pointer, per-output fullscreen, screencopy, session lock and `wl_surface.enter` (D181)
- [ ] a second connector driven by a real card, and an output re-layout on a connector change
- [x] suspend/resume: found from the `CLOCK_BOOTTIME`/`CLOCK_MONOTONIC` gap, full repaint
      after it, CRTC verified and reprogrammed if needed, input reopened (D63). Walked
      2026-11-27: several suspends, the desktop fully redrawn each return

`cf.backend.libinput`, `cf.input` (xkbcommon)
- [x] libinput context: udev (assign seat, hotplug) and path (add by name) (D56)
- [x] the seat's pause is the driver's pause: a driver given a `:session` is suspended
      across every disable and resumed after every enable by `start-input` itself, so a
      compositor cannot forget the pair and lose its pointer and keyboard on the first VT
      switch back (D238)
- [x] keyboard and pointer decoding; per-device settings (tap-to-click, natural scrolling) (D56)
- [x] natural scrolling only on devices with gestures, so a wheel keeps libinput's
      direction; `Print` writes a PNG of the frame (D76)
- [x] a session's own acceleration speed and profile and its scrolling direction: the
      settings are written to every pointer as it arrives and to the ones already open,
      which is why the driver keeps a reference to each device (D194)
- [ ] touch and switch decoding (gesture and tablet tool/pad decoding landed, D269, D271)
- [x] xkb keymap compile, state, mods, keysyms, repeat (D57)
- [x] keymap memfd to clients: the rules-compiled map, parsed back and by a real client (D57)
- [ ] device-specific keymaps (one layout per seat today)
- [x] software cursor in the scanout buffer (D58)

**Gate:** the PLAN §5 phase 4 list — TTY session, VT switch, hotplug, 4-hour soak
(D88: 961,399 frames at 60.00 fps, flat RSS), resume.

**Demo:** a real session on a real TTY with no X, no Wayland, no EGL.

---

## Phase 5 — GPU (5-8 weeks)

- [x] the renderer interface `cf.render`: renderer and target objects, drawing generics,
      shared transform geometry, regions (D69, 5a)
- [x] a surfaceless EGL context and the driver's dma-buf formats/modifiers (`cf.render.gles2`, 5a)
- [x] GLES2 entry points from libGLESv2, EGL extensions through `eglGetProcAddress` (5b)
- [x] two shader programs: a solid colour and a premultiplied texture with an opaque flag (5b)
- [x] texture upload from shm; FBO targets; damage scissor as scissor rectangles (5b)
- [x] targets over imported dma-bufs: the scanout buffer, drawn by the GPU (5c, D71)
- [x] imported dma-bufs from *clients* (5d, D72, D77): the global is advertised only when
      the renderer can import, the format/modifier list is the driver's own, the params
      state machine answers the XML's eight error codes, and the import is made once per
      buffer per renderer; `create` and `create_immed` both draw the client's pixels
      exactly where the reference renderer would, and `weston-simple-dmabuf-egl`'s own GBM
      buffers are drawn too (gate clause 29, 33 checks, D78)
- [x] a toolkit's preferred path at version 3: nautilus (GTK 4, Mesa EGL, its own GBM
      allocation) draws through a `DMABUF-BUFFER` at buffer scale 2, confirmed on VT 2 and
      reproduced headless (598,010 non-black pixels); its INT_MAX damage is clipped to the
      surface before scaling (D79)
- [x] `linux-dmabuf` feedback objects (D134): `get_default_feedback` and
      `get_surface_feedback`, the fd-bearing `format_table` (16-octet records, one memfd
      per object), `main_device` as the render node's own dev_t, and two preference
      tranches -- the plane's device with the `scanout` flag and the plane's list, then the
      sampling device with the renderer's wider list and no flag.  The global is offered at
      **5** (v5's modifier rule was already checked) and at **3**, with the deprecated
      events, when the session has no device to name.  A v4 client's format+modifier pair
      is checked against the union, `MOD_INVALID` always accepted.  `statx` and the kernel's
      `/sys/class/drm/<card>/device/drm/` give the two numbers (clause 29 runs
      `weston-simple-dmabuf-feedback` as its seventh case, 36 checks)
- [ ] the v6 sampling-device request: a `sampling` tranche flag, no `main_device`, and
      `set_sampling_device` -- only worth advertising if a session has more than one device
      to sample on
- [x] a refusal is classified by what it is about, not by the call that raised it (D134):
      ENOSPC -- the driver's "no VRAM or IOMMU space to pin the framebuffer" -- is `:room`,
      so the frame is lost and the same buffer is asked again, while EINVAL stays a verdict
      about that memory and is remembered (D121).  Measured on card1 at version 5: a
      fullscreen Vulkan client kept `direct=t` on 1460 of 1464 frames, and the two frames
      lost at engage were refused for room.  D135 added the same distinction one place over:
      a screen with nothing on it is `:empty`, not `:items` with a count of zero, so the
      menu's refusal is still news (the first card run of the popup measured the silence)
- [x] atomic KMS (5f, D83): properties read from the driver's own tables and cached by
      object *and* type, one request per modeset (connector `CRTC_ID`, CRTC `ACTIVE` and
      `MODE_ID`, primary plane `FB_ID` and both rectangles) tested with `TEST_ONLY` before
      it is committed with `ALLOW_MODESET`, one property per flip with
      `PAGE_FLIP_EVENT|NONBLOCK`, and the legacy `SETCRTC`/`PAGE_FLIP` path kept as a
      fallback whose reason is recorded on the scanout (gate clause 21's twelve atomic
      checks, on a card in use, without master; clause 22's committing half skips here)
- [x] the cursor plane (5f, D83): an ARGB8888 buffer at the driver's cursor size, filled
      from a client's shm image or the built-in arrow, positioned with the hotspot
      subtracted before scaling, hidden with `FB_ID` 0, and a pointer motion that costs a
      plane commit instead of a frame (`cursor=plane` in the frame log)
- [x] a pointer at any scale on the plane, in the smallest picture the plane takes (5h,
      D127): the image is pre-scaled into a 64x64/128x128/256x256 picture (D110's ladder)
      so the commit stays 1:1, a 16x16 arrow stops being committed as 256x256, a
      buffer-scale-2 or scale-2-output pointer reaches the plane instead of the frame
      (which was D112's deliberate gap), and a GPU pointer image outside the plane's rule
      is painted with a reason said once and `cursorbuf=` counting buffer replacements
- [x] the pointer is committed by the frame, not by the motion (5i, D128): a blocking
      atomic commit completes at the vblank that shows it, so per-motion commits starved
      the input loop (libinput: 581 ms behind); one commit per reactor cycle, at the
      position the burst ended on, `cursorwait=` in the statistics line
- [x] an **asynchronous** cursor update (5j, D129): the legacy
      `drmModeSetCursor`/`drmModeMoveCursor` pair, with the blocking atomic commit as the
      fallback chosen once and recorded; a frame that asks for the position the plane
      already has sends nothing, `cursor-moves` counts only sends, and the remembered state
      is forgotten when a VT switch re-programs the screen
- [x] **the latency arc closed on card1** (D129-D132, 811 frames of `--drm --scale 2`
      pixman): the pointer is on its plane with an asynchronous commit (`cursorwait=1.3ms`),
      a drag sends one configure per frame, the cable poll no longer probes a monitor
      (`hotmax` = the startup reprogram only), and no repair copies above 300k pixels
      remain (`dispmax` 352.3 -> 74.1 ms, libinput lag 297 -> 26-32 ms).  What is left is
      work, not a stall: a full repaint per resize step plus the first paint of a client's
      new 4K pool
- [x] a configure sent once per cycle, not once per motion (5k, D130): a resize asks a
      client to allocate a buffer the size of the window, so a drag at 1000 Hz was hundreds
      of allocations a second and caught up with the hand only after it stopped;
      `REQUEST-CONFIGURE` sends the newest size at the end of the cycle, and
      `TOPLEVEL-WANTED-SIZE` keeps a focus change from undoing a pending resize
- [x] the hotplug poll asks for the current connector state, not a probe (5l, D131): a
      monitor re-read is an EDID read over I2C and measured 185 ms of a 198 ms cycle on
      card1; `hotmax=` in the statistics line is what named it
- [x] a repair copy capped at a megapixel (5m, D132): the pixels come out of a
      write-combined scanout mapping, so a full-screen repair measured ~300 ms of a cycle
      where painting it costs ~16 ms; above the ceiling the frame paints the debt
- [x] per-buffer accumulated damage instead of a two-frame history (5n, D133): a frame that
      paints nothing does not flip, the front buffer does not move, and the other buffer
      falls three frames behind while having missed one band -- `req=full` on 5 of the
      seventh walk's 6 `chg=empty` full repaints, at buffer ages 3, 4, 5, 3 and 105; each
      buffer now owes the union of the changes since it was last drawn, an empty frame
      adds nothing, and a band is owed as a band; measured on card1 (eighth walk): 7 frames
      with a buffer >2 frames old went from 7 whole repaints to 0, `req=full` 10 -> 3
      (startup), painted pixels 19.8% -> 10.1% of a screen per frame -- and `draw` p50
      unchanged at 9.9 ms, because the old full repaint's cost was the client composite,
      not the fill
- [ ] a dma-buf pointer through that path too: the legacy ioctl takes a handle, and what it
      does with a tiled one is a measurement, not a guess -- today a GPU pointer image is
      still committed the blocking way
- [ ] overlay planes: the third kind is listed and typed, and nothing assigns one yet, so
      a fullscreen client still goes through the compositor's frame (direct scanout below
      is the other half of that question)
- [x] `EGL_EXT_image_dma_buf_import(_modifiers)` advertised and format/modifier lists queried (5a)
- [x] `wl_shm` → one texture per buffer, uploaded only where the client damaged it (5e,
      D81): a full repaint of an unchanged window reads no client memory at all, and a
      whole-buffer read is followed by a rectangle-shaped one (13,188 octets for a run that
      changes three rectangles, 23 calls, clause 27's eighth case -- twice, once with the
      client's buffer turned a quarter, which is the surface-to-buffer damage mapping)
- [x] a bound on that cache (5e, D82): a byte budget per context, least-recently-drawn
      first with the pass that is starting and the one before it exempt, given back through
      the same call a destroyed buffer uses -- eight buffers cycled under a three-buffer
      budget never held more than budget + one buffer (49,152 bytes), and the buffer drawn
      last was read once and then not at all (clause 27's ninth case)
- [x] direct scanout for fullscreen single-surface frames (D97-D126, measured on card1:
      891 of 893 frames for 30 s, then 1460 of 1464 at version 5 under D134) -- the engaging
      half
- [x] the disengaging half (D135): a menu over a directly scanned window is two things to
      draw, so the decision answers `:items`, the frame composites, and the client's
      framebuffer and import are given back and re-made when the menu closes.  Clause 29's
      eighth case runs the C fixture headless (9,600 menu pixels over the window's, none
      left after the dismissal), the unit suite pins the transition against a recording
      card, and **card1 measured it twice** (`/tmp/cl-wayland-popup-run.{19EpnR,b1xGXR}/`):
      1082 frames each, `flip=lost 0`, `cursor=plane` on every line; `direct=t` on every
      frame the compositor decided before the menu mapped (358-360), **0** after it, and
      every frame after the menu closed (360/359) -- the whole of the phase-5 sentence, both
      halves
- [x] equivalence: the same scene on both renderers, compared exactly -- seven cases plus
      the upload cache and its bound, byte-identical (gate clause 27, D70, D81, D82)
- [x] a buffer's debt is copied from the other scanout buffer, not re-composited, so a
      repair reads no client's live buffer; `cpy=` in the frame log (D74)
- [x] and only the part of it the frame will not paint, so an animation copies nothing
      (D75)

- [x] the frame cost, measured (D136): `scripts/perf-gate.sh` turns §9's thresholds into a
      gate (1080p at 1/5/20 surfaces, 4K, idle CPU, roundtrip; p95, both renderers, and the
      4K row enforced only where the GPU path is the promise), and `gpu=` in the frame log
      reports what the card spent on a frame through `GL_EXT_disjoint_timer_query`, absent
      rather than zero on a driver that cannot be asked.  Measured here: pixman 1080p
      0.55-0.70 ms p95, 4K 7.30 ms (reported); gles2 0.03-0.07 ms CPU (submission) with the
      card's own time in `gpu=` (0.029 ms for an 800x600 composite); idle 0.00 % CPU;
      roundtrip p95 16 µs; on card1 at 4K a full repaint is 3.1-4.2 ms of card time against
      0.1-3.7 ms of CPU, a partial 4K frame 0.1 ms on both
- [x] two debts the popup slice left (D136): three docstrings whose quotes ended the string
      early (`(documentation ...)` returned half a sentence in the shipped image), and a
      refused buffer kept after the client destroyed it (now pruned on the question)

**Gate:** phase 4 session on the GL renderer with measured frame/CPU/GPU times; dmabuf
clients render and fall back correctly -- one GL (`weston-simple-dmabuf-egl`,
nautilus/GTK 4) and one **Vulkan** (`vkcube`), because the toolkits' defaults moved; direct
scanout engages/disengages.  The dmabuf half is met at version 3 and completed at version 5:
all three third-party clients draw through dma-bufs, two of them in clause 29 automatically
(D78-D80), and a fourth reads feedback objects and allocates from the table (D134).  The
disengaging half of that sentence -- a menu over a fullscreen client, and `direct=` falling
back -- is measured too (D135): every frame before the menu mapped went to the plane, none
after it, and every frame after it closed, over two runs with no lost frame anywhere.
The measurement half of the first bullet is met (D136): the perf gate enforces §9 off-machine,
`gpu=` reports the card's own time, and the 4K session was walked on card1 -- so all three
bullets of phase 5's exit gate are met.

**Demo:** 4K session with the CPU near idle.

---

## Phase 6 — `rattoon` v1 (14-20 weeks)

Core
- [x] compositor object, named workspaces, a master/stack layout, and a headless session
      that takes real clients (D137); several outputs, each with its own regions and groups,
      from `add-output`/`remove-output` and the framework's outputs (D181)
- [x] nested and DRM sessions, the seat and device wiring, shutdown that gives the
      screen back, and a state file that remembers each output's workspace (D138)
- [x] a VT switch away and back leaves a session with a pointer and a keyboard: the seat's
      disable and enable are what suspend and resume the input driver, wired by the
      framework in `start-input` rather than by each compositor (D238).  What is still owed
      is the live walk -- away for a minute and back, away for ten (the idle policy's
      `blank`) and back -- with the switch's two new log lines read against the idle
      policy's, and with the pointer and a key pressed after each return
- [x] a window that does not take the size it was given at map is asked again on the commit
      that disagrees, once per size: a client that clamps is not fought over every frame
      (D241).  What is owed is the walk: launch Firefox onto workspace 2 and read whether
      it fills the frame now, or whether what is left is the clamp rather than the drop
- [x] a session whose loop wedges gives the keyboard back instead of taking the machine
      with it: a stall guard runs in a thread outside the reactor, and a loop that has not
      finished a cycle for `*stall-seconds*` ends the process -- the death is what closes
      the grabbed descriptors and returns `Ctrl+Alt+F1` to the kernel (D240).  What is
      owed is the walk: `--eval-deadline 60 --eval-socket`, send `(sleep 60)`, and read
      the log line just over 10 s followed by a `Ctrl+Alt+F1` the kernel answers.
      *Not covered:* a wedged runtime (stop-the-world GC), which needs a watchdog in the
      launcher, in another process
- [x] lisp config (D141, D183): `init.lisp` loaded and evaluated in `RATTOON-USER`, each
      component set by an ordinary function or macro (`set-default-layout`, `define-region`,
      `define-key`, `set-environment-variables` and the rest), a fresh configuration applied
      only when the whole file loaded, startup diagnostics that report and recover, and
      `--debug-config`
- [x] hooks and advice: `add-hook`/`remove-hook`/`run-hooks` with the six hooks (startup,
      reload, window map/close, group switch, focus), wired to their events with advice,
      and `advise`/`unadvise` (one piece per position)
- [x] plugins: `(load-plugin ...)`, `*plugin-path*`, one package per plugin, and
      `(plugin-unload "name")` -- hooks and advice are recorded with the source that
      installed them, so an unload removes exactly them and deletes the package (D188).
      *Not yet:* an ASDF system offered from the plugin directory
- [x] config reload: `(rattoon:reload-config)`, SIGHUP and a one-second write-date poll of
      the file; the previous file's keys, rules and settings are removed, then the file is
      evaluated into the running compositor (D188, D222)
- [x] config tooling: `(compositor-config-file)` names the file a session is running
      (D139, D188, D222)
- [x] a typical configuration ships in `rattoon/config/init.lisp` and is what a session
      with no user file reads; `SPAWN` starts the programs it binds and lists, and
      `--check-config` loads a Lisp file without starting a session (D190)
- [x] layout subclasses as the geometry extension point, an example plugin that carries
      one, and the extension API reference in `docs/config-and-control.md` (D199); a
      `define-layout` a file writes is registered when the form is evaluated, so a layout
      setter below it loads
- [x] package `rattoon`: exported command/query functions with docstrings and lambda lists;
      one path shared by keybindings, scripts and the REPL (D14, D200); advice no longer
      erases the documentation of the function it wraps
- [x] control channel (D201): the opt-in eval socket (`--eval-socket [PATH]`) at mode 0600
      with an `SO_PEERCRED` uid check, forms read by the reader and evaluated from a reactor
      command at the top of a cycle, a wall-clock deadline, errors as values (never the
      debugger), `--eval-read-only` as an advisory guard, peer/form logging, and a stale
      socket replaced while a live one is refused; plus `--slynk [PORT]`, an opt-in SLYNK
      server loaded on demand

Layouts
- [x] master/stack with configurable ratios and counts (D137)
- [x] layouts are per region, not per screen: a region tree, splitting and resizing, so an
      ultra-wide output runs two arrangements side by side (D143)
- [x] dwindle (follows the frame tree's splits) and floating (each frame's remembered
      rectangle) beside master/stack (D148)
- [x] monocle (one window, the group's frames behind it) and stacking (sway/ion3: every frame
      the region's size in a stepped pile, every client shown) (D148)
- [x] scrolling (niri's columns: the strip follows the focus, column width is the group's own
      setting) (D148)
- [x] one file per policy and a registry: `define-layout` makes a user's policy a
      configuration's `:type`, with `layout-frame-rects`, `layout-insertion` and
      `layout-display` as the three questions (D148)
- [x] scrolling consume/expel: merge a frame into the column before it, and split one out,
      as `consume-frame` and `expel-frame` a binding can call (D155)
- [x] a floating frame sits outside the group's tiled tree: it keeps its own cascaded
      rectangle, no policy divides the space for it, and it comes back out with the
      window it was made for (D156)
- [x] a floating window opens at the size its client asked for, is moved by Super and the
      left button, and is resized from an edge or corner; a client's own `xdg_toplevel.move`
      or `.resize` ends as the same rectangle (D158).  Which modifier it is, is the file's:
      `SET-DRAG-MODIFIER` moves the whole gesture, so a session nested inside
      a compositor that takes Super keeps it (D210).  The frames of a `:floating` layout
      move, resize and nudge the same way, and a frame's title bar focuses and raises its
      window and drags a floating one without a modifier (D250)
- [x] a client's own move or resize request on a *tiled* window is refused rather than run
      as a free grab: the arrangement owns a tile's rectangle, and a grab let the window
      slide out from under its frame's border until the release snapped it back (D211)
- [x] a dragged region boundary: Super and the left button on a split's line resizes the
      two sides as the pointer moves; the ratio is a proportion, so an output resize keeps
      it, and it is not saved because a region tree is configuration (D150)
- [x] a layout answers where its draggable lines are (`layout-boundaries`): dwindle answers
      with its frame splits, master/stack with the column divider, scrolling with the
      focused column's edge (D151, D152)
- [x] the master ratio and count, and the scrolling column width, are the group's own
      settings first and the layout's second, so a drag in one group leaves the others
      alone (D148, D152)
- [x] a keyboard command for a master ratio and a column width: a delta argument type,
      `adjust-master-ratio` and `resize-column`, both writing the group's own setting (D154)
- [x] a resize cursor over a boundary or a floating window's edge: the shape is chosen from
      the same hit test the press uses, shown while the modifier is held, and kept by a drag
      in flight; the scene's cursor image is replaceable and can outrank a client's (D159)
- [x] `cursor-shape-v1`, so a client can ask for its own arrow shape (D169)
- [x] a themed cursor: `SET-CURSOR`, with files Xcursor files read
      without a library, the picture chosen for the output's scale, and the built-in tables
      as the fallback for a name a theme does not carry (D197)
- [x] keyboard move and resize of a floating window: `move-floating` and `resize-floating`
      take a direction, a pixel step and whether to snap, and act on the focused window when
      it is floating; an edge that comes within the pointer's own tolerance of the region's
      edge lands flush against it (D160)
- [x] snapping a floating window to another window's edge or to a grid: a nudge lands flush
      against a neighbour, in line with one, or on the grid a binding names with `:grid`, and
      a window's edge beats the grid; the shipped map binds Super+Alt and an arrow to the
      nudge and Shift with it to the resize (D202)
- [x] move, resize, swap and focus bindings: Super with an arrow or the vim row focuses,
      Super+Shift swaps the focused frame with that neighbour, Super+Ctrl+h/l moves the
      divider and Super+r steps a scrolling column's extent, and Super+Alt nudges or
      resizes a floating window; a dwindle frame split's ratio has no command to bind
      (D191, D196, D202, D203)
- [x] per-group layout on top of the region's: a group carries its own rule, and a
      `SET-WORKSPACE-LAYOUT` by group name reaches both sides of a split; group names and
      switching (D148, D149)
- [x] per-output regions: `CONFIGURE-OUTPUT` and `DEFINE-REGION` with `:output` give one output its own tree,
      named after the connector a VT session programmed; an existing output the file does
      not name keeps its tree, a newly plugged-in one starts on one region, and a rule may
      name an output (D162)
- [x] an output name a binding can use: `:region` with `:output` means that screen's region,
      `:output` alone means its primary region, and the pair is checked against the file's
      per-output regions (D204).  Hotplug renders: an output is announced and withdrawn
      (D170), a running session can be given another output with its own tree and have it
      taken away (D181), and a VT session adds and removes a screen as a cable moves, with
      the tree the file describes for it (D192); a second physical monitor's walk stays a
      live harness
- [x] hotplug restore of group→output mapping: a vanished output's windows are
      remembered with the region and group they were in, a monitor that comes back gets
      them again and shows the group it was showing (D205).  A region tree stays out of
      the state file: the tree is the arrangement the configuration describes (D143),
      so that half of the item is dropped rather than reversed
- [x] config setters for a split screen and for a tag set: `define-region`, `define-split` and
      `(group ...)`, checked together as one tree (D149)
- [x] binding actions take keyword arguments, so `rotate-frame`, `focus-window`,
      `split-region` and the drag's `end-grab` are reachable from a key (D153)
- [x] a binding may name a region and a group, so a group can be switched on a named side
      of a split, and a delta argument moves a master ratio or a column width (D154)

Window management
- [x] two grouping models, chosen per region: `:desktops` (a client is in one group) and
      `:tags` (a client may answer to several, arranged differently in each) -- one membership
      relation with an exclusivity rule (D142)
- [x] group lifecycle per region: `:fixed` pre-defines the set and keeps empty groups,
      `:dynamic` creates one ahead of a launch and prunes a group that lost its last client
      down to a `minimum` -- one knob for both habits (D147)
- [x] frames hold 0..n clients with one shown: single windows, tabs, and empty slots a user
      splits before launching into them (D144)
- [x] a client is displayed once across all outputs, enforced where membership changes (D145)
- [x] the overview: every client of every group of every region, with the layout's own
      rectangles, selectable, draggable between layouts, closable -- as data and commands
      (D146)
- [x] the overview drawn as a grid of every group of every region: each group's arrangement
      scaled into its tile, a frame's window as a snapshot picture, empty frames as drop
      targets, and keys, click, drag and a close box acting on what is drawn; modal through
      the framework's switcher and pointer seams (D161)
- [x] an overview tile's tab strip and frame titles, a drag ghost, and an overview that
      follows a window closing while it is up: a stacked frame's tabs are a strip of
      segments along its bottom, each with its window's title and the shown one marked and
      clickable; a frame with one window puts its title over the picture; a drag carries the
      window's footprint under the pointer; and a window leaving its group rebuilds the
      overview instead of taking it away (D206)
- [x] an overview that draws a frame the way the screen draws it: the picture is the frame's
      content rectangle -- inside its border and its bar -- and a lone window's title is
      drawn in the bar and nowhere else, so titles switched off in the configuration mean no
      titles in the overview, and titles on are shaped at the bar's scaled size in the
      decoration's own family, with a close box scaled to the frame and drawn in the bar
      (D243). Owed: Super+o with `:bar :never`, with `:bar :always`, and a look at a dense
      grid to say whether a three-pixel title is worth drawing
- [x] a window's picture drawn from its surface tree -- the surface and its sub-surfaces, in
      the protocol's order, from the same draw items a frame draws -- so a client that paints
      its page into a sub-surface (a browser) has a picture instead of a title bar over a
      transparent hole; hidden nodes are drawn, and an item the renderer cannot read is left
      out rather than signalled (D245). Owed: Super+o and Alt+Tab with Firefox on workspace 2
- [x] an overview that yields a press the configuration has bound, so the console chord
      (Ctrl+Alt+F1..F12) and a screenshot binding still run behind it; everything else it
      still swallows (D244). Owed: Ctrl+Alt+F2 and the screenshot key with the overview up
- [x] an overlay's pictures drawn by the session's own renderer, so a dma-buf client has
      one in the overview and in the switcher, and a buffer that renderer cannot draw is
      no picture rather than a draw that stops at it; and a policy callback that signals
      is logged at :warn, not only recorded (D242). Owed: Super+o on a GPU session with a
      dma-buf client on screen
- [x] a window's first frame at its slot: the window is placed at the commit that asks it for
      its size, the initial configure carries that size, the frame's chrome is not drawn until
      the client's first buffer arrives, and the first *mapped* commit is where a window takes
      the keyboard -- so a terminal appears once, at its slot, instead of at its own default
      size for a round trip (D246). Owed: open a terminal in the session and look
- [x] window rules (app-id/title → region/group/layout/float): added with
      `add-window-rule`, applied when a window maps, first match wins, and a rule's layout
      goes to the destination group (D157)
- [x] window rules that name an output or a size, and `:reapply` for windows already on
      screen: `:output` and `:region` were already there (D162) and `:reapply` came with the
      reload work (D188), so the slice's remainder was `:size` -- a floating window's frame
      takes the size the rule names, a rule that names `:size` without `:float t` is a rule
      about a window the layout owns, and a `:reapply` rule resizes a window that is already
      floating (D207)
- [x] layer rules and exclusive zones (D180): `add-layer-rule`
      overrides the layer a layer surface asked for, and the region tree is rebuilt
      around the area the exclusive zones leave, so tiling, the cascade and fullscreen stop
      at a bar.  A rule may also name an output, ignore the client's zone, or hide the bar
      while a visible fullscreen window is on its output, its zone released with it
      (D189).  A layer surface's own popup can still be reordered by a later arrangement;
      pointer-reveal auto-hide and a number that overrides the client's zone are not
      implemented
- [x] focus policy, the click half: a press focuses the window under the pointer and
      raises it with its popups, and only for windows -- a layer surface is not lifted by
      a click (D172).  A raise stops at the top and overlay layers, so a click cannot put
      a window over a panel (D179).  Follow-mouse, click-to-focus as a *choice* and urgent
      hints remain
- [x] maximize and minimize (D186): a maximized frame fills the group's area with its
      neighbours hidden behind it, every tab of the frame is maximized together, and the
      xdg state and a bar's state follow; a minimized window leaves the arrangement (its
      space goes back to the others, as a close does), keeps running, and comes back
      through a binding, a bar's activate or an activation token.  Fullscreen is D181's
      per-output usable area.  Closing asks the client and killing ends its connection;
      the scratchpad keeps a window out of every arrangement and shows it as a centred
      floating frame over whichever group is selected (D187)
- [x] the default key map in the shipped configuration (D191): `focus-window` takes a
      screen direction as well as the layout order and reads the geometry, so the window
      above a stack is the one in that column; `move-window` swaps the focused window's
      frame with its neighbour, carrying the tabs and the maximized state and keeping the
      keyboard; `move-window-to-workspace` files a window into a name, an index or
      `:next`/`:previous`, following it or (`:follow nil`) not, and adds a tag in a
      `:tags` region; `create-workspace` and `delete-workspace` make and remove a group
      (an empty one -- a group holding windows is refused); `set-layout` and
      `cycle-layout` choose the policy and keep the gaps and margin.  All of it is bound
      in `rattoon/config/init.lisp`, which is also what a session with no user file reads.
      Moving a window to another output, and a default key for nudging a floating window,
      are not in the map
- [x] the keyboard follows the pointer when a file says so: `SET-POINTER` with
      `:focus-follows-mouse` and `:focus-delay` focuses the window under the pointer without
      raising it, and the delay restarts on every motion (D194)
- [x] the session's spacing: `SET-GAPS` is the gap and margin
      every layout takes unless it names its own, and an edited section re-spaces the groups
      already arranged (D195)
- [x] client-side decorations as a session setting: `SET-DECORATION :client-side t` answers
      every negotiation `client-side` and the frames follow the answer, so a desktop of
      header-bar toolkits gets no compositor bar; a reload re-answers the windows on screen
      (D195)
- [x] a scrolling column's width as a fraction: `:extent-presets` and `:default-extent` on the
      layout, the column's own extent on its frames, and `cycle-extent`/`set-extent` bound to
      keys, so one column can be a third of the screen and the next all of it (D196)
- [x] a modifier and the wheel: a scroll is named `ScrollUp`, `ScrollDown`, `ScrollLeft` or
      `ScrollRight` in the binding table, one gesture runs one command, and an unmodified
      scroll stays the client's (D196)
- [x] one card driving every connected connector (D192): with no `--connector` a VT
      session programs each connected connector as a screen of its own, borrowing the one
      descriptor DRM master belongs to; each screen has its own frame seam -- preparer,
      presenter, repairer and signal switch -- on the framework output; the connector poll
      runs once a second and re-lays the outputs out when a cable arrives or goes: a new
      screen takes the tree the configuration describes for it, a vanished one files its
      windows onto the first screen, and the rest are placed side by side again.  Still
      not there: a shared vblank across screens (each flip is waited for in turn), a
      hardware cursor plane on the second screen, a second physical monitor's live walk
      (only HDMI-A-1 is connected here; the one-screen VT path was walked on the real
      card), and a key that moves a window to another output

Protocols (PLAN §6 "phase 6" rows)
- [x] `wl_data_device_manager` v3 in `cl-wayland-server` (D64): the selection, offers, `accept`/`receive`
      with a descriptor crossing between clients, and a drag with `enter`/`motion`/`drop`/`finish` and
      serial validation. Published by the headless compositor, because GDK binds no seat without it.
- [x] primary selection (`zwp_primary_selection_device_manager_v1`) and
      `ext_data_control_v1`, sharing the seat's selections through the same source
      interface (D165); live wl-clipboard 2.3 copies and pastes both selections
- [ ] a drawn drag icon
- [x] `xdg-decoration` (D163)
- [x] `wlr-layer-shell` (D166): the manager and layer surface state machine, the
      configure/ack handshake, popup parenting, and a placement policy that honours anchors,
      margins, exclusive zones, the four layers and keyboard interactivity
- [x] `wl_compositor` v4 (`damage_buffer`): waybar, swaybg and swaylock bind version 4 and
      refuse version 3 (D178).  Damage in buffer coordinates is kept apart from
      surface-local damage until the commit, converted with the same transform table the
      renderer draws with, and clipped to the layout rectangle.  A buffer's pixels now
      outlive its `wl_buffer` resource while a surface still shows them, which swaylock
      needs and a real frame found (D178); waybar and swaybg are consumers still to run
- [x] `xdg-output` v3, `fractional-scale` v1 and `viewporter` v1 (D170): logical output
      rectangles and their resize updates, preferred scale in 120ths, and double-buffered
      crop/scale with the commit-time errors; the framework also announces and withdraws
      an extra output, though it still renders one scene
- [x] a fractional *output* scale (D235): 3/2 and friends as a positive ratio end to end,
      `wl_output.scale` its ceiling, the 120ths answer the real value, rounded device
      sizes and modes, a bilinear sampler for non-whole ratios, fractional Pango
      resolution, and no blurry text on the clients that speak fractional-scale
- [x] `cursor-shape-v1` (D169): the manager and per-pointer device, the enter-serial
      and focus gates, version-gated shapes, and a table of framework-drawn pictures
      with the scene's gesture override still winning; the tablet-tool half is served
      with proximity-serial gating since D271 (framework drawing for it is still open)
- [ ] `keyboard-shortcuts-inhibit`
- [x] `idle-inhibit` (D167): the manager and inhibitor state, surface-lifetime handling,
      and `cf:idle-inhibited-p`; the idle timer that will consult it is the session item
      below, because there is no timeout or lock flow yet
- [x] `presentation-time` (D168): the clock announcement, feedback armed by the next
      commit, a shared CLOCK_MONOTONIC timestamp, discard on supersession/unmap/destroy,
      and `sync_output` naming the compositor's output; refresh, retrace sequence and
      hardware flags are zero until a backend can prove otherwise
- [x] `wlr-screencopy` (D171): the manager and frame state machines, the buffer shape
      announcement with `buffer_done`, one copy per frame into the client's `wl_shm` buffer
      through a writable mapping of its pool, `copy_with_damage` reporting the whole
      rectangle, the two protocol errors, and the compositor's two answers (an output's frame
      size and scale, and its pixels).  A second advertised output answers `failed`, because
      only one scene is rendered
- [ ] `wlr-output-management` (basic)
- [x] `xdg-activation` v1 and `wlr-foreign-toplevel-management` v3 (D172): a
      display-wide, single-use, expiring token redeemed for a surface's activation; the
      manager and handles a taskbar binds, with title, application id, outputs, state and
      parent events and activate / close / fullscreen / maximize / minimize requests.
      Activate and close are real, and maximize and minimize reach the same layout hooks a
      client's own request does (D186); `set_rectangle` is stored and unused.
      `scripts/toplevels.sh` is the list/activate/close consumer
- [x] `ext-session-lock` (D173): the manager, the lock and the lock surface state
      machines; one lock at a time; the configure/ack handshake with the exact output
      size and the protocol's four surface errors; compositor hooks for the decision,
      the size, the committed surface and the unlock; and a framework policy that
      hides the session, draws the lock surface in the overlay above everything, gives
      the lock client the keyboard and restores the windows on unlock (D173).  The
      *flow* -- idle trigger, blanking, the lock request and its child, the unlock
      restore and the input policy while locked -- landed with D174; logind's sleep
      and session lock signals landed with D175 (the D-Bus client in `src/dbus.lisp`,
      the subscription in `src/logind.lisp`)
- [ ] `wl_touch` if a touch device is available

Decorations and text
- [x] `SET-DECORATION` and per-rule `:decoration` overrides: active/inactive border and
      background colours, width, corner radius, bar mode, height, font, title colours, tab
      width (D163).  The radius is checked and stored; the primitives that draw it are the
      item below.
- [x] a frame drawn: border, background and the shown client's title in one bar; content
      inset, focus colours, damage decided by the scene diff (D163).  The title is drawn
      with shaped text when `cf.text` is present and with the bitmap font otherwise.
- [x] tabs in the bar: several clients in a frame are a strip of equal-width tabs bounded
      to the tab's space with an ellipsis, the shown one accented, and a press selects the
      tab it lands on (D163)
- [x] `zxdg_decoration_manager_v1` in the server and advertised by the compositor, with
      `:bar :auto` reading the client's answer and laying the frame out again when it
      changes (D163).  What the protocol cannot do is make a toolkit drop the header bar it
      draws: GTK 3.24 sees the global and never binds it, so a window shows the compositor's
      bar and its own at once.  The answer is a rule -- `(add-window-rule :app-id "pavucontrol" :decoration
      '(:bar :never))` -- or `:bar :never` in `SET-DECORATION` for the whole session (D209)
- [x] rounded rectangle primitives in pixman and GLES2, antialiased and cached per size and
      radius, with radius 0 on the existing rectangle path (D163)
- [x] `cf.text`: Pango/PangoCairo shaped text as a cached image, at the output's scale, with
      fontconfig/FreeType/HarfBuzz underneath, an ellipsis at a maximum width, and the 5x7
      bitmap as the no-Pango fallback (D164)

Session
- [x] output power: a blank on the VT backend switches the screen off after the black
      frame and on again before the waking frame, by setting the CRTC's ACTIVE property --
      DPMS in atomic form -- while the mode, framebuffer and plane stay programmed;
      headless and nested keep the frame (D182, corrected by D185).  The first walk on a
      real monitor refused D182's legacy connector DPMS property with EINVAL, which is
      what the kernel answers to an atomic write of that property; the corrected commit
      then switched card1's HDMI-A-1 off and on for real -- the monitor powered down at the
      blank and came back as the lock started (`CRTC 108 ACTIVE 0/1`).
- [x] lock screen flow; idle timeouts; logind sleep/lid; child process supervision.
      *Landed (D174):* the idle clock and its two delays, the blank (a frame with no
      items, the pointer hidden, buffers still released), the lock request hook and
      rattoon's `SET-IDLE-POLICY`, `LOCK-NOW` command and lock-client launcher with
      this session's environment, the supervision that notices an exit, the unlock
      focus restore, and the locked-session input policy (no switcher, grabs or
      bindings; presses and keys to the lock surface; the pointer hidden; a drag
      cancelled).  `scripts/lock-demo.sh` is the consumer that drives the whole flow
      end to end.  *Landed (D175):* a D-Bus client spoken over the socket
      (`src/dbus.lisp`) and the subscription to logind's `PrepareForSleep` and the
      session's `Lock`/`Unlock` (`src/logind.lisp`); rattoon locks on sleep and on a
      lock request through the same path, and leaves the unlock to the lock client.
      *Landed (D176):* a delay inhibitor for sleep -- `NEGOTIATE_UNIX_FD` and
      `SCM_RIGHTS` in the D-Bus client, the descriptor taken when the monitor opens,
      released when the lock protocol reports the locked frame presented, taken again
      on wake, and given up after four seconds so a client that never paints cannot
      hold the machine.  *Landed (D184):* the lock client is an external program.  The
      documented path is `("swaylock" "-c" "101010")` on a real VT: swaylock locked the
      session, a wrong password was refused through PAM, the right one unlocked, and the
      compositor logged the client's exit after unlocking; a daemonizing client (`-f`)
      breaks that reading and is out of contract.  *Remaining:* the lid is not read
      directly, because logind reports it as a sleep or a lock request; the hold has not
      been exercised against a real suspend
- [x] screenshot tool: `scripts/screenshot.lisp` on `wayland.client`, run by
      `scripts/screenshot.sh`, writing a PNG of the first output or a region, with
      `scripts/screenshot-gate.sh` driving it as a separate process and checking the pixels
      (D171).  The portal's screencopy path, choosing among several outputs and the tool's
      product shape remain open

**Gate:** the daily-driver checklist in PLAN §5, phase 6 — a full week of real use.

**Demo:** the author's desktop for a week, with `rattoon` in the process list.

---

## Phase 7 — Parity and polish (open-ended, ordered by pain)

- [x] scene effects: offscreen passes and backdrop blur, soft shadows, per-node opacity
      (D251)
- [x] animated borders, unfocused dimming, dialog shades and scratchpad backdrops
      (D252)
- [x] rounded client clipping (D257)
- [x] other scene effects: named shader effect registry and presets (D258)
- [x] animation framework: curves (Bézier, spring, named), per-event tables,
      workspace, overview, window, minimize, focus and layer transitions (D251, D252)
- [x] per-node scale transforms and layout move/resize animations (D252, D253)
- [x] workspace `:reveal` wipe, renderer mesh warp and shadow lattice deformation (D253)
- [x] drag physics: elastic sheet over window content with clamped tuning (D252, D253)
- [x] HDR: colour management protocol, output metadata, tone mapping (D259).
      `wp_color_manager_v1` version 3 (parametric descriptions, predefined Windows
      scRGB/BT.2100, output and surface handles, feedback and info events), output colour
      descriptions exposed and changeable on framework outputs, and reference/GLES2
      gamut and transfer tone mapping through a per-item colour transform.  The DRM
      backend does not yet program the connector's `HDR_OUTPUT_METADATA` blob or
      `Colorspace` property, and rattoon has no configuration setter for an output's
      description; both are backend/config follow-ups to this slice.
- [x] VRR / adaptive sync, tearing control (D260).
      `wp_tearing_control_manager_v1` and `wp_tearing_control_v1` (one object per surface,
      double-buffered vsync/async hint, destroy reverts at the next commit), `adaptive-sync-p`
      on framework outputs with a live setter and a VT backend hook that programs the
      connector's `VRR_ENABLED` property, `:adaptive-sync` on `configure-output`, and
      asynchronous flips through `drm-scanout-present` on both the atomic and legacy paths
      with a fallback when the driver refuses one.  The presentation feedback's vsync flag
      follows the real retrace on a VT output.  Hardware exercise of VRR on a real panel and
      the async-flip capability of a specific driver remain a manual card run; the unit and
      protocol tests cover the state machine, property discovery and flag plumbing.
- [x] explicit sync (`linux-drm-syncobj-v1`) (D261).
      The protocol's state machine in `cl-wayland-server/src/sync-drm.lisp` implements
      `wp_linux_drm_syncobj_manager_v1` version 1, imported timelines with reference-counted
      handles, and one surface object per wl_surface; acquire and release points are
      double-buffered and validated at `wl_surface.commit` with the XML's six error codes,
      `conflicting_points` included.  The DRM backend in `cf.backend.drm` calls libdrm's
      timeline syncobj helpers through CFFI (no Rust shim was needed), and `cf.syncobj`
      binds them, marks linux-dmabuf buffers supported and advertises the manager only when
      both linux-dmabuf and timeline syncobjs are available.  A committed acquire point is
      waited once per commit before the frame samples the buffer; the release point is
      signalled once the buffer is released, after the renderer finishes when a frame has
      one pending.  `scripts/syncobj-gate.sh` exercises create/export/import/signal/wait on
      a render node (9 checks).  Known limits: the wait is a bounded CPU wait rather than
      an EGL native-fence wait, two separate imports of one client syncobj are not
      detected as the same timeline for `conflicting_points`, and a VT switch leaves old
      timeline handles inert rather than re-importing them.
- [x] Xwayland: supervise `xwayland-satellite` (needs `xdg-shell` + `wp-viewporter`, both
      above), `-listenfd` on-demand activation, `DISPLAY` for children, crash restart (D262).
      The compositor claims an X11 display lock and binds the filesystem and abstract
      sockets, passes them to `xwayland-satellite` as `-listenfd` file descriptors, and
      starts the satellite only when an X client first connects; a `(set-xwayland :enabled t)`
      setter controls it, children get `DISPLAY` (also published with `WAYLAND_DISPLAY`),
      a crashed satellite is restarted with backoff, and stopping or disabling releases the
      socket and lock.  `xdg_wm_base` is advertised at version 2, the minimum the satellite
      binds; `scripts/xwayland-gate.sh` exercises the real satellite and `xprop` on demand,
      after a crash and through teardown (16 checks).
- [x] pointer constraints (`pointer-constraints-unstable-v1`) and relative pointer
      (`relative-pointer-unstable-v1`) (D266, D267).
      `zwp_pointer_constraints_v1` version 1 adds `zwp_locked_pointer_v1` and
      `zwp_confined_pointer_v1`: one constraint per surface and seat
      (`already_constrained`), the effective region is the constraint region intersected
      with the surface input region, activation on pointer focus, motion and commit
      (pending region and cursor position hint become current at commit), oneshot and
      persistent lifetimes, and the inert objects left by a destroyed surface, pointer
      or manager.  `zwp_relative_pointer_manager_v1` and `zwp_relative_pointer_v1`
      deliver `relative_motion` with accelerated and unaccelerated deltas to the focused
      pointer's client.  The framework freezes the scene cursor under a lock and clamps
      it into a confine region, still reporting the device's own deltas (libinput's
      unaccelerated pair included).  Known limits: no cursor warp to the cursor
      position hint on unlock, and the deltas are whatever the backend reports.
      `wayland.test.pointer-constraints` (34 tests) pins the state machine and the
      framework pointer path.
- [x] pointer gestures (`pointer-gestures-unstable-v1`) (D269).
      `zwp_pointer_gestures_v1` version 3 with swipe, pinch and hold objects: drawing a
      gesture object for one's wl_pointer, focus-gated begin/update/end delivery, a
      serial shared by a gesture's begin and end, focus-change cancellation with
      `cancelled`, and inert-or-working lifetime on destroying the object, pointer or
      manager.  libinput's gesture events (swipe, pinch, hold) are decoded in
      `cf.backend.libinput` with dx/dy, absolute pinch scale, clockwise rotation and
      end cancellation; `cf:inject-pointer-gesture` is the framework seam carrying the
      same events from tests or a nested backend.  No rattoon gesture bindings or
      compositor policy over gestures yet.  `wayland.test.pointer-gestures` (16 tests)
      and five libinput tests pin the state machine and decode.
- [x] input methods (`text-input-unstable-v3`, `input-method-unstable-v1`) (D270).
      `zwp_text_input_manager_v3` at version 2 with per-seat text-input objects:
      keyboard-focus enter/leave, double-buffered pending/current state, the commit
      count carried by `done`, commit-time state application, available-actions
      validation, panel show/hide hints, action/language/preedit-hint events, and
      the version-2 two-stage cursor rectangle applied at `wl_surface.commit`.
      `zwp_input_method_v1` has no manager request: binding the global makes the
      object, the compositor activates contexts through `send-input-method-activate`,
      and the context carries surrounding text, content type, reset, preferred
      language, serial-bearing commit_state and the input method's preedit, styling,
      cursor, delete, commit, key and language requests.  The input panel global and
      its surface roles (toplevel keyboard or overlay panel) live in the same module.
      The framework bridge in `cl-compositor-framework/src/input-method.lisp` activates
      a context when the focused text input commits enabled, sends surrounding text,
      content type and serial, resets the input method on an `other` change cause, and
      translates serial-matched preedit/commit requests into text-input events and
      `done`; it deactivates on disable, focus loss or text-input destruction.  Known
      limits: no real input-method client or on-screen keyboard has been exercised;
      panel placement and key forwarding remain hooks rather than compositor policy;
      preedit styling is recorded but not converted to v2 preedit hints; the old
      protocol's reset-commit string and cursor_position have no text-input-v3
      equivalent and are dropped or recorded.  `wayland.test.text-input` (18 tests)
      and `wayland.test.input-method` (15 tests) pin the state machines and the bridge.
- [x] tablet (D271).
      `zwp_tablet_manager_v2` at version 2 with per-seat `zwp_tablet_seat_v2`,
      `zwp_tablet_v2`, `zwp_tablet_tool_v2`, `zwp_tablet_pad_v2` and the pad's
      group, ring, strip and dial objects in `cl-wayland-server/src/tablet.lisp`.
      Physical tablet, tool and pad records live on the seat so late clients are
      told about existing devices; `tablet_added`/`tool_added`/`pad_added` carry
      the static description bursts (name/id/path/bustype, tool type/serial/Wacom
      id/capabilities, pad groups/buttons/axes/modes/dials), version 1 skips the
      since-2 events, removing a device sends `removed` after proximity_out or
      leave, and destroying the manager or tablet seat leaves the objects below
      them working.  Tool events are gated by a proximity surface and carry
      protocol coordinates/axes/tip/button serials; `set_cursor` requires the
      proximity serial, takes a surface role with the protocol's `role` error,
      and is replaced by `wp_cursor_shape_device_v1.set_shape`, whose tablet-tool
      half now accepts a `zwp_tablet_tool_v2` and gates on the proximity serial.
      Pads are focused with enter/leave, announce `mode_switch` on each group,
      deliver button/ring/strip/dial events only while focused, and validate
      feedback serials against the group's latest mode serial.  The framework
      seam in `cl-compositor-framework/src/tablet.lisp` provides
      `cf:inject-tablet-*` virtual devices/events and `cf:handle-tablet-input`,
      the sink path from libinput; `cf.backend.libinput` decodes tool events
      600-603 and pad events 700-704 into raw events, reads the device's bus and
      pad mode groups, and corrects libinput's capability enum (tablet tool 3,
      tablet pad 4, gesture 5).  Known limits: no real tablet hardware or toolkit
      client exercised; framework proximity targets the pointer/keyboard-focused
      surface with no coordinate hit-test or grab policy; standalone pads focus
      lazily on that surface; libinput pad-key events are dropped; totem maps to
      `:pen`; tablet cursor drawing and pad mode bindings are not implemented.
      `wayland.test.tablet` (23 tests) pins the state machines, cursor shapes
      and seam.
- [ ] multi-GPU, output leasing, virtual outputs, DRM leasing
- [x] animated workspace transitions, `:reveal`, and overview animations (D251, D252, D253)
- [ ] sandboxed client sockets, per-client logging, crash reporting

---

## First two weeks (do this next)

1. [x] `git init`, six system dirs, `.asd` skeletons, SPDX headers (the GPL-3.0 `LICENSE`
   is already in place), `qlfile`, `Makefile`.
2. [x] Vendor `wayland.xml`, `wayland-protocols`, `wlr-protocols`; pin versions in
   `protocols/README.md`.
3. [x] `wayland.wire` + tests: header, ints, strings, arrays, fixed, objects, fds
   (queued, not yet sent). No sockets yet.
4. Record fixtures: `WAYLAND_DEBUG=1 kitty` capture, plus a `wayland-info` capture.
5. [x] `sendmsg`/`recvmsg` fd path with `socketpair` + `memfd_create`; test the 28-fd
   boundary and `MSG_CTRUNC`.
6. [x] Reactor + epoll + timerfd; a test that sleeps exactly as long as asked.
7. [x] XML schema parser; assert opcodes match `wayland-scanner` (all 69 files).
8. `demo-globals` against the live session.
9. [x] `scripts/purity-check.sh` (fails if `libwayland*` or `libwlroots*` appears in
   `ldd`); `scripts/check-loads.sh` probes the loaded image's `/proc/self/maps`.
10. Write the phase-0 gate as a script, even though it fails at first.

## Re-planning rules

- After each phase, re-estimate the remaining phases by the ratio of actual to estimated
  weeks. Update `PLAN.md` §5 rather than carrying stale numbers.
- If a phase exceeds 1.5× its estimate, stop and ask whether the phase's scope was wrong
  (split it) or the design was wrong (fix it) — do not just extend.
- If a gate fails for reasons outside its phase (e.g. an interop bug found in phase 5 that
  belongs to phase 2), fix it at the owning layer before continuing.
- Cut from the *bottom* of the feature list, never from the gates.
