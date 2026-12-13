# Decision log

ADR-style. Newest decisions at the bottom. A decision is only "accepted" once its
consequences show up in `PLAN.md` or `docs/`.

---

## D1 — Implement the Wayland protocol from scratch, not around libwayland

**Status:** accepted

**Context.** `wayflan` demonstrates that a from-scratch client is not only possible but
nicer to use from Lisp: no per-proxy manual allocation, no toplevel-only C callbacks,
enums as keywords, hot-redefinable behaviour. All of that applies double to a *server*,
where libwayland forces an opaque `wl_resource`/vtable model.

**Decision.** `cl-wayland-core`, `-server` and `-client` implement the wire format,
object model and event loop in Lisp. No linkage to `libwayland-*`.

**Consequences.** We own protocol conformance and all the edge cases libwayland papers
over. Mitigation: mirror libwayland's undocumented behaviour deliberately (see
`docs/protocol-layer.md` §9), and run an interop matrix against real clients from day one.
We gain: real objects (not proxies to C structs), subclassing instead of vtables,
condition-based errors, and live redefinition.

---

## D2 — `cl-compositor-framework` is a Lisp framework, not CFFI over wlroots

**Status:** accepted (user requirement)

**Context.** The convenience wlroots provides — backends, output lifecycle, renderer,
scene graph, seat/focus, shell protocol implementations — is exactly what a compositor
author needs. But binding to wlroots would import wlroots' C object model, its opaque
structs, `wl_list`, and its signal/listener boilerplate into Lisp, and would make the
"from scratch" work in D1 pointless.

**Decision.** Reimplement that layer in Lisp. Borrow wlroots' *decomposition* (the
module boundaries that are known to work), not its code or ABI. Naming: `cl-compositor-framework`.

**Consequences.** This is the largest single piece of work in the project (est. 20-35k
lines). It is also where Lisp pays off most: generic functions replace signal/listener
plumbing, CLOS subclassing replaces vtables, `:before`/`:after` methods replace
`wl_listener` stacks, and the whole layer is hot-reloadable.

---

## D3 — shm-first: `wl_shm` is the primary buffer path and the reference renderer is CPU/pixman

**Status:** accepted (user requirement)

**Context.** `wl_shm` is mandatory for every client, needs no GPU, and gives the
compositor a plain mmap'd window of pixels. wlroots treats it as the fallback path
behind dmabuf; that ordering drags in EGL, GBM, modifiers and explicit sync before
anything works.

**Decision.** Build `wl_shm` pools/buffers first and completely (memfd, mmap, format
table, validation, release). Implement the renderer interface with a **pixman** backend
as the reference implementation. Render targets are shm-backed (headless/nested) or
dumb-buffer-backed (DRM). GLES2/GBM/dmabuf arrive later behind the same interface.

**Consequences.** A fully functional real-hardware compositor with **zero** EGL/GL/GBM
dependency (dumb buffers + page flips). Golden-image tests run on any machine, including
CI without a GPU. Cost: CPU compositing caps throughput — acceptable at 1080p, tight at
4K with many overlapping windows and blur; the mitigation ladder is documented in
`docs/memory-and-rendering.md` §7.

---

## D4 — CFFI first; Rust shim only as a last resort, as a leaf

**Status:** accepted (user requirement)

**Context.** Some kernel/driver paths are painful through CFFI: atomic KMS property
blobs, DRM syncobj/fences, EGL extension loading, va_list-shaped APIs, struct-by-value
returns. The user prefers a Rust shim over C when one is needed.

**Decision.** Everything is CFFI until a specific, documented path is proven hostile.
Any shim is: Rust, `cdylib`, plain C ABI, POD structs + fds only, versioned, no state
machine, no Wayland knowledge, and optional at build time. A Lisp fallback must exist
for every shim function or the shim must be confined to a phase-gated feature.

**Consequences.** No shim is required for phases 0-4 (protocol, shm, pixman, dumb-buffer
DRM, libinput). Candidate shim territory: explicit sync (phase 7), HDR metadata blobs
(phase 7), and possibly atomic-commit batching (phase 5).

---

## D5 — Project naming: `cl-*` family, framework named `cl-compositor-framework`

**Status:** accepted (user requirement)

**Context.** A `cl-wayland` name already belongs to Malcolm Still's libwayland binding,
and calling the framework `cl-wlroots` implies a binding.

**Decision.** Umbrella repo `cl-wayland-project`; systems `cl-wayland-core`,
`cl-wayland-client`, `cl-wayland-server`, `cl-compositor-framework`, `cl-tinywl`,
`cl-coppice`. Lisp packages: `wayland.wire`, `wayland.protocol`, `wayland.server`,
`wayland.client`, `cf` (nickname for `cl-compositor-framework`), `coppice`.

---

## D6 — Protocol definitions come from XML at build time, via an ASDF component

**Status:** accepted

**Context.** wayflan's best idea: `:wayflan-client-impl` teaches ASDF to compile a
protocol XML file into Lisp forms, so adding a protocol needs no build-system surgery.
Hand-written protocol bindings rot; generated ones track `wayland-protocols` releases.

**Decision.** Vendor `wayland.xml`, `wayland-protocols/*`, `wlr-protocols/*` and our own
`coppice-*.xml` under `protocols/`. Provide an ASDF component type that turns any of them
into interface classes, enum keywords, opcode constants, dispatch tables and
documentation strings. Generated code is *metadata-driven with static fast paths*: a
runtime generic marshaller exists for protocols loaded after boot, but hot paths
(pointer, keyboard, frame callbacks, commits) compile to direct setters/readers.

**Consequences.** Regenerating on a protocol bump is a recompile. Load-time cost is
bounded by only generating protocols a system declares it implements.

---

## D7 — CLOS subclassing instead of C vtables; generic functions instead of signal/listener

**Status:** accepted

**Context.** libwayland server objects carry an implementation vtable of function
pointers; wlroots adds `wl_listener` structs wired to `wl_signal`. Both are C's answer to
"let the user override behaviour". CLOS does this natively.

**Decision.** The generated `wl-surface`, `wl-output`, `wl-seat` classes are *subclassed*
by the framework (`cf-surface`, `cf-output`, `cf-seat`), whose slots hold compositor
state and whose `handle-request`/event methods hold behaviour. Framework events are
generic functions with `:before`/`:after`/`:around` methods.

**Consequences.** Per-object overriding, per-role mixins, and live method redefinition
come free; the usual "listener bookkeeping" and "did I remove the listener" class of bugs
disappears. Dispatch through generic functions must stay off the per-event hot path —
see `docs/protocol-layer.md` §6 for the opcode-table design.

---

## D8 — One protocol description, two directions

**Status:** accepted

**Context.** A compositor needs both ends: the server end, and a client end for the
nested backend, for tests, and for tooling (control-channel scripts, a session locker).

**Decision.** `cl-wayland-core` generates metadata once; `cl-wayland-client` and
`cl-wayland-server` consume it. `cl-wayland-client` is API-compatible in spirit with
wayflan (so wayflan examples port easily) but shares our objects, reactor and schema.

**Consequences.** Bugs found in one direction inform the other; the nested backend is
also a permanent conformance test for the server.

---

## D9 — Single-threaded protocol loop, with a supervised command channel

**Status:** accepted

**Context.** Wayland state is per-client and order-sensitive. A lock-free multi-threaded
compositor is a research project; also, an SBCL debugger prompt in the main loop freezes
every client, which is a bad first impression.

**Decision.** One thread owns the display, clients, scene and backends. Other threads
(control channel, REPL helpers, child-process reaping) submit work through a command queue
that wakes the loop via `eventfd`. Protocol errors from clients never enter the debugger: they post
`wl_display.error` and disconnect. Internal bugs are logged, and the compositor attempts
to keep running (configurable to abort).

**Consequences.** Input latency and frame timing stay predictable. Hot-reload works
because redefinition happens *between* dispatches, not inside them.

---

## D10 — `cl-coppice` targets daily-driver parity, not Umbriel's eye candy

**Status:** accepted (user requirement)

**Context.** Umbriel = wlroots + SceneFX fork: scrolling/dwindle/master/stacking layouts,
per-output workspaces, rules, blur, shadows, animations, HDR, VRR, explicit sync,
Xwayland, IPC, live-reloaded TOML.

**Decision.** v1 ("daily driver, no eye candy") = xdg-shell + layer-shell, master and
scrolling layouts, per-output workspaces, keybinds, config file, live control, screenshots, session
lock, clipboard/DnD, fractional-scale, cursor-shape, xdg-activation. Effects/HDR/VRR/
explicit sync/Xwayland are phase 7, not v1 gates.

**Consequences.** v1 is reachable. The scene graph and renderer are designed with effects
in mind (retained tree, damage, offscreen passes) so phase 7 does not require a rewrite.

---

## D11 — Config is s-expressions; no TOML

**Status:** accepted (user requirement)

**Context.** Umbriel uses live-reloaded TOML because its users expect it. In Lisp, an
s-expression config is read by `read`, validated as data, macro-expandable, and can *be*
code: keybinds can call named commands, layouts can be parameterised. TOML would mean a
parser dependency and a second configuration language underneath the first.

**Decision.** `~/.config/coppice/init.lisp` is the canonical config. It is a list of
declarative sections (`output`, `layout`, `bind`, `device`, `rule`, `layer-rule`, `startup`,
`env`), read with `*read-eval*` bound to `nil` in a dedicated package, validated against a
per-section schema, and applied atomically with rollback. Keybindings reference *registered
commands* (with data arguments), not arbitrary evaluation. Arbitrary Lisp in the config is
available only behind an explicit `(enable-lisp-config)` opt-in.

Design details in [`docs/config-and-control.md`](docs/config-and-control.md).

**Consequences.** No TOML parser; config is inspectable (`(coppice:current-config)`),
diffable, and reloadable with precise diagnostics (line numbers, unknown keys, range
errors). The REPL and the config speak the same language. Umbriel users need a translation
table; a TOML compatibility reader is explicitly **not** planned, because it would
reintroduce the second language. Security posture: a config file is trusted input from the
user's own home directory, but it is still read as data by default, so a stray paste cannot
execute code.

---

## D12 — Xwayland via `xwayland-satellite`, not an embedded XWM

**Status:** accepted (user requirement)

**Context.** wlroots' `xwayland` module (XWM, selection bridge, window→surface mapping) is
thousands of lines and the least pleasant code in the tree. `xwayland-satellite` is a
separate rootless Xwayland integration that acts as both a Wayland client and an X server
for the compositor.

Its actual requirements were checked against the project's README, not assumed:

- **Must have:** core interfaces (`wl_compositor`, `wl_surface`, `wl_output`), `xdg-shell`,
  and `wp_viewporter` (used for scaling).
- **Optional, improved with:** `linux-dmabuf`, `xdg-activation`, `xdg-decoration`,
  `xdg-foreign`, `pointer-constraints`, `primary-selection`, `tablet`, fractional scale.
- **Not required:** `wlr-layer-shell`, `wlr-foreign-toplevel`, `xwayland-shell`, or any
  compositor-internal XWM.

**Decision.** Defer X to phase 6/7 and support `xwayland-satellite` as a supervised child
process. On-demand activation uses its `-listenfd` mode (spawn with a display number and a
listening fd, as niri does); otherwise it starts after compositor init and X clients get
`DISPLAY` pointing at it. No X protocol code, no XWM, no X selection bridge in `cl-coppice`.

**Consequences.** The Xwayland cost collapses from "thousands of lines" to "spawn and
supervise a process", because we implement `xdg-shell` and `viewporter` anyway. X clipboard
and X window management are satellite's problem. The `xwayland-shell` protocol is not
needed. Risk moves to process supervision and to satellite's optional-protocol wishes,
which are phase 6-7 items regardless. Cost of reversal: low — replacing a child process
with an in-process XWM later would not change the rest of the compositor.

---

## D13 — License: GPL-3.0-or-later for everything

**Status:** accepted (user requirement)

**Context.** The project was initially drafted as MIT. The user wants copyleft instead, so a
compositor built on this framework cannot be closed. Version and scope were decided
explicitly: GPL-3 (not 2) because it is compatible with Apache-2.0 code, carries an express
patent grant and anti-tivoization terms, and is what river, niri and dwl use; "or later" so
the project can move to a future GPL version without tracking down every contributor.

**Decision.** GPL-3.0-or-later for **all** systems — `cl-wayland-core`, `cl-wayland-client`,
`cl-wayland-server`, `cl-compositor-framework`, `cl-tinywl`, `cl-coppice` — plus the
documentation in `docs/`. One `LICENSE` at the repository root (the canonical GPL-3.0 text,
already committed), SPDX headers in source files
(`;; SPDX-License-Identifier: GPL-3.0-or-later`), and a short notice in each `.asd`.

Vendored protocol XML under `protocols/` keeps its own license: `wayland.xml` is MIT/HPND
and `wayland-protocols`/`wlr-protocols` are MIT. Those notices stay in place next to the
files. MIT → GPL is a compatible direction, so generating GPL code from those XML files is
unproblematic.

**Consequences.**

- Any compositor built on `cl-compositor-framework` is GPL-3.0-or-later. That is the intent:
  the framework is a commons, and improvements to it flow back.
- **Wayland clients are unaffected.** Firefox, kitty, GTK and Qt apps talk to the compositor
  over a socket using a protocol; that is not linking or a derivative work, so no client
  becomes GPL by running on `cl-coppice`. The same holds for programs that send forms over the
  eval channel.
- Code that may be *copied* narrows: GPL-3 code (river, niri, dwl, sway where GPL) is
  compatible with attribution; GPL-2.0-only code is not, and neither is code with no license.
  The project's stance is still independent implementation — consult, do not transcribe — so
  this mostly affects convenience copying.
- wayflan's BSD-3-Clause is one-way compatible: adapting its code is fine, keeping the notice
  in the file is required.
- Dependencies are unaffected in practice (SBCL is public-domain/BSD, CFFI is MIT, `plump` is
  zlib, `alexandria` is MIT, `closer-mop` is MIT): permissive licenses are GPL-compatible.
- Distribution: any binary we ship (`save-lisp-and-die` image) is conveyed under GPL-3 and
  must come with corresponding source, which this repository is.
- A future decision could relicense a *client* library separately if non-GPL Lisp programs
  ever need it; that would require every copyright holder's agreement, which is why it is
  cheaper to keep one license now.

---

## D14 — The REPL is the control surface; no IPC message layer

**Status:** accepted (user requirement)

**Context.** Compositors grow message layers (`swaymsg`, `riverctl`, Umbriel's JSON socket)
because a C or Rust process's state is not addressable from outside. The layer then
accumulates: a command registry, a wire format, request/reply framing, an event stream,
subscriptions, schema versioning, a client library, and conformance tests for all of it. In
Common Lisp the running image is addressable, and a form is the message.

**Decision.** No command registry and no IPC protocol.

- The control surface is package `coppice`: exported command and query **functions** with
  lambda lists and docstrings (`focus`, `workspaces`, `dispatch`, `reload-config`, …).
- Humans attach SLY/SLIME and evaluate anything, between dispatches (D9).
- Non-image processes (scripts, bars, test harnesses) use a local **eval channel**: a 0600
  Unix socket that reads s-expressions and returns printed values, executes at safe points
  under a deadline, and never enters the debugger.
- Events are closures: `(coppice:subscribe (lambda (event) …))` in the image; a client that
  wants a stream sends that one form with its own stream captured. No event bus, no schema.
- Panels, notifiers and lockers stay separate Wayland clients using protocols
  (`wlr-layer-shell`, `wlr-foreign-toplevel`, `ext-session-lock`), not IPC.

**Prior art.** StumpWM has shipped this shape for X11 since 2003: the WM is a Lisp image,
`C-t :` evaluates a typed form in it on the spot, its rc file is Lisp loaded at startup, and
`defcommand` gives named commands typed interactive prompts for the keybindings, the command
prompt and completion (`docs/prior-art.md`). Its cost shows up the same way: a live REPL there
means a Swank server started from the rc and a client connected to it, which is exactly the
port-plus-client this decision removes. What it also shows is that the debugger being one
keystroke away is a *feature* in a window manager and a hazard in a compositor — a stuck
StumpWM costs a keypress, a stuck compositor costs every client's next frame (D9).

**Consequences.** A subsystem disappears from v1 — estimated 2-3 focused weeks of build plus
permanent schema maintenance, a client library and a conformance suite. The control surface
is tested by ordinary function tests. Stability is promised by a package and docstrings,
which is a weaker promise than a versioned protocol and much cheaper to keep. Scripts need
no client library: `socat` plus a form. Costs: evaluating a form is shell-equivalent power,
so the channel is opt-in, `0600`, peer-credential checked, deadline-bounded and logged; a
third-party tool that insists on a specific protocol (`waybar`'s sway mode, say) gets a small
out-of-tree adapter if and when someone needs it, not a protocol in the core.

---

## D15 — A `new_id` is allocated by the dispatch layer, not passed in

**Status:** accepted

**Context.** The wire carries a `new_id` argument — an object id the sender chooses — in
about a third of all requests (`wl_display.get_registry`, `wl_display.sync`,
`wl_surface.get_buffer_release`, `wl_shm.create_pool`, every `create_*` factory). The
schema has to record it: the type is `n`, not `o`, and the id may be null only in `object`
position. But *as a Lisp argument* it is noise: a client allocates the id from its own
range, the server allocates it from its range, and either way the caller of a request
function wants the created object, not the number.

**Decision.** Generated request generic functions omit `:new-id` arguments from their
lambda lists; the schema keeps them for the wire. The dispatch layer allocates, the request
method returns the proxy (client) or creates the resource (server, phase 1):

```lisp
(wl-display.get-registry display)                 ; -> wl_registry proxy
(wl-registry.bind registry 5 "wl_compositor" 3)   ; -> wl_compositor proxy at version 3
(wl-shm.create-pool shm fd size)                  ; -> wl_shm_pool proxy
```

Events keep every argument, `new_id` included: there the *sender* chose the id, and the
receiver must learn it (`wl_data_device.data_offer` introduces a `wl_data_offer` the client
never asked for by id).

**Consequences.** One schema, two directions, still (D8): the same generic function is the
client's sending method and the compositor's handler. Clients cannot accidentally send an
id they do not own — allocation happens in one place, `allocate-proxy`. Server code in
phase 1 must allocate before it calls the handler, which is where the "unused new_id" check
belongs anyway. `wl_registry.bind` is the exception that proves the rule: its interface
name and version come from the caller, so its *client* method resolves the interface and
clamps the version before allocating. The generated code for a request whose only argument
was a `new_id` (`wl_display.sync`) is now `(defgeneric wl-display.sync (object))`.

## D16 — Generated protocol fasls depend on the generator's sources

**Status:** accepted

**Context.** The `:wayland-protocol` ASDF component writes a Lisp file from XML and compiles
it. ASDF decides whether that fasl is stale from the component's *inputs*, which by default
are just the XML. So changing `wayland.codegen` or `wayland.schema` — which change every
generated file — rebuilt nothing: the image kept the old generic function lambda lists,
and the next system to compile against them failed somewhere unrelated, or worse, agreed
with itself and disagreed with the XML.

**Decision.** `asdf:input-files` for the component includes `cl-wayland-core`'s
`src/schema.lisp` and `src/codegen.lisp`. A change to either re-generates and recompiles
every declared protocol on the next build.

**Consequences.** Editing the generator costs one regeneration (~1 s for the two protocols
currently declared), which is the correct price. It also means a `git checkout` of an older
generator forces the same rebuild, so a stale fasl cannot outlive the source it came from.
This was found the hard way: D15's change compiled against a fasl that predated it.

---

## D17 — Tests run on Rove

**Status:** accepted (user preference)

**Context.** Phase 0 started with a 105-line hand-rolled harness in `tests/harness.lisp`
(`deftest`, `is`, `is-equal`, `signals`, `run-all`), on the theory that a dependency-free
suite was cheaper than adopting a framework. It worked, but it had two costs that grew with
the suite: no per-assertion reporting (a failure printed a form and two values, and nothing
else), and a home-grown `is-equal` whose arguments were (expected, form) — the reverse of
every other Lisp assertion library, including Rove's.

**Decision.** `cl-wayland-tests` depends on Rove; the harness is deleted. Assertions are
Rove's `ok` and `signals`, so the reporting (form, argument values, backtrace on failure) is
the framework's. One test file's package is one suite, and `(rove:run :cl-wayland-tests)`
runs them all; `scripts/run-tests.sh` quits with Rove's verdict.

**Consequences.**

- A dependency appears, but only in the test system: no shipped system loads Rove, so the
  purity rule (D1) and the runtime dependency list (SBCL + CFFI) are unchanged. `qlfile`
  gains `ql rove`.
- The codegen tests now load generated code into a throwaway package under a throwaway
  registry. Loading it over the live `WAYLAND` package cost 447 redefinition warnings per run
  and, once the package changed, replaced the real registry entries with copies whose symbols
  no client had methods on.
- Rove 0.10 has no `is`/`is-equal`; assertions are `ok`. The migration rewrote 359 call
  sites (`is` → `ok`, `is-equal` → `ok` with the predicate spelled out, `signals` → `ok
  (signals form 'type)`), keeping the assertion count identical (2152) as the check that
  nothing was silently dropped.
- The runner (`tests/runner.lisp`) names the six suites instead of calling
  `(rove:run :cl-wayland-tests)`. Rove finds suites by mapping each fasl back to its source
  file, which only works when the fasl is in ASDF's user cache; a translated build finds
  none and reports success on zero tests. Naming them also makes an empty suite a failure.
- Rove depends on dissect, and dissect 20231021's SBCL backend interns symbols from `SB-DI`,
  which SBCL 2.6 locks. `tests/cl-wayland-tests.asd` unlocks that package before Rove is
  loaded. It is a workaround, it is confined to the test system, and it should be deleted
  when dissect catches up.
- `signals` changes shape: Rove's takes a form and a quoted condition type and *returns*
  whether it was signalled, so the idiom is `(ok (signals (f) 'type))` rather than
  `(signals type (f))`. The old order is not preserved: one convention is better than a
  wrapper that hides it.

---

## D18 — The fuzzer is a decoder fuzzer with its own seeded random source

**Status:** accepted

**Context.** The phase-0 gate asks for 10⁶ fuzz iterations with no crash, hang, unbounded
allocation or descriptor leak. "Fuzz the decoder" can mean anything from feeding random
bytes to a parser to a full grammar-driven protocol fuzzer, and a fuzzer whose failures
cannot be reproduced is a fuzzer nobody uses.

**Decision.** `tests/fuzz/fuzz.lisp` (system `cl-wayland-tests/fuzz`, driver
`scripts/fuzz.sh ITERATIONS [SEED]`) runs three cases, one per iteration, chosen by a
xorshift64\* generator seeded from the command line:

1. **header** — random octets, half the time with a plausible `(object-id, size, opcode)`,
   through `decode-header`, checking every invariant it promises;
2. **schema** — random octets decoded as the arguments of a random request or event from the
   loaded protocols, asserting that the only escape is a `wayland.wire` condition;
3. **transport** — random writes (garbage, truncated messages, whole messages, some with
   descriptors attached) to one end of a real `socketpair`, `pump` on the other, checking
   what dispatches, that the partial tail and the buffer capacity stay bounded, and that
   every descriptor the stream delivered is closed.

**Consequences.**

- A failure prints the seed, and the seed reproduces it exactly on any SBCL: `cl:random` is
  not used because its sequence is implementation-defined.
- The in-memory cases are cheap (10⁶ plus socket I/O in under three seconds), so the gate
  runs the full 10⁶ rather than a smaller nightly budget.
- The hang clause is `sb-ext:with-timeout`, which is SBCL-specific; the project is SBCL-only
  and the alternative would only detect a hang after the fact.
- The first run found a real hazard: `wayland.io` queued descriptors that a rejected stream
  would drop without closing them. `reset-input-buffer` now closes them by default (and
  returns how many), because the kernel's duplicates are nobody else's to close.
- It does not fuzz a *peer*: pool validation, stride/format checks and protocol errors need a
  server to reject them, and arrive with phase 1.

---

## D19 — One object table and one socket-name rule, in the core

**Status:** accepted

**Context.** Phase 1 needs what phase 0's client already had: an object table per connection
and the two id namespaces (`2 .. 0xFEFFFFFF` for the client, `0xFF000000 ..` for the server),
with lowest-free-id allocation. It also needs the socket-name rule
(`$WAYLAND_DISPLAY` under `$XDG_RUNTIME_DIR`, absolute names used as-is) that the client
already implemented. Two copies of either would drift, and the second copy would be the one
nobody tested.

**Decision.** `cl-wayland-core/src/object.lisp` (package `wayland.object`) owns the id ranges,
`object-table`, allocation and release; `wayland.client` and `wayland.server` both use it.
`wayland.io:socket-path` owns the socket-name rule, and `wayland.client:socket-path` is now a
thin wrapper that re-signals the failure as its own `client-error`.

**Consequences.**

- The client's `display-next-id` and `display-free-ids` slots are gone (replaced by the
  table); the suite stayed green, which is the check that nothing depended on them.
- Client and server id reuse is *lowest free id*, on purpose. This is not what libwayland
  does — its client reuses the most recently freed id first, which the C probe showed
  directly — and the docs were corrected rather than the code: which free id a client picks
  is invisible to the peer, ascending ids are easier to read in a trace, and the property
  that matters (the id comes back at all, because `wl_display.delete_id` arrived) is
  unchanged and now tested from outside by `tests/c-client`.
- A bad socket name is reported as `wayland.io:socket-path-error`; each end wraps it in the
  condition its callers already catch. One message, two vocabularies, no duplicated rule.
- `wayland.object` deliberately knows nothing about destruction or `delete_id`: who may
  recycle an id, and when, differs between the two ends and stays in their dispatch layers.

---

## D20 — The socket lock is `flock(2)`, not a POSIX record lock

**Status:** accepted

**Context.** A compositor has to answer "is another one already using this name?" without a
race, and leave a pid for the session manager. The two candidate locks are `fcntl`'s
`F_SETLK` and `flock(2)`.

**Decision.** `flock(fd, LOCK_EX | LOCK_NB)` on `<socket>.lock`, the holder's pid written into
it, mode 0600, taken *before* a stale socket file is unlinked; socket mode 0700. Teardown
unlinks the socket, releases the lock by closing, then unlinks the lock file.

**Consequences.**

- POSIX record locks belong to the *process*, so two servers in one image — a nested
  compositor, or a test that creates two displays — would both believe they held the name.
  A unit test caught exactly that: the expected `socket-in-use` never arrived. `flock` locks
  belong to the open file description, so the same process conflicts with itself the way a
  second process would.
- The lock is advisory, which is all it needs to be: the socket file mode is the access
  control, and the lock only arbitrates ownership of the name.
- A crashed server leaves its socket file behind; the next server holds the lock, so
  deleting that file is safe and is what it does.

---

## D21 — Termination signals arrive as posted commands, not through `signalfd`

**Status:** accepted

**Context.** D9 and `docs/protocol-layer.md` §7 say signals reach the loop as descriptor
events, never as handlers that preempt dispatch. `signalfd` gives that, but only sees a
process-directed signal if *every* thread blocks it — and an implementation has threads of
its own. SBCL creates a finalizer thread on demand (loading Quicklisp is enough), and a
process-directed `SIGTERM` can then be delivered there. Measured, twice: the demo server with
two threads stayed in `epoll_wait`, signalfd empty, after `kill -TERM`; the same server with
the signal blocked in the only thread read it immediately.

**Decision.** `wayland.reactor:add-signal-handler` installs the implementation's interrupt
handler (`sb-sys:enable-interrupt`, by number) and the handler does one thing: `post` a
command to the reactor. The command runs `ON-SIGNAL` inside a normal cycle, between messages,
which is the guarantee `signalfd` was there to provide. `add-signal-source` remains for
signals whose blocking we control from the start of the image, and for implementations with
no extra threads.

**Consequences.**

- The handler may run on any thread, so it must not touch protocol state; the API shape
  enforces that by giving it no access beyond `post` (mutex plus eventfd wakeup).
- A signal that arrives after `close-reactor` is ignored instead of posting to a closed
  eventfd — the handler checks `reactor-closed-p` first.
- The demo server now exits 0 on `SIGTERM` and removes its socket and lock file; the gate
  clause asserts all three.
- `add-signal-handler` verifies the installation by reading the disposition back
  (`wayland.ffi:signal-handler-installed-p`), so a handler that silently failed to take is a
  startup error instead of a compositor that dies like a crash and leaves a socket file
  behind. During this work, three ad-hoc shutdowns did exactly that and eight controlled
  reruns did not; the check turns that class of uncertainty into a message.


---

## D22 — The phase-1 gate has two independent peers, and they check different things

**Status:** accepted

**Context.** The phase-1 gate says `wayland-info` must talk to our server, and that a fuzz
client must not crash or wedge it. `wayland-info` binds globals and prints them, but it does
not destroy, re-bind, or misbehave; and "cannot crash or wedge" is only meaningful against a
client that tries. Our own client is not a credible adversary or a credible oracle for its
own server's mistakes.

**Decision.** Two fixtures, both kept outside every shipped system:

1. `tests/fuzz/client-fuzz.lisp` (`scripts/fuzz-client.sh`), the *peer fuzzer*: one real
   connection per case, five case kinds (garbage, plausible-but-random, specifically illegal,
   corrupted size, tiny), and four invariants — well-formed replies with at most one
   `wl_display.error`; the client is dropped after EOF; no `:error`-level line from our own
   code for the whole run; and no descriptor or memory growth across it, with a well-behaved
   client still served at the end and every 1000 cases. It shares the decoder fuzzer's seeded
   generator, so a seed reproduces a failure in either.
2. `tests/c-client/wayland-probe.c` (`scripts/c-probe.sh`), an *independent C client* built
   against the system's libwayland-client: it binds `wl_output` at versions 3 and 1, checks
   the initial events and their order and the absence of newer events below their `since`,
   releases, and proves `wl_display.delete_id` by getting the released id back on a later
   bind.

**Consequences.**

- The probe links libwayland on purpose. D1 (purity) is about what we *ship*; a fixture whose
  entire job is to be the other side is the one place the rule inverts, and it is stated in
  the file and in `scripts/c-probe.sh` so nobody reads it as a violation.
- The C probe immediately earned its keep: it proved the id-reuse order the docs claimed was
  wrong (see D19), and it exercises libwayland's own id allocator, event queue and proxy
  lifetime against our server, which no Lisp-side test can.
- Both are gate clauses (8 and 9), so a client-visible server mistake fails the gate rather
  than being noticed by a user.
- Neither covers protocol content that does not exist yet: pools, strides, formats, seats.
  They grow with phase 2's globals, and the peer fuzzer gains its "descriptor on a request
  that declares none" case when there is a request that declares one.

---

## D23 — A file descriptor occupies zero octets on the wire

**Status:** accepted (corrects a phase-0 mistake)

**Context.** Phase 0 implemented `fd` arguments as a 4-octet placeholder in the message body,
with the descriptor in `SCM_RIGHTS`. The byte-exact unit tests, the encoder and the decoder all
agreed with that, so the suite was green for two phases. Phase 2a's first real peer — a
libwayland client calling `wl_shm.create_pool(new_id, fd, size)` — announced the mistake as a
protocol error on our side within one run.

**Decision.** An `fd` argument occupies **no octets**: `put-fd` writes nothing and only
appends to the out buffer's descriptor queue; `read-fd` consumes nothing and only advances
through the received queue. The message's size and layout are exactly as if the argument were
not there; descriptors are assigned to `fd` arguments in argument order across the batch.

**Evidence.** Two independent measurements, both recorded in `docs/protocol-layer.md` §1:
`strace` on libwayland-client shows `create_pool` as a 16-octet message (header, new id, size)
with the descriptor in `cmsg_data`; wayflan's encoder sizes `:fd` as `0`.

**Consequences.**

- The wire tests were wrong in a way that only a foreign peer could expose: the oracle
  (`wayland-scanner`) compares signatures, not sizes, so a self-consistent codec passed. The
  test now asserts that an fd adds no octets and does not move the reader, and the peer
  fuzzer's "plausible" case picks real requests — including fd-carrying ones — so this stays
  covered.
- `wl_shm.create_pool` and every future fd-bearing request decode correctly; a `fd` argument
  with an empty descriptor queue remains `missing-fd`, which is a protocol error.
- The general lesson, worth repeating when the next "obviously right" codec invariant appears:
  a stub peer that is really a peer is worth more than any amount of self-consistency.

---

## D24 — A frame is rendered once per cycle, and the render flushes

**Status:** accepted

**Context.** Phase 2a has to answer three questions that the protocol deliberately leaves
open: when a commit becomes pixels, when a frame callback fires, and who writes the events the
renderer produces.

**Decision.** A commit marks the output dirty and registers one reactor *idle*; the idle
renders if dirty and then flushes every client. Frame callbacks fire at the end of that render,
with a millisecond timestamp, never at commit time. The target is cleared and every mapped
surface is drawn back to front; damage is accepted and ignored until 2b, and the whole target
is repainted.

**Consequences.**

- One render per cycle however many commits arrive, so a client that bursts commits costs one
  frame — the same coalescing a real output's clock gives, without a clock.
- The flush is load-bearing: the read loop flushes before the idle runs, so a `done` queued by
  the render would otherwise sit in the buffer while the client waited forever. Found by the
  gate client hanging; fixed by flushing after presenting.
- Releasing a replaced buffer at the next commit was safe *because* rendering happens before
  the next cycle's commits, but it is not enough for a real client: see D25, which moved the
  release to presentation after `weston-simple-shm` deadlocked on it.
- A real output clock (timer for headless, page flip for DRM) replaces the idle without
  touching the renderer or the surface objects, which is why the renderer never learned about
  time.

---

## D25 — A buffer is released when the frame using it is presented

**Status:** accepted (corrects D24's release rule)

**Context.** D24 released a *replaced* buffer at the next commit. The phase-2a gate client
attaches one buffer, commits once and exits, so nothing noticed. The first double-buffered
client — `weston-simple-shm`, in phase 3 — printed `Both buffers busy at redraw(). Server bug?`
after two frames and then hung, because it waits for `wl_buffer.release` before redrawing into a
buffer it already committed, and we never sent one.

The root cause was subtler than the timing rule: `released-p` started true ("the client has
it") and was never cleared, because nothing claimed a buffer on attach. Every `release` call
was therefore a no-op, including the one D24 believed it was making.

**Decision.** `wl_surface.attach` with a non-nil buffer *claims* it (`claim-shm-buffer`: the
client no longer owns it). The compositor releases the buffer it drew **after compositing that
frame into the target**, before the frame callback fires. A buffer replaced by a later commit
before it was presented is still released at that commit, so a burst of commits in one batch
cannot strand one.

**Evidence.** `./scripts/xdg-shell-gate.sh`: `weston-simple-shm` now runs for as long as the
gate pumps it, drawing 570 distinct colours, and exits only when signalled. The phase-2a pixel
gate (`./scripts/headless-frame.sh`) still passes unchanged.

**Consequences.**

- Release is no longer tied to "the next commit", which was a claim about *our* scheduling; it
  is tied to presentation, which is the protocol's own rule and survives a real output clock.
- Because rendering copies into our own target synchronously, releasing immediately after the
  copy is correct; a GPU renderer with queued frames must keep the buffer until the fence
  signals. That is written down here so the change is deliberate when the renderer changes.
- `shm-buffer-released-p` now means what its name says at every moment, and the double-release
  guard still holds (a released buffer's second release is a no-op).

---

## D26 — xdg-shell is offered at version 1, with roles linked by three commit hooks

**Status:** accepted

**Context.** Phase 3 needs `xdg_wm_base`, `xdg_surface` and `xdg_toplevel`. Two design questions
had to be answered before writing them: how much of the interface to advertise, and where the
role state lives relative to `wl_surface`.

**Decision.**

1. **Version 1 only.** The generated schema knows v7; we advertise v1 because v1 is what we
   implement. Advertising v4+ would promise `xdg_toplevel.configure_bounds` and v5+ would
   promise `wm_capabilities`, and a compositor that stays silent about an event it advertised
   is worse than one that never offered it. Bumping the version is a slice of its own: the
   event must be sent, and the version gate in `send-event` will not lie about it.
2. **Roles are separate resources, linked from `wl_surface`.** `xdg_surface` (the configure
   handshake) and `xdg_toplevel` (the window) are ordinary resources; the `wl_surface` keeps a
   `surface-shell-surface` pointer. The commit path asks the role three questions through
   generic functions with do-nothing defaults: `surface-shell-check-commit` (may refuse: a
   buffer before the first ack), `surface-shell-committed` (produces what the commit implies:
   the initial configure) and `surface-shell-lost` (the surface died under the role). A bare
   `wl_surface`, which is what every phase-2a client creates, runs none of it.
3. **What is absent says so.** `xdg_popup`, `xdg_positioner` and decoration negotiation have no
   methods, so the dispatch layer answers `wl_display.error` with `implementation` — the same
   honest "not built yet" the plan asks for.
4. **Policy hooks exist but do nothing yet.** `close-toplevel` and `set-toplevel-activated`
   are the two things a window manager will call; with no seat and no layout they are unused by
   the compositor, and the configure they would send carries a complete state array computed
   from scratch, never patched.
5. **The compositor prunes destroyed surfaces from its draw list** at render time rather than
   at destroy time, because destroy happens mid-dispatch while the list is owned by the frame.

**Consequences.**

- Client-chosen ids for `xdg_surface`/`xdg_toplevel` are `delete_id`-ed like any other, and the
  objects unlink themselves from the surface and the `wm_base` when destroyed, so no id can be
  reached after it is gone.
- The configure handshake is enforced, not decorative: `unconfigured_buffer`,
  `invalid_serial`, `already_constructed`, `defunct_role_object` and `defunct_surfaces` are all
  reachable and all tested (`wayland.test.server`, 8 tests).
- `xdg_toplevel.configure` carries an empty state array and 0×0 on the initial configure,
  matching `docs/protocol-layer.md` §8; a real client chooses its own size and the gate asserts
  that it did.
- Popups will arrive with a slice that can also position and grab them; a positioner that
  positions nothing would be the lie this decision avoids.

---

## D27 — One seat per compositor, explicit focus, and synthetic input as the backend seam

**Status:** accepted

**Context.** Phase 3b has to deliver `wl_seat`, `wl_pointer` and `wl_keyboard` with no input
device, no libinput and no cursor — and prove it with a real client.

**Decision.**

1. **The seat is not a resource.** `seat` is a per-compositor object holding capabilities, one
   keymap, the keyboard and pointer focus, the pointer position, the logically-down keys and
   the modifier state. Each client that binds the global gets a `seat-resource` beneath it,
   which is only a factory for that client's `pointer`/`keyboard`/`touch` objects. Focus and
   modifier state outlive any client, so they cannot live on one.
2. **Version 4.** v5 adds `wl_pointer.frame` and `wl_seat.release`, v6 `axis_source` and
   wheel tilt, v7+ high-resolution scroll, v10 the `repeated` key state. v4 is the newest
   version whose every request and event this slice implements, so `wl_seat.release` is
   correctly answered `invalid_method` rather than silently accepted.
3. **Focus is one call.** `set-keyboard-focus` sends `leave` to the keyboards that had focus,
   `enter` + `modifiers` (and the array of held keys) to the client that gained it, and calls
   the `seat-focus-changed` hook that a compositor uses to send `xdg_toplevel.configure` with
   `activated`. Enter/leave and activation cannot drift apart, because they hang off the same
   call.
4. **Synthetic input is the seam a backend uses**: `send-key-event`, `send-pointer-motion`,
   `-button`, `-axis`. The headless backend exposes `inject-*` wrappers that look up the key in
   the table and update the modifier mask, so what a test injects is exactly what a device
   would have reported. A real backend replaces the caller, not the seat.
5. **The compositor flushes every cycle.** `run-once` ends with `flush-all`, as
   libwayland-server's loop does. Without it, events produced outside a client's readable
   event — input injection, timers, idles — sat in the buffer until something unrelated
   flushed; `weston-eventdemo` sat idle and never saw the motion events at all.
6. **Focus follows the map, once.** The headless compositor focuses a toplevel when it maps
   (tinywl's policy) and not on every commit: `focus-surface` re-places the pointer, so calling
   it per commit teleported the cursor back to (0,0) and sprayed enter/leave at the client.

**Consequences.**

- The seat gate proves the chain with a real client: `weston-eventdemo` prints the coordinates,
  button codes and *unicode code points* it received, and a libxkbcommon probe parses the
  keymap we sent.
- Grabs, cursor rendering, touch, and a real keymap from libxkbcommon stay open; the seat's
  shape does not change when they arrive.

---

## D28 — Keymaps are generated as text, and parsed by the peer

**Status:** accepted (phase 4 revisits the generator, not the contract)

**Context.** A `wl_keyboard.keymap` event carries an XKB keymap the *client* compiles with its
own libxkbcommon. Something has to produce one, and phase 3 has no input devices.

**Decision.** `cf.input` generates a self-contained XKB keymap from a table of keys: the evdev
code (what `wl_keyboard.key` carries), the XKB keycode (computed as evdev + 8, never stored, so
the classic off-by-eight bug cannot be typed in), two keysyms, the modifier the key sets, and
the keysym name. No `include` of rules or data files, so a client needs nothing from
`/usr/share/X11/xkb`. The compositor's modifier state comes from the same table, so what the
client computes and what `wl_keyboard.modifiers` says agree by construction.

**Evidence.** `tests/c-client/xkb-keymap-probe.c` compiles the keymap we actually sent (dumped
by the gate from the seat) with `XKB_CONTEXT_NO_DEFAULT_INCLUDES`, checks keycode 1 is Escape,
16 is q/Q, 42 is Shift_L, and runs a state test — Shift held, q pressed, keysym `Q` — which is
the part a keymap that merely parses can still get wrong. The gate also requires the real
client to print `key key: 16, unicode: 81, ... modifiers: 0x1`.

**Consequences.** libxkbcommon stays out of the shipped image until phase 4, where real layouts
and device keymaps from libinput need it. Everything else already speaks keycodes and masks, so
that change stays inside `cf.input`.

---

## D29 — `wl_region` is a rectangle set, and `wl_compositor` is offered at version 3

**Status:** accepted

**Context.** Every `window.c`-based client in weston's demo set binds `wl_compositor` at
version 3 unconditionally and calls `create_region` before it maps a window. Advertising v1
(the honest minimum) kept every pointer-using client off the compositor entirely.

**Decision.**

1. **`wl_region` is a real object**: a list of `(x y width height)`, `add` is union,
   `subtract` is difference and produces up to four pieces per existing rectangle. It is not
   canonicalised — the protocol defines the *area*, and a minimal decomposition is not needed
   to be correct.
2. **Regions are snapshotted when they are set.** `set_opaque_region`/`set_input_region` copy
   the rectangle list immediately; `commit` publishes the copy. A client may destroy the region
   object the moment it has set it, and the surface must keep the area. *(Corrected by D31.5:
   this decision as first written copied at commit, which read a destroyed region as empty.)*
3. **`wl_compositor` is offered at version 3.** v2 adds `set_buffer_transform`, v3 adds
   `set_buffer_scale` (and `damage_buffer` is v4, which we do not offer). Both requests are
   validated, stored and *not* applied: the headless output advertises transform 0 and scale 1,
   so a client that respects the output loses nothing, and the renderer's transform/scale work
   in 2b starts from state that already exists.
4. Regions are stored and not yet *acted on*: there is no hit-testing (no scene graph) and the
   renderer composites without an opaque optimisation. That is 2b, and the set arithmetic is
   tested now so that 2b has something correct to consume.

**Consequences.** The version is a promise, and the promise is "we accept and remember". A
client that sets scale 2 gets a window drawn at half the size it asked for; that is written
down in `docs/framework.md` §5 and is the first thing 2b fixes.

---

## D30 — `wl_shm_pool.resize` grows only, and checks the file first

**Status:** accepted

**Context.** `window.c` grows its pool when it needs a bigger buffer, so every real client
calls `resize`. It was listed as phase-2b work; phase 3b needed it.

**Decision.** `resize` accepts only a larger size (the protocol says it can only grow), maps
the new range *before* dropping the old one so a failure changes nothing, and — because the
pool's descriptor is ours — asks `lseek(SEEK_END)` for the file's size first. mmap succeeds
past the end of a file and the failure arrives later as SIGBUS in the renderer; the lseek turns
that into a protocol error at the request that caused it, with the two sizes in the message.

**Consequences.** Growing a pool whose file was not grown is now a clean protocol error rather
than a SIGBUS. The remaining SIGBUS case (a client that *shrinks* its file after mapping) is
still open and still documented in `docs/memory-and-rendering.md` §4; `resize` no longer makes
it worse.


---

## D31 — The scene is a retained node tree, and regions are copied when they are set

**Status:** accepted

**Context.** Phase 3a/3b drew every mapped surface at its attach offset, in commit order. That
is not a scene: nothing could be placed, nothing could be hit-tested, "on top" meant "committed
last", and `wl_pointer.set_cursor` was recorded but nothing was drawn. Phase 3c needs two
windows, a pointer and a cursor before grabs or tinywl can exist.

**Decision.**

1. **`cf.scene` is a retained tree per output** with four node kinds: `tree-node` (a group;
   the root is one, and layer-shell's layers will be more), `buffer-node` (a mapped
   `wl_surface`, sized by its current buffer and never by a value the compositor chose),
   `rect-node` (a solid premultiplied rectangle) and `image-node` (pixels we own). A node has a
   position in its *parent's* space, a visibility flag and a parent; the root's parent is the
   output, so a root child's position is output-local, which is the space both the renderer and
   hit testing use.
2. **Placement is the compositor's statement, the attach offset is the client's.** A node's
   position is where the compositor put the window; `wl_surface.attach`'s x, y is the client's
   own offset for its content inside the surface, and the two are added at draw time. A surface
   with *no* shell role keeps a node at the origin and is therefore drawn exactly where phase 2a
   drew it (its attach offset), which is why the phase-2a pixel assertions still mean what they
   meant.
3. **Stacking is placement order, not commit order.** A new window goes on top; committing is
   not raising. Phase 2a's "commit order is draw order" made two redrawing clients flip places
   several times a second (the scene gate found it: the hit test at (37,37) alternated between
   the two windows). `scene:node-raised` exists for the click-to-raise policy that will use it.
4. **Hit testing is a front-to-back walk** returning the node and the point in that node's own
   space; the compositor turns a `buffer-node` into a surface. A `buffer-node` is hit only where
   it is mapped, inside its buffer, and inside its committed **input region** — which is now
   acted on, for the first time.
5. **Regions are copied when they are *set*, not when the surface commits** (amending D29
   item 2). A client is allowed to destroy the `wl_region` immediately after
   `set_input_region`, and weston's clients do; reading the rectangles at commit time read an
   empty region, so `weston-eventdemo`'s window became input-transparent at (0,0) while its
   real input region was `(32 32 436 336)`. Three states are kept for input: `nil` (never set,
   the whole surface), `:empty` (an empty region, click-through), and a list of rectangles.
6. **The cursor is a node that is drawn last and never hit-tested.** It is
   `scene:cursor`, a sibling of the root rather than a child of it, so the pointer can never be
   standing on the pointer; its position *is* the pointer's position in output space, and the
   default image is a 16x16 arrow generated from a table (no theme, no libxcursor until
   phase 5).

**Consequences.** `cf:compositor-scene`, `cf:scene-hit-test`, `cf:on-new-toplevel` and
`cf.scene:set-node-position` are the surface a compositor author writes against. Damage,
clipping, culling, layers, per-output roots and hit-testing of popups stay open; the node types
and the coordinate rule do not change when they arrive.

---

## D32 — Pointer focus follows the pointer, a click focuses the keyboard, and focus follows the map once

**Status:** accepted

**Context.** D27 made focus one call and focused a toplevel when it mapped. With one client that
was indistinguishable from a policy. With two, it is not: every commit by an unfocused window
re-focused it, so two redrawing clients fought over the keyboard (found by the scene gate).

**Decision.**

1. **Pointer focus follows the pointer.** Motion hit-tests, then enters the surface under the
   pointer, leaves the one that had it, or sends `wl_pointer.motion` if it is the same surface —
   with *surface-local* coordinates computed by the scene. Hovering does not change the keyboard
   focus, and does not send anything to a surface the pointer is not over.
2. **A press focuses the window under the pointer.** `inject-pointer-button :pressed` hit-tests,
   fixes the pointer focus if it somehow differs, and calls `focus-surface` for the keyboard
   before the button event goes out, so the click is delivered to a window that is already
   activated. A press on the bare output changes nothing.
3. **Focus follows the *map*, once.** The condition is "this surface's node was just created",
   not "this surface is not focused". An unmapped-then-remapped toplevel counts as a new map.
4. **Two coordinate spaces, deliberately separate.** The cursor node's position is output space;
   `seat-pointer-x/y` is surface-local. Conflating them is how a compositor ends up sending
   output coordinates to a client that expects its own.
5. **Injection keeps the seat honest.** `inject-pointer-motion` moves the cursor node, updates
   pointer focus and marks the output dirty, because the frame changed even if no client did.

**Consequences.** Click-to-focus, hover and the cursor are one slice because they are one
question ("who is under the pointer?"). Grabs, click-to-raise, the focus stack, cursor shapes
and client-provided cursor surfaces are the next slices and hang off the same calls:
`focus-surface`, `surface-under-cursor`, `scene:node-raised`.

**Evidence.** `scripts/scene-gate.sh`: two `weston-simple-shm` clients, placed at (0,0) and
(32,32); hover moves the pointer to A while the keyboard stays on B; clicking A moves the
keyboard and makes A's configure carry `activated` while B's carries nothing; clicking B moves
it back; both windows' pixels are drawn where they were placed; the cursor's black tip and white
body are the exact pixels at the pointer's position.

---

## D33 — Grabs are objects started by a validated serial, and keybindings come before the client

**Status:** accepted

**Context.** `xdg_toplevel.move`/`.resize` were accepted, validated for the enum and ignored: there
was a seat but no serial vocabulary and nothing to move. The scene (D31) and pointer focus (D32)
made both possible.

**Decision.**

1. **A serial is a capability.** Every serial-bearing event the server sends comes from
   `display-next-serial`, which now also remembers the last 64 serials.
   `display-valid-serial-p`/`valid-serial-p` answer "did we issue this recently"; a serial we never
   sent, one from before the window, and one from a previous interaction are all refused. The
   window is bounded on purpose: a click-to-request round trip is short, and keeping every serial
   forever would make an old one replayable into a new interaction.
2. **`move`/`resize` are checked twice.** The shell refuses a request whose serial is not ours or
   whose surface is not the seat's keyboard or pointer focus, *silently* — the protocol defines no
   error for this, and a client asking to move a window it does not have is a client whose click we
   already ignored. Only then does it call `toplevel-move-requested`/`toplevel-resize-requested`,
   generic functions dispatched on the `wl_surface` (so a framework's `CF-SURFACE` own them) whose
   default does nothing. A transport-only server still answers xdg-shell correctly.
3. **A grab is an object that ends exactly once** (`cf.grab`): `grab-motion`, `grab-button`,
   `grab-key`, and `grab-end`, which is idempotent. A grab holds the button that was *physically
   down* when the client asked (the seat tracks pressed buttons), so a middle-button drag ends on
   the middle button instead of assuming the left one.
4. **A move follows the pointer's delta from a remembered origin**, not an accumulation of events:
   a lost motion event cannot leave the window drifting behind the pointer.
5. **A resize is a configure.** The compositor cannot resize a buffer it does not own, so the grab
   computes the size the edge implies (`resize-target-size`, a pure function) and asks the client
   for it with `xdg_toplevel.configure`. `set-toplevel-activated` already re-sends the last
   configure size, so a focus change does not reset a resized window to "you choose". Dragging a
   top or left edge does **not** move the node: until the client comes back with a buffer of the
   requested size there is nothing to anchor, and a node that slides while its content does not is
   worse than one that waits.
6. **Keybindings are consulted before the client**, in the one key path a backend and a test both
   use (`handle-key`): a grab first, then the table, then the focused window. A consumed press
   never reaches the client, and its release is swallowed too, because a client that never saw the
   press must not see the release. Modifier keys are still forwarded when they are not themselves
   bound — v0 has no device to suppress them from, and a client that never saw Alt release would
   think it was still held. That is a documented simplification, not an oversight.
7. **Matching is exact on the modifier mask.** Alt+Escape does not fire with Alt+Shift held. A
   compositor that wants "any of these" adds bindings; predictable is worth more than clever.
8. **The default table is tinywl's two**: Alt+Esc stops the main loop, Alt+F1 brings the bottom
   window to the top and focuses it. They are installed by `make-headless-compositor` because that
   compositor is the tinywl-shaped default; a compositor removes them with
   `cf:remove-keybinding`.

**Evidence.** `scripts/grab-gate.sh`: a real libwayland client, with xdg-shell generated from our
vendored XML by `wayland-scanner`, asks to be moved with the serial from a button event we sent;
the window moves to the drag's delta, stops on the release and is not moved again; its pixels are
at the new position; a right-button drag produces `configure 240x180` from a 200x150 window and a
(40,30) drag; Alt+F1 raises the bottom of two windows and focuses it; Alt+Esc stops the loop; the
client is still connected at the end. Unit tests cover the rule the gate cannot show: a serial we
never issued, or a real one without focus, is refused, and a grab's second ending is a no-op.

**Consequences.** Escape-to-cancel is not installed by default: a compositor binds it to
`cf:end-active-grab`. Window menus, keyboard grabs, popup grabs, a focus stack and edge-anchored
resizing are the next slices; the grab object, the serial predicate and the key path do not change
when they arrive.

---

## D34 — The client speaks surfaces and shm, and a nested session is a headless compositor with a parent

**Status:** accepted

**Context.** Phase 3's last pieces needed two things the tree did not have: a client library that
can create and draw a surface (it could connect, bind, roundtrip and receive events, and nothing
else), and a backend that presents our output inside another compositor. Both were listed in
`docs/roadmap.md` under `cf.backend.nested`; neither needs libwayland, a display or hardware. The
live-session demo of a nested window needs its own authorization and was not part of this slice.

**Decision.**

1. **The client library implements the requests a compositor needs, one method per request, and
   nothing more**: surfaces and regions, shm pools and buffers, seat devices, and the xdg-shell
   toplevel handshake. Each method is a `check-live`, an id allocation where the XML has a
   `new_id`, and one `send-request`. A child speaks its parent's version, clamped to what the
   interface knows (`allocate-child`).
2. **A bound global gets the class its interface registered**, not a bare `proxy`: a class table
   keyed by wire interface name, filled at load time. Both directions use it — `bind` and a
   server-chosen id in an event. Without it `wl_seat.get_pointer` would return something with no
   methods, and the failure would appear one call later.
3. **`object-id-of` is a generic function, not an `etypecase`.** A `client-buffer` is not a proxy
   but attaches as one, so `ATTACH` takes the struct and the encoder asks it for its `wl_buffer`
   id. An `etypecase` in `proxy.lisp` cannot know about a class defined later in `shm.lisp`.
4. **The client owns a memfd and a read-write mapping; the compositor gets the descriptor once.**
   `wl_shm.create_pool` carries it as ancillary data and spends no octets on it (D23). The client
   keeps its own descriptor only because its mapping was made from it, and keeps the mapping for
   as long as its buffers live. Geometry is checked client-side before the wire: a buffer larger
   than its pool is a client bug, and the compositor's answer would arrive as a protocol error
   after the pixels were written.
5. **A nested session is a `headless-compositor` with two function slots**, `frame-preparer` and
   `frame-presenter`. Nothing in `cf.backend.headless` knows what a parent is: the preparer returns
   the target to draw into and the presenter is called after the scene is rendered and before the
   nested clients' frame callbacks fire. This is the backend seam `docs/framework.md` §2 asked
   for, at the size the second backend justified.
6. **The nested output is drawn straight into the parent's buffer.** The target is a pixman image
   over the `wl_shm` mapping (`make-target-over-pointer`), not a Lisp vector mirrored into one:
   there is no copy per frame, and `target-octets-copy` exists only for screenshots. Two buffers
   are used; a frame that finds both owned by the parent is **deferred**, not queued — the dirty
   flag stays set and the parent's `wl_buffer.release` re-arms the frame. The parent's
   `wl_surface.frame` callback is the frame clock: at most one frame is in flight.
7. **The parent sees an ordinary toplevel when it offers `xdg_wm_base`**: a title, an app id, an
   initial commit with no buffer to ask for a configure, `ack_configure` for every configure, and
   a `pong` for every `ping` (the pong lives in the client library: a client that ignores a ping is
   a client the parent may kill). A parent without xdg-shell gets a roleless surface, which our own
   headless compositor maps at the client's attach offset.
8. **The nested output's size is fixed at start.** A configure offering another size is
   acknowledged and its size ignored. A client may choose its own size, so this is legal, and
   resizing the inner output (scene dimensions, target, scene nodes) is a separate change; the
   nested window not following a parent-driven resize is a documented v0 limit. **Amended by
   D37 item 2**: the size now follows the parent, because a tiling parent's configure is how a
   nested session learns how much space it was given.
9. **Input crosses as reports, not as shared state**: a parent motion becomes
   `cf:inject-pointer-motion`, a button becomes `cf:inject-pointer-button`, a key becomes
   `cf:inject-key` after its evdev code is translated through our key table. Modifier masks are
   recomputed from *our* keymap by the one key path every backend uses, because the parent's masks
   belong to the parent's keymap and our clients are sent ours (D28). A key our table has no name
   for is dropped rather than guessed. The parent's keymap descriptor is read and closed — a
   client that never closes a received descriptor leaks one per keyboard.
10. **Two reactors, polled.** The parent connection and the nested compositor have separate epoll
    instances and `nested-dispatch` advances both; a merged wait is phase-4 work, and a nested
    session is a test and debugging backend. `start-nested` takes an optional `:pump` so that the
    in-process gate can run the parent's reactor while the nested backend waits, without the
    backend knowing the parent is in the same image.

**Evidence.** Gate clause 15 (`scripts/nested-gate.sh`): one image, two sockets, a real
`weston-eventdemo` inside the nested session. The parent maps our window with the title and app id
we sent and configures it activated; the parent's frame equals the nested compositor's own target at
five sample points and has content of its own; a pointer motion and a Shift+q injected into the
*parent* are printed by the client inside the *nested* session at the same coordinates with
unicode 81 and mask 0x1; the parent's keymap descriptor crossed (6978 octets); teardown removes the
parent's toplevel, empties its client list and leaks no descriptors. Eight new client tests pin the
wire: the request opcodes and argument order for surfaces, regions, seats and xdg-shell, that a
pool's descriptor really is attached and names the same file as our mapping, that pixel helpers
check bounds, and that a `ping` produces a `pong`.

**Consequences.** Nesting into a *foreign* compositor on the live session is possible now but is
not demonstrated here: it needs a window on the user's session and its own authorization. Client
cursor surfaces, buffer scale and transform, damage-driven partial updates, popups, and a merged
reactor wait are the next slices; none of them changes the seam this decision introduces. A trap
worth recording: `wl_keyboard.release` and `wl_touch.release` are opcode 0 (the interfaces have no
other request), not opcode 1 like `wl_pointer.release`.

---

## D35 — A render target's pixels live in foreign memory, and C never keeps a pointer to a Lisp object

**Status:** accepted

**Context.** Phase 2a put a render target in a Lisp octet vector: convenient to allocate, easy to
read back, and pixman draws into it in place. The pixman image is created once, in `make-target`,
and holds the vector's address for the life of the image. Phase 3e's nested backend needed a
target over a `wl_shm` mapping, which prompted a second look — and a unit test that forced a full
GC between creating a target and drawing into it failed 100% of the time: the vector had moved,
pixman was still writing to the old address, and `frame-pixel` read the new one, so the frame was
background with no error anywhere. The same latent bug had been producing a rare flaky failure in
the cursor tests (about one run in ten under CPU load) since phase 3c.

**Decision.**

1. **Targets own foreign memory** (`make-target` uses `cffi:foreign-alloc`), and
   `make-target-over-pointer` is the same shape over memory someone else owns (a `wl_shm`
   mapping). The two differ only in who frees the memory; `destroy-target` releases the image and
   only frees what `make-target` allocated.
2. **Readback copies** (`target-octets-copy`) instead of returning a vector that is the target.
   The PNG writer and tests use it; the render path never does.
3. **A Lisp vector may be handed to C only inside the call that uses it.** The cursor bitmap is
   the remaining case: it is copied through `with-pointer-to-vector-data` for the duration of one
   `composite32`, and the pixman image over it is unref'd before the block ends. Nothing keeps a
   SAP to Lisp memory across calls.
4. **The regression is a test, not a comment**:
   `a-target-survives-a-full-gc` runs a full GC between creating the compositor and rendering, and
   asserts the cursor's white pixel is still there. It is in the suite because this failure is
   invisible without forcing it.

**Evidence.** Before the change, a script that allocates, calls `(sb-ext:gc :full t)`, then
renders reported `stored #x12024C2A40 vector-now #x1200D23FC0 image-data #x12024C2A40` — the
image pointed at the old address after the vector moved — and `frame-pixel` returned the
background; the same script after the change returns `#xFFFFFFFF`. The new unit test fails on the
old code and passes on the new. The unit suite is 201 tests and passes repeatedly under CPU load,
where the cursor flake used to appear.

**Consequences.** A target is no longer a Lisp vector, so anything that wants to read pixels does
a copy; `target-octets` is gone. `fill-target` writes word at a time through `cffi:mem-aref`
(slower than a vector loop, and invisible next to compositing). The nested backend and the
headless backend now share one target representation, which is why the nested path could render
straight into the parent's buffer with no copy in the first place.

---

## D36 — A compositor is a subclass, a press is policy, and tinywl places at the origin

**Status:** accepted

**Context.** Phase 3's exit slice is `cl-tinywl`: a working port of tinywl.c over the
framework. Everything tinywl.c is *made of* — the event loop, xdg-shell, the seat, the keymap,
the scene, the renderer, the frame clock — already existed, so the slice was going to be small.
Two things stood in the way of it being only policy. The framework built a fixed class
(`headless-compositor`) with no way to specialise behaviour, and it decided for the compositor
what a pointer press meant. And a client's `set_cursor` surface, which nothing draws yet, was
being given a scene node like any other surface: at (0,0), hit-testable, and first in the stack
order, where the parity gate's Alt+F1 promptly raised a 32x32 arrow instead of a window.

**Decision.**

1. **`make-headless-compositor` takes `:compositor-class`,** defaulting to `headless-compositor`,
   and `headless-compositor` is exported. A compositor subclasses it and passes its own class;
   `cf:on-new-toplevel` and the new `cf:on-pointer-button` dispatch on that object, so the class
   *is* the policy (D7: classes, not vtables). `start-nested` takes the same keyword and passes
   it through, because a nested session is a session of *this* compositor: the same methods must
   see input that arrived through a parent's seat.
2. **A pointer press is a generic function** (`cf:on-pointer-button`). Its default method is
   D32's rule unchanged: focus what is under the pointer, then send the button. A compositor
   specialises it and calls `call-next-method` for the presses it does not want — and a press
   it consumes is a press the client never sees, so the client must not see the release either.
   A grab still takes precedence: while one holds the pointer, no policy is consulted.
3. **A client's cursor surface is not a window.** `wl_pointer.set_cursor` records the surface;
   `ensure-scene-node` refuses it, so it is neither drawn, nor hit-tested, nor raised. Drawing
   it is phase 5, and a compositor's own cursor is what v0 draws.
4. **`cycle-views` cycles windows, not buffer nodes** (`window-node-p`: a buffer node whose
   surface has a shell role). The two bugs in 3 and 4 are the same mistake, and the parity gate
   found both.
5. **A move or resize request whose button is already up starts no grab.** The grab must end on
   the button that began it; a request that arrives after that release (a click whose press and
   release were read in one dispatch, which is what injected input does) would otherwise leave
   the pointer owned by a drag nobody is making, and the next click would go to the grab instead
   of the window. This is how `dragged-button`'s `#x110` default went away.
6. **cl-tinywl is tinywl.c's policy, including its placement.** Every window goes to the output
   origin, overriding the framework's cascade: the stack is the layout, and a port that quietly
   improved on the original would make the comparison meaningless. Where it differs, it says so:
   tinywl.c has no compositor-side drag (its moves and resizes come from a client's titlebar
   request, gate clause 14), and PLAN.md's exit gate asks for one, so Alt+left moves a window and
   Alt+right resizes it from the edge under the pointer, choosing the edge with a 12-pixel margin
   and defaulting to the bottom-right. `install-keybindings` *replaces* the framework's default
   table rather than adding to it, and Alt+Esc sends `xdg_toplevel.close` to every mapped window
   before stopping the loop — one request, and the difference between a session that ends and one
   that is cut off.

**Evidence.** Gate clause 16 (`scripts/tinywl-parity.sh`), which runs the same scenario twice:
31 checks headless and 33 nested (the two extra are the parent's teardown), each with two real
libwayland clients — `weston-eventdemo` printing every key and every configure, and the compiled
move client as a uniform green window. Headless and nested: both windows land at (0,0); the top
window's pixels are at the sample point and the lower one's come back when it is dragged aside
by exactly the pointer's delta; the click moves the keyboard; the focused client prints
`key key: 16, unicode: 81` and the unfocused one prints nothing further; Alt+right at the corner
puts `resize width: 240, height: 180` in the client's output and yields a 240x180 buffer; Alt+F1
raises the bottom window; Alt+Esc stops the loop with both clients still connected, closes them
by request, and no `wl_display.error` in either client's `WAYLAND_DEBUG=1` stream, which is also
checked for an ordered `get_registry` → `configure` → `ack_configure`. The nested run ends with
the parent holding no window and no clients of ours. Eleven unit tests (`wayland.test.tinywl`)
pin the parts a gate cannot isolate: `edges-at` at every side and corner, placement at the
origin and stacking, a move grab following the pointer's delta and stopping, a resize grab asking
for the size the drag implies without resizing the node, Alt+left/Alt+right starting the right
grabs, a plain press not starting one, Alt over the bare output not starting one, the bindings
being tinywl's own, Alt+Esc stopping the reactor, and `:compositor-class` being honoured. The
suite is 212 tests in 10 suites.

**Consequences.** Adding a compositor's behaviour no longer needs a framework change: subclass
what is there, specialise the two `on-*` generics, and pass the class in. Anything that treats a
`buffer-node` as a window must now ask `cf.backend.headless:window-node-p` (or check the shell
role itself), because cursor surfaces and roleless surfaces are buffer nodes too. Client cursor
surfaces are recorded and ignored rather than drawn — a visible gap, listed as phase 5, not a
silent one. Popups, the focus stack, edge-anchored resizing and a nested window on a *foreign*
compositor remain the rest of phase 3.

---

## D37 — A nested output follows the parent's size, a press may start a client, and a focus event never names another client's surface

**Status:** accepted

**Context.** The phase-3 exit slice shipped and the first manual test of it produced three
findings, none of which a gate had asked about. The nested window appeared too small for the
space the session had given it. Nothing could be started *inside* it: the environment's
`WAYLAND_DISPLAY` names the parent, so a client started from a shell lands outside the window
you meant — and `kitty` needs an EGL surface, `xterm` needs XWayland, so neither could work
anyway. And the first launcher that did connect (`weston-terminal`) was killed immediately by a
protocol error: `invalid object (3), type (wl_shm_pool), message enter(uoff)`.

**Decision.**

1. **A press is where a client may come from.** `tinywl:launch` starts a command as a client of
   *this* compositor's display: the child inherits our environment with `WAYLAND_DISPLAY`
   replaced by our own socket name, through `/bin/sh` so `HOME`, `PATH`, `TERM` and the locale
   survive (`:environment` would replace all of it). `Alt+Shift+Return` binds it, not
   `Alt+Return`: the latter is every compositor's "open a terminal", so a parent session would
   take the key before a nested tinywl saw it. `*terminal-command*` is a special variable, so
   what to launch is policy the REPL can change (D14); `weston-terminal` is the default because
   it is toytoolkit over `wl_shm` and works on this renderer today. `--launch CMD` does the same
   at startup, which matters when the parent has the key bound: then there is no key to press.
   `stop` closes the display first, so the clients see EOF, and signals whatever is left.
2. **The nested output follows the parent's configure.** A `xdg_toplevel.configure` carrying a
   non-zero size resizes the output, the scene and the shm buffers (new pool, new buffers, new
   pixman targets over their mappings). This supersedes D34.8. A tiling parent configures the
   slot it gave us; ignoring that drew a 1024x640 window inside a much larger slot, which is
   what "too small" was. A configure of 0x0 is "choose for yourself" and changes nothing. Inner
   clients are not resized — a client's size is its own statement — so a window may end up larger
   than the output, which is the same thing that happens on a small screen. The default output
   size also went from 512x512 to 1280x800: the old number was one a *test* liked.
3. **A focus event never names another client's surface.** `wl_seat.get_pointer` and
   `get_keyboard` send `enter` immediately when the seat already has focus, so a new client does
   not have to wait for a motion — and they sent the *focused surface* whatever client it belonged
   to. An object id means nothing across connections: the new client reads it as whatever holds
   that id in its own table. That is the bug in the context, exactly: weston-terminal's id 3 was
   its shm pool, we named client 2's surface 3, and libwayland killed the connection with the
   error above. Both now check `(eq (resource-client focus) client)` first; the client gets its
   real `enter` at the next motion or focus change. A stale `wl_output` is the same mistake from
   the other direction, so `client-output` also drops an output the client has released instead of
   naming a recycled id.

**Evidence.** Gate clause 16 grew to 32 checks headless and 38 nested. Both runs now start a
client through the key binding and require a *new* client on our own display with a mapped,
non-zero window (weston-terminal, three clients in total). The nested run also configures the
nested toplevel from the parent side (`request-toplevel-size 800x600`) and requires the inner
output, the scene and a fresh presented frame to follow it, with the window that was inside still
drawn at its old position. The seat bug is what the launcher check found: before the fix the
terminal connected and was disconnected within a second, in the nested run only, because that is
the first time a client has ever connected while another client's surface held the focus. Two
unit tests join it: `resizing-an-output-resizes-the-scene-and-the-target` (the target is
replaced, not written past its end) and a third keybinding in
`tinywl-installs-its-own-bindings`. 214 tests in 10 suites.

**Consequences.** A nested session is usable by hand: start it, get a terminal, type in it. What
it still cannot do is what a *terminal* needs to be pleasant — clipboard (no data device, phase
6), file dialogs and menus (no `xdg_popup`), crisp text on a 2x output (buffer scale, phase 2b)
— and the parent has first refusal on any chord it binds, `Mod1+Shift+Return` included, so
`--launch` is the reliable path on a live session. `wl_pointer.enter`/`wl_keyboard.enter` to a
*new* device while another client is focused is now silent until the focus changes, which is
correct but worth knowing when reading a trace.

## D38 — A frame is presented after it is drawn, and a presenter is handed pixels, not a promise

**Status:** accepted

**Context.** The second manual test of the delivered tinywl slice reported two symptoms that
looked unrelated: the nested window flickered severely whenever the pointer moved, and a
terminal that mapped second was only partly visible — the window above it black below its first
line, its own body a title bar and one line of prompt. Both are one bug. `render-frame` called
the backend's presenter — attach, damage, commit, flush — *before* `scene:scene-render` painted
the scene into the target.

D34.5 already said the presenter is "called after the scene is rendered and before the nested
clients' frame callbacks fire", and `docs/framework.md` §2 said the same, so this was a
phase-3e regression against a decision rather than a missing one. The gate could not see it: the
nested run's parent lives in the same image, so it composites only after we have finished
drawing, by which time the buffer we committed *has* been painted. A real parent composites
whenever it likes. A probe made the difference visible in numbers: with one `weston-simple-shm`
window, every presented frame carried **0** sampled non-background pixels while the drawn target
held 7384, and a PNG of the parent's composited output taken inside the commit window was black
apart from the parent's own cursor. After the ordering fix the same probe reads 7384 at commit,
and the parent's output is the client's frame.

The mechanism is worth stating because it is a property of the seam, not of tinywl: a nested
target *is* the parent's `wl_shm` mapping. Committing it hands the parent a buffer to read at a
moment of its own choosing, so pixels written after the commit are pixels the parent may or may
not see. A motion that produces one frame per event then shows the parent an alternating mix of
background and half-painted frames — the flicker — and the frame a client stops at (its last one,
with nothing further dirty) can be the one the parent never sees — the half-drawn window.

**Decision.** The frame order in `render-frame` is fixed and is the whole of this decision:

1. **fill** the target with the background;
2. **prune** surfaces that are gone or unmapped;
3. **draw** the scene (`scene:scene-render`);
4. **present** — the backend's presenter, given a target that already contains the frame it is
   asked to present;
5. **release** each drawn surface's buffer and fire its frame callbacks.

Presentation stays before the release loop, not after the callbacks: a client whose buffer is
back may redraw at once, and D25's rule is that the release happens at presentation. What is
forbidden is presenting a target that has been cleared but not drawn, because "committed" then
means nothing about the pixels. A presenter is therefore handed *pixels*, and a backend that
wants them earlier has the wrong contract.

**Evidence.** Gate clause 16 grew by one check, nested only, because the presenter exists only
there: it wraps the presenter, asks for three frames, and requires the target to hold
non-background pixels at every one of them (`lit-pixel-count`). Run against the old order it
fails with `(0 0 0)`; against the new one it passes. Clause 16 is now 32 checks headless and 39
nested — 71 in two runs — and the gate is 16/16. 214 tests in 10 suites are unchanged: the
ordering is a property the gate can observe with a real client and a real parent, and a unit
test with a stub presenter would only restate the source.

**Consequences.** A nested session's frames are now what the parent shows, so the manual test's
flicker and its half-drawn window are the same fix. Two things it does not change: v0 still
repaints the whole target and damages all of it every frame (2b), so a moving pointer produces a
full-window frame per motion event — correct now, but more work per event than a damaged frame
would be; and the parent still upscales our 1x buffer on a 2x output, which is the blur D29
records. The general lesson is recorded here rather than in the code alone: **a shared-memory
target must be announced only after it is final, and the gate for a cross-process seam has to
composite on the far side of that seam.** An in-image parent is a test double for the *protocol*,
not for the *timing*.

## D39 — The pointer's image is the backend's business, and a nested session draws none

**Status:** accepted

**Context.** The third manual test, of the build with D38 in it, showed two pointer images
stacked at the same place inside the nested window: a small plain white arrow, and a themed
arrow with an outline at a larger size. The small one was ours — `cf.scene`'s 16x16 built-in
cursor, drawn into the output and then upscaled by a parent running at scale 2. The larger one
was the parent's own cursor, which that compositor draws over *every* surface it displays,
including ours. Two cursors at one pointer position is not a rendering detail: it is a wrong
picture, and it is what "some pointer image handling bugs" looked like.

The code had made this likely in two ways. `render-frame` never looked at
`compositor-cursor-visible-p` — the slot existed, was exported, and was read by nothing, so a
backend that wanted no cursor had no working way to say so. And nothing about the nested
backend said whose image the pointer is.

Related, and worth recording while it is in view: the client-set cursor
(`wl_pointer.set_cursor`) is still ignored by design (phase 5, `cursor-surface-p`), which is why
weston-terminal's own I-beam and arrow never appear inside the window. The
`could not load cursor 'dnd-copy'` / `'dnd-none'` lines in a session log are that client's own
cursor-theme lookups failing — no installed theme ships those names — and are not ours to fix;
they are also the clearest evidence that clients are asking for cursors we do not honour.

**Decision.**

1. **One flag, projected where it is used.** `COMPOSITOR-CURSOR-VISIBLE-P` is the compositor's
   statement about whether its output draws a pointer image; `render-frame` copies it onto the
   scene's `SCENE-CURSOR-VISIBLE-P` immediately before drawing. The scene keeps its own flag
   because `SCENE-RENDER` must stay usable on a bare scene (the unit tests do), but a session
   sets the compositor's. The previously dead accessor now means what its name says.
2. **A nested session draws no cursor.** `start-nested` sets the flag to NIL: the parent draws
   the pointer over our surface, from its own theme, at its own scale and size. Ours would be a
   second arrow, blurrier, and the wrong size wherever the parent is scaled. This is what other
   nested compositors do (weston's X11/Wayland backends, wlroots' embedded backends), and it is
   the honest division: the compositor that owns the seat owns the pointer's picture.
   **Revised by D41:** hiding our cursor is only half of that division. The other half is drawing
   the *client's* image, and the session keeps its own arrow as the fallback — the parent is
   blanked for as long as we are the ones drawing. `start-nested` no longer sets this flag.
3. **A client's cursor surface still does not appear** (phase 5). Hiding our own cursor makes
   the parent's themed pointer the one a person sees, which is right for a nested session and
   wrong for a bare one — in a headless or a finished compositor, phase 5 is where a client's
   cursor image gets drawn, from the surface and hotspot the seat already records.

**Evidence.** Gate clause 16 grew by one check, in both runs, asserting the pixel at the parked
pointer with a per-mode answer: headless it is the cursor's white body (`#xFFFFFFFF`, drawn by
this session), nested it is the background (`#xFF000000`, left to the parent). Run against the
old behaviour the nested run fails it with `#xFFFFFFFF` — the doubled arrow, in a number. 33
checks headless, 40 nested, 73 in two runs; the gate is 16/16 and the suite is 214 tests in 10
suites, with `a-hidden-cursor-is-not-drawn` now setting the compositor's flag rather than the
scene's.

**Consequences.** The nested window shows one pointer, the parent's. What this does *not* fix:
the inner output is still 1x and upscaled by a scaled parent, so text is soft (D29, phase 2b);
a client's own cursor image is still not drawn anywhere (phase 5); and a nested session cannot
change the parent's cursor shape (that needs `wp_cursor_shape_v1`, or `wl_pointer` constraints
for pointer lock — neither is in the plan's phase 3). The general lesson: **a flag with no
reader is a bug report waiting to be written.** This one was exported, documented in the package
and read by nobody, which is exactly how a backend ends up drawing a second cursor because there
was no supported way not to.

## D40 — A surface a client names as its cursor image is never drawn, in either order

**Status:** accepted

**Context.** The fourth manual test, of the build with D38 and D39 in it, found two pointer
images again — but a different pair: the parent's cursor, which follows the mouse, and a *second*
one stuck in the nested window's top-left corner that changed shape as the pointer crossed the
inner terminal's borders (an arrow in the body, a left-edge resize cursor on the border). A
shape that changes when the *client* changes it is the client's own cursor image: weston-terminal
installs one with `wl_pointer.set_cursor`.

A cursor surface has no shell role, so it takes the framework's roleless path, which exists so
that phase 2a could draw a bare `wl_surface`: a scene node at the scene origin, drawn where the
client's attach offset says. `cursor-surface-p` was supposed to keep cursor surfaces off that
path, and it asks the seat a narrow question — *is this surface the pointer's image now?* — which
leaves two holes.

1. **Ordering.** `wl_pointer.set_cursor`'s image takes effect at the surface's *next* commit, so
   both "name then commit" and "commit then name" are legal. In the second order the commit sees
   a surface that is not yet anybody's cursor, gets a node, and keeps it: the image then sits at
   the output's origin and updates whenever the client changes it. That is the stray cursor.
2. **Nothing could take a node back.** `ensure-scene-node` gave a roleless surface a node but
   never recorded it in `SURFACE-SCENE-NODE` — only `on-new-toplevel` did that, and that runs for
   shell surfaces. A roleless node was therefore invisible to everything that finds a surface's
   node by looking at the surface: `prune-surfaces` could not remove it when the surface unmapped
   (a latent leak of nodes for bare surfaces, found while fixing this), and a cursor image that
   had been given one could not be withdrawn.

**Decision.**

1. **A roleless surface records its node.** `ensure-scene-node` sets `SURFACE-SCENE-NODE` for the
   bare-surface case as well, so "the node this surface is drawn through" is a fact for every
   surface that has one. A consequence worth stating: a node whose surface unmaps is now removed,
   which is what `prune-surfaces` always meant to do.
2. **Being named as a cursor image is durable.** A new hook, `WAYLAND.SERVER:SEAT-CURSOR-CHANGED`
   (default: do nothing, the `seat-focus-changed` pattern), is called by `wl_pointer.set_cursor`.
   The framework's method sets `SURFACE-POINTER-IMAGE-P` for good and withdraws any node the
   surface already has. The protocol gives a surface no way back to another role, so a mark that
   never clears is the honest model.
3. **Two guards, two questions.** `cursor-surface-p` keeps answering "is it the cursor *now*"
   (cheap, and it stops the node being created at all in the ordinary order); the flag answers
   "has any client ever named it". `ensure-scene-node` refuses on either.
4. **Client cursor images are still not drawn** — phase 5. What a person sees is the
   compositor's own cursor, or, in a nested session, the parent's (D39). This decision is only
   about never drawing one by accident, at the wrong place.

**Evidence.** A probe with a real headless compositor and a hand-made cursor surface, in both
orders: committed-then-named created a node (`node T`, no flag) before the fix, and after it the
same sequence leaves `node NIL` with the flag set, while named-then-committed never creates one.
The unit test `a-surface-named-as-the-pointer-image-is-never-drawn` asserts the node *slot* rather
than the return value of the creating call — "the commit created nothing" and "the surface is
still drawn through the node it had" are different states — and deleting the withdrawal makes it
fail, which is how the assertion earned its place. Gate clause 16 grew by two checks in both runs:
a real `weston-terminal` names two cursor surfaces out of five, and none of them has a scene node.
35 checks headless, 42 nested, 77 in two runs; the gate is 16/16 and the suite is 215 tests in 10
suites.

**Consequences.** The stray cursor is gone for both orderings, and it goes away on the next
`set_cursor` in a session that already has one. Bare surfaces' nodes are now pruned when they
unmap, which is a behaviour change worth knowing when reading the shm gate's expectations
(`surface-scene-node` is no longer NIL for a roleless surface). What this does not do: draw a
client's cursor image (phase 5 — it needs the hotspot the seat already records and the
`wl_surface`-as-cursor path this decision deliberately keeps out of the scene), or make a nested
session able to change the parent's cursor shape. The lesson, recorded because it took four manual
tests to surface: **a role object whose state is only ever added is a state machine missing its
exit, and a guard that asks "is it X now" cannot defend a surface that will become X later.**

## D41 — The pointer's picture follows the client, and a nested session lends its pointer out

**Status:** accepted

**Context.** D39 stopped a nested session drawing a cursor of its own, because the parent draws
one over the same spot. That was right about the *doubling* and wrong about the *shapes*: the
fifth manual test found that a terminal's I-beam over its text, its arrow over its title bar and
whatever a client says its frame edge means never appeared at all. What a person saw was one
arrow everywhere. The client's contribution to the cursor — "the pointer *means* this here" — was
being recorded by the seat (`wl_pointer.set_cursor`, since the first slice) and then thrown away,
because D40 kept that surface out of the scene and nothing else drew it.

**Decision.**

1. **A client's cursor image is drawn, at pointer minus hotspot.** `SCENE-RENDER` draws
   `SCENE-CURSOR-SURFACE` when that surface has a current buffer (and has not been destroyed),
   at `(pointer - hotspot)`, and falls back to the built-in arrow otherwise. This is the one place
   the hotspot means anything, so it is where it is applied. The image is *not* released per
   frame: a cursor image is held until the client replaces it, which is what cursor images expect
   (`wl_buffer.release` for a picture that is redrawn every frame would let a client rewrite the
   pixels under the pointer).
2. **The frame path asks, rather than being told.** There is no event that says "the pointer's
   picture changed and a frame is due": a client may name an image and commit nothing, and a
   client that hides its cursor sends no commit at all. So `render-frame` compares the scene's
   image with `SEAT-POINTER-CURSOR-IMAGE` — the cursor image of the pointer whose client has
   *pointer focus* — and marks the frame dirty when they differ. One comparison per frame, and it
   cannot go stale the way a missed event would.
3. **The division is by picture, not by session.** A nested session draws the client's image and
   tells the parent to draw nothing while it does — `wl_pointer.set_cursor` on the *parent*
   connection with a 1x1 fully transparent shm image of our own — and gives the parent its cursor
   back (`set_cursor` with no surface) when there is no client image to draw. Over the bare
   output, and over windows whose clients set none, the parent's cursor is what a person sees,
   which is the "the outer cursor becomes the background cursor" half of the expectation.
   `COMPOSITOR-CURSOR-VISIBLE-P` (D39) keeps its narrow meaning: whether *this session's own*
   arrow is drawn. A client's image is the client's, and is drawn when it exists.
4. **`WL_POINTER.SET_CURSOR`'s serial is now kept** on the nested backend's parent pointer, because
   set_cursor requires the serial of a recent enter and the session is now a client that sets one.

**Evidence.** A finer probe over a real `weston-terminal` (headless and nested) shows the client's image
arriving and changing with position: hotspot (11, 12) over the text area (its I-beam), (6, 13)
over the frame's left band and (13, 6) over the title bar (its resize and move cursors), and no
image at all over the frame's shadow or the bare output -- which is exactly the sequence a person
crosses the window with.  The first coarse sweep missed the frame band by two pixels and reported
"one image everywhere"; that is worth recording as a caution about sampling a 12-pixel border. A frame dump
of the headless session with the pointer over the text area shows an I-beam drawn from the
client's own buffer, centred on the hotspot — the picture the manual test asked for. In nested
mode the same probe shows the parent's pointer holding our 1x1 blank while the client's image is
drawn and nothing of the sort at a bare-output spot. Gate clause 16 grew by these checks in both
runs — "the client's cursor image became the pointer's picture", "...is the focused pointer's,
hotspot (11, 12)", and nested-only "the parent is told to draw no pointer", "with a 1x1
transparent image", "over the bare output there is no client image" — 36 checks headless, 52 nested
after D42's four, 92 in two runs; the gate is 16/16 and the suite is 218 tests in 10 suites.

**Revised after the sixth manual test.** Two things were wrong. First, a nested session still hid
its *own* cursor, so with no client image there was nothing to draw at all: the pointer disappeared
when it moved from a window onto the bare output, and came back only after leaving the window
entirely (the parent shows its own cursor over its own surfaces). Second, "give the parent its
pointer back" was built on a wrong reading of the protocol: `set_cursor` with no surface means *hide
the cursor* to a compositor, not "use your default". So the rule is now: a nested session owns the
pointer's picture for as long as it exists — it blanks the parent once and again on every enter, and
draws the client's image or, failing that, its own arrow. That makes the background pointer our
16x16 stub rather than the parent's themed one, upscaled on a scaled output; it is the honest
picture, and it is what phase 2b and phase 5 (scale, cursor themes) improve.

**Consequences.** Cursor shapes now change the way a client means them to, in a nested session and
in a headless one, and the nested window shows exactly one pointer at a time — the client's image
where the client has one, this session's arrow everywhere else. What this does not
do: scale the cursor (a 24x24 image on a 2x parent is still upscaled and soft — phase 2b), animate
it (several images per `set_cursor` is `wl_cursor` frame timing, phase 5), or honour a parent that
ignores `set_cursor` from its own clients (a compositor that does would leave its cursor under
ours; ours takes the serial and asks, and that is all a client can do). The lesson, which is D39's
from the other side: **hiding your own cursor is only half a decision — the other half is drawing
somebody else's.**

## D42 — A resize moves the edge under the pointer, and a client's border is a border

**Status:** accepted

**Context.** The sixth manual test reported two things that turned out to be one interaction seen
from both ends. Dragging the left border of a `weston-terminal` resized from the *right* and
bottom edges — the edge under the pointer did not move. And that was true even when the grab did
pick the left edge, because an interactive resize only asks the client for a size: the node's
position was never touched, so the window grew and shrank from its top-left corner and the
opposite edge moved by itself.

Two separate mistakes, then, and the first one hid the second:

1. `tinywl:edges-at` measured its 12-pixel grab margin from the **surface's bounding box**. A
   client with client-side decorations sets an input region that excludes its shadow —
   weston-terminal's is `(32 32 742 499)` inside an 806x563 surface — so its *visible* left border
   is 32 pixels in from the box. A press there was 34 pixels from the box's edge, read as "the
   body of the window", and the body means the bottom-right corner: the resize then moved exactly
   the two edges the pointer was furthest from.
2. Nothing anchored the opposite edge. That was a documented v0 limitation ("until the client
   comes back with a buffer of the requested size there is nothing to anchor"), but the anchor was
   never needed to be guessed: the client's *actual* size arrives as a buffer.

**Decision.**

1. **The grab margin is measured from the part of the window a pointer can reach.**
   `TINYWL:POINTER-REACH` returns the node's rectangle intersected with its surface's input region
   (its bounding box, when there are several rectangles), in output space; `EDGES-AT` measures
   from that. A surface with no input region — every client that does not decorate itself — is its
   own reach, so the old behaviour is the fallback rather than the rule. A client's own border is
   then a border, which is also where the client draws its resize cursor, so the edge the pointer
   is pressing is the edge the picture says it is.
2. **A resize anchors the edge opposite the one being dragged.** `begin-resize-grab` records the
   position of the opposite edge (`anchor-right`, `anchor-bottom`), and `GRAB-ANCHORED` puts the
   node back so that edge stays put **using the node's actual size**: `x := anchor-right - width`
   for a left-edge drag. It is called from `grab-motion` (the client may already have answered an
   earlier event) and from `SURFACE-COMMITTED` (the answer arriving while the pointer is still). The
   window therefore never slides while its content does not: the node moves only when the client's
   size does.

**Evidence.** A probe with a real `weston-terminal` and an `Alt+right` press on its visible left
border: the grab is a `resize-grab` with `+edge-left+` (before the reach fix it was the body, i.e.
bottom-right), the drag asks for 220x180 from a 240-wide window, and afterwards the node is at
x=20 with its right edge still at 240 — the left edge followed the pointer, the right one did not
move. Gate clause 16 grew by four checks in each run ("alt+right on the left border grabs the left
edge", "the left drag asked for 220", "the window's left edge followed the pointer", "and its right
edge did not move"): 40 checks headless, 52 nested, 92 in two runs; the gate is 16/16 and the suite
is 218 tests in 10 suites, with `a-client-border-is-where-the-pointer-can-reach-it` (the reach, and
the fallback for a client with no input region) and
`a-resize-keeps-the-edge-opposite-the-dragged-one-still` (the anchor arithmetic, and that a
right-edge drag leaves the left edge alone).

**Consequences.** Dragging any border resizes from that border, in either the compositor's grab
(`Alt+right`, now reachable on all four sides) or the client's own request. Two things it does not
do: honour a *minimum* size the client sets (`xdg_toplevel.set_min_size` is recorded nowhere yet, so
a client can be squeezed past its own minimum until it clamps itself), and keep the anchor for the
*duration of a client-initiated* resize that the client finishes after the grab ends — the anchor
is applied while the grab is active and on the commits that arrive during it, which is the whole
drag. The lesson is the one this slice keeps teaching: **"the body" and "the border" are decisions
that need the same geometry the pointer does, and a client's decoration is part of its geometry.**

## D43 — A window is dragged inside its output, and a resize speaks geometry

**Status:** accepted

**Context.** The seventh manual test found two things, both about a drag not matching the
pointer. Resizing a `weston-terminal` from its frame jumped by a large amount on the first small
motion and then tracked 1:1. And a window could be dragged out of the nested output entirely,
where it could not be seen or clicked again — worse, with the outer pointer off the window the
grab outlived its pointer, so the session kept moving a window nobody was dragging.

The jump had one cause. `xdg_toplevel.configure`'s size is the surface's **window geometry**, and
`xdg_surface.set_window_geometry` is where a client declares it. `cf.grab` did its arithmetic in
*buffer* coordinates: a client with client-side decorations answers a buffer-size request with a
window 68 pixels wider than asked (weston-terminal's geometry is `(32 32 742 499)` inside an
806x563 buffer), so the first configure already moved the edge by the decoration and every motion
after it moved it by the drag. The server has stored the geometry since the xdg-shell slice, with
a note that nothing read it yet.

The lost window had two causes as well: nothing clamped a move, and a grab only ended on the
button that started it — a button that a nested session never sees released once the outer pointer
has left its surface.

**Decision.**

1. **Resize arithmetic is in window geometry.** `CF.GRAB:NODE-GEOMETRY` returns a node's geometry
   `(x y width height)` from its surface's `xdg_surface.set_window_geometry`, falling back to the
   node's own size for a surface that sets none. `begin-resize-grab` starts from the geometry size
   and anchors the *geometry's* opposite edge in output space; `grab-anchored` places the node so
   that edge stays where it was; `grab-resize` asks for a geometry size, which is what a configure
   means.
2. **A move is clamped to the output it lives in.** `CLAMP-TO-OUTPUT` keeps a window that fits
   fully inside the output and lets a window larger than the output be moved only as far as the
   output's opposite edge, so it always covers part of the output rather than sliding off it.
   `begin-move-grab` takes the output size (`:output-width`/`:output-height`, both NIL meaning
   "unbounded"), and both call sites — the framework's `toplevel-move-requested` and cl-tinywl's
   `begin-interactive` — pass their compositor's size. The *pointer* is deliberately not clamped:
   it is where the device says, and the point is that the window stops while the pointer may not.
3. **A pointer that leaves the output ends the grab.** `cf:inject-pointer-motion` ends an active
   grab when the position is outside the output, with reason `:pointer-left-output`. A drag whose
   pointer is gone is a drag nobody is making, and a nested session receives exactly that as a
   `wl_pointer.leave` from its parent. (A grab that outlives its pointer also leaves the *next*
   press going to a grab instead of to the window, which is the failure this prevents.)
   *(Refined by D47: a position outside the output is now clamped for the grab, and a grab ends
   only when the backend says the pointer left. The reason above still holds for that case — a
   leave is a pointer that is gone — but it was being inferred from a coordinate, which ended
   drags that were still meaningful on the other axis.)*

**Evidence.** A probe with a real `weston-terminal`: a left-edge drag of 50 pixels asks for a
geometry of 692 (from 742) rather than the buffer's 806, the client answers 688 (its own 2-pixel
frame rounds the request), and the *visible* right edge — node x + geometry x + geometry width —
is 774 before and after. Dragging the window far past the output's corner leaves it at (312, 362)
in a 512x512 output, i.e. flush with the corner, with the pointer itself still at 511. A pointer
moved to (-1,-1) during a drag leaves `compositor-grab` NIL. Gate clause 16 grew by eight checks
across the two runs: the clamp and the pointer position, the leaving-the-output release, and on a
decorated window "it has client-side decorations", "alt+right just inside the visible left border
grabs the left edge", "the visible right edge did not move (774 -> 774)", "and its geometry shrank
by the drag (742 -> 688)". 48 checks headless, 60 nested, 108 in two runs; the gate is 16/16 and
the suite is 221 tests in 10 suites, adding `a-move-is-clamped-so-the-window-cannot-be-lost` (both
branches of the clamp), `a-grab-motion-clamps-a-move-to-the-output` (and that the pointer is not
clamped) and `a-window-with-no-geometry-is-its-own-buffer`.

**Consequences.** Dragging and resizing now match the pointer, for decorated and undecorated
clients alike, and a window cannot be dragged out of reach. What this does not do: clamp a *resize*
to the output (a window may grow past the edge, which is a different decision — some compositors
allow it, some do not), keep the node inside on an output that shrinks under it (a configure that
shrinks the output leaves windows where they are, as D37 says), or account for a client that
changes its window geometry mid-drag (the anchor is recomputed from the geometry as it is now, so
it follows the client's own statement). The lesson: **a compositor that speaks buffer coordinates
to a client is speaking a different language than the one the client answers in — and a drag is
only as good as its bounds.**

## D44 — A popup is placed by arithmetic against a box the compositor names, and a menu belongs to its window

**Date:** 2026-11-26
**Status:** accepted
**Slice:** `xdg_popup` + `xdg_positioner`

`xdg_wm_base.create_positioner` and `xdg_surface.get_popup` were the last two v1 requests that
answered `implementation` ("not built yet"), and the header of
`cl-wayland-server/src/xdg-shell.lisp` said so on purpose: a positioner that positions nothing
would be a lie. A menu is the first surface a client creates that the compositor must *place*
rather than let it place itself, so this slice is where the framework first has to answer
"where is that, in your coordinates" — and the answer has to survive the parent moving.

Four things were unclear enough to be decided rather than improvised:

1. **The arithmetic is a pure function in the protocol layer, and the constraint box is the
   compositor's.** `xdg_popup.configure` carries x and y relative to the upper-left corner of
   the *parent's window geometry*, not to the output — so the protocol layer can compute the
   whole placement from the positioner's rules plus one box, provided the box arrives in the
   same space. `positioner-place` (rule, box) is therefore pure and unit-tested (anchor point,
   gravity, offset, then flip → slide → resize against the box); the box comes from a
   generic the compositor specialises on the popup's `wl_surface` (`popup-constraint-box`),
   and `cf.backend.headless` computes it as the output in the parent's geometry space:
   `(-parent-x -parent-y output-width output-height)`. Neither side guesses the other's
   coordinates.
2. **A flip that is still constrained is reverted**, which is what the XML says and what a
   naive implementation gets wrong: half a menu above the top of the screen is worse than a
   menu clipped at the bottom, because the *anchor edge* is what the user is looking at. Slide
   clamps a popup larger than the box so that it still covers the box — the same rule as
   `clamp-to-output` (D43) — and resize only ever shrinks, as the spec's wording allows.
3. **A popup's node is placed every frame, from its parent's node.** The configure's position
   is relative to the parent, and the parent moves: a drag, a resize, a cycle. Storing an
   absolute position at configure time gives a menu that stays behind when its window is
   dragged, and re-placing only on configure gives the same thing one interaction later.
   `sync-popup-positions` asks each frame, exactly as the pointer's image is asked for (D41).
   Two smaller rules fall out of the same idea: a popup node is *not* a window
   (`window-node-p` now demands the toplevel role, so cycling cannot raise a menu), and a raise
   takes the window's popups with it (`raise-window-with-popups`) — a menu left over another
   window is a menu for the wrong window.
4. **A popup grab is an owner-events grab that ends on dismissal, not on the button that
   started it.** Inside the stack the client hears the press (a submenu is clickable); outside,
   the compositor dismisses and swallows the press *and its release*, because a client that was
   not sent the press must not be sent the release (the same rule as a consumed key, D33). The
   grab therefore outlives the dismissal until the swallowed release has arrived, which is why
   `popup-dismissed` ends it only when nothing is pending. Escape is the keyboard half of the
   spec's "dismissed by the user"; a grab whose serial is not one this display issued is
   refused, and a refused grab dismisses the popup, as the XML requires.

**Evidence.** `scripts/popup-gate.sh` (gate clause 17), a compiled libwayland client on a
320x240 output with a 300x200 window: the first menu's configure is `(30 30 120 80)` (the anchor
point of `(10 10 20 20)`, bottom-right gravity), its magenta pixels are at (35,35) and
(145,105) with the window's green around them, Escape produces `popup-done` and the pixels revert,
the second menu — anchored at the window's corner, where it would leave the output — is
**flipped** to `(170 110 120 80)` with the requested place (305,205) still empty, and a press
outside it dismisses it with the client's own log showing no click for the closed menu. 24
checks over two clients (the gate's two fixed anchors, and the demo's `--follow-pointer` mode,
which anchors the menu at the pointer and is what a manual test uses). Unit tests: seventeen new ones -- four on the arithmetic (anchor points,
gravity and offset, flip-then-slide-then-resize, and the flip that is reverted), eleven on the
state machine over raw messages (the configure and the copied rule, map/unmap, the topmost
destroy rule, a grab accepted, a grab refused, a grab after mapping, a nested parent without a
grab, a parent with no role, a popup that would be its own parent, no parent at all, and an
incomplete positioner), and two on the framework's placement (a menu is not a window; a menu
follows its window and stays above it). The suite went from 221 to 238 tests; the gate is 17/17.

**Consequences.** Menus, tooltips and dropdowns work, with the placement and the grab a real
client expects, and the same policy holds in a nested session because nothing in it is parent
specific. What this does not do: `reposition` or reactive positioning (v3, so the global stays
v1), popups parented by anything but xdg-shell (a null parent is created and never mapped — no
layer-shell yet), multiple outputs (the constraint box is *the* output, singular), and
server-side placement of a menu that its client positions badly (the compositor adjusts only
what the client asked it to adjust). The lesson: **a surface the compositor places must be
placed from the parent's frame of reference, and asked for again whenever the parent moves.**

## D45 — Focus is history, not draw order; a menu belongs to the window it drops from

**Date:** 2026-11-26
**Status:** accepted
**Slice:** focus stack

Until this slice the compositor had two facts and no way to tell them apart: the scene's children
said what covered what, and "the window that mapped last" said who had the keyboard. Neither
answers the question a person asks by closing a window — *who has the keys now* — and neither
answers what Alt+Tab should visit. A third fact was missing: the order in which windows were
focused.

**Decision.**

1. **The focus stack is its own list: windows, most recently focused first.** The scene's
   children stay *draw* order, which is the compositor's statement about covering (D31/D36), and
   `compositor-focus-stack` is *history*. They coincide in cl-tinywl only because tinywl raises
   whatever it focuses; a compositor that does not raise on focus still has a stack. Every focus
   goes through `focus-surface`, which is where the stack is updated — so keyboard `enter`/`leave`,
   the toplevel's `activated` configure and the history cannot drift apart.
2. **Windows only, never popups.** A popup takes the keyboard while it is up (the spec says the
   topmost grabbing popup always has focus), but a menu in the history would be something Alt+Tab
   could return to after it had gone. Focusing a popup therefore pushes *the window it belongs
   to*: that window is the active window, and the menu is a temporary extension of it. A roleless
   surface — a cursor image, a surface a client mapped for itself — is nobody's window and never
   enters.
3. **A closing window hands the keys on.** When the focused surface is destroyed or unmapped it
   leaves the scene *and* the stack, and the keys go to the most recently focused window that is
   still there; when none is left the focus is cleared. This is the whole point of keeping the
   history: "the one that mapped last" is an answer that survives only until there are two
   windows.
4. **Alt+Tab rotates; it does not toggle.** `focus-stack-cycle` takes the *tail* of the stack
   (the least recently focused window), focuses it, rotates it to the front, and raises it. A
   rotating cycle visits every window exactly once and wraps, and with two windows it *is* a
   toggle — where an MRU toggle with three windows could never reach the third. A real
   hold-Tab-release switcher needs an overlay to show what is selected (a scene node, phase 6);
   the same list will serve it. The raise is part of the cycle's contract and not of
   `focus-surface`'s: a cycle that does not show the window it chose is invisible, and stacking
   stays the compositor's decision, so the policy function raises and the primitive does not.
5. **Focus and raise are separate calls in the framework, one call in tinywl.** The framework's
   click-to-focus moves the keyboard and the stack; it does not raise (D31: a framework cannot
   know whether its compositor wants click-to-raise). cl-tinywl raises on focus and on press,
   which is tinywl.c's rule, so in that compositor draw order follows focus. Alt+F1 keeps
   tinywl.c's own cycle (bottom window *in draw order* comes to the top) and Alt+Tab is the new
   focus cycle — the port gains a binding, it does not replace one.

**Evidence.** Gate clause 18 (`scripts/focus-gate.sh`, `scripts/focus-gate.lisp`) with three
independent `weston-simple-shm` clients on an 800x600 output, moved to (0,0), (150,0) and
(300,0): the last one to map has the keyboard and the stack is (C B A); Alt+Tab focuses A, raises
it (checked as the frontmost scene child), configures A `activated` and C not, and rotates the
stack to (A C B); three more presses visit B, C and A and wrap; a click at (280,10) focuses B and
moves it to the front *without* raising it; closing B hands the keys to A, removes B from the
stack and from the scene, and configures A `activated`; with two windows Alt+Tab toggles; with
one it focuses that window and is otherwise a no-op. 33 checks. Seven new unit tests: the push
order and no-duplicates rule, a popup pushing its window, a roleless surface never entering,
cycling through three windows and wrapping (and raising), two windows toggling, a closed window
handing the keys on down to the last one (and the stack emptying), and an empty cycle. The suite
went from 238 to 245 tests; the gate is 18/18. `tinywl-installs-its-own-bindings` moved from
three bindings to four, which is the test doing its job: the port's keymap is its own statement.

**Consequences.** Closing a window now leaves the keyboard somewhere sensible, and Alt+Tab is
usable in a session with more than two windows. What this does not do: a visible switcher (needs
an overlay), a focus-follows-mouse policy (the hook is `update-pointer` from a compositor's motion
handling), per-output stacks (there is one output), "urgent" or "demands attention" (a client
asking for focus without taking it — `xdg_activation` is not implemented), and the decision this
slice deliberately did not take: **clamping a resize to the output, and re-clamping windows when
the output shrinks** (D43's open question, D37's). The lesson: **draw order and focus order are
two different claims, and a compositor that keeps only one of them cannot answer who gets the
keys next.**

## D46 — A resize stops where the output does, and a shrinking output brings its windows back

**Date:** 2026-11-26
**Status:** accepted
**Slice:** resize clamping / re-clamping

Two questions D43 and D37 deliberately left open, now answered together because they are one
rule seen from two sides: a move was clamped to its output (D43), a *resize* was not
(weston-terminal could be dragged wider than the nested window and disappear past its edge), and
an output that *shrank* left its windows where they were (D37: a parent configure that made the
nested window smaller left half of each window outside it, unreachable). A window that cannot be
seen and cannot be clicked is a window the user has lost, whichever way it got there.

**Decision.**

1. **The dragged edge stops at the output's border; the opposite edge stays put.** That is the
   resize-side twin of `clamp-to-output`: the anchored edge is where it was (D42), so the largest
   size the drag may ask for is the distance from that edge to the output's border on the axis
   being dragged — `resize-grab-max-size`, computed from the anchored *geometry* edges in output
   space and the output size both callers now pass in (`toplevel-resize-requested`,
   `tinywl:begin-interactive`). A right/bottom drag is bounded by `output − anchor-left/top`; a
   left/top drag by the anchored right/bottom edge, so a window cannot be widened out of the left
   either. A client's minimum size wins where the two disagree: a window smaller than its
   client's minimum is a window the client cannot draw.
2. **Clamping speaks window geometry, in one helper.** `clamp-node-to-output` clamps a node by
   its *window geometry* and places the node back from it, because a decorated client's buffer
   starts before its window (a shadow): clamping the node would leave the shadow's width of slack
   (D43's lesson, applied to the whole family). The move grab, the re-clamp and any compositor
   that wants the same rule now call it instead of doing the arithmetic at each call site.
3. **An output that changes size re-clamps every window.** `resize-compositor` calls
   `reclamp-windows` after the new dimensions are in place, so D37's nested case — the parent
   hands us 400x300 where we had 800x600 — brings the windows back instead of leaving them
   outside. It only ever pulls *in*: growing the output again does not push anything out, because
   moving a window is the compositor's or the user's decision, not a side effect of a resize.
   Popups are not moved by it: their node is placed from their parent every frame (D44), so they
   follow for free.

**Evidence.** Gate clause 14 grew three checks with a real compiled client: a second right-drag
that would ask for 1120x1070 on a 512x512 output configures `482x472` — the window's anchored
top-left is (30,40), so the bottom-right edge stops at the border — and the grab ends on the
release. Clause 16's nested run grew two: after growing the nested output to 800x600 it is
configured to 400x300, and every live window must satisfy the clamp invariant (`x` in `[0, W−w]`
for a window that fits, `[W−w, 0]` for one larger than the output), which is what the re-clamp
now guarantees; the run then puts the space back for the rest of the scenario. Four new unit
tests pin the parts a gate cannot isolate: the four edges' bounds and the minimum-wins rule on
the pure function, the bounds the grab *derives* from its anchored edges (both the bottom-right
and the left case), an output shrinking under a window that fits and then under one that does
not, and the geometry-versus-buffer arithmetic (a 742-wide window in an 806-wide buffer is
clamped as 742). One robustness fix came with them: `grab-resize` now ignores a node that is not
a surface instead of erroring, since a grab is a scene object and not every node has a client.
Suite 253 → 257 tests, eleven suites; parity 108 → 110 checks in two runs; the gate is 18/18.

**Consequences.** A resize can no longer lose a window, and a nested session whose parent shrinks
keeps its windows usable. What this does not do: clamp a *client's* own size (a client that
attaches a larger buffer is the client's business — only interactive resizes and placement are
ours), grow a window back when the output does (deliberate, see 3), keep a window inside the
output while its client animates a size change, or compensate for a menu that would now need
re-positioning after a shrink (v1 popups have one configure; `reposition` is v3). Edge-anchored
resizing — moving the node only when the client answers, so a top/left drag does not trail the
pointer — is still open. The lesson: **a bound that holds for one way of moving a window has to
hold for the other, and for the output moving under it.**

## D47 — A grab clamps the pointer; only a backend saying "left" ends it

**Date:** 2026-11-26
**Status:** accepted
**Slice:** resize clamping, second round (a defect the manual test found in D46)

D46 stopped a resize at the output's edge, and the manual test found the flaw in how: resize
a window from its bottom-right corner and, once the height reaches the bottom of the output,
the whole resize stopped — the width would not follow the pointer any more either, although it
had room to. The prose in D43 ("a window cannot be resized out of reach") was satisfied, but the
interaction was not: a person dragging a corner past one edge expects the other axis to keep
tracking, and that is what every desktop does.

A probe with a headless compositor and an injected pointer found two separate facts, and they
had been conflated:

    motion (399,299) -> grab alive, asked (350 250)   ; both axes at their bounds
    motion (350,299) -> grab alive, asked (310 250)   ; y at its bound, x keeps tracking
    motion (390,320) -> grab NIL                      ; the pointer left the output

So the arithmetic was right and the *axes* were never coupled. What ended the resize was
`inject-pointer-motion`'s rule from D43: a position outside the output ends the grab, because a
grab that outlives its pointer swallows the mouse. That rule is right about a pointer that is
*gone* — and wrong about a pointer that is merely past an edge, which is a position this
compositor's own device can still report, and which says nothing about the axis it is not on.
In a nested session the two arrive as the same thing, because the backend encoded its parent's
`wl_pointer.leave` as the coordinate `(-1,-1)`.

**Decision.**

1. **A position outside the output is clamped for the grab, not fatal.** `clamp-pointer` maps the
   grab's copy of the pointer into `[0, width-1] x [0, height-1]`, so a drag whose pointer is
   past the bottom edge keeps resizing the width. The *cursor* keeps the raw coordinates the
   device reported: D43's "the pointer is where the device says, the window is what stops" is
   unchanged, and the renderer clips it as before.
2. **Only a backend can say the pointer is gone, and saying it ends the grab.**
   `cf:inject-pointer-leave` is that statement: it parks the cursor, drops the pointer focus and
   ends the grab with `:pointer-left-output`. `cf.backend.nested` calls it for its parent's
   `wl_pointer.leave` instead of inventing `(-1,-1)`; a top-level backend with a real device has
   no such event and will call it when a device leaves the output. The distinction is now in the
   API rather than in a magic coordinate.
3. **Nested sessions still stop at the window's edge, and that is the parent's decision.** When
   the outer pointer walks off the nested window, the parent sends `leave` and then no
   coordinates at all — so nothing can continue, whatever the grab would have done. What changed
   is *why* it stops and that it stops only there.

**Evidence.** The unit test `a-drag-past-one-edge-keeps-tracking-the-other` reproduces the
probe's numbers through the real API: 350x250 at the corner, 310 with y at its bound, then with
the pointer 600 below a 300-high output the width follows to 260 and 340 while the height stays
250 and the *cursor* is at (380, 900) — clamped for the grab, not for the device. A second unit
test does the same for a move grab. Gate clause 14 grew three checks with the compiled client:
from a drag starting at (80,80) on a 200x150 window anchored at (30,40), a pointer at (200,600)
configures `320x472`, at (300,600) `420x472` (x still following, y at the output's bound), and at
(500,500) `482x472` (both at the edge). Clause 16's both runs keep their "a pointer that leaves
the output ends the drag" check, now routed through each mode's own leave: in the nested run the
parent's motion off our window becomes `wl_pointer.leave`, in the headless one the test calls
`inject-pointer-leave` directly — so the gate tests the contract rather than a coordinate.
Suite 257 → 259 tests; the gate is 18/18.

**Consequences.** A corner drag tracks both axes independently, which is what the manual test
expected, and the "swallowed mouse" failure D43 fixed is still prevented because a `leave` still
ends the grab. What this does not change: in a nested session the pointer belongs to the parent,
so leaving the nested window still ends the drag (the parent sends no coordinates afterwards);
`wl_pointer.frame`/pointer-lock would be needed for anything else, and neither is a version we
advertise. The lesson: **a coordinate outside the output and a pointer that no longer exists are
different statements, and a compositor that infers the second from the first throws away the
first.**

---

## D48 — Damage is what changed since the last frame, and a frame that paints nothing still answers its clients

**Date:** 2026-11-26
**Status:** accepted
**Slice:** phase 2b, rendering (damage tracking, opaque culling)

Phase 2a repainted the whole output every frame: a full background fill, then every window
composited again, whether or not anything had changed. The note in
`docs/memory-and-rendering.md` §10 was that damage tracking is worth "5-10× on typical
desktops", and it is the first rung of that ladder. Getting it wrong is invisible until it
is not: a stale pixel is a pixel nobody repaints, and the frame still "looks right" for
every static screenshot a gate can take.

The design problem is *where the damage comes from*. A compositor that accumulates damage
in every operation that could change a pixel (a move, a raise, a popup following its
parent, a pointer moving, a client commit, a resize) has to remember one more thing in
each of them, and forgets one. This compositor instead keeps **the draw list of the last
frame** and diffs against it: a node that is new, gone, moved or given a different buffer
is the difference between two lists, and nothing has to remember to say so.

**Decision.**

1. **The frame is one list, computed once, and both the damage and the draw read it.**
   `scene-draw-list` turns the tree into draw items in device pixels, back to front; the
   cursor appended last. `scene-damage-between` compares it with the previous frame's list
   (geometry, content signature, and the damage each surface reported at commit);
   `scene-render-items` draws it. Because both passes read the same rectangles they cannot
   disagree, which is the failure that makes damage tracking look like magic.
2. **Client damage is the content half.** A commit's `wl_surface.damage` rectangles are
   accumulated on the surface (`surface-damage-since-frame`) and only mapped to output
   pixels once per frame, because that is the only moment the compositor knows where the
   surface *is*. A frame that paints them clears them; a frame that could not be drawn (the
   nested backend had no parent buffer) keeps them.
3. **A stacking change is a full repaint.** Raising a window uncovers the pixels under it
   and covers the pixels over it, and neither shows up in a rectangle diff of the *new*
   list. Comparing the node order costs one list walk and is honest; everything else is
   incremental.
4. **Each item is drawn through a clip: its rectangle, minus what opaque items above it
   cover, minus what is not damaged.** A surface is opaque if its buffer is `xrgb8888`
   (the alpha bits are undefined and must not be blended) or if the client's committed
   opaque region says so; a translucent rectangle hides nothing. An item whose clip is
   empty is not drawn at all, and that is what makes culling free.
5. **An empty frame still walks the list.** With nothing damaged, no pixel is touched --
   but every mapped surface still comes back from the walk, so its buffer is released and
   its frame callback fires. A client that asks for a frame without damaging anything is
   waiting for exactly that (D25), and a nested backend needs it to give back the parent
   buffer it was holding.
6. **`cf:invalidate-output` is the escape hatch** and a REPL function in its own right:
   after a mode change, a scale change, or suspicion, the next frame repaints everything and
   the frame after it goes back to damage.
7. **Translucent rectangles are filled through a repeated one-pixel premultiplied image,
   not through `pixman_image_fill_boxes`.** Measured, not assumed: pixman 0.46's
   `fill_boxes` turns a `pixman_color_t` into a *straight* alpha pixel and composites it as
   if it were premultiplied, so 50% white over green comes out `#xFFFFFFFF` instead of
   `#xFF80FF80`. Opaque colours -- every background and border -- still take the fast path.

**Evidence.** `tests/unit/render.lisp` (22 tests) checks the diff arithmetic (a moved node
damages both rectangles; an untouched output damages nothing; `invalidate-output` is whole
for exactly one frame), opaque culling (a covered window's pixels come back when it is
removed, which only works because the diff damages what disappeared), and the blend. The
strong test is `a-partial-repaint-is-a-full-repaint`: a scene of two opaque rectangles and
a translucent veil is moved four times, and the incremental frame is compared with a full
repaint of the same scene *pixel for pixel*. Gate clause 19 does the same through the
public API, and asserts that the last partial frame repainted 60x41 of a 120x90 output --
so the comparison is not passing because damage quietly became a full repaint. The bugs
this slice found, each now impossible to re-introduce quietly: the cursor item was
appended to the wrong end of the list and drawn *under* the windows (found by the scene
gate's cursor check); and an empty scene's item list is `NIL`, which the diff read as "no
frame yet" and turned every frame into a full repaint (found by the damage test, fixed with
an explicit `frame-history-p` flag).

**Consequences.** A typing client repaints its own damage rectangle; a still desktop
repaints nothing; two overlapping windows cost their visible area rather than their sum.
The list is consed per frame (one draw item per node, one clip region per item from a
pooled set), which is the honest cost of this design until a frame-budget test exists:
`docs/memory-and-rendering.md` §11's "no allocation per frame" is still a target, and the
pool is what keeps the largest part of it (the regions) out of the allocator. What this
does not do: per-surface damage *regions* (the clip is pixman's, the client's damage is a
list of rectangles), damage buffer coordinates (`wl_surface.damage_buffer` is v4 and we
advertise v3), or skipping a frame that nobody asked for. The lesson: **a compositor that
wants to know what changed should keep what it drew last time, rather than remember to
report every change.**

---

## D49 — Layout coordinates and device pixels are different spaces, and one number separates them

**Date:** 2026-11-26
**Status:** accepted
**Slice:** phase 2b, rendering (buffer scale, buffer transform)

The output scale question had been deferred since D29: `wl_compositor` v3 accepts
`set_buffer_scale` and `set_buffer_transform`, and drew them 1:1, "until the renderer
scales (2b)". The consequence was visible on the user's own output: Umbriel runs HDMI-A-1 at
scale 2, and a nested session inside it drew at scale 1 and let the parent upscale it, so
every glyph was doubled by a blit instead of drawn at the right density.

The trap is that two different numbers are called "scale". The *output* scale says how many
device pixels a layout coordinate occupies. A *client's* buffer scale says how many buffer
pixels that client drew per layout coordinate of its own surface, because it was told the
output's scale and drew at it. When they are equal the buffer maps 1:1 to the target, which
is the whole point of the protocol's buffer scale; when they differ (a scale-1 client on a
scale-2 output) the buffer is magnified.

**Decision.**

1. **The scene speaks layout coordinates; the target is device pixels; the conversion
   happens once per frame, in `scene-draw-list`.** Positions, sizes, hit tests, configure
   sizes, grabs, clamping and every policy stay layout. A node's width is the *layout* size
   of its surface: its buffer divided by its buffer scale, with the axes swapped for a
   quarter turn. `scene-scale` is the one number between the spaces.
2. **A client's buffer scale is divided out, and the output's scale multiplied in.**
   A buffer is drawn into `round(buffer-display-width * output-scale / buffer-scale)`
   device pixels, nearest-neighbour, so a client that drew at the output's scale is copied
   pixel for pixel rather than resampled.
3. **The eight `wl_output.transform` values are applied on top**, as pixman transforms
   mapping the destination rectangle back to the buffer. The matrices are derived from the
   protocol's own words ("90 degrees counter-clockwise"; the flipped family as "an initial
   flip around a vertical axis followed by rotation"), written out in `transform-matrix`,
   and checked twice: as numbers in `tests/unit/render.lisp`, and as rendered pixels of a
   real client's buffer in gate clause 19.
4. **The output advertises its scale**: `wl_output.scale` is the scene's scale and the mode
   is the layout size times it, so a well-behaved client draws at the right density.
5. **A nested session tells its parent the same scale** (`wl_surface.set_buffer_scale` on
   the parent surface) and sizes its parent buffers in device pixels. The layout size the
   parent configured it at is unchanged, so the window is the size it asked for and the
   pixels are the density it draws at.
6. **`cf:frame-pixel` reads layout coordinates and `cf:frame-pixel-device` reads device
   ones.** Every existing gate and test speaks layout, so they kept working unchanged at
   scale 1 and became meaningful at scale 2.

**Evidence.** `tests/unit/render.lisp`: `a-surfaces-layout-size-divides-out-its-buffer-scale`,
`a-buffer-node-is-hit-in-layout-coordinates` (a 64x32 buffer at scale 2 is a 32x16 window,
and a click past 32 misses it), `the-draw-list-turns-layout-into-device-pixels` (the same
window is 128x64 device on a scale-2 output and 64x32 when the client also drew at scale 2),
`a-transform-matrix-maps-destination-to-source` (all eight), and
`a-scale-two-output-draws-at-twice-the-size`. Gate clause 19 runs a real libwayland client
that decides its own `set_buffer_scale` and `set_buffer_transform`: at scale 1, on a scale-2
output (magnified to 128x64), at buffer scale 2 on a scale-2 output (1:1, 64x32), and with
transforms 90 and 180 -- four quadrants each, all landing where the rotation says. Its last
section starts a scale-2 nested session inside a scale-1 parent and checks that the parent's
server saw `buffer_scale 2`, a 200x160 buffer for a 100x80 layout, and the window drawn at
100x80 layout pixels.

**Consequences.** A nested session on a scale-2 output now draws text at its native density
-- the reason this slice was asked for. What it does not do: fractional scale
(`wp-fractional-scale` is phase 5), scaled *output* rotation (a per-surface rotation is what
is implemented; rotating the whole output is phase 4's scanout concern), or viewports
(`wp_viewport`), so a client that wants a non-integral scale still gets nearest-neighbour.
The cursor is drawn at 16x16 *layout* pixels, so it is 32x32 device pixels at scale 2: twice
the size a themed cursor would be, which is the "acceptable for now" the user named before
this slice and which phase 5's theme lookup replaces. The lesson: **a scale is a statement
about a space, so give the space a name and convert in exactly one place.**

---

## D50 — A buffer's age is how many frames it missed, and two frames is all a two-buffer session can be behind

**Date:** 2026-11-26
**Status:** accepted
**Slice:** phase 2b, rendering (buffer age for the nested path)

D48's damage is only useful for the nested backend if the buffer it paints into still holds
what the parent is showing. With two buffers, a buffer is either the last frame's (age 1) or
the one before it (age 2) -- and after two frames it must be painted whole. The old code
avoided the question by damaging the whole surface on every commit, which is correct and
wastes the whole frame.

**Decision.**

1. **Two damage entries, newest first, and a frame number per slot.** A slot is painted
   whole if it has never been presented; otherwise the frame repaints the union of the
   damage of every frame this slot missed. Two entries is not a tuning constant: with two
   buffers, a slot can only ever be two frames behind, so a third entry would describe a
   state no slot can be in.
2. **A frame recorded as `:full` makes every slot that missed it full.** A resize or a new
   buffer paints everything, so the *other* slot's contents are unknown rather than
   partially known; recording "whole" and treating an unknown entry as whole is what keeps
   the arithmetic honest after a configure.
3. **A frame that paints nothing gives its slot back without a commit.** The compositor
   still calls the presenter with an empty region; the nested presenter then attaches and
   commits nothing, marks the slot free, and records the frame. Presenting an unchanged
   buffer would cost a parent round trip and a parent repaint for no pixels, and *not*
   returning the slot was a real deadlock found the first time a client mapped after an
   idle frame: both slots were taken by frames that had nothing to draw, and no frame could
   ever be prepared again.
4. **The frame sequence and the presented-frame count are separate numbers.** A frame that
   paints nothing still occupies a sequence number (the history has to be able to say "that
   frame painted nothing"); `nested-frame-count` stays what the gate reads as "frames the
   parent was shown".

**Evidence.** The deadlock above is the evidence for 3: a nested session with one client
presented exactly one frame and then stopped, with both slots busy and `frame-dirty` still
true. After the fix the same probe shows 259 frames in 1.5 seconds (a client that redraws on
every frame callback), and the nested gate's pixel grid passes. Gate clause 19's nested
section checks the scale plumbing end to end; the nested gate and the tinywl parity script
(both runs) check that partial presenting did not change what the parent sees. The
`record-frame-damage` ring reuses two regions, so recording a frame allocates nothing, and five
unit tests pin the age arithmetic: a slot nobody has seen, a slot that missed one frame (the
region is that frame's damage), one that missed a full frame, one whose missing frame was never
recorded, and a history that keeps two frames and no more.

**Consequences.** The nested path now damages what changed, in surface-local coordinates
(device pixels divided by the scale, rounded outwards -- a damage rectangle a pixel too
small leaves a stale pixel, one too large only repaints it). What this does not do: more
than two buffers, `wp_commit_timing`/explicit sync, or presenting a frame that is still
being read by the parent (the one-frame-in-flight rule from phase 3e still holds). The
lesson: **incremental drawing is only sound against a buffer whose age you know, so count
the frames a buffer missed and stop pretending after two.**

## D51 — The switcher is an overlay, and nothing is decided until the key comes up

**Date:** 2026-11-26
**Status:** accepted
**Slice:** the visible Alt+Tab switcher

D45 gave the compositor a focus stack and a rotating cycle, and said what it could not do:
"a real hold-Tab-release switcher needs an overlay to show what is selected (a scene node,
phase 6)". The stack was right and the *view* was missing. One tap of Alt+Tab changed the
world with nothing on screen to say what had been chosen, and with three or more windows a
person had to look at the screen afterwards to find out. This slice adds the view, and the
five decisions that keep it small are about where it lives, what it is made of, and what it
is allowed to touch.

**Decision.**

1. **An overlay is a second root, not a window.** `scene` grows an `overlay` tree node: drawn
   after the tree, before the cursor, and reachable by no hit test, no raise, no cycle and no
   clamp, because those all walk `scene-root` and the overlay is not in it. That is the same
   rule the cursor already followed (D31), applied to the second thing that must be visible
   and unclickable. It is deliberately *not* a layer: layers are layer-shell's stack of
   namespaces owned by other clients, and a layer has a place in a protocol (phase 6). An
   overlay has no owner and no protocol; it is the compositor drawing on its own screen.
2. **Text is a node kind and a table of 95 glyphs.** A switcher that cannot say which window
   is which is not worth a font engine, so `cf.font` is a 5x7 bitmap font with printable ASCII
   in a table, parsed and *validated* at load (a glyph that is not seven rows of five is a
   load-time error, not a strange picture), and `text-node` rasterises a string into
   premultiplied ARGB8888 at the output's scale. One cell is one layout pixel, so a glyph at
   scale 2 is 10x14 device pixels *drawn*, not a 5x7 picture upscaled -- the same choice the
   cursor made (D49), and the reason titles are crisp. The raster is cached on the text, the
   colour and the scale, so a switcher that draws the same title every frame allocates nothing
   for it. No shaping, no kerning, no BiDi, one size; a character outside ASCII draws as `?`.
3. **The list is the cycle, drawn.** Rows are the focus stack read backwards -- from its tail,
   which is what one tap of `focus-stack-cycle` chooses, to its front. Row 0 is where one tap
   lands, row 1 where two land, and so on, so holding Tab walks exactly the sequence tapping
   walks and the key means the same thing whether the overlay is seen or not. Wrapping is the
   property D45 chose the rotation for, and it survives: after a full turn the person is back
   where they started. Alt+Shift+Tab opens one row back (on the window that has the keys now);
   it is a second binding in the port's table, not a second rule in the switcher.
4. **Nothing is decided until the key comes up.** While it is open the switcher reads the stack
   and paints it: it does not touch the stack, the keyboard, the stacking order or the focus.
   Releasing Alt makes *one* call -- focus and raise the row it was showing -- which is the same
   call the cycle makes, so the visible and invisible cycles agree by construction. A window
   that closed while the overlay was up is not chosen: the overlay showed what was there when it
   opened, and focusing a tombstone is worse than doing nothing. The mode is a generic function
   asked before grabs and bindings rather than a binding table, because a binding fires on a
   press and a switcher has to see the release that commits it: `switcher-key` and
   `switcher-pointer-press` have no-op defaults, so a compositor with no switcher pays one
   dispatch per key and keeps none of this in its key path.
5. **The key rules are about not stealing the keyboard.** Tab walks (forwards, or backwards with
   Shift -- read from the modifier state, since a switcher is one key held down and a table
   matches pairs). A *modifier* press neither cancels nor is consumed: Shift picks the direction
   of the next Tab, and a modifier whose press was swallowed but whose partner's was not is a key
   the client believes is stuck. Escape cancels *and* is consumed, because Alt is still down and
   Alt+Escape is "quit" here (D45): a cancel that also ended the session would be a spectacular
   way to lose a click. Any other press cancels and is *not* consumed, so typing still reaches
   the window. A release commits when Alt is no longer down -- the moment the person stopped
   choosing -- and is not consumed either: the client saw Alt go down, so it must see it come up.
   A pointer press cancels the overlay and is then delivered as the click it was.

**Evidence.** Gate clause 20 (`scripts/switcher-gate.sh`, `scripts/switcher-gate.lisp`) drives
three independent `weston-eventdemo` clients titled ALPHA, BETA and GAMMA on an 800x600 output
at scale 2, through *cl-tinywl's own keymap*: the stack reads (GAMMA BETA ALPHA); Alt+Tab opens
an overlay whose rows are (ALPHA BETA GAMMA) with row 0 selected, and the frame that holds it
repaints the whole output; the panel, the one-pixel outline and the selection bar are read back
at the coordinates `switcher-layout` gives, in the colours the switcher names; each row's text is
measured to the last device pixel of the last glyph -- 58, 46 and 58 device pixels for ALPHA,
BETA and GAMMA, ending at 827, 815 and 827 -- which is a width only that title produces, in the
row only the focus stack puts it in; a Tab moves the bar and damages `(754 552 90 64)`, two rows
rather than the output; releasing Alt focuses and raises ALPHA as the frontmost scene child,
rotates the history to (ALPHA GAMMA BETA) exactly as one tap always did, and the frame it leaves
is **byte-identical to a full repaint** (`cf:frame-octets` on both sides); Escape and a click
cancel without moving the keyboard; Alt+Shift+Tab opens on the last row, the window that has the
keys; and a point inside the panel hit-tests to the window under it, never to the overlay. The
last section puts the whole thing one compositor deeper: a nested tinywl session at scale 2
inside a scale-1 headless parent, two clients inside it, Alt+Tab injected into the *inner*
compositor -- the panel is in the inner frame and in the parent's own frame at the coordinate the
scale mapping implies, which is the only claim that means anything when the two compositors
disagree about scale on purpose. 58 checks. Thirty new unit tests (suite 13, `tests/unit/switcher.lisp`) pin what a gate
cannot isolate: the font's 95 glyphs and their shape, text width as `6n-1`, a raster's
premultiplication and its 2x2 blocks at scale 2, the gap column between glyphs, the fallback
glyph, `truncate-text`'s ellipsis, a text node's layout size against its device raster, the
overlay's place between the windows and the cursor, the overlay never being hit-tested or
adopted by the tree, `window-title`'s title → app-id → nothing order, the listing order, that
walking the list touches neither the stack nor the stacking order, forwards and backwards
wrapping, the bar following the selection, a 60-character title being cut rather than widening
the panel past the output, a nameless client getting a stand-in row, one window opening nothing,
Alt+Tab through the real key path (consumed press, consumed release, nothing left in
`consumed-keys`, focus untouched), a modifier press that cancels nothing, the release that
commits and raises, Escape cancelling and being consumed, a click cancelling, idempotent
cancel/commit, a window that vanished while the overlay was up, and a compositor with no
switcher binding still cycling the stack as D45 says. The suite went from 282 to 312 tests; the
gate is 20/20.

**Consequences.** Alt+Tab now shows what it is choosing, the switcher works in a nested session
for free (it is the same scene, key path and stack), and any compositor can bind `start-switcher`
or drive `advance-switcher` from its own policy -- the state machine does not care who moves the
selection. What this does not do: thumbnails (a window's picture is not drawn; a row is a title),
animations, a search box, per-output stacks, text outside printable ASCII, more than one font
size, or window lists from anything but the focus stack. The framework's *default* Alt+Tab is
still `focus-stack-cycle`: an overlay is a compositor's statement about its own screen, and a
framework default that paints one would be policy (cl-tinywl binds `start-switcher`, and the
gate drives that). The lesson: **a modal key is not a binding -- it is a state machine with a
beginning and an end, and the end is where the decision belongs.**

## D52 — A row's picture is a snapshot, taken once

**Date:** 2026-11-26
**Status:** accepted
**Slice:** thumbnails in the switcher's rows

D51 ended with a list of what the switcher deliberately did not do, and the first item was
"thumbnails (a window's picture is not drawn; a row is a title)". A title is enough to choose the
window you remember by name and not enough to choose the one you remember by what is on it,
which is most windows most of the time. This slice puts a picture in every row. The interesting
part is not the scaling; it is *when* the picture is taken, because that decides what the damage
arithmetic has to believe.

**Decision.**

1. **A picture is a copy, not a live view.** `scene` grows `snapshot-node`, a `bitmap-node`
   (pixels we own) whose size and lifetime are the compositor's. `scene:snapshot-surface` reads a
   surface's current buffer once and returns premultiplied ARGB8888 octets. The alternative --
   drawing the client's buffer shrunk into the row -- is the obvious design and is wrong three
   ways: the buffer changes whenever the client draws, so the draw item's signature changes and
   the panel repaints on every client frame; a client may destroy that buffer while the overlay
   is up; and the picture's freshness would depend on what else happened to be damaged that
   frame. With a copy, the item is a constant, and the one honest answer to "is the thumbnail
   current?" is "no: it is what the window looked like when you opened this".
2. **Taken at the resolution it will be drawn at.** A 72x48 layout box on a scale-2 output
   becomes a 144x96 picture: exactly the device pixels the row will show. Drawing it is then a
   1:1 copy with no filter and no per-frame resample, which is both the cheapest and the only
   variant a pixel check can prove (`frame pixel = picture pixel`, one for one). The single
   resample happens at open, with **bilinear**, because a picture is not a glyph grid: the font's
   nearest-neighbour rule (D51) is right for text and turns a downscaled title bar into dropped
   columns.
3. **The box is a limit, not a shape.** A window is fitted inside 72x48 preserving its aspect
   ratio, and never enlarged: a 500x400 window becomes 60x48 of the 72x48 box, a 16x8 window
   stays 16x8. A stretched thumbnail is a thumbnail of a window nobody has, and an upscaled small
   one is a blur of a window that was already small enough to read.
4. **A row is as tall as its content, and the bar is the row.** Rows with a picture are
   `picture height + 4`, rows without are the 16-pixel title row, and the title is centred
   against whichever it is. The selection bar therefore has to be *resized* as well as moved, so
   `scene:set-node-size` arrives -- and it is deliberately narrow: a rectangle's size and a
   bitmap's drawn size are the compositor's; a buffer node's is the client's answer and a
   snapshot's is the box it was taken for (D10's rule, unchanged).
5. **No pictures, no gutter.** The picture column exists only when at least one row has one. A
   switcher over windows with no pixels -- a compositor before its clients map, a test fixture
   with hand-made surfaces -- is exactly the title-only switcher D51 delivered, arithmetic
   included, so the fallback is not a second layout to keep in sync.

**Evidence.** Gate clause 20 (`scripts/switcher-gate.sh`) now reads the pictures back on an
800x600 output at scale 2 with three real `weston-eventdemo` clients: three snapshot nodes, one
per row; each row's picture `60x48 of 500x400`, which is the window's shape and inside the box;
**148 of 148** sampled opaque pixels of each row equal the picture's own octets at the coordinates
the layout gives (the right picture at the right place at the size it was taken); 16, 16 and 17
distinct colours per picture, so they are pictures and not flat fills; the titles now start one
column further right, after the picture column, and still end on the last device pixel of the last
glyph -- 58, 46 and 58 device pixels for ALPHA, BETA and GAMMA, ending at 907, 895 and 907 -- while
a Tab damages `(674 444 250 208)`, two rows rather than the output; a pointer moving over the
clients for 0.8 s leaves the pictures the same vectors and still on the screen; the nested
section finds a picture in the inner frame and matches an opaque pixel of it at the inner device
coordinate the layout gives. 75 checks, and the whole gate 20/20. Six new unit tests (suite 13,
`tests/unit/switcher.lisp`, 36 tests; the suite went from 312 to 318): the box fit and its
never-upscale rule; a picture row being taller with titles in one column after the picture; a
16x8 window's picture being the window's own two flat halves at scale 1 *and* at scale 2 (a
bilinear of a constant is that constant, whatever the ratio, which is what makes the assertion
about orientation and colour at once); a window with no pixels falling back to the title-only
layout; `set-node-size` resizing a rectangle and refusing a client's buffer; and -- the one that
is the decision -- a test that *rewrites the client's pixels* after the overlay opens and finds
the stored picture and the drawn frame unchanged. That last one needs real pixels without a
socket, so the fixture maps a memfd read-write and hands the compositor a `shm-pool` over it: the
test plays the client, which is the only way to prove a snapshot is a snapshot.

**Consequences.** Every row now says what it is offering, the switcher still touches nothing
while it is open, and the cost is one small pixman target per window per opening (allocated,
downscaled, copied out, freed -- not per frame). A window that maps while the overlay is up is
not shown, and a window that changes while it is up keeps its old picture: both are the same
decision, and both are what the person chose when they held the key. What this does not do:
live previews, thumbnails anywhere but the switcher, a picture cache that survives closing,
animations, or a picture of a window that has no buffer (it gets its title, in its column). The
lesson: **a thumbnail is a decision about freshness, and the only freshness a damage diff can
believe is "taken once, at a known moment" -- so take it where the person opened the thing.**

## D53 — The dragged edge follows the pointer; the anchored edge follows the client

**Date:** 2026-11-26
**Status:** accepted
**Slice:** edge-anchored resizing

D42 gave a resize its geometry: the edge opposite the one being dragged is recorded when the grab
begins, and the node is put back so that edge stays still -- using the size the client actually
came back with, because the node's size is the client's and the compositor cannot resize a buffer
it does not own. That was right about the anchor and wrong about the hand. Nothing placed the node
on a motion, so a left-edge drag moved the window only when the client answered: the visible edge
sat still under a pointer that had moved on, then jumped to it, once per configure round trip. The
roadmap had it as open for two slices.

**Decision.** A resize now places the node *twice*, and the two placements answer different
questions.

1. **On every motion, at the size the drag asked for.** `grab-motion` repositions the node with
   `place-anchored` and the size it just requested, so a left-edge drag has its left edge under the
   pointer in the same motion event that moved it. The window leads; the pixels follow.
2. **On the client's answer, at the size the client chose.** `grab-anchored` still runs when a
   commit arrives for the grabbed surface and places the node by the size that came back, so the
   anchored edge is exact no matter how the client answered -- including a client that clamped the
   request to its own minimum.
3. **A commit that is only a repaint is not an answer.** The node's believed size is remembered
   on the grab, and the placement at the client's size happens only when a commit shows a size
   that differs from it. Without that guard a client redrawing during a drag -- which every client
   does -- would put the node back where the old size said, and the next motion would move it
   again: a visible jitter for as long as the hand moved.
4. **The trade is stated rather than hidden.** Because the node *is* the buffer (D10), placing it
   at the requested size while the content is still the old size means the content is briefly short
   of the far edge (growing) or overlapping past it (shrinking) by the width of one round trip.
   That is what a hand-led resize looks like in every compositor with client-side decorations, and
   it is the right way round: a person dragging an edge is watching the edge, not the far corner.
   The alternative -- only ever placing by the answer -- is what D42 built, and it makes the *edge
   under the hand* lag, which is the one thing a drag cannot do.
5. **The anchor arithmetic itself is untouched.** It is still in window-geometry coordinates, so a
   decorated client's shadow stays outside it (D42), and the pure `resize-target-size` still
   clamps both directions (D46). This slice changes *when* the node is placed, not where the edges
   are.

**Evidence.** Gate clause 16 (`scripts/tinywl-parity.sh`) drives a real `weston-eventdemo` client
through a third drag on an 800x600 output, headless: Alt+right on the window's left border grabs
the left edge; one motion to x 40 leaves the node's x at **40** with the buffer still the **220**
the client last committed, i.e. the edge is at the pointer before any answer; the release and the
client's answer then give a **200**-wide buffer with node x + width still **240**, the anchored
right edge. 115 checks in the two runs (headless 53, nested 62), up from 110. Five new unit tests
(`tests/unit/scene.lisp`): a left drag placing the window at the pointer at once, a repaint commit
at the old size leaving that placement alone, and the anchor exact once the answer arrives; a
shrinking drag doing the same the other way (the content briefly overlapping past the anchor); a
top drag doing it on the y axis; a right-edge drag placing nothing because the left edge is the
anchor; and a decorated drag subtracting `geometry-x` so the buffer starts its shadow's width left
of the visible edge. The suite went from 318 to 323 tests; the gate
is 20/20.

**Consequences.** A left or top drag now tracks the pointer from the first motion, which is what
the sixth manual test's finding asked for, and the anchor is still exact at rest for a client that
honours the configure. A client that refuses part of a resize (clamps to a minimum) leaves the
anchor where the drag's last placement put it plus its own answer -- one correction at the moment
of the answer, which is the client's statement about its own size. What this does not do: cancel a
resize with Escape and restore the starting size (a compositor can bind `end-grab`, but "put it
back" needs remembered state, and it is a policy with a UI of its own); clip the window to the
requested box during the round trip (that needs a per-node clip in the scene); or animate the
correction. The lesson: **an anchor and a hand are two different rulers -- keep the far edge
faithful to the client and the near edge faithful to the pointer, and never let one substitute for
the other.**

## D54 — KMS splits at master, and the half that only describes the screen is built first

**Date:** 2026-11-26
**Status:** accepted
**Slice:** the DRM card, its connectors, and a dumb buffer (phase 4, first half)

Phase 4 as planned is six to eight weeks: DRM dumb buffers with page flips, libseat sessions,
libinput, libxkbcommon, multi-output, a software cursor, and an exit gate that wants a real TTY
session, twenty VT switches, hotplug, an eight-hour soak and suspend/resume. That is not one
slice, and its first attempt has to run somewhere. The somewhere is the problem: the machine
this project is being built on presents through Umbriel on VT 1, `/dev/tty2` belongs to root, so
an unprivileged process cannot switch VTs; and taking DRM master on `card1` would take the
display away from the session the user is sitting in front of, with nothing in the kernel that
gives it back.

**Decision.**

1. **Phase 4 is four slices, cut at the master boundary, not at a file boundary.** 4a is the
   card's describing half: resources, connectors, encoders, CRTCs, modes and dumb buffers,
   with no `SETCRTC` and no `PAGE_FLIP`. 4b takes the display (modeset, page flips, restore).
   4c is seats and input (libseat and libinput). 4d puts tinywl on DRM with libxkbcommon and
   walks the phase-4 gate list. The cut is the one the kernel already makes: everything in 4a
   is allowed on a card another process owns, and 4b is exactly the set of calls that needs to
   own the screen.
2. **4a is therefore shippable and gateable while somebody is using the machine.** The gate
   proves that rather than promising it: the connector state read from sysfs is identical before
   and after, the device reports that it was never master, and the descriptor count is flat.
   Being able to check the hardware during a working day is what makes the risky half (4b)
   smaller when it arrives.
3. **libdrm, transcribed rather than groveled.** The structs we read -- `drmVersion`,
   `drmModeRes`, `drmModeConnector`, `drmModeModeInfo`, `drmModeEncoder`, `drmModeCrtc` -- are
   written out by hand and their sizes (56, 80, 88, 68, 20, 100) and the three offsets that
   matter (mode name 36, connector modes 40, CRTC mode 28) are asserted at load time, the same
   way `wayland.ffi` asserts its socket structs. A build that needs libdrm's headers and a C
   compiler to *read* the card is a build that fails on a machine where only the library is
   installed; and a wrong offset has to be a load error rather than a silent misread of kernel
   memory. The calls themselves are libdrm's (`drmModeGetResources` and friends,
   `drmModeCreateDumbBuffer`, `drmModeMapDumbBuffer`, `drmModeAddFB`, `drmModeRmFB`): the
   libdrm ABI is stable, and hand-rolling the ioctls would be six chances to get an ioctl number
   wrong for no gain.
4. **Borrowed C memory is copied and freed before the next call.** An inventory is Lisp structs
   with numbers and strings in them -- the same rule as D35, applied to the kernel's objects
   instead of pixman's. The only foreign memory that outlives a call is a dumb buffer's mapping,
   and that one is stated where it happens because it is ours for as long as the buffer exists.
5. **Two layers: six kernel calls, and the contract above them.** `drm-claim-dumb`,
   `drm-map-dumb-memory`, `drm-unmap-dumb-memory`, `drm-allocate-framebuffer`,
   `drm-release-framebuffer` and `drm-release-dumb` are the only functions in the project that
   make these calls, and they are generic functions. Everything a compositor uses
   (`drm-create-dumb`, `drm-map-dumb`, `drm-add-framebuffer`, `drm-destroy-dumb`) is a plain
   function over them that checks arguments, remembers what it made and releases it in order.
   The reason is not layering for its own sake: it makes the marshalling testable without a
   card. A recording device sees ADDFB asked for depth 24 and bpp 32 with the driver's pitch and
   handle, and it sees the release order. 4b will want the same seam for a fake CRTC.
6. **The release order is one function, because the order is the contract.** `drm-destroy-dumb`
   removes the framebuffer, unmaps, then destroys the handle -- RMFB, then munmap, then
   `DESTROY_DUMB`. A framebuffer left behind keeps the memory alive after the handle is gone; a
   mapping left behind is a SIGBUS waiting for the next frame. No caller is offered the three
   steps separately, so no caller can get it wrong.
7. **Mode choice is a total order in Lisp, and refresh is integer millihertz.** An exact
   width-by-height match wins, then the monitor's preferred mode, then the largest area, then
   the fastest, then by name. 59.94 Hz and 60 Hz are `59940` and `60000` millihertz and compare
   unequal; a float would have lost that, and the difference is real on this monitor's EDID.
8. **The probe paints through the renderer that will draw the frame**, not through a byte loop
   of its own: a pixman target over the dumb buffer's mapping, a background and one rectangle,
   then three pixels read back at the corners and the rectangle's edge. A wrong pitch or a
   mapping that is not the buffer becomes a wrong pixel, and the mapping is proved to compose
   with the renderer 4b will use.
9. **No card, or no permission, is a skip and not a failure.** `EACCES` on a device node is the
   difference between *this machine has no card* and *this user's session was not given this
   card*, and neither is a broken implementation: the clause exits 77, which the gate reports as
   SKIP. A gate that fails on a laptop without `/dev/dri` teaches people to ignore it.
10. **One dependency is stated rather than discovered later**: `drmModeGetConnectorTypeName`
    needs libdrm 2.4.111 or later. Earlier versions had no such helper and every compositor
    carried a copy of the kernel's enum; requiring the helper is one table fewer to be wrong.

**Evidence.** Gate clause 21 (`scripts/drm-gate.sh`, `scripts/drm-gate.lisp`) runs the probe
against this machine's card and makes **37 checks**. `card1` is `amdgpu` 3.64.0 (the same name
`/sys/class/drm/card1/device/uevent` reports), opened with `master=NIL`, with dumb buffers and
PRIME. It enumerates **4 CRTCs** (108, 114, 120, 126), **2 connectors**, **6 encoders** and no
framebuffers. `DP-1` is disconnected by both libdrm and sysfs; `HDMI-A-1` (id 138, 600x340 mm) is
connected by both, offers **29 modes** where `/sys` prints **34** -- sysfs prints the connector's
whole table, `GETCONNECTOR` answers with the probed subset -- and every one of the 29 is a size
sysfs lists; every mode has totals larger than its visible size and a refresh between 20 and 240
Hz; the preferred mode is 3840x2160 at 594000 kHz, **60.000 Hz**, type `#x48`. Every connector's
encoder id and every encoder's CRTC id names an object the same enumeration found. A dumb buffer
at the preferred mode is **3840x2160, pitch 15360, 33177600 bytes**; mapped; painted through a
pixman target; `(0,0)` and `(63,47)` read back `#xFFFF8000` (the rectangle), the last pixel and
`(64,48)` read `#xFF101820` (the background); `ADDFB` named it framebuffer 158 and `RMFB`
forgot it; destroying it left neither a mapping nor a framebuffer. Afterwards the descriptor
count is **5 -> 5**, the device still reports it was never master, and the sysfs connector state
is **identical** to before the probe. The CRTC read is the other half of the point: CRTC 108 is
currently scanning out framebuffer 154 at 3840x2160, read without master -- that is the state 4b
has to put back. The gate is **21/21 clauses** (clause 21 reports these 37 checks).
Twenty-two new unit tests (`tests/unit/drm.lisp`, suite 14) take the suite from 323 to **345
tests in 14 suites**: refresh arithmetic (60000 vs 59940 millihertz, and zero totals answering
zero instead of dividing by it); the preferred flag against the driver flag; an exact size
winning over a larger mode, then preferred, then largest, then fastest; the connector status
decoding and the word sysfs uses; connector type names ("HDMI-A", "DP", "eDP", and a `TYPE-`
fallback); an inventory found by name and by id; pixel addressing through a **padded** pitch over
a real memfd mapping, with the padding byte proved never to be read as a pixel; an unmapped
buffer refusing a pointer; CREATE_DUMB asked for 32 bits per pixel and the driver's pitch and
size kept; a driver answering a pitch narrower than the width refused; ADDFB asked once, with
depth 24, bpp 32, the pitch and the handle; the release order **RMFB -> munmap -> DESTROY_DUMB**
and no RMFB at all when there is no framebuffer; map/unmap recording what they sent; a closed
device refusing an inventory and naming itself; `open-drm-device` on a missing node reporting
`ENOENT` and the path; and sysfs cards, connector state, device paths and the driver name
from a uevent, all read from fixture trees instead of the live machine.

**Consequences.** The hardware half of the framework now exists and can be exercised on a
working desktop, and 4b starts from a card that is already enumerated, a mode already chosen,
memory already allocated and the previous CRTC state already readable. What this does not do:
set a mode, flip a page, present a frame, open an input device, hold a seat, own the screen,
switch VTs, re-layout outputs on hotplug, or draw a cursor into the scanout buffer -- those are
4b to 4d, and 4b needs an explicit decision about taking the display and a plan for giving it
back. Nor does it read EDID properties or planes (4b and phase 5). The lesson: **the kernel's
object model splits at master -- everything that *describes* the screen can be read by anyone
the session trusts, and only the act of *showing* needs to own it -- so build, gate and live
with the describing half first, on the machine you are using.**

## D55 — The screen is taken with two settings and given back with its connectors

**Date:** 2026-11-27
**Status:** accepted
**Slice:** master, SETCRTC, page flips and the restore (phase 4, second half)

4a left 4b as the set of calls that need to own the screen. This slice makes them, and the
whole design is about the fact that owning a screen is a decision with a debt: a mode set is a
screen changed, and the debt is the state that was there before. The slice was built against
**vkms**, the kernel's virtual KMS -- a real KMS driver with a connector, modes, page flips and
vblank, and no display on the other end.

**Decision.**

1. **A card another client holds is not taken, and EBUSY is the answer we keep.**
   `SET MASTER` on a card with a master answers `EBUSY`, and this project reports that as a
   skip rather than retrying, stealing or asking logind to help. That is not politeness: it is
   the only mechanism that made this slice testable on a machine somebody was using. Loading
   vkms handed the live compositor a second output, and it claimed the card within seconds;
   the gate said EBUSY and stopped. Pausing the session (a VT switch, which logind turns into
   a device release) is what freed the card.
2. **Which cards a program may take is the program's policy, stated at the edges.** The module
   will take whatever it is pointed at, because a compositor on a real TTY must. The gate and
   the demo take a virtual driver -- `vkms` -- and nothing else, unless a person names a card
   *and* sets an allow variable: two settings, because taking a screen should take two
   deliberate acts. The driver is asked through libdrm and not `/sys`, because vkms presents as
   a faux device and its uevent says `faux_driver` while the driver says `vkms`.
3. **The scanout is the unit, and it owns the debt.** `DRM-OPEN-SCANOUT` becomes master, saves
   the CRTC's state *and the connectors it was feeding*, allocates, maps and names the buffers,
   then programs the CRTC; a failure anywhere undoes those steps in reverse and re-signals, so
   a failed open never leaves a card taken. `DRM-CLOSE-SCANOUT` restores, destroys and drops
   master, attempts each step even when an earlier one failed, and signals the first failure
   afterwards: a restore that fails must not also leak the buffers, and a buffer that will not
   go away must not leave the card taken.
4. **Restoring means naming the connectors again.** `SETCRTC` with a mode and an empty connector
   list is `EINVAL` -- measured, on vkms, on the first attempt at a restore. So the state to put
   back is not only "framebuffer and mode" but "framebuffer, mode, and what it was lighting",
   and the scanout saves all three. A saved state that is inconsistent (a mode with no
   framebuffer, which the kernel will not accept back) is restored as off, because off is the
   nearest legal state rather than an error that leaves a CRTC half set.
5. **There is no present that does not wait.** `DRM-SCANOUT-PRESENT` queues the flip and waits
   for the kernel's completion before it returns, because drawing into a buffer the display is
   still reading is the one thing double buffering exists to prevent. The wait has a deadline
   and a timeout is a `DRM-ERROR` about time, not a hang.
6. **Events are a stream parsed by a pure function.** No `drmHandleEvent`, no libdrm callbacks:
   `read(2)` on the descriptor is one of the kernel-call generics, and the parser is an ordinary
   function over octets, so several completions in one read, a record cut in half, an unknown
   kind and a corrupt length are unit tests instead of things discovered mid-flip. What the
   parser does not consume is kept -- whole events on the device, partial bytes for the next
   read. The flip's user-data is a per-device counter the kernel echoes back, so a completion is
   self-describing; the sequence numbers and timestamps are the kernel's, and monotonicity of
   both is what the gate asserts.
7. **`SET MASTER` is privileged even on a virtual card.** Unprivileged it is `EACCES`, so the
   clause that takes a screen runs as root -- and `scripts/lib.sh` learns to find the person's
   Quicklisp through `SUDO_USER` rather than requiring a second copy of CFFI under `/root`.
   Related and measured: on a *free* primary node the kernel makes the first opener master, so
   "take master" is a real transition only on a contended card; the gate records the state at
   open instead of asserting it is NIL.
8. **A defect found by the slice belongs to the slice.** The demo's first run crashed the
   process: `fill-rect` passed a negative `x` through to `pixman_image_fill_boxes`, which wrote
   **60 bytes before the mapping** and faulted. That is not a DRM bug -- it is a renderer bug
   that any window dragged past the left edge would have hit -- and it is fixed here, in
   `fill-rect`, by computing the intersection with the target instead of trusting pixman to clip
   a box that starts outside it. The regression test maps a guard page in front of the target,
   so a recurrence is a dirty page rather than a dead test process.

**Evidence.** Gate clause 22 (`scripts/drm-modeset-gate.sh`) makes **31 checks, 0 failed**
against `/dev/dri/card0` = vkms 1.0.0, on a VT the session had been paused off, so logind had
released the card. It enumerates 1 CRTC (45), 1 connector `Virtual-1` (id 53, connected, 34
modes), 1 encoder (52, possible CRTCs `#b1`), preferred mode 1024x768 at clock 65000 with totals
1344x806, **60.004 Hz**; vkms's own state at load was framebuffer 55 scanning 1024x768. It takes
master, opens a scanout (two buffers, 1024x768, pitch **4096**, framebuffer ids 57 and 58),
`GETCRTC` agrees the CRTC scans framebuffer 57 at 1024x768, both mappings are painted through
the pixman target and read back, and **three page flips are retired by the kernel**: sequences
**83407, 83408, 83409**, vblank timestamps 44429.364187 / 44429.380852 / 44429.397518 (16.6 ms
apart), our CRTC id and our user-data 1, 2, 3 echoed in each, in 0.044 s. Closing restores
framebuffer **55** and 1024x768, drops master, closes the descriptor, leaves the descriptor count
at **6**, and leaves the sysfs connector state **identical**. The demo (`scripts/drm-demo.sh`,
`--frames 300`) then flipped **300 frames**: mean interval **16.65 ms** (13.35 fastest, 17.20
slowest) = **60.1 Hz**, sequence numbers **83440 to 83739 contiguous and monotonic**, and it too
restored framebuffer 55 and dropped master. Measured around it: `SET MASTER` unprivileged is
`EACCES`; on a contended card it is `EBUSY`; without master, `CREATE_DUMB`, `MAP_DUMB` and
`ADDFB` succeed while `SETCRTC` and `PAGE_FLIP` are both `EACCES`; the first restore attempt
failed `EINVAL` because it named no connectors, and the first demo run died with a memory fault
60 bytes before a dumb-buffer mapping at `x=-15`. Thirty-eight new unit tests
(`tests/unit/drm-modeset.lisp`, suite 15, 38 tests) and three new render tests take the suite
from 345 to **386 tests in fifteen suites**, and clause 22's skip branches cover no card, no vkms, `EACCES`
and `EBUSY`. What this does not do: no atomic API, no planes, no cursor into the scanout buffer
(4d), no VT handover or seat management (4c -- the VT switch used here was logind's doing, not
ours), no triple buffering, no damage-driven redraw (the demo repaints whole frames), no
hotplug, no EGL. The lesson: **owning a screen is a debt, and the debt is paid in the state you
read before you took it -- connectors included, because the kernel will not accept the mode
without them.**

---

## D56 — Input is a decode path and a permission; the seat is an availability subscription

**Date:** 2026-11-27
**Status:** accepted
**Slice:** seats and input (phase 4, third slice)

4b left phase 4 with a screen it could take and nothing to put on it. This slice is the other
half of input: which device the kernel says a key came from, and who is allowed to open that
device at all. It was built while a live compositor owned the session, which turned out to be
the most informative constraint of the whole slice.

**Decision.**

1. **The slice is the decode path, not the session takeover.** `cf.session` (libseat) and
   `cf.backend.libinput` land together, but the module that *runs a compositor on a VT* is 4d's
   business. What is proved here is that a device's own reports arrive, are named, and reach a
   compositor's seat through the same `inject-*` calls a test uses.

2. **Access is the `input` group, chosen deliberately from four routes.** The candidates were a
   virtual keyboard written through `/dev/uinput`, logind's `TakeDevice` through libseat, the
   `input` group, and a decode-only slice with fixtures. The group wins because it is a
   permission on the device nodes and not on the session: nothing is grabbed, no seat protocol
   is entered, and the compositor already reading those nodes keeps its keys. It costs a
   `usermod -aG input`, a re-login (group membership is applied by PAM, so a shell that predates
   the change keeps the old set -- the gate says exactly that rather than reporting `EACCES` as
   a defect), and it does not scale to multi-seat. `TakeDevice` is the multi-seat story and
   belongs with the VT work in 4d, where a compositor owns a seat anyway.

3. **A seat is a subscription, so the session is a state machine, not a file handle.** The
   provider calls `enable_seat` when the seat becomes usable and `disable_seat` when it goes
   away; devices may be revoked; a disable must be acknowledged after the devices are closed, or
   the provider closes them itself and the closes then report `EBADF`. So: `:opening`,
   `:enabled`, `:disabled`, `:closed`; enable and disable hooks called *after* the state changes
   (a hook that reopens devices has to find the seat enabled); every callback error recorded
   rather than signalled, because an error escaping a C callback unwinds through C; and eight
   generics (`%open-seat`, `%close-seat`, `%acknowledge-disable`, `%open-device`,
   `%close-device`, `%dispatch`, `%switch-session`, `%seat-fd`) so the machine has unit tests.

4. **A session another client controls is a skip, and libseat's errno is the last backend's.**
   Measured on this machine: seatd is inactive; logind answers `EBUSY` to `Session.TakeControl`
   because the running compositor holds it (a C probe, `/tmp/seat-probe.c`, showed
   `Could not take control of session: Device or resource busy`); libseat then falls through to
   its no-op backend and returns `ENOSYS`. The gate names both errnos and skips. Working around
   it -- stealing control, asking logind for a device behind the session's back -- would break
   the session that is working, which is the same judgement D55 makes about a card another
   master owns.

5. **libinput opens devices through its interface, and the seat is optional.** The interface's
   `open_restricted` asks `cf.session` when there is a seat and `open(2)` when there is not;
   libinput cannot tell the difference. That is why one decode path serves both worlds, and why
   the gate can prove the device half without a seat.

6. **A delta becomes a position here, and the clamp is on the accumulator.** A mouse reports
   movement, the seat wants a position; accumulating without clamping means a pointer pushed
   5000 pixels past the edge and brought back five is at 4995, not 794. The clamp is applied to
   the running position on every event (D47's rule, applied to the device instead of a grab).

7. **The legacy axis event is not decoded.** Since libinput 1.19 every scroll is also delivered
   as `SCROLL_WHEEL`/`SCROLL_FINGER`/`SCROLL_CONTINUOUS`, and `POINTER_AXIS` is documented as
   sent *in addition*. Decoding both scrolls twice, which is a bug that feels like a sticky
   wheel rather than a bug.

8. **An unnamed key is reported, not dropped.** libinput reports evdev codes; the phase-3 table
   names the keys a compositor needs. A key outside it is `:unknown-key` with its code, because
   "nothing happened" and "there is no such key here" must not look the same in a log.

9. **The evdev-to-keysym join lives in `cf.input`, beside the table.** `key-entry-for-code` and
   `key-name-for-code` index the one table rather than adding a second one, so a key that is in
   the keymap is a key a device can produce, and the shifted keysym name is never the answer for
   an unshifted code.

10. **No `/dev/uinput` in the gate.** A virtual keyboard would prove the round trip on a device
    we create, and it would also appear in the live session as a real keyboard -- a test key
    would be typed into whatever window has focus. The chain clause feeds raw events into a real
    compositor's seat instead: same translation, no reach into somebody's session.

**Evidence.** `scripts/input-gate.sh` (clause 23): **34 checks, 1 skip, 0 failed**, 18 event
nodes present and 9 accepted by libinput (`Power Button`, `IKBC USB Keyboard` and its
consumer/system/mouse siblings, the mouse, `Eee PC WMI hotkeys`), every accepted device announced
exactly once and configured, descriptor count identical before and after, and the chain:
evdev 60 fires an `F2` binding, 5000-pixel motion clamps to 799 and comes back from the edge
(795), one wheel click is one axis event, code 240 is counted as unknown. The seat part skips
with libseat's `ENOSYS` (logind's `EBUSY` behind it) because this session has an owner. Unit
tests: `tests/unit/session.lisp` (12 tests) and `tests/unit/libinput.lisp` (16 tests) take the suite from **386 tests in fifteen suites** to **413 tests in seventeen**;
`./scripts/run-tests.sh` prints `PASSED`. Cold build into an empty fasl tree: our files compile,
babel's pre-existing warnings and nothing else. `libseat.so.1` and `libinput.so.10` are now
load-time dependencies of `cl-compositor-framework`, like `libdrm.so.2` (D4's category, and the
purity clause still finds no libwayland or libwlroots). What this does not do: no VT handover
callbacks exercised (4d), no libxkbcommon (4d), no udev hotplug inside a running compositor
(the path context is what the gate uses; the udev context is implemented and untested live), no
touch, tablet, gesture or switch events, no cursor in the scanout buffer, no `wl_keyboard`
repeat handling beyond what phase 3 had. The lesson: **the honest test of a permission is
opening the file, and the honest test of availability is the callback -- everything else is a
guess about somebody else's machine.**

---

## D57 — The keymap is the library's, and it comes from the session

**Date:** 2026-11-27
**Status:** accepted
**Slice:** the keymap (phase 4, fourth slice, first part)

Phase 3 owed clients a keymap it wrote itself: a table of forty-odd keys serialized into XKB
text by hand, self-contained, small enough to diff. It could not be a keyboard layout, and D28
said so -- libxkbcommon belongs with libinput. This slice links it, and `cf.input` becomes what
wlroots' keyboard code is.

**Decision.**

1. **The keymap is compiled from the rules, not written out.** `xkb_keymap_new_from_names` with
   rules `evdev`, model `pc105` and whatever `XKB_DEFAULT_LAYOUT`/`_VARIANT`/`_OPTIONS` say.
   That is the whole point: a user's layout configures this compositor the way it configures
   every other one, and nothing in this tree needs to know that code 21 is `y` here and `z`
   there. The hand-written table is deleted rather than kept as a fallback: two keymaps that
   disagree is exactly the defect the table's own history kept producing (TLDE missing, the
   off-by-eight, the modifier column).

2. **What a client receives is the merged map, serialized by the library.**
   `xkb_keymap_get_as_string` writes the resolved map -- every `include` expanded, four levels
   per key, dead keys and all -- into a sealed memfd the seat already knew how to send (D28).
   The protocol's requirement is that the client needs no access to `/usr/share/X11/xkb`; the
   serialized map is how that stays true, and parsing it back (`keymap-from-string`) is how this
   project checks that the text *is* the keymap (clause 24). On this machine the default map is
   35,757 bytes; the phase-3 hand-written one was about two thousand, and neither number matters
   to a memfd.

3. **A bad layout is two different answers.** `compile-keymap` with names of your own signals
   `keymap-error` when they do not compile -- the mistake is the caller's, and a silent fallback
   would hide a typo in a config. The *session's* keymap (`default-keymap`) falls back to
   `evdev`/`pc105`/`us` with one line on stderr: refusing to start a compositor because
   `XKB_DEFAULT_LAYOUT` has a typo is worse than starting with the default layout. Both behaviours
   are asserted, because they are the two ways this can be wrong.

4. **Keysyms are the index, not names.** A binding is written with a name (`"Tab"`, `"Alt_L"`),
   and the reverse lookup has to answer two things a name-keyed table could not: case
   insensitivity (`"f2"` is `F2`) and shifted keysyms (`"asciitilde"` finds the key that types
   it). So the index is keysym -> keycode, built once by walking the keymap's keycodes and levels
   with the levels *outside* the codes, so a key's unshifted keysym wins over its shifted one.
   This was found by the gate: a name-keyed index passed `"F2"` and failed `"f2"`, which is the
   kind of bug a config file produces on a user's first try.

5. **A key's name comes from its unshifted level.** `key-name-for-code` answers the name a
   binding is written with, and a binding names a key rather than a key-plus-shift. What the key
   *types* in the current state is a different question, and it has its own answer
   (`modifiers-keysym`/`-name`), which is what a client's own keymap does with the code it is
   sent. `keycode` now takes an optional keymap for the same reason: the gate asks a `de` map and
   a `us` map in the same process, and a function that could only ask the ambient one would be
   untestable where it matters.

6. **The masks are the keymap's, and the constants are checked against it.** Shift is bit 0 and
   Mod1 is bit 3 in the standard rules, and a binding table is full of `+MODIFIER-MOD1+`. Rather
   than assume, `keymap-modifier-mask` reads the mask out of the compiled keymap (Mod4 is 64
   because Mod2 and Mod3 sit between), and the module asserts at load time that the four
   constants agree -- a reordered keymap fails at load instead of mis-dispatching every Alt
   binding with no error anywhere.

7. **The state is an `xkb_state`, so the seat reports the library's answer.** Depressed, latched,
   locked and the effective group are `xkb_state_serialize_*` on a state updated per key event.
   Caps Lock is no longer special-cased: the compatibility rules decide, and what they decide is
   *not* what the hand-written table did -- measured against the same keymap from C, a tap's press
   applies the lock and the *second* tap's release clears it, where the old table toggled on the
   press. So the test asserts the contract a person has (one tap locks, the next unlocks) and not
   the intermediate masks, which belong to the library.

8. **The environment claim is tested from outside the process.** libxkbcommon reads
   `XKB_DEFAULT_*` when a keymap is compiled, so a single image cannot show that a layout is the
   session's. Clause 24 runs the same probe twice, with `XKB_DEFAULT_LAYOUT=us` and `=de`, and
   each run is told which letter code 21 must type. That is the cheapest honest test of "the
   layout is not ours" that does not need a second machine.

**Evidence.** `scripts/xkb-gate.sh` (clause 24): **90 checks** in two layouts (45 each), 0
failed. The default keymap serializes to 35,757 bytes, keycodes 9..709; the serialized text
parses back and names all eleven sampled codes identically and still types `A` with Shift held;
`us` types `y` at code 21 and `de` types `z` there and `y` at 44; `Tab` = 15, `F2` = 60,
`f2` = 60, `asciitilde` = 41 in `us`; Shift/Mod1/Mod4 are #x1/#x8/#x40 and `Alt_L` sets exactly
Mod1; a letter repeats and `Control_L` does not; the state reports #x1 depressed after a Shift
press and group 0, and a Caps Lock tap locks and the next unlocks. The seat gate (clause 12) now
has a real client parse a rules-compiled map: `keymap: parses standalone, keycodes 9..709`, key
16 with `unicode: 81` as before, descriptors flat. The focus gate (33 checks), the switcher gate
(75) and tinywl parity (53 + 62) are unchanged -- which is the evidence that the names, the masks
and the bindings still line up, since those gates dispatch Alt+Tab, Alt+F1 and Alt+Esc by name.
Seventeen unit tests replace the eight that pinned the hand-written table, taking the suite from
**413 tests in seventeen suites** to **422**. `libxkbcommon.so.0` becomes a load-time dependency
of `cl-compositor-framework`, beside `libdrm`, `libseat` and `libinput`; the purity clause still
finds no libwayland or libwlroots. What this does not do: no per-device layouts, no
`xkb_state_key_get_utf8` feeding a text-input path, no compose or dead-key handling above the
keymap (a client applies the map itself), no `input-method`, no LED state, and the keymap is
still one per seat rather than one per keyboard. The lesson: **a layout is a fact about the
session, so anything this project says about a key has to be a question to the keymap -- the
moment it is a table here, it is wrong in another country.**

---

## D58 — There is no cursor plane, so the cursor is part of the frame

**Date:** 2026-11-27
**Status:** accepted
**Slice:** the frame in the scanout (phase 4, fourth slice, second part)

The plan says "a software cursor in the scanout buffer". In a design with no planes, that is
not a feature with a switch: it is a statement about where the pointer is drawn.

**Decision.**

1. **The frame the CRTC scans out is the scene, and the cursor is the last thing in it.** The
   scanout's buffer mapping becomes a pixman target at the *driver's pitch*, and
   `scene-render-items` draws into it exactly as it draws into an in-memory target -- the pointer
   last, at the output's scale, with the client's image or the built-in arrow (D40, D41). No
   second renderer, no cursor plane, no hardware cursor API: `drm-scanout-render` is three lines
   and a docstring whose content is "the target is the buffer".

2. **The pitch is the driver's, and that is the whole risk.** A dumb buffer is allowed to pad its
   rows; this monitor's card does not (3840 * 4 = 15360 exactly), so a driver that does would find
   a shear or a cross-row write that no test on this machine could have seen. The unit tests
   therefore build their own padded buffer over a memfd -- 16 bytes of padding per row -- and
   assert that the picture is identical to the packed one, that the padding is untouched, and that
   damage confines the repaint.

3. **A damaged frame paints no background, and only its damage.** The background fill happens on
   a full repaint; with damage, the buffer's previous contents are the truth for everything else,
   or buffer age means nothing (D50).

4. **Drawing and presenting stay separate.** `drm-scanout-render` never flips; `drm-scanout-present`
   flips and waits for the kernel's completion. That is what lets a test read the pixels back from
   the mapping before they reach a display, and what will let a compositor draw the next frame
   while the last is scanned out (4d-3's loop).

**Evidence.** Six unit tests in `tests/unit/drm-frame.lisp` (the `wayland.test.drm-frame` suite)
over a memfd with a padded pitch, taking the suite from 422 to **428 tests in eighteen suites**:
the packed and padded buffers agree at all 2,560 pixels; ~59 pixels under the pointer's 16x16 box
are painted while a pixel away from it is still the background; at scale 2 the box is 32x32; the
padding at the end of every row is untouched while the first visible byte was written (so the
check is not vacuous); and a damaged frame writes nothing outside its 8x8 rectangle. Clause 22 now
also renders a scene with the cursor into the scanout on a virtual card, reads the pixels back and
presents that frame -- measured as a **skip** on this machine, because vkms is not loaded, which is
the honest report: the DRM half of this slice has not yet run on a real driver. What this does not
do: no cursor plane (deliberately), no damage-based partial repaint driven by the scene's own
damage list yet (the render accepts damage; the compositor loop that computes it is 4d-3), no
triple buffering, no hardware cursor at all. The lesson: **with no planes, "the cursor is in the
scanout" is not a feature to add -- it is a consequence to verify, and the only thing that can go
wrong is the pitch.**

---

## D59 — The card is the seat's, and the compositor only borrows the descriptor

**Date:** 2026-11-27
**Status:** accepted
**Slice:** tinywl on DRM with a VT handoff (phase 4, fourth slice, third part — 4d-3)

The four slices before this one each proved a half of a sentence. The card can be described and
taken from a free machine (D54); it can be programmed, flipped and given back (D55); a seat
reports when a compositor may use the devices it hands out (D56); the keymap is the library's
(D57); the frame is the scene with the cursor in it (D58). This slice joins them, and the join is
only interesting on a machine where somebody else owns the screen: from a text console, `libseat`
opens the card, hands over a descriptor, and takes it away again on the way out.

**Decision.**

1. **The compositor never opens the card; the seat does.** `open-drm-device-from-fd` adopts a
   descriptor and probes it (version, capabilities, master) without ever naming a path, and
   `cf.backend.vt` calls it on what `open-session-device` returned. The path is still recorded,
   because messages need a name, but it is not opened: while a seat owns the session the
   descriptor is the only handle that survives a VT switch, and the second opener is not the one
   that keeps master (D55's `EACCES` was measured on a card the session compositor owned).

2. **The seat closes what the seat opened.** Give a descriptor back with `close-session-device`,
   and tell the DRM device its number is gone (`drm-device-fd` set to NIL) rather than closing it
   a second time: after a disable the provider has already closed it, and a second `close(2)` on a
   number the kernel has since reused closes somebody else's file. This is the one rule in the
   slice that is not obvious, and it is why `close-vt-device` looks the way it does.

3. **Enable and disable are callbacks, so the output registers itself.** `VT-OUTPUT` keeps the
   card it was given, the connector, CRTC and mode it programmed, and the two hooks it added to
   the session; a VT switch disables it (restore the CRTC, destroy the buffers, drop master, give
   the descriptor back) and enables it again with the *same* screen rather than re-picking one
   (D55's rule, applied to a switch). The compositor does nothing for a switch except ask for a
   frame when the seat comes back, which is the one thing only the compositor knows how to do.

4. **A session has more than one hook, so hooks are a list.** The card and the input devices come
   back at the same moment and are different modules' business. `add-session-enable-hook` appends;
   the hooks run in the order they were added; each is called under its own error handler, so a
   card that cannot come back does not stop the keyboard. `open-session`'s original
   `:on-enabled`/`:on-disabled` still work and are simply the first entry in each list.

5. **The frame loop waits for the flip.** `drm-scanout-present` polls the DRM fd and reads the
   completion before it returns, so the presenter is the clock: one frame per vblank, drawn into
   the buffer that is not being scanned out. There is no reactor source on the DRM fd yet, because
   there is nothing to do between the queue and the completion that a compositor of this size
   needs to do; waiting is 16 ms of a cycle that has nothing else in it, and a second source would
   be a second place for the same event to be handled.

6. **The preparer answers `:full`, because the two buffers are two frames.** The buffer this frame
   draws into holds the frame before last, so damage computed against the last frame is not damage
   to *this* buffer. The nested backend keeps a per-buffer damage history (D50); this slice does
   not, and says so rather than pretending a partial repaint is correct. A full repaint per frame
   is right, and costs a full redraw.

7. **The screen goes back on every way out.** `Alt+Esc` stops the reactor; `SIGINT`/`SIGTERM`/
   `SIGHUP` are posted into a reactor cycle by `reactor:add-signal-handler` and do the same thing,
   so the caller's `UNWIND-PROTECT` restores the CRTC and closes the seat. A compositor killed
   with `SIGKILL` cannot restore anything, and `docs/testing.md` §11 says so.

**Evidence.** `scripts/drm-tinywl-gate.sh` (clause 25): the seat is checked **first**, and on this
machine the clause skips with `libseat answered ENOSYS: no backend took the seat (seatd is not
running, and logind will not hand over a session another compositor owns)` -- the informative half
of the skip, and the one a person can act on. With a seat it asserts the enabled output, exactly
one device open, the seat's descriptor being master, two buffers, one frame drawn through the
compositor's own preparer/presenter, the kernel's own `flip-complete` for that CRTC, the pitch,
the CRTC's framebuffer and mode restored, the descriptor count flat, and (with
`CL_DRM_SWITCH_VT=N`) a disable and the enable that follows it. `tests/unit/drm-modeset.lisp` (7 tests) drives the whole machine with a recording seat whose descriptors are real memfds and a recording card, and
`tests/unit/session.lisp` (+1), `tests/unit/drm.lisp` (+3) and `tests/unit/tinywl.lisp` (+1)
cover the hook list, the descriptor adoption and the `--drm`/`--card`/`--connector` command line;
the suite goes from 428 to **440 tests in eighteen suites**, and
`./scripts/gate.sh` from 23 passed / 1 skipped to **23 passed, 0 failed, 2 skipped, 0 not built**.
What this does not do: no per-buffer damage history, no reactor source for flip events, no
triple buffering, no hardware cursor, no output hotplug, no multi-head; and the hardware half --
the live run on a VT -- has **not been performed**, because it needs a text console and a vkms
card that this session cannot arrange without taking the screen from the person using it. The
lesson: **a descriptor is the only thing that survives a VT switch, so the module that owns one
must also own the close -- everything else about a session is a callback.**

---

## D60 — Master is best effort, and the keyboard is the compositor's

**Date:** 2026-11-27
**Status:** accepted
**Slice:** 4d-3 on real hardware (phase 4's first console run)

D59 shipped a VT compositor that had never run on a VT. The console run found three
things the unit tests and the virtual card could not: SET MASTER is refused on a
descriptor logind hands over, libinput takes the keyboard away from the kernel, and a
VT session cannot use `wayland-0` while the session's compositor is alive. This entry
amends D55 (master or nothing) and D59 (the VT path) with what was measured.

**Decision.**

1. **A refused SET MASTER is not a failure; the CRTC programming is the judge.**
   Measured on this machine: the descriptor opened through libseat on VT 2, SET MASTER
   answered `EACCES`, and then `SETCRTC` at `3840x2160` **succeeded**, the frame was
   flipped, the kernel retired it (`flip sequence 464`), and the CRTC was restored from
   the state saved at open. So D55's `EBUSY`-or-nothing rule was wrong for a VT: master
   is best effort, as it is in wlroots, and the honest error is the one the modeset
   gives. `drm-open-scanout` tolerates `EACCES`/`EBUSY`, records that it does not hold
   master, and carries on.
2. **Nothing asks the card whether we are master.** libdrm's `drmIsMaster` is not a
   query: disassembling `/usr/lib/libdrm.so.2` shows one `DRM_IOCTL_SET_MASTER` call and
   a compare against `-EACCES` -- so asking *tries to take master*, and answers "yes"
   for any errno that is not `EACCES` (including `EBUSY`). A gate that probed with it
   consumed the single master grant its marker was meant to observe, which is how this
   was found. The record is now exactly what `DRM-TAKE-MASTER` and `DRM-DROP-MASTER`
   were told by the kernel; `DRM-DESCRIBE-FD` records nothing.
3. **Closing restores whatever was saved, and drops only what was taken.** A scanout
   that programmed the CRTC owes it a restore even without master (the attempt is made
   and a refusal reported); master is dropped only when this process took it.
4. **The keyboard belongs to the compositor, so the VT keys must too.** libinput grabs
   the evdev devices, so `Ctrl+Alt+F1` never reaches the kernel's console handler and
   the kernel never switches -- this is why X and sway bind the sequence themselves. A
   VT session now binds `Ctrl+Alt+F1..F12` to `switch-session-to`; the switch is a
   request, a refusal is logged and swallowed (a compositor must not die of it), and a
   switch asked for before the seat is open is a Lisp `session-error` -- libseat's
   `libseat_switch_session` asserts in C, and an assertion failure takes the image.
5. **A VT session's socket is `tinywl-1`, not `wayland-0`.** The session's compositor
   is usually still alive on `wayland-0` and its lock is live (measured: "another server
   holds the lock"), so the VT default moved to the name the nested backend already uses,
   `--display` still overrides it, and a `socket-in-use` failure now says so.
6. **The gate's own socket is per run and closed at the end.** One fixed name left a
   live lock behind after a killed probe, which would make the next run fail for a
   reason that has nothing to do with the card.

**Evidence.** Real hardware, this machine, 2026-11-27: `scripts/drm-tinywl-gate.sh`
**13 checks, 0 failed** (seat enabled, one device open, `3840x2160` on `HDMI-A-1`,
master refused and noted, two buffers, a frame drawn and flipped, the kernel's own
`flip-complete` for that CRTC, pitch `15360` for 3840 pixels, the CRTC's framebuffer and
mode restored, descriptors `14 -> 14`), and with `CL_DRM_SWITCH_VT=1` **19 checks, 0
failed** (`flip sequence 702`, the switch disabled the seat, the output gave the screen
back, the return switch was granted, the seat enabled again, the output took the screen
by itself, descriptors `15 -> 15`). `cl-tinywl --drm` then ran a real desktop on the
console with real libinput: pointer, typing, `Alt+Shift+Return`, `Alt+Esc` back to the
console, and (after decision 4) `Ctrl+Alt+F1` to Umbriel and `Ctrl+Alt+F2` back to a
screen that re-took itself with the window still open. Suite: **442 tests in eighteen
suites** (`PASSED`), `./scripts/gate.sh` **23 passed, 0 failed, 2 skipped** (clause 22
still has no virtual card here; clause 25 skips inside a session that is not the
console's). The hardware half of D58 ran for the first time in the same run: the scene
with its cursor drawn into a 3840x2160 scanout at the driver's pitch and flipped.
What this does not do: no output hotplug (nothing listens for it yet), no
suspend/resume hooks, no per-buffer damage history (a switch and every frame repaint
fully), no triple buffering, no hardware cursor, and the 8-hour soak has not been run.
The lesson: **a VT is the only place where the difference between "the kernel said yes"
and "the library said maybe" costs a console run to find -- so measure the ioctl, not
the helper that wraps it.**

---

## D61 — A buffer's age is the screen's change, not what that buffer was made to repaint

**Date:** 2026-11-27
**Status:** accepted
**Slice:** per-buffer damage history for the VT output (4d-3's deliberate full repaint)

D59 §6 said the VT preparer answers `:full` every frame, and it said why: the buffer this frame
draws into holds the frame before last, so a region computed against the last frame is not damage
to *this* buffer. The nested backend already had the arithmetic for that (D50) -- a frame number
per buffer and two entries of damage history -- so the slice looked like a port. It was not,
because the two backends differ in exactly the place that decides whether the arithmetic ever pays
off: a nested slot is taken from a free list and given back on release, so the parent's release
often hands the same slot back and a frame can be one frame behind; `DRM-SCANOUT-NEXT-BUFFER` is
`FRAMES mod the count`, so a scanout alternates its buffers by construction. Ported verbatim, the
history would have recorded the first paint of each buffer as "everything changed", which makes
every buffer that missed it whole, which makes the next frame's paint whole -- recorded as
"everything changed" again, forever, on every frame. A correct full repaint that never improves.

**Decision.**

1. **The compositor now reports the frame's *change* separately.** `cf.backend.headless` keeps
   `compositor-frame-change`: the difference between this frame's draw list (plus the clients'
   reported damage) and the last one, computed *before* a backend's `required` region is merged
   in. It is `:full` or a region the compositor reuses, and it is the same number
   `frame-damage` was already computing -- it is just no longer overwritten by the merge. Two
   facts that look alike are now named apart: what changed on the screen is a property of the
   frame, and what a buffer must repaint because it is whole is a property of that buffer.
2. **The VT output records the change, and computes each buffer's obligation from the history.**
   `vt-buffer-repaint-region` is D50's arithmetic unchanged -- a buffer nobody has painted is
   `:full`, a buffer more than two frames behind is `:full`, a missed `:full` frame makes it
   `:full`, otherwise it owes the union of the change of the frames it missed -- and
   `record-vt-frame-damage` keeps the last two changes in a reused pair of regions. The only
   thing that is new is the *input*: the presenter hands the history
   `compositor-frame-change`, never the merged damage it was given.
3. **A frame with nothing to show is not flipped, but it is still a frame.** An empty merged
   region means nothing changed since this buffer was last shown, so the buffer already holds
   what the screen shows; a DRM flip would be a vblank's wait for no pixels. It still consumes a
   sequence number and still records its change (an empty one), because the history has to be
   able to say "that frame painted nothing" (D50 §3, §4).
4. **A disable forgets every buffer.** The scanout's buffers are destroyed when the screen goes
   back, so their frame numbers would name memory that no longer exists; a re-enable gets fresh
   buffers, and a fresh buffer is one nobody has painted. The history and the sequence go with
   them, which is why a VT switch costs two full frames and then returns to damage.
5. **The nested backend is left alone.** Its recording is unchanged, and on our own parent it
   does get partial frames -- a probe of a real nested session showed 6 inner frames, 4 of them
   partial, with the second slot never used (its frame was `NIL`): the parent releases the slot it
   was shown, so the same free slot is taken again and the buffer is one frame old. That is a
   property of the free list, not of the arithmetic, and it is not a contract -- a parent that
   alternated buffers would make the nested path full every frame in exactly the same way. Fixing
   that is the same one-line change as this entry's decision 2, and it belongs to a slice that can
   re-run the nested gate; this one does not touch a path it did not measure.

**Evidence.** `tests/unit/drm-modeset.lisp` grows by 9 tests (suite 55), the whole suite goes from
442 to **451 tests in eighteen suites** (`./scripts/run-tests.sh`, `PASSED`), `./scripts/gate.sh`
stays **23 passed, 0 failed, 2 skipped**, and `./scripts/tinywl-parity.sh` still passes 53
headless and 62 nested checks with descriptors `4 -> 4`. The arithmetic is pinned the way D50's is
(a buffer nobody has seen, one that missed one frame -- the region is that frame's change -- one
that missed a `:full` frame, one whose missing frame was never recorded, and a history that keeps
two entries and reuses their regions). The claim itself is pinned at the pixels, and that is the
test that matters: a `pixel-screen-device` answers `drm-claim-dumb` with real memfd memory and a
**padded** pitch (16 bytes per row), every flip retires, and a frame is drawn through the
compositor's own preparer/presenter. With a 200x150 output and a 16x16 arrow, frames 1 and 2 are
full (0 partial frames), the pointer moves (0,0) -> (50,40), and frame 3 is partial with a damage
box of **(0 0 66 56)** -- 3696 of 30000 pixels -- for 3 flips. Before frame 3 the buffer it draws
into is filled with `#xFF5A5A5A`; afterwards (10,140) still holds the sentinel, the box the pointer
left holds no sentinel and no arrow, and the box it moved to does. One defect was found by that
test and fixed here rather than after a commit: the preparer's two values came back through
`prog1`, which keeps only the first, so every "paint this buffer whole" became "nothing to
repaint" and the second frame drew nothing at all.

**On the card.** `scripts/damage-probe.sh` is the measurement the unit pixels could not make: it
takes `card1` through a seat exactly as clause 25 does, installs these hooks, flips eight frames
while the pointer moves, and then reads a sentinel back out of the buffer. Run from a console on
2026-11-27 at `3840x2160` on `HDMI-A-1`, pitch 15360: **30 checks, 0 failed**. Frames 1-2 are
`:full` (buffers 159 and 162); frame 3 damages **(0 0 496 286)**, 141,856 of 8,294,400 pixels,
because its change reaches back to where the cursor was; frames 4-5 settle at **(480 270 56 16)**
-- **896 pixels**, 0.011% of the mode -- so the two-buffer rotation does not degrade to full;
frame 6, drawn after the pointer stopped, flips and repaints **(500 270 36 16)** and nothing more,
which is frame 5's *change* rather than frame 5's merged box **(480 270 56 16)**, so the per-buffer
obligation is measured and not merely argued; frame 7 owes nothing, changes nothing, is drawn and
**not flipped**, and still advances the sequence 6 -> 7; frame 8 repaints **(520 270 36 16)** and
leaves `#xFF5A5A5A` intact at **(10, 2150)** while both 16x16 boxes inside the damage are clean of
it. Closing gives the CRTC's framebuffer and mode back, and the descriptor count is `14 -> 14`, the
same way clause 25 measures it. Two probe defects were found and fixed before this was accepted,
and both are worth the sentence: `cf:render-frame` answers the pixman target, not the dumb buffer,
so the buffer has to be read from `drm-scanout-next-buffer` before the draw; and an "idle" frame in
a two-buffer rotation is *not* empty -- it owes the change of the frame it missed, which is
precisely this decision -- so asserting that it does not flip was asserting the absence of the
feature.

What this does not do: no triple buffering (a third buffer could be three frames old, which the
history would answer with a full repaint rather than with a longer story); no damage gathering
across an in-flight flip; the nested backend unchanged, as above. The lesson: **buffer age asks what
changed on the screen, not what a buffer was made to repaint -- the two answers differ on exactly
one frame, and that frame decides whether incremental rendering ever starts.**

## D62 — The cable is asked about, not announced

**Date:** 2026-11-27
**Status:** accepted
**Slice:** output hotplug for the VT output (phase 4 exit gate, item 3)

The kernel reports a cable change as a udev change event on the DRM device, and this project
does not link udev: D4's list of C libraries is libseat, libinput, libxkbcommon, libdrm and
libpixman, and the whole point of the list is that a compositor's dependencies are the ones
that do work it cannot do itself. So hotplug had to be something else. What a card *is*
willing to answer at any time, without master, is `GETRESOURCES` and `GETCONNECTOR` -- so
"did a cable move?" becomes a question, asked once a second, whose answer is compared with the
answer the card gave when the screen was last programmed.

**Decision.**

1. **Hotplug is a poll, and the poll is the backend's, not the compositor's.** `drm-hotplug-key`
   reduces an enumeration to a value two calls compare with `EQUAL`: per connector its name, id,
   status and a sorted signature of the modes it offers. The name and id say which socket it is,
   the status says whether anything is plugged in, and the modes are the monitor's own claim
   about itself -- so a different monitor on the same cable and the same connector never reports a
   disconnect but is still a different key. `pump-vt-hotplug` takes the key and answers one of
   `:unchanged`, `:unplugged`, `:replugged`, `:reprogrammed`, `:failed`, `:no-card`. It is one
   question, not a loop: the compositor owns the clock (D59), and `cl-tinywl --drm` runs `advance`
   with a one-second deadline.
2. **A cable that goes gives the screen back and keeps the descriptor.** Disabling the output
   (`disable-vt-output`) closes the seat's descriptor, because a VT switch revokes it anyway.
   Here the descriptor is the only channel through which the question can be asked again, and
   reopening it through logind every second would be a provider round trip per poll. So
   `blank-vt-output` closes the *scanout* -- CRTC restored, buffers destroyed, frame history
   forgotten (D61 decision 4) -- and leaves the device open. The output is then in a state that
   has a name for the first time: `vt-output-screen-p` false while `vt-output-device` is not.
   Nothing else in the compositor changes: `render-frame` already answers NIL when the preparer
   has no target (the nested backend has the same state while its parent has not released a
   buffer), so a desktop with no screen keeps running and draws nothing.
3. **A connector named by a person is waited for; one the card chose follows the card.**
   `open-vt-output`'s `:connector` argument is remembered as explicit or automatic. If an
   explicit connector goes, the screen stays off until *that* socket returns, even if something
   else is plugged in -- the compositor was asked for that screen. If the card chose, the output
   follows the first connected connector, which is what `open-vt-output` would choose today, so
   an unplug that moves the picture to another port keeps a picture.
4. **A returning cable is revalidated, then reprogrammed.** A remembered mode is kept only while
   the connector still offers it, so the same monitor returns to the same mode and a different
   monitor gets its own preferred one. A connector that is no longer the remembered one forgets
   the CRTC and mode with it. Programming again is `blank` then `enable`, in that order, because
   `disable` would close the descriptor: the CRTC's saved state goes back before the new mode is
   set, and the buffer history starts empty, so the first frame after a cable change is full.
5. **A refusal is retried, not fatal, and a cable that is still out is not an event.** A failed
   re-enable leaves the state for the next poll and answers `:failed`; `enable-vt-output` grows a
   `:quiet-p` used by the seat's enable hook and by the poll, so "no connector this output may
   program" is a state to sit in rather than an error raised inside a hook during a VT switch. A
   fetch that finds nothing changed makes no kernel call beyond the enumeration and increments no
   counter -- which matters for the eight-hour soak, where this runs 28,800 times.
6. **One output, one screen; the rest is a later decision.** A second connector appearing while
   this one is still connected changes no key this output cares about, so it is ignored: multi-head
   is not this slice (D54's inventory already carries what it needs).

**Evidence.** `tests/unit/drm-modeset.lisp` grows by 8 tests (suite 63), the whole suite goes from
451 to **459 tests in eighteen suites** (`./scripts/run-tests.sh`, `PASSED`), `./scripts/gate.sh`
stays **23 passed, 0 failed, 2 skipped**, `./scripts/tinywl-parity.sh` still passes 53 headless
and 62 nested checks with descriptors `4 -> 4`, and `./scripts/check-loads.sh` still reports
`purity: no libwayland or libwlroots in the image`. The tests drive the whole state machine on a
recording card whose inventory can be swapped between polls: the key changes for a status and for
a mode list and not otherwise; an unchanged card makes no call and counts nothing; a pulled cable
gives the screen back, keeps the card open (the seat still counts one device), and is not counted
twice while it stays out; the cable coming back programs the screen a second time with an empty
frame history and does not count as a disable; a different monitor on the same connector is
`:reprogrammed` at 1280x720 rather than at the 1024x768 it no longer offers; an automatic
connector moves to the other socket, and a named one waits for its own. What the tests cannot do
is pull a cable. That half was **walked on 2026-11-27**: the cable was pulled and replaced
several times during one `cl-tinywl --drm` session on `card1`, and the desktop came back each
time with its windows intact -- the console text appeared while it was out, which is the CRTC's
saved state coming back, and the mode and compositor returned on the way in. The log lines were
not captured for that walk; `cl-tinywl --drm` writes one `:info` line per transition, so a soak
or a repeat walk can keep them.
What this does not do: no udev, so a poll that is not being pumped detects nothing (a compositor
that stops calling `advance` stops noticing); no multi-head, no MST, no link-training or DSC
failure handling; no hotplug while the seat is disabled, because the descriptor is closed and
there is nothing to ask until the VT comes back; the nested backend is untouched. The lesson:
**a compositor that owns the screen owns the cable too, and the kernel will answer a question it
cannot deliver -- the poll is not a workaround for udev, it is the same two ioctls udev's
consumer would make.**

## D63 — A suspend is a gap between two clocks

**Date:** 2026-11-27
**Status:** accepted
**Slice:** suspend/resume for the VT output (phase 4 exit gate, item 5)

Nothing in this stack is told that the machine slept. logind's `PrepareForSleep` is a
D-Bus signal and there is no D-Bus client here for the same reason there is no udev one
(D62); libseat's listener carries `enable_seat` and `disable_seat` and nothing else --
its own header says so -- and a suspend is not a VT switch, so neither fires. The
symptom is not a crash: the compositor keeps running with its scanout buffers intact,
the kernel restores the modeset on resume, and the screen shows whatever survived in
VRAM, which is not the frame the compositor believes it last drew. With per-buffer
damage (D61) the compositor then repaints only what changes, so a desktop that nobody
touches can stay wrong indefinitely.

**Decision.**

1. **The sleep is the difference between two clocks.** `CLOCK_BOOTTIME` counts through a
   suspend and `CLOCK_MONOTONIC` does not, so `BOOTTIME - MONOTONIC` is the time the
   machine has spent asleep, and a jump between two iterations of the compositor's own
   loop is a resume. Neither clock moves for an NTP step, so a corrected wall clock is
   not mistaken for a sleep. `resume-gap` is the arithmetic alone -- previous and current
   readings in, seconds out -- so the bounds are a test and not a comment: a negative gap
   is clamped rather than believed, and a gap under the threshold (2 s) is the loop's own
   lateness.
2. **It is on every iteration, not on the hotplug's cadence.** Two `clock_gettime` calls
   are cheap enough to pay twenty times a second, and the point of a resume is to repaint
   *now*: a second of stale pixels is a visible bug. The hotplug poll stays at one second
   because it is an enumeration (D62). The two are separate pumps for that reason, and
   the compositor calls both.
3. **The pixels are wrong, not the state -- so the frame history is what goes.** On a
   resume the CRTC still names our framebuffer and the mode is the mode; what cannot be
   trusted is the memory behind the buffers. `forget-vt-frame-history` makes every buffer
   unknown, and a buffer nobody has painted is `:full` (D61), so the next frame repaints
   everything through the machinery that already exists rather than through a second
   "force full" flag. `pump-vt-resume` answers `:resumed` when it is that simple.
4. **If the CRTC is not ours, it is programmed again first.** `vt-output-crtc-ours-p` asks
   `GETCRTC` (no master needed) whether the CRTC is scanning out this output's front buffer
   at a valid mode. When it is not -- a card or a driver that restores the console, or a
   resume that came back to a dead CRTC -- the answer is `:reprogrammed`, which is the
   hotplug path's blank-then-enable with the remembered connector and mode. Both answers
   are followed by a full frame and a log line; the difference is that one of them costs a
   modeset.
5. **Input is reopened through the seat, and only while the seat is enabled.** libinput's
   suspend/resume pair is the documented way to say the devices may have been through a
   sleep: suspend closes them through the seat's callback, resume opens them again. A
   resume that arrives while the VT belongs to somebody else does nothing here -- the
   seat's enable hook is already the thing that resumes input when the VT comes back, and
   reopening devices a disabled seat no longer grants would be a second error on top of a
   switch we already handle (D56, D60).
6. **No D-Bus, no lid handling, no save/restore of our own.** The kernel keeps the
   modeset across a suspend, so there is nothing for us to restore; a suspend that
   *does* take the seat away (logind switching VTs on the way down) arrives as a
   disable/enable pair and is handled as a VT switch, not as a resume. A lid-close policy
   is a desktop's, not a compositor backend's.

**Evidence.** `tests/unit/drm-modeset.lisp` grows by 4 tests (suite 67), the whole suite
goes from 459 to **463 tests in eighteen suites** (`./scripts/run-tests.sh`, `PASSED`),
`./scripts/gate.sh` stays **23 passed, 0 failed, 2 skipped**, `./scripts/tinywl-parity.sh`
still passes 53 headless and 62 nested checks with descriptors `4 -> 4`, and
`./scripts/check-loads.sh` still reports `purity: no libwayland or libwlroots in the
image`. The tests pin the arithmetic (no previous reading, an awake loop, thirty seconds
asleep counted as thirty, an awake second inside the gap not counted, a backwards clock
clamped) and both outcomes on a recording card: a resume that finds the CRTC ours asks
the card nothing, forgets the history, counts itself and makes the next frame `:full`
with no partial frames; a resume that finds the CRTC on framebuffer 0 gives the screen
back and programs the same connector at the same mode (two modesets: off, then on), also
full; and a resume with the seat away is `:no-card`, because a VT switch has already
closed the descriptor. What no test can do is suspend the machine, and that half was **walked on
2026-11-27**: several suspends with `cl-tinywl --drm` holding the VT, and the desktop came back
fully redrawn on the return each time -- the case this decision exists for, because a stale frame
is exactly what per-buffer damage would have preserved if the history had survived the sleep. The
log lines were not captured for that walk; `cl-tinywl --drm` writes one `:info` line per resume
with the gap in seconds, so a soak or a repeat walk can keep them.

What this does not do: no `PrepareForSleep`, so a suspend is noticed on the way back
rather than prepared for (nothing we hold needs closing before sleep, so nothing is lost);
no lid or idle policy, which belongs to the desktop; no clock-drift discipline for
animations, since they are event-driven; the nested and headless backends are untouched --
a nested compositor's parent is awake whenever our loop is, so the gap has nothing to say
there.

The lesson: **a compositor with no event source for "the machine slept" can still ask the
kernel -- monotonic time is the one clock a suspend cannot hide from, and the difference
between the two clocks is the sleep itself, not an estimate of it.**

## D64 — The data device, because a missing global can cost a client its keyboard

**Date:** 2026-11-27
**Status:** accepted
**Slice:** `wl_data_device_manager` v3: the selection and drag-and-drop

The trigger was a hardware report, not a plan item: kitty failed to start under
`cl-tinywl --drm` and Emacs "was not working correctly". Kitty is a GL-only terminal and
dies in EGL init against a compositor with no buffer sharing (phase 5), so that half is
expected. The Emacs half was not. Against the committed compositor it started, mapped a
toplevel, and drew -- 36 commits, 35 frame callbacks, `set_buffer_scale`, plain `damage`,
`xdg_surface.get_toplevel`, no protocol error -- while binding exactly four globals:
`wl_compositor`, `wl_shm`, `wl_output`, `xdg_wm_base`. It never bound `wl_seat`, and the
compositor's chair was as empty as it looked: the log said "keyboard focus on surface 8"
because the focus call is unconditional, over a seat the client had no handle on.

The cause is in somebody else's source. GDK 3.24 does not bind `wl_seat` when it sees the
global; it *postpones* it (`gdk/wayland/gdkdisplay-wayland.c`,
`gdk_registry_handle_global`):

```c
else if (strcmp (interface, "wl_seat") == 0)
  {
    static const char *required_device_manager_globals[] = {
      "wl_compositor", "wl_data_device_manager", NULL
    };
    ... postpone_on_globals_closure (...);
  }
```

so a compositor that offers `wl_compositor` and no data device manager binds no seat, and
every GTK application gets a window it cannot type into or click. Measured both ways before
anything was implemented: with a six-line stub global added to a live compositor, Emacs bound
`wl_data_device_manager` v3 *and then* `wl_seat` v4, called `get_data_device`, and died on
the request being unimplemented -- which located the work exactly.

**Decision.**

1. **The compositor offers `wl_data_device_manager` version 3.** Version 3 is where
   drag-and-drop actions live (`set_actions`, `source_actions`, `action`,
   `dnd_drop_performed`, `dnd_finished`, `finish`); version 4 adds one request,
   `release` on the manager, which frees nothing a v3 client cannot free by disconnecting.
   The D27 rule applies unchanged: advertise the newest version whose every request is
   honoured, and let the version gate refuse the rest. GDK binds `MIN (version, 3)`, so v3
   is also what the clients that needed this will use.
2. **The selection is the seat's, and a source is used once.** "What the user copied" is one
   answer per seat, exactly like focus, so `seat-selection` lives beside `seat-keyboard-focus`
   and every client's `wl_data_device` is told when it changes -- except the client that set
   it, which the protocol deliberately leaves out. A source is spent by its first use
   (`used_source` for a second `set_selection`, `invalid_source` for an `offer` after use),
   because a source that was a selection and then a drag would tell its client two stories
   about one object.
3. **An offer is named before anything is said about it.** `wl_data_offer` is created from
   the server's id range (the target never asked for it), so the order is `data_offer` on the
   device, then `offer` per mime type, then `source_actions`: an event on an id the client
   cannot resolve is an event it cannot parse. This is the kind of ordering bug that only a
   wire-level test with two real connections catches, and one does.
4. **`receive` is the one place a descriptor crosses between two clients.** The target's
   descriptor is queued as `wl_data_source.send` on the *source's* output buffer and closed
   once SCM_RIGHTS has carried it -- the same ownership rule `wl_keyboard.keymap` follows --
   and a source that is already gone closes it here instead, so a dead client cannot leak a
   descriptor per `receive`.
5. **The compositor owns the pointer during a drag, and the drop is not the finish.** While a
   drag is in flight no client hears `wl_pointer`: the surface under the pointer hears
   `wl_data_device.enter`/`motion`/`drop` instead (`update-data-drag`, `finish-data-drag`,
   `cancel-data-drag` on the seat, called from the framework's pointer path). At the drop the
   target hears `drop` and the source hears `dnd_drop_performed`, and nothing more: the
   source is finished (`action`, `dnd_finished`) only when the target calls
   `wl_data_offer.finish` or destroys the offer, because `dnd_finished` is what licenses a
   *move* to delete the original. Escape cancels; a drop over the bare output cancels.
6. **Serial validation is where the protocol makes it meaningful.** `start_drag` with a serial
   this display never issued cancels before it starts (the source is told `cancelled`);
   `set_selection` with one is logged and ignored, because the protocol defines no error for
   it and killing a client over a stale number is worse than a clipboard that did not change;
   *clearing* the selection is allowed whatever the serial says.
7. **The drag icon is recorded and not drawn.** A surface with no shell role is not
   composited (D40), and the visible drag is the pointer. That is the one difference from
   wlroots, and it changes nothing about whether a drop is delivered.

**Evidence.** A new suite, `wayland.test.data-device`, with **13 tests**: the global and the
device on the seat; `get_data_device` refusing an object that is not a `wl_seat`; a selection
arriving on the other client's device as `data_offer` + two `offer`s + `source_actions` +
`selection`, with the offer id from the server's range and the source's own client hearing
nothing; `accept` naming the mime type to the source and `receive` carrying exactly one
descriptor between the two connections; clearing as a null-id `selection`; `used_source`,
`invalid_source` and `invalid_action_mask` as protocol errors with the client disconnected; a
serial this display never issued changing nothing and not being fatal; an object that is not a
`wl_data_source` refused rather than crashing the loop; clearing with an expired serial; a drag
entering the surface under the pointer, moving, dropping, and finishing with `offer.action` and
`source.action` both `copy`, then `dnd_finished`; and a drag over nothing cancelling its source.
The whole suite goes from 466 to **480 tests in nineteen suites** (`./scripts/run-tests.sh`,
`PASSED`); `./scripts/gate.sh` stays **23 passed, 0 failed, 2 skipped**;
`./scripts/tinywl-parity.sh` still passes 53 headless and 62 nested checks with descriptors
`4 -> 4`; `./scripts/check-loads.sh` still reports `purity: no libwayland or libwlroots in the
image`. The compositor test that matters most is one assertion: a headless compositor publishes
`wl_data_device_manager` beside `wl_seat`.
Re-measured on the real clients afterwards: Emacs binds six globals -- `wl_compositor` v3,
`wl_data_device_manager` v3, `wl_output` v2, `wl_seat` v4, `wl_shm` v1, `xdg_wm_base` v1 --
then `wl_seat.name`/`capabilities`, `get_keyboard`, `get_pointer` and
`wl_data_device_manager.get_data_device`, with no `Gdk-CRITICAL` line on stderr; the
compositor's log shows its toplevel mapped and the keyboard focus granted over a keyboard the
client actually has. `gnome-calculator` binds the same set. Neither was typed into: that needs
the console walk, which is the user's.

What this does not do: no primary selection (`zwp_primary_selection_device_manager_v1`) and no
`data-control`, so middle-click paste belongs to a later row; the drag icon is not drawn; no
touch or tablet drags; no `wl_drm`/`linux-dmabuf`, so a GL client still cannot start at all
(phase 5); and a selection is not persisted across a client's death -- the source dying empties
the clipboard, which is what the protocol allows and what GTK expects.

The lesson: **a compositor's global list is a dependency graph written by other people's
clients, and one missing node does not degrade one feature -- GDK turns a missing data device
manager into a missing seat, so every GTK application loses keyboard and pointer at once. When
a client "does not work", trace what it binds before doubting what it says.**

## D65 — The buffer a frame is drawn into is the one the display is not reading

**Date:** 2026-11-27
**Status:** accepted
**Slice:** the scanout's buffer choice (found while narrowing D64's flicker report)

D64's hardware walk reported flickering in Emacs on the VT and none when the same
Emacs ran nested inside Umbriel, which narrowed the suspect to the VT path: two scanout
buffers and a page flip. The first thing that path answers is *which* buffer a frame is
drawn into, and it answered wrongly once per enable.

`drm-open-scanout` programs the CRTC with buffer 0, so the display is reading buffer 0
before any frame exists. `drm-scanout-next-buffer` said `FRAMES mod count`, and `frames`
counts presents, so with zero presents it said **buffer 0** -- the buffer being scanned.
The first frame after every enable was therefore drawn into the frame the display was
reading, and then "flipped" to it: a tear on every VT switch back, every replug and every
resume. A unit test had asserted exactly that behaviour (it checked that `next-buffer` is
buffer 0 after opening), which is why no gate ever caught it: the test documented the
tear as the design.

**Decision.** The next buffer is asked of `front`, the buffer the scanout is scanning out
now: `next = (1+ front) mod count`. `frames` keeps counting presents and nothing else
(same subtraction the damage probe checks), a skipped present changes neither `front` nor
the answer, and the invariant is the one a reader needs: *a frame is drawn where the
screen is not*. Two consequences worth stating: the first frame after an enable now paints
buffer 1 whole (it has never been painted, D61), and the buffer the display is reading is
never a draw target, which is the whole point of having two.

**Evidence.** `tests/unit/drm-modeset.lisp` grows two tests: `the-first-frame-after-an-
enable-does-not-draw-into-the-visible-buffer` (front is 0 after open, the next buffer is
not 0, and after the flip the front is the buffer that was drawn) and
`a-double-buffered-client-never-shows-a-stale-highlight` (a client that alternates two shm
buffers and damages one small box -- GTK's hover pattern -- has the box in the buffer that
is flipped to, then in the other one too, so nothing strobes). The suite goes from 478 to
**482 tests in nineteen suites** (`./scripts/run-tests.sh`, `PASSED`); `./scripts/gate.sh`
stays **23 passed, 0 failed, 2 skipped**; `./scripts/tinywl-parity.sh` still passes 53
headless and 62 nested checks with descriptors `4 -> 4`. The test that had encoded the tear
was rewritten, with a comment saying what it used to assert and why that was wrong.
On hardware the tear is visible only as a single flash at each VT switch, replug or resume,
which is consistent with a bug that survived every manual walk so far.

What this does not do: it does not explain the *hover* flicker that started the
investigation -- a tear on the first frame after an enable is not a flicker a person sees
while moving the pointer -- and the hover case is still open, with the next step being a
per-frame log rather than a theory. It also changes nothing about how many buffers there
are (still two) or when a flip is issued (still only when the merged damage is non-empty).

The lesson: **a counter is a poor answer to a question about the screen. `frames mod 2`
described our bookkeeping; `the buffer front is not` describes the display, and it is true
at the moment the CRTC is first programmed, when no frame has been counted at all.**

## D66 — A flip is awaited by the flip it queued, and every frame says what it did

**Date:** 2026-11-28
**Status:** accepted
**Slice:** the instrument for D64's flicker report, plus the await it needed to be honest

D65 fixed a tear nobody had seen and said plainly that it did not explain the hover
flicker. The report got sharper: the flicker is *accompanied by some lines briefly
showing lighter than others*, which is a band of the screen coming from a frame other
than the one on display — a tear's signature, not a strobe of one box. Two things
follow from that, and neither is a theory to be argued about from the console: the flip
wait has to be provably about the flip that was queued, and a person has to be able to
read, frame by frame, what was drawn, where, and when.

**Decision.**

1. **`drm-await-flip` matches the user-data, not just the CRTC.** Every flip is stamped
   with a per-device counter (`drm-page-flip` gives it, the kernel echoes it). A
   completion for our CRTC that does not carry the counter of the flip we just queued is
   an *older* flip's, and satisfying the wait with it claims the display has retired a
   frame it has not shown: the next frame is then drawn into the buffer the display is
   reading — precisely the tear D65 was about, entered from the other side. Such a
   completion is dropped, not handed on; keeping it would only make the next wait wrong.
2. **The VT backend can write one line per frame.** `TINYWL_FRAME_LOG=path` (or `1` for
   stderr) makes `make-vt-frame-hooks` write `format-vt-frame-line`'s line per frame,
   and the line carries four separate facts, because four separate causes look alike
   from a chair: the frame and its buffer with the front before and after (`buf`,
   `front=A->B`), the three regions (`dmg` merged damage, `chg` what changed on the
   screen, `req` what this buffer owed because it was not painted last frame), and the
   flip's own numbers (`flip=ud=<event>/<expected>`, `kseq`, `wait`, `gap` in
   milliseconds). Off is the default: a log a normal run does not need is a log whose
   absence a normal run cannot notice.
3. **The three regions are printed apart because they are three different bugs.** A
   `req` of `full` on every frame is a backend painting the screen instead of a region; a
   `req` that is empty while `chg` is not is a buffer trusted with pixels it does not
   have; a `dmg` smaller than `chg` is impossible by construction and would be a
   bookkeeping error worth finding. Merging them into one number would make the log
   unable to tell these apart.
4. **`wait` and `gap` are the vblank question, in numbers.** A `wait` near zero on a
   60 Hz mode means the kernel answered without a vblank — no tear protection at all,
   whatever the code believes — and a `gap` far above the mode's frame time is a frame
   the loop could not keep up with. Both are read against the mode's period rather than
   guessed at.
5. **Nothing else changes.** Same two buffers, same rule for when a flip is issued (a
   non-empty merged damage), same history. The instrument is a stream on the output and a
   keyword on the hooks; a session that does not set `TINYWL_FRAME_LOG` writes nothing.

**Evidence.** The suite goes from 482 to **492 tests in nineteen suites**
(`./scripts/run-tests.sh`, `PASSED`), `./scripts/gate.sh` stays **23 passed, 0 failed, 2
skipped**, `./scripts/tinywl-parity.sh` still passes 53 headless and 62 nested checks with
descriptors `4 -> 4`, and `./scripts/check-loads.sh` is still pure. `wayland.test.drm-modeset`
goes from 69 to 75 tests: two pin the user-data match (a stale completion for our CRTC does
not satisfy this flip; one stamped with somebody else's counter is dropped rather than
handed on), and four pin the line's shape (`buf`/`front`/three regions, an empty frame that
says `flip=none`, a whole repaint named `full` rather than boxed, and the hooks themselves
writing three lines for three frames with the first marked `flip=ud=1/1`). Four more in
`wayland.test.tinywl` pin the wiring from the variable to the stream -- unset is no log, `1`
is the error stream, a path is a file that holds what was written -- because a typo there
would be discovered as an empty file after a trip to the console. Writing the tests
caught a fixture that had been lying: the fake card echoed user-data `1` on every completion,
which was harmless while the wait ignored it and would have made every second flip time out
once the wait did not. It now echoes what it was given, the way the kernel does.

What this does not do: it does not fix the flicker, and it does not claim to. No hardware
was touched in this slice — the log has not been run on a screen, and the one measurement
that decides the tear question (`wait` against the mode's period) is a person's ten seconds
of hovering on the VT. If the log shows `wait` at a vblank, the tear is our buffer
bookkeeping and the log's `front`/`ud` fields say which; if it shows `wait` near zero, the
kernel is not vsyncing page flips of dumb buffers and no compositor bookkeeping can fix
that. The log also does not record the mode's period itself; it is read against
`drm-mode-refresh-milli-hz` by hand.

The lesson: **an instrument that names the candidate causes is worth more than a theory
that names one.** Every field in that line exists because a different bug would leave a
different fingerprint, and the log was designed before the flicker was explained rather
than after.

## D67 — The log answered its question, and the answer is where the pixels go

**Date:** 2026-11-28
**Status:** accepted
**Slice:** the frame log's second and third fields, the launcher's environment, and what the first hover run proved

D66 shipped the log and said which field would settle what. The first run came from a real
hover on the VT: 396 frames, 25.1 s of flip time, and a report that the flicker comes with
"some lines briefly showing lighter than others -- like maybe a tear". Four invariants were
computed over that file, and all four are clean: every flip's completion carried the user-data
of the flip that was queued (396/396), every flip went to the buffer that was drawn (396/396),
the merged damage always contained the frame's change (396/396), and every buffer owed at least
the change of the frame it had missed (394/394). Waits ran 6.8 ms (p5) to 17.7 ms (max) around
a 14.6 ms median, which is what a flip retired at a vblank looks like when it is queued at
arbitrary moments. So the arithmetic, the buffer choice and the wait are not the defect.

**Decision.**

1. **Two more fields, because two more questions were unanswerable.** `cli` is the damage the
   *clients* reported, with none of the compositor's own inference, and `draw` is how long the
   frame's pixels took in milliseconds. The first separates "the client repainted a band" from
   "the client swapped buffers and we inferred the window"; the second separates a backend
   painting too much from a client repainting too often. Both are recorded on the compositor
   (a backend cannot know them) and only formatted by the VT backend.
2. **The launcher hands a client its own runtime directory.** `launch` set `WAYLAND_DISPLAY`
   and left `XDG_RUNTIME_DIR` alone, so a session started with `--runtime-dir` gave its
   children a socket *name* to look for in somebody else's directory: the client answered
   "cannot open display" and the failure read as a broken client. The socket's own directory is
   the one to export. This is not a flicker finding; it is what stopped the probe that was
   measuring the flicker, and it would stop any user of `--runtime-dir` who asked for a client.
3. **The pointer is pinned where only a VT can break it.** The nested path never composites the
   arrow -- the parent does -- so "the arrow survives a band repainted under it, on both
   buffers" is a test only the VT path can fail. It passes, which retires the cursor as a
   candidate.
4. **The remaining question is stated as a question, with the experiment named.** Nothing in
   this project's software can see what the display controller puts on the screen. The VT path
   is the only one where a dumb buffer is scanned out, the only one where our pixels reach the
   display without another compositor's copy, the only one that flips and waits, and (with the
   nested path) the only one that draws the pointer -- so "nested is clean" bounds the suspect
   to the scanout and says nothing about whether the arithmetic in front of it is right.
   `scripts/drm-demo.sh` runs that scanout with no compositor, no client and no cursor, and
   animates a full-height sweeping band: a band that misaligns across a horizontal line is the
   tear, and a clean run moves the question back into what we paint, where `draw` against `gap`
   decides it.

**Evidence.** 396 frames from the first hover run on `card1`: four invariants at 396/396,
396/396, 396/396 and 394/394; `wait` p5 6.8, median 14.6, p95 16.6, max 17.7 ms; `gap` median
16.7 ms (60 Hz) with 345 of 395 gaps at or under 20 ms; 254 band changes (median 957 px of
change) and 130 whole-window changes, 124 of them over a megapixel. A headless Emacs over the
same code, 2188 frames, showed the client's own answer: one shm buffer for the whole run
(format 0, ARGB8888, stride 3188 -- it never swaps), a 44x34 band for a tool-bar hover and
`26 125 745 711` for a text-area one, so the whole-window repaints in the VT log are the
client's damage and the buffer-identity term damages nothing for Emacs at all. The suite goes
from 492 to **495 tests in nineteen suites** (`./scripts/run-tests.sh`, PASSED): two in
`wayland.test.drm-modeset` for the arrow under a band, one in `wayland.test.tinywl` for the
launched client's environment (it prints `WAYLAND_DISPLAY|XDG_RUNTIME_DIR` and the test reads
it). `./scripts/gate.sh` stays 23 passed, 0 failed, 2 skipped; `./scripts/tinywl-parity.sh`
passes 53 headless and 62 nested checks with descriptors `4 -> 4`; `./scripts/check-loads.sh`
is still pure.

What this does not do: it does not explain the flicker. It shows that the compositor's
bookkeeping, buffer choice, flip targeting and cursor compositing are not it, and it leaves one
measurement unrun -- `scripts/drm-demo.sh` on the real card, which needs the console. The log
still cannot see the screen; a driver that retires a flip event before the display has stopped
reading the old buffer would look exactly like this from inside. The 8-hour soak is still
outstanding, and so is the small-window run that would separate cost from composition.

The lesson: a log that was designed before the explanation was known turned "there is a bug
somewhere in the VT path" into three excluded candidates and one named experiment -- and the
field that would have been easiest to leave out (`cli`, the clients' own answer) is the one that
showed the whole-window repaints were never ours to begin with.

## D68 — The background is a bottom layer, not a first pass

**Date:** 2026-11-28
**Status:** accepted
**Slice:** the VT frame's cost, after D67 explained the flicker as cadence

D67 left the hover flicker explained as cadence: every intermediate state Emacs paints
gets its own frame, and at 60 Hz each is on the glass for 16 ms, which reads as a
highlight moving with the pointer — while at our VT cost of 100-200 ms per whole-window
frame the same states are each held long enough to be read as a flash of lighter lines.
The explanation is only useful if the cost comes down, and the largest single piece of
work in a frame was not drawing anything: it was painting a background under pixels that
the very next composite overwrites.

**Decision.**

1. **Only what is visible gets painted.** `scene-background-region` answers the region
   where the background can actually be seen: the frame's damage minus the union of
   every draw item's *opaque* rectangles.  The background is the bottom layer, so an
   opaque item above it means those pixels are written twice for one result.  The
   compositor paints the background clipped to that region and skips the fill entirely
   when it is empty.
2. **Opaque means what the client said, or what the format says.** An XRGB8888 buffer
   is opaque everywhere by definition; an ARGB8888 buffer hides only what its committed
   opaque region says.  That predicate already existed for occlusion culling
   (`opaque-rects-from-surface`), so the two uses cannot drift apart: one function, both
   the culling and the background.
3. **The saving is recorded, not claimed.** `compositor-background-bounds` is the last
   frame's background region, NIL when nothing was painted — the same kind of evidence
   `compositor-last-damage` is, so a test reads "no background at all" instead of
   believing a comment.
4. **Scratch regions are numbered, and region 0 is the background's.** The clip pass
   reused 0 and 1; it now starts at 1, because the background region is computed and
   painted before any clip is worked out and must not be overwritten while it is being
   used.

**Evidence.** The predicate is measured on a real client before being trusted: a
headless Emacs over this code advertises `((26 31 745 805) (34 23 729 8))` — its whole
window — so a whole-window damage of 2.66 M device pixels at 3840x2160 now costs one
composite instead of a fill and a composite. The suite goes from 495 to **502 tests in
nineteen suites** (`./scripts/run-tests.sh`, PASSED): four in `wayland.test.scene`
(the arithmetic: an opaque rectangle leaves a hole, a half-transparent one does not, a
damage box entirely under an opaque item needs no background, and the whole-output region
is the *device* size — checked on the region's rectangles, because the *bounds* of "the
output minus a window in the middle" are still the output) and three in `wayland.test.drm-modeset` at the pixels: a frame whose damage
is exactly an opaque window paints no background at all, an ARGB window with no opaque
region keeps its background, and a fully transparent hole in an opaque-looking window
still shows the background rather than the frame before it — the control that the
optimisation did not go too far. The cursor is untouched by this and stays unoptimised
on purpose: the arrow is not opaque everywhere (it has transparent pixels), so it hides
nothing; anything else would paint stale corners.

The first version of this slice had the bug the gate caught and no unit test would have:
with no damage the region was built from the scene's *layout* size, so a scale-2 nested
session (a 200x160 target for a 100x80 scene) had three quarters of its buffer filled
with nothing.  The old code filled unclipped, so the scale never had to be thought about;
clipping puts it back, and the fourth test above is that quarter.

What this does not do: it does not make the VT fast, and it does not prove the hover
flicker gone — that needs a run on the VT with `draw=` before and after, which is the
console's business. It also does not touch the second half of the same waste: when
Emacs repaints its whole window, *both* scanout buffers have to composite it (the change
into one, then that buffer's debt into the other), and that is inherent to two buffers
rather than to the background. Phase 5's GBM/EGL scanout is what removes the CPU
compositing entirely.

The lesson: the cheapest pixel is the one nothing will look at. A compositor that knows
which surfaces are opaque can skip a whole-screen write per frame, and the only thing
that made it findable was asking what a frame's work actually was — not what it painted,
but what of it survived the next layer.

## D69 — The renderer is an interface, the GPU is surfaceless, and the driver's libwayland is not ours

**Date:** 2026-11-28
**Status:** accepted
**Slice:** phase 5a — the renderer seam, and an EGL context that draws nothing yet

Phase 4 finished with one exit-gate item open: the 8-hour soak.  It is a measurement
that needs a console for eight hours, and the user chose to open phase 5 instead of
waiting for it, so phase 5 starts with the slice its own plan makes first: the
interface a second renderer plugs into.  Phase 5's build list said "EGL context on
GBM (`EGL_PLATFORM_GBM_KHR`) or surfaceless".  Two measurements in this slice changed
what that sentence can mean, and one of them changed it for good.

**Decision.**

1. **The seam is a renderer object and a target, not a set of free functions.**
   `cf.render` owns `renderer` (a name and a description; a GPU renderer also owns a
   device and a context) and `render-target` (a renderer, a width, a height, a stride
   in device pixels).  Drawing is generic functions on the target --
   `fill-target`, `fill-rect`, `composite-buffer`, `composite-bitmap`,
   `target-set-clip`, `target-clear-clip`, `destroy-target`,
   `target-octets-copy` -- and creation is generic on the renderer:
   `make-render-target` and `make-render-target-over-mapping`.  A renderer that
   keeps device state has somewhere to keep it; a target that borrowed memory still
   knows what it borrowed.
2. **Regions live in the seam.**  A region is pixman's set algebra over rectangles,
   and it is the currency of *where* to draw: the damage a frame owes, the clip an
   item is drawn through, the area an opaque surface hides.  Both renderers consume
   those rectangles, and "the GPU clipped where pixman clipped" is a claim one
   implementation should make possible.  `libpixman` is therefore the seam's
   dependency and its only one: the seam draws nothing.
3. **The reference renderer installs itself.**  The seam cannot instantiate a
   renderer it does not know, so `cf.render.pixman` sets `*reference-renderer*` when
   its file loads, and `make-target` with no renderer named means it.  Every one of
   the four existing target-making sites compiled unchanged, which is how a seam
   should land: the interface is new, the call sites are not.
4. **Surfaceless, and not GBM.**  `make-gles2-renderer` uses
   `EGL_PLATFORM_SURFACELESS_MESA` with `EGL_KHR_no_config_context` and no surface.
   It is not a fallback: it is the measured path, and GBM is not needed at all --
   see the evidence below.  Our scanout buffers are libdrm dumb buffers, and a dumb
   buffer is importable as a dma-buf, so one import mechanism (the one linux-dmabuf
   clients need anyway) serves our buffers and a client's alike.
5. **The purity rule is about our code, and the driver is declared.**  Creating any
   EGL context on this machine makes Mesa dlopen and map `libwayland-client.so`,
   surfaceless included.  D1's rule -- we speak the wire protocol ourselves, no
   libwayland, no libwlroots -- therefore keeps exactly the meaning it was written
   with: *our* code links neither and calls neither.  The checks say so in the only
   way that stays true: `purity-check.sh`'s source scan now skips a line that is
   entirely a comment (prose about libwayland is the point of the rule), the
   binary probe -- what we link -- is the invariant for every image, and the
   live-process probe is a check for the image as built, i.e. before a GPU context
   exists.

**Evidence.**  On this machine (`card1`, amdgpu/renoir, Mesa 26.3.1): a surfaceless
EGL 1.5 display, a GLES 3.2 context, `EGL_EXT_image_dma_buf_import` and
`_modifiers` both advertised, **71 dma-buf formats** with 10 modifiers each for
`XR24` and `AR24`, and a *dumb buffer* -- created on `card1` with no master, exported
with `PRIME_HANDLE_TO_FD` -- imported with `EGL_LINUX_DMA_BUF_EXT` and modifier 0
(linear), attached to a texture and an FBO (complete), cleared green, and read back
**out of the dumb buffer's own mapping** as `0x0000ff00`.  That is the scanout path
phase 5's next slice needs, proven without a screen.  The same probe also settled the
negative: a `GBM_FORMAT_XRGB8888` bo was created and exported too, and the
`EGL_PLATFORM_DEVICE_EXT` route (which names a device) reported **zero** importable
formats where the surfaceless display reported 71, so the simple route is also the
working one here.  Mapping counts: `libwayland` lines in `/proc/self/maps` were **0**
before the first context and **5** after it, with no Wayland call made in between --
the driver's own dependency, not ours.

Gate **clause 26** (`scripts/render-gles2-gate.sh`, `scripts/render-gles2-gate.lisp`)
checks it: the image maps no libwayland before a context, a context opens, it is
GLES, both import extensions are offered, the driver lists formats, `XRGB8888` and
`ARGB8888` are importable (every `wl_shm` buffer we serve, and a fallback's),
`check-gles2-renderer` answers yes, a *second* context can be opened after the first
was closed, closing twice is quiet, and the driver's libwayland appears only once a
context exists -- **12 checks**, passing here.  A machine with no libEGL or no usable
driver answers 77 and the clause skips, because a GPU is what phase 5 adds and not
what the framework requires: libEGL is loaded on demand, which is why
`check-loads.sh` still reports `purity: no libwayland or libwlroots in the image` and
`loaded cl-coppice`.  The suite goes from 502 to **506 tests in nineteen suites**
(`./scripts/run-tests.sh`, PASSED): four in `wayland.test.render` that make the seam
an interface rather than a rename -- the default target comes from the reference
renderer and knows its own geometry; a **second renderer defined in the test**, with
nothing imported from the pixman one, has every drawing call reach its own method in
order; a target over someone else's memory keeps the stride it was given and says
which renderer made it; and the geometry both renderers share (`buffer-display-size`,
`transform-matrix`) is answered by the seam.  The gate is **24 passed, 0 failed, 2
skipped** (clause 22 has no vkms, clause 25's seat is another compositor's), parity is
unchanged at headless **53** and nested **62** with descriptors `4 -> 4`, and the
pixman path draws exactly what it drew before: the reference renderer's pixels are
the same pixels, which is what "no behaviour change" has to mean for a refactor.

What this does not do: it does not draw anything with the GPU.  There is no GL target
yet, no texture upload from `wl_shm`, no `linux-dmabuf` protocol, no GBM scanout and
no atomic KMS; `make-render-target` on a `gles2-renderer` has no method, and that is
the next slice's first line.  It does not measure frame times, and it does not touch
the 4K compositing cost D68 left unmeasured.  Nor does it prove the two renderers
agree about a pixel: the seam exists so that claim can be made later and be one
comparison rather than a review.

The lesson: **the second implementation decides where the seam is, so give it
somewhere to be wrong.**  Every question this slice had to answer -- is a region the
renderer's or the seam's, does a target own its renderer, is GBM worth a dependency --
was answered by making the GPU renderer's *first five minutes* real and watching what
it needed.  A context that draws nothing is still a measurement, and it was the two
measurements that cost nothing (a dumb buffer through a dma-buf import, and where
libwayland comes from) that decided the architecture.

## D70 — The GPU draws the same frame, and the comparison is the interface's proof

**Date:** 2026-11-28
**Status:** accepted
**Slice:** phase 5b — the GLES2 renderer's drawing half

5a gave the renderer interface a second implementation that could be opened and asked
questions.  This slice makes it draw: a target is a framebuffer object with an RGBA8
texture, a client's `wl_shm` buffer becomes a texture, a solid rectangle is a quad or
a scissored clear, the cursor's bitmap is a texture with alpha, and the eight buffer
transforms are the seam's own matrix table turned into texture coordinates.  Nothing
above the interface changed except that a compositor now has a renderer.

**Decision.**

1. **A compositor has a renderer, and every target it makes comes from it.** The
   headless backend's compositor gained a `renderer` slot, defaulting to the
   reference renderer, so a phase-4 session is unchanged and a GPU session passes its
   own.  There is one place that answers `which renderer is this session's`, and it is
   the same place that makes the target -- a session cannot end up with a target from
   one renderer and a frame drawn by another.
2. **The comparison is the acceptance test, and it is exact.** A client's buffer at
   five different geometries and a scene with an opaque stack, a translucent veil and
   the software cursor are drawn twice, by both renderers, and the bytes compared with
   no tolerance: six cases, six identical frames.  A tolerance is a decision for
   whoever finds the first case that needs one -- `differs by one LSB on a blended
   edge` should be argued from evidence, not granted in advance -- so the gate prints
   the first differing byte, that pixel's two words and the neighbourhood when it
   fails.
3. **The GLES2 entry points come from libGLESv2, the EGL extensions from
   `eglGetProcAddress`.**  Both work with Mesa, and 40 hand-fetched pointers through
   `foreign-funcall-pointer` would be 40 chances to get a signature wrong.  The EGL
   extensions are not exported by any library, which is why those still go through
   `eglGetProcAddress`; the GL functions are what the ES library exists for.
4. **XRGB8888 is uploaded as RGBA and its alpha is forced in the shader** (a uniform
   flag), because GLES2 has no `UNPACK_ROW_LENGTH`: the stride is four bytes whatever
   the format byte says, so the fourth channel is read and then discarded rather than
   trusted.  ARGB8888 keeps its premultiplied alpha, and blending is
   `ONE, ONE-MINUS-SRC-ALPHA` on both paths, which is what premultiplied means.
5. **The clip is copied, and drawing is one quad per scissor rectangle.**  pixman
   copies a clip region into the image and the seam promises that a renderer copies;
   GL's scissor is one rectangle, so a clip that is not one rectangle becomes one draw
   per rectangle -- which a compositor wants anyway, because those rectangles are
   damage boxes.

**Evidence.**  `scripts/render-equivalence.sh` and `scripts/render-equivalence.lisp`
are gate clause 27, and they pass here: a real libwayland client's 64x32 buffer drawn
by the GPU equals pixman's frame byte for byte at 1:1 (160,000 bytes), magnified on a
scale-2 output (640,000), at buffer scale 2 on a scale-2 output (640,000), through
transform 90 (160,000) and transform 180 (160,000); and the scene -- an opaque stack,
a translucent veil, and the software cursor at (33,22) -- is 43,200 bytes, all equal.
A before/after of one of them: the same four-quadrant buffer's device pixels came out
`#xFFFF0000`/`#xFF00FF00`/`#xFF0000FF`/`#xFFFFFFFF` in both, and the veil case (a 50%
grey over green, then a premultiplied blend) matched with **zero** differing bytes
where rounding was most likely to show.  The unit suite grows from 506 to **510 tests
in nineteen suites** (`./scripts/run-tests.sh`, PASSED): four pure-geometry tests that
need no GPU -- clip-space corners with y up, texture coordinates through the seam's
transform table for four of the eight transforms, a clip region into bottom-up scissor
rectangles with the outside ones dropped, and a readback that must be reversed and
byte-swapped to mean what a pixman target's octets mean (the one place where a wrong
answer silently mirrors an image).  The gate is **25 passed, 0 failed, 2 skipped** (clause 22 has no
vkms; clause 25's seat belongs to another compositor); parity is unchanged at headless
**53** and nested **62** with descriptors `4 -> 4`; `check-loads.sh` still reports the
image pure, because libEGL and libGLESv2 are loaded on demand and nothing in the build
maps libwayland.

Recompiling the whole tree for this slice also found three docstrings split by an
unescaped quote -- `client-reported-damage` and `drm-await-flip` (both from the
frame-log slices) and a helper in the modeset suite -- where the prose after the
quote was being read as code: harmless
at runtime on SBCL, but it truncates `documentation` and fills the build with
`undefined variable` warnings whose names are English words.  Fixed with the
project's own substitute (`` `…' ``), and the whole tree now compiles without a single
such warning.

What this does not do: it does not put GL on the screen.  The target is a framebuffer
object with its own texture, not a target over a dma-buf, so the scanout path is still
pixman's; `linux-dmabuf` does not exist yet, so a GPU client still falls back to
`wl_shm`; and the texture is uploaded per draw rather than cached per buffer, which is
the next slice's obvious optimisation (a frame with ten windows uploads ten times).
It measures no frame time, so nothing here says the GPU is faster -- only that it is
the same picture.

The lesson: **an interface is proven by a comparison, not by a second implementation
compiling.**  Every cheap-looking difference between the two renderers that had to be
made explicit -- y up versus y down, row order in a readback, R and B swapped in a
premultiplied word, the clip copied rather than referenced, an undefined X byte
discarded by a shader instead of trusted -- was a place where a mirror image, a blue
face or a stale corner would have shipped silently.  Six byte-identical frames are
worth more than six days of review.

## D71 — The scanout buffer is the render target, and a target knows which way up it is

**Date:** 2026-11-28
**Status:** accepted
**Slice:** phase 5c — the GPU draws into the buffer the CRTC scans

5b made the GPU draw a frame that equals pixman's, into a texture of its own.  This
slice removes the last copy: the scanout buffer this stack already flips -- a libdrm
dumb buffer -- is exported as a dma-buf and imported as the GL render target, so the
GPU draws straight into the memory the display reads.  `cl-tinywl --drm --gl` is the
same session as before with the compositing moved to the GPU.

**Decision.**

1. **Export once, import once, per buffer.**  `drm-export-dmabuf` asks libdrm for a
   descriptor and the buffer remembers it (`dumb-buffer-dmabuf-fd`); the VT output
   keeps one target per scanout buffer, made the first time that buffer is drawn into
   and destroyed when the output is disabled.  Reopening a descriptor per frame would
   leak one per frame, and rebuilding an EGLImage per frame would be the copy this
   slice exists to remove.
2. **The descriptor is closed where the memory is released.**  `drm-destroy-dumb`
   drops the framebuffer, closes the dma-buf, unmaps and releases the handle, in that
   order: a descriptor left open is a GEM object the driver cannot free, which is the
   kind of leak that only shows up as memory that never comes back.
3. **A target knows whether clip-space +1 is its top or its bottom.**  This is the one
   thing this slice could not have guessed.  A framebuffer object the renderer owns is
   read back with `glReadPixels`, which hands back the *bottom* row first, and the
   readback reverses it -- so clip +1 must be the frame's top.  A target over a dma-buf
   is read by the CRTC as memory, whose first row is the frame's top and which GL calls
   `window y = 0` -- so clip -1 must be its top.  The target records which
   (`target-flip-y`), the quad positions and the scissor rectangles both follow it, and
   the scanout clause is what found it: with the wrong flag every frame was correct and
   upside down.
4. **A GPU frame is finished before it is flipped.**  `cf.render` gained
   `flush-target`: nothing for pixman (the pixels are memory), `glFinish` for the GPU.
   `glFlush` is enough for another GL reader and not enough for a display engine, and
   until phase 7 gives us explicit sync there is no cheaper honest answer.  The VT
   presenter calls it before `PAGE_FLIP`, so "the frame is in memory" is true when the
   flip is queued.
5. **The comparison of a scanout frame is of RGB.**  A dumb buffer is XRGB8888: the
   fourth byte is padding, pixman's ARGB target writes 255 there, the GPU's XRGB import
   leaves it undefined, and the CRTC ignores it.  A gate that compared it would fail
   for a reason no screen can see.

**Evidence.**  Gate **clause 28** (`scripts/render-scanout-gate.sh`,
`scripts/render-scanout-gate.lisp`) passes here: a card is opened without master, two
120x90 dumb buffers are created and mapped, one is exported (`fd 9`, and exporting
twice gives the same descriptor rather than a leak), the descriptor imports as a
`gles2-target`, and the same scene -- background, two rectangles and a 50% veil, drawn
through `cf.render` -- renders **11520 pixels all equal in RGB** to the reference
renderer's frame in the identical buffer, with the geometry checked through the
mapping's own words.  That is the whole scanout claim without a screen.  The suite goes
from 510 to **512 tests in nineteen suites** (`./scripts/run-tests.sh`, PASSED): one for
the two orientations (quad positions and scissor rectangles, both ways up) and one for
the dumb buffer's fourcc, which is a property of the kernel's interface rather than a
guess about a driver.  The gate is **26 passed, 0 failed, 2 skipped**; parity is
unchanged at headless **53** and nested **62** with descriptors `4 -> 4`; `check-loads.sh`
reports the image pure.  A headless tinywl with `--gl` renders and reads back through
`frame-pixel`, which is how the GPU path is exercised with no screen at all.

What this does not do: it has not been seen on a screen.  The console command is
`./scripts/tinywl.sh --drm --card /dev/dri/card1 --gl --launch weston-simple-shm`, and
until somebody runs it on VT 2 this slice has a frame that is provably the right frame
in the buffer the CRTC reads and no evidence that the CRTC shows it.  It also does not
cache textures per buffer (every client draw still uploads), does not add
`linux-dmabuf`, and does not touch KMS: the flip is still a legacy `PAGE_FLIP` with
two dumb buffers, and planes, atomic commits and direct scanout are untouched.  Nor is
it measured: no frame time, no CPU time, no comparison against pixman's cost at 4K.

The lesson: **the buffer a display reads does not agree with the buffer a renderer
reads, and only the display gets the last word.**  Every earlier slice compared frames
that the renderer itself read back, where a vertical flip cancels; the first target
whose pixels went somewhere else made the hidden convention visible, and it did so as a
picture that looked *plausible* -- a veil where a rectangle should be -- which is
exactly the kind of bug a review reads past and a byte comparison does not.

## D72 — linux-dmabuf is a capability the renderer grants, not a global we always offer

**Date:** 2026-11-28
**Status:** accepted (the bindings are in; the server side is the next slice)
**Slice:** phase 5d — GPU clients

Phase 5's remaining exit-gate item is a client that hands us dma-bufs instead of
`wl_shm`: GTK 4.16's GSK defaults to Vulkan on Wayland, Qt 6 renders through QRhi, and
`vkcube` is a Vulkan client -- none of them ever asks a compositor for EGL, and all of
them ask for `zwp_linux_dmabuf_v1`.  Until it exists they fall back to `wl_shm`, which
phase 4 serves, and that fallback is why nothing has broken.

**Decision.**

1. **Advertise the global only when the renderer can import.**  A `zwp_linux_dmabuf_v1`
   global is a promise that `create_params` will produce a buffer the compositor can
   draw; a pixman session cannot import one, so it must not offer the interface at all.
   This is D69's framing made operational: the capability is the renderer's
   (`check-gles2-renderer`, the driver's format/modifier list), and the protocol half
   asks it rather than assuming it.
2. **The format and modifier feedback is the driver's own answer**, not a table we
   curate: `eglQueryDmaBufFormatsEXT` and `eglQueryDmaBufModifiersEXT` (5a) are what
   the client is told, so "we said we could import it" and "we can import it" cannot
   drift.  A format with no importable modifier is offered with none, which is a
   different statement from not offering the format.
3. **The XML's error codes are the validation checklist.**  `zwp_linux_buffer_params_v1`
   declares `already_used`, `plane_idx`, `plane_set`, `incomplete`, `invalid_format`,
   `invalid_dimensions`, `out_of_bounds` and `invalid_wl_buffer`; each is a check the
   server has to make before a texture exists, and each is a condition a malicious
   client can otherwise turn into a read of memory it does not own.
4. **Multi-plane formats wait for a shader.**  A single-plane 32-bit buffer imports as
   one EGLImage and is drawn with the texture program 5b already has; a YUV buffer
   needs one EGLImage per plane and a conversion shader, so those formats are simply
   not advertised yet.  Refusing to offer what we cannot draw is the same rule as (1),
   one level down.

**Evidence.**  The bindings are generated and compile: `cl-wayland-protocols.asd` now
declares `linux-dmabuf-v1` as a `:wayland-protocol` component, and the generated file
exports `zwp-linux-dmabuf-v1.{create-params,format,modifier,...}`,
`zwp-linux-buffer-params-v1.{add,create,create-immed,set-sampling-device,created,failed}`
with the XML's error enums, plus the feedback interfaces.  `cl-wayland-client` already
marshals an `:fd` argument (`wl_shm.create_pool` passes one), so the self-test client
this slice needs can be Lisp rather than C.  `./scripts/run-tests.sh`: 19 suites, 512
tests, 0 failed; no global is added yet, so every client still falls back to `wl_shm`
exactly as before.

What is not built yet, in the order it has to be: a `dmabuf-buffer` type in `cf.render`
(planes, fourcc, modifier, one imported texture per renderer) so a client buffer is
imported once rather than per frame; `cf.dmabuf` (the global, the params state machine,
the `wl_buffer` resources, the feedback objects); the GL `composite-buffer` method for
that buffer type and `buffer-drawable-p` learning the difference; and a self-test client
with gate clause 29 -- a client hands us a linear buffer, we draw it, and the frame
matches what the client wrote.

The lesson: a protocol that transfers GPU memory is a *capability negotiation*, not an
interface version.  The right question was never "which version does the client speak"
but "can this session draw what the client is about to hand over" -- and the answer is
one function the renderer already had to answer for its own scanout.

## D73 — Only visible change is damage, and a buffer's debt is not a reason to re-sample a client

**Date:** 2026-11-28
**Status:** accepted (the visible-damage half is in; the copy half is the next slice)
**Slice:** the periodic flash on the GPU VT session

The user ran the GPU path twice: Emacs alone, and then an animating `weston-simple-shm`
with a terminal and Emacs on top.  Emacs flashed occasionally in the second and never in
the first.  Two frame logs with the area fields (`/tmp/frames2.log`, 1328 frames;
`/tmp/frames3.log`, 2771) made the difference visible: with Emacs alone the clients'
damage was empty in 835 frames and Emacs's pixels were only ever sampled where Emacs
itself had just committed them; with an animation underneath, **220 frames** in
frames3 painted a whole 806x563 window while the only client change was a 216x216 box
under it, and 17 frames presented with nothing changed at all.

**Decision.**

1. **A client's damage counts only where it can be seen.**  `scene-damage-between`
   intersects each item's own damage with what nothing opaque above it covers -- the same
   subtraction that decides the item's clip, done in the same back-to-front order --
   before that damage becomes the frame's change.  An animation under an opaque window
   then produces *no* change, therefore no debt for the other scanout buffer, therefore
   no frame: the compositor stops flipping sixty times a second to paint pixels nobody
   can see.
2. **Geometry damage is still not culled.**  A rectangle that is painted where it cannot
   be seen costs a composite and is never wrong; culling it is an optimisation with its
   own failure modes (a move that uncovers), and this slice is about correctness.  A
   stacking change is `:FULL` before any of this runs, so order changes never reach the
   culled path.
3. **A buffer's debt should be copied, not recomposed -- and that is the next slice.**
   With two scanout buffers, each buffer repaints what it missed by re-compositing the
   windows from their *live* client buffers.  A window above another client's animation
   is therefore re-sampled at the animation's rate, and Emacs paints in place in a single
   shm buffer (measured earlier: one buffer for 2188 frames), so a sample can catch
   pixels it has not committed: a flash of the window above, one refresh long.  Once (1)
   is in place that repair no longer happens for *invisible* changes, but it still
   happens for visible ones that overlap another window, and the fully correct fix is to
   repair the missed pixels by **copying them from the other scanout buffer** -- which
   holds exactly the frame this one missed, and holds pixels that were, by definition,
   committed.  It is a blit rather than a composite, so it is also cheaper.  That needs a
   copy primitive in the seam and a preparer that says which part of the damage is a
   debt; it is recorded here so the design is not rediscovered.

**Evidence.**  Two new unit tests in `wayland.test.render` state the rule directly: a
fully occluded client change produces **no** frame damage, and a half-occluded one
produces exactly the visible half (`(20 10 10 20)` for an animation at x 10..30 with the
top window covering 0..20).  The suite goes from 513 to **515 tests in nineteen suites**
(`./scripts/run-tests.sh`, PASSED) -- including the older invariants that would catch
over-culling: an opaque window uncovering what it hid still repaints, a moved node still
damages both places, and an incremental frame still equals a full repaint pixel for
pixel (clause 19's scene half).  The gate is **26 passed, 0 failed, 2 skipped**; parity is
unchanged at headless **53** and nested **62** with descriptors `4 -> 4`.  What the fix
should look like in the log: with an animation under a static window, `chg=empty
cli=…` (the animation's own damage is still reported by the client, and now contributes
nothing), `req=empty`, and **no line at all** -- a frame log that stops growing is the
fix's signature.

What this does not do: it has not been confirmed on the screen yet (the confirming run is
`frames4.log` with the same two windows), it does not implement the copy half of (3), and
it does not measure what the culling saves in `draw=` -- the prediction is that frames3's
220 whole-window repairs disappear entirely.

The lesson: **damage is a statement about what a person can see, not about what a client
did.**  Every earlier slice computed damage from client reports and item geometry, and
was right because one window filled the screen; the first session with an animation
*underneath* something turned the difference into a visible defect -- and the log could
only show it once it reported areas instead of bounds.

## D74 — A buffer's debt is copied from the other scanout buffer, not re-composited

**Date:** 2026-11-28
**Status:** accepted (confirmed on the screen: `frames5.log`)
**Slice:** D73's second half — the periodic flash's other half

D73 stopped *invisible* client change from becoming a frame's change, and predicted the
confirming run would show no line at all while an animation was covered.  The user ran it
(`/tmp/frames4.log`, 155 s, 9278 frames, the build at `3747bf6`) and reported a flash
during startup and resizing, then none -- and then, after closing and restarting Emacs,
"occasional flashes well after start up, looking like the original problem".  The log says
exactly what D73 said was still there: whole-window change from the compositor's inference
happened in four clusters, all at window-map moments, so D73's half held; but the *debt*
was still repaired by re-compositing.  In the second Emacs session (27 s) Emacs committed
its whole 3005x1659 window 18 times and the compositor re-sampled that window from Emacs'
live shm buffer **75 times** -- 47 of them after the restart burst -- against 15 in the
first session's idle 30 s.  Emacs paints in place in a single buffer, so a sample taken
between two of its paints is a half-painted window on screen for one refresh.

**Decision.**

1. **The other scanout buffer holds the frame this one missed, and it is copied.**  Two
   buffers alternate, so when buffer B is about to be drawn, buffer A holds frame N-1: the
   exact frame B lacks, with pixels that were committed when they were painted.  B's debt
   is therefore repaired by a **copy** from A, not by compositing the windows again -- so
   the repair reads no client buffer at all.  With D73 in place this closes the class for
   opaque stacks: a frame's damage never includes a region a window covers, so a client is
   sampled only just after its own commit, which is the one moment its pixels are
   guaranteed to be settled.
2. **The copy is a seam primitive, because both renderers must do it.**  `copy-target-region`
   takes a region of one target to the same place in another, as SRC, not OVER.  pixman
   composites with `pixman_image_composite32` and `PIXMAN_OP_SRC`; GLES2 has no
   `glBlitFramebuffer` (it is GLES3) and needs none -- the renderer already draws a texture
   into a rectangle, and the copy is that draw with the quad built the other way up
   (`:flip-y nil`, texture coordinates 0..1), so destination row *R* samples source row *R*.
   That is not a style choice: a *target's* row 0 is not a *buffer's* row 0 (an owned
   target's row 0 is the frame's bottom, a dma-buf target's is its top, D71), and reusing
   the buffer path draws the copy upside down -- measured, see the Evidence.  A pair that
   disagrees about `target-flip-y` answers NIL and the caller paints instead.
3. **It is offered only when it is certainly right.**  The copy happens when the other
   buffer's recorded frame is exactly the frame being drawn minus one and its target still
   exists.  Both are false on the first frame, after a disable, and whenever a frame was
   skipped; then the backend returns NIL and the compositor paints, which is slower and
   always correct.  A debt of `:full` is copied whole, because the whole of a one-frame-old
   buffer *is* the frame.
4. **The preparer answers three values and the log gains `cpy=`.**  The frame preparer now
   returns the target, what must still be painted (the debt minus what was copied), and
   what it copied.  The compositor keeps that third fact as `COMPOSITOR-FRAME-COPY` -- a
   frame can change nothing, paint nothing, and still have copied a frame's worth of
   pixels, and it must still be presented -- and the frame line prints `cpy=<area>/<rects>`
   beside `px=`, so the next console run can show a repair that read no client.

**Evidence.**  `copy-target-region` is implemented and pinned in both renderers.  A new
unit test copies two regions between pixman targets and asserts the pixels inside are the
source's and the pixels beside them are not (SRC, not OVER), and the recording renderer
gains the method so "every drawing call reaches the renderer's own method" still holds
across the seam.  Clause 27 gains a seventh case: a frame repaired by a copy with a
translucent veil painted over the copied pixels, compared against the same frame painted
whole -- **9 checks, 0 failed**, on both renderers and against each other.  That case caught
the orientation bug: reusing `draw-texture` gave `3408 of 43200 bytes differ`, first at
pixel 968 — the top-left corner of the green rectangle reading background — which is a
vertical flip and is now `:flip-y nil` with a comment saying why.  Clause 28 gains the
imported pair ("one scanout target copies into another", and the copy is
**11520 pixels equal** in the mapping): **8 checks, 0 failed**.  The VT path's own tests
changed contract where the old ones asserted the *paint*: the second frame no longer paints
the fresh buffer but copies it, and the test now compares **every pixel** of the copy
against the buffer it came from rather than counting frames; a second test takes a debt that
is a region (the pointer band) and asserts the next frame copies exactly that band, paints
nothing, and lands the same pixels.  Suite **515 -> 518 tests in nineteen suites**, gate
**26 passed, 0 failed, 2 skipped**, parity unchanged at headless **53** and nested **62**
with descriptors `4 -> 4`, `loaded cl-coppice`, purity clean.

**Confirmed on the screen.**  The user ran the GPU path on VT 2 with an animating
`weston-simple-shm`, a terminal and Emacs, and reported "looks much better";
`/tmp/frames5.log` (6676 frames, 112 s) says what changed.  Frames that *painted* a whole
window while the client changed only the 216x216 box fell from **449** in frames4 (2.9/s)
to **116** (1.0/s), and all 116 are in **two clusters** -- `t=21.6..22.8` and
`68.4..69.9`, a window being dragged and resized, where the frame's change really is the
whole window and geometry damage is not culled by design.  Nothing periodic is left.
**670** frames copied a whole window instead of re-compositing it.  The invariants hold
**6676/6676** (flip user-data matched, `front` after = the buffer drawn), no frame was
presented with `chg=empty` and `req=empty`, and `wait` p50 is 14.8 ms with `gap` p50 16.7
-- the vblank arithmetic is untouched.  The log also shows the cost this slice did not
optimise: **3426 frames (51%) have `px=46656/1 cpy=46656/1`**, the animation's own box
copied and then painted, because the debt is the previous frame's change and the change is
the same box.  That is one small quad and it does not appear in `draw=` at all (the copy
runs in the preparer, before the timer starts), which is itself worth knowing: `draw=` no
longer measures all of a frame's GPU work.  The fix is an ordering change -- copy
`debt \ change`, once the change is known -- and is the next slice.

What this does not do: a *translucent* window above another client's visible change
is still re-sampled, because its change is visible and it must be composited from
something -- the general answer is the per-buffer texture cache, which snapshots a
buffer at commit; the copy is one draw per rectangle rather than a scissored blit; and
the copy is **unconditional**, so on the steady animation the frame both copies and
paints the same box, which is 51% of frames5's lines (see the confirming run above).

The lesson: **a repair must not read the thing it is repairing *from*.**  D73 removed the
reason to re-sample a window for an invisible change; the remaining reason was the
compositor's own bookkeeping, and the buffer next door already held the answer.

## D75 — The repair is the debt minus what the frame will paint

**Date:** 2026-11-28
**Status:** accepted (confirmed on the screen: `frames6.log`)
**Slice:** D74's follow-up, from the confirming run's log

D74 repaired a buffer's debt by copying it out of the other scanout buffer, and the
confirming run showed that this is what stopped the flash.  Its log also showed what the
repair cost: **3426 of frames5's 6676 lines (51%) read `px=46656/1 cpy=46656/1`**.  The
debt is the previous frame's change; on a steady animation the change is the *same* box;
so every frame copied a box and then painted the same box over it.  On a 216x216
animation that is one small quad, but the same rule would copy a whole window on any frame
whose change covers what it owes, and it made the log harder to read than the fix deserves.

**Decision.**

1. **What is copied is what the paint will not cover.**  The repair is `debt \ change`,
   and when the change covers the debt there is no repair at all -- not an empty copy, no
   draw.  This is why the copy cannot happen in the frame *preparer* any more: the
   preparer chooses the buffer and knows the debt, but the change is computed after it,
   from the scene.  The two facts are asked for in one place instead.
2. **The repairer is a third hook, called by `frame-damage`.**  A backend may supply
   `compositor-frame-repairer`, called with the target and the frame's change after the
   change is known and before anything is drawn.  Its answer is **all or nothing**: a
   region means the whole remaining debt was repaired by copying it, NIL means it was not
   offered and the debt is painted as it always was.  All-or-nothing is not a shortcut --
   it is what makes the fallback correct, see the Evidence.
3. **The VT backend installs all three hooks with one call.**  `install-vt-frame-hooks`
   sets the preparer, the presenter and the repairer together, because a compositor given
   two of the three still draws correct frames: it paints the debt instead of copying it.
   The failure mode is silence, so it is made impossible to reach by adding the halves one
   at a time.

**Evidence.**  `vt-frame-repair-region` is a pure function and is tested as one: a 10x10
debt with a 10x5 change leaves the lower 50 pixels (`(0 5 10 5)`), a debt the frame paints
whole leaves nothing, a full frame leaves nothing, an untrustworthy 40x30 buffer leaves the
whole target minus the paint (1100 pixels), and no debt leaves nothing.  The second test
goes through the real hooks: move the pointer to (50,40), draw, then move it back to where
it started, so that this frame's change is exactly the previous frame's -- the debt -- and
assert that the frame paints that band and `compositor-frame-copy` is NIL.  That is the
51% case, as a unit test.  Suite **518 -> 520 tests in nineteen suites**; gate **26
passed, 0 failed, 2 skipped**; parity headless **53**, nested **62**, descriptors `4 -> 4`;
clause 27 **9 checks** and clause 28 **8 checks**, both unchanged and both still exact;
`loaded cl-coppice`, purity clean.

The bug this slice was told about by an older test, which is the reason to record it: the
first wiring let the *preparer* skip copying when it could not offer one, and the compositor
paint only the change -- so the existing resume test failed with
`(EQ :FULL (OUTPUT-DAMAGE-BOUNDS COMPOSITOR))` returning NIL.  A resume forgets the frame
history because the pixels may not have survived the sleep; the copy declines (the other
buffer is not one frame old); and the frame was then going to paint nothing at all, leaving
whatever was in the buffer on the screen.  Handling the repair where the debt *and* the
change are both known, with an all-or-nothing answer and the old `:FULL` fallback intact,
makes that case what it was: a full repaint.

**Confirmed on the screen.**  The user ran the GPU path on VT 2 again and reported "even
better".  `/tmp/frames6.log` (5464 frames, 92 s) says the rule holds without an exception:

- **Zero frames copied more than their own debt**, and **zero copied with no debt at all**
  -- the subtraction never invents work.  The check that matters is the strongest form:
  of the **2124** frames whose debt *box* equals the change box, **2124 copied nothing**.
- **2250 frames had a debt and copied nothing**, because that frame's own paint covered it:
  the 51% of frames5 that were `px=46656/1 cpy=46656/1` are now `px=46656/1 cpy=empty`.
- Whole-window paints while the client changed only the 216x216 box fell again, **116 ->
  70**, and all 70 are in **one** cluster (`t=19.4..20.7`) -- a window being dragged.
  frames4, before D74, had 449 of them spread through the session.
- 966 frames copied a whole window -- Emacs' whole-window commits repaid by a blit, each
  one a frame that D74's predecessor would have re-composited from Emacs' live buffer.
- The invariants hold **5464/5464** (flip user-data matched, `front` after = the buffer
  drawn), and the animation-only frames -- `px=46656/1` in a 216x216 box -- draw at p50
  **0.10 ms**, p90 0.30, worst 0.9.  The run's slowest frame is 12.5 ms and it is a single
  2.5M-pixel window paint during a drag, with `cpy=empty`: not the repair.

What this does not do: the copy is still outside `draw=` (it happens with the damage
computation, before the timer starts), so the frame log's `draw=` still does not measure all
of a frame's GPU work; it is still one draw per rectangle rather than a scissored blit; and
the translucent-window case is still re-sampled (the per-buffer texture cache is the general
answer).

The lesson: **two facts about a frame's pixels belong in one place.**  "What changed" is
computed from the scene, "what this buffer missed" is recorded by the backend, and a rule
that needs both had been split across two calls -- which is how a correct copy became an
unnecessary one.

## D76 — A client's pixels go to the GPU in their own byte order, and a gate that cannot fail

**Date:** 2026-11-28
**Status:** accepted (confirmed on the screen and the device: colours and wheel)
**Slice:** three reports from a real session: the wheel scrolls backwards, "the colours of
emacs look wrong — they are not even close", and no way to photograph the screen

**Decision.**

1. **Natural scrolling is enabled only where the device has gestures.**  `configure-device`
   applied libinput's natural-scrolling setting to *every* device that has the setting,
   which is libinput's opposite default and was recorded here as a deliberate choice.
   libinput applies natural scrolling to wheel events too, so a mouse wheel under
   `cl-tinywl` scrolled backwards against Umbriel (wlroots, libinput's default off) and
   against every other compositor on the machine.  `LIBINPUT_DEVICE_CAP_GESTURE` is a
   touchpad — the finger is on the surface and the content moving with it is what people
   expect — and a mouse does not have it, so a wheel keeps libinput's default.  Taps are
   unchanged.  `:gesture` is now part of a device's recorded capabilities, so the input gate
   can say which decision each device got.
2. **A client's bytes are uploaded in the order they are in.**  A wl_shm ARGB8888 or
   XRGB8888 pixel is a little-endian `0xAARRGGBB` word, so **its first byte in memory is
   blue**; `upload-scratch` uploaded it as `GL_RGBA`, putting that blue in the red channel.
   Every frame this compositor has ever drawn from a client buffer — or from a bitmap, the
   cursor included — went to the screen with **red and blue exchanged**.  The measured
   proof is the user's own two screenshots: Umbriel's Emacs background is `#282c34` and
   tinywl's was `#342c28`, the same colour with the red and blue bytes swapped, and the text
   `#f6f5f4` against `#f4f5f6`.  The upload is now `GL_BGRA`
   (`GL_EXT_texture_format_BGRA8888`, or GLES3 where it is core), and `make-gles2-renderer`
   **refuses to be created** without one of the two: a driver that cannot take a client's
   byte order would draw every frame with the wrong colours, and nothing in a frame says so.
3. **A session takes its own screenshots**, because a pixel difference needs a file from
   both sides.  `Print` is bound to `write-screenshot`, which writes the frame to
   `$XDG_CACHE_HOME/cl-coppice/screenshot-<time>-<frame>.png`.  Not a shortcut around
   screencopy (phase 6): a VT session's render target *is* the scanout buffer (D71), so the
   pixels the CRTC reads are in this process and asking for them is a function call.
4. **The readback learns which way up a target is.**  Taking a screenshot exposed
   `target-octets-copy` turning the rows over unconditionally: true of a target the renderer
   reads back (`target-flip-y`), false of a dma-buf target, whose memory is top-down for the
   CRTC.  Every screenshot of a scanout session would have been upside down and nothing else
   would have noticed.  `rgba-bytes-to-argb` takes `:bottom-up-p`.

**Evidence — and a gate that was comparing nothing.**  The colour bug survived four slices
because **clause 27's five client cases never had a client in them**.  `run-client` ran the
scale client to completion and the frame was rendered afterwards, so each case compared a
frame containing no client against another frame containing no client: measured with a
throwaway probe, **40,000 pixels of pure black against 40,000 pixels of pure black**, and
160,000 for the magnified case.  D70's headline — "a real client's buffer at five
geometries, six cases, six identical frames" — was six identical *empty* frames for five of
the six.  The only case with content was the scene (rectangles, a veil, the cursor), and its
cursor is white on black, which is symmetric under a red/blue swap.

Clause 27 now starts the client, pumps until its buffer is mapped, renders *then*, and lets
the client exit; and every client case first asserts that **the client's red and blue are
in the frame** (512 px each at 1:1, 2048 magnified), so a blank comparison cannot pass
again.  Clause 27 goes from 9 to **14 checks**.  With the old `GL_RGBA` upload restored,
the repaired gate fails all five cases — `first at byte 0: pixman #xFFFF0000, gl
#xFF0000FF`, 2048 of 160,000 bytes differing — and with the fix they are identical again.
Clause 28 gains the same question on the *scanout* side, where no client is needed: a
premultiplied ARGB bitmap drawn through both renderers into two dumb buffers, compared over
64x64, plus "the client's red is red where the CRTC reads it" (`#xFF0000`) and its blue is
blue (`#x0000FF`), and the readback-is-the-mapping check; **12 checks**.  Clause 26 gains
"the driver takes a client's pixel order", **13 checks**.  Suite **520 -> 521 tests in
nineteen suites** (the screenshot's own test: a frame, a temporary cache directory, a file
that begins with the PNG signature); gate **26 passed, 0 failed, 2 skipped**; parity
headless **53**, nested **62**, descriptors `4 -> 4`; `loaded cl-coppice`, purity clean.

**Confirmed.**  The user re-ran the GPU path on VT 2 and reported "the colors are fixed, as
well as the wheel behavior" — so the byte order reaches the screen as red-is-red, and a
mouse wheel turns the way it turns under Umbriel.  A second screenshot was not needed: the
first pair was the evidence for the defect, and the fix is measured where it matters, in the
scanout mapping and the gate (`#xFF0000` reads red, `#x0000FF` reads blue).

What this does not do: every draw still uploads its source (the per-buffer texture cache is
the phase-5 item that ends that), and a client buffer whose stride is wider than its width
still cannot be uploaded correctly, because GLES2 has no `GL_UNPACK_ROW_LENGTH` — no client
seen so far pads, but a gate does not exist for it either.

The lesson: **a fixture that cannot fail is not evidence.**  The renderer's channel order
was wrong from the first GPU frame, and the gate that was built to prove the GPU frame right
was comparing two empty screens — so the strongest evidence in the project pointed the wrong
way for four slices, and the thing that found the bug was a person saying "the colours look
wrong", and the thing that proved it was two screenshots.

## D77 — linux-dmabuf's server half: the global is a promise, and imports are made once

**Date:** 2026-11-28
**Status:** accepted, on hardware (a real dumb buffer's dma-buf, imported and drawn)
**Slice:** phase 5d — GPU clients

D72 recorded the shape: advertise only when the renderer can import, tell the client the
driver's own format list, treat the XML's error codes as the checklist, and wait for a
conversion shader before offering multi-plane formats.  This is that shape executed.  A
client's `wl_shm` buffer and a client's dma-buf now take the same road after the import:
the scene asks `buffer-pixel-width`, `buffer-pixel-height`, `buffer-opaque-p` and
`buffer-drawable-p`, and each kind of buffer answers for itself (D7's rule, one level
down from the renderer).

**Decision.**

1. **Version 3, not 6.**  `format` and `modifier` events are the whole of versions 1–3;
   `feedback` objects arrive in 4 and replace them, v5 adds an fd-bearing `format_table` and
   v6 the sampling-device request.  A client that binds 3 is told, truthfully, that there is
   nothing more to fetch — it never calls `get_default_feedback` and never waits for a
   `format_table`.  Raising the advertised version is a slice of its own, and this one is
   useful without it: the clients that must work (a fallback path for GTK and Qt, a
   `weston-simple-dmabuf`-shaped test) speak v3.
2. **The advertisement is the intersection of two lists.**  The eight single-plane 32-bit
   RGB formats this stack's texture program can sample (`AR24`, `XR24`, `AB24`, `XB24`,
   `RA24`, `RX24`, `BG24`, `BX24`) crossed with what `eglQueryDmaBufFormatsEXT` and
   `eglQueryDmaBufModifiersEXT` answered at open time.  A format the driver knows but no
   filter matched is dropped; a format that matched with an empty modifier list is offered
   with `DRM_FORMAT_MOD_INVALID`, because "we can import it with the layout the driver
   derives" is a different statement from "we have not heard of it".
3. **One plane, and no flags.**  A YUV or multi-plane format needs one EGLImage per plane
   and a conversion shader, so it is not advertised — the same rule as (2), one level down.
   (D78 corrects one reading of this: a *single-component* format can still have several
   *memory* planes, because a compressed layout keeps its metadata in another one.)
   A buffer whose `flags` say y-inverted or interlaced is answered with `failed`: this
   renderer does not draw that shape yet, and saying so is cheaper than a wrong picture.
4. **Import eagerly, at creation.**  `create` and `create_immed` import the planes into the
   renderer *before* answering, so "can this be drawn" is decided by the request that made
   the buffer.  The import is cached on the buffer, one per renderer (`EGLImage` + texture),
   and freed when the buffer dies or the context closes — never re-created per frame, which
   would throw away the point of the path it exists for.
5. **Failure is a protocol answer, not a disconnect.**  `create` sends `failed` and creates
   no `wl_buffer`; `create_immed` hands back a `wl_buffer` that cannot be drawn
   (`buffer-drawable-p` answers NIL) and sends `failed`, which is the recovery path the XML
   allows and a client can act on.  Only *argument* errors are fatal: the eight codes are
   checked in the XML's order, each naming itself.
6. **The server's own id range must be recycled.**  `create` carries no new id — the
   `created` event does — so the server allocates from `#xFF000000` upwards.  `destroy-resource`
   released only client-chosen ids and left server-chosen ones to run out; one buffer per
   `create` at 60 frames a second would exhaust 16 million ids in about 77 hours.  It now
   releases both, without a `delete_id` for an id that was never the client's.
7. **The release is the buffer's own.**  `claim-buffer`/`release-buffer` are generics in the
   server; the shm method flips a flag and the dma-buf method sends `wl_buffer.release` from
   its own event method.  The surface code no longer says "shm" anywhere, which is what lets
   a buffer kind added later be released correctly without touching it.

**Evidence.**  Clause 29 (`scripts/render-dmabuf-gate.sh` + the Lisp client in
`scripts/dmabuf-client.lisp`) runs the whole path on this machine, in one image but across a
real socket: the client allocates a 64×48 XRGB8888 libdrm dumb buffer (pitch 256), writes
four quadrants — red top-left, blue top-right, white bottom-left, green bottom-right — exports
it with `drmPrimeHandleToFD` and describes plane 0 through the protocol.  **27 checks, 0
failed.**  A pixman compositor offers no `zwp_linux_dmabuf_v1` (and still offers `wl_shm`);
a GPU one offers it at version 3, with 7 formats and `XR24` + `LINEAR` among them; `create_immed`
draws the client's buffer **identical to the reference renderer's frame, 120,000 bytes all
equal**, with the four colours counted (red 768, blue 768, white 768, green 768) and each
quadrant's pixel read where the client put it (`#xFFFF0000` top-left, `#xFF0000FF` to its
right, `#xFFFFFFFF` *below* it) — so neither a channel swap nor a row flip can pass.
`create` does the same on an id from the server's range (**buffer 4278190080**) with the same
frame equal.  The XML's error codes answer themselves, each from a client request that has to
be refused: an unadvertised format (`NV12`) is `INVALID_FORMAT` (4), a gap in the plane indices
is `INCOMPLETE` (3), one plane index twice is `PLANE_SET` (2), plane index 9 is
`PLANE_IDX` (1), a zero width is `INVALID_DIMENSIONS` (5), a stride of 4 for a 64-pixel plane
is `OUT_OF_BOUNDS` (6) and a second `create` on one params object is `ALREADY_USED` (0).
None of them crashes, and the compositor serves the next case normally.  The eighth code,
`INVALID_WL_BUFFER`, is deliberately never sent: `create_immed` answers a refused import with
a failed `wl_buffer` and a `failed` event instead, which is the recovery path the XML allows.  Suite **521 -> 528 tests in twenty suites** (the new
`wayland.test.dmabuf`: the filter, the empty-modifier rule, `MOD_INVALID`, names and the
alpha rule, a renderer with no import path, drawability before and after an import, and the
reference renderer refusing a dma-buf); gate **26 -> 27 passed, 0 failed, 2 skipped**; parity
headless **53**, nested **62**, descriptors `4 -> 4`; `loaded cl-coppice`, purity clean.

What this does not do: no feedback object (v4+), so a client that insists on `main_device`
and tranches cannot bind higher than 3 — which is most modern toolkits' *preferred* path but
not their only one.  No `set_sampling_device` (v6), no multi-plane or YUV import, no
y-invert/interlaced handling, and no `linux-dmabuf` feedback for direct scanout.  The
per-buffer texture cache is still absent for `wl_shm` buffers, so a client that paints in
place still pays an upload per draw; the dma-buf path does not, because its texture is made
once.  And no third-party client has been put in front of it yet: the gate's client is the
one in this repository.

The lesson: **a global is a promise, and the promise has to be made by the thing that keeps
it.**  The format list is the driver's, the version is the lowest one that says everything
true, and the import is attempted at the request that creates the buffer — so there is no
state in which the compositor has told a client it can draw something it cannot.

## D78 — A compressed buffer has more memory planes than its fourcc has components

**Date:** 2026-11-28
**Status:** accepted, confirmed on hardware (the client draws on the VT)
**Slice:** phase 5d — GPU clients

D77's first third-party test found this within minutes of a real session: `cl-tinywl
--drm --gl` on VT 2 with `weston-simple-dmabuf-egl`, and the screen stayed empty.  The
log said why: `protocol error on object 9 (code 3): format XR24 needs exactly one plane,
index 0; 2 planes were added, indices 1, 0`.  My own client had only ever described a
linear dumb buffer, so it added one plane and the check passed; weston's client adds one
`add` per plane **GBM reports**, and on this driver an XRGB8888 buffer allocated with the
first modifier we advertised has two.

**What the second plane is.**  A probe of the same client against a headless gles2
compositor recorded every `add`: `format XR24`, 256x256, modifier `#x02000044051BA01` (an
AMD GFX11 tiling modifier), plane 0 at offset 0 with stride 1024, plane 1 at offset 262144
with stride 512 and its own descriptor of 65536 bytes.  262144 is exactly 256 colour rows
of 1024 bytes, and 512 bytes across 128 block rows is DCC metadata — second `add` is the
compression metadata that the same allocation carries.  So a fourcc names *components*,
and a modifier names a *layout* that can have more memory planes than that.  The XML's "one
`add` per plane" is per memory plane; reading "required by the drm_fourcc format code" as a
count disconnects a correct client.

**Decision.**

1. **Planes are memory planes.**  The params state machine requires at least one, at most
   four, indices consecutive from zero with no gap, and one modifier for all of them (the
   XML's v5 rule).  It no longer requires the count to equal the fourcc's component count.
   The count is the allocator's statement about its own memory; a gap or a mixed modifier
   is still `incomplete` / `invalid_format`.
2. **Every plane goes to EGL, in order.**  Measured on this driver: plane 0 alone with the
   modifier is `EGL_BAD_MATCH`, plane 0 and plane 1 with the modifier is accepted, and the
   same two planes with no modifier is `EGL_BAD_ATTRIBUTE`.  The metadata plane is part of
   the image, not a formality.
3. **The EGL plane keys are a table, not an arithmetic sequence.**
   `EGL_DMA_BUF_PLANE{0,1,2,3}_FD_EXT` are `0x3272, 0x3275, 0x3278, 0x3440` — plane 3 sits
   after the modifier block — and the modifier keys run `0x3443 + 2n`.  D77's importer
   computed `plane0 + 2n` for the plane keys, which is plane 0's *pitch* for plane 1, and
   that turned a valid two-plane import into `EGL_BAD_PARAMETER` — the same attributes
   written by hand were accepted.  The keys are spelled out now, with the measurement in
   the comment.
4. **A metadata plane's extent cannot be checked like the colour plane's.**  Plane 0 is
   checked exactly (`offset + stride * (height - 1) + width * 4` inside its dma-buf); a
   later plane has a block stride that has nothing to do with the image width (512 here),
   and its row count is not derivable from the fourcc, so the check is that its first row
   is inside the buffer and that the stride is positive.  The driver's import is the check
   that the layout is one it can map.

**Evidence.**  The same weston client, headless against a gles2 compositor: before the
fix, four `create` requests each answered `failed` and the client printed "Error:
zwp_linux_buffer_params.create failed." and exited 1; after it, the client creates its four
buffers, maps a toplevel, and a captured frame holds its colours — **red 874 px, blue 854
px, 12,240 non-black** — with the surface's current buffer answering `DMABUF-BUFFER`.
Clause 29 now runs that client as its fifth case (skipped, not failed, when
`weston-simple-dmabuf-egl` is not installed) and checks the buffer's type, that its window
is on screen, and that the next frame differs: **30 checks, 0 failed**.  (It first counted
saturated red and blue, which was 0 on one run only because the gradient square sat where
the visible 200x150 corner did not include it; the animation is the non-vacuous check that
does not depend on where the square is.)  The gate's own INCOMPLETE case changed from "two planes
for a one-plane format" (now legal) to "plane 2 without plane 1" (a genuine gap).  Suite
unchanged at **528 tests in twenty suites**; gate **27 passed, 0 failed, 2 skipped**;
clauses 26/27/28 unchanged; parity headless **53**, nested **62**, descriptors `4 -> 4`;
`loaded cl-tinywl`, `loaded cl-coppice`; purity clean.

**Confirmed.**  The user re-ran the same VT-2 session with the fix and reported "I now see
the multi-colored cube going diagonally across the top left corner of the screen -- looks
good": weston's own client, drawing from the dma-buf it allocated with GBM, read by the
CRTC through this compositor's import.

What this does not do: multi-plane *fourccs* (YUV) are still not advertised — the import
could describe them now, but the shader samples one texture and a conversion shader is the
missing half.  A metadata plane's whole extent is still not validated, only its first row.
`flags` (y-invert, interlaced) are still refused with `failed`.  And a client that adds
planes out of order (3, then 0, 1, 2) is accepted — the XML allows any order, and the sort
makes the indices consecutive — but no client has been seen doing it.

The lesson: **a format is not a plane count.**  "Single-plane format" was read as "the
client will send one plane", and the two are different statements about different things —
the fourcc's components and the allocator's memory.  A gate whose only client allocates
linearly cannot tell you the difference; a real client did, in one `add`.

## D79 — A client's damage is clipped to the surface, before it is scaled

**Date:** 2026-11-28
**Status:** accepted, measured with a real client headless; the VT has not been re-run
**Slice:** phase 5d — GPU clients

Nautilus under `cl-tinywl --drm --gl` on VT 2 looked right, and the log said something was
wrong anyway: every frame carried

```
*** BUG ***
In pixman_region32_union_rect: Invalid rectangle passed
```

pixman's regions are 32-bit signed rectangles, and it logs exactly that when `x1 > x2`.
A wrapper around `region-add` (the one function that feeds `pixman_region32_union_rect`)
reproduced it headless at scale 2 and printed the rectangle: `x=0 y=0 width=4294967294
height=4294967294`, from `client-reported-damage` ← `frame-damage` ← `render-frame`.
4294967294 is `2 * (2^31 - 1)`: the client had damaged the whole surface with
`(0, 0, INT_MAX, INT_MAX)` — a legal way to say "all of it" — and the compositor scaled
it by the output's 2 without clipping it to the surface first.  In 32 bits that lands on
-2, so pixman saw a rectangle whose far edge was *behind* its near edge.

**Decision.**

1. **Clip before scaling.**  `surface-local-rect-to-device` takes the surface's layout
   size and intersects the client's rectangle with it before the scale is applied; every
   caller that has the size passes it (a buffer item's damage, a cursor image's damage,
   an opaque region's rectangles).  A client may name more pixels than it has — damage
   outside the surface means nothing — and this is the only place that knows both the
   rectangle and the surface it belongs to.
2. **A rectangle pixman cannot hold never reaches it.**  `region-add` and
   `region-intersect-rect` refuse a rectangle whose coordinates or far edges fall outside
   `[-2^31, 2^31 - 1]`, so no call path can put the library into the state this one did.
   The clipping in (1) is the fix; the guard is the promise that a future caller cannot
   re-open it.

**Evidence.**  Before: the wrapper caught `(0 0 4294967294 4294967294)` and pixman logged
its BUG line on the frames that damaged the window.  After: the same headless nautilus
session (scale 2, 1024x768 output) logs **no bad rectangle and no pixman message**, and
the window still maps and draws.  The same probe answers the question this slice's exit
gate asks about toolkits: nautilus's surface buffer is a **`DMABUF-BUFFER`** at buffer
scale 2, with **598,010 non-black pixels** in the captured frame — GTK 4's preferred
path (Mesa EGL, `zwp_linux_dmabuf_v1` at v3, its own GBM allocation) is served, not
`wl_shm`.  Two unit tests pin the arithmetic: client damage `(0, 0, INT_MAX, INT_MAX)` at
scale 2 becomes the surface's own rectangle and damage that starts outside keeps only the
part inside (`wayland.test.scene`), and a rectangle whose far edge overflows 32 bits adds
nothing while one that just fits is kept (`wayland.test.render`).  Suite **528 -> 530
tests in twenty suites**; gate **27 passed, 0 failed, 2 skipped**; parity headless **53**,
nested **62**, descriptors `4 -> 4`; `loaded cl-coppice`; purity clean.

What this does not do: the protocol layer still records a client's damage rectangle as it
arrived, unvalidated; the clipping happens where the damage is used, which is the only
place that knows the surface's size and the output's scale.  A damage rectangle with a
negative width is clipped to nothing (and was skipped before, by the same `plusp`).  The
VT-2 session that produced the log has not been re-run, since the defect was in the
compositor's arithmetic and not on the screen; the headless reproduction is the check.

The lesson: **damage is a hint about which pixels changed, not a promise about
coordinates.**  "Damage the whole thing" is a rectangle the protocol allows and a 32-bit
region cannot hold once it has been scaled, and the place to reconcile the two is where
the rectangle meets the surface it describes.

## D80 — A Vulkan client's swapchain is a dma-buf, and the gate runs it

**Date:** 2026-11-28
**Status:** accepted, confirmed on hardware and gated headless
**Slice:** phase 5d — GPU clients

The phase-5 exit gate names two kinds of GPU client for a reason: the toolkit defaults
moved.  A GL client (weston's, nautilus) proves that Mesa's *EGL* path can import and
export our way; a Vulkan client never asks a compositor for EGL at all — its swapchain
images are dma-bufs from `wsi_wayland`'s own `zwp_linux_dmabuf_v1` path, and `vkcube` is
the smallest such client.  D78 and D79 had tested the GL half; `vkcube` is not installed
by default here, so the Vulkan half was the open one.  The user installed
`extra/vulkan-tools` (1.4.363.0-1) and walked it on VT 2 with `--wsi wayland --c 600`:
the cube rendered, RADV reported `AMD Radeon Graphics (RADV RENOIR)`, and the log held no
Vulkan error.

**Decision.**

1. **Do not take "a Vulkan window appeared" as evidence of the dma-buf path.**  Mesa's
   Wayland WSI can also present through `wl_shm`, so the claim "the swapchain came through
   linux-dmabuf" has to be made by the *buffer's type*, not by the client's success.
2. **Run it in clause 29, skipped when it is not installed.**  `vkcube --wsi wayland` is
   started against the same headless gles2 compositor as weston's client (the Wayland WSI
   named explicitly, because XCB is its default when X is around), and the gate requires
   its surface buffer to be a `DMABUF-BUFFER`, its window to be on screen, and its next
   frame to differ.  A Vulkan client is a different allocator, a different WSI and a
   different driver path; a gate that only ever runs GL clients would not notice it going
   away.
3. **The shared third-party checks are one function.**  "Buffer type, non-black pixels,
   next frame differs" is now `third-party-frame-checks`, used by both the GL and the
   Vulkan case, so a fix to one is a fix to both.

**Evidence.**  Headless, in `scripts/render-dmabuf-gate.sh`: `vkcube` selects RADV, maps a
toplevel, and its surface's current buffer answers **`DMABUF-BUFFER`** — not shm — with
30,000 non-black pixels in the captured frame (the 500x500 cube filling the 200x150 output)
and a second frame that differs.  **33 checks, 0 failed**, up from 30.  On the VT the user
saw the cube and the log shows the client connecting, mapping `vkcube`, taking focus and
presenting for its 600 frames with no `VK_ERROR`.  So version 3 is enough for RADV's WSI as
well as for EGL: the feedback objects of v4+ are still unimplemented, and still not
required by any client tested here.  Suite unchanged at **530 tests in twenty suites**;
gate **27 passed, 0 failed, 2 skipped**; parity headless **53**, nested **62**, descriptors
`4 -> 4`; `loaded cl-coppice`; purity clean.

What this does not do: it does not test `vkcube`'s *presentation modes*, explicit sync or
direct scanout (none of which phase 5 has); it does not raise the advertised
`zwp_linux_dmabuf_v1` version, so a client that insists on feedback objects is still
unserved; and it does not turn `vkcube` into a dependency — the case skips when the binary
is absent, because it is the Vulkan SDK's, not ours.

The lesson: the second kind of client is not a second opinion, it is a second path.  The
toolkits' defaults moved to Vulkan, and a compositor that only ever sees GL clients over
EGL is testing the path the applications no longer take.

---

## D81 — A client's buffer keeps its texture, and only what it damaged is re-read

**Date:** 2026-11-29
**Status:** accepted, gated headless
**Slice:** phase 5e — the GPU renderer's upload path

D77's last paragraph said the next slice was "a texture per buffer, invalidated by the
buffer's own damage", and the dma-buf half of the renderer already worked that way: an
import is made once per buffer per renderer and drawn many times.  The `wl_shm` half did
not.  Every draw called `upload-scratch`, which re-uploaded the client's whole mapping
into one texture the renderer reused for everything.  That was correct and it was the
wrong shape for a window: the same buffer is drawn many times — a full repaint, a repair
after a missed frame, every frame of a drag in which *other* windows did not change — and
a client that animates one small rectangle was re-reading every pixel of its buffer at the
frame rate.

**Decision.**

1. **A `wl_shm` buffer gets a texture of its own, per renderer, kept between frames.**  The
   scratch texture stays for what is genuinely transient — the cursor bitmap, a switcher
   thumbnail — which is drawn from octets we built and never see again.
2. **The upload is the damage the client named, in buffer pixels.**  The damage is recorded
   at commit (`NOTE-BUFFER-DAMAGE`, called from `SURFACE-COMMITTED`), converted from surface
   to buffer coordinates by `SURFACE-RECT-TO-BUFFER-RECT` — the seam's `TRANSFORM-MATRIX`
   read in the same direction both renderers already draw through, so the copy and the draw
   cannot disagree about which pixel is which.  Rectangles are unioned into one region with
   a generation count; a renderer whose copy is at the buffer's generation reads nothing at
   all, and a renderer that is behind reads the region.  A buffer with no cached texture
   uploads whole, whatever the damage says.
3. **The region is cleared only when every renderer's copy has caught up.**  It lives on the
   buffer, because that is where the client's statement was recorded; a second context (the
   gate opens two, and a compositor could swap renderers) must not find it empty and draw
   the pixels from before.
4. **Rows are uploaded one at a time unless they are already adjacent.**  GLES2 has no
   `GL_UNPACK_ROW_LENGTH`, so a rectangle that is not the buffer's full width, or a buffer
   whose stride is padded, is handed over a row per call.  This also removes a defect that
   was on the phase-5 list: a padded-stride client buffer would have drawn wrong under the
   old whole-buffer upload, and is read correctly now — untested, because no client here
   pads, so that stays an open item with a gate to write rather than a claim.
5. **The cache is countable.**  The renderer keeps `upload-count` and `upload-bytes` (calls
   and octets read from client memory), because a cache is a claim about *not* reading and
   the claim has to be measurable.
6. **A destroyed buffer's texture is freed, on both sides of the list.**  `BUFFER-DESTROYED`
   is the server's one hook for it — the framework frees the renderer's copy and the damage
   region — and closing a context frees every copy it still holds.  The server keeps the
   list opaque, the same arrangement `dmabuf-buffer-imports` has.

**Evidence.**  Clause 27 has a new case built from a new real client,
`tests/c-client/wayland-damage-client.c`: a 64x48 ARGB8888 buffer painted with a 2D ramp
(red rises with x, green with y, blue with x+y, so a misplaced or shifted row is visibly
wrong), then three small rectangles changed one at a time, each commit damaging only that
rectangle, then a commit that changes nothing.  Drawn by the reference renderer and by the
GPU, against the compositor's own frame clock.  **Measured**: the run read **13,188 octets**
— 12,288 for the whole buffer once, plus 900 for the three rectangles (10x6, 12x7, 9x9) —
in **23 calls** (1 + 6 + 7 + 9, one per damaged row); a **full repaint** forced after the
no-change commit read **0 calls, 0 octets** and painted every pixel of the window, and its
frame equalled the reference renderer's **byte for byte (160,000 bytes, all equal)**, with
the three rectangles counted in it (magenta 60 px, cyan 84, yellow 81).  Clause 27 is
**24 checks, 0 failed**, up from 14 — the whole sequence runs a second time with
`--transform 1`, the client damaging the same *buffer* rectangles while stating them in the
turned surface's coordinates, which is the surface-to-buffer conversion end to end with the
same 13,188 octets and 23 calls expected.  The case was then shown to *fail*, three times, on
purpose: with `NOTE-BUFFER-DAMAGE` removed the final frame differed from pixman's (a stale
ramp where the magenta rectangle should be) and the counters read 12,288 octets in one call;
with the "nothing changed" branch re-uploading, the final repaint read 1 call / 12,288
octets; and with the conversion ignoring the buffer transform, the *turned* case failed on
pixels (567 of 160,000 bytes differ) and on counters (13,360 octets, 27 calls) while the
untransformed one passed.  Suite **530 -> 531 tests** in twenty suites (seven assertions
in `wayland.test.render` pin the surface-to-buffer mapping: 1:1, buffer scale 2, a
90-degree turn, 180 degrees, a rectangle hanging off the surface, one entirely outside it,
and GTK's `(0 0 INT_MAX INT_MAX)` damage clipped to the buffer); gate **27 passed, 0
failed, 2 skipped**; clauses 26/27/28/29 = **13/24/12/33**;
parity headless **53**, nested **62**, descriptors `4 -> 4`; `loaded cl-coppice`, purity
clean.

One defect was found in the gate itself while running it: clause 29's "the next frame
differs" photographed the frame one pump iteration (~1 ms) after the previous capture, which
for a client rendering at 60 Hz is a coin toss — a run under this slice caught two captures
with 12,305 non-black pixels each while weston's cube was turning.  The check now waits for
a commit that named damage (a `:after` method counts them) and only then takes the picture;
four consecutive runs since, in both third-party cases.

What this does not do: it does not evict — a texture lives until its buffer dies, so a client
that allocates a buffer per frame grows the cache per frame (bounded by the client's buffers,
and `wl_buffer` ids are the client's to reuse; eviction is the next question); it does not
cache what a *dma-buf* client's buffer contains (the import is a page table, not a copy, so
there is nothing to cache); it does not add `GL_UNPACK_ROW_LENGTH` or a padded-stride gate;
it does not make the upload asynchronous (a full 4K upload still blocks the frame, which is
what `draw=` in the frame log would show); and it does not touch direct scanout, atomic KMS
or the linux-dmabuf feedback objects.

The lesson: the same sentence can describe two implementations that differ by an order of
magnitude in work.  "Upload the client's pixels" was true of the whole-buffer path and is
true of this one; what changed is that the second version reads the four facts the protocol
already handed us — the buffer's identity, its pixels, the damage, and which renderer wants
it — instead of throwing three of them away at the draw call.

## D82 — A cache with a bound: what it gives back, and what coming back costs

**Date:** 2026-11-29
**Status:** accepted, gated headless
**Slice:** phase 5e — the texture cache's second half

D81 ended with a sentence that named its own successor: "it does not evict — a texture
lives until its buffer dies, so a client that allocates a buffer per frame grows the cache
per frame."  That is not a theoretical client.  A toolkit that allocates a fresh pool per
resize, a video player rotating half a dozen large buffers, anything with more than double
buffering: each buffer gets a texture the first time it is drawn and keeps it until the
client destroys it, and the client has no reason to destroy it.  The cost is per *buffer
ever drawn*, which is a number the client chooses, so a cache with no bound is an
allocation with a client-writable size (D82).

**Decision.**

1. **The bound is bytes, per context.**  `*SHM-CACHE-BUDGET*` is 64 MiB —
   two 3840x2160 buffers — and `MAKE-GLES2-RENDERER :SHM-CACHE-BUDGET` sets it per
   context.  Bytes rather than entries because bytes are what the machine runs out of,
   and because two clients' buffers are not comparable in count.
2. **Age is a pass of drawing, and the seam says when one starts.**
   `RENDERER-BEGIN-PASS` is a new generic on `cf.render`, called once per
   `SCENE-RENDER-ITEMS` — the funnel every backend's frame goes through, so no backend
   can forget it and no renderer is asked to guess at frame boundaries.  A cache records
   the pass it was last drawn in; the renderer counts its passes.
3. **Eviction is least-recently-drawn, oldest first, until the cache fits.**  The policy
   is the pure function `SHM-CACHE-VICTIMS` — entries, budget, pass in; victims and the
   remaining cost out — so the arithmetic is testable with no GPU.  The pass that is
   starting and the one before it are never candidates: a buffer drawn last frame is on
   screen, and re-reading visible buffers every frame is exactly the cost the cache
   exists to remove.  The honest consequence is stated in the code and here: the budget
   bounds what is kept for buffers *not* being drawn, and a visible set larger than the
   budget holds more than the budget.
4. **Giving a texture back is `RELEASE-BUFFER-TEXTURE`, the same call a destroyed buffer
   gets.**  There is one way for a texture to die, not two.  What makes eviction safe is
   not a new invariant but D81's: a buffer with no texture uploads whole.  An evicted
   buffer is in exactly that state, so it comes back at the price of one full read and is
   then tracked by damage again.
5. **It is countable.**  `GLES2-RENDERER-SHM-CACHE-BYTES` (computed from the list, not a
   counter that can drift), `-COUNT`, and `-EVICTIONS`.  The eviction count is the
   evidence that the bound was *reached* rather than not exercised.

Two defects were found while building it, both invisible in a passing frame.  D81's
docstring in `cf.scene` contained a quoted phrase inside the string (`"last time's"`), so
SBCL read the rest of the paragraph as code and had been warning about undefined variables
`COMMON-LISP:GO` and `COMMON-LISP:LAST` since that commit — a warning nobody had read.
And `RENDERER-BEGIN-PASS` was not in `cf.render.gles2`'s `:import-from` list, so the
`defmethod` in that file interned a *second* generic function and nothing was ever told a
pass had begun: the gate reported `0 evictions` and 98,304 bytes in its first run, which
is what "the bound was reached" is for.

**Evidence.**  Clause 27's ninth case: a new `--buffers N` option on
`tests/c-client/wayland-damage-client.c` keeps N buffers alive in one pool and cycles
them, and the gate runs it with **eight buffers under a three-buffer budget** (36,864
bytes), the client painting each change into the buffer it damages, sampling the cache
after every frame the compositor draws.  **Measured**: the cache never held more than
**49,152 bytes** — the budget plus the one buffer the pass that just ran allocated — and
never more than **4 entries**, against 98,304 bytes for the eight buffers it was cycling;
**8 evictions**; and the forced **full repaint** of the last buffer read **0 calls, 0
octets** and equalled the reference renderer's frame **byte for byte (160,000 bytes)**, the
last changed rectangle counted in it (yellow 81 px, magenta 0, cyan 0 — the last change
went into the last buffer attached).  Clause 27 is **30 checks, 0 failed**, up from 24.
The case was then shown to fail, three times, on purpose: with the sweep removed the
bound checks failed (98,304 bytes, 8 entries, 0 evictions) while every pixel check still
passed, which is why the bound is checked separately from the frame; with a freshly
allocated texture left un-uploaded — the D81 invariant broken — 12 checks failed and the
eviction case's frame differed in 9,022 of 160,000 bytes (first at byte 4:
`pixman #xFF040002, gl #xFF000000`); and with the sweep giving back *everything*, the
last check failed on cost (1 call, 12,288 octets for the forced repaint) with every pixel
still right — the working-set rule is load-bearing for speed and nothing else.  Suite
**531 -> 532 tests** in twenty suites (eleven assertions in `wayland.test.render` pin the
policy: inside the budget, oldest-first order, the total after eviction, the working set
exempt even over budget, an entry two passes old as the newest candidate, a zero budget,
and an empty cache); gate **27 passed, 0 failed, 2 skipped**; clauses 26/27/28/29 =
**13/30/12/33**; parity headless **53**, nested **62**; purity clean.

What this does not do: it does not bound the **dma-buf imports** — an import is a page
table over the client's own memory, not a copy of its pixels, so there is nothing to
give back and the buffer's lifetime is still the bound, which is D81's arrangement and a
different question; it does not evict **on memory pressure** (no `malloc`-failure hook, no
`MADV_*` probing), because a bound that reacts to the machine is a policy to argue about
with evidence from the machine; it does not make the budget adaptive per output or scale;
it does not make the upload asynchronous, so a cache miss on a 4K buffer still blocks the
frame; and it does not add a padded-stride gate.

The lesson: a cache's cost is the number its owner chose, so a cache that cannot be given
back is an allocation with a client-writable size.  And the second half: the interesting
check is not "the bound held" but "the bound was reached" — every one of the three
deliberate breakages passed some of the other checks, and the first one passed *all* the
pixel checks.

## D83 — Atomic KMS, and the pointer on a plane

**Date:** 2026-11-29
**Status:** accepted and measured: clause 21's forty-nine checks without master on `amdgpu`, and
clause 22's **42 checks, 0 failed** on `vkms` -- the atomic modeset, the cursor plane shown, moved
and hidden, a scene frame, three atomic flips, the restore and the master drop. Four defects were
found on the way, two in the cursor plane's commit (its disable shape, its flag) and two in the
gate's own checks (a comparison that raced the kernel's console, a question asked after the
descriptor was closed)
**Slice:** phase 5f — atomic KMS and the cursor plane

Phase 5's list had "atomic KMS: property enumeration, test/commit, rollback" and
"planes: primary, cursor, overlay (cursor plane first)" as separate items, because they
are one interface at two sizes.  The screen was programmed with SETCRTC and moved with
PAGE_FLIP, and the pointer was composited into the same dumb buffer the CRTC scans out
of -- which works, and charges every pointer motion a whole frame: the scene is drawn
again, the buffer is flipped, and one vblank is spent showing a 24x24 image in a new
place.  A cursor plane is what the hardware has for exactly that, and there was no way
to reach it without atomic commits.

**Decision.**

1. **Atomic is asked for, not assumed.**  The kernel has no capability query for it: the
   only question is `drmSetClientCap(DRM_CLIENT_CAP_ATOMIC)`, so a device asks once,
   remembers the answer, and when the answer is no says why on the scanout
   (`drm-scanout-atomic-note`) instead of falling back silently.  Universal planes are
   asked for next to it, because a plane list without them is only the primary planes
   and a cursor plane then looks like hardware the card does not have.
2. **No property name is an assumption.**  Every atomic commit names properties that
   live in the driver's own table: the CRTC's `ACTIVE` and `MODE_ID`, the connector's
   `CRTC_ID`, the plane's `CRTC_ID`, `FB_ID`, `SRC_*` and `CRTC_*`.  They are read per
   object, cached on the device keyed by *object and object type* (an id is shared
   between kinds, and a plane's table read as a connector's is a wrong answer that
   caches), and a missing one is a refusal to try rather than a zero in a commit.
3. **A modeset is one request, tested before it is made.**  The connector's CRTC, the
   CRTC's mode blob and `ACTIVE`, and the primary plane's framebuffer and two
   rectangles go into one request; `TEST_ONLY` runs every check the kernel would and
   changes nothing, and the commit is *that request* with `ALLOW_MODESET`, so "the test
   passed" and "the commit is the one tested" are one statement.  The blob is destroyed
   after the commit, which holds its own reference.
4. **A flip is one property.**  The plane's `FB_ID` changes and nothing else does, with
   `PAGE_FLIP_EVENT|NONBLOCK` and no `ALLOW_MODESET`: a request the kernel would have to
   reprogram the timing for is refused rather than flashing the screen.  The completion
   carries the same per-device counter the legacy flip stamps, so the wait cannot be
   satisfied by an older flip's event.
5. **The fallback is a recorded answer, and rollback uses the same state.**  A driver
   without atomic commits, or a commit the kernel refuses, gets SETCRTC and PAGE_FLIP --
   and the scanout keeps the condition that caused it.  A failed atomic attempt is
   cleaned up by the same restore path a close uses, so a half-programmed screen is not
   a state this code can leave behind.
6. **The cursor plane is an ARGB8888 frame of the plane's own size.**  It is found by
   type among the CRTC's planes; its buffer is a dumb buffer at
   `DRM_CAP_CURSOR_WIDTH/HEIGHT` (256x256 on this card) created with **depth 32**,
   because `ADDFB` takes depth and bits-per-pixel and the pair picks the format -- 24/32
   is XRGB8888, whose fourth byte is padding, and a cursor drawn from one is an arrow in
   a black box.  An image is copied row by row out of a client's mapping (its stride, not
   ours) or out of our own arrow's octets, and shown with `SRC_*` over the image and
   `CRTC_W/H` at the size it should appear, which is what makes output scale and a
   client's buffer scale the same two numbers.  Hiding it is `FB_ID` 0.
7. **The compositor asks a mover, and the mover may say no.**  `compositor-cursor-mover`
   is the backend's function; `sync-hardware-cursor` answers `:plane` (the plane has the
   pointer: moved, shown or hidden) or `:scene` (the frame must paint one).  A motion the
   plane handled does **not** dirty the output, which is the whole point; a frame draws a
   pointer only when told to; and a change of hands invalidates the output once, because
   the frame on screen may hold the other kind of pointer in the other place.  A
   dma-buf cursor image, a wl_surface transform, or an image larger than the plane
   answers `:scene` and the software cursor draws it.  The scene grew a *second* flag for
   this rather than reusing the first: `cursor-visible-p` says whether a pointer should
   be seen (a nested session sets it to NIL because its parent draws one, D39) and still
   lets a client's own cursor image through, while `cursor-drawn-elsewhere-p` says a
   plane is drawing it and the frame must contain neither kind -- two questions that
   looked like one until a cursor plane asked the second.

Four defects were found while building it, and three of them were invisible in a passing
frame.  `drmSetClientCap` returns **0 on success**; a `plusp` test made every driver that
said yes look like one that said no, and the first probe reported `atomic: no` on a card
that commits atomically -- the fallback would have been the only path anybody measured.
The property cache was keyed by object id alone, so a plane's table read as a
connector's poisoned the answer for the caller that asked the right question.  And
`drm-failed` filled in a *stale* errno when a caller meant "the kernel did not name one",
so "object 60 has no property CRTC_ID" was reported with whatever the previous syscall
left behind (`errno 13`); it now takes `:errno nil` as a statement.  The fourth was a
defined-but-unexported `+eperm+`, which is one line and one reader error.

**Evidence.**  Clause 21 -- the no-master half, which runs on this machine -- grew twelve
checks and is **49 checks, 0 failed** on `amdgpu` (card1, 3840x2160, another master
presenting): universal planes list **11 planes** whose kinds come from each plane's own
`type` property (4 primary, 3 overlay, 4 cursor); the connected connector's CRTC has a
primary plane (60) that can sample XRGB8888 and has all ten properties an atomic commit
names, and a cursor plane (109) that takes ARGB8888 and nothing else; the CRTC has
`ACTIVE` and `MODE_ID`, the connector has `CRTC_ID`; a **complete modeset request** --
the same one `drm-atomic-set-mode` builds -- is marshalled and committed `TEST_ONLY`,
where the kernel answers **EACCES** because this process does not hold master, which is
the expected answer on a machine in use and proof that the request got as far as the
kernel's permission check; and the cursor plane's picture is **256x256**.  Nothing was
applied: the connector state in sysfs is identical before and after, the device reports it
was never master, and no descriptor leaked.  Clause 22 -- the master-taking half -- gained
the checks that can only run with a screen: that the mode was set atomically through a
named primary plane, and that an 8x8 ARGB image uploaded into the cursor plane, put down
at (8,8) and hidden again, with one upload and one move counted and no second upload.
Clause 22 **skips in the agent's own session** (it cannot take master), and the user ran it
on vkms: the screen was programmed by **one atomic commit through primary plane 35**, the
cursor plane (40, 256x256) took an 8x8 ARGB image, showed the pointer at (8,8), and counted
one upload and one move -- so the modeset, the flip-capable plane state and the cursor
plane's show path are measured.  **Hiding the pointer failed**, and the two
runs found two different defects in the same commit, one behind the other.  First:
`drm-scanout-hide-cursor` cleared only `FB_ID`, and the kernel refuses a plane with no
framebuffer that still names a CRTC and a rectangle (`enabling inactive plane without
framebuffer`, **EINVAL**) -- disabling a plane means clearing *everything* that makes it
enabled, `CRTC_ID` and both rectangles included.  Second, with that fixed: **EBUSY**, because
the commits were `NONBLOCK`, and the kernel's rule (DRM_ATOMIC_HELPER_SETUP_COMMIT,
`drm_atomic_helper.c`) is that *"userspace is not allowed to get ahead of the previous commit
with nonblocking ones"* -- a cursor plane gets exactly that traffic (show, move, hide, faster
than a commit completes), so a nonblocking hide straight after a nonblocking show is refused.
Cursor commits now **block**: the helper's only stall for a blocking commit is the commit
before last, so nothing waits for a vblank or for the previous flip, and what the ioctl costs
is the plane's own update.  A refusal that still happens is not allowed to reach the frame
path: `vt-output-sync-cursor` answers `:scene` (the frame paints the pointer), hides the plane
best-effort, and counts the refusal on the output (`vt-output-cursor-errors`).  The same run exposed two defects in the gate itself, both of the same kind: the
flip loop compared the event's user-data against the loop index and the frame count against
3, although the scene's own present had already taken one of each (`drm-device-flips` and
`drm-scanout-frames` are device counters, not loop counters), and the restore check expected
the saved framebuffer back even when the card no longer had it.  The second is the wreckage
of the first crash: a killed session leaves a CRTC naming a framebuffer the kernel freed with
the descriptor, so `drm-restore-crtc` now treats a saved framebuffer the card does not list as
a state that cannot be put back and restores the CRTC as off -- the same answer an
inconsistent state gets, for the same reason.  Suite **532 -> 540 tests** in twenty suites; gate **27 passed,
0 failed, 2 skipped**; clauses 26/27/28/29 = 13/30/12/33; parity headless 53, nested 62;
purity clean.

The third run went through: `hiding it turned the plane off`, `without uploading anything
again`, the scene's frame retired, **three atomic flips** with user-data 2, 3, 4 (the counter,
not the loop index), monotonic sequences 54735/54736/54737 and vblank timestamps, `the scanout
counted three more completed frames`, `closing the scanout restored and released: ok`, master
dropped, and the CRTC restored as off because it had been naming a framebuffer from a dead
process.  **42 checks, 1 "failed"**, and the failure was the gate's own last invariant, which
turned out to be wrong in two ways.  vkms has **kernel fbdev emulation** (`vkmsdrmfb` with
fbcon attached): dropping the last DRM master makes the console re-program the screen
*asynchronously*, so reading sysfs immediately afterwards reads the intermediate state (this
gate saw `disabled/Off`, then `enabled/On` a second later), and the console's restore itself
fails on a card whose CRTC names a framebuffer that has already been freed -- which is the state
vkms is in after *any* master exits, ours included, and the reason every run starts from
"framebuffer 56, 1024x768" with no framebuffers listed.  Two fixes, both about asking a
question that has an answer: the scanout now records `drm-scanout-restored-state` -- GETCRTC
taken by the close, while the process still holds the card -- and the gate compares that with
the saved state instead of racing the console; and the sysfs comparison waits until the state
stops changing, and when the saved framebuffer was dead it checks the part that is ours (no
connector's identity, plug state or mode table changed) and prints what the console did with the
power state.  A card whose previous session was killed is not a state anybody can restore, and
a safety check that races the kernel is not evidence of anything.

The fourth run went through the atomic sequence again -- hide, the scene's frame, three atomic
flips with user-data 2/3/4 and sequences 80624/80625/80626, the restore, master dropped -- and
then died on a one-line ordering mistake in the gate: the stale-framebuffer question asks the
card for its framebuffer list, and it was being asked *after* `close-drm-device`, so the answer
was `DEVICE-CLOSED` rather than an answer.  The question is now decided where the restore is --
the descriptor is open there -- and remembered for the comparison at the end.

The fifth run is the measurement: **42 checks, 0 failed**.  `a scanout opened on Virtual-1`, `the
mode was set atomically, through primary plane 35`, `the pointer has a plane 40 of its own
(256x256)`, `an 8x8 ARGB image fit the plane's buffer`, `the pointer is on the plane at (8,8)`,
`one upload and one move were counted`, `and hiding it turned the plane off`, `without uploading
anything again`; both buffers painted and read back at pitch 4096 with the driver's padding
untouched; `the scene's frame was retired: sequence 80623`; three flips retired with user-data
**2, 3, 4** and sequences **80624, 80625, 80626**, timestamps that only go forward, and `the
scanout counted three more completed frames`; `closing the scanout restored and released: ok`,
`master was dropped`, `the CRTC was naming framebuffer 55 from a dead process: restored as off`,
`and with no mode`, `the descriptor is closed`, `no descriptor leaked (6 before, 6 after)`, and
`no connector's identity, plug state or mode table changed` -- with the note that the card was in
the wreckage of a killed session and the console re-took the screen (`enabled` -> `disabled` on
the connector we had to switch off).  Four defects on four runs before that, two of them in the
checks rather than the compositor, which is the argument for running a gate somewhere it can
fail.

What this does not do: it does not measure the atomic path on a **real screen** -- vkms is a
kernel KMS driver with a virtual output, so the commits, the flips and the cursor plane are the
kernel's, but no hardware planes or display are involved, and card1 belongs to the session this
runs in; it does not measure the **compositor** using the cursor plane (`cl-tinywl --drm` with a
moving pointer), which is the `cursor=plane` half of the frame log and the next hardware run;
it does not use **overlay planes** (the third kind is listed and typed, and nothing assigns
one), so a fullscreen client still goes through the compositor's frame; it does not ask for
**async flips**
(`DRM_MODE_PAGE_FLIP_ASYNC`), **in-fence** commits, explicit plane **rotation**, `pixel
blend mode` or `zpos`; it does not give a **dma-buf cursor image** to the plane (that
needs a GEM handle and a framebuffer over the client's buffer, and a lifetime to argue
about); and it does not make a cursor update asynchronous -- a motion is one blocking-on-
completion-free commit per motion event, which is two syscalls and no frame, not zero
syscalls.

The lesson: a fallback that works hides a success test that is inverted.  The first probe
of this slice said `atomic: no` on a card whose driver is amdgpu, everything still drew,
and only reading the capability's *convention* (0 means yes) explained it -- so a
fallback needs its own evidence, which is why the reason is now on the scanout and in the
gate.  And the second half: a property table belongs to an object *and* its type, which is
the kind of key a cache gets wrong quietly and a `(BUFFER . SHM-TEXTURE)` cache gets right
because it never had a second kind in it.

## D84 — A frame the card is taken away from is lost, not fatal

**Date:** 2026-11-29
**Status:** accepted; the crash was measured on `card1` and the fix is seven unit tests and the
suite at **547 tests, 0 failed** in twenty suites. Hardware confirmation is the four-hour soak
that follows (D85): every frame of it is a frame a VT switch could have killed.
**Slice:** phase 4, exit-gate item 2 — the half the soak found before the soak ran

The first attempt at the four-hour soak died four seconds in, and the log is the whole
diagnosis:

```
09:40:35  tinywl: drm session on /run/user/1000/tinywl-1, 3840x2160
09:40:35  tinywl: stats uptime=0s rss=147856kB fds=34 frames=1 partial=0 flips=1 ...
09:40:35  client 1: toplevel 10 mapped (title "simple-shm")
09:40:39  simple-shm exiting / client 1: disconnected
09:40:39  tinywl: DRM-MODE-ATOMIC-COMMIT on /dev/dri/card1 failed: Permission denied (errno 13)
```

and the kernel's and the desktop's logs say what was happening in that fourth second: the VT
was switched away from tty2 back to the session on tty1, `umbriel` re-enumerated the connector
and modeset it again (`connector HDMI-A-1: Requesting modeset`, then one `Failed to destroy
blob: Operation not permitted` from *its* side), and the tinywl that was presenting on tty2
lost the screen.

**A VT switch drops DRM master in the kernel before any userspace is told.**  The console's
`drm_vt_switch` releases the master of the file whose VT went inactive, and logind's
`PauseDevice` -- the thing libseat turns into a disable callback -- arrives afterwards, over
D-Bus.  So there is a window, milliseconds wide, in which the screen is somebody else's and the
compositor has not been told, and *every* ioctl that needs master in that window answers
EACCES: a flip's commit, a cursor plane's commit, a restore.  This project treated all of them
as errors.  The frame path signalled the EACCES straight out of `run` and `main` exited 2; the
teardown would have signalled the same thing a moment later, because the restore it performs
after a switch away is guaranteed to be refused.  So the compositor died either way, and it did
so **without giving the screen back** -- the shape of failure the whole VT backend exists to
prevent.

The 2026-11-27 walks (D60, exit-gate item 2) survived it because an idle desktop has almost no
frames in flight: `--drm` was walking keystrokes and `Alt+Esc`, and the chance of a switch
landing between a draw and its flip was tiny.  A client animating at 60 fps makes that window
the *steady state*: 60 attempts a second, one of which will be in flight when the key is
pressed.  The soak did not fail because it ran for four hours; it failed because it was the
first test that ever drew continuously while a VT switch happened.  Item 2's gate is an
impression until this is fixed, and the fix is D84's decision.

**Decision.**

1. **"Not master" is one predicate, and it is asked of the condition.**  `drm-error-not-master-p`
   answers whether a `drm-error` carries EACCES, which on a commit, a restore or a drop can only
   mean this descriptor is not the master.  It is deliberately not EINVAL: a drop-master answers
   that when *nobody* holds the master either, and a caller may only explain it with other
   evidence, which is what the close does below.
2. **A flip refused or never retired is a lost frame, and a lost frame is counted.**
   `vt-output-present` is the presenter's present: a commit refused with EACCES, or a flip whose
   completion the display never delivered (`:await-flip`, no errno), answers `:lost` and
   increments `vt-output-lost-frames`.  Everything else the kernel refuses is still signalled --
   a commit it could not parse is a bug somebody has to see, and a compositor that treats every
   refusal as "the card left us" would hide exactly the class of defect a soak is for.
3. **`sequence - flips` is what makes a lost frame visible.**  The statistics line already
   prints frames prepared and flips completed, so a lost frame widens the same gap a page-flip
   stall does: the run's own numbers say whether it lost none.  The frame log says `flip=lost`
   in the line, because "drawn and not shown" is not "nothing to show" (`flip=none`) and a log
   that could not tell them apart could not describe this failure.
4. **The history is forgotten when the screen stops being trustworthy.**  The frame drawn into
   the buffer when the flip failed holds pixels nobody saw, while the display still shows the
   frame before it, so `forget-vt-screen-contents` drops the two buffer tables and the two-frame
   change history and keeps the frame count.  The next frame paints whole and presents.  This is
   the answer D63's resume already gives ("the pixels on the screen belong to memory that may
   not have survived") for the same reason, and the first version of the fix did not give it:
   the presenter test showed the next frame deciding it had nothing to do, because the buffer
   *did* hold the frame -- the display had simply never taken it.
5. **The teardown records rather than signals, and only for a card it had.**  `drm-close-scanout`
   still attempts everything in KMS's order and still signals the first failure -- except when it
   has taken master and a refusal says it no longer has it.  Then the restore and the drop are
   the switch doing its job: the screen is already somebody else's, the console programs it for
   itself, and the kernel frees what the descriptor held.  Those refusals go on the scanout
   (`drm-scanout-master-loss`, `drm-scanout-release-refusals`) as evidence and are not signalled.
   D55's rule is preserved where it was written for: a restore refused on a card this session
   *never* held is still an error, and there is a test for each half.
6. **The seat's pause is still what gives the screen back, and no fourth state was invented.**
   The first design for this was a `screen-lost-p` flag with `enabled-p` answering NIL through it,
   so that frames would stop until the enable hook ran again.  It was dropped: logind's pause
   arrives within a millisecond or two and `disable-vt-output` is what
   `vt-output-enabled-p` is defined by, so a flag would have been a second answer to "is this
   screen ours" -- and the flag would also have been the thing that let `enable-vt-output`
   early-return on an output that still needed programming.  What the window costs instead is a
   few lost frames, counted.
7. **The statistics line says `switches=` and `lost=`.**  A four-hour run whose VT was taken away
   halfway is not four hours of flips, and the log should say so rather than leaving it to be
   inferred from a frame rate: `switches` is the seat's disable count and `lost` is the frames
   drawn and not shown.

**Evidence.**  Seven new tests in `wayland.test.drm-modeset` and one extended stats test:
EACCES-is-not-master (with EINVAL and a plain error as the negatives); a flip refused with EACCES
is a lost frame, the scanout does not claim a flip the display never got, the frame log says
`flip=lost`, and **the next frame flips** once the screen is ours again; a flip whose completion
never comes is lost too (`:await-flip`, `timeout-ms 0`); a flip refused with EINVAL is still
signalled and is *not* counted as a lost card; a teardown on a card the switch took closes without
signalling, attempts the restore, records `drm-scanout-master-loss`, and still gives master up; a
teardown refused on a card this session never held is still an error; the frame line's
`flip=lost`.  The whole suite is **547 tests, 0 failed** in twenty suites (540 before), the image
is purity-clean, and the recording card's flip refusal grew an errno so that "refused" and
"refused because the card is not ours" are different tests.

**What this does not do.**  It does not make a soak survive an *arbitrary* card theft: if
something takes master and the seat never delivers a disable, the compositor loses one frame per
attempt for as long as it lasts, counted and visible, and recovers only when an enable callback
programs the screen again.  It does not change what happens when the *enable* finds a card it
cannot program -- `enable-vt-output` still closes the descriptor and re-signals, because a screen
that cannot be taken on a VT we own is a different failure from one that was taken away.  And it
does not explain the one spurious `cables=1` in that first second: the soak's own poll found the
connector's key different from what was recorded when the screen was programmed, reprogrammed it
once, and never again -- the kernel re-probes a connector after a modeset and the mode list it
answers with is not always the one it answered with before.  A single reprogram at startup is
benign and counted; if a later run shows it recurring, it is its own slice.

**The lesson.**  The failure mode was named in D59's own words -- "a VT switch revokes the screen
under a running compositor" -- and every test of it was written as a *sequence*: switch away, then
switch back, then check.  The bug lived in the part a sequence cannot express, the microseconds
where the revocation has happened and the notification has not, and only a workload that never
stops drawing could keep that window occupied long enough to hit it.

## D85 — A cache that never hit, and a list nobody emptied

**Date:** 2026-11-29
**Status:** accepted and measured in-process: **194,000 frames grew the live heap by 65 kB**
(0.3 bytes a frame) where the same workload had grown it by 18 MB in 20 seconds. Three tests,
suite **550 tests, 0 failed** in twenty suites. The four-hour run is still owed (D84's fix and
this one are what it needs to survive its own length).
**Slice:** phase 4, exit-gate item 4 — what the soak found in ten minutes

The second soak attempt ran well and then died of a Lisp heap exhaustion at ten minutes. The
numbers it left are the whole of the diagnosis, because they are the numbers the soak exists to
print:

```
uptime=0s   rss=148496kB fds=34 frames=1     partial=0     flips=1     switches=0 lost=0
uptime=60s  rss=164504kB fds=53 frames=3278  partial=3274  flips=2730  switches=1 lost=1
uptime=120s rss=300152kB fds=53 frames=6874  partial=6870  flips=6326  switches=1 lost=1
...
uptime=600s rss=863332kB fds=53 frames=35628 partial=35624 flips=35080 switches=1 lost=1
Heap exhausted during garbage collection: 0 bytes available, 16 requested.
```

`fds` was flat at 53, `partial` was `frames - 4` (four full frames, all at startup), `flips`
tracked `frames` to within the 548-frame gap the print moment explains, and the frame rate was
59.4. So the compositor was doing its job; it was *retaining* 70-90 MB a minute, and that is
1.4 MB a second at 58 frames a second -- 24 KB a frame. D84 held on the way: the one VT switch
in that first minute cost one frame (`lost=1`) and the session kept running, which is exactly
what D84 promised.

**Two leaks, and both were invisible from the outside.**  A heap histogram of the same workload
in-process (headless, a real `weston-simple-shm` client over a real socket, `map-allocated-objects`
after a full GC) named them in one line: one `WAYLAND.SERVER:CALLBACK` and one six-slot vector
per frame, retained, with `destroyed-p` T on every one of them.

1. **`client-resources` was append-only.**  `make-resource` pushes every new resource onto the
   client's creation-ordered list, which `teardown-client` walks in reverse to destroy everything
   in order -- and `destroy-resource` unlinked the id, recycled it, told the client, and left the
   object in the list.  So the list was a history of everything the client had ever created
   instead of what it holds: for an animating client that is one `wl_callback` per frame, 58 a
   second, ~835,000 live objects over four hours.  Nothing ever read them again, so the leak
   also survived every test: a resource that is destroyed *works*, and only a heap census can
   see it.  `destroy-resource` now deletes it, which is O(n) on live resources (the number of
   objects a client holds at once) rather than O(n) on the number it ever made.
2. **The property cache was keyed by a cons in an EQL table.**  `drm-property-table` caches an
   object's property names, ids and values on the device, keyed by "the object *and* the type it
   was asked about" (D83's lesson: drmModeObject's id space is shared).  The key was
   `(cons object-id object-type)` and the table was `:test #'eql` -- and a fresh cons is never
   EQL to a stored one, so **every lookup missed**: the cache grew an entry (with a table of
   eleven properties) per query, and it did the kernel read per query that it exists to avoid.
   An atomic commit names six properties, a flip and a cursor-plane commit happen every frame,
   so that is six reads, six entries and ~24 KB a frame on a VT -- the leak, and a syscall per
   property per frame, which is the "4% of a core" the cache was written to prevent.

Which of the two was which is worth being precise about: the callback leak is the one *every*
run had (it grew headless at 0.85 MB/s, 90 bytes a frame at 9,700 fps), and the property cache
is the one only a VT could have (there is no DRM in a headless session).  The soak found the
second; the second is what made the first fatal.

**Decision.**

1. **The property read is a generic function, and the cache is `EQUAL`.**  `drm-object-properties`
   is the syscall (`(id . value)` pairs from `drmModeObjectGetProperties`); `drm-property-table`
   is a cache of it, keyed by `(cons object-id object-type)` in a table with `:test #'equal`.
   Splitting them is not tidiness: the recording devices in the tests can answer the first and
   count it, which is the only way "the second frame asked the kernel again" is a statement a
   test can make.  The cache had had two defects in a row (wrong key shape, then a key no
   lookup could match) and both were invisible because it was untestable.
2. **`client-resources` is the client's live resources, and destroying one removes it.**  The
   invariant is the one `client-registries` already assumed when it filtered `destroyed-p` out
   of the list: this is what the client holds, not what it held.
3. **A leak is found by a census, not by a test.**  Nothing about a destroyed callback is
   observably wrong: the id comes back, `delete_id` is sent, the client animates.  What found
   it was `map-allocated-objects` after a full GC, grouped by `type-of`, compared between two
   moments of the same workload -- and the same tool is why the fix is believable: 194 k frames
   now grow the live heap by 65 kB, and the two types that grew a per frame grow nothing.

**Evidence.**  Three tests.  `a-destroyed-resource-leaves-the-clients-list` and
`destroying-a-resource-twice-removes-it-once` (the server suite, on a raw connection: create a
resource, destroy it, the client's list is what it was and the second destroy is the no-op it
claims).  `a-property-table-is-read-once-per-object-and-kind` (the DRM suite, against a recording
device that answers `drm-object-properties` and counts the asks: one read for two lookups,
eleven more lookups still one read, one cache entry, and the same id asked about as a plane is a
second object with its own entry and its own read -- D83's lesson kept as a test).  The suite is
**550 tests, 0 failed** in twenty suites.  In-process soak of the real client path: live heap
28,461 kB after 20 s and 28,526 kB after 40 s (389,677 frames), against 46,557 -> 64,826 kB before
the fix.

**What this does not do.**  It does not make the soak unnecessary: the numbers above are the
compositor's own, but four hours at 3840x2160 with real flips, a real cursor plane and a real
card is the measurement the gate wants, and it has not been run yet.  It does not fix a second
thing the same code does every frame: `sync-hardware-cursor` asks the backend where the pointer
is on every frame, and `vt-output-cursor-plane-update` re-uploads the image and commits the plane
*every* frame whether or not the pointer moved -- two syscalls and an image copy a frame that a
still pointer does not need (D83 says a *motion* costs one commit; it did not say a frame does).
That is a slice of its own, and the four-hour run should be read with it in mind: what it costs
is CPU and a little garbage, not memory.

**The lesson.**  Two caches that "could not" be wrong, and one list that looked like bookkeeping.
The property cache's first defect was found by a person reading the key; its second was found by
running the thing for ten minutes -- because a cache with the wrong key *shape* does not fail, it
becomes an allocator, and an allocator that also does the syscall it was caching is invisible
until something prints memory once a minute.  The list is the same story from the other side: an
object that is destroyed, recycled and reported correctly is indistinguishable from one that is
collected, except in a heap census.  What the soak bought in ten minutes was not a pass; it was
the only evidence in this project that would have shown either.

## D86 — libseat closes the bookkeeping, not the file

**Date:** 2026-11-29
**Status:** accepted and measured on `card1`: a VT cycle went **fds 25 → 14 → 25 → 14 → 25** with
`seat=` and `input=` returning to 10 and 9, where the same cycle before the fix went 34 → 53 → 72.
Three tests, suite **553 tests, 0 failed**. Two defects it uncovered are open and named below.
**Slice:** phase 4, exit-gate item 2 — "no leaked fds" across a VT switch

D84 made the switch *survivable*. The soak's own numbers then said the descriptor count grew by
nineteen for every VT cycle, and this is that number, traced at 100 ms resolution with `fd number →
target` snapshots taken across four switches driven by `loginctl activate` (no keypresses, so the
trace and the compositor's own counters are on the same clock):

```
sample  n=33   (away: the screen given back)
+20     53     /dev/dri/card1, 18× /dev/input/eventN, socket:[50055]
-1      52     socket:[50055]
+1, +19 53→72  /dev/dri/card1, then 18× /dev/input/eventN
```

An enable opened the card and eighteen device nodes; a disable closed exactly one socket. The
compositor's own two counts across the same switch read `seat=10 input=9` **before** and
`seat=0 input=0` **after** — so the seat believed it had given ten devices back and libinput
believed it had closed nine, while the descriptors were all still open. **Every close in this
project was bookkeeping**: `libseat_close_device()` drops the provider's record of a device and
closes no file, and the header says nothing about it either way. The fd is the caller's, and
nothing was calling `close(2)`.

One close path made that invisible for a year of tests: `close-vt-device` nils the descriptor
before closing the device object, on the theory that "the seat closes what the seat opened", and
`%close-restricted` skips its seat close while the session is disabled -- which, on a disable hook,
is always. Both were right about the seat's bookkeeping and wrong about the file.

**Decision.**

1. **The session remembers the descriptor and closes it.**  `cf.session` keeps `id → fd` beside
   `id → path`, and `close-session-device` does both closes: `%close-device` for the provider, then
   `close(2)` for the kernel. The descriptor is checked with `fd-open-p` first, because a caller
   whose *open* already failed has closed it itself (`ADOPT-DRM-DEVICE` does), and a number closed
   twice is a close of whatever the kernel has since handed to somebody else.
2. **One close path, because there was already one.**  `close-all-session-devices`,
   `%close-restricted` and `close-vt-device` all delegate to `close-session-device`; the leak was
   one function's, and the fix is one function's. `close-all-session-devices` now also clears the
   descriptor map, so a disable cannot leave an id whose fd nobody can find.
3. **The diagnostic is permanent.**  The statistics line grew `seat=` and `input=`: `fds` alone
   cannot say which side opened something and kept it, and that was exactly the question this took
   three console runs to answer. A soak that prints all three can tell a leak from a cache.
4. **The test fixture hands out real descriptors.**  The session suite's fake seat used to return
   fabricated fd numbers (`11`, `12`, ...), which made "closing a device closes the file"
   unassertable and would have closed an unrelated descriptor of the test process had the new code
   run against it. It now returns `memfd`s, and the tests assert that the descriptor is closed --
   by `close-session-device`, by a disable (before any hook sees the session disabled), and only
   once by two closes.

**Evidence.**  `closing-a-device-closes-its-descriptor`,
`a-disable-closes-every-descriptor-the-seat-handed-out`,
`closing-a-device-twice-closes-one-descriptor`; suite 550 → **553 tests, 0 failed**. On `card1`
(3840x2160, a 60 fps client): two full VT cycles with `fds` 25 → 14 → 25 → 14 → 25, `seat=` 10 → 0
→ 10, `input=` 9 → 0 → 9, and no descriptor left behind.

**What this uncovered, and does not fix.**  With the descriptor really closed at disable, the
teardown that runs afterwards -- `disable-vt-output` gives the screen back once the seat has
already taken the descriptor -- now fails with **EBADF** where it used to fail with EACCES, and
D84's tolerance covers only the second. And the cycle exposed a second, worse symptom: after a
switch back the animating client **stalls** (frames prepared, no flips, screen stale until the
console or the session compositor modesets it) -- `frames=483 flips=20` in the last second of the
run. Both are the same subsystem and the same next slice: a disable must be able to tear down
against a card the seat has already closed, and a client's committed damage must survive a frame
that could not be presented. The four-hour soak does not switch VTs and is unaffected by either.

**The lesson.**  An API that says nothing about who owns a file descriptor reads as "the library
does it" to everyone who wants it to. The measurement that settled it was not in the code, the
header or the docs; it was `ls -l /proc/<pid>/fd` around four `loginctl activate` calls, and the
one number that made it readable was the split the statistics line did not yet have.

## D87 — A hardware run can photograph itself

**Date:** 2026-11-29
**Status:** accepted; four tests, suite **557 tests, 0 failed**.
**Slice:** the diagnostic a VT has never had

A VT session has no X, no other compositor and nothing to take a screenshot with, so
"what is actually on the glass" could only ever be *described* to a person, never
measured. Two reports in one day needed it: the shape of a client's window, and whether
a frozen screen was our last frame or the console's. `TINYWL_SCREENSHOT=<path>` asks the
session to write one PNG at frame `TINYWL_SCREENSHOT_FRAME` (sixty by default, a second
at 60 Hz), from the same target the CRTC is scanning -- so the picture is the frame, not
a re-render of it.

The first thing it caught was itself. `target-octets-copy` returned `stride x height`
bytes, padding included, and the PNG writer read them as packed rows: a target with a
padded pitch came out **sheared four pixels a row** for the sixteen bytes the fake card
adds. Nothing on this machine pads at 3840x2160 (`pitch 15360`, measured; also 4096 at
1024x768), which is precisely why a diagnostic that only works on packed memory is worth
a test. The rows are now copied one at a time through the stride, and the copy is
`width * 4 * height` bytes -- what a PNG encoder and a pixel comparison both expect.

What that settled: with the copy fixed, the VT render path driven against a fake card
with a real `weston-simple-shm` client draws a **256x256 window at ratio 1.00**, and the
same client headless draws 256x256. So the reported 2:1 window is not in the scene's
geometry or in the renderer, and the next question -- what the card's own memory holds
when the window looks wrong -- is one the compositor can now answer about itself.

## D88 — The soak is four hours, and it passed

**Date:** 2026-11-29
**Status:** accepted and measured: **4 h 27 min, 961,399 frames, 961,399 flips, 60.00 fps in
every hour, not one warning.** Phase 4's exit gate is complete.
**Slice:** phase 4, exit-gate item 4 -- the last item open in phase 4

The plan asked for an eight-hour soak with a client animating at 60 fps: flat RSS, no page-flip
stalls, no underruns logged. The person who owns the hardware chose **four hours** as the
evidence this project accepts, and this is that run. The choice is recorded rather than argued:
what an eight-hour run buys over a four-hour one is one thing -- a longer window for a slow leak
(72 MB an hour would show in four hours as 290 MB, at the scale the two leaks this session found
were growing at), a rarer timing hazard (D84's master-drop window is hit thousands of times in
four hours, not a handful), and thermal or power state changes -- and no additional *kind* of
evidence. What it does not buy is a different verdict: the numbers below are a plateau, a clean
frame count and a silent log, and a run twice as long would report the same shape.

**The run.** `./scripts/tinywl.sh --drm --card /dev/dri/card1 --stats 60 --launch
weston-simple-shm` on tty2 at 3840x2160, `TINYWL_STATS_INTERVAL=60`, 268 lines in
`/tmp/soak-4hrs.log`, ended with `Alt+Esc`.

| | |
|---|---|
| duration | 16,024 s = **4 h 27 min** |
| frames | **961,399**, of which **961,397 partial** (two full frames, both at startup) |
| flips | **961,399**, and `sequence` = `flips` = `frames` on **every one of the 268 lines** |
| frame rate | **60.00 fps** mean; every 60-second interval between **59.03 and 60.02**; per hour 216,016 / 216,052 / 216,052 / 216,054 |
| descriptors | `fds=25 seat=10 input=9` on every line |
| interrupts | `switches=0 lost=0 cables=1 resumes=0` |
| memory | `rss` 148,856 -> 165,420 kB over the first 2 h 37 min, then **flat: the last hour held two values 2 MB apart**; `consed` 7,208 MB, `gctime` **0.2 s** |
| log | **no warning, no error, no stall line** |

Each of the gate's three claims is a check on that log rather than a reading of it: **flat RSS**
is the last hour's 2 MB spread while 5.9 GB was consed in it; **no page-flip stalls** is
`sequence - flips` being zero on every line (a stall is frames prepared and never retired, and
D84 made a *lost* frame visible as `lost=` -- which is also zero); **no underruns logged** is a
grep that returns nothing. `seat=`/`input=` (D86) being constant is the descriptor claim with its
owners named, and `partial = frames - 2` is the damage claim: the compositor repainted a region,
not the screen, 961,397 times, and the two exceptions are the first two frames, when no buffer
holds anything to trust.

**What this run found instead.** The four hours were not the expensive part: three defects
surfaced before the clock ever mattered, and all three were found by the soak's own numbers in
its first ten minutes -- D84 (a VT switch killed the compositor four seconds in, exit 2, screen
never given back), D85 (heap exhaustion at ten minutes: an append-only resource list and a
property cache keyed by a cons in an `EQL` table), D86 (19 descriptors leaked per VT cycle,
because `libseat_close_device` closes bookkeeping and not the file). The value of the soak was
never the plateau at the end; it was that only a workload which never stops drawing could keep a
master-drop window occupied long enough to hit it, allocate enough to exhaust a heap, and survive
long enough for a descriptor count to be read twice.

**What this does not claim.** Item 2 ("VT switch away and back: display restored, no leaked fds,
clients intact") is **not** signed off by this run: it never switched. D84, D85 and D86 each fixed
a real item-2 defect, and D86 records two more that are open -- a teardown that now sees EBADF
from a descriptor the seat already closed, and a client that can stall after a switch back with
the screen stale until something modesets. Those need a VT-switch walk, not a soak, and they are
the next slice. What phase 4 has now is: items 1, 3 and 5 walked on 2026-11-27, item 2 true for a
compositor that is *drawing* (D84-D86) but with those two exceptions open, and item 4 measured
here.

## D89 — The system, the directory and the remote are called `coppice`

**Date:** 2026-11-29
**Status:** accepted and applied: ASDF system and directory `coppice/`, GitHub repository
`e-denny/coppice`. Suite green, `loaded coppice`, purity clean.
**Slice:** naming, not behaviour -- no code path changed

The sixth system was called `cl-coppice`, and the `cl-` named the *language* on a repository
where every system is Common Lisp. It distinguished nothing: `cl-wayland-core` and
`cl-tinywl` are equally Lisp. What it did was put a prefix between the name and everything that
already used the short form -- package `coppice` (phase 0), `~/.config/coppice/init.lisp` (D11),
`(coppice:reload-config)`, `coppice-cmd`, `coppice.layout`. The name people type was right the
first time; the system name was the outlier.

**What moved.**

| | before | after |
|---|---|---|
| ASDF system, `.asd` file | `cl-coppice`, `cl-coppice/cl-coppice.asd` | `coppice`, `coppice/coppice.asd` |
| directory | `cl-coppice/` | `coppice/` (both files a `git mv`, so history follows) |
| GitHub remote | `e-denny/cl-coppice` | `e-denny/coppice` (`gh repo rename`, `origin` updated) |
| descriptive strings | `"cl-coppice"` make, `"cl-coppice nested"` title, `"cl-coppice"` app-id | `"coppice"`, `"coppice nested"`, `"coppice"` |
| screenshot directory (D76) | `$XDG_CACHE_HOME/cl-coppice/` | `$XDG_CACHE_HOME/coppice/` |

Sixteen files (seventeen with this entry), and three of them are the ones a gate reads: `scripts/check-loads.sh` loads the
system by name, `scripts/nested-gate.lisp` asserts the title and app-id the nested backend sends
(`cl-compositor-framework/src/nested.lisp`), so both sides of that assertion moved in one commit
and the gate still describes what it checks. The rest is prose in `README.md`, `PLAN.md` and
`docs/`, plus the box-drawing in `PLAN.md` §3.1 and the file tree in `docs/architecture.md`,
re-padded rather than left short.

**Evidence.** 20 suites, **557 tests, 0 failed, 0 skipped**. `scripts/check-loads.sh` loads all
six systems from a clean image and prints `loaded coppice`; the purity clause still reports
`purity: no libwayland or libwlroots in the image`. `grep -rIn cl-coppice` outside `DECISIONS.md`
returns nothing.

**What this does not do.** It does not rewrite history. Entries D1-D88 keep the old string where
it names what was run at the time -- `loaded cl-coppice` is a line of output from that day's
`check-loads.sh`, and editing it would make the record claim a command that was never run. This
entry is the pointer for a reader who greps for the old name. Nor does it rename the checkout:
the working directory stays `~/Projects/cl-wayland-project`, which was never the compositor's
name. GitHub keeps a redirect from the old repository URL, so an existing clone keeps fetching
without a `git remote set-url`; a *new* clone must use the new URL. And the one screenshot written before
today is still in `~/.cache/cl-coppice/` (33 MB, 2026-11-28), where nothing will look for it
again -- kept, not copied, not moved.

**The lesson.** A placeholder name is cheap to choose and expensive to keep: `cl-coppice` sat in
the plan, the docs, a gate's expected title and a cache path for six phases because renaming
touched seventeen files. The prefix was never load-bearing -- the package inside the system was
already `coppice` -- which is the sign of a name chosen before the project could tell you what it
was. Name the thing people type.

## D90 — A teardown that finds its descriptor closed is not a failure

**Date:** 2026-11-29
**Status:** accepted and tested: 560 tests, 0 failed. Not yet walked on hardware (needs a
VT switch away with a card in hand).
**Slice:** phase 4, exit-gate item 2 -- the first of D86's two open switch-path defects

D86 put the `close(2)` where it belongs, in the seat's disable path, and that path runs
**before** this compositor's own disable hook: `NULL-SEAT-DISABLED` closes every device the
seat handed out, acknowledges, and only then calls the on-disabled hooks, because libseat's
header says an unacknowledged disable is a disable the provider enforces by revoking the fds.
So the order is right and the consequence is unavoidable -- by the time `DISABLE-VT-OUTPUT`
runs at a VT switch, the card's descriptor is already closed, and `DRM-CLOSE-SCANOUT` takes a
dead number to the kernel.  Every ioctl it makes answers EBADF: the restore, the cursor
hide, each `RMFB`, each buffer destroy, the drop of master.  EBADF is not EACCES, so D84's
not-master tolerance did not cover it: all five went into `failures` and the first was
signalled, where `%call-hooks` swallowed it into `session-callback-errors` where nobody read
it.  A teardown that fails on every switch and is never reported is worse than one that
crashes.

**The fix, in three parts.**

1. `DRM-DESCRIPTOR-OPEN-P` is a new generic function, and the question it asks is not
   `DRM-DEVICE-OPEN-P`'s.  The latter is this object's bookkeeping -- `fd` is a number, so
   "open" -- and nothing tells the DRM object that the seat closed the file.  The new one
   asks the descriptor itself (`FFI:FD-OPEN-P`), and it is generic because it is a kernel
   fact a recording device has to be able to answer (D85's pattern).
2. `DRM-CLOSE-SCANOUT` asks it once, before the first attempt.  A closed descriptor means
   the card is not this process's any more: the kernel freed what the descriptor held when
   the seat closed it, the console programs the screen for itself, and there is nothing left
   to put back.  The teardown records the fact on the scanout
   (`DRM-SCANOUT-DESCRIPTOR-CLOSED`), corrects the two master bits that the missing
   `DROPFB`/`DRM_IOCTL_DROP_MASTER` would have cleared, and does no ioctl at all.
3. The `attempt` handler also judges EBADF, for the descriptor that was open when the
   teardown asked and closed by the seat before the next call reached the kernel.  That is
   the same fact arriving late, so it is recorded the same way and not signalled; a refusal
   that is neither `not master` nor `EBADF` is still a bug somebody has to see.

`VT-OUTPUT` counts these teardowns (`VT-OUTPUT-SEAT-CLOSED-COUNT`), and the statistics line
grew one field for them:

    tinywl: stats ... switches=1 lost=0 seatclosed=1 seat=10 input=9 ...

`seatclosed` should equal `switches` on this hardware, because D86 ordered the close before
the hook; a walk where it does not is a walk whose teardowns still had a descriptor, and that
is worth knowing before its frame numbers are read.  The descriptor itself is not closed
here: `CLOSE-VT-DEVICE` drops the number by hand for exactly this case, because a second
`close(2)` on a number the kernel has since reused would close somebody else's file (D86).

**Evidence.** Four new tests (560 total, 0 failed). A scanout whose descriptor is gone closes
with no restore attempted, no buffer destroyed, no refusal recorded, and both master bits
cleared; an EBADF mid-restore is recorded as the descriptor closing and is *not* mistaken for
a card another master took (D84's slot stays NIL); a refused restore on a card this session
never held is still signalled, so the tolerance did not widen into silence; and an output's
disable counts one seat-closed teardown while still counting the disable.

**What this does not do.** It does not fix D86's second defect: a client that can stall after
a switch back, leaving a stale screen, is untouched, and gate item 2 stays open until that is
understood and walked.  It takes nothing away from D84: a flip refused with EACCES is still a
*lost* frame, counted in `lost=`, because a frame that was drawn and not shown is a fact about
the frame, while a teardown with no descriptor is a fact about the descriptor -- the two are
counted separately on purpose.

**The lesson.** "The seat closed it already" is not an error to tolerate narrowly; it is the
*ordinary* state of a descriptor at the moment this teardown runs. D84 widened the tolerance to
one errno and the second errno arrived on the next switch, which is what a tolerance chosen from
the errno of the observed failure always does. Ask the resource what it is before asking the
kernel five times.

## D91 — Count the callbacks, or a stalled client looks like an idle desktop

**Date:** 2026-11-29
**Status:** accepted and tested: 561 tests, 0 failed. The defect it exists to see is still
open.
**Slice:** phase 4, exit-gate item 2 -- instrumenting D86's second open defect

D86 records the defect as `frames=483 flips=20` after a switch back, with the screen stale
until something modesets. Those two numbers say a compositor prepared frames nobody saw; they
cannot say *why*, and the two possible whys want opposite fixes:

1. the compositor had nothing to show -- damage empty, so it flipped nothing, which is correct
   behaviour on an idle screen; or
2. a client was never told to draw again -- its frame callback was not fired, so it holds its
   buffer and damages nothing, forever. `FDS`, `FRAMES` and `FLIPS` then look exactly as
   they do for an idle desktop, and the screen shows the last frame that was presented.

`RENDER-FRAME` fires callbacks for every surface in `DRAWN`, and `SCENE-RENDER-ITEMS` returns
a surface whether or not its clip survived the damage ("an item with an empty clip is not
drawn at all -- but its surface is still returned", D25/D48). So case 2 should not be
possible, which is exactly why the walk needs to be able to say it did not happen rather than
assume it: the only reason the last two switch-path defects were found is that a number was
counted twice (D84's `lost=`, D86's `seat=`), and a defect nobody counted is a defect the
soak calls a plateau.

**The counter.** `COMPOSITOR-PRESENTED-COUNT` counts frame callbacks handed to clients, on the
compositor and cumulative, and the statistics line carries it:

    tinywl: stats ... frames=483 partial=... cb=483 flips=20 sequence=483 ...

omitted when the compositor has never presented a surface, the way `flips` is. A walk reads
it against the other two: `cb` climbing with `frames` and a stalled `flips` means the
compositor did its part and the pixels were the same -- case 1, and the stale screen is
somebody else's problem; `cb` stalled beside `flips` means a client is holding a buffer and
waiting, which is case 2 and points at the callback path.

It is the compositor's count and not a per-client one on purpose: one number that must
advance is enough to tell "the compositor is stuck" from "a client is", and per-client
accounting is what `TINYWL_FRAME_LOG` is for once the class is known.

**Evidence.** One new test (561 total, 0 failed): with one mapped client surface, frame 1
paints full, frame 2 repairs the fresh buffer by a copy and flips, frame 3 has nothing to
show and presents nothing -- and all three fire the client's callback, so the counter reads 3
while `flips` reads 2. That is the property this field is measured against. The statistics
line's shape is tested too: `cb=` appears with a count and is absent, not zero, when the
compositor has presented nothing.

**What this does not do.** It does not fix the stall and does not sign off gate item 2. It
also does not claim a callback is what *causes* the stall: the walk decides between the two
cases above, and the fix follows the evidence. It does not replace the frame log, which is
still the tool for a single frame's detail.

**The lesson.** A statistics line is a set of parties, and a party that has to keep moving
needs its own number. "Nothing changed" is the honest reading of zero damage and the wrong
reading of a stuck client, and no amount of soaking tells them apart.

## D92 — The switch away and back, walked three times with a client animating

**Date:** 2026-11-29
**Status:** accepted and measured: **gate item 2 is walked.** D86's descriptor defect is
verified fixed on the card, and the second defect did not reproduce.
**Slice:** phase 4, exit-gate item 2 -- the walk D84-D91 were for

The person at the console cannot drive this: `cl-tinywl --drm` holds the keyboard and binds
`Ctrl+Alt+F1` itself (the negative knowledge D60 established), and the compositor owns the VT
the switcher has to leave. So the walk drives itself: the switcher runs in the background on
the same session (`/tmp/vt-walk.sh`), sleeps 20 s for the client to settle, then activates the
agent's session and back three times, 8 s away and 15 s back each cycle. The compositor ran
`./scripts/tinywl.sh --drm --card /dev/dri/card1 --stats 5 --launch weston-simple-shm`, so
every cycle left snapshots on both sides of the switch.

| | t | frames | flips | sequence | cb | fds | switches | seatclosed | lost |
|---|---|---|---|---|---|---|---|---|---|
| before cycle 1 | 15s | 866 | 866 | 866 | 864 | 25 | 0 | 0 | 0 |
| away 1 | 20s | 898 | -- | -- | 896 | 14 | 1 | 1 | 0 |
| back 1 | 30s | 1232 | 331 | 331 | 1230 | 25 | 1 | 1 | 0 |
| away 2 | 40s | 1743 | -- | -- | 1741 | 14 | 2 | 2 | 0 |
| back 2 | 60s | 2504 | 741 | 741 | 2502 | 25 | 2 | 2 | 0 |
| away 3 | 65s | 2588 | -- | -- | 2586 | 14 | 3 | 3 | 0 |
| back 3 | 91s | 3776 | 1186 | 1186 | 3774 | 25 | 3 | 3 | 0 |

`flips` and `sequence` are per scanout, so they restart at each enable and are omitted on the
lines taken while the screen is away; `frames` and `cb` are cumulative, which is why they are
the ones to read across a switch.

**Item 2's three claims, one at a time.**

*No leaked descriptors.* `fds=25` before, `14` while away, `25` again after, three times, with
`seat=10 -> 0 -> 10` and `input=9 -> 0 -> 9` naming the owners. That is D86's fix read from the
outside: before it the same walk climbed 34 -> 53 -> 72, and the snapshots taken while away show
the seat's devices genuinely closed rather than merely forgotten.

*Display restored.* Each switch back logs `HDMI-A-1 is on again at 3840x2160` and the frames
that follow are painted into a fresh scanout. The restore comes through the *hotplug* path,
not only the enable path: `cables=` increments once per switch back because the kernel re-probes
the connector after the modeset (the benign reprogram D84 noted). Worth knowing for the next
walk that does not restore -- the enable path is not the only thing to look at.

*Clients intact.* The animated client never missed a frame it was told about: `flips = sequence`
on every post-switch line (331/331, 741/741, 1186/1186), `cb` tracking `frames` with the constant
lag of two that the frames before the client connected account for, and 60.2 fps in every
five-second interval including the ones containing a switch. A client whose callback had been
lost would show `cb` frozen and `frames` climbing; that did not happen once.

**D90 on hardware.** `seatclosed` equals `switches` on all three cycles: every teardown found
the card's descriptor already closed by the seat before the disable hook ran (D86's ordering),
which is the state that used to produce five EBADFs per switch, collected and then signalled
into `session-callback-errors` where nothing read them. `lost=0` in this run, against exactly one
lost frame per switch in the earlier 25-second walk: whether the in-flight flip completes before
master goes is a race, and D84 counts either answer.

**What this does not do.** It does not reproduce D86's second defect. Three cycles with three
switches and the client animating throughout produced no stall, so `frames=483 flips=20` remains
*unexplained* rather than fixed. D90 removed one plausible cause from the list (a teardown
that failed five times on every switch) and D91 made the other class visible as `cb`; neither is
evidence that the stall is gone. Item 2 is signed off on this walk's evidence, not on that one-off
being understood, and the gap is
recorded here so a future stale screen starts from it instead of from a rerun. It is also three
cycles, not the twenty the checklist asks for, and no screenshot was taken.

**The lesson.** A walk needs its switches driven from a session that is not the one losing the
screen. Once that was moved into a background loop, a fiddly manual sequence became ninety
seconds of numbers on both sides of every switch -- and the numbers, not the walker, said the
descriptors were flat and the client was intact.

## D93 — Two switch-path suspicions, tested and cleared

**Date:** 2026-11-29
**Status:** open question narrowed, not answered: the stall is not in the path the suite can
model.
**Slice:** phase 4 -- chasing D86's unexplained `frames=483 flips=20`

D92's walk did not reproduce the stall, so the next step was to stop reading the same code and
test the two mechanisms reading had suggested. Both are now ruled out by a test each.

**1. A client that commits while the screen is away.** The scenario in one test: two frames with
a mapped client surface (both scanout buffers painted), the seat disabled with the client's
frame callback pending, the client redraws and commits *during* the window, the seat enabled
again, three frames rendered. The result: two flips, three callbacks, and the pixels the client
committed while away are the pixels on the screen. The third frame legitimately presents nothing
-- the first frame after an enable paints whole into a fresh buffer, the second repairs the other
fresh buffer by copying it, and the third has nothing left to show. That the third frame does
*not* flip is the exact case the statistics line cannot tell from a stall, which is why D91
counts callbacks; here the callbacks keep coming, so the client is not stuck.

**2. The kernel's re-probe after our own modeset.** This was the one path the card takes that the
fake did not: every switch back in D92's walk logged one cable change and reprogrammed the screen
(`cables=` +1 per cycle), which means the poll compared its key against a connector that the
kernel had re-read *after* our program call. That makes "enable an output that already has a
screen" the ordinary path at a switch back, and an enable that replaced a live scanout without
closing it would be a CRTC's saved state and a set of framebuffers nobody would ever destroy. It
does not: the test reprograms a live screen and finds the old scanout closed, its framebuffers
returned to the card, and the new mode programmed. No leak, and no stall.

**What is left.** The parts of the machine the suite does not have: a real client process that
blocks in the protocol rather than being simulated, and a real flip that can be *lost* (D84's
EACCES race) with a real vblank behind it. Both are cheap to give it on the card, so the next
step is a harder walk rather than more code: `/tmp/vt-stall.sh` (eight cycles, twenty seconds
away each, `--stats 2`, `TINYWL_FRAME_LOG` on, `weston-simple-shm` animating) and
`/tmp/analyse-walk.py`, which reads the log one enabled window at a time -- `sequence - flips`
should stay 0 or 1 inside a window and `cb - frames` should stay constant, and growth in either
is the answer.

**Evidence.** Two new tests, 563 total, 0 failed. Neither test is decoration: the first is the
defect's own scenario as faithfully as a fake card can stage it, and the second pins the
reprogram path that the card takes once per switch and that nothing had asserted before.

**What this does not do.** It does not explain `frames=483 flips=20`, and it does not say the
stall is gone. It removes two candidates, which is worth exactly what a removal is worth: the
next attempt must involve the client process and the flip path, not the compositor's bookkeeping.

**The lesson.** "Not reproducible in the model" is a result. It says the answer lives in the part
of the machine the model does not contain -- a real process that can block, a vblank that can
refuse -- and that is a shorter list than the code was.

## D94 — The stall did not reproduce, and what that leaves behind

**Date:** 2026-11-29
**Status:** closed as *unreproduced*: eleven switch cycles on the card and three staged
scenarios in the suite, none of which stalls. Instrumented for the next one.
**Slice:** phase 4 -- closing the chase that D93 narrowed

D86 recorded the defect as `frames=483 flips=20` with a stale screen. The chase since has
produced no second sighting, and the useful result is what it ruled out.

**What was tested, and passed.**

| scenario | where | result |
|---|---|---|
| a client commits while the screen is away, then the switch back | suite | 2 flips, 3 callbacks, the committed pixels on screen |
| an enable on a live screen (what the card does once per switch back -- `cables=` +1) | suite | the replaced scanout is closed, its framebuffers returned |
| D84's lost flip, then the switch, then a client's commit | suite | flips resume, the committed pixels are on screen |
| three cycles, 8 s away, 60 fps client | card (D92) | `flips = sequence` in every window, `cb` flat |
| eight cycles, 20 s away, 60 fps client, frame log on | card | `seq-flips = 0` in all nine windows, `cb-lag` constant at 2, `fds=26`, `seatclosed = switches = 8` |

Eleven automated cycles, 196 s of time away from the screen, at every phase of the flip clock
the sleeps could land on. The compositor presented every frame it prepared in every one of them.

**The one asymmetry left.** The manual run that first showed `lost=1` per switch has no
counterpart in the automated walks, which lost nothing: a *lost* frame needs the kernel to drop
master in the microseconds between the draw and the queueing of its flip, and a flip already
queued completes even after master goes. A lost frame is also the only state that forgets the
buffer history (D84) at the same moment the screen changes hands, which is why it was worth
staging -- and the staged version recovers.

**What a recurrence now looks like.** The instruments are in place and cost nothing: `cb=` in
the statistics line (D91) and `seatclosed=` (D90), plus `TINYWL_FRAME_LOG` for the frame in
question. For a run that switches, read one *window* at a time -- flips and sequence restart at
every enable, so a window is the only span where `sequence - flips` means anything -- and the
reading is `sequence - flips` at the window's end (0 or 1 is an empty frame; growth is a stall)
beside the `cb - frames` lag (constant is healthy). `/tmp/analyse-walk.py` does exactly that on
a log, and `/tmp/vt-stall.sh` produces one in five minutes; both stay out of the tree because
they are probes, like the rest of `/tmp`.

**What this does not do.** It does not explain `frames=483 flips=20`, and it does not say the
stall cannot happen: it says the two plausible mechanisms and one unlikely one are not it, and
that eleven cycles of the ordinary stress do not produce it. Gate item 2 was signed on D92's
evidence, not on this. If a stale screen comes back, the log from it will say which end to pull
on, and the next decision should start from that log rather than from this entry.

**The lesson.** When a defect will not reproduce, the deliverable is not another run: it is the
instrument that will speak when it happens, the recipe for reading it, and a written record of
what has already been ruled out so the search does not start over at the top.

## D95 -- A dma-buf becomes a framebuffer, and the card is asked first

**Date:** 2026-11-29
**Status:** accepted and measured on `card1`: **53 checks, 0 failed** in the no-master gate,
and this card will name a linear XRGB dma-buf as a framebuffer.
**Slice:** phase 5, step 5g -- direct scanout, starting with the question that decides its shape

Phase 5's exit gate asks for "direct scanout for a fullscreen 1080p client, disengaging on
popup". Nothing in D83's slice could do it, and the reason is two ioctls deep: this code could
*export* a GEM handle as a dma-buf (`DRM_IOCTL_PRIME_HANDLE_TO_FD`, for the GL renderer's import)
but could neither take the other direction nor name a framebuffer with a format. A client's
buffer is only scannable if it can become a `drmModeAddFB2` framebuffer, and `ADDFB2` is a
different call from `ADDFB`: it takes a fourcc and per-plane handles/pitches/offsets, and with
`WithModifiers` a layout, where `ADDFB` takes a depth and a bits-per-pixel.

**What landed.** `DRM-IMPORT-DMABUF` (`PRIME_FD_TO_HANDLE`), `DRM-RELEASE-DMABUF-IMPORT`
(`GEM_CLOSE`), and `DRM-ADD-FRAMEBUFFER2` (both ADDFB2 forms, with an optional `MODIFIER` and an
`OFFSET` for a plane inside a larger allocation) -- generics over a device, so a recording device
answers them instead of the kernel (D85's rule). Plus `DRM_FORMAT_MOD_LINEAR`, because a linear
buffer may still have to say so.

**What the card said.** The gate's new clause exports the connector's own dumb buffer and imports
it straight back, then names it both ways:

| | |
|---|---|
| export | descriptor **6** for a 3840x2160 XRGB buffer, pitch 15360 |
| import | GEM handle **1** -- and that is `DRM-EXPORT-DMABUF`'s own handle: **the same GEM object** |
| ADDFB2 | fourcc `0x34325258` (XR24) names framebuffer **163** |
| ADDFB2 + explicit `LINEAR` modifier | framebuffer **163** again |

So this driver will scan a dma-buf that arrived as a descriptor, which is the whole architectural
question: direct scanout is a plumbing slice here, not a redesign. Nothing was set on a CRTC, the
connector's state in `/sys` is identical before and after, and the descriptor count is flat.

**The fact worth keeping.** Importing a buffer *this device exported* hands back the same handle
number, because it is the same GEM object and the kernel has one reference count for it. "Close
what you opened" is therefore wrong for PRIME on a single device: closing that handle would
empty the scanout buffer still being flipped. The probe compares the two handles and only closes
one it created, and that rule belongs to the caller that will import a *client's* descriptor --
where the handle is genuinely new, because the memory came from another process.

**What this does not do.** It does not assign a plane, does not touch a client's buffer, and does
not make direct scanout happen: it answers the question that decides how the rest is written.
A GPU client's buffer is the real subject and it is not linear -- `IN_FORMATS` and
`IN_FORMATS_MODIFIERS` say which layouts the plane accepts, and reading those blobs is the next
step, because "ADDFB2 accepted LINEAR" says nothing about a tiled or compressed buffer and a
toolkit will hand us one. Other formats (ARGB, and the YUV formats a video client exports) are
the same question asked again, and `vkcube`'s modifier is the one that will actually arrive.

**The lesson.** Ask the card before building the machinery around it. This cost one gate clause
and answered in seconds what a plane-assignment slice would have discovered after the plane code
was written: the import path works, the modifier path works, and the trap is a handle that is
shared rather than new.

## D96 -- What the plane will scan, not just sample

**Date:** 2026-11-29
**Status:** accepted and measured on `card1`: **55 checks, 0 failed** in the no-master gate,
and the primary plane accepts six tiled layouts for XRGB8888 on this card.
**Slice:** phase 5, step 5g -- the second question direct scanout has to answer

D95 proved a dma-buf can become a framebuffer. What it could not say is *which* dma-bufs: a
plane that samples XRGB8888 (a property enum, D83) is a different statement from the layouts
that fourcc may arrive in, and a GPU client's buffer arrives tiled and compressed, with a
modifier as the only description of how to read it. Naming a framebuffer over a layout the
plane cannot scan does not fail -- it scans the wrong bytes, which is D54's fill-rect bug and
D87's shear in a third coat.

**What landed.** `DRM-PROPERTY-BLOB-OCTETS` (the read side of `drmModeGetPropertyBlob`; the
code could only *create* blobs), `DRM-PARSE-IN-FORMATS`, `DRM-PLANE-IN-FORMATS` and
`DRM-FORMAT-SUPPORTED-P`, plus `DRM_FORMAT_MOD_INVALID`. The parser is pure and the blob read
is a generic, so the awkward half is a unit test rather than a hardware run.

**What the card said** (plane 60, the CRTC's primary, read without master):

| | |
|---|---|
| formats | **20**, XRGB8888 among them |
| modifiers | **9** in total |
| LINEAR | listed explicitly for XRGB8888 |
| MOD_INVALID | **not** listed |
| tiled XRGB8888 | `0x0200000000513901`, `0x0200000000413901`, `0x0200000440517901`, `0x0200000440417901`, `0x0200000000401901`, `0x0200000000000901` |

So a GPU client on this card has six tiled layouts besides linear that the plane will scan, and
the direct-scanout decision is a lookup against this table rather than a guess. `ADDFB2` with no
modifier is still accepted (D95 measured framebuffer 163), which is the implicit-linear form and
a *different* question from "is MOD_INVALID in the table".

**The check I got wrong, kept as the finding.** The gate first asserted that the table lists
`DRM_FORMAT_MOD_INVALID`, because that is what "no modifier at all" means in the format-modifier
structure -- and this driver does not list it. The check failed, the driver was right, and the
assertion became a recorded measurement: whether a driver lists INVALID is its own choice and not
a defect. The same thing happened one level down: the parser's unit test failed on first run
because the fixture asked for format index 2 through `offset 1` and wrote bit `1` -- which is
index 1 -- so the test was wrong and the parser was right. Both are the same lesson in two
places: an assumption about a table is not a measurement of it.

**What this does not do.** No plane is assigned, no client's buffer is imported, and direct
scanout does not happen yet. `IN_FORMATS_MODIFIERS` (the older standalone modifier list some
drivers expose instead of the combined blob) is not read -- the combined blob is what an atomic
plane reports, and the fallback is "no IN_FORMATS, so assume nothing", which is the honest answer
for a driver that cannot describe itself. YUV formats are in the table and unused: a video
client's buffer will bring a layout and a colour encoding with it, and neither is handled.

**The lesson.** Two questions that read alike are not: "may this plane sample this format" and
"may it scan this format in this layout". The first is an enum on a property, the second is a
table with a bitmask whose offsets exist because more than 64 formats can be listed. Ask the
second one before promising a client that its buffer can go straight to the screen.

## D97 -- Direct scanout is a list of refusals

**Date:** 2026-11-29
**Status:** accepted and tested: **570 tests, 0 failed**. The rule and its inputs exist; the
plane switch that uses them does not yet.
**Slice:** phase 5, step 5g -- "engages for a fullscreen client, disengages on popup"

The gate's sentence is short and its consequence is not: a frame that composites is never
wrong, while a frame that hands a client's buffer to a plane can be wrong in a way pixels do
not recover from (a tiled layout read as packed is a mosaic, not a warning; an uncovered edge
is a hole). So the decision has one shape -- everything is a refusal until it is certainly
true -- and the engaging case is what is left over.

**What landed.** `DRM-PLANE-IN-FORMATS` became a generic so a recording device answers it;
`DRM-OPEN-SCANOUT` now keeps the primary plane's table on the scanout (`DRM-SCANOUT-IN-FORMATS`,
`DRM-SCANOUT-MODIFIERS`), read once at open instead of per frame; and
`VT-DIRECT-SCANOUT-CANDIDATE` answers `(values BUFFER ITEM)` or NIL for one frame.

**The refusals, each one a wrong picture avoided.**

| refusal | what would go wrong |
|---|---|
| more than one thing drawn, popups and the switcher included | the compositor has something to draw over the client |
| the item does not start at (0,0) or does not cover the output | the edge is background only a composite can paint |
| the buffer is not a dma-buf (`render:dmabuf-buffer`) | shared memory has no layout to name to a plane |
| the buffer has alpha | what is behind it is the compositor's to draw |
| the format/modifier pair is not in the plane's `IN_FORMATS` | the scan shows the wrong bytes (D96) |
| the screen is not atomic (no plane) | nothing to point a client's framebuffer at |
| the pointer is visible and the scene has to paint it | the pointer disappears from a direct frame |

**Evidence.** Five new tests, 570 total, 0 failed: the fullscreen opaque case engages and names
that client's own buffer and item; then, one condition at a time, a tiled modifier the table
never listed, a format it never listed, a non-opaque buffer, a legacy screen, a scene-painted
pointer, ten uncovered rows, a window one pixel off the corner, a second window arriving, and a
shared-memory fullscreen client all answer NIL.

**Three fixture errors, one of them worth keeping.** The tests first failed because the scanout
had no format table (the fake card opens on the legacy path, so the fixture has to fill in what
a real atomic open would have read), and because the output's *size* in the fixture was the
fake card's mode (1024x768) while the compositor was 200x150 -- so a client that covered the
compositor covered nothing as far as the rule was concerned. On hardware those two are equal by
construction, which is exactly why the fixture could get it wrong and no run would notice: the
compositor's size is what a client must cover, and the CRTC's mode is only supposed to agree.

**What this does not do.** No frame is presented directly yet: the flip still goes to our own
dumb buffer, so the candidate is asked and nothing acts on it. That is step three and it is the
part that changes what is on screen -- it needs `drm-scanout-present-framebuffer` (a flip naming
*any* framebuffer, not our next buffer), an import that lives as long as the client's buffer is
attached, and the full repaint that must follow every disengage (our buffers hold a frame the
screen has not been showing). It also does not yet run against a real GPU client: `vkcube` is
the one that will bring a tiled modifier, and that is a hardware walk.

**The lesson.** For a path whose failure mode is a wrong picture rather than an error, write the
refusals first and the engaging case as what remains. Every line of the predicate above is a
condition somebody will eventually remove as "too cautious" -- so each one carries the picture
it prevents, which is the only argument that survives contact with a performance number.

## D98 -- A frame that shows a client's buffer, and the one that takes it back

**Date:** 2026-11-29
**Status:** accepted and tested: **572 tests, 0 failed**; gate 55 checks, 0 failed; purity clean.
Not yet run against a real GPU client (that is `vkcube` on the card).
**Slice:** phase 5, step 5g -- direct scanout, acting on D97's decision

D97 wrote the decision and nothing used it. This is the frame: when the decision engages,
the import of the client's dma-buf is named to the CRTC and flipped to, and the screen shows
the client's memory rather than a composite of it.

**What landed.**

- `DRM-SCANOUT-PRESENT-FRAMEBUFFER` -- a flip naming *any* framebuffer id, on both the atomic
  and legacy paths. It sets `DRM-SCANOUT-FRONT` to **NIL**, which is the honest answer: the
  index says which of *our* buffers the display is reading, and a direct frame is none of them.
- `ENSURE-VT-DIRECT-FRAMEBUFFER` / `RELEASE-VT-DIRECT-FRAMEBUFFER` -- the import's lifetime is
  the *screen's*, not the frame's: a descriptor is imported and named once while the client's
  buffer is what the plane shows, and both are given back when it stops being. A refused
  `ADDFB2` after the plane's own table said yes (a driver disagreeing with itself) drops the
  import and composites.
- `VT-OUTPUT-PRESENT-FRAME` -- the one call the presenter makes: the direct flip when D97
  allows it, `VT-OUTPUT-PRESENT` otherwise, with the lost-frame behaviour unchanged (D84).
- **Both transitions forget the buffer history** (`FORGET-VT-SCREEN-CONTENTS`): while the plane
  shows a client's memory, our buffers are not a description of the screen, so the first
  composited frame after the screen comes back paints whole -- the rule a lost frame gets.
- The frame log says `direct=t` on exactly the frames that were direct; the statistics line
  carries `direct=` beside `switches=`/`lost=`.

**The bug the test found.** `DRM-SCANOUT-NEXT-BUFFER` computed `(1+ front)` and crashed on the
first composited frame after a direct one, because `front` is NIL by design now. It answers
buffer 0 when the screen is showing none of ours: nothing is being read, so any will do, and 0
is the one `OPEN-SCANOUT` left programmed.

**One correction to D97.** The predicate required `DRM-SCANOUT-ATOMIC-P`; the requirement is
the *plane*, which is what carries the `IN_FORMATS` table the decision is made against. A screen
with no plane object is the legacy path, where a layout cannot be checked and direct scanout is
therefore not offered -- but that is the table's absence, not the commit call's.

**Evidence.** Two new tests (572 total). The first drives the presenter with a fullscreen
dma-buf client: the descriptor is imported once, named with the client's own width, fourcc,
stride, offset and modifier, and flipped to; `front` goes NIL; a second window ends it, the
framebuffer and the import are released, and the history is empty; nothing imports again while
something else is on screen. The second pins the log's shape both ways -- `direct=t` present on
a direct frame and absent (not false) on a composited one, with the front index rendered as
unknown rather than crashing.

**What this does not do.** It has not run against a GPU client: `weston-simple-shm` is shared
memory, which can never be a direct scanout, so the first real subject is `vkcube` and the first
real check is on the card. It also can never engage on a pixman session -- the pixman renderer
refuses to draw a dma-buf and the protocol is not advertised, which is D72's rule working, and
it means this feature waits on the GL renderer being the one in use. No damage-clip reporting to
the kernel, no async flips, no in-fence commits: those are D83's remaining leftovers and each is
its own slice.

**The lesson.** Making the screen show a client's memory is a change to *whose* buffer the
display is reading, so every piece of state that assumed "it is always one of ours" has to be
asked again -- here, the front index and the buffer choice, and the frame history that no longer
describes the screen. The test that found the crash was the one that walked the transition in
both directions, which is why it is worth writing the disengage path even when the engage path
is the interesting one.

## D99 -- The pointer can be a client's dma-buf, not a copy of it

**Date:** 2026-11-29
**Status:** accepted and tested: **574 tests, 0 failed**; gate 55 checks, 0 failed. The plane
commit itself is unexercised without a card -- see what this does not do.
**Slice:** phase 5, step 5h -- D83's dma-buf cursor, which D95/D96/D98 unblocked

D83 refused this in one sentence: a dma-buf cursor "needs a GEM handle and a framebuffer over
the client's buffer, and a lifetime to argue about". Both halves now exist -- the import and
`ADDFB2` with format and modifier (D95, D96), and a lifetime rule that arrives with them (D98) --
so the refusal is out of date rather than wrong.

**What landed, in three pieces.**

1. `DRM-SCANOUT-COMMIT-CURSOR-FRAMEBUFFER` -- the cursor plane's commit with a *given*
   framebuffer: `SRC` is the image's own size and `CRTC` the size it should appear at, so a
   24x24 pointer is sampled from a 24x24 corner of the client's allocation and scaled by output
   scale and buffer scale the same way the copied path was. Blocking, for `COMMIT-CURSOR`'s
   reason (two nonblocking commits on one plane are EBUSY, D83).
2. `VT-CURSOR-IMAGE` answers a fourth shape, `:DMABUF` beside `:BUFFER` (shm), `:OCTETS` (our
   arrow) and NIL (draw it in the frame): the client's buffer, its pixel size, its buffer scale
   and its hotspot -- the same six numbers the shm path gives, so the geometry below is one code
   path and not two.
3. `ENSURE-VT-CURSOR-FRAMEBUFFER` / `RELEASE-VT-CURSOR-FRAMEBUFFER` -- imported once per image,
   released when the image changes or the output disables, in its own slots so the pointer and
   a direct-scanout frame can be different clients' memory at once.

**What is unchanged, deliberately.** Every refusal still answers `:SCENE`, so the frame paints
the pointer: no cursor plane, an image larger than the plane, a refused import or `ADDFB2`, a
turn transform (which still keeps the composited path). A refusal in this area must not cost a
session, and `VT-OUTPUT-CURSOR-ERRORS` already counts the ones the kernel makes (D83).

**Evidence.** Two new tests (574 total). The first pins the shape: a dma-buf pointer answers
`:DMABUF` with the client's own buffer, its 24x24 size, its scale 2 and its hotspot -- not the
arrow, not `:BUFFER`. The second pins the lifetime: the descriptor is imported once, named in
ARGB8888 (the format a pointer has transparency in) with the stride and offset its plane
carries, asking again returns the same framebuffer with no second import, and releasing gives
the import back. The recording device answers the import and `ADDFB2`, so both are asserted
without a card.

**What this does not do.** The `:PLANE` show path -- the commit that actually puts a client's
dma-buf on the cursor plane -- is **not** covered by a test: `DRM-SCANOUT-COMMIT-CURSOR-FRAMEBUFFER`
makes raw atomic ioctls, and the recording device cannot answer `DRM_IOCTL_GET_CAP` for the
plane's maximum cursor size, so the fit check refuses before the commit is reached. That is the
same gap `COMMIT-CURSOR` has had since D83, and the honest cure is the one this project keeps
choosing: make those commits generics and give the recording device recording versions. Until
then the pointer's GPU path is a hardware check: a GTK or Vulkan client setting a dma-buf cursor,
`cursor=plane` in the frame log and `cursor=` uploads *not* climbing. Also not done: no in-fence
on the cursor commit, no async cursor motion (still two syscalls per motion), and a turned
cursor image still composites.

**The lesson.** A refusal that names its reason is worth more than one that does not: D83 wrote
"needs a GEM handle, a framebuffer and a lifetime to argue about", and eighteen decisions later
two of those arrived for another reason and the third was already written down. The refusal was
a to-do list that aged into a design.

## D100 -- `--launch` takes the rest of the command line

**Date:** 2026-11-29
**Status:** fixed and tested: 574 tests, 0 failed.
**Slice:** the first hardware attempt at direct scanout (D98), which never got a client

The first attempt to see direct scanout on the card used the command the note recommended:

    ./scripts/tinywl.sh --drm --card /dev/dri/card1 --gl --stats 5 --launch "weston-simple-egl -f"

and nothing appeared.  The log said why in one line, which is the only reason this is a
five-minute fix rather than a mystery:

    wayland-server [info] started "weston-simple-egl -f" (pid 30799) on tinywl-1
    tinywl-launch: line 1: exec: weston-simple-egl -f: not found

`--launch` took **one word** and passed it to the launcher as a single element, and the launcher
`exec "$@"`s its list faithfully -- so the whole string went to `exec(2)` as a file name.  The
launcher was right, the parser was narrow, and the compositor was fine: `frames=1` for the whole
run because there was never a client to draw.

**The fix.** `--launch` now consumes the rest of the command line, which is what a launcher
flag means everywhere else (`exec`, `env`, `xterm -e`).  It stays a vector, not a shell string:
no quoting, no redirection, no expansion -- a client with options is a client, not a script.  The
usage line says `--launch CMD [ARG...]` and a `--launch` with nothing after it is now an error a
person can read rather than a session with no client.

**Evidence.** The parser test asserts that `--launch weston-simple-egl -f --stats 5` gives the
client `("weston-simple-egl" "-f" "--stats" "5")` -- including an argument that looks like one of
ours and must not be parsed as one -- and that a bare `--launch` signals.  574 tests, 0 failed.

**What this does not do.** It does not make the client fullscreen or direct: that is the run the
fix unblocks.  And the log from this attempt is worth keeping for one number -- with `--gl` the
compositor's RSS was **278 MB against 149 MB** without it, which is the EGL context and Mesa's
own mappings, measured before any frame was drawn.

**The lesson.** A launcher that swallows its child's diagnostics makes this failure look like a
compositor that draws nothing; the comment in `LAUNCH-CLIENT` says exactly that, and it earned
its keep here on the first run.  The other half: a flag that takes one word where every other
tool takes the rest of the line is a defect its own help text cannot describe, so `--launch CMD`
was documented as if it worked.

## D101 -- Say which way the screen is programmed

**Date:** 2026-11-29
**Status:** added and tested (574 tests, 0 failed); the line answered a question on its second run.
**Slice:** the hardware attempt at direct scanout (D98) that did not engage

D98's first run on the card with `weston-simple-egl` drew 859 frames at a steady flip rate
(`flip=ud` on every one, no lost frames, no stalls) and never once said `direct=t`.  The frame
log says why, in two fields:

| evidence | meaning |
|---|---|
| `cli=0,0,250,250` on 856 of 859 frames | the client's surface is **250x250**; `-f` was asked for and ignored |
| `cursor=frame` on **all** 859 | the pointer is painted into the frame, so no cursor plane is in use |

Both refuse by design (D97): the buffer does not cover the output, and a pointer the scene has
to paint is a reason to composite.  And both trace back to one unanswered question -- *did this
screen take the atomic path?*  The atomic path is what reads the plane list, the plane's
`IN_FORMATS` and the cursor plane; the legacy `SETCRTC`/`PAGE_FLIP` fallback carries none of
them, so every plane-shaped feature is silently absent.  `DRM-SCANOUT-ATOMIC-NOTE` has held the
reason since D83 -- and nothing logged it.

**What landed.** `LOG-SCREEN-PATH`, called when the output opens and again whenever a cable
change reprograms it, writing one line:

    tinywl: screen by atomic commits
    tinywl: screen by legacy SETCRTC/PAGE_FLIP (the driver has no atomic commits)

That line is the difference between "the cursor plane does not work" and "this run never had a
cursor plane", and it is the reason the next run is worth thirty seconds.

**The second finding, and it is a feature gap rather than a bug.** Nothing in the tree maps
`xdg_toplevel.set_fullscreen` to anything: the server's method logs `set_fullscreen ignored: no
layout yet` at `:debug` and returns, on purpose, since phase 3 had no output layout.  So a client
that asks for fullscreen stays whatever size it was, which is why `weston-simple-egl -f` is a
250x250 window.  Direct scanout's first clause -- "a fullscreen client" -- needs that implemented:
the request recorded on the toplevel, a policy hook dispatched on the surface (D7's pattern, as
popups do), a configure carrying the `fullscreen` state at the output's size, and unset restoring
the size.  That is its own slice and the natural next one.

**What this does not do.** It does not implement fullscreen, and it does not put the pointer on
the plane: it makes both visible.  Until the line says `atomic commits`, `cursor=plane` and
`direct=t` cannot appear at all, whatever the client does -- and that is worth knowing before
anybody reads a frame log looking for them.

**The lesson.** A fallback that works is a feature set that disappears quietly; D83 wrote that
down after the atomic capability probe was read backwards, and the same shape recurred here with
nothing logging the choice at all.  The evidence a fallback needs is one line, said once, in the
run it happened in.

## D102 -- The cursor plane's refusal says why, once

**Date:** 2026-11-29
**Status:** added and tested (574 tests, 0 failed); the reason itself is the next run's answer.
**Slice:** the hardware attempt at direct scanout (D98/D101) -- the pointer never reached a plane

D101's line answered half the question.  On `card1` the first program of the screen is refused
with `EINVAL` and falls back to legacy; a cable-change reprogram then succeeds atomically.  But
the frame log from the same run says `cursor=frame` on **all 645 frames**, including the ones
after that atomic reprogram -- so the cursor plane is either absent or refusing, and it has been
refusing silently since D83.

`VT-OUTPUT-SYNC-CURSOR` catches a `DRM-ERROR`, counts it in `VT-OUTPUT-CURSOR-ERRORS`, hides the
plane best-effort and answers `:SCENE` so the frame paints the pointer -- which is the right
behaviour (a refused pointer must not cost a session) and the wrong evidence, because the counted
refusal was never printed and never in the statistics line.  So "the pointer is composited" had
three possible causes with no way to tell them apart: no plane at all, a plane the kernel refuses,
or an image the plane cannot sample.

**What landed.** The first refusal is logged with its condition text, and the statistics line
carries `cursorerr=` beside `direct=`:

    tinywl: stats ... direct=0 cursorerr=17 seat=10 input=9 ...

One line and one field, both cheap in a run that happens anyway.  A non-zero `cursorerr` with
`cursor=frame` means the plane exists and will not take the pointer -- a planeless screen would
stay at 0 -- and the logged condition names which property or rectangle the kernel objected to.

**What this does not do.** It does not fix the cursor plane, and it does not fix the `EINVAL` on
first program, which is the bigger of the two: with no atomic path there is no plane list, no
`IN_FORMATS` and therefore no direct scanout at all, whatever the pointer does.  Both are
diagnosed on the next run rather than guessed at here.

**The lesson.** A refusal that is caught, counted and not printed is a counter nobody reads. D84
learned this for lost frames (`lost=` in the stats line), D90 for closed descriptors
(`seatclosed=`), D91 for callbacks (`cb=`) -- and the cursor plane, written in the same decision
that established the pattern (D83), was the one place the pattern was not finished.

## D103 -- A refused atomic commit prints the request

**Date:** 2026-11-29
**Status:** added and tested (575 tests, 0 failed); the refusal's cause is the next run's answer.
**Slice:** the hardware attempt at direct scanout -- the atomic path that will not run on card1

D101 said which path the screen took, D102 said whether the pointer reached a plane, and both
pointed at the same wall: `DRM-MODE-ATOMIC-COMMIT` answered **EINVAL** on this card for the first
modeset and for every cursor commit (`cursorerr=297` in five seconds), while `FB_ID`-only page
flips and the cable-reprobe modeset both succeeded.  EINVAL is the least informative errno the
kernel has: it names no property, no object and no value, and nothing in this code kept a record
of what the request asked for.

**What landed.** While a request is being built, `ATOMIC-SET` records each triple --
`(OBJECT-ID TYPE NAME VALUE)` -- and `ATOMIC-COMMIT` prints them oldest-first when the kernel
refuses:

    vt: the card refused an atomic commit (errno 22); it named: 60/plane CRTC_ID=114 60/plane
    FB_ID=163 60/plane SRC_X=0 ... 114/crtc ACTIVE=1 114/crtc MODE_ID=57 ...

A request *is* that list, so the refusal becomes a list to compare against what the objects say
they accept -- which is the comparison the gate already makes in the other direction.

Recording is a second variable (`*ATOMIC-COMMIT-WATCHING*`), not a trail bound to `NIL`, because
a trail that is bound records and a trail that is `NIL` does not: one special cannot say both.
Binding it happens in `WITH-ATOMIC-REQUEST`, so every commit path -- modeset, flip, cursor -- is
covered by construction, and a frame built outside one records nothing and allocates nothing.

**Evidence.** One new test (575 total): the trail captures both triples, `FORMAT-ATOMIC-COMMIT-TRAIL`
renders them in the order they were added rather than reversed, and a trail with nothing watching
stays empty.

**What this does not do.** It does not fix the EINVAL, and it will print nothing until the next
run on the card -- the whole point is that the answer should come from the kernel rather than
from more reading.  It also does not narrow the two candidates by itself: the list will show
whether a property is *missing* (an object named but a required property absent) or *wrong* (a
value the plane refuses), and those want different fixes.

**The lesson.** Errnos that carry no detail are not evidence; they are a request for some. Three
decisions in a row (D101, D102, D103) have been the same move at three depths -- make the silent
choice, the counted refusal, the unprintable request say what they are -- and each one cost a few
lines against a run that costs a person their screen for two minutes.

## D104 -- Take the screen the connector is already on

**Date:** 2026-11-29
**Status:** changed and tested (576 tests, 0 failed); the hardware answer is the next run.
**Slice:** the atomic modeset card1 refused with EINVAL -- first candidate, and the shape of the request

D103's trail printed the request the kernel refused, and the request is complete: the connector's
`CRTC_ID`, the CRTC's `ACTIVE` and `MODE_ID`, and the primary plane's `CRTC_ID`, `FB_ID` and both
rectangles, with `SRC_W=251658240` -- exactly `3840<<16` -- and `ALLOW_MODESET` already in the
flags.  So the refusal is not a missing property, a bad rectangle or a missing flag.

**What the request did show** is *which* CRTC it named: **114**.  The console's mode was on **108**
-- `HDMI-A-1`'s encoder is bound to 108, and the inventory says so.  `DRM-SCANOUT-CRTC` had
preferred an idle CRTC on purpose, "an idle CRTC is not stolen", which is right while another
compositor owns the card and wrong the moment this one holds master: moving a connector from 108
to 114 leaves 108 active with nothing attached, and that is an inconsistent atomic state -- the
kind `drm_atomic_check_mode` refuses.  It also explains the second observation exactly: the
cable-reprobe reprogram succeeded because by then the connector and the mode were somewhere the
kernel accepted, so no modeset was *needed* and nothing had to be validated.

**What changed.** The connector's encoder names the CRTC that drives it, so that CRTC is this
screen and taking it is not theft: `DRM-CONNECTOR-CURRENT-CRTC` reads it, and
`DRM-SCANOUT-CRTC` orders the choices as explicit `CRTC-ID` > *the screen it is already on* > an
idle CRTC > the first possible one.  A connector attached to none -- a cable just plugged in --
still gets an idle CRTC and leaves the busy ones alone, which is the case the old rule was for.

**Evidence.** Two tests replace the one that asserted the old preference: a connector whose
encoder is bound to a busy CRTC now takes that CRTC (and the helper reads the same binding), and
a connector bound to nothing still prefers an idle one.  576 tests, 0 failed.

**What this does not do.** It does not prove the EINVAL is gone: it is the strongest candidate the
trail supports, not a measurement.  If the next run still refuses, the same line will name the
CRTC -- 108 if this change took effect -- and the next candidates are the `MODE_ID` blob's
contents (a mode the driver does not accept, which the legacy `SETCRTC` path never has to hand
over as a blob) and the plane's format against the mode.  The cursor plane's 1030 refusals are
very likely a consequence of the modeset never having applied, and are worth re-reading only
after this one is settled.

**The lesson.** "Do not steal a CRTC another client is using" and "program the screen this
connector is already on" are the same rule at different times, and the code had only the first.
Both were written down as deliberate; only one of them was ever measured against a card this
process held master on.

## D105 -- The atomic modeset works on card1; the cursor plane is the last refusal

**Date:** 2026-11-29
**Status:** measured: **`screen by atomic commits` is now the first programming line on card1**, no
legacy fallback. The cursor plane still refuses with EINVAL (1138 times in 10 s).
**Slice:** direct scanout on the card -- D104's candidate, confirmed

D104 changed which CRTC is programmed -- the one the connector's encoder is bound to (108 here),
rather than an idle one (114) -- on the theory that moving a connector away while its old CRTC
stays active is an inconsistent atomic state.  The run confirms it: the modeset is accepted on
the first program, so the screen is atomic from the start, with the plane list, the plane's
`IN_FORMATS` and the cursor plane all present.  **That is the unlock**: `direct=` becomes
reachable at all, and `cursor=plane` becomes possible.

**What follows from it, in the same log.**  The primary plane on CRTC 108 is **68** (it was 60
for 114), the cursor plane is **103** (was 109), and the cursor plane is refused with EINVAL on
every frame -- 1138 of them, `cursorerr=897` at 15 s.  The request is:

    103/PLANE CRTC_ID=108 FB_ID=161 SRC_X=0 SRC_Y=0 SRC_W=1048576 SRC_H=1048576
              CRTC_X=0 CRTC_Y=0 CRTC_W=16 CRTC_H=16

**What is now ruled out, each by measurement rather than reading:**

| candidate | how it was cleared |
|---|---|
| the plane does not take ARGB8888 | gate: `the cursor plane takes ARGB8888` -- on the plane this request names |
| the plane is not 256x256 | gate: `the cursor plane's picture is 256x256` |
| the rectangles are malformed | `SRC_W=1048576` is exactly `16<<16`, `CRTC_W=16`, both from the same helper that works on the primary plane |
| the framebuffer is not ARGB8888 | created by `DRM-CREATE-DUMB :DEPTH 32` with `ADDFB` at 32/32, which is ARGB8888 (D83) |
| the CRTC is not ours or not active | it is the CRTC this scanout programmed atomically, one line earlier |
| the request omits a property | the trail prints every property the plane has |

So the remaining candidates are driver-specific requirements no property list can show: an
alignment or size rule amdgpu applies to a cursor framebuffer that vkms does not, or a plane
property with a default value the DM check rejects.  vkms accepting the identical request in
D83's clause 22 is now the anomaly to explain, not the evidence to trust.

**The next probe is a bisection, not a reading.**  On the first refusal, retry the same commit
`TEST_ONLY` in two shapes and log each errno: `CRTC_ID`+`FB_ID` alone, then adding the two
rectangles.  If the bare pair is accepted, the rectangles are the trigger and the numbers in
them are the subject; if it is refused too, the framebuffer or the plane is.  Two commits, one
run, and the answer is the kernel's.

**The lesson.** A fallback that has been working for months can be hiding a feature set that has
never once engaged, and the difference between "the cursor plane does not work" and "there has
never been a cursor plane in this run" was one log line (D101).  The chain here was four
diagnostics deep before a five-line behaviour change fixed the first half: log the path, log the
refusal, log the request, then change the one thing the request named that was wrong.

## D106 -- A refused cursor commit is bisected, not guessed at

**Date:** 2026-11-29
**Status:** added and tested (577 tests, 0 failed); the bisection line is the next run's answer.
**Slice:** direct scanout on the card -- the cursor plane, the last refusal (D105)

D105 cleared every candidate a property list can show and left two that it cannot: an alignment
or size rule amdgpu applies to a cursor framebuffer, or a plane property whose default the DM
check rejects.  Neither is a reading problem -- the request is already complete and printed --
so the next step had to be a measurement that splits the request in half.

**What landed.** On the *first* `DRM-ERROR` from a cursor commit, `DRM-SCANOUT-COMMIT-CURSOR`
(and its dma-buf twin) asks the card the same question twice with `TEST_ONLY`, which runs the
kernel's checks -- formats, sizes, resources -- and programs nothing:

    bare   CRTC_ID and FB_ID, no rectangles
    full   the same, plus both rectangles: the request that was refused

`DRM-SCANOUT-CURSOR-PROBED-P` is set before the probe runs, so the pair is asked once per
scanout rather than once per frame; the refusal repeats every frame and the answer cannot.  The
probe is wrapped in `IGNORE-ERRORS` and the original condition is re-signalled, because a
diagnosis that cannot ask must not cost the frame it was asked about -- the frame still falls
back to a painted pointer, exactly as D102 arranged.

`DRM-TEST-COMMIT` is the piece that had no name before: a commit as a *question*, answering the
kernel's errno instead of signalling it.  `ATOMIC-COMMIT` stays the piece that treats a refusal
as a fault.

**The line, and what each answer means.**

    vt: cursor bisection on plane 103, framebuffer 161: CRTC_ID+FB_ID alone accepted;
    with the rectangles errno 22 (Invalid argument) -- the rectangles are the trigger

Three verdicts, and the third exists because the naive reading of the second is wrong:

| bare | full | verdict |
|---|---|---|
| accepted | refused | the rectangles are the trigger |
| refused | accepted | the bare pair is refused for the size it omits |
| refused | refused | not the rectangles alone: the plane, the framebuffer, or the size the bare pair omits |

A bare pair names an enabled plane with **no size**, and a kernel is entitled to refuse that for
the size it lacks rather than for the pair itself -- so a refused bare probe clears nothing, and
the line says so instead of blaming the framebuffer.

**Evidence.** One new test (577 total) covers all three verdicts and the shape of the line: the
plane and framebuffer are named, an accepted probe prints `accepted` rather than a zero errno, a
refused one carries the kernel's number, and two refusals are not reported as "the rectangles
are the trigger".  `check-loads`: `loaded coppice`, no libwayland or libwlroots in the image.
`drm-gate`: 55 checks, 0 failed on `card1`.

**What this does not do.** It does not fix the cursor plane, and it changes nothing on the
success path: a commit that works makes no extra ioctl.  It also cannot run headlessly -- the
fake card answers no atomic ioctl at all (D99's gap), so the probe's own two commits are
unproven until the card answers; what is tested is the interpretation of them.

**The lesson.** "Ask the kernel again in a smaller shape" is a cheaper step than any further
reading, and it needed one new idea rather than a new mechanism: a commit whose *failure is the
answer* is not the same call as a commit that must succeed.  Naming that (`DRM-TEST-COMMIT`)
kept the bisection from turning `ATOMIC-COMMIT` into a function with a mode.

## D107 -- Both halves refused, so the sweep names plane, crop or framebuffer

**Date:** 2026-11-29
**Status:** measured the D106 answer, added the second-order bisection (578 tests, 0 failed);
the sweep's answer is the next run's.
**Slice:** direct scanout on the card -- the cursor plane, narrowed to three candidates

D106's bisection ran on `card1` (`/tmp/console6.log`) and answered **errno 22 for both
shapes**:

    vt: the cursor bisection on plane 103, framebuffer 162: CRTC_ID+FB_ID alone errno 22
    (Invalid argument); with the rectangles errno 22 (Invalid argument) -- not the
    rectangles alone: the plane, the framebuffer, or the size the bare pair omits

That is the verdict D106 wrote a line for: a bare pair names an enabled plane with no
size, so its refusal may be about the size it omits rather than about the pair, and the
line declines to blame the framebuffer.  1138 refusals a run, `cursorerr=1` logged once,
`direct=0`.

**Two facts from the card that the property trail could not show** (`/tmp` probe, no master,
script deleted by design -- it is a probe, not a gate):

| | primary plane 68 | cursor plane 103 |
|---|---|---|
| `IN_FORMATS` | 320 octets: 20 formats, 9 modifiers, LINEAR (0) explicit | 56 octets: **1 format (ARGB8888), 1 modifier (LINEAR)** |
| properties | + `rotation`, `COLOR_ENCODING`, `COLOR_RANGE`, three-value blend | **no `rotation`, no `alpha`**; blend has one value (pre-multiplied) |
| state at rest | — | `FB_ID=0 CRTC_ID=0` but `CRTC_X=554 CRTC_Y=2037 CRTC_W=256 CRTC_H=256` |

The last row is worth keeping: a disabled plane keeps its last rectangles, so a commit
that names all ten properties is the only safe kind (D83 already learned the other half
of that).

The middle row is the one that costs money: the cursor plane's picture is a single size
the driver names with `DRM_CAP_CURSOR_WIDTH/HEIGHT` -- **256x256 here** -- and this code
creates the plane's buffer at that size and then commits `SRC 16x16` out of it.  Every
other plane in this framework shows a *whole* framebuffer; the cursor plane is the only
one asked to crop, and it is the only commit the card refuses.  vkms taking the same
request (D83) is exactly what a driver without hardware cursor cropping rules would do.

**What landed.** The refusal now runs a second sweep, once, after the two shapes:

    whole    the same framebuffer at its own size (256x256) on the cursor plane
    primary  the same framebuffer, whole, on the primary plane -- which this run accepts

Between them the three candidates that differ from a working commit separate:

| whole | primary | verdict |
|---|---|---|
| accepted | — | the crop is the trigger: the plane takes the picture whole |
| refused | accepted | the plane refuses this framebuffer; the framebuffer itself is accepted |
| refused | refused | the framebuffer itself: format, layout or size |
| not asked | — | the sweep could not ask both questions, so nothing is cleared |

All four are `TEST_ONLY`; nothing is programmed, and the frame still falls back to a
painted pointer.  A probe that cannot ask answers `:unknown` rather than `NIL`, because
`NIL` here means *the kernel accepted it* and a silent failure must not read as an
acceptance.

**Evidence.** One new test (578 total) covers all four verdicts, including the `:unknown`
case.  Suite green; `drm-gate` unchanged at 55 checks.

**What this does not do.** It does not fix the cursor plane, and it does not test the
modifier.  The framebuffer comes from legacy `ADDFB`, which carries no modifier array at
all -- every source that could say what the kernel stores reads *linear*, and the cursor
plane lists linear, but `GETFB2` (the ioctl that would say it outright) is not in this
FFI, so "the layout is fine" is a reading here, not a measurement.  The sweep's
`primary` probe is what tests it by consequence: if a working plane takes this
framebuffer, the layout is not what the cursor plane is objecting to.

**The lesson.** A bisection that only splits one request tells you which half of that
request is wrong only if the two halves are both *valid shapes*.  `CRTC_ID`+`FB_ID` alone
is not a valid shape of any plane, so the split was one probe short of useful, and the
probe that was missing compared the refused request against the commit this run already
knows the card accepts.

## D108 -- The crop is the trigger; the next run tests the fix's own shape

**Date:** 2026-11-29
**Status:** measured the D107 sweep, added the last probe (579 tests, 0 failed); the answer is
the next run's.
**Slice:** direct scanout on the card -- the cursor plane, from "which thing" to "which number"

D107's sweep ran on `card1` (`/tmp/console7.log`) and named one of its three candidates:

    vt: cursor sweep on plane 103: the framebuffer whole accepted; the same framebuffer on
    the primary plane accepted -- the crop is the trigger: the plane takes the picture whole

So the framebuffer is not the problem (a plane that works takes it), the plane is not the
problem (it takes the same framebuffer whole), and the request's `SRC 16x16` out of a
**256x256** framebuffer is.  That is the one thing this framework does on the cursor plane
and on no other: every other plane shows a whole framebuffer.

`cursorerr` still climbs (598 / 899 / 1200 at 5 s intervals) and `direct=0`, so nothing else
in the run changed.

**Why this needed no new insight, only one more probe.**  D107's sweep moved two numbers at
once -- the crop *and* the destination size -- because the whole-framebuffer probe used the
plane's maximum (256x256).  "The crop is the trigger" is therefore true of the pair it
measured, and the remaining question is which half a fix has to change: if a framebuffer the
pointer's own size is accepted whole, the fix is *the framebuffer becomes the pointer*; if it
is refused, the cursor picture itself has a size rule and the crop was a coincidence.

**What landed.** A third probe on the same once-per-scanout refusal path: create a dumb
buffer exactly `SRC-WIDTH x SRC-HEIGHT` (the pointer's size), `ADDFB` it, commit it whole
`TEST_ONLY` on the cursor plane, destroy it.  Never mapped, so no pixel is touched, and
nothing is programmed -- but it is the *shape* a fix would commit, so the run that asks the
question also tests the fix in advance.  One line:

    vt: cursor picture at the pointer's size on plane 103: accepted -- so the framebuffer is
    the pointer: a crop of a larger one is what the plane refuses

Four answers, all named: accepted (the fix's shape works), refused (a small whole picture is
refused too, so the crop was not the only difference), `:not-needed` (the refused request
already showed its whole framebuffer -- nothing left to ask), and `:unknown` (the probe could
not ask; the fix is then not proven in advance).  A buffer created for a probe is destroyed
with it in an `unwind-protect`, so a refused question cannot leak a framebuffer.

**Evidence.** One new test (579 total) covers the four answers.  Suite green; `check-loads`
clean; `drm-gate` unchanged at 55 checks.

**What this does not do.** It does not change how the pointer is drawn: on this card it is
still painted into the scene every frame.  It also says nothing about a *scaled* pointer --
`DRM-CURSOR-PLANE-RECT` writes a destination size larger or smaller than the source when an
output or a client has a buffer scale, and if the plane insists the picture be shown whole
then scaling is refused for the same reason a crop is, which would leave those pointers
composited.  That is a consequence to measure, not to assume.

**The lesson.** A bisection is only as fine as its probes are *shapes somebody would commit*.
The whole-framebuffer probe was a shape no compositor ever sends -- it answered a real
question ("is the framebuffer bad?"), but the useful question was one step further: "is the
framebuffer I *should* be sending good?"

## D109 -- The rule is the picture's size; the sweep reads the plane's own table

**Date:** 2026-11-29
**Status:** measured the D108 probe, added the size and scaling sweeps (580 tests, 0 failed);
the table is the next run's answer.
**Slice:** direct scanout on the card -- the cursor plane, from "which number" to "which rule"

D108's probe ran on `card1` (`/tmp/console8.log`) and refused:

    vt: cursor picture at the pointer's size on plane 103: errno 22 (Invalid argument) --
    so the crop is not the only difference: a small whole picture is refused too

With D107's two answers beside it, the three measurements now read:

| framebuffer shown | where | answer |
|---|---|---|
| 256x256 of the cursor buffer, whole | cursor plane 103 | accepted |
| 16x16 of the same buffer (`SRC 16x16`) | cursor plane 103 | **EINVAL** |
| 256x256 of the same buffer, whole | primary plane 68 | accepted |
| a 16x16 framebuffer, whole | cursor plane 103 | **EINVAL** |

So the framebuffer is not the problem, the crop is not the problem, and the picture being
smaller than the plane's maximum *is*: **the cursor plane takes a picture of some size or
sizes between 16x16 and 256x256, and nothing in this code has ever asked which.**  The only
size ever offered whole was the maximum, which the driver names itself with
`DRM_CAP_CURSOR_WIDTH/HEIGHT`, and the stale plane state D107 found -- `SRC 256x256 ->
CRTC 256x256` -- says the last thing to use this plane also used it at full size.

**What landed.** Two more `TEST_ONLY` probes on the same once-per-scanout refusal path,
both asked in the run that prints them and neither programming anything:

  sizes   a whole ARGB8888 picture at 16, 32, 64, 128 and 256 square, plus the pointer's
          own rectangle; each buffer is created for the question, `ADDFB`ed, offered
          whole, and destroyed with the question
  scale   the plane's maximum picture shown at half its size, which is the one thing a
          per-size fix cannot answer: a pointer on a scale-2 output sends a destination
          that is not its source's size, whatever the buffer is

    vt: cursor whole-picture sizes on plane 103: 16x16 refused(22), 32x32 refused(22),
    64x64 accepted, ... -- the smallest whole picture this plane takes is 64x64
    vt: cursor scaling on plane 103: a 256x256 picture shown at 128x128 <answer> -- ...

The maximum is in the table on purpose: it is the control this run is already known to
accept, so a table with no acceptance at all is the table that says the probe is broken
rather than the card.  `:UNKNOWN` is a size the card would not be asked -- a buffer it
would not create is not a picture it refused, and the two must not be read as one.

**Evidence.** One new test replaces D108's (580 total): the table renders refused sizes with
their errno, accepted sizes plainly, names the smallest accepted one, distinguishes "not
asked" from "refused" and keeps a not-asked size out of the minimum; the scaling line says
accepted, refused and not-asked, and what each means for a scaled pointer.  Suite green;
`drm-gate` 55 checks, 0 failed.

**What this does not do.** It still does not put the pointer on the plane, and it does not
prove any particular fix.  What it decides is the *shape* of the fix: if the plane takes
sizes from some floor up, the cursor buffer becomes a square of that class with the pointer
image in the corner and the rest transparent, committed whole and positioned so the hotspot
lands under the pointer -- no crop, no scale, and the plane still owns the pointer.  If the
scaling probe is refused, scaled pointers have to stay composited, which is the honest
outcome and not a defect to hide.

**The lesson.** "Which of these three things is wrong" was the right question three probes
ago, and each answer narrowed the candidates instead of naming the culprit -- because the
culprit was a *number the code never asked about*, and the driver's own capability table was
the place to read it.  Ask the device what it accepts before designing the fix; the
alternative is a fix that changes two numbers and reintroduces the third.

## D110 -- The plane takes 64x64 and up; the sweep's own line was lying

**Date:** 2026-11-29
**Status:** measured: the rule is the picture's size, with a floor of 64x64 and scaling
allowed.  The probe's bookkeeping was wrong and is fixed (580 tests, 0 failed).
**Slice:** direct scanout on the card -- the last measurement before the fix

`card1` (`/tmp/console9.log`) answered, and the first line of the answer was wrong:

    vt: cursor whole-picture sizes on plane 103: 16x16 refused((22)), 32x32 refused((22)),
    64x64 refused((NIL)), 128x128 refused((NIL)), 256x256 refused((NIL)) -- the plane takes
    no whole picture at any size swept

**`refused((NIL))` is the bug, in the report and not in the card.**  The producer built each
entry with `(list width height errno)` -- three elements -- and the formatter read it as a
dotted pair, `(cddr entry)`, which for a three-element list is *the rest of the list*:
`(22)`, or `(NIL)`.  A non-empty rest is never `NULL`, so every size read as refused, and
`~D` rendered the one-element list as `(22)`.  The unit test passed because it built its
input as dotted pairs by hand: it tested the reader against a representation the writer never
produced.  Entries are three-element lists everywhere now, and the test uses the same shape.

**What the run measured, read through the double parens:**

| picture | answer |
|---|---|
| 16x16, whole | EINVAL |
| 32x32, whole | EINVAL |
| 64x64, whole | **accepted** |
| 128x128, whole | **accepted** |
| 256x256, whole | accepted (the control) |
| 256x256 shown at 128x128 | **accepted** |

So the cursor plane takes a picture -- and a destination -- of **at least 64x64 and at most
256x256**, and it **scales**.  That single rule explains every refusal of this run: the 16x16
arrow, the 30x30 pointer, the `SRC 16x16` crop (its *destination* was 16x16 too), and the
plane at rest with `CRTC 256x256`.

**It also retracts one thing D107 was confident about.**  "The crop is the trigger" was
measured with a 16x16 destination, which the floor explains by itself; no crop was ever
offered at a legal size.  Whether this plane crops at all is unknown, and the fix does not
need to know, because a pointer smaller than 64x64 cannot be shown by cropping anyway.

**What this does not do.** It does not put the pointer on a plane.  It does not decide
between the two shapes a fix can take -- a whole buffer at 1:1 with transparent padding, or a
buffer shrunk to the smallest legal square -- and it says nothing about a pointer larger than
256x256, which has to be scaled down or composited.

**The lesson.** A diagnostic that prints its own table has to be read against its own
encoding, and the tell was in the output: `refused((22))` is not a number, it is a list
holding one.  A report that formats a sentinel through `~D` will print the sentinel's
parentheses rather than fail, so the mistakes that survive are the ones that produce *plausible*
text -- and a test that hand-builds the writer's data never touches the writer.

## D111 -- The cursor plane's decisions are tested, and the gap found a stuck pointer

**Date:** 2026-11-29
**Status:** changed and tested (584 tests, 0 failed); one defect fixed, the path now covered.
**Slice:** the D83/D99 test gap -- the cursor plane had never been executed by a test

`DRM-SCANOUT-COMMIT-CURSOR` makes raw atomic ioctls, so no recording device could answer
it: D83 wrote the cursor plane and D99 extended it to client dma-bufs, and neither path had
ever run outside a real card.  D102's `cursorerr=` and D105-D110's probes were the only
evidence the plane existed at all.

**What landed.** The five calls that touch the cursor plane are generic functions --
`drm-scanout-upload-cursor-rows`, `drm-scanout-upload-cursor`, `drm-scanout-commit-cursor`,
`drm-scanout-commit-cursor-framebuffer`, `drm-scanout-hide-cursor` -- with their real
methods specialized on `drm-scanout`.  `drm-scanout` is already a class, so a test says
what it wants a plane to do by subclassing it, exactly as the recording *device* has said
what it wants a card to do since D85.  Five tests put a recording scanout in a real VT
output's place, with the real one restored before the output is closed:

| test | what it fixes in place |
|---|---|
| the built-in arrow reaches the plane | `:plane`, one upload at the image's size, one commit at the pointer less a 0,0 hotspot |
| a pointer larger than the screen is composited | `:scene` with *nothing* recorded -- not an upload that is then contradicted |
| a hidden pointer is the plane's answer | shown, then hidden: one `:hide`, `shown-p` NIL, and hiding twice is not two commits |
| a dma-buf pointer is named, not copied | no upload, the client's framebuffer id, `SRC 24x24 -> CRTC 12x12` for a buffer-scale 2 image |
| a refused commit costs a counter | `:scene`, `cursorerr` +1, plane left off, one commit attempt per frame |

**The defect the tests found.** Hiding respected visibility only for the built-in arrow:
`VT-CURSOR-IMAGE` checked `COMPOSITOR-CURSOR-VISIBLE-P` in the arrow branch and not in the
client-buffer branch, so a client's pointer image went to the plane even when the
compositor had said no pointer should be seen -- the "stuck pointer" shape the mover was
written to avoid.  One `and` in the first clause, and the fourth test case now asserts it.

**Evidence.** Five new tests (584 total, 0 failed); `check-loads` clean; `drm-gate` 55
checks, 0 failed.  Two mistakes of mine are worth recording because the tests caught them
and nothing else would have: `(count :commit calls)` counts *keywords in a list of lists*
and quietly answers 0, and a hide is a bare keyword rather than a list, so a helper that
took `(first call)` could never see one.  Both are now one accessor, `CURSOR-PLANE-CALL-KIND`.

**What this does not do.** It does not test the atomic request itself: whether the card
accepts the rectangle this framework writes is still D106-D110's probing, and the sizes
the plane takes are still the card's answer.  It also does not change the per-frame commit
D85 noted as an optimization: the plane is moved once per frame, which these tests now make
visible (`one commit: the plane is moved, not restated`).

**The lesson.** A gap in test coverage is not a gap in evidence, it is a gap in *possibility*:
while the plane's calls were functions, no test could ask what the plane was told, so the
visibility bug was unobservable by construction.  The fix for a gap like that is never more
assertions -- it is one seam, and then the existing questions become answerable.

## D112 -- The buffer becomes the pointer: the plane is shown a whole picture

**Date:** 2026-11-29
**Status:** changed and tested (586 tests, 0 failed); the card's answer is the next run's.
**Slice:** the cursor plane -- D110's rule, implemented as a commit shape

D110 measured the rule: picture and destination of **at least 64x64**, at most 256x256, and
this plane scales.  Every refusal this session chased follows from the size, and the framework
had been sending `SRC 16x16` cropped out of a 256x256 buffer -- a shape no plane on this card
accepts, because a whole framebuffer shown at its own size is the only thing the plane takes.

**What changed.** `DRM-SCANOUT-COMMIT-CURSOR` now commits the **whole buffer**:

    SRC  = 0,0,<buffer width>,<buffer height>
    CRTC = pointer - hotspot, <buffer width>, <buffer height>

One buffer pixel to one device pixel, no crop and no scale.  The pointer's image is written
at the buffer's origin, so a 16x16 arrow reaches the screen as a 16x16 arrow in the corner of
a 256x256 picture whose other 240x240 pixels are transparent -- the buffer *becomes* the
pointer instead of the pointer being cut out of the buffer.  Three supporting pieces:

- the buffer is cleared to transparent once, because the plane now scans the padding and a
  fresh dumb buffer is not promised to be zero;
- it is cleared again whenever the picture **shrinks**, because a smaller image cannot cover
  the larger one before it -- a count of clears (`cursor-clears`) makes that observable, and
  growing needs no clear;
- the method answers **true or NIL**: NIL when the size the pointer should appear at is not
  the size of the picture, because showing the buffer whole would then scale it by a factor
  nobody asked for.

**What the NIL costs, and why it is the honest trade.**  The plane shows a picture at its own
pixel size, so a pointer that needs a scale -- an output at scale 2, a client whose cursor is
buffer-scale 2 -- would appear at the wrong size on it.  Those pointers keep the scene's
cursor, which scales them correctly, and the run says so once:

    vt: the pointer would appear 12x12 but its picture is 24x24, so it is painted: the plane
    shows a picture whole (D112)

That is a decision and not a refusal, so it does not touch `cursorerr`.  The measured scaling
D110 found is what the *next* slice can use: pre-scaling the image into the buffer at its
device-space size makes the commit stay 1:1 and lets those pointers onto the plane too, which
is why this shape is the right one to build on.

**Evidence.** Six cursor tests (586 total, 0 failed).  The two new ones are D112's: a
buffer-scale 2 pointer answers `:scene` with `cursor-scaled-p` set and `cursorerr` untouched,
and the shrink rule is a sequence -- clear on first write, no clear on growth, clear on
shrink, no clear when the same size repeats.  `check-loads` clean; `drm-gate` 55 checks.

**What this does not do.** It does not scale, so scaled pointers stay composited.  It does not
shrink the buffer to the smallest legal square: 256x256 is committed for a 16x16 arrow, which
the card accepts (D110 measured exactly that shape) but which clears and scans more than it
needs to.  And nothing here has been run on the card yet -- the shape is the one D110 accepted
`TEST_ONLY`, which is strong evidence and still not a measurement.

**The lesson.** Three probes went into deciding whether to change the *pictures*, the
*rectangles* or the *plane*, and the answer was none of those: it was that this framework has
one rule for every plane ("show the buffer") and had made an exception for the cursor plane
without ever having measured the exception.  The commit that works is the boring one.

## D113 -- The cursor plane works on card1; the stats line says it is drawing

**Date:** 2026-11-29
**Status:** measured: **zero refused commits**, `cursorerr=0`, on `card1`.
**Slice:** the cursor plane -- D112's commit shape, confirmed

D112's commit shape ran on `card1` (`/tmp/console10.log`) and the refusal is gone.  Not
reduced -- gone:

    /tmp/console10.log: 0 lines matching "refused an atomic commit"
    stats uptime=15s ... frames=452 partial=450 cb=450 flips=452 sequence=452
                              direct=0 cursorerr=0

452 frames, 452 flips, `lost=0`, `switches=0`, and not one bisection or sweep line, because
those only print when a commit is refused.  The pointer has been painted into the frame on
every frame of every run this session; this is the first run where the card was not asked
and did not refuse.

**The gap that made this run under-report.**  `cursorerr=0` is satisfied by two very
different sessions: one whose pointer is on the plane, and one whose pointer never reached
it and was never refused either -- which is exactly what D112 introduced, since a scaled
pointer is declined without an errno.  The counter that separates them existed
(`DRM-SCANOUT-CURSOR-MOVES`) and was not in the line, so the run could not answer "is the
plane drawing the pointer?" in its own terms.  `cursorplane=` is now printed beside
`cursorerr=`, which is the same move D102 made for the refusal and D91 for callbacks.

**Evidence.** The stats shape is a pure function with a test (586 tests, 0 failed): the line
carries `cursorerr=` and `cursorplane=`, and the test's description says why the pair is
needed rather than either one alone.  `check-loads` clean; `drm-gate` 55 checks, 0 failed.

**What this does not do.** It does not prove the pointer reached the plane -- the run had no
`TINYWL_FRAME_LOG`, so `cursor=plane` was not recorded; `cursorerr=0` with no scaled-pointer
line is strong evidence and the next run with `cursorplane=` above zero makes it a
measurement.  It also does not move `direct=`: `set_fullscreen` is still unimplemented, so
`weston-simple-egl -f` stays 250x250 and a client cannot cover the output.

**The lesson.** A counter that is not printed is indistinguishable from a counter that is
zero, and the field that looked like the answer (`cursorerr`) was measuring the *card's*
opinion rather than this framework's decision.  Every new "declined without an error" path
owes the line a field, or the next run reads a silent decision as a silent success.

## D114 -- The cursor plane is drawing the pointer on card1

**Date:** 2026-11-29
**Status:** measured and confirmed: `cursor=plane` on 641 of 641 frames, 0 refusals.
**Slice:** the cursor plane -- the arc D83 opened, closed

D113 measured `cursorerr=0` and could not say whether the pointer was on the plane or merely
never refused.  The run that answers it (`/tmp/console11.log`, `/tmp/frames11.log`) had the
frame log on:

    cursor=plane                     641 of 641 frames
    direct=0 cursorerr=0 cursorplane=602 .. 451     (two stats lines, same run)
    "refused an atomic commit"        0 lines

So the plane is not merely tolerated -- it is the thing drawing the pointer, on every frame,
with a real GPU client on screen (`cli=0,0,250,250` on 638 frames, `weston-simple-egl`'s
250x250 surface, disconnected at the end of the run).

**What it took, in order**, because the sequence is the point rather than any one change:

| decision | what it established |
|---|---|
| D101 | which path the screen took -- the first line that made "atomic" visible at all |
| D102 | the pointer refusal was counted and printed, not just caught |
| D103 | a refused commit printed its request: the only evidence EINVAL leaves |
| D104 | the CRTC the connector is already on -- the atomic modeset started working |
| D106-D110 | four probes: both halves refused, the plane and the framebuffer cleared, 64x64 and up accepted, **the picture's size is the rule** |
| D111 | the cursor path became testable, and a hidden client pointer stopped sticking |
| D112 | the commit shows the **whole buffer** at its own size |
| D113 | `cursorplane=` beside `cursorerr=`, so "drawing" and "not refused" are different lines |
| D114 | 641 of 641 frames on the plane, on the card |

**What this does not do.** It does not make `direct=` non-zero: `set_fullscreen` is still a
no-op, so a client cannot cover the output and direct scanout has nothing to engage on.  It
does not scale: a scale-2 output or a buffer-scale 2 pointer stays composited (D112), which
the measured scaling in D110 makes fixable rather than blocked.  It does not shrink the
cursor buffer below the plane's maximum, so 240x240 of a 256x256 picture is cleared and
scanned for every pointer.  And the D86 stall is still unexplained; nothing here bears on it.

**The lesson.** This was nine decisions for a feature that had "worked" since D83, and only
one of them changed behaviour: the rest made the truth readable.  A defect that a person can
see (a pointer) and a log cannot describe will survive every rewrite of the code that owns
it, because there is nothing to fail.

## D115 -- set_fullscreen fills the output; the compositor places the window

**Date:** 2026-11-30
**Status:** implemented and unit-tested (591 tests, 0 failed); walked on card1 -- the configure
and the coverage land, direct scanout does not engage (D116).
**Slice:** the phase-5 sentence's second half -- direct scanout's last blocker

`direct=` has been 0 in every hardware run because `xdg_toplevel.set_fullscreen` was a logged
no-op: a client could ask, and no configure ever told it what to become, so
`weston-simple-egl -f` stayed 250x250 and D97's refusal list stopped at its first clause
("one client buffer covering the output").

**The split, and why:**

| layer | owns | because |
|---|---|---|
| protocol layer | the state, the array, the size to restore | a configure is a protocol fact |
| hook on the wl_surface | where the window sits | layout is the compositor's (D7) |

- `set-toplevel-fullscreen (toplevel w h)` / `unset-toplevel-fullscreen (toplevel)`, exported:
  they send the configure and record the state.  The first fullscreen call saves the configure
  the window had (`restore-size`); unset sends it back with no fullscreen state, and is a no-op
  for a window that was never fullscreen.
- `toplevel-fullscreen-requested` / `toplevel-fullscreen-ended`: generics dispatched on the
  surface, default = log once and change nothing.  A transport-only server has no output to
  fill, and a client told it is fullscreen on a screen nobody sized draws a wrong frame.
- cf's method: node to (0,0), configure at `compositor-width` x `compositor-height` -- the
  *layout* size, so a scale-2 screen is configured at half its device size (D49) -- and the
  node's old position saved so leaving fullscreen puts a cascaded window back.  A window that
  asked before its first commit has no old position: it is placed at the origin and stays
  there, which is the honest answer rather than a guessed cascade slot.

**A defect this exposed.** `set-toplevel-activated` built its state array from `activated`
alone, so the next focus change would have told a fullscreen client it was not fullscreen.
The array is now recomputed from the compositor's flags by `toplevel-state-array` --
fullscreen, then activated, in the enum's own order -- which is the "complete, never patched"
rule of docs/framework.md §6 applied to a second state.

**Measured (in-process, no card):** five new tests, 586 -> 591, 0 failed.  They record the
configures instead of sending them (`recording-toplevel` and `recording-shell`: D85's
recording-device trick applied to the server's events).  One configure at 512x400 with state
`(2)` and the node at (0,0); unset configures the saved 200x150 with an empty array and spends
the saved size; a focus change keeps `(2 4)` then `(2)`, at the fullscreen size both times;
unset without fullscreen sends nothing; a surface that belongs to no compositor gets no
configure and no claim.

**Measured, headless but end to end** (`/tmp/fullscreen-probe.lisp`, a throwaway probe, not in
the repository): a real `weston-simple-egl -f -o` against an 800x600 headless GL session --
`client 1: surface 13 fullscreen at 800x600`; `configured: 800x600 states (2 4)`; the scene's
draw list is `BUFFER x=0 y=0 w=800 h=600` plus the 16x16 cursor `IMAGE`; output 800x600
scale 1.  So the whole path works on a real client: request, configure, ack, a buffer the
size of the output, at the output's origin.  D97's first clause is now satisfied, not merely
reachable.

**What this does not do.** It has not run on card1, so no `direct=` number exists yet and the
phase-5 sentence is unmeasured until the user's run.  What is unverified is neither the
protocol nor the scene but the card: one opaque dma-buf client buffer covering the screen
still has to be accepted by the primary plane (D96's `IN_FORMATS` check and `ADDFB2`).
It does not centre or border-fill a client that declines to fill the output (the spec allows
both; this asks for the output's size and leaves a small client small, which D97's refusal
list already handles).  It does not
restore the position of a window that was fullscreen before it mapped.  Maximise and minimise
are still recorded no-ops, and a fullscreen configure does not consult the min/max size hints.

**The lesson.** A state array is a claim about the *whole* surface, so it has to be derived
from one place every time.  A configure built from the one field that changed is a stale claim
about every field that did not, and a client cannot tell the difference.

## D116 -- The fullscreen configure lands; `direct=` still zero, and D97's refusal list speaks

**Date:** 2026-11-30
**Status:** measured on card1 -- fullscreen works, direct scanout still does not engage, and the
reason it does not is now a log line instead of a guess.
**Slice:** the first hardware run of D115

`TINYWL_FRAME_LOG=/tmp/frames12.log ./scripts/tinywl.sh --drm --card /dev/dri/card1 --gl
--stats 5 --launch weston-simple-egl -f -o` (`/tmp/console12.log`).  A 3840x2160 screen,
`screen by atomic commits`, 30 fps.

**What D115 did on the card,** which is the half that was owed:

    client 1: surface 13 fullscreen at 3840x2160      the request reached the compositor
    client 1: toplevel 15 mapped                      and the client came back
    cli=0,0,3840,2160      945 of 947 frames          its buffer covers the screen
    cursor=plane           947 of 947 frames           still on its own plane, 0 refusals
    direct=0               30 seconds, every stats line

So the phase-5 sentence's first clause -- "a fullscreen client that covers the output" -- is
now true on real hardware, and the compositor is still painting the whole 8,294,400 pixels of
it every frame (`px=8294400/1`).

**Why direct=0, and the change this decision makes.**  D97 is a list of refusals, and on the
card every one of them was silent: a run with `direct=` at zero could not say *which* clause
refused, which is exactly the defect D113 fixed for `cursorerr=`.  `vt-direct-scanout-decision`
now answers `(values BUFFER ITEM)` or `(values NIL NIL REASON DETAIL)`, naming the first clause
that failed -- `:no-scanout`, `:no-plane`, `:no-formats`, `:pointer`, `:items`, `:not-a-buffer`,
`:shm`, `:not-drawable`, `:transparent`, `:offset`, `:covering`, `:layout` -- and
`vt-output-present-frame` logs it **once per kind per run**:

    vt: no direct scanout (shm): the client's buffer is a WAYLAND.SERVER:SHM-BUFFER, and
    only a dma-buf can be scanned

Once per kind, not per frame: the reason repeats thirty times a second, and a reason that
changes is when it is news.  Three tests cover every clause and the once-per-kind rule; the
suite is 594 tests, 0 failed.

**The measured shape of the client, which is the finding that matters.**  `weston-simple-egl`
in this image is a **shared-memory client**.  Measured twice, without the card in the way:
its buffer in our own --gl session is a `WAYLAND.SERVER:SHM-BUFFER` (a throwaway probe printing
the draw item's buffer class), and against **Weston 15** as the compositor the same client
prints `{mesa egl swrast display queue}` and creates its buffers with `wl_shm_pool.create_buffer`.
Mesa's Wayland platform is picking the software path, so neither compositor is offered a
dma-buf, and no plane can scan `wl_shm` memory.  The card run's own log does not record the
buffer's class -- that is what the new line adds -- so `:shm` is the *likely* clause for
`/tmp/frames12.log` and the next run says so outright.

**What this does not do.**  It does not make `direct=` leave zero: the remaining blocker is no
longer the compositor but the *client* -- the walk needs a client that hands us a dma-buf that
covers the output (a dmabuf client, a Vulkan client, or an EGL client on a driver that does
not fall back to swrast).  It does not explain why Mesa chooses swrast here (client-side, not
ours; the buffer class is the part that matters to this project).  It does not change any
clause of the decision, only whether the clause is audible, so no behaviour on the card
changed except that one line.

**The lesson.**  A refusal list that a person cannot read is a design that has to be
re-diagnosed on every run: twelve clauses, one `direct=0`, and nothing in the log to choose
between them.  The list was right; it was mute.

## D117 -- The refusal is named: the client is shm, and a Vulkan client's layout is unlistable

**Date:** 2026-11-30
**Status:** measured. `direct=` is still 0, and both remaining reasons are now measured rather
than guessed: the client's buffer kind (shm) and, for a dma-buf client, our own dmabuf feedback.
**Slice:** the first card run with D116's refusal line

Same command, `/tmp/console13.log` and `/tmp/frames13.log` (3840x2160, atomic, 30 fps):

    vt: no direct scanout (items): 0 things are drawn, not one client window   frame 1
    vt: no direct scanout (shm): the client's buffer is a SHM-BUFFER; ...      once, after it mapped
    cli=0,0,3840,2160        1112 of 1114 frames
    cursor=plane             1114 of 1114
    direct=t                 0 frames

Two lines in the whole run, one per kind, which is what D116 built: the empty first frame gets
its own reason, and the client's kind is named once.  So `weston-simple-egl` is the shm client
D116 predicted, from the card this time.

**The client that can be scanned, and the reason it is still refused.**  `weston-simple-vulkan`
is installed and takes the same `-f -o`: against an 800x600 headless GL session it is configured
`800x600 states (2 4)` and its draw item is a real dma-buf -- opaque, `XRGB8888`, modifier
`#x20000044051BA01`, 800x600 at the origin.  The primary plane's `IN_FORMATS` (read from
`card1` without master, D96's probe) does **not** list that modifier:

    XRGB8888 + #x20000044051BA01   refused by the table
    XRGB8888 + #x0 (LINEAR)        listed, with 19 other formats

So the Vulkan client would be refused with `:layout`, for a reason that is **ours**: the
dmabuf global advertises the *renderer's* format and modifier list (what EGL can import), and
the client picks from it -- DCC modifiers included -- while the scanout plane can only scan the
subset its own table names.  A client cannot choose a scannable layout if nobody tells it one.
`RADV_DEBUG=nodcc` moves the client to `#x200000000401A01`, which the table also does not list
for `XRGB8888`, so this is not a client flag anyone can paper over.

**What this does not do.**  It does not change the feedback yet (that is the next slice), so no
card run can show `direct=1` with either client as things stand.  It does not claim the card
would *accept* a LINEAR client buffer: the table says it will, and that is a reading of the
table, not a commit the card has made.  It does not touch the shm path: a shared-memory client
is still composited, correctly, and the phase-5 gate needs a GPU client either way.

**The lesson.**  Advertising what we can *import* and scanning what we can *show* are two
different lists, and the client sits between them.  The refusal list found it in one run; the
reason it found was a table we published ourselves.

## D118 -- The dmabuf feedback is what the plane will scan

**Date:** 2026-11-30
**Status:** implemented and verified against card1's own table (every advertised pair is
scannable); **the hardware walk that shows `direct=` climbing is the next run**.
**Slice:** the defect D117 measured

D117 found the mismatch: the dmabuf global advertised the *renderer's* format and modifier
list -- what EGL can import -- and a client chose from it.  On card1 the Vulkan client picked
an AMD DCC modifier for XRGB8888 that the primary plane's `IN_FORMATS` does not list, so its
buffer could be composited and never scanned.  A client cannot choose a scannable layout if
nobody tells it one.

**What changed:**

- `dmabuf-feedback-formats (importable scanout)` -- the intersection, format by format and
  modifier by modifier.  Three rules, each because the alternative is a lie:
  - `SCANOUT` NIL (no plane: nested, headless, a legacy screen) offers the importable list:
    nothing is scanned there, and the renderer's list is the only true one;
  - a renderer's format whose modifier list is `MOD_INVALID` (`this format, whatever the
    tiling') gets the plane's modifiers, because a client never picks `MOD_INVALID` and
    dropping the format would take away something both sides can handle;
  - an **empty intersection** falls back to the importable list and logs why, once: a client
    told nothing cannot draw, and a composited frame beats no frame at all.
- `vt-output-scannable-formats (output)` -- the primary plane's table in the renderer's
  `(FOURCC . MODIFIERS)` shape, or NIL when no plane was described (NIL is *not* `scans
  nothing', and the two are treated differently).
- `make-headless-compositor :scanout-formats` passes it to `add-dmabuf-global`; `make-tinywl`
  takes it; `start-vt` is the only caller that fills it in, from the scanout it just opened --
  which is also why the order there matters (the screen, and its mode, come before the
  compositor and its globals).

**Measured against the real thing** (throwaway probe, the gles2 renderer and `card1`'s blob
69 read without master):

    renderer pairs 7, plane pairs 20, advertised 5 (20 format/modifier pairs)
    every advertised pair is scannable: T
    XRGB8888's advertised modifiers: (0 #x...00901 #x...00A01 #x...)

A second probe rehearses the card run without the card, and is the reason to expect it to work:
a headless GL session given *card1's own table* as its feedback, with `weston-simple-vulkan -f
-o` launched into it, allocates `#x34325258` with modifier `#x200000440517901` -- a tiled
modifier the plane does list -- where before the change the same client chose
`#x20000044051BA01`.  `plane says it will scan it: T`.  The feedback is not a hint to a client
that ignores it; the client's choice moved.

So the DCC modifier D117 caught is gone, LINEAR is offered, and the invariant that matters
now holds by construction: **any pair a client picks from our feedback passes
`drm-format-supported-p`**, so `:layout` can no longer be the refusal.  Two tests pin the
rules (the intersection, the `MOD_INVALID` wildcard, the empty fallback with its line) and one
pins the plane's table shape; the suite is 596 tests, 0 failed.  `check-loads`, purity and
`drm-gate` (55 checks) unchanged.

**What this does not do.**  It has not run on card1 yet, so `direct=` is still unmeasured with
a GPU client: what is left is the card accepting the framebuffer and the plane commit
(`ADDFB2` and the atomic flip), which no table can promise.  It does not re-advertise on a mode
change -- the list is fixed when the global is registered, which is honest because a plane's
formats do not depend on the mode, and the one output is programmed before the global exists.
It does not relax the import path: a client that ignores the feedback and sends an unadvertised
layout now meets `INVALID_FORMAT`, which was already the rule for formats and is now the rule
for modifiers too.  Nested and headless sessions are unchanged (no plane, full list).

**The lesson.**  The list a client allocates from is part of the scanout contract, not a
description of the renderer.  Widening it to everything the GPU can import bought nothing and
cost the frame its last chance to be shown straight from the client's memory.

## D119 -- The descriptor belongs to the buffer; a refused import composites

**Date:** 2026-11-30
**Status:** crash fixed and tested locally; **the card walk is the next run** (the same command as
D118).
**Slice:** the crash in the first run with a covering dma-buf client

`/tmp/console14.log`, the D118 command with `weston-simple-vulkan -f -o`: the client connected,
`surface 3 fullscreen at 3840x2160`, mapped -- and left.  Then the session died:

    tinywl: DRMPRIMEFDTOHANDLE on /dev/dri/card1 failed: Bad file descriptor (errno 9)

Two defects, the second hidden behind the first:

1. **The plane's descriptor was closed before the plane was asked for it.**  `import-buffer`
   closed the buffer's plane descriptors once the renderer had imported them ("EGL holds its
   own reference now; ours goes back"), and set each fd to -1.  Direct scanout then called
   `drm-import-dmabuf` on -1.  Latent since D97 built the scanout path and unreachable until a
   client's buffer actually covered the output, which D118 made happen.
2. **A refused import ended the session.**  `ensure-vt-direct-framebuffer`'s import was outside
   any handler, so the `drm-error` propagated out of the presenter, out of the frame loop, and
   into `main`'s error path: a client's unnameable memory could kill the compositor.  (The
   framebuffer path below it *did* have a handler, whose comment already said "the import goes
   back and the frame composites" -- and then re-signalled.)

**The fix.**  A descriptor is the buffer's, for the wl_buffer's whole life: EGL is finished with
it after the import (the driver's object holds the memory), the scanout is not (naming that
memory to a plane is `drmPrimeFDToHandle` on the same descriptor), and `destroy-dmabuf-buffer`
closes it.  Failure paths still close immediately.  Below that, a refused import answers NIL
and keeps the card's own words; `vt-output-present-frame` turns it into one logged refusal of
its own kind -- `vt: no direct scanout (import): ...` -- and a composited frame.

**Measured (in-process, no card):** 596 -> 598 tests, 0 failed.  A buffer that was imported
keeps its descriptor open and closes it at its death (the crash, as a regression test), and a
card that refuses the import composites, names `:import`, and keeps
`IMPORT-DMABUF on ... failed: Bad file descriptor (errno 9)` for the log instead of ending the
session.  The rehearsal that measures the client side now prints what it could not before:

    client buffer: #x34325258 modifier #x200000440517901 at (0, 0) 3840x2160
    plane descriptor still open: 19 (the scanout imports this one)
    plane says it will scan it: T

`check-loads`, purity and `drm-gate` (55 checks) unchanged.

**What this does not do.**  It has not run on card1: whether the card accepts the framebuffer
and the atomic commit is still unmeasured, and it is the next run.  It does not remember a
refused import -- the attempt is made again on the next frame (one line, because the refusal is
logged once per kind), which is right for a transient and slightly wasteful for a permanent
one.  It does not address why the client left; the rehearsal at the same 3840x2160 with the
same table kept it running, so the buffer that could not be named is the leading candidate,
and the next run's log will say.

**The lesson.**  An import does not take ownership of a descriptor, and a resource with two
consumers needs one agreed lifetime.  The second consumer found the door closed, and the
failure was not reported as a refusal but as the end of the process.

## D120 -- A framebuffer is named with its modifier, and only a layout one framebuffer can carry

**Date:** 2026-11-30
**Status:** both defects found and fixed; the framebuffer is accepted by card1 in a probe;
**the atomic commit on a real screen is the next run**.
**Slice:** the refusal D119 made audible

`/tmp/console15.log`, same command as D118/D119: the session survived (35 s, client on screen,
`cursor=plane` 1057/1057) and the card named its refusal --

    vt: no direct scanout (import): DRMMODEADDFB2WITHMODIFIERS on /dev/dri/card1 failed:
    Invalid argument (errno 22)

Two causes, and neither was the memory: `drmPrimeFDToHandle` had succeeded.

1. **The client's buffer was a three-plane layout.**  Decoded from `drm_fourcc.h`'s AMD_FMT_MOD
   bits: the modifier the Vulkan client picked, `#x200000440517901`, has `DCC` and `DCC_RETILE`
   set -- main surface, displayable DCC surface, pipe-aligned DCC surface.  Our framebuffer path
   fills one plane.  The card refused a framebuffer that named a third of the memory it was
   asked to scan.
2. **`drmModeAddFB2WithModifiers` was called with `flags = 0`.**  `DRM_MODE_FB_MODIFIERS` is
   what makes the modifier array mean anything; measured on card1, with the same buffer, the
   call is EINVAL without it and accepted with it.  Latent since D96: `drm-gate`'s dma-buf
   check uses LINEAR, which passes either way.

**What changed:**

- `drm-fb2-flags`: `DRM_MODE_FB_MODIFIERS` whenever there is a modifier, nothing when there is
  not.  A modifier without the flag is not a stricter request; it is the request the kernel
  refuses.
- `dmabuf-modifier-planes`: how many planes a layout describes -- one for LINEAR and
  MOD_INVALID, one for an AMD modifier without DCC, two with `DCC`, three with `DCC_RETILE`;
  another vendor's modifier is taken at its word.
- `dmabuf-feedback-formats` now also drops the layouts this scanout cannot *name*: a client is
  offered only modifiers a single framebuffer can carry, so its choice and our framebuffer
  agree.  This is D118's rule completed: not "what the plane lists", but "what the plane lists
  and this path can describe".

**Measured against the real card, in the agent's session** (a throwaway probe: a headless GL
session with the card's own table, `weston-simple-vulkan -f -o` launched into it, then
`drmPrimeFDToHandle` and `drmModeAddFB2WithModifiers` on the client's own buffer):

    client buffer 3840x2160 #x34325258 modifier #x200000000401901 pitch 15360 offset 0 fd 16
    flags 0 (what the compositor used to send): id NIL errno 22
    flags DRM_MODE_FB_MODIFIERS:                id 162 errno NIL

The client now picks `64K_S` -- single-plane, tiled, listed by the plane -- instead of the DCC
layout, and **the card accepts the framebuffer**.  600 tests, 0 failed (two new: the layout's
plane count and the feedback filter; the flag rule); `check-loads`, purity and `drm-gate`
(55 checks) unchanged.

**What this does not do.**  It does not support DCC scanout: a three-plane framebuffer is now
*not offered* rather than mis-named, and naming all four planes is its own decision if a client
ever needs it.  It has not run a real screen yet: the atomic commit that assigns this
framebuffer to the primary plane is the next run, and `refused an atomic commit` (D103) is what
would say so.  It does not verify the pixels -- a tiled buffer named with the wrong stride would
still be accepted some of the time, so the walk has to *look* at the screen as well as read
`direct=`.

**The lesson.**  "The plane's IN_FORMATS lists it" answers a question about formats, not about
framebuffers.  Two more things had to be true and neither was written down anywhere: the kernel
must be told the modifier is a modifier, and the layout must fit in the planes we are prepared
to name.

## D121 -- A refused direct commit is a lost frame

**Date:** 2026-11-30
**Status:** implemented and tested; the card run D120 asks for is the first that can reach it.
**Slice:** the same lesson as D119, one call further along

D119 made a refused *import* a composited frame.  The call after it had the same shape: the
direct presenter is

    (drm-scanout-present-framebuffer (vt-output-scanout output) framebuffer)

and a `drm-error` from it left the presenter, the frame loop and the session.  Reaching it is
the whole point of D120 -- naming a client's tiled framebuffer is exactly the case where the
frame was accepted and the flip may not be -- so it was guarded before handing over a run.

**What it does now:** a direct flip that fails is a lost frame (`lost=` grows, the screen keeps
the frame before it), the output forgets what its own buffers hold (the same rule any lost frame
gets, D84), and:

- not-master or a completion that never came is the VT-switch case and is *not* remembered --
  the same frame is tried again after the switch;
- any other refusal remembers the *buffer* (`vt-output-direct-refused`), releases its
  framebuffer, and says why once: `vt: no direct scanout (commit): <the card's words>`.  The
  next frame composites instead of retrying a commit the card has already refused, which on a
  30 fps screen is thirty refusals a second; the next buffer the client commits is a fresh
  question.

**Measured (in-process, no card):** 600 -> 601 tests, 0 failed.  A recording card that refuses
one flip: the frame is `:lost`, not direct, `:commit` is the recorded reason, the buffer is
remembered, the next frame composites and is shown, and the log carries one `(commit)` line.
`check-loads`, purity and `drm-gate` (55 checks) unchanged.

**What this does not do.**  It has not happened on a real card yet -- it is the guard for the
run D120 asks for, not a measured refusal.  It does not retry a remembered buffer, so a card
whose refusal was transient leaves that buffer composited until the client commits another one.
It does not distinguish a tiled-layout refusal from a scaling-limit refusal; both are the card's
words in one line, which is what a person needs to tell them apart.

**The lesson.**  A frame in flight has three points of failure -- import, framebuffer, commit --
and "the plane accepted the buffer" is said at the first, not the third.  Guarding one and not
the next is how a compositor stops being a compositor at the moment its picture finally works.

## D122 -- Direct scanout engages, and the card will not flip back

**Date:** 2026-11-30
**Status:** `direct=` left zero on card1 -- **direct scanout works** -- and the screen then froze
on the client's buffer because every later commit was refused.  Recovery added; the next run
says whether a modeset is enough.
**Slice:** the first run that engaged, and what it did to the screen

`/tmp/console16.log`, `/tmp/frames16.log`, the D118-D121 command.  Three frames in:

    vt-frame f=3 ... cli=0,0,3840,2160 ... flip=ud=3/3 ... cursor=plane direct=t

**Direct scanout engaged on card1**: a fullscreen Vulkan client's dma-buf, named to the primary
plane with its modifier, flipped and retired.  D97's sentence, measured.

Then frame 4, and every frame after it, for 4552 frames:

    vt-frame f=4 ... flip=lost
    vt: the card refused an atomic commit (errno 22); it named: 68/plane FB_ID=161

The trail says it is *our own* flip -- one plane property, `FB_ID`, a buffer of ours -- and the
card refused it.  The composited frames kept being drawn into buffer 0 and never shown, so the
screen stayed on the client's buffer (the "sleep" a person sees is a screen not updating), the
statistics read `flips=3 lost=4549`, and after ~20 s the seat took the screen away
(`switches=1`); the teardown's own restore hit the same EINVAL.  The session did not crash; it
*stopped* when the screen was gone, and the refusal that ended it was the last of 4552.

**What is certain:** the request that was refused is one our own earlier frames made
successfully (a flip of a dumb buffer to the primary plane) -- 160 refused once, then 161,
then the client's 166 -- and it stopped being acceptable the moment a *client's tiled*
framebuffer had been on the plane.  The leading explanation is that amdgpu will not cross
between a tiled client framebuffer and our linear one on a flip, because the plane's tiling
state is part of what a flips-only commit may not change.

**What changed (D122):**

- a refused **composited** flip is repaired with `SETCRTC` -- the same picture by a call that
  is allowed to reprogram the timing -- at most `+SCREEN-RECOVERY-LIMIT+` (3) times per run,
  and the repair's line carries the layout the screen had been showing, so the tiling question
  is answerable from the log;
- a flip that still refuses after the repair is a **lost frame** with one logged line
  (`vt: the screen refused a frame: ...`), never an error out of the frame loop -- the same
  rule D119 and D121 established for the import and the direct commit;
- a refused flip no longer ends a session: 4552 refusals became one line and a still-running
  compositor in the test that models this.

**Measured (in-process, no card):** 601 -> 603 tests, 0 failed.  A recording card whose flip is
refused until a modeset: the frame reaches the screen after one `SETCRTC`, the line says so,
and a card whose modeset does not help gets three attempts, five lost frames and exactly one
"the screen refused a frame" line.  `check-loads`, purity and `drm-gate` (55 checks) unchanged.

**What this does not do.**  It does not know *why* the card refused the flip -- the modeset is a
repair and a probe, not a diagnosis, and the next run's line will say whether it worked.  It
does not make `direct=` keep climbing: if the card cannot flip back, the screen is repaired and
the next direct frame may engage and freeze it again; that oscillation is visible in `lost=` and
would be the next decision.  It does not touch the cursor plane's refusals (`103/plane` in the
same run), which are the same refusal seen on the plane the pointer uses.

**The lesson.**  "Direct scanout engages" and "direct scanout is usable" are two measurements,
and the gap between them is the flip *back*.  A gate that read `direct=1` and stopped would
have called this a success while the screen was frozen.

## D123 -- The two silent paths speak

**Date:** 2026-11-30
**Status:** measured gap, closed: `/tmp/console17.log` lost 1982 frames and said why for
none of them.
**Slice:** the run that followed D122

D122 added a repair and a loss line, and the very next run produced neither: 1982 lost frames,
`flips=3`, and a log of nothing but the card's per-commit refusals.  Two decisions were being
made in silence:

1. `vt-output-present` answers `:lost` for a screen taken away (EACCES) **or for a commit that
   was accepted and never retired** (`:await-flip`, D86's stall) -- and logged nothing for
   either.  A run where every frame is lost looked exactly like a run where every frame is
   fine, except for one number in the statistics line.
2. `vt-recover-screen` decided not to repair -- no plane, screen not ours, `:await-flip`, or
   the three-attempt limit -- and said nothing about the decision.

Both now say why, once per run: `vt: the screen refused a frame: <the card's words>` from the
present, and `vt: a flip was refused (...); no modeset: <the reason>` from the repair that was
not attempted.  The repair itself logs *before* it modesets, so a repair that hangs or is cut
short still leaves its line.

**Measured (in-process, no card):** the logging is asserted by the existing recovery tests; the
probe that drives the real presenter path shows the lines in order:

    vt: a flip was refused (QUEUE-PAGE-FLIP ... Invalid argument (errno 22)); repairing
    the screen with a modeset
    vt: a modeset put our buffer back -- the flip before it was refused (NIL)

**The lesson.**  A refusal and a fallback are both decisions, and this session has now learned
that three times over (D113, D116, D123): the branch that says nothing is the branch that costs
a hardware run to find.

## D124 -- A swapchain has more than one buffer

**Date:** 2026-11-30
**Status:** the actual reason `direct=` was 1 and every later frame was lost, measured from
`/tmp/console16.log` and `/tmp/console17.log`.
**Slice:** the freeze D122 could not repair, because it was never reached

D121 remembered the client buffer whose commit the plane refused, so the next frame would
composite instead of retrying a refused commit.  It remembered **one** buffer.  A Vulkan
swapchain is two or three buffers in rotation, so the sequence was:

    frame n:   buffer A -> direct commit -> refused -> A remembered
    frame n+1: buffer B -> direct commit -> refused -> B remembered, A forgotten
    frame n+2: buffer A -> direct commit -> refused ... for ever

Every frame was a direct attempt, each one refused, and the composited path -- where D122's
repair lives -- was never reached.  The logs fit exactly: `/tmp/console16.log` 4552 refusals in
two long runs (2246 + 2302, the two buffers) and `/tmp/console17.log` 1982 (988 + 994), with
`flips=3` and `direct=1`.

**What changed:** the memory is a **list** of refused buffers, newest first, deduplicated, so a
buffer that comes back is composited, and the whole swapchain is retired after one refusal each.
A buffer the client has not shown us yet is still a fresh question, because a refusal can be
about that buffer's memory rather than the card's mood.

**Measured (in-process, no card):** 603 -> 604 tests, 0 failed.  Two buffers refused in turn are
both remembered, and the first one's return is composited rather than retried.

**What this does not do.**  It does not explain why card1 accepted the *first* client buffer's
commit and refused every later one -- that is the next run's question, and with this fix the
composited path is reachable, so D122's repair (and D123's line) will be what answers it.  It
does not bound the list beyond the swapchain's own length, which is what it is for.

**The lesson.**  "The next buffer is a fresh question" is true of a client that allocates per
frame and false of every client with a swapchain, which is every client that draws at a frame
rate.  One slot is a cache that assumes what the next frame will ask.

## D125 -- The triangle: direct scanout engages, a modeset repairs the screen, and the cause is ours

**Date:** 2026-11-30
**Status:** measured on card1 -- **direct scanout engaged, the picture was correct, 30 fps for
25 s**, `lost=3` total.  The refusal behind D122 is now identified and fixed; whether per-frame
direct scanout works is the next run's question.
**Slice:** the run that showed the client's rotating triangle

`/tmp/console18.log`, `/tmp/frames18.log`, the D118-D124 command.  The whole run in four lines:

    vt-frame f=3 ... cli=0,0,3840,2160 ... flip=ud=3/3 cursor=plane direct=t
    vt: the card refused an atomic commit (errno 22); it named: 68/plane FB_ID=150     x3
    vt: no direct scanout (commit): DRM-MODE-ATOMIC-COMMIT ... Invalid argument (errno 22)
    vt: the card refused an atomic commit (errno 22); it named: 68/plane FB_ID=160
    vt: a flip was refused (...); repairing the screen with a modeset
    vt: a modeset put our buffer back (the screen had shown #x34325258 + #x200000000401901,
        3840x2160) -- the flip before it was refused (...)

That is **four** refusals in total, one repair, and then:

    flips 145, 296, 446, 597, 748     at uptime 5, 10, 15, 20, 25 s   (30 fps)
    lost=3 (constant)   direct=1   cursorplane=151 ... 751   switches=0   fds=36 (constant)

and a client's rotating triangle on the screen.  So D122's repair works exactly as intended,
D123's line names the layout the screen had been showing, D124's list keeps the refusals from
repeating, and the session is stable afterwards.

**The cause, measured by what the log does not have to guess at.**  The three refusals of 150
are our own `ensure-vt-direct-framebuffer` replacing a buffer -- and it called
`release-vt-direct-framebuffer` *before* naming the next one, which released the framebuffer
**the plane was scanning**.  `drmModeRmFB` on a framebuffer in use makes the kernel clear the
plane, and from then on every commit for that CRTC is EINVAL until a modeset: that is why the
refusal names our own framebuffer (160) and why the modeset is what fixes it.  The detail that
confirms it is in D122's log rather than this one: `103/plane` -- the **cursor** plane -- was
refused in the same run, and nothing about a primary-plane framebuffer can refuse a cursor
commit; a cleared plane/CRTC can.

**What changed:** an on-screen framebuffer is now *retired*, not released, and freed only after
a flip has replaced it -- a direct flip, a composited one, or the repair's modeset -- and freed
immediately when the output is disabled.  Measured (in-process, no card): the recording device's
call log shows the flip before the `remove-framebuffer`, the replaced framebuffer is not
released while it may still be on the plane, and nothing is left retired after a frame reaches
the screen.  605 tests, 0 failed; `check-loads`, purity and `drm-gate` (55 checks) unchanged.

**What this does not do.**  It has not yet been shown that a client's *second* buffer can go to
the plane: the refusals in this run may have had that one cause, or two, and the next run's
`direct=` is what says.  It does not explain the flip back (160) separately; if that refusal
also had the same cause it is gone, and if not, the repair and the line are what remain.  It
does not test the other half of the gate -- direct scanout letting go on a popup -- which needs
a client that opens one.

**The lesson.**  "No longer needed" is a statement about the *last reader*, and for a
framebuffer the last reader is the plane, which reads it until the flip that replaces it
retires.  Freeing it one call early is not a smaller version of the right thing; it is the
kernel clearing the screen.

## D126 -- Direct scanout, sustained: 891 of 893 frames on the plane for 30 s

**Date:** 2026-11-30
**Status:** measured on card1, clean: **zero refusals, zero lost frames, zero modesets**, the
pointer on its own plane throughout.  D97's sentence is met for the engaging half.
**Slice:** the first run after D125, and the end of the arc D97 opened

`TINYWL_FRAME_LOG=/tmp/frames19.log ... --launch weston-simple-vulkan -f -o`
(`/tmp/console19.log`), 3840x2160, 30 s:

    frames 893   flips 893   sequence 893      lost=0   switches=0
    direct=148, 299, 449, 600, 751             at 5, 10, 15, 20, 25 s
    direct=t on 891 of 893 frames              the two others are before the client mapped
    cli=0,0,3840,2160 on 891 frames            the client's buffer is the screen
    cursor=plane on 893 of 893, cursorerr=0, cursorplane=753
    flip=ud=N/N on all 891                     every completion was its own
    gap=32..34 ms (30 fps)  wait=12 ms  draw=0.0ms on direct frames
    "refused an atomic commit" 0    modesets 0    fds=36 (constant)

The compositor, with a fullscreen GPU client on screen, draws nothing per frame: the frame
costs one atomic commit of one plane property, and the picture is the client's memory.  That is
what the plane list, the format table, the whole-buffer cursor rule, `set_fullscreen`, the
feedback narrowing and the framebuffer/modifier work were for.

**What made the difference from D122-D125**, in order, because the sequence is the point:

| decision | what it fixed |
|---|---|
| D115 | a fullscreen client is configured at the output's size and covers it |
| D117-D118 | the client allocates a layout the plane will scan (the feedback is the plane's) |
| D120 | the framebuffer is named *with* its modifier; only a one-framebuffer layout offered |
| D119, D121 | an import or a commit the card refuses is a composited frame, never a dead session |
| D122, D123 | a refused flip is repaired with a modeset, and every refusal is logged once |
| D124 | a refused buffer is remembered per buffer, so a swapchain does not retry for ever |
| D125 | the framebuffer the plane is reading is retired, not released -- the last cause |

**What this does not do.**  The other half of D97's sentence -- "and disengages on popup" -- is
not measured: `weston-simple-vulkan` opens no popup.  The disengage *path* is the `:items`
clause, which is exercised by the switcher and by a second window, and its refusal line exists,
but no run has yet put a popup over a directly scanned client.  Nothing here says anything about
async flips, overlay planes, rotation or a scaled pointer; those are still phase-5 leftovers.
And one 30 s run is not a soak: the fd count was constant and no frame was lost, but a
multi-hour direct-scanout soak has not been run.

**The lesson.**  Eleven decisions and six hardware runs to make one frame cost one commit.  Each
run was worth exactly one question asked in the log, and the ones that felt like regressions --
a frozen screen, a dead session -- were the ones that taught the rule: a refusal is a composited
frame, and the plane reads a framebuffer until the flip that replaces it.

## D127 -- The picture is the smallest the plane takes, and the image is scaled into it

**Date:** 2026-11-30
**Status:** changed and tested: **610 tests, 0 failed**; `drm-gate` 55 checks, 0 failed;
`check-loads` and purity clean.  The first run on card1 found a defect in the commit
itself (below) and drew the pointer from the frame; the vkms modeset gate was not run
(it needs a password).  The scale-2 walk has to be repeated after the fix.
**Slice:** the pointer on the cursor plane, both halves D112 left open -- the scaled
pointer, and a buffer shrunk from the plane's maximum to the size the pointer needs

D112 put the pointer on the plane by making its **buffer** the pointer: a 16x16 arrow is
written into the corner of a 256x256 picture whose other pixels are transparent, and the
whole buffer is committed 1:1.  Two sentences in its "what this does not do" were the
whole of the next job: a scaled pointer stays composited, and 240x240 of that picture is
cleared and scanned out for a 16x16 arrow.

**The rule this rests on is D110's measurement**, not a new one: this plane takes a whole
picture of at least 64x64 and at most 256x256, and it scales.  The floor is what makes a
small pointer's picture a *square on a ladder* rather than the pointer's own size.

**What changed.**

- **The picture is the smallest ladder step that holds the pointer.**  `DRM-CURSOR-PICTURE-SIZE`
  answers 64, 128 or 256 -- the three sizes D110 measured as accepted, and only those,
  because a driver that takes 100x100 and refuses 128x128 is a measurement nobody has
  made.  The capability is read once at open and kept on the scanout (`cursor-picture-max`):
  the question is asked per pointer change, and an ioctl per change is a syscall per motion
  for an answer that cannot change.  A pointer larger than the largest picture answers NIL
  and is painted, as before.
- **The plane's buffer is right-sized, and replacing it is D125's rule.**  `DRM-SCANOUT-ENSURE-CURSOR-PICTURE`
  is a generic function (D111's seam, used for the buffer this time) that makes the
  buffer the picture's size, replacing a different one: the old one is **hidden** before it
  is destroyed, because a framebuffer a plane is reading is not ours to release -- for the
  primary plane that mistake cleared the CRTC and refused every commit after it.  A fresh
  dumb buffer resets the clear bookkeeping, since a new mapping is not promised to be zero.
  `cursorbuf=` in the stats line counts the replacements, because right-sizing that churns
  is not a saving and the number is the only way a run can say which happened.
- **An image that is not the size it appears at is scaled into the picture.**  `CF.RENDER.PIXMAN`'s
  `SCALE-PREMULTIPLIED-BITMAP` (octets) and `SCALE-PREMULTIPLIED-BITMAP-ROWS` (a client's
  mapping and its stride) write the image at its device size into a vector kept on the
  output, which the existing upload then copies into the picture.  The op is SRC, not OVER:
  the vector is reused between motions, and a smaller pointer over a larger one has to
  *replace* it rather than blend with it.  Nearest neighbour, for D70's reason -- an integer
  scale is what a pointer meets, and an arrow should stay an arrow.  The commit is
  unchanged in shape, which is the point: `SRC = the whole buffer`, `CRTC = the buffer's own
  size`, one buffer pixel to one device pixel.  The 1:1 case keeps its direct row copy and
  pays nothing (D112's D-rows path), so this costs a scale only where D112 refused to draw.
- **A GPU pointer image is the one thing this cannot do, and it says so.**  Pixman reads no
  dma-buf, so a client's dma-buf cursor cannot be padded or scaled here: the size it appears
  at has to be inside the plane's rule already (64x64 up to the capability).  Outside it --
  a 24x24 GPU pointer, which is what D99's test used -- the frame paints the pointer, the
  reason is logged once, and `cursorerr=` stays zero because nothing was *refused*.  That is
  a decision the run can read, which is D102's argument from the other direction.  *Inside*
  it, the picture is the client's own size and not a ladder step, because that size is the
  client's choice: the ladder is for pictures we make, and a size between the steps is
  offered as-is and a refusal is counted (D121's rule applied to a pointer).

**The first run on card1, and the second answer to one question.**  `--drm --scale 2` on
`HDMI-A-1`, `/tmp/cursor-scale2.log`, 616 frames: **`cursor=frame` on every frame,
`cursorplane=0`, `cursorerr=0`, `cursorbuf=1`**, and `vt: no direct scanout (pointer)`
said so too.  Nothing was refused -- the plane was never asked.  The cause was a duplicate
source of truth inside the slice itself: the *upload* made the picture (64x64) and the
*commit* called `DRM-SCANOUT-ENSURE-CURSOR-BUFFER` with no size, which is the plane's
maximum, so every commit replaced the 64x64 buffer with a 256x256 one, zeroed the
"what the buffer holds" bookkeeping, and answered NIL at its first check.  A refusal would
have been counted and explained; a *NIL* is silent, which is why the only symptom was the
frame log's `cursor=frame`.  The commit now takes no size at all: `DRM-CURSOR-COMMIT-PICTURE`
reads the buffer it is about to show and its size, and nothing else decides the picture.
The regression test (`the-cursor-commit-shows-the-buffer-it-was-given`) asserts that reading
it asks the card for nothing -- one `:create-dumb` for one picture -- and that a bigger
picture replaces the buffer once and leaves "nothing to show" until the upload says what is
in it.

**What the tests changed.**  Five new ones, and three old ones changed meaning rather than
wording:

| test | what it now says |
|---|---|
| the built-in arrow reaches the plane | the arrow is uploaded at its own 16x16 and committed in a **64x64** picture at the pointer -- not 256x256 and not 16x16 |
| a dma-buf pointer is named, not copied | a 64x64 image is shown 1:1; a **128x128** buffer-scale-2 image is scaled by the plane to 64x64 (D110 measured that shape accepted); a 24x24 image is below the floor and is painted, with the reason recorded and no refusal counted |
| the picture is the smallest the plane takes | 16x16 and 64x64 answer 64; 65x65 and 100x30 answer 128; 256x256 answers 256; 257x64 answers NIL; on a plane whose maximum is the floor, only the floor exists |
| a scaled pointer is scaled into its picture | a 24x24 buffer-scale-2 cursor is uploaded at 12x12 from the scaler, not the row copy, and committed in 64x64 |
| a pointer buffer is replaced only when its picture changes | the same picture twice makes nothing; a bigger one makes one replacement, counted |
| the commit shows the buffer it was given | reading the picture makes no buffer, the size is the buffer's, and a replacement leaves nothing to show until an upload fills it |
| the scaler writes its own destination | each source pixel becomes a 2x2 block, the vector's old contents are gone, and a padded source (stride > width) scales as itself and never shows its padding |

**What this does not do.**  It has not been on a card: the recording scanout and the
reference renderer's pixels are the evidence, and the pass that would close it is a
scale-2 output with `cursor=plane` on every frame and `cursorbuf=` flat.  It does not scale
a *GPU* pointer image (no GL sampling path yet, so those stay painted), does not shrink the
picture below 64x64 for a tiny pointer (the plane's floor is the floor), and does not touch
the per-frame commit D111 noted as an optimization.  `CURSOR-PICTURE-MAX` is the capability
capped at 256, so a card whose plane takes 512x512 pictures gets 256 as its largest here.

**The lesson, twice.**  D112's two leftovers were both answered by taking the *picture*
rather than the *commit* as the unit of the fix: once the picture is a size the plane has
been measured to accept, both "the image is too small" and "the image is the wrong scale"
become "draw the image into the picture", and the commit -- the shape that took ten
decisions to get accepted -- does not change at all.  When a rule is a measurement, the
cheapest way to satisfy it is to make the thing being measured rather than to ask for an
exception to it.

And the first run then showed that "the picture" has to be one place.  The slice introduced
the size in two calls, and the one I did not touch believed the old default -- which is
exactly D111's lesson one level up: a seam is only worth what the *unwritten* half of it is
asked.  The recording scanout answered the commit, so no test ever executed the commit's
first three lines; the card did, on the first frame, and the frame log is what said so.

## D128 -- The pointer is committed once per frame, because a commit is a vblank

**Date:** 2026-11-30
**Status:** changed and tested: **611 tests, 0 failed**; `drm-gate` 55 checks, 0 failed;
`gate.sh` 27 passed, 2 skipped; `check-loads` and purity clean.  The card has not yet been
asked again -- the run that confirms it is D127's walk, repeated.
**Slice:** the asynchronous cursor update, which D83 listed as a leftover and D127 turned
into a requirement

D127's first successful walk put the pointer on the plane -- `cursor=plane` on all 9 frames
of `/tmp/cursor-scale2b.log` -- and made the session unusable in a new way:

    libinput error: event17 - PixArt Dell MS116 USB Optical Mouse: client bug: event
    processing lagging behind by 581ms, your system is too slow

**The cause is in D83's own docstring, and it is wrong.**  It says "a blocking commit does
*not* wait for a vblank or for the previous flip (...) what it costs is the plane's own
update and nothing else".  Measured against a moving pointer: a blocking atomic commit
completes when the change it made is on the screen, i.e. at the vblank that shows it --
~16 ms at this mode.  D83 got away with it because a *frame* already waits a vblank (the
page flip's event), so the cursor's wait hid inside the frame's; D112's tests are
`TEST_ONLY`, which programs nothing and waits for nothing; and D114's 641 on-plane frames
came from a compositor that was drawing at the card's rate anyway.  What had never
happened was an *idle* compositor with a plane-drawn pointer.

Then `inject-pointer-motion` did what D83 asked it to do -- "after a motion that no frame
will follow", call the backend so a drag does not wait for a client to damage something --
and every motion event became a vblank.  A 1000 Hz mouse is 16 s of waiting per second of
movement; libinput saw 581 ms of backlog and said so.  The pointer was correct, the plane
was working, and the loop was unusable.

**What changed.**

- **A motion asks for a frame; the frame asks the plane.**  The pointer's commit happens in
  `RENDER-FRAME`'s `SYNC-HARDWARE-CURSOR`, at the position the burst of motion events
  ended on.  A frame is already coalesced to one per reactor cycle (D24), so a burst costs
  one commit, at the last position, and that is the cadence the output has anyway: a
  pointer cannot be shown faster than the vblank it is shown at.  `INJECT-POINTER-LEAVE`
  follows the same rule.
- **`MARK-DIRTY` queues one idle per cycle, not one per ask.**  A 1000 Hz mouse asking for
  a frame per event would push a thousand idle closures into one cycle to do one render,
  which is consing on the input path.  The new `frame-idle-queued-p` flag is cleared when
  the idle *runs*, so a second ask in the same cycle costs a store -- and a mark that
  arrives while the frame is being drawn still queues the frame after it.
- **The wait is a number now.**  `DRM-SCANOUT-COMMIT-CURSOR` (and the dma-buf sibling) times
  its atomic commit: `cursorwait=` in the statistics line is the worst one in milliseconds,
  `cursor-slow-commits` counts the ones over 4 ms, and the first of them says once what the
  wait means (`format-cursor-commit-wait`).  D127's lesson about a silent NIL applies to a
  latency too: a cost nobody can read is a cost nobody fixes.

**What this costs, honestly.**  The plane no longer updates faster than the frame cadence.
A compositor with a plane-drawn pointer now prepares a frame per motion burst -- a frame
that paints nothing (`px=empty flip=none cursor=plane`) because the pointer is not in it.
That is the pre-D83 behaviour for the compositor and the plane's CPU saving is kept; what
is given up is "the pointer moves without the compositor doing anything", which is exactly
the thing a *synchronous* commit cannot afford.

**What this does not do.**  It does not make the commit asynchronous, which is the real
answer: `drmModeSetCursor`/`drmModeMoveCursor` (the legacy cursor ioctls, which exist to be
asynchronous and which every compositor uses for a hardware pointer) or an atomic commit
with `DRM_MODE_ATOMIC_NONBLOCK` and a completion event to coalesce against.  That is a slice
of its own with its own measurement -- can this card's legacy ioctl take a 64x64 picture and
a client's dma-buf handle? -- and this decision deliberately does not guess at it.  Nor has
any run yet shown `cursorwait=` on the card; the number is in place for the next one.

**The lesson.**  A synchronous syscall inside an event handler converts the *event rate*
into the loop's rate, and an input device's rate is not a compositor's.  The cadence of a
compositor is its frame: anything that must wait for the hardware belongs there, where the
wait is already being paid, and anything that cannot wait belongs in a commit that does not
wait at all.

## D129 -- The pointer moves through the legacy cursor ioctls, because the atomic one waits

**Date:** 2026-11-30
**Status:** changed and tested: **613 tests, 0 failed**; `drm-gate` 55 checks, 0 failed;
`gate.sh` 27 passed, 2 skipped; `check-loads` and purity clean.  Not yet walked on the
card: the run that answers it is D127's walk, a fourth time.
**Slice:** the asynchronous cursor update -- D83's leftover, which D128 named as the real
answer and could not be, because it is its own measurement

The third walk (`/tmp/cursor-scale2c.log`) put the pointer on the plane and the log said
exactly what the previous two runs had been unable to say:

    437 frames over 23.6 s, every one `dmg=empty ... flip=none cursor=plane`
    libinput: event processing lagging behind by 28-47ms  (rate-limited after five)

23 cycles a second with **no flips at all** means the cycle itself was the cost, and the
only new work in it was the pointer's commit.  This mode is 3840x2160 at **30 Hz** (D126
measured `gap 32-34 ms`), so a *blocking* atomic commit costs a whole frame; one commit per
cycle therefore makes the compositor a 23 Hz loop, and everything sharing the loop -- the
window's position during a drag, a client's configure, a resize -- updates at 23 Hz on a
30 Hz panel.  That is what "the terminal is jagged when you move it" is.

**The number that should have said so was wrong.**  The first line of the run said
`cursorwait=0.0ms` while the slow-commit line beside it said 5.3 ms: `stats-line` passed
*seconds* to a formatter that prints milliseconds.  Fixed here, because a unit bug in the
one field that measures a latency is a latency nobody measures.

**What changed.**  The pointer is shown through the legacy cursor ioctls, which are
asynchronous by design and are how a hardware pointer is meant to be moved:

- `drmModeSetCursor` names the picture (`set`), `drmModeMoveCursor` puts it somewhere
  (`move`), and handle 0 is the call's way of hiding it.  The kernel translates both into
  the same plane update the atomic request makes, with `legacy_cursor_update` set, so the
  driver may apply them without the synchronous tail.  Our picture is a linear dumb buffer
  with a handle, which is exactly what the ioctl takes, and the picture rules D110 measured
  (64x64 and up, whole) are the plane's rules and still apply.
- **A commit that changes nothing sends nothing.**  The scanout remembers the handle, size
  and position the plane last accepted; a frame that asks for the same ones does no ioctl
  at all, and `cursor-moves` counts only what was actually sent.  During a window drag
  every frame asks for the pointer, and only the frames the pointer moved in should reach
  the kernel.
- **The atomic commit is the fallback, chosen once.**  A card that refuses the asynchronous
  pair (EINVAL, ENOSYS) keeps the blocking path, the refusal is remembered
  (`cursor-legacy-failed-p`) so it is not retried per frame, and the run says why once
  (`format-cursor-legacy-refusal`).  A refusal on the frame it happened falls back on that
  frame, so the pointer never disappears.
- **What the screen was told is forgotten when the screen is re-programmed.**  A VT switch
  is not ours to keep state across: `drm-scanout-forget-cursor-screen` clears the picture
  and position (and the refusal, since a card that said no while somebody else owned the
  screen may say yes now), which is called from `forget-vt-screen-contents`.

**The tests had to move.**  D127's first card run failed because the recording scanout
replaced `drm-scanout-commit-cursor` -- so the lines between the arguments and the ioctls
were executed by no test at all.  The recording scanout now answers the three things the
real method may reach for (the two legacy ioctls, the atomic fallback, the atomic hide) and
the *choice* between them is what the tests assert: the arrow test demands a `set` and a
`move` and no atomic commit; the hidden-pointer test demands a `set` with handle 0; the
refused-commit test demands that both paths refusing is a counted refusal and not a
signal; a new test pins "a pointer that has not moved is not sent again"; another pins the
card that refuses the legacy pair (one atomic commit, the refusal remembered, and the pair
not asked again on the next frame).

**What this does not do.**  It has not been on the card yet -- the fourth walk is the
evidence.  A **dma-buf** pointer still goes through the blocking atomic commit (a GPU
client's cursor image cannot be named to the legacy ioctl without deciding what the ioctl
does with a tiled handle, and that is a question for its own run), so a GPU-backed pointer
is still committed the slow way; it changes rarely, and the skip-if-unchanged rule keeps it
to the frames it actually moves in.  Nothing here is async flip, in-fence, or overlay
plane work.

**The lesson.**  A synchronous ioctl in the frame path does not cost "a bit more per
frame": it *sets the loop's rate*, and every subsystem sharing the loop inherits it.  A
pointer is the one thing whose rate must be the screen's, not the syscall's -- so the call
that moves it has to be the one designed not to wait, and the measurement that says so is
the frame rate with no flips in it.

## D130 -- A configure is sent once per cycle, because a configure is a buffer allocation

**Date:** 2026-11-30
**Status:** changed and tested: **614 tests, 0 failed**; `gate.sh` 27 passed, 2 skipped
(including tinywl parity, which failed on the first version of this and found the defect
below); `drm-gate` 55 checks; `check-loads` and purity clean.  Not yet walked on the card.
**Slice:** the resize path, found by the fourth walk (D129)

The fourth walk (`/tmp/cursor-scale2d.log`) answered the pointer question -- `cursor=plane`
on all 641 frames, `cursorwait=0.0ms` (the atomic fallback was never used), and the window
moved with damage and flips instead of not moving at all -- and left one complaint:

    when resizing the terminal, a significant delay while the terminal resize
    catches up to the position of the mouse

**A configure is not a message, it is a buffer allocation.**  `xdg_toplevel.configure`
tells a client what size to be, and a client that honours it allocates a pool and a buffer
that size and redraws.  At 1000 Hz a drag asked for a new size on every motion event --
`grab-resize` fires whenever the size changes, and during a drag it changes every pixel --
so weston-terminal was sent hundreds of configures a second for a 3228x2252 surface.  It
spent the drag reading sizes and allocating buffers, and caught up with the hand only after
the drag stopped.  That is the delay the fourth walk reported, and it is *worse* than the
pointer ever was: the compositor was fast, the client was drowning.

**What changed.**  `REQUEST-CONFIGURE` replaces the immediate `SEND-CONFIGURE` on the
resize and activation paths: the *size* is remembered on the shell, one idle per reactor
cycle sends it, and the cycle is the frame -- so a drag sends one configure per frame, at
the size the burst of motions ended on.  The serial, the pending-ack list and the event
itself are still made by `SEND-CONFIGURE` at send time, so a coalesced configure is an
ordinary configure in every other way.

**The defect the parity gate caught in the first version.**  `SET-TOPLEVEL-ACTIVATED` built
its configure from `XDG-TOPLEVEL-CONFIGURE-WIDTH/HEIGHT` -- the size *last sent* -- so a
focus change in the same cycle as a pending resize shipped the old size and superseded the
drag's (the client came back 200x150 in a 240x180 drag).  Two sources of truth, again.
`TOPLEVEL-WANTED-SIZE` answers the pending request's size when there is one, and the state
array is now taken by `REQUEST-CONFIGURE` at *send* time rather than at request time, so a
focus change between the ask and the end of the cycle is in the configure that goes out.

**What the tests show.**  A new unit test drives three requests in one cycle and asserts one
configure, carrying the *last* size, and nothing queued afterwards; the tinywl activation
test now advances a cycle before reading the configure (that is the interface now), and the
full-parity gate -- a real client, a real drag, `resize width: 240, height: 180` printed by
the client -- is the end-to-end check that caught the stale-size bug.

**What this does not do.**  It has not been on the card.  It does not coalesce *motion*
events to a client (a pointer must see every motion; a resize only needs the last size), and
it does not stop a client from allocating per configure -- it stops asking so often.  A
client that is slow to redraw still trails the drag by its own redraw time; what is gone is
the queue.

**The lesson.**  "Coalesce to the frame" is the same rule three times now -- the plane's
commit (D128), a configure (D130) -- and the reason is always the same: a compositor has one
clock, and anything that causes a *client* to allocate or a *device* to wait belongs on it.
The parity gate was worth more than any of the unit tests here: the stale-size bug lived
between two functions that each looked right.

## D131 -- The hotplug poll asks for the current state, because a probe is 185 ms

**Date:** 2026-11-30
**Status:** changed and tested: **615 tests, 0 failed**; `tinywl-parity` passes; `drm-gate` 55
checks; `check-loads` and purity clean; **measured on card1** (`/tmp/cursor-scale2h.log`):
`hotmax=183.1ms` is only the startup re-program -- a first inventory that probes by design
-- and never grows again, so the once-a-second 185 ms hitch is gone.
**Slice:** the loop's latency, measured after D128-D130 by the instruments those decisions
added

The sixth walk (`--gl`, `/tmp/cursor-scale2f.log`) split the cycle with the three maxima
D130's instrument added, and named the stall in one line:

    cyclemax=198.6ms seatmax=0.1ms hotmax=184.9ms dispmax=13.6ms

**`hotmax` is the cable poll**, and 185 ms is not a poll: it is a monitor.  `drm-hotplug-key`
built its key from `drm-inventory`, which reads each connector with `drmModeGetConnector` --
and that call makes the kernel **re-read the monitor's EDID over I2C**.  Once a second,
inside the loop every frame is drawn in, that is a fifth of a second that the compositor is
not listening to its input device: libinput's complaints during a drag, and the "jagged"
feel that survived three slices about the pointer and the configure.

**What changed.**  `read-connector` takes `:probe`, `read-inventory` and `DRM-INVENTORY` pass
it down, and the poll passes NIL, which selects `drmModeGetConnectorCurrent` -- the same
question answered from the state the kernel already has.  Programming a screen still probes
(the default is `T`), because there the monitor's modes are what is being asked for, and a
probe is what makes a monitor on a different cable arrive with its own modes (D62).

The key is unchanged in meaning: the kernel probes at hotplug and at open, so a cable that
moved is still a different key, and a different monitor on the same cable is still a
different key.  What the poll no longer does is make the hardware do work to answer a
question about something that has not changed.

**What the same line says about the others.**  `seatmax=0.1ms` -- libseat's dispatch is not
a cost.  `dispmax=63.8ms` (it grows over the run, D128's frame work included) is the display
cycle's worst case: with `--gl` a frame's draw is microseconds, so that is a *first* thing --
most likely the first texture upload of a new 29 MB client buffer, or the page faults of a
freshly mapped pool, both of which happen once per new size and neither of which the
compositor can avoid while a client changes size.  `cursorwait=1.5ms` is the number D129
could not produce: the legacy cursor pair really is asynchronous on this card (the atomic
fallback would have been ~30 ms), and `cursorplane=` climbs with the frames as it should.

**What this does not do.**  It does not stop a client from making the compositor fault in a
new 4K pool per resize step (the `dispmax` above), and it does not make pixman composite a
7.3M-pixel window in less than 9.5 ms -- `--gl` is the answer to that, which is why the
sixth walk used it.  It also does not replace polling with the kernel's hotplug event,
which needs udev or a DRM-event read the projector has not wired up (D62's choice stands).

**The lesson.**  A poll that costs the *device* work is not a poll, it is an action with a
side effect on the loop.  The number that found it was added one decision earlier for a
different question (`hotmax` was there to rule the cable poll *out*), which is the argument
for splitting a total into parts before the part is suspected: 185 ms of 198 ms is the whole
answer, and none of the three slices before this could have seen it.

## D132 -- A repair bigger than a megapixel is painted, because the copy is uncached

**Date:** 2026-11-30
**Status:** changed and tested: **616 tests, 0 failed**; `tinywl-parity` passes; `drm-gate`
55 checks; `check-loads` and purity clean; **measured on card1**
(`/tmp/cursor-scale2h.log`, 811 frames, pixman, scale 2): **not one repair copy above 300k
pixels**, `dispmax` **74.1 ms** where it was **352.3**, `draw` p50 **9.8 ms** (p95 19.5),
libinput lag **26-32 ms** where it was **63-297**, `cursorwait=1.3ms`, `cursorplane` 758 of
790 frames.  What is left is a full repaint per resize step (~10-20 ms) plus the first
paint of a freshly allocated 4K client pool, which is the damage-accumulation item below.
**Slice:** the loop's last measured stall, from the seventh walk

The seventh walk (pixman, `/tmp/cursor-scale2g.log`) closed D131 and found the rest:

    cyclemax=352.3ms seatmax=0.1ms hotmax=192.7ms dispmax=352.3ms
    cursorwait=1.3ms

`hotmax` is now *only* the startup re-program (a first inventory, which probes by design),
the poll itself stays under it, and `cursorwait` confirms D129.  What is left is
`dispmax` -- and the frame log says what it is: the 352 ms frames read `draw=0.0ms
cpy=8294400/1`, i.e. they drew nothing and copied the whole screen.

**A scanout buffer's mapping is write-combined.**  D74 made the repair a copy from the
other scanout buffer -- "reads no client, so no window can be sampled mid-paint" -- and
that argument is still right.  What was never measured is what the copy *costs*: both ends
are dumb-buffer mappings, so the pixels come out of uncached memory.  A full 4K repair is
33 MB of uncached reads, and it measured ~300 ms of a cycle; painting the same pixels from
the scene (background fill plus one client composite) is ~16 ms.  A copy that wins for a
status line loses badly for a screen.

**What changed.**  `VT-FRAME-REPAIR-REGION` refuses a debt larger than
`+VT-REPAIR-COPY-CEILING+` (1,048,576 pixels) and answers NIL, which the caller already
handles: "not offered" means the debt is painted, exactly as on a backend with no
repairer at all.  Below the ceiling nothing changes -- D74's and D75's behaviour, and their
tests, are untouched -- so the repair keeps doing what it is good at (small debts, where
both the read and the write are cheap) and stops doing what it is bad at.

**What this does not do.**  It treats the symptom's cost, not its cause.  The debts get
large because an *empty* frame (a pointer-only frame, of which a drag makes many) still
advances the two-frame damage history, so the other scanout buffer drops out of it and owes
`req=full` -- a full repaint of the buffer, which the repair then tries to copy.  The fix
for that is per-buffer accumulated damage instead of a history depth (the debt is a union
of what each buffer missed, and empty frames contribute nothing), which is a change to
D61's mechanism and deserves its own tests.  Until then a resize step costs one full paint
(~16 ms) instead of 300 ms, and the screen is correct either way.

**The lesson.**  "Copy instead of draw" is an argument about *reads*, and reads have a
price that depends on the memory they come from.  The measurement that found this was
`draw=0.0ms` next to a 352 ms cycle: a frame that drew nothing and took a third of a second
is a frame that did something else, and the only other thing it does is copy.

## D133 -- A buffer owes the frames it missed, because two frames are not the limit

**Date:** 2026-12-01
**Status:** changed, tested and **measured on card1**: **619 tests, 0 failed**;
`tinywl-parity` passes (headless and nested, two real clients); `drm-gate` 55 checks;
`gate.sh` 27 passed 2 skipped; `check-loads` and purity clean.  The eighth walk
(`/tmp/cursor-scale2i.log`, 920 frames, pixman, scale 2, 4K) has **7 frames whose buffer was
more than two frames old -- ages 3, 3, 3, 4, 4, 139 and 475 -- and none of them answered
`:full`**, where the seventh walk had 7 and all 7 were whole repaints; `req=full` is now 3
frames, all inside the first four (two first paints and one after a wholesale change).
Painted pixels halved (10.1% of a screen per frame where the seventh walk was 19.8%),
copies went 332 -> 178 with the largest at 106,284 px, no change went unpresented in either
run, and the frame time did not move (`draw` p50 9.9 ms, p95 19.6; `dispmax` 64.5 ms;
`cursorwait=1.2ms`, `cursorplane` 897 of 920).  Why the time did not move is the honest part
of this decision, below.
**Slice:** the cause D132 capped the cost of -- phase 5's damage-accumulation item

D132 left one known waste: a resize step cost a full repaint of 4K, ~16 ms, because the
two-frame damage history had lost the change the other buffer needed.  The seventh walk
(`/tmp/cursor-scale2h.log`, 811 frames, pixman, scale 2) has the shape of it, and it is not
quite what D132 recorded.  Of 811 frames, 10 read `req=full`; six of those ten read
`chg=empty`, and five of those six are a buffer more than two frames from its last paint --
ages 105, 4, 5, 3 and 3 -- so the debt was not a frame that changed everything but a buffer
that stayed away too long.  (The sixth is frame 2, the second buffer's first paint.)  Two
of them, 578 and 582, are consecutive resize steps:

    f=576 seq=576 buf=0 front=1->1 dmg=empty chg=empty req=empty flip=none
    f=577 seq=577 buf=0 front=1->0 dmg=356,180,1612,1126 ... req=empty px=1815112
    f=578 seq=578 buf=1 front=0->1 dmg=full  chg=empty req=full px=full

    f=579 seq=579 buf=0 front=1->1 dmg=empty chg=empty req=empty flip=none
    f=580 seq=580 buf=0 front=1->1 dmg=empty chg=empty req=empty flip=none
    f=581 seq=581 buf=0 front=1->0 dmg=356,180,1630,1126 ... req=empty px=1835380
    f=582 seq=582 buf=1 front=0->1 dmg=full  chg=empty req=full px=full

**A frame that paints nothing does not flip, and a flip is what moves the front buffer**,
so `DRM-SCANOUT-NEXT-BUFFER` hands back the *same* buffer for the empty frames and for the
change that follows them (577, 581).  The other buffer is then three frames from its last
paint while only one of those frames changed anything -- and between frames 474 and 577
that buffer was not drawn at all, so at 578 it was 105 frames old and owed one band.  D61's
history of the last two changes cannot answer a question about a frame three back, let
alone a hundred.  A renderer with nothing to draw is not rare: it is what a pointer moving over
the cursor plane and a client that has not committed looks like, so a drag produces them
between resize steps.

**What changed.**  The history is gone.  Each scanout buffer keeps a *debt*: the union of
the changes of every frame after the one its pixels were brought up to date with.
`RECORD-VT-FRAME-DAMAGE` adds a frame's change to every buffer the frame is newer than, an
empty change adds nothing, and a wholesale change (`:FULL`, recorded as NIL) marks those
buffers' pixels unknown.  `VT-BUFFER-REPAINT-REGION` answers that debt and resets it --
answering is what makes the frame responsible for it -- so the answer no longer depends on
a frame number at all: `NEXT-FRAME` is gone from the argument list, and the "more than two
frames behind" and "the history does not cover it" branches are gone with it.

The answer is a region the buffer owns: `VT-BUFFER-DEBT` holds two, `pending` (what is
owed) and `answered` (what the last answer handed out, which the caller may still be
drawing from), and an answer clears and swaps them.  A pair per buffer is allocated on
first use and never per frame, which is the property D50 and D61 both insisted on.  The
nested backend's arithmetic is the same arithmetic (`BUFFER-DEBT`, `SLOT-REPAINT-REGION`,
`RECORD-FRAME-DAMAGE`), because leaving one backend on a two-frame history would make the
same slice mean two things; its slots are made again on a resize, so the debts go with
them.

**Evidence.**  619 tests, 0 failed -- the three new ones are the arithmetic (`an empty
frame adds nothing to a debt`, `a debt is the union of every frame missed`, `the debt
reuses two regions per buffer`) and one is the log above replayed through a real
compositor: `a-skipped-flip-does-not-make-the-other-buffer-whole` renders two frames, then
a frame with nothing to show (which does not flip), then a change into the same buffer, and
asserts that the next frame -- three frames since it was drawn -- answers the band it
missed and copies it rather than painting whole.  Under D61's arithmetic that frame
answered `:full`; the test was written expecting the log, so it fails on the old code for
the reason the log shows.

**Measured on card1, eighth walk.**  The claim this decision makes is that the debt, not the
age, decides what is repainted, and the run says so exactly: the same kind of frame (a
buffer three, four, 139 or 475 frames from its last paint) went from `req=full px=full` to
`req=158,92,1612,1126 px=1815112` -- the band it missed, painted, 1.8M px instead of 8.3M.
Nothing under-reported: no frame in either run had a non-empty `chg` with `flip=none`, and
`px=`/`cpy=` carry a region in every frame where the change was one.

The frame *time*, though, barely moved: `draw` p50 9.8 -> 9.9 ms, p95 19.4 -> 19.6, and the
band frames cost what the full frames cost (10.7-11.7 ms before, 10.0-11.4 ms after; the one
24.0 ms frame is a resize that had 5.2M px to paint and would have been a full repaint
either way).  The reason is worth recording, because it corrects a sentence in D132: the
expensive part of a full repaint of this scene was never the screen fill.  A 4K clear is
~6.5M px of background at roughly a nanosecond or two a pixel, while compositing the 1.8M px
terminal out of its shm buffer is most of the frame.  Painting the band and painting the
screen around it cost the same because the screen around it was the cheap part.  So D132's
"painting the same region from the scene costs ~16 ms" was a statement about the client
composite, not about the copy's alternative -- the copy stays refused above a megapixel,
and the run confirms the refusal is still the right call: the bands that were painted were
1.8-5.2M px, and a copy of that reads two write-combined mappings.

**What this does not do.**  It does not make a debt cheap, only correct and as small as the
changes: a buffer that missed a 4K repaint still owes 4K, and a debt above a megapixel is
still painted rather than copied (D132).  It does not shorten a frame either, and the
eighth walk says why that is the right expectation: what a full repaint was spending was
the client composite, which any frame showing that window pays, and only the cheap fill went
away.  If a drag at 4K is to get faster it is the composite that has to change -- pixman
compositing a 3228x2252 window is ~10 ms and `--gl` is the documented answer, not a
damage-tracking one.  It does not touch direction, which is still
"paint into the buffer the display is not reading, and flip when the pixels changed"; a
frame that presents nothing still leaves the front buffer where it was, so the *same*
buffer can be drawn twice in a row -- which is now harmless, but the alternation is not
repaired.  It gives no answer for a buffer that missed a frame whose change nobody
recorded, because the debt is accumulated by the one presenter call per frame that is the
only recorder: if a future backend prepared frames without presenting them, the debt would
be silently short.  The nested half is covered by the parity gate and its unit tests, not
by a card run, since the nested backend never touches a card.

**The lesson.**  A history of the last *n* frames is a claim about how far apart a buffer's
paints can be, and that claim is the thing that broke: not the depth, but the premise.
Accumulating the debt removes the premise instead of widening the window, and the question
"what did this buffer miss?" stops needing a frame number.  The second lesson is about
where the bug was visible: two frames of log (`flip=none` then `req=full`) said more than
the statistics line could, because the statistics line had already averaged the frame
away.

## D134 -- Feedback is the promise, and a tranche is who it is made to

**Date:** 2026-12-01
**Status:** changed and tested: **633 tests, 0 failed** (12 new); `tinywl-parity` passes
(headless 53 checks, nested 62); `drm-gate` 55 checks, 0 failed; `render-dmabuf-gate` 36
checks, 0 failed -- including **`weston-simple-dmabuf-feedback`**, a real client that reads
the table, picks a pair and allocates a dma-buf this compositor then draws (7,500 non-black
pixels); `check-loads` and purity clean.  **Measured on card1**: a v5 GL session with a
fullscreen Vulkan client kept `direct=t` on **1460 of 1464 frames** (D126's number was 891
of 893 at v3), with the two frames it lost refused for *room* rather than for their layout --
see the third run below.  The popup half of the gate sentence is still unmeasured.
**Slice:** the last phase-5 protocol item -- `linux-dmabuf` feedback objects, roadmap 5d's
remaining half

D118 met a real defect with the only instrument the protocol had at version 3: the client
picks from what it is told, so the list had to be the *narrowest* true one -- the primary
plane's own table, intersected with what the renderer imports and filtered to the layouts
one framebuffer can name.  It worked (the Vulkan client stopped choosing a layout AddFB2
refuses), and it cost something the decision said out loud: a window that will be
*composited* was offered only the layouts a *fullscreen* frame needs.  At version 3 the two
promises -- `this can be scanned` and `this can be imported` -- have one channel, so the
list can only be as wide as the narrowest of them.

Version 4 splits the channel.  The format list becomes a table in a descriptor, indexed;
the sampling device is named; and the preferences are **tranches**, in descending order of
preference, each with a target device and its own flags.  A compositor with two devices and
two truths can finally say both:

| tranche | target | flags | pairs |
|---|---|---|---|
| first | the card's dev_t (the plane) | `scanout` | the plane's list -- D118's answer, unchanged |
| second | the render node's dev_t | none | the renderer's wider list, minus the first |

No scanout flag on the second means no scanout promise, which is exactly what
`importable but not scannable` is.  The order is the preference, so a client that wants the
best path tries the first tranche and finds it is the same list a v3 client was given.

**The device has to be the kernel's number, not ours.**  `main_device` and
`tranche_target_device` are an array of one `dev_t`: libwayland hands a client `(size, data)`
and the client `memcpy`s `sizeof(dev_t)` bytes, which it compares with the DRM nodes it can
open.  So `wayland.ffi:device-number` asks with **statx(2)** -- `struct statx` is a fixed
layout in `linux/stat.h` on every architecture, unlike `struct stat` -- and spells the answer
with glibc's `gnu_dev_makedev`.  The render node is the kernel's own topology, not a guess
from the card's name: `/sys/class/drm/<card>/device/drm/` lists every node of that GPU, and
the `renderD` one is where Mesa samples (card1's is 226:1, its render node 226:128).

**When there is no device, there is no version 5.**  `main_device` is not optional before
v6, and a made-up dev_t is a number a client will act on.  A surfaceless session -- headless
with no card behind it, which is what the nested and golden-test sessions are -- has nothing
to name, so `ADD-DMABUF-GLOBAL` advertises **3** and sends the deprecated events, exactly as
before.  The version is a property of the session, not of the interface: `+DMABUF-VERSION+`
is the newest promise available, and `+DMABUF-LEGACY-VERSION+` is the one every session can
keep.

**Version 5, not 4 or 6.**  4 is the feedback objects; 5's only protocol change is that the
`add` request now *requires* `invalid_format` for planes that disagree about their modifier,
which this code has checked since D78 discovered the two-plane AMD buffer.  Advertising 5
turns a courtesy into the promise it already was.  6 removes `main_device`, adds a
`sampling` tranche flag and `set_sampling_device`, and this compositor has exactly one
device to sample on -- there is nothing for a client to choose, so there is nothing to
promise; that stays its own slice, as the roadmap said.

**The pair, not the format, is checked.**  Version 4 also makes `invalid_format` the answer
for a format+modifier pair that was never advertised, which is what a client with a table
can be held to.  The check runs against the *union* of both tranches (a pair preferred for
compositing is still a pair we can import), treats `MOD_INVALID` as always acceptable (it
means `derive the layout from the memory`, and the card's import is the judge), and is
skipped below 4 -- a v3 client never saw a table and is judged by the format alone.  The
union is also what `invalid_format`'s message lists, so a client that gets it is told the
truth about what it could have sent.

**What changed.**  `cf.dmabuf` grows the table, the two devices and the tranches; a feedback
resource answers the whole set once, on creation, in the XML's order (table, device,
tranches, `done`), with the table in its own memfd.  `SCANNABLE-FORMATS` returns a second
value saying whether the plane honoured the intersection, so an empty intersection gets the
renderer's list *without* the scanout flag.  The `format`/`modifier` events are sent only to
a client below 4.  `cl-wayland-client` learns to parse what it asks for -- the table through
`mmap`, the tranche indices resolved against it -- which is what lets the unit suite check a
real client's view rather than the server's intentions.  `tinywl --drm` passes both device
numbers in; `make-headless-compositor` takes them for the gate and the tests.

**Evidence.**  The 10 new protocol tests: a 16-octet record read back as the pair it was made from; a
device argument of exactly `sizeof(dev_t)`; the two tranches in order with the plane's
indices first; no plane means no scanout flag; an unhonoured plane means no scanout flag; a
v5 client hears **no** deprecated event and parses the table, device and both tranches
through this project's own client; a v3 client still hears the two events and only the plane's
pair; a session with no device advertises 3; an unadvertised modifier is `invalid_format`
and a disconnect; and the advertised pair is imported.  The eleventh holds the two numbers
against the kernel itself: `wayland.ffi:device-number` equals `stat(2)`'s `st_rdev` for
card1, and `cf.backend.drm:drm-render-node-number` finds the `renderD` node the kernel lists
for that card.  Clause 29 then runs a client that is not ours:
`weston-simple-dmabuf-feedback` prints the tranches it received, chooses a GBM allocation
from them, and hands us a `DMABUF-BUFFER` we draw.  That client showed the whole
path working before any card run: a real allocator read a real table and produced pixels.

**What this does not do.**  It does not re-send feedback: the table and the devices are read
at open and fixed for the session, while the protocol allows a compositor to re-send when the
parameters change (a GPU hotplug, a modeset).  It does not differ per surface: every surface
gets the same table, because every surface here has the same plane behind it -- a
multi-output session is where that stops being true, and `get_surface_feedback`'s shape is
what will carry it.  It does not implement v6 (the sampling flag, `set_sampling_device`,
`invalid_dev_t_size`) and it does not check that a client's buffer was allocated on the
device it was told to use -- a client may ignore feedback, and its import is then the
answer.  It has not been read on a card in a session: the gate's client ran against a
headless GL session whose device numbers came from card1, which proves the numbers and the
table travel, not that a VT session's client allocates what the plane would scan.  That is
the first question of the next run, because vkcube and nautilus will now see version 5 where
D126's 891-frame direct-scanout run saw version 3.

**The first card run of this slice failed, and not because of it.**  The run was
`tinywl --drm --scale 2 --launch weston-simple-vulkan -f -o` *without* `--gl`, so the
renderer was pixman and `zwp_linux_dmabuf_v1` was never offered -- D72's first rule, and
nothing to do with version 5.  `weston-simple-vulkan` has no `wl_shm` path on a Wayland
surface, so it printed `Vulkan not supported on given Wayland surface` and asserted about
zero surface formats; the run's log said the screen was atomic, that a frame was drawn
(`draw=4.3ms` for a 4K repaint: pixman), and nothing at all about the dma-buf global, which
is the part worth fixing.  Reproduced here with a pixman headless probe: the global is
absent and the client dies with the same two lines.  `tinywl` now prints, before any client
can hit it, what it can be handed -- `drawing with pixman; zwp_linux_dmabuf_v1 is not offered
(this renderer cannot import a dma-buf), so a GPU client has no way to present -- --gl offers
it` -- and a GL session prints the version it advertises, which is 3 headless and 5 on a
card.  That line is the same rule as `cursorerr=` and `hotmax=` before it: the one client
that cannot fall back to `wl_shm` is the one whose failure says nothing about why.

**The second card run saw the protocol work and the gate sentence still unanswered.**  The
GL session was started with `weston-simple-vulkan`, and the log's first line is the new
diagnostic doing its job: `drawing with gles2; zwp_linux_dmabuf_v1 at version 5`.  The client
mapped, allocated from the table and presented through us for **1199 frames in 20 s** (~60
fps, `flips=1199`, `lost=0`, `switches=0`, `cursorplane=257`, `cursorerr=0`,
`cursorwait=1.0ms`), each frame composited from its dma-buf (`px=250000/1`).  So a real
Vulkan client on a real card accepted the table and the tranches: the protocol half of this
decision is confirmed on hardware.

What the run did **not** answer is the engaging half of D97's sentence, and the log says
why: every frame read `cli=0,0,500,500` with an ARGB buffer, so the decision refused at
`:transparent` -- correctly, because a window with alpha needs what is behind it.  The client
was windowed and alpha, i.e. not started with `-f -o`; the run's launch line named only the
program, which is why the line now names the arguments too
(`started "weston-simple-vulkan -f -o"`).  The `-f -o` run is the one that will say whether
a v5 client's own allocation still reaches the plane, and D126's 891 of 893 frames are the
number it has to match.

One thing in that run is worth its own question: alongside `:transparent`, the refusal log
says `:not-drawable` once -- "the client's buffer cannot be read right now" -- which is the
first time this slice has seen it with a GL renderer and a buffer that was, on the frames
around it, composited successfully.  D126's run had zero refusals, so either the windowed
path exposes a buffer whose import lags its first use, or the reason cycled through a
transient state; the refusal is said once per *kind*, so three lines is all the log can say.
The `-f -o` run answers it by not happening, or by happening again with the client's buffers
known to be opaque and covering.

**The third card run: the picture is the client's memory again, and two frames were lost for
room.**  `--drm --gl --scale 2 --connector HDMI-A-1 --launch "weston-simple-vulkan -f -o"`,
3840x2160, 20 s:

    frames 1198   flips 1196   sequence 1198   lost=2   direct=1194   switches=0
    draw=0.0ms on every direct frame, px=8294400/1 and cli-px=8294400/1 when a change came
    cursor=plane, cursorplane=1, cursorerr=0, cursorwait=1.0ms, fds=36
    direct=t on 1460 of the frame log's 1464 lines

The four lines that are not direct are the two startup frames (`cli=empty`) and **two lost
frames at the engage transition**:

    f=3 flip=lost   f=4 flip=lost   f=5 ... flip=ud=5/5 direct=t

and the log says what refused them: `the card refused an atomic commit (errno 28)` with the
plane's `FB_ID=161`, then `FB_ID=162`, then `vt: no direct scanout (commit): ... No space
left on device (errno 28)`.  ENOSPC is the errno the DRM documentation defines as the
driver having run out of "vram, iommu space or similar GPU address space needed for
framebuffer" -- a fact about the card's memory at that instant, on the frames where a 4K
client's two buffers were first pinned while the compositor's own buffers, the client's
imports and the modeset repair were all still fresh.  The frames after them went straight to
the plane, so the run recovered on its own: the refusals were about *room*, not about the
buffers.

**What changed.**  D121's memory of refused buffers is a verdict about memory (a layout the
plane will not take, a scaling limit), and it was written for a refusal that says
`drmModeAtomicCommit failed` -- which is where every such refusal is noticed, and not what
any of them are about.  ENOSPC is now its own answer, `:room`: the frame is lost, the buffer
is *not* remembered, and the same buffer is asked again; the line is said once per kind like
the rest, and it carries the buffer's layout and plane count --
`(XR24 modifier #x0 3840x2160, 1 plane)` -- because the two explanations that were on the
table (a DCC layout with planes the framebuffer path cannot name, and TTM pinning running
out) are told apart by exactly those numbers.  Everything else is unchanged: EINVAL is still
a verdict and still remembered, and not-master or a flip that never completed is still the
VT-switch case and still neither.

**Evidence.**  633 tests, 0 failed.  The new one refuses a flip with ENOSPC on a recording
card: the frame is `:lost`, `vt-output-direct-refused` stays empty, the refusal is `:room`,
the logged line names the layout and the plane count, and the same buffer goes direct as
soon as the card has room.  Under D121's classification it was remembered and the next frame
composited -- which is what the card run's *other* buffer did, and why the two lost frames
did not become a composited session.

**What this still does not do.**  It does not know how long the room will be missing: a card
out of space for a whole run loses every direct frame and says `(room)` once.  It does not
try a *permanent* refusal again (D121's rule stands -- that memory will not scan).  And it
cannot say which of the two 4K buffers was refused beyond the framebuffer id, because the
frame log does not carry the client's layout; the refusal line now does.

**The lesson.**  D118 narrowed one list because at version 3 there is one channel, and the
fix was right for the protocol that existed: the protocol's own answer to `two promises, one
list` was a second channel, not a narrower list -- and the version number was the part that
had to be earned first, because a session that cannot name a device is a session that must
not advertise 5.  The second lesson is about where device numbers come from: a compositor
that spells a `dev_t` its own way has told every Vulkan client on the machine that the GPU it
is rendering on is not the one it is presenting to.  The third is D121's, corrected here: a
refusal is classified by what it is *about*, not by the call that raised it -- the call only
says a commit failed, and one errno is the whole difference between a composited session and
the client's memory on the screen.  The moment a client engages is the moment the GPU's
memory is most crowded, so a refusal there is the least surprising one there is.

## D135 -- A menu is the reason direct scanout lets go, and the client that says so

**Date:** 2026-12-02
**Status:** changed and tested: **634 tests, 0 failed** (one new); `render-dmabuf-gate`
**43 checks, 0 failed** (seven new: clause 29's eighth case); `drm-modeset` 150 tests;
`tinywl-parity`, `popup-gate` (31), `drm-gate` (55), `input-gate` (34, one skip),
`xkb-gate` (90), `check-loads` and purity clean; `make check` passed every target up to
`drm-modeset`, which answers 77 in this image because there is no vkms (pre-existing).
**Measured on card1**, twice: phase 5's sentence is fully walked -- every frame the compositor
decided before the menu mapped went to the plane (358-360 of them), **none after it**, and
every frame after the menu closed went back to it (359-360), with no lost frame anywhere and
`cursor=plane` on all 1082 lines (the card runs below).
**Slice:** phase 5's last unmeasured sentence -- "direct scanout engages for a fullscreen
1080p client **and disengages on popup**"

D126 measured the engaging half on card1 (891 of 893 frames), and D134 re-measured it at
version 5 (1460 of 1464).  The second half was never measured, and it was not a missing
run: it was a missing client.  `weston-simple-vulkan -f -o` is a fullscreen dma-buf toplevel
with no menu of any kind, and `tests/c-client/wayland-popup-client.c` is a shared-memory
window with no dma-buf parent, so nothing here could be both things at once -- and a popup
over a *composited* window is not the question.  The question is what the compositor does
to a screen that is showing a client's memory when a second node appears on top of it.

**The mechanism was already there, and this slice proves it rather than adding it.**
`vt-direct-scanout-decision` refuses when the scene has anything but one client buffer, in
the `:items` clause; `vt-output-present-frame` gives the client's framebuffer back (retired
until the next flip, D125), drops the import, and calls `forget-vt-screen-contents` so that
the compositor's own buffers are no longer believed to describe the screen (D84's rule,
applied to a transition instead of a lost frame).  Nothing in the code changed to make a
popup disengage, and that is worth saying plainly: the slice's work is the instrument, and
the instrument found nothing wrong.

**The client is a fixture, and it is on a timer.**  In a real desktop a menu opens because a
person clicked.  The run that measures this one happens on a VT, where nobody can inject a
click, so `tests/c-client/wayland-dmabuf-popup-client.c` drives itself: fullscreen dma-buf
window for `--hold` seconds, an `xdg_popup` anchored inside its window for `--popup-hold`,
the popup destroyed, the window alone for `--hold`, exit 0 -- and one line per phase with a
timestamp, so the run's log says *when* `direct=` changed.  It is a C fixture linking
libwayland and libdrm like the others here (D1 applies to what we ship, not to the peer),
it binds `zwp_linux_dmabuf_v1` at **3** so it needs no feedback parser (D134's v5 path is
`weston-simple-dmabuf-feedback`'s job), and it redraws every frame because a client that
stops drawing is a client whose frames the compositor may rightly stop drawing -- and then
there would be no `direct=` lines to read.

**The buffer is the mode's size, not the layout's.**  A fullscreen configure is in layout
pixels (D115); a `wl_output.scale` says how many device pixels each of them is; so the
window's buffer is `configure × scale` with `buffer_scale` set to the scale.  On this
machine that is a 3840x2160 framebuffer at scale 2, which is the size of the CRTC's source
rectangle -- and it has to be, because a flip changes the plane's `FB_ID` and nothing else
(D97's presenter), so a buffer that is not the mode's size is a *scaling* request nothing
asks for.  The fixture says all of it out loud (`buffer 3840x2160, stride …, XR24 modifier
#x0, buffer_scale 2`) because a direct-scanout run that does not name the memory it handed
over is a run whose numbers cannot be checked against a photo.  That is also the one
property of this fixture that is not yet measured on a card: D134's Vulkan run engaged at
the same 3840x2160, and this client is built to reproduce exactly that framebuffer.

**The automated case counts the menu's pixels, then their absence.**  Clause 29's eighth
case runs the fixture against a headless GL session at 200x150 and asks the scene, not the
card: the window's buffer is a `DMABUF-BUFFER`, a menu maps over it, and the frame taken
then has **9,600 magenta pixels** (the popup, slid back inside the output by the
positioner's own rules) over **20,400 blue pixels** of the window -- the window is under
the menu, not replaced by it.  After the popup is destroyed the same capture has **zero
magenta** and the window in its third-phase colour (**29,271 red pixels**).  A headless
session has no plane, so no frame there is direct and no `direct=` transition can be
measured in it; what it proves is the client (both roles held at once, both pictures live,
the dismissal real) and the compositor's popup path end to end.

**The unit test pins the transition against a recording card.**  `cf.render.pixman` cannot
composite a client's dma-buf -- that is D72's rule, and why such a session never advertises
the global -- so the test drives the two calls `cf:render-frame` makes around the draw: the
preparer (which records the frame number against the buffer it will flip) and
`vt-output-present-frame`.  It asks, in order: one fullscreen opaque dma-buf window is
direct; a second direct frame keeps its history; a menu makes the decision answer `:items`
with `2 things are drawn`; the next present composites, names `:items` once as a kind,
clears `vt-output-direct-buffer` and `vt-output-direct-framebuffer`, tells the card to
release the framebuffer **and** the import, and empties both of the output's buffer tables
(the frame numbers and the damage debts) -- the "forget what the screen held" claim, which
is what makes the first composited frame after the menu paint whole; and when the menu is
gone the same buffer is imported a **second** time, because the plane had let the first
import go rather than merely stopped showing it (D125's reason for retiring the framebuffer
is that the flip that replaces it is the first moment releasing it is safe).

**The run.**  `scripts/dmabuf-popup-run.sh` builds the fixture, takes the screen with
`tinywl --drm --gl --scale 2`, starts the client on the session's socket once the screen is
programmed, writes everything to one interleaved log (`TINYWL_FRAME_LOG=1`, so frame lines
land between the compositor's own), gives the screen back, and then reads that log: the
renderer and the dmabuf version from the startup line, the buffer the client handed over,
and `direct=t` counts per phase with the refusal lines around them (`(empty)` for the
screen before the client, `(items)` for the menu, which is also where the popup phase
starts: a frame already in flight cannot be taken back).  It
exits non-zero if any of those is missing, and `--analyse <log>` re-reads a log without
taking the screen -- which is how the analysis was tested here, on a synthetic log with the
numbers D134's run produced.  `--control` runs the same client with no menu, so "the plane
never engaged" and "the plane did not let go" cannot be confused for each other; that
distinction is the whole reason the fixture has phases rather than one screenshot.

**The card run: the plane let go and took the screen back.**  `scripts/dmabuf-popup-run.sh`
from a text console, `--hold 6`, 3840x2160 at scale 2, twice
(`/tmp/cl-wayland-popup-run.19EpnR/` and `/tmp/cl-wayland-popup-run.b1xGXR/`):

    drawing with gles2; zwp_linux_dmabuf_v1 at version 5
    HDMI-A-1 is on again at 3840x2160 (1920x1080 layout, scale 2)
    both runs: 1082 frames, 719 direct=t, flip=lost 0, cursor=plane everywhere, ~60 fps

    run 2   f=3..360  direct   (358 frames)
            f=361     direct   but already in flight when the menu mapped
            f=362     the menu is in the scene: `(items)`, composited from here
            f=362..721         composited (360 frames)
            f=722     direct again, the same buffer back on the plane
            f=722..1081        direct (360 frames), then the teardown frame
    run 1   the same frames; the one in-flight frame fell on the other side of the
            client's phase line, which is why its summary read 360 / 0 / 359

The disengagement is one frame, and it says everything the unit test claims:

    f=362 front=->0 dmg=full chg=full cli=1280,720,240,160 req=empty draw=3.8ms cursor=plane
    f=363 front=0->1 dmg=full chg=0,0,3840,2160 cli=0,0,3840,2160 req=full px=full
    f=722 front=1->  dmg=full chg=full req=1540,720,372,364 direct=t draw=0.0ms cursor=plane

`cli=1280,720,240,160` is the menu: the positioner anchored it at (640,360) in layout pixels,
which is (1280,720) 240x160 on a scale-2 screen.  `dmg=full` on that frame is D84's rule doing
its job -- the compositor's own buffers were not a description of the screen any more, so the
first composited frame painted whole -- and `draw=3.8ms` is the 4K window composited once after
358 frames of `draw=0.0ms`.  Frame 722 is the plane taking the same buffer back: `front=` goes
to NIL (a direct frame is not one of our buffers, D98), the frame is full, and there is no lost
frame this time -- D134's two ENOSPC refusals at the first engage did not recur.  Every line
carries `cursor=plane` and `ud=n/n`, so no flip was refused and none was lost: 1082 frames,
1082 completions.  The only composited frames in the run are the two startup ones, the menu's
360, and the teardown after the client exited -- and the log names all three situations,
because `(empty)` and `(items)` are now different kinds.

**The run found three defects, all in the instrument.**  First, the script opened one log with
`>` for the compositor and `>>` for the client: two file offsets in one file, so the
compositor's next line was written *over* the client's, and every `dmabuf-popup:` phase line
was silently clobbered -- `client.log` came out empty.  The frames survived (they are the
compositor's own stream), which is how the run could still be read at all; the script now
creates the log once and appends from both writers, and the analysis refuses a log without the
fixture's own phase lines.  Second, the compositor never said *why* the plane was refused at
the transition: the startup frame (an empty screen) had already been refused as `:items` with
`0 things are drawn`, and a reason is reported once per *kind*, so the menu's `2 things are
drawn` was not news.  That is the same classification mistake D134 fixed for ENOSPC, one place
over: an empty scene is not a count.  The decision now answers **`:empty`** with
`nothing is drawn: there is no client window to scan`, so a run's first refusal names the
empty screen and the menu's `:items` is the second line; the unit test asserts exactly that
pair of lines.  Third, and this one only the second run could show: the analysis attributed
frames to phases by the *client's* phase line, and a frame the compositor had already prepared
before the menu mapped then looked like a direct frame in the popup phase (run 2 reported
`1 direct frame(s)` and the script failed).  It is not: the plane cannot take the menu off a
frame it is already presenting, and the compositor says exactly when it let go -- the `(items)`
line -- so the popup phase is now counted from that line, the frames in between are reported
as in flight, and more than two of them would be a compositor that cannot see a menu.  Run 2's
analysis is green on all thirteen checks; run 1's log predates the `:empty` fix and is kept as
the record of what it looked like.

**The lesson.**  A gate sentence with two halves needs two instruments, and the missing one
here was a *peer*, not a code path: the compositor had been refusing multi-item scenes since
D97, and no client in the repository could put a menu over a directly scanned buffer, so the
half that "did not work" was the half nobody had asked.  The second lesson is the shape of
the instrument: a measurement that has to happen on a VT cannot depend on input, so the
fixture is scripted, prints its phases with timestamps, and hands over a buffer whose size
and layout it states -- because the compositor's `direct=` is one number and the run has to
be able to say what memory that number is about.

## D136 -- The frame has two costs, and a gate that measures neither is a number nobody runs

**Date:** 2026-12-02
**Status:** changed, tested and **measured on card1**: **639 tests, 0 failed** (five new);
`perf-gate` **10 benchmarks, 0 failed** (new, and a `make check` target);
`render-gles2-gate` 15 checks (two new, the timer query); `render-equivalence` 30;
`render-gate` 47.  Measured off-machine: pixman 1080p p95 0.55-0.70 ms, 4K p95 7.30 ms
(reported, not enforced); gles2 1080p p95 0.03-0.07 ms of *submission* time; idle compositor
0.00 % CPU; a `wl_display.sync` roundtrip p95 16 µs.  Measured on card1, at 3840x2160 with a
menu composited over a fullscreen dma-buf client: a **full 4K repaint is 3.1-4.2 ms of card
time** (`gpu=`) against 0.1-3.7 ms of CPU time (`draw=`), a **partial 4K frame is 0.1 ms on
both**, and the two clocks do not agree about which frame was expensive -- see the table
below.  Phase 5's exit gate is now met on all three bullets.
**Slice:** phase 5's exit-gate sentence, "measured: frame time, CPU time, GPU time" -- before
phase 6, so that a new layer does not start on a gate nobody finished

Phase 5's gate has three bullets.  Two were met: dma-buf clients of both kinds render and
fall back (clause 29, D78-D80, D134), and direct scanout engages and disengages (D126, D134,
D135).  The first -- "measured: frame time, CPU time, GPU time" -- was half met in a way that
is easy to miss: the *equivalence* half was met and beaten (clause 27 compares byte for
byte, which is stronger than a tolerance), and the *measurement* half had numbers that look
like measurements and are not.  `draw=0.0ms` on the direct-scanout runs is the plane, not
the renderer: nothing was drawn.  The only 4K frame-time walk was pixman's (D133: `draw` p50
9.9 ms, p95 19.6).  And nothing anywhere measured the *card's* time -- no timer query, no
`perf`, nothing.  `docs/testing.md` §9 has carried a threshold table since phase 2 with no
script behind it, so "a regression fails the build" was a sentence about a build that did
not run it.

**The frame has two costs, and they are different clocks.**  The compositor's is CPU time to
draw and submit -- what `compositor-draw-ms` counts and a frame log's `draw=` reports (D113).
The card's is the microseconds between the first and last command it executes for that frame,
which no number on this side of the driver can infer.  A frame can issue in 20 µs and take
12 ms on the GPU; a gate that only measured the first would call that free.

**`scripts/perf-gate.sh`: the §9 table, enforced.**  It builds each scene itself -- opaque
`wl_shm` windows tiled over a headless output, their pixels in a real memfd, so the GL path
uploads them and the pixman path reads them -- and runs four cases on each renderer: 1080p at
1, 5 and 20 surfaces and 4K at one, each a *whole-screen* repaint (`invalidate-output`, so a
window that happens to be unchanged cannot hide the composite).  p95 and not the mean,
because a threshold about "a frame" is about the frames a person notices.  The two
renderer-independent numbers are measured in the same script: idle CPU over two seconds of a
compositor with nothing to draw, and a `wl_display.sync` roundtrip through the compositor's
own socket (a real client in this process, so the measurement is the protocol's cost and not
a process switch).  The pixman 4K row is printed and not enforced: the 4K thresholds are the
GPU path's promise, and pixman is the fallback that exists so a machine without a GPU still
works.  And §9's first two rows -- message encode/decode, a pointer motion -- are marked
"not built" rather than counted as met, because they are still thresholds without an
instrument.

**`gpu=` in the frame log: the card's own time, and the honesty of a lag.**  A GLES2 context
with `GL_EXT_disjoint_timer_query` gets a ring of three queries: one opened before a frame's
first draw, one closed after its last, and the result read on a later frame -- never waited
for, because waiting for a query stalls the pipeline it is measuring and changes the number.
So a frame line's `gpu=` is the most recently *completed* measurement, one or two frames
behind the frame it describes, and the frame log prints the field only when there is one: a
driver without the extension prints nothing rather than `0.0ms`, and the startup line says
which it is -- `the card's frame time is measured (GL_EXT_disjoint_timer_query)` or `not
measured by this renderer`.  `GL_GPU_DISJOINT_EXT` is respected: a disturbed interval is
discarded and counted, never reported as a rate.  The generics are on `cf.render` and default
to no-ops answering NIL, so the renderer seam keeps one promise for every renderer and a
renderer without a card says so rather than lying.

**Two debts a new layer should not inherit, paid in the same slice.**  Three docstrings
carried an unescaped quote, so the string ended there, the rest was read as code (four
undefined-variable warnings on every clean build) and `(documentation ...)` returned half a
sentence in the shipped image: `read-connector`, `drm-cursor-commit-legacy` and
`record-frame-damage`, now escaped.  And `vt-output-direct-refused` kept a reference to a
client's `wl_buffer` after the client destroyed it -- a verdict about memory that was no
longer anyone's -- so `vt-buffer-refused-p` prunes dead entries on the question, the same
shape as `prune-surfaces` (D26), with no registry of outputs and no weak pointers.

**The 4K card run: the two costs, on the machine, on different frames.**  Phase 5's exit
gate asks for the *GL session* measured, and `scripts/dmabuf-popup-run.sh --hold 6` on card1
is that session -- it composites 360 frames at 3840x2160 with a menu up, which is a 4K frame
the renderer actually draws.  `/tmp/cl-wayland-popup-run.0E1nQj/`, startup line:

    tinywl: drawing with gles2; zwp_linux_dmabuf_v1 at version 5; the card's frame time is
    measured (GL_EXT_disjoint_timer_query)

    1082 frames, gpu= on 1081 of them, gap p50 16.7 ms in every phase (~60 fps)
    phase direct   358 frames, 358 direct   draw p50 0.10 p95 0.20   gpu p50 0.10 p95 0.10
    phase popup    361 frames,   1 direct   draw p50 0.10 p95 0.20   gpu p50 0.10 p95 0.20
    phase settle   360 frames, 360 direct   draw p50 0.10 p95 0.20   gpu p50 0.10 p95 0.10

and the whole-screen repaints inside those phases, which are the frames the §9 threshold is
about:

    phase direct   (draw 6.9 ms, gpu 1.3 ms)   (draw 0.1 ms, gpu 3.9 ms)   first paints
    phase popup    (draw 3.7 ms, gpu 0.1 ms)   (0.1, 3.1)   (0.2, 4.2)      menu, colour change
    phase settle   (draw 0.1 ms, gpu 3.0 ms)                              the plane letting go

Read the pairs: **the frame that cost the CPU 3.7 ms cost the card 0.1 ms, and the frame that
cost the CPU 0.1 ms cost the card 3.1 ms.**  That is the argument of this decision in one
table -- one clock calls a frame free that the other says is 4 ms of work -- and it is why
the threshold's "CPU ms/frame" and the frame log's `gpu=` are two fields and not one.  A full
4K repaint on the GL path is ~3-4 ms of card time against pixman's 7.30 ms of CPU p95
(headless, D136's gate); a *partial* 4K frame is 0.1 ms on both clocks, and the direct frames
carry `draw=0.1ms` because the compositor paints the client's damage into its own buffer and
then presents the client's instead -- work the plane makes pointless, which is D132's subject
and not this one's.  The same run is also the third confirmation of D135 (nothing after the
refusal went direct, everything after the menu closed did).

**What this does not do.**  It does not time a message's encode or decode, or a pointer
motion, which §9 still lists.  It does not make `draw=` include the GPU's work: `draw=` stays
CPU time and `gpu=` is the other number, deliberately separate because they answer different
questions.  It does not measure a *copy* frame's GPU time: the repairer runs before the query
is opened (the copy is outside `draw=` too, D74), so a frame repaired by copying prints
`cpy=` and no `gpu=` -- the gap is the same one `draw=` has had since D74.  It does not report
GPU time in the soak's stats line; the frame log has it, and a soak that needs it reads the
log.  And it does not print `gpu=` on a frame that drew nothing: `px=empty` frames open no
query, so the number in hand would belong to a frame several lines back (the frame line passes
it only when the frame painted, which the unit suite pins).

**The lesson.**  A threshold table with no script is a wish, and the number that looks like a
measurement is the one to distrust: `draw=0.0ms` was true, was printed by the frame log, and
said nothing about the renderer because the frame never reached it.  The second half is the
same classification argument as D134's and D135's, one instrument further out: a frame's cost
is a fact about *two* machines, and the compositor can only be honest about the one whose
clock it owns -- so it asks the other for its own number, says when it cannot, and never
prints a zero it did not measure.

---

## D137 -- `coppice` starts with a model, not a config: one output, nine workspaces, a layout

**Date:** 2026-12-02
**Status:** implemented, tested and **walked with a real client**: **659 tests, 0 failed**
(20 new in `wayland.test.coppice`); a headless session maps `weston-simple-shm` into
workspace 1, focuses it, places it at the output's origin, and hides it when workspace 2 is
switched to.
**Slice:** phase 6's core item -- the compositor object, one output, its workspaces, and a
master/stack layout

Phase 6 opens with a choice of order.  The roadmap lists the compositor object before the
layouts, and the layouts before the config; that order is right for a reason worth saying
out loud: a config reader needs something to configure, and a keybinding table needs
commands to bind.  So the first slice is the smallest thing that is unmistakably a
compositor and still fits in one reading: a session that takes clients, puts each new
window in the current workspace of the focused output, and tiles it.

**A workspace is policy state, and it is not the scene.**  A `WORKSPACE` holds a name, an
ordered list of windows, a layout and the window that last had the keyboard.  The scene
already holds a node per window and the framework already keeps a focus stack; both are
answers to different questions.  The scene answers *what covers what*, the focus stack
answers *who is next when the focused window closes*, and the workspace answers *which
windows are shown together and in which slot*.  Keeping the three apart is what lets a
workspace be hidden without destroying its windows and shown again with its order and its
focus intact, and it is why switching workspaces is a visibility change plus a re-layout
rather than a remove-and-re-add.

**The layout is arithmetic and nothing else.**  `LAYOUT-RECTANGLES` takes a layout, an
output size and a count, and returns rectangles; it never touches a node, a client or a
protocol.  All of the ways a tiling can be wrong -- a ratio that leaves the stack a
negative width, a gap counted once instead of between every pair, a master count larger
than the number of windows -- are then wrong on numbers, in a unit test, instead of wrong
on a screen.  `APPLY-WORKSPACE-LAYOUT` is the bridge: it moves each node to its slot's
origin and asks the client for the slot's size.

**A window's size belongs to the client, and the compositor can only ask.**  The position
is set directly; the size is a configure, and the client answers by committing a buffer.
`PLACE-WINDOW` asks only when the toplevel's last configure is not already this size, and
the server coalesces a configure to one send per cycle (`REQUEST-TOPLEVEL-SIZE`), so a
workspace switch with three windows does not queue nine allocations.  This is also why the
slice's demo is honest before any client honours a configure: a window that ignores the
size is composited at its own size, in its slot's corner, not stretched.

**The framework prunes the scene during the render pass, so policy must prune too.**  A
closed window leaves `COMPOSITOR-SURFACES` when the next frame is drawn, which keeps the
destroy out of the middle of the render walk.  A workspace that only learned about windows
at map time would keep a slot for a surface that no longer exists, and the layout would
leave a hole.  `PRUNE-WORKSPACES` is the matching half, run after each cycle: it removes
dead surfaces from every workspace, re-lays the current one out, and hands the keyboard to
the workspace's remembered window when that is still a live one.  The cost is a scan of a
small list per cycle; a hook in the framework would be cheaper, and this is the slice that
says so before adding one.

**What the slice deliberately leaves out.**  The session is headless.  Nested and DRM
sessions, crash-safe shutdown and the state file are the rest of the roadmap's first core
item; the output/workspace split is already the shape those need, because a second output
is another `COPPICE-OUTPUT` in a list rather than a rewrite.  There is no config reader,
no rules, no scrolling layout, no launch binding and no eval channel yet: `coppice:main`
takes five options and the running image is reached by attaching a REPL.  The default
socket name is `coppice-1`, not `wayland-0`, for the same reason tinywl uses `tinywl-1`:
the session this compositor is developed inside very likely owns `wayland-0`.

**The lesson.**  A workspace and a scene are both lists of windows, and the temptation is to
make one the other.  They diverge at the first question either cannot answer: a hidden
workspace is not in the scene, and a popup is in the scene but in no workspace.  The slice
spends two small classes and a scan per cycle to keep them separate, and the payoff is a
model where hiding, showing, reordering and focusing are each one function with one
meaning.

---

## D138 -- A session owns what the screen is made of, and the file remembers where it was

**Date:** 2026-12-02
**Status:** implemented, tested and **walked in all three modes that this machine can
walk**: **666 tests, 0 failed** (27 in `wayland.test.coppice`, seven new); a nested coppice
inside the session this was written in took `weston-simple-shm`, titled it, and laid it out;
a headless session on a temp `XDG_STATE_HOME` wrote `(:version 1 :outputs (("output-1"
"1")))` with mode 0600 when SIGTERM ended it, and a session that finds a workspace name in
that file starts showing it.
**Slice:** the rest of phase 6's core item -- nested and DRM sessions, the seat and device
wiring, shutdown that gives the screen back, and the state file

D137 gave the compositor a model.  This slice gives it the places a compositor actually
runs, and takes the first step that makes a restart feel like the same session: it
remembers which workspace each output was showing.

**A session is the unit of lifecycle, not the compositor.**  A headless compositor is a
display and a frame in memory; a nested one is a window in somebody else's session, and a
VT one holds a seat, a card, an input driver and the right to program a CRTC.  Those are
different things to open and different things to close in a different order, and the
compositor is the one part they share.  So `SESSION` owns them, `START` opens them and
`STOP` gives them back, and `COPPICE:*SESSION*` is what a REPL reaches.  `MAKE-COPPICE`
stays as the headless constructor, which is also what the unit tests build when they want
a model and not a screen.

**A backend that creates the compositor needs a second entry point.**  The nested backend
calls `MAKE-HEADLESS-COMPOSITOR` itself, with the class it was given, because it has to own
the display from the first byte.  So the policy -- output, workspaces, bindings, state --
moved into `INITIALIZE-COPPICE`, which runs after the compositor exists whichever backend
made it.  A nested window resized by its parent updates the framework's compositor size,
and `SYNC-OUTPUT-SIZE` copies that to the output once per cycle, so the layout follows the
window rather than the size the session asked for at startup.

**The VT order is the constraint, and it is the same one tinywl proved.**  Opening: the
seat first (the provider enables it inside `open`), the card from the seat, the mode from
the card, the compositor at the layout size, the frame hooks, the seat's enable hook, then
libinput through the same seat.  Closing: the input driver, then the VT output -- which
restores the CRTC and gives the screen back while the descriptor and saved state are still
here -- then the seat, then the display.  A nested session destroys its window in the
parent before its own buffers, so the parent unmaps a window instead of noticing a dead
socket.  Every step is independent and stopping twice is safe, because a signal handler and
an `UNWIND-PROTECT` can both arrive.

**The state file is small, untrusted, and replaced atomically.**  Version 1 is one form:

    (:version 1 :outputs (("output-1" "2")))

It is read with `*READ-EVAL*` nil, the `KEYWORD` package and a 64 KiB cap, and a missing
file, an unreadable form, a wrong version or a malformed body is a log line and a default
session.  A recorded workspace that no longer exists is ignored for the same reason.  Writes
go to a temporary file beside the state, are chmodded 0600, and are renamed over it; the
directory is 0700.  The file is written on every workspace switch and once on the way out,
which is cheap at human pace and means a crash loses at most the switch that was in flight.

**What this does not do.**  There is still one output.  Hotplug, output configuration and
the workspace-to-output mapping are the next slice, and the state's per-output shape is
already the form that mapping needs.  There is no config reader, no rules, no launcher and
no eval channel; `--help` is the interface and a REPL is the control surface.  The frame
log and soak statistics that tinywl carries are not here yet, because there is no number
this slice needed to read off a long run.

**The lesson.**  The screen is not the compositor's to hold: it belongs to the seat that
handed over the card, and the order in which it is given back is the whole difference
between a compositor you can switch away from and one that leaves you on a black VT.  The
same is true of a parent's window and of a state file: each is held by something else, and
the slice's job is to release them in the order their owners can still act on them.

---

## D139 -- The configuration file is data: read it with no reader macros, check it against a schema, then apply it

**Date:** 2026-12-02
**Status:** implemented, tested and **walked with two real clients**: **689 tests, 0 failed**
(23 in `wayland.test.config`); a headless session started with a file that asks for a
0.6 master ratio, 8-pixel gaps and an 8-pixel margin put two `weston-simple-shm` windows
at (8, 8) and (481, 8), which is exactly the arithmetic the layout gives; `--check-config`
reports a valid file in one line and an invalid one as `file:line: message (hint)`.
**Slice:** phase 6's configuration reader, schema and `--check-config`

A configuration file is the first thing in this project that a person writes by hand and
the compositor reads as input.  That makes it the first place where "read it as data"
has to mean something stronger than `*READ-EVAL*` NIL.

**The reader refuses every `#` macro, not just `#.`.**  `*READ-EVAL*` NIL stops `#.`, but
`#'`, `#x`, `#\`, `#;` and the rest are still there, and a config file needs none of them.
The readtable is a copy of the standard one with every dispatch macro replaced by a
function that signals `CONFIG-ERROR`.  The symbols are read into `COPPICE.CONFIG`, a
package with no functions in it, so a form is a list of symbols and values and nothing
can be called on the way in.  The file is capped at 512 KiB, each form at 32 levels of
nesting, and the file at 4096 forms; the line a form starts on comes from skipping
whitespace and `;` comments before reading, so a diagnostic points at the form and not at
the tail of the previous one.

**A schema, and a suggestion.**  Three sections exist: `layout` (the default), 
`workspace-layout` (one workspace's own), and `bind`.  Each has two positional arguments
and a fixed set of keyword options with types (`positive-integer`, `ratio` from 0.1 to
0.9, `key-spec`, `command-form`).  An unknown section, an unknown key, a wrong type, an
odd keyword list, a duplicate binding and a repeated default layout are all errors; the
message names what was expected and the hint names the closest legal spelling
(`:master-cont` suggests `:master-count`).  References are checked when the session knows
the workspaces it will create: `(workspace-layout "9" ...)` on a nine-workspace output is
fine, on a three-workspace one it is an error, and `--check-config` without a session
checks only what does not need one.

**Bindings are commands, not code.**  `(bind "Super+Return" (quit))` is data: the action
must be one of the commands the schema lists (`quit`, `switch-workspace`,
`focus-next-window`, `focus-previous-window`), with the argument count and types its
entry gives.  `APPLY-CONFIG` turns it into a closure at apply time.  `:spawn` is
deliberately not in the dialect yet, because starting a process needs supervision this
session does not have; a config that tries it is told so rather than silently ignored.
The key specification is parsed here (`Super+Shift+1` is mod4, shift and the key `1`),
with unknown and repeated modifiers refused.

**Applying is one function, and it is reversible.**  Parsing is side-effect free; only
`APPLY-CONFIG` touches the compositor.  It removes the bindings the previous application
installed, reinstalls the built-in defaults, then puts the configuration's bindings on
top, so a binding the file overrides returns to its default when the file stops asking
for it.  Every workspace gets the default layout and a named workspace gets its own; the
windows are laid out again and a frame is requested.  `(current-config)` returns the
applied object and `(config-schema)` the dialect, both from the running image.

**What this does not do.**  There is no reload yet: no inotify watcher, no SIGHUP, no
diff-and-roll-back.  There are no `output`, `device`, `rule`, `layer-rule`, `startup`,
`env` or `control` sections, because none of them can be applied honestly yet; the schema
refuses them as unknown rather than accepting a setting it would ignore.  The migration
table from Umbriel's TOML keys is not written.

**The lesson.**  `(set-dispatch-macro-character #\# char fn)` takes the readtable as an
*optional last argument*, and its default is `*readtable*`.  Building the config readtable
without passing it therefore rewrote the standard readtable for the whole image: every
later file compiled in that process failed on its first `#:cl-user`, including the
session code the change was supposed to enable.  The failure is three files away from
the cause and reads as "`#:` is not allowed in a configuration file" while compiling
`session.lisp`.  A function whose default is a global is a function that changes the
global when you meant the copy.

---

## D140 -- The user's code is an extension surface: Lisp config and plugins, behind one explicit step each

**Date:** 2026-12-02
**Status:** accepted (design); implementation is a phase 6 item.
**Slice:** what the configuration file may do beyond declarative sections

D11 made the config a schema-checked list of sections and left arbitrary Lisp behind an
`(enable-lisp-config)` opt-in, and architecture §8 has always said redefinition between
dispatches is how the image is upgraded.  Together those answer "can the user define a
function or modify one?" -- yes -- but they did not answer the rest of the question: where
does user code live, what may it touch, when is it loaded, what does reload mean for code,
and how does a user ship a reusable extension?  A config that is allowed to `defun` but has
no package of its own, no command registration and no plugin contract is an opt-in without
a shape.

**Decision.**  Three levels, each a step the user takes explicitly:

1. Declarative (the default): data, schema-checked, nothing evaluated.
2. Lisp config: `(enable-lisp-config)` as the first form makes the file code, evaluated in
   `COPPICE-USER` after the safe reader has read it.  The section forms remain available as
   macros that register the same data the default reader would have produced; `bind` quotes
   its action, so a binding is still checked data.
3. Plugins: `(plugin "name")` loads `$XDG_CONFIG_HOME/coppice/plugins/name.lisp` (or an
   explicit `:path`) into its own package, `COPPICE.PLUGIN/NAME`, once per session, before
   bindings resolve.  A plugin is a file, a package and a contract -- no shared-library ABI
   and no build step.

The extension points are named, and there are four:

- `define-command` defines an ordinary function and records its name, lambda list and
  docstring; `bind` may call it, `(commands)` lists it, and the eval channel reaches it.
  This is a registry only for names the image did not have at build time, which is exactly
  the set the schema cannot see; the built-in commands are still ordinary functions (D14).
- `layout` and `layout-rectangles`: a plugin subclasses the layout seam to add geometry.
- The documented CLOS generics (`cf:on-new-toplevel`, the pointer and keyboard hooks): a
  plugin specialises them instead of monkey-patching.
- Redefining a built-in function or method.  It stays supported, because it is how the
  compositor itself is developed and it is the upgrade path between versions; policy is
  called through symbols, so a redefinition takes effect on the next event.  It is the last
  resort, not the first: a command or a hook is what to write when the behaviour has a name.

**Load order, and what the checker may do.**  Read data, validate it, load plugins, evaluate
the Lisp config, resolve binding commands against built-ins and user commands, apply,
publish.  `--check-config` validates the data and checks that every `(plugin ...)` file
exists where plugins live; it does not execute plugin code, because a checker that runs what
it checks is not a checker.  A plugin that fails to load stops the session before any state
is applied, with the file and the backtrace in the log.

**Reload is data-transactional and code-re-evaluating, and that asymmetry is the decision.**
Declarative state is diffed, applied and rolled back.  Code is re-evaluated: definitions are
replaced, and a definition the new file no longer contains stays in the image until restart.
Loading code into a throwaway package and swapping it would break every closure and binding
that captured the old definitions, and calling that a rollback would be a lie.  A plugin may
define `plugin-unload` to release resources; it runs before a reload re-evaluates the file.

**Consequences.**  A plugin can do anything the compositor can, because it is the same
image; the security boundary is the opt-in, the user's own file and the trusted-directory
convention, not a sandbox.  The declarative default still answers the wiki-paste case.  The
extension API becomes a documented surface with tests and an example plugin, so a user's
extension follows a stable path instead of redefining internals that may move.  The cost is
that a redefinition cannot be rolled back without a restart, which the reload diagnostics
must say rather than imply otherwise.

**Not built.**  No sandbox for plugins, no separate plugin registry or package manager, no
binary ABI, no package-swap rollback for code, and no evaluation during `--check-config`.
Those are deliberate: each would either weaken the "my code, my machine" contract or promise
a rollback the image cannot keep.

---

## D141 -- The configuration is Lisp, the way init.el is: evaluated, extensible, and checked without being run

**Date:** 2026-12-02
**Status:** accepted (design); implementation is the phase 6 configuration items.  Supersedes
the *read-as-data default* of D11 and the *data/opt-in/Lisp/plugin ladder* of D140.  Keeps
their section schema, their checker, D140's extension API and plugin contract, and the
atomic application of state.
**Slice:** what the configuration file is, after the goal was stated as "flexibility similar
to Emacs configuration"

D11 and D140 were built around a safety argument: a config pasted from a wiki should not
execute code, so the file is read as data and Lisp is an opt-in.  The goal this project is
actually for is an editor-like compositor, and an editor's configuration is not a data
dialect with an escape hatch.  `init.el` is Lisp: it defines functions, redefines them,
adds hooks, advises commands, loads packages and computes values, because a configuration
language with the syntax of code and the power of neither is the worst of both.  A
compositor whose entire state is an image should not be harder to extend than the editor
whose state is an image.

**Decision.**  `init.lisp` is read and evaluated in `COPPICE-USER`, with the declarative
sections available as ordinary functions and macros from `COPPICE.CONFIG`.  There is no
`enable-lisp-config` gate: the file is code, and a file made only of section forms is the
simple case of code, not a different language.  The surface is everything the image can do:

- **Definitions.**  `defun`, `defmacro`, `defmethod` and `setf` live in `COPPICE-USER`;
  redefinition works because policy is called through symbols between dispatches
  (architecture §8).
- **Hooks.**  Events have `-hook` variables with `add-hook` (`:append`), `remove-hook` and
  `run-hooks`: `startup-hook`, `config-reloaded-hook`, `window-mapped-hook`,
  `window-closed-hook`, `workspace-switched-hook`, `focus-changed-hook` in v1.  Reacting to
  an event does not require replacing the function that handled it.
- **Advice.**  `advise`/`unadvise` with `:before`, `:after` and `:around` wrap a named
  function, so a built-in command can be adjusted without being copied.  For a documented
  generic a method is the Lisp way and is preferred; advice covers the plain functions and
  commands without dispatch.  Redefining an advised function replaces the wrapper; advice is
  applied after the definition it wraps, or re-applied on reload.  Stable targets are
  registered commands and documented generics.
- **Plugins.**  `(load-plugin "name")` loads
  `$XDG_CONFIG_HOME/coppice/plugins/name.lisp` into `COPPICE.PLUGIN/NAME`; `*plugin-path*`
  is the load path, `load` and `require` are the other ways in, and an ASDF system in the
  plugin directory loads with `(asdf:load-system ...)`.  A plugin is a file, a package and a
  contract; there is no package manager.
- **Commands and layouts** remain the two named extension points from D140 (`define-command`
  records the name, lambda list and docstring so `bind` and `(commands)` can see it; a
  layout subclasses `coppice:layout`).

**What stays from the safety argument, and where it moves.**  The guarded path is the
checker, not the loader.  `coppice --check-config` still uses the safe reader -- `*READ-EVAL*`
NIL, every `#` macro refused, size and depth caps, line numbers -- and checks the declarative
forms it can see without evaluating anything, and says so: a clean check means the file is
well formed, not that it runs.  A config error at startup is reported with file and line and
the session continues on the previous configuration or the defaults; `--debug-config` enters
the debugger at the failing form for a terminal.  Reload re-evaluates the file and reapplies
the sections: declarative state is diffed and rolled back on failure, code is redefined and a
definition the new file no longer contains stays until restart.  That asymmetry is D140's and
is kept, for the same reason: a package swap would break the closures and bindings that
captured the old definitions.

**Consequences.**  The config is as powerful as the compositor, and as dangerous as any
program the user runs; the boundary is file ownership and the user's own directory, exactly
as it is for `init.el`.  The declarative sections stop being a parser and become a
convenience with a checker attached, so D139's reader is the checker's reader.  The examples
in the manual become Lisp, and the extension API must be documented and stable, because it is
now the seam between a user's code and an image that keeps changing.  A broken config can no
longer be caught by refusing to evaluate it; it is caught by reporting the form and keeping
the session alive, which is the failure mode an editor has.

**Not built.**  No sandbox, no `early-init.lisp`, no package manager, no code rollback, and
no evaluation during `--check-config`.

---

## D142 -- Two grouping models, one membership relation: a desktop is a tag set with an exclusivity rule

**Date:** 2026-12-03
**Status:** implemented in the model, tested (**718 tests, 0 failed**, 29 of them new); no
config section yet, and no rendering.
**Slice:** what a group of windows is, and how the two familiar kinds of grouping relate

Windows are grouped two ways in the field, and users ask for one or the other by name.
Conventional **virtual desktops** (GNOME, KDE, most tiling WMs) put every client on one
desktop: switching desktops hides the clients of the other ones, and moving a client to
another desktop removes it from the first.  **Tags** (StumpWM, `dwl`, `mango`) let one
client answer to several tags at once: it appears in each of them, arranged differently
in each, and selecting a tag shows every client that carries it.

The model has one relation, not two.  A client's membership is a place in a group's frame
tree; a group is a named set of frames; a region shows exactly one of its groups.  The
only difference between the two models is what an assignment is allowed to leave behind:

- **`:DESKTOPS`** -- assigning a client to a group removes its membership in every other
  group of that region, so it is in one place, which is what a desktop collection means.
- **`:TAGS`** -- assigning a client to a group keeps its memberships in the other groups
  of the same region, so it is in several, which is what a tag collection means.

That is exactly the subset relation the two models really have: a desktop collection is a
tag collection with the rule *no client in two groups*.  Writing it as one relation plus a
rule means the frame tree, the layouts, the overview and the single-display invariant are
the same code for both, and the difference is one conditional in `ASSIGN-CLIENT`.  Writing
it as two models would have meant two arrangements, two move operations, and a bug in each
that the other does not have.

**The choice belongs to a region, not to the session.**  A screen divided in two can run
tags on one side and desktops on the other, because a region is already the unit that owns
a selection and a layout.  A single setting would have been simpler and would have been
wrong the first time somebody wanted a tag set next to a conventional desktop row.

**The names in the code are the old ones.**  The type is still `WORKSPACE`, `WORKSPACES`
still lists a region's groups, and the config still says `workspace-layout`, because a
group of windows arranged together is what those names always meant; `:TAGS` regions are
the case where "workspace" is not the word a user would choose for them.  Renaming the
type and every call site in the same slice as the behaviour change would have made the diff
unreadable and the two changes impossible to bisect.

**Not done.**  Tags do not span regions: a client's memberships all live in the region it
was assigned to, which is what keeps the single-display rule structural (D145).  There is
no config section for a tag region yet (`(region ...)`, `(group ...)` are phase-6 items),
so a tag set is created from Lisp -- `(setf (region-grouping region) :tags)` -- which is in
the spirit of D141 and not yet a file a person can read.

---

## D143 -- A layout occupies a region, not a screen

**Date:** 2026-12-03
**Status:** implemented in the model and wired into the compositor, tested; no interactive
resize and no rendering of the split.
**Slice:** where a layout is allowed to run

A lap of the layout code assumed the rectangle it was handed was the output.  It is not:
on an ultra-wide screen a user wants a dwindle arrangement on the left and floating windows
on the right, side by side, at the same time.  A layout therefore belongs to a **region**,
and an output's area is a tree of regions:

- a **region** is a rectangle with its own grouping model (`:DESKTOPS` or `:TAGS`, D142),
  its own ordered set of groups, exactly one selected group, and its own layout;
- a **region split** divides a rectangle between two of those, by direction and ratio, and
  is itself a region for the purpose of its parent.

Everything that used to take `(width height)` now takes `(x y width height)`, and the one
function that draws a frame of the model -- `apply-layout` -- walks the *leaves*: one
`REGION-APPLY-LAYOUT` per leaf, each with its own layout and its own selection.

Two rules make splitting honest.  The **split has no gap**: a gap is what a layout puts
between the frames it tiles, not what the screen puts between two independent arrangements,
so the two are not the same number and are not allowed to pretend to be.  And **the new
side gets a copy of the group names**, empty, because a binding that says "group 3" must
find a group 3 on whichever side of the split has the focus; a side with no groups would
make half the keyboard unbound.

Resizing is through the split: a split divides its own rectangle again among its children
when it is resized, so a nested window whose parent shrinks re-lays both halves without any
other bookkeeping, and a nested split cannot outlive its parent's rectangle.

**Not done.**  Splitting is a command (`SPLIT-REGION`) and a model operation, not yet a
mouse drag on the boundary: there is no pointer grab that moves a layout edge, no rule that
places a new window in a named region, and no configuration section that describes a split.
The split is not remembered in the state file either -- a restart gives back one region --
because the state file (D138) records selections, and a region tree is structure that
belongs to the configuration, which is a phase-6 item.

---

## D144 -- A frame is a stack, and an empty frame is a slot

**Date:** 2026-12-03
**Status:** implemented in the model and the scene placement, tested.
**Slice:** what a window container is

A window container is a **frame**: a stack of clients in layout order with one of them
shown.  One client is the ordinary case; two or more is a tab group, where the shown index
is the visible tab and rotating it is the whole of tab switching.  Zero clients is a **slot**:
an empty frame is a real, first-class thing, not an absence.

That last case is the point.  A user who wants to prepare a workspace before launching
anything splits an empty frame into two, splits one of those again, and chooses which slot
the first client should fill; the client lands there instead of wherever the layout would
have put it.  The mechanism is a target frame on the group: focusing an empty frame makes it
the target, adding a client fills the target if it is empty, and the group's only frame is
filled rather than left beside an empty one when the group is still new.

Where a client goes when there is no target is the **layout's** answer, not a global rule:

- `:COLUMN` (master and stack, the default) appends a new frame in layout order, so N
  clients are N tiles;
- `:SPLIT` (dwindle) divides the focused frame's space with the newcomer, alternating the
  axis each time, so the tree the user sees is the tree the layout draws;
- `:FLOAT` (floating) gives the newcomer its own rectangle, cascaded so it is not exactly
  on top of the last one.

The frame tree is the structure and the layout is the geometry: master and stack flattens
the leaves and tiles them, so a hand-made split does not survive a switch to it; dwindle
reads the tree, so dragging a boundary and switching to dwindle are the same thing.  That
asymmetry is stated rather than hidden, because the alternative -- one structure that both
layouts honour -- would make every tiling layout carry a split tree it does not use.

Pruning follows from "empty is a slot": a frame left empty by a client closing is removed
unless it is the group's only frame, so closing a window gives its space back, and a group
always has somewhere to put the next client.

**Not done.**  No title bars, no drag-to-tab, no per-tab size, no "join this frame"
binding: tabbing into a frame is `(workspace-add-window group client :frame frame)`, which
is what a binding or a drop will call.  Tab rotation is a function (`ROTATE-FRAME`), not a
default key: the framework's Alt+Tab switcher already exists (D20), and which frames are
tabbed is the user's structure rather than a policy this file can guess.

---

## D145 -- A client is displayed once, and the rule is structural

**Date:** 2026-12-03
**Status:** implemented and tested; every mutation goes through one function.
**Slice:** the combination that has to be impossible

With tag sets, split screens and several outputs, the same client could be in several
groups, several frames, or several layouts at once.  It must be displayed in exactly one of
them.  The rule is:

> A client's memberships all live in one region, and a region selects one group.

That is a statement about the data, not a check over it.  Once the first clause holds, the
second is already true of a region, so "displayed twice" is not a state the model can be in,
rather than a state a validator has to notice.  The whole enforcement is therefore in the
one function that changes a client's memberships, `ASSIGN-CLIENT`: it removes the client from
every group in any other region, and -- in a `:DESKTOPS` region -- from every other group of
the same region, then adds it where it was asked to.  Everything else that seems to move a
window (a launch, a drag in the overview, moving a client to a group by name) calls that
function, so there is no second path that could skip the rule.

The alternative -- a validator run after every operation, or a "displayed" flag per client
kept in step by hand -- would have put the invariant in the same place as the operations and
made it possible to forget one.  The cost of the structural version is that a tag set cannot
be shared between two regions: a client that answers to tags in the left half cannot also
answer to tags in the right half.  That is a real limitation and it is the price of the rule;
it is not hidden by allowing a dormant membership that no code can display.

Measured, on a headless compositor: a `:DESKTOPS` region keeps one membership per client and
moves it when reassigned; a `:TAGS` region keeps both memberships and displays exactly one;
moving a client to another region leaves the first region with no slot for it.

**Not done.**  No output has been hotplugged in this build, so "across all monitors" is
walked with two regions on one output rather than two outputs; the code path is the same,
because the walk is over outputs and then over regions.  There is no rule language yet
(D11/D141 sections) that says "this client belongs to that group", so the constraint is
enforced on the assignments that exist, not on a rule match that does not.

---

## D146 -- The overview is a view of the model, not a second one

**Date:** 2026-12-03
**Status:** implemented as data and commands, tested; not rendered.
**Slice:** seeing everything at once, and dragging between layouts

An overview shows every window of every group of every region at once, and lets a user
click one, drag it somewhere, or close it.  The temptation is a second structure -- a
per-region thumbnail list, a shadow index of "all windows" -- and then the work of keeping
it equal to the model.  There is no second structure.  `OVERVIEW` walks the outputs, the
regions, their groups and their frames, and for each group runs the same
`WORKSPACE-FRAME-RECTS` the screen uses, inside the region's rectangle; the result is a list
of entries (client, region, group, frame, rectangle, displayed).  Nothing is stored, so
nothing can be stale, and a group that is not selected still reports where its clients would
be -- which is what makes the overview an overview rather than a screenshot.

Two consequences fall out.  A client that belongs to two tags has two entries with two
different rectangles, and exactly one of them is the displayed one: the overview is where the
multiplicity of tags becomes visible instead of confusing.  And an **empty frame** appears in
`OVERVIEW-FRAMES` although no entry in `OVERVIEW` mentions it, because an empty frame is
exactly the drop target a user is looking for (D144).

The three operations are the existing ones, not new ones: selecting an entry is
`REGION-SELECT` + `WORKSPACE-FOCUS-WINDOW` + `apply-layout`, dragging is `MOVE-CLIENT` (that
is, `ASSIGN-CLIENT`, D145), and closing is `xdg_toplevel.close`.  A drag from a dwindle half
to a floating half is therefore a membership change under the single-display rule, which is
the only way it could be safe with tags: the client leaves the groups it may no longer be in,
and it cannot be in two layouts at once.

The cost is arithmetic: every `OVERVIEW` call lays out every group, selected or not.  With
tens of groups that is microseconds of integer arithmetic on the model, and it is the same
function that draws the screen, so the overview cannot disagree with the screen about where a
window is.  If a session ever has thousands of frames, the fix is a rect cache inside
`WORKSPACE-FRAME-RECTS`, not a parallel index.

**Not done.**  No thumbnails and no animation: this slice is the model and the commands, and
the visual overview needs a scene pass that renders each client into its entry's rectangle.
No keyboard navigation of the overview, no drop indicators, no "close all in this group".

---

## D147 -- A group set is fixed or alive: one lifecycle knob, and the two habits it covers

**Date:** 2026-12-03
**Status:** implemented in the model and wired into launches, closing, moving and
switching, tested (**741 tests, 0 failed**, 23 of them new since D146).
**Slice:** whether a region's groups are a fixed list or follow the clients

Compositors disagree about whether a workspace is a place or a consequence.  Some
pre-define a number of them and leave the empty ones there (i3's default, a nine-desktop
X session); some create one when you go past the last one and delete it when its final
client leaves (dwm's tag-like habits, sway's `bindsym $mod+1 workspace number`, GNOME with
`dynamic-workspaces`).  Users of either kind ask for theirs by name.

Both are the same knob at its two ends, so there is one slot rather than two mechanisms:

- `:FIXED` -- the group set is decided when the region is made and every group stays,
  empty or not.  A region with nine groups and no clients is nine empty desktops waiting,
  which is the "pre-defined empty workspaces" behaviour, exactly and without a mode.
- `:DYNAMIC` -- a group is created when a launch needs one, and removed once its last
  client has gone.  `MINIMUM` is how far down pruning may go, so "start with nine empty
  groups and then follow the clients" is `:dynamic` with `minimum 9`: the same nine
  groups, and then the set becomes a consequence rather than a place.

The two rules that make `:DYNAMIC` predictable are about *when*, not *whether*:

**One empty group ahead.**  A launch into the selected group is followed by making sure
an empty group exists after it.  That is the create-on-demand rule, and it is the one that
makes a dynamic region usable: the user launches, then launches again, then switches
right, and every step has somewhere to go without a "create a workspace" command.  The
group is created without being selected, so a launch never moves the screen.

**Prune whenever a group empties, but never the group you are in.**  A client leaves a
group by closing and by being moved to another one, and both are the same event to the
model, so both prune.  A group that is now empty is removed if the region would still have
`MINIMUM` groups without it -- but not if it is the selected one, and never the last one.  A
user sitting in an empty group (after `switch-workspace :next`, say) is not surprised by it
vanishing under the cursor; the group goes when the user leaves it.  The order is
prune-then-ensure, not the other way round, or the group just created for the next launch
would be the group the prune removed.

**The numbers are slots, not names.**  A created group takes the smallest free number, and
a number is inserted where it belongs rather than appended, so a set that was 1 through 9
stays 1 through 9 as groups come and go and `switch-workspace :next` walks the order a
person sees.  The cost is that a removed group's number is reissued: a binding to group 3
reaches whatever group 3 is now, which is what a numbered desktop model means and is why a
user who wants stable identities names the group instead ("code", "web").  A group set
created with a count above its minimum -- nine groups, minimum one -- prunes down to the
minimum as those groups empty; the count is what the session starts with, not a floor.

`SWITCH-GROUP-BY` grows the region when a `:dynamic` region is asked to step past a last
group that holds clients, and wraps in a `:fixed` region, because a fixed region's groups
are a decision and a dynamic region's are not.

**Not done.**  No config section names a lifecycle yet (`(region ... :lifecycle :dynamic)`
is the shape, §5.6 of the config document), so it is a session argument or a Lisp call;
there is no "keep at most N groups" cap, no per-group pinning, and no rule that says a
window with a given app-id belongs in a named group (that is the rules item in phase 6).

---

## D148 -- A layout is a file and a registered name: six policies, one base class, three questions

**Date:** 2026-12-03
**Status:** implemented and tested: six built-in policies, each in its own file, a
registry, and a test policy registered the way a user's would be (**741 tests, 0 failed**
overall; 23 new across D147 and D148).
**Slice:** the layouts a compositor ships with, and how a person adds one

The layout code was one file that grew a class per policy, and the configuration knew
their names in a list.  That is fine for two policies and wrong for six plus whatever a
user writes.  Two changes, and they are the same argument: a policy is a unit, and the
image should be its own list.

**A layout answers three questions, not one.**  Geometry was the only answer, which made
"tabbed" and "stacking" and "monocle" impossible to express: they differ not in where
frames go but in whether the group's other clients are shown.

- `LAYOUT-FRAME-RECTS` -- where each frame goes, as a rectangle per frame, given the
  group (not just its tree) so a policy can read the focused client and the group's own
  settings.
- `LAYOUT-INSERTION` -- where a new client's frame goes: `:COLUMN` appends, `:SPLIT`
  divides the focused frame (dwindle), `:FLOAT` cascades, `:SCROLL` adds a column at the
  right.
- `LAYOUT-DISPLAY` -- which clients of the group are on screen: `:FRAME` one per frame,
  `:STACK` every client of every frame (a pile), `:SINGLE` only the focused frame (a
  monocle).

The defaults are the common case (`:COLUMN`, `:FRAME`), so a policy that only tiles
implements one generic function and is finished.  The per-group state a policy needs
belongs on the group (`WORKSPACE-LAYOUT-SETTING`), not on the layout object, because a
region's layout object is shared by its groups: a scrolling group's column width is a
property of that group, and widening it must not widen every group on the screen.

**Six policies, one file each.**  `master-stack`, `dwindle`, `floating`, `scrolling`
(niri's columns, scrolled so the focused column is at the left edge), `monocle` (one
window, the group's frames behind it), and `stacking` (sway's stacking / ion3's tabbed:
every frame the region's size, stepped down so the pile is visible, every client
displayed; `:tabbed` is the same policy under sway's name).  Each file registers itself
with `DEFINE-LAYOUT`, so `src/layouts/` is the only place the built-in set is listed and
the asd component list is the only place the files are.

**The registry is what a configuration names.**  `*LAYOUT-TYPES*` was a `defparameter`
and `LAYOUT-FROM-SPEC` was an `ecase`; now `LAYOUT-TYPES` reads the registry and
`MAKE-LAYOUT` looks the policy up, so `(layout :default :scrolling :column-width 900)` and
a user's `(define-layout :centred ...)` are the same kind of name.  The schema's option
list stays shared and a policy reads the keys it knows, because a per-policy key list
would make switching type mean editing the keys as well.

**Not done.**  No mouse drag on a frame boundary (only `REGION-RESIZE` and
`SPLIT-REGION` as commands), no animations or transitions between layouts, and the
scrolling policy has no "consume into this column" / "expel from this column" yet -- its
columns are created, they are not merged.  A user's policy has the same status as a
built-in one and no more.

---

## D149 -- The region tree is three sections: a region, a split and a group, checked together

**Date:** 2026-12-03
**Status:** implemented and tested (**768 tests, 0 failed** overall; 27 new: 26 in the
config suite and one on a live headless compositor).
**Slice:** the configuration surface for D142-D148

D142-D148 built a window model that a person could only reach from a REPL, and D147's
lifecycle decided the shape of the problem: a region is a leaf with a grouping model, a
lifecycle and a group set, and a screen is a tree of them.  The schema accepted `layout`,
`workspace-layout` and `bind` and refused everything else by design, so the next slice
was the three sections that describe the tree, and the checker had to grow from "one form
at a time" to "this file describes one tree".

**A region is placed by a split, not by a rectangle.**  The tempting shape was
`(region :left :geometry '(0 0 1920 2160) ...)`: every region says where it is.  It is
wrong for the model that exists.  A split owns a direction and a ratio and resizes its
two children when the output changes size; a list of rectangles has no answer to "which
boundary moves when the screen grows", so `SYNC-OUTPUT-SIZE` would either stretch every
leaf to the whole output or need a second, rectangle-level notion of adjacency.  So a
region names nothing about geometry beyond its place in a split:

```lisp
(region :left  :grouping :desktops :lifecycle :fixed
        :workspace-count 5 :layout :dwindle)
(region :right :grouping :tags :lifecycle :dynamic :minimum 1
        :groups ("code" "web" "chat" "media") :layout :floating)
(split :row 0.5 left right)
```

The tree builder then gives each leaf its share with `REGION-RESIZE`, which is the same
arithmetic a dragged boundary will use and the same "no gap at a split" rule D143 set: a
gap is a layout's business, a division of the screen is not.  A split's operands are a
region name or another split, so three regions are one tree.  `region-name` became a slot
on `REGION-NODE` for this: a region from a file has a name, a region made by a command
has none and is referred to as the object.

**The file order does not matter, so the checker has two passes.**  A `(split ...)` may
name a region declared below it, and a `(group ...)` may name a region anywhere.  The
first pass validates every form against the schema and collects descriptions; the second
(`CHECK-REGION-FORMS`) resolves the tree: a split may only name a declared region (with
the closest name as a hint), every declared region is placed exactly once, and the split
sections join into exactly one tree.  A region nothing places is refused with the split
to write as the hint, because a region without a rectangle is a typo rather than a
feature.  That is the point where the checker stops being a schema and becomes a check of
the file.

**A group section declares as well as configures.**  `(group left web :layout
(master-stack :master-count 2))` names a group of a declared region and gives it its own
layout; if the region does not have that group, the section adds it.  That way groups can
be listed once with `:groups` or introduced one at a time with the layout they run, which
is how a person actually writes a config.  A group section for an undeclared region, or
two sections for one group, are refused.

**Layouts are chosen by specificity.**  A group gets the first of: its `(group ...)` spec,
a `(workspace-layout ...)` for its name (a group is still a `WORKSPACE` in the model, so
this section is how a name that exists on both sides of a split gets one rule), the
`:layout` of its region, the `(layout :default ...)`, the built-in one.  A region's
`:layout` may be a type (`:dwindle`) or a form (`(:dwindle :gaps 8)`), and layout keys
written on the section win over the form's, so `(region left :layout :dwindle :gaps 8)` is
the short spelling and the unambiguous one.  Layout options without a `:layout` are
refused with the hint to write the type, because there is no honest way to know whether
the user meant the default type or forgot it.

**Every output gets the tree, and a session with clients keeps them.**  The sections
describe the area of a screen, so each output is divided by its own copy of the tree,
sized to that output -- one description, one tree per output, because a region belongs to
one output and sharing the objects would break the backpointer that answers which screen a
client is on.  Applying a tree to a session that already has clients moves each client to
the group of the same name in the region of the same name, and closes nothing; at startup
there is nothing to move, so this is the reload case made safe rather than a step a launch
depends on.  Applying a configuration with no region tree leaves the current one alone: it
restores layout and binding defaults, not structure, because structure is configuration
and the session no longer holds the description it started with.

**A dynamic region's declared groups are seeds, not fixtures.**  `(group main work ...)` on
a `:dynamic` region creates the group, and D147's pruning applies to it like any other
group: once it is empty, unselected and above the minimum, it goes.  The alternative --
treat a config-declared group as pinned -- would be a second lifecycle rule with no
knob, and it would contradict the tested "the group that lost its last client is gone"
behaviour.  A person who needs the group to stay sets a `:minimum` large enough or uses
`:fixed`; both are already the documented ways to pre-define empty groups.

**Not done.**  Naming a different region tree per output (there is no `(output ...)`
section yet, and no output reference in a region); a state file that remembers the
selection of every region rather than the output's primary group, so a configured tree
starts on its first group; a pointer grab that drags a split's ratio; and a binding
argument type that names a region, so `(switch-workspace "code")` reaches the focused
region only and a split screen needs the REPL or a Lisp binding for the other side.

---

## D150 -- Super and the left button drag a region boundary; a frame split is not a drag

**Date:** 2026-12-03
**Status:** implemented and tested (**775 tests, 0 failed** overall; 7 new: six on a live
headless compositor with injected pointer events, one that a configuration may bind the
cancel command).
**Slice:** the pointer gesture for the one boundary in the model

A split screen was reachable only from the REPL: `SPLIT-REGION` made two regions and
`REGION-RESIZE` moved the line, and neither had a mouse.  The framework already has what
the gesture needs -- grabs are objects, `ON-POINTER-BUTTON` is a generic dispatched on the
compositor so a policy sees a press before the client does, and a grab receives motion
already clamped to the output -- so the work was deciding *which* line a press means and
what a drag writes into the model.

**The boundary is the model's, not a layout's.**  A region split decides the rectangle a
region's layout is handed, so every policy respects it: dragging the line between a
dwindle half and a floating half narrows both, and each keeps dividing its own rectangle
by its own rule.  A frame split is different in kind.  It is an arrangement *inside* one
group, and whether it means anything is the policy's answer -- dwindle divides by it,
master/stack and floating tile by position and ignore it.  A drag on a line most policies
would ignore is not a feature; it is a control that does nothing.  Giving layouts a fourth
question ("where may I be dragged?") is the honest way to bring frame boundaries into the
gesture, and that question belongs with the protocol, not before it.  So this slice drags
region splits and says so.

**A modifier is required because a split has no gap.**  D143 says a division of the screen
has no gap between its sides; the gap between frames is a layout's business.  That makes a
region boundary a line at the edge of a client's rectangle rather than a strip of empty
space, so a bare press near it is the client's press, and a compositor that quietly took
those would be a compositor whose windows cannot be clicked at their edges.  The gesture is
therefore Super and the left button within five pixels of the line -- Super because the
default bindings use Alt for walking windows and groups, and a pointer gesture should not
share a modifier with the keys.

**The drag writes a ratio, and the arithmetic does the rest.**  `SPLIT-RECTS` already turns
a direction and a ratio into two rectangles, and `REGION-RESIZE` gives every child its
share; so the grab sets `REGION-SPLIT-RATIO` from the pointer's position along the split's
axis and resizes the split in place.  A ratio rather than pixel widths is what keeps the
proportions when the output changes size, which is the same reason the model stores one.
The pointer's distance from the line at the press is remembered, so a press five pixels off
does not jump the line five pixels on the first motion, and the ratio is clamped to 0.05 to
0.95 -- the range a split may be made with -- so a drag past the edge stops at a sliver
rather than turning a region inside out.  The nearest boundary within tolerance wins, which
is how a press in the corner where an outer and an inner division meet moves the inner one.

**The ratio does not outlive the arrangement.**  It is not written to the state file: a
region tree is configuration (D143), and where a person put a boundary belongs to the
arrangement the file describes, not to the session.  A restart rebuilds the tree from the
file; a reload does too.  Persisting a dragged ratio would make the state file describe
structure, which is the thing D143 decided it must not.

**Cancelling is a command, not Escape by default.**  The framework's rule is that Escape
ends a grab only when the compositor binds it, and binding Escape globally would take it
from every client that uses it (editors, games, pagers).  So `(end-grab)` exists as a
command, ends any grab rather than only a boundary drag -- cancelling the mouse is what a
person means -- and the default bindings leave it unbound: a user who wants
`(bind "Super+Escape" (end-grab))` can have it.

**Not done.**  No drag on a frame split (see above: it needs the protocol question); no
resize cursor while the pointer is over a boundary, so the gesture has no visual hint; the
modifier and the tolerance are not configurable, because there is no section for pointer
gestures yet; and none of it has been tried with a real pointer device -- the tests inject
events into a headless session, which proves the model arithmetic and the grab's lifetime
but not the feel.

---

## D151 -- A layout says where its draggable lines are, and only the tree-dividing one has any

**Date:** 2026-12-03
**Status:** implemented and tested (**780 tests, 0 failed** overall; 5 new: three on the
protocol arithmetic -- the line, the gap, the policy with no lines -- and two on a live
headless compositor with injected pointer events).
**Slice:** the fourth layout question, and the dwindle lines it makes draggable

D150 shipped the region boundary and recorded the frame boundary as not done, for a stated
reason: a frame split is an arrangement inside one group, and only a policy that divides by
the tree reads it, so a compositor that dragged the line *it* computed would be inventing a
control the drawing never had.  The way out is not to guess the line but to ask the policy,
which is a fourth question in the protocol D148 set up.

**The question is data, not a grab.**  `LAYOUT-BOUNDARIES` is handed the group and the
region rectangle and returns a list of plists:
`(:KIND :FRAME-SPLIT :TARGET SPLIT :AXIS :X :ORIGIN N :EXTENT N :POSITION N :START N
:LENGTH N)`.  AXIS and POSITION say where the line is, START and LENGTH how far it runs --
that is the hit test -- and ORIGIN and EXTENT are the span whose fraction is the value a
drag writes.  KIND and TARGET say what writing means, which the compositor's drag code
decides: it has two kinds today (`:REGION-SPLIT` resizes the tree, `:FRAME-SPLIT` records a
ratio and lets the layout recompute).  A policy therefore answers with numbers, defines no
grab, and never sees a pointer; the grab stays one class in `drag.lisp` because a drag is
the compositor's policy, not a policy's.

**The default is none, and that is the point.**  `LAYOUT-BOUNDARIES` has a method on
`LAYOUT` that returns NIL.  A policy that tiles by position has no lines, and dragging one
would be a control that does nothing: master/stack's column boundary is a consequence of
`:master-count` and `:master-ratio`, not a split a user made.  So a press on that boundary
is the client's press, exactly as before.  The gesture is offered where it can be honoured,
which is a property of the design rather than a limitation of the hand.

**Dwindle answers by walking the tree the way its drawing walks it.**  The margin is applied
once at the region's edge, each split takes its gap, and a nested split's rectangle comes
from the splits above it -- the same calls, in the same order, as
`LAYOUT-FRAME-RECTS`.  With a gap the line sits in the middle of it and a drag maps the
pointer across the split's space to the ratio, so the pointer and the line agree to within
half a gap; without one they agree exactly.  The line is taken from the first side's
rectangle rather than computed from the ratio a second time, so it lands where the frames
were actually drawn.

**Only dwindle, because the other two need a move first.**  Master/stack's divider would
write `MASTER-RATIO`, and scrolling's column edge would write `:column-width` -- but the
first lives on the layout object, which a region shares among its groups, so dragging it in
one group would move every group's divider.  The second already lives per group
(`WORKSPACE-LAYOUT-SETTING`), so it is the smaller of the two; both are the D148 rule
"per-group state belongs on the group" applied to a value that predates it.  Doing that move
is a design change to those policies, not a wire-up, so this slice stops at the policy that
is already correct and names the two that are next.

**Not done.**  No dragged master/stack or scrolling boundary (above); no resize cursor while
the pointer is over a line; the modifier and the tolerance are still not configurable; and
the gesture has only been driven by injected events, never by a real pointer.

---

## D152 -- A master ratio and a column width are the group's, and master/stack and scrolling have lines

**Date:** 2026-12-03
**Status:** implemented and tested (**785 tests, 0 failed** overall; 5 new and one rewritten:
three on the arithmetic -- the two per-group values, the master line, the scrolling line --
and two live drags; the rewritten one moves a press on a line-less policy to monocle).
**Slice:** the two remaining dragged boundaries, and the state move they needed

D151 stopped at dwindle and named the reason: master/stack's divider writes `MASTER-RATIO`,
and scrolling's writes `:COLUMN-WIDTH`, but the first lived on the layout object, which a
region shares among its groups, so dragging in one group would have moved every group's
divider.  This is the move D148 already prescribed -- per-group state belongs on the group
-- applied to the two values that predate the rule.

**Settings first, the layout second.**  `MASTER-STACK-MASTER-COUNT` and
`MASTER-STACK-MASTER-RATIO` read `WORKSPACE-LAYOUT-SETTING` and fall back to the layout's
slot, which is what a group inherits when it has said nothing.  That keeps
`(layout :default :master :master-count 2 :master-ratio 0.6)` meaning "this is the rule for
groups that have not been changed" rather than "this is the only value", and it makes a
dragged divider, a REPL `SETF`, and a future binding the same write.  `LAYOUT-RECTANGLES`
still takes the layout's values, because it answers a question about a rectangle and a
count, not about a group -- which is exactly why the group-aware path is
`LAYOUT-FRAME-RECTS`.

**A line exists when the arrangement is divided.**  Master/stack has a line only when there
is a stack: with no stack the master column is the whole width, and the edge of the region
is not a division between two windows.  The position is computed with the same arithmetic
the drawing uses, including the group's own count and ratio, and with a gap the line sits in
the middle of it.  Scrolling has a line at the focused column's right edge, and only when a
second column exists: the strip is scrolled so the focused column starts at the region's
left edge, so its right edge is the first line a pointer can mean.  Both answer `NIL` when
there is nothing to divide, so a press there stays the client's -- the same rule D151 set.

**Two kinds of value, two kinds of mapping.**  A ratio is a fraction of a span the boundary
carries (`:ORIGIN`, `:EXTENT`), which serves a region split, a frame split and a master
column.  A scrolling column is a width in pixels, so its kind maps the pointer directly to
`COORDINATE - ORIGIN` and clamps the way `ADJUST-COLUMN-WIDTH` does -- a tenth of the region
at the small end, the region at the large end.  A master ratio is clamped to 0.1 and 0.9,
the range the constructor accepts, so a drag cannot put the layout in a state a
configuration could not ask for.  The master ratio and the column width are written as the
group's settings, never on the layout object; a region split still resizes its tree and a
frame split still records a ratio for the layout to recompute.

**Not done.**  No keyboard commands for the two new values (a "widen master" / "narrow
column" binding would need a command form whose argument is a delta, and the command schema
has no numeric argument type yet); no drag for `MASTER-COUNT`, which is a discrete count
rather than a line; no per-group `SHARE` for a scrolling group that was configured without
a width; still no resize cursor while the pointer is over a line, and no real pointer device
has driven any of it.

---

## D153 -- A binding names a command and its keyword arguments, and split-region answers to the focused side

**Date:** 2026-12-03
**Status:** implemented and tested (**791 tests, 0 failed** overall; 6 new: five in the config
suite and one that presses a configured key on a live headless compositor).
**Slice:** the command surface a configuration can reach

The model's commands take keyword arguments -- `FOCUS-WINDOW :direction`, `ROTATE-FRAME
:direction`, `SPLIT-REGION :direction :ratio` -- and the binding dialect could only pass
positional ones, so the tabs, the frame rotation and the split were reachable from the REPL
and not from a key.  The choice was between a wrapper function per command and letting the
action form carry keywords.  Wrappers would double the surface and drift from the real
signatures; the form is data either way, so the checker was taught the same thing the
functions already say.

**A command form is `(COMMAND ARGUMENT... :KEY VALUE ...)`.**  Each entry in
`*COMMAND-SCHEMA*` now declares its positional arguments and its keys with the type each
value must have, using the vocabulary a section uses: `:direction` is `:next`/`:previous`
for a focus or a tab command and `:row`/`:column` for `split-region`, `:ratio` is a number
from 0.1 to 0.9, `:grouping` is `:desktops`/`:tags`.  An unknown key names the closest one,
an odd list is "a key with no value", and a command that takes no keys refuses them, so
`(switch-workspace "1" :direction :next)` is refused rather than silently ignored.  The
closure APPLY-CONFIG builds is `(apply function (append arguments keys))`, which is the same
call a REPL makes.

**`SPLIT-REGION` puts its region in a keyword.**  It took `REGION` as a required positional,
which a binding cannot supply -- a key does not know a region object -- so it is now
`:REGION`, defaulting to the focused one, with `:COMPOSITOR` alongside it as the other
commands have.  That is also the shape the documentation has been showing as the intended
binding since D146, and it makes "split this screen" a key with no object in it.  It is an
API change, and the call sites in the tests moved with it; the REPL form is now
`(split-region :direction :row :ratio 0.5)`.

**What a key can reach, and what it cannot.**  `quit`, `switch-workspace`,
`focus-next-window`, `focus-previous-window`, `focus-window`, `rotate-frame`,
`split-region` and `end-grab`.  The rest of the exported surface still needs a REPL because
its arguments are objects or entries: `overview-select` takes an entry, `assign-client` and
`move-client` take a client, `region-add-group` takes a region, `adjust-column-width` takes
a group and a delta.  A name for a region, a group and a client would make several of those
bindable at once, and a numeric delta would make the two resize commands bindable; those are
argument types the schema does not have yet, so they are next rather than invented here.

**Not done.**  No argument type for a region or a group, so a key cannot name the other
side of a split -- `(split-region :region ...)` and a region-qualified `switch-workspace`
remain REPL-only; no numeric delta type, so `adjust-column-width` and a master-ratio nudge
have no binding; the overview's commands take entries and stay out of the schema; and a
binding cannot pass `:compositor`, which is deliberate: the running image is the session.

---

## D154 -- A binding may name a region, a group and a delta, so the split screen and the columns are keys

**Date:** 2026-12-03
**Status:** implemented and tested (**796 tests, 0 failed** overall; 5 new: three in the config
suite, two on a live headless compositor).
**Slice:** the argument types D153 left out, and the commands they unlock

D153 made an action form carry keyword arguments and then recorded what a key still could
not say: a region, a group, a delta.  Those three turn out to be one piece of work, because
each is an argument a key holds as data and the model needs as an object or a number:
a region name resolves to a leaf, a group name to a workspace, and a delta is just a
number the command clamps.

**Names resolve when the command runs, not when the file is read.**  `REGION-DESIGNATOR`
takes a region or a name and answers a leaf, searching every output by name; a name with no
region behind it is an error that lists the names there are.  `GROUP-DESIGNATOR` does the
same for a group in the focused region.  That is why the closure APPLY-CONFIG builds needs
no type information: the string travels as a string and the command resolves it against the
session that is running when the key is pressed.  A file that declared its regions is
checked against them when it is read -- `(switch-workspace "2" :region :rght)` is a typo the
checker catches with the closest name -- and a file with no region section leaves the name
to resolve at run time, which is the only honest answer when the session may have made the
region another way.

**`SWITCH-WORKSPACE` moves its selector into a keyword.**  D153 made `SPLIT-REGION` take
`:REGION`; this does the same for the switch, so `(switch-workspace "code" :region :left)`
is a binding that shows the group called code on the left of a split.  That is the second
signature change in two decisions, and the reason is the same both times: the one thing a
command must be told is its target, and everything that says *where* is a keyword, because a
key cannot supply an object positionally.  The call sites in the tests and the default
bindings moved with it; the REPL form is `(switch-workspace "2" :compositor session)`.

**A delta is a non-zero number, and each command clamps it.**  `DELTA` is the type: any real
number, not zero, within a sane magnitude.  What it means is the command's: a master ratio
steps by 0.05 and is clamped to the 0.1-0.9 the layout accepts; a column width steps by
pixels and is clamped to a tenth of the region and the region.  So a binding cannot put a
model into a state a configuration could not ask for, and there is no second range per
command in the schema.

**Two commands, and they are binding-shaped.**  `RESIZE-COLUMN DELTA` wraps
`ADJUST-COLUMN-WIDTH` with the focused group defaulted, and `ADJUST-MASTER-RATIO DELTA` is
new; both write the group's own setting (D148, D152) and re-lay the screen out.  `:GROUP` on
either names a group in the focused region, because a binding that says "the code group"
means the one on the screen it is typing in.  The model keeps its own functions
(`ADJUST-COLUMN-WIDTH` still takes a group and a delta) because a REPL call knows which
group it means and should not have to spell out what the focus already says.

**Not done.**  No way to name a client or an overview entry, so `assign-client`, `move-client`
and the overview's commands stay REPL calls; `:GROUP` is only the focused region's, so a
group on the other side of a split needs the REPL; no `:OUTPUT` argument type while there is
one manual output in practice; and a region name in a file with no region sections is not
checked, by the argument above rather than by oversight.

---

## D155 -- A scrolling frame is consumed into the column before it, and expelled back out

**Date:** 2026-12-03
**Status:** implemented and tested (**802 tests, 0 failed** overall; 6 new: five on the tree
arithmetic and one on a live headless compositor that consumes and expels a real strip).
**Slice:** the two operations D148 recorded as missing from scrolling

A scrolling strip's columns were created and never merged: expel was missing, so a stack of
windows could not become a row of columns, and there was no way back.  The two operations are
inverses, and the shape of the tree is what made them awkward -- a strip is right-nested
`:ROW` splits and a column is a `:COLUMN` split or a lone frame -- so the implementation works
on the lists `SCROLLING-COLUMNS` already produces and writes the tree back from them.

**Columns are read out, one list is changed, the tree is made again.**
`SCROLLING-SET-COLUMNS` takes the list of columns and rebuilds the strip right-nested, with a
lone frame staying a frame rather than a split of one.  That is faithful to what the layout
draws, because the scrolling layout takes its geometry from the column widths and not from
the tree's ratios; the price is that a tree the user built by hand under a *different* layout
loses its ratios when this runs, which is a fair price for the strip being the strip.

**Consume moves the focused frame into the column before it**, where it becomes the last
member of that column; a column that is left empty disappears, because a column with no frame
is not a column.  A frame in the first column has nothing before it, so nothing happens and
the function answers NIL -- a key bound to this at the left end of the strip does nothing,
which is the honest answer rather than moving the frame to the end.  **Expel gives the
focused frame a column of its own immediately after the one it is in**, so expelling twice
walks a stack out to the right; a frame already alone in its column is already a column, and
that also answers NIL.  Neither touches the focus: the client that moved keeps the keyboard,
which is what makes a key repeat sensible.

**The commands are binding-shaped.**  `CONSUME-FRAME` and `EXPEL-FRAME` take an optional
`:GROUP` (a group or its name, defaulting to the focused region's) and lay the screen out
again; they answer NIL unless the group's layout is scrolling, because on a layout that has
no columns there is nothing to consume into or expel from.  They are in the command schema
with that one key, so a configuration binds both without a REPL, and the default bindings do
not: which keys a strip's two directions deserve is a user's taste, and D148 already said
the same about tabs.

**Not done.**  No animation or scroll easing when the strip changes; no cap on how many
frames one column may hold, and no "consume into the next column" (only the previous one);
a group that is not scrolling is a no-op rather than an error, which is deliberate but means
a mistyped binding is silent; and none of it has been tried with a real pointer or a real
scrolling session.

## D156 -- A floating frame sits outside the group's tiled tree, so a window can float over the tiles

**Date:** 2026-12-03
**Status:** implemented and tested (**810 tests, 0 failed** overall; 8 new: six on the model and
one on moving a client between frames, which this needed).
**Slice:** the `:float` half of window rules (D157), which needed somewhere to put the window

The six layouts were whole-group policies, so "floating" meant a region or a group running the
`floating` layout.  A rule that floats one window out of a tiling group had nothing to point at:
there was no object meaning "this client is not in the arrangement".  The frame is that object,
and the smallest honest way to say it is a frame the layout never sees.

**A floating frame is a frame of the group that is not in its tree.**  The group keeps a second
list, `WORKSPACE-FLOATING-FRAMES`, beside the frame tree.  The tree is what
`LAYOUT-FRAME-RECTS` divides, so every policy -- including a user's, defined in an
initialisation file -- is untouched: no policy has to know that floating frames exist, and none
can accidentally place one.  A floating frame keeps its own rectangle in the frame's existing
`RECT` slot, the same slot a floating layout uses, and is cascaded from the region's corner
when it has none yet.  The alternative design -- a flag on a frame inside the tree -- would have
had to teach all six policies to skip it, including dwindle, which recurses over splits; a
second list costs the model four functions and keeps the protocol at three questions (D148).

**What the model answers with it.**  `WORKSPACE-WINDOWS` and `WORKSPACE-SHOWN-WINDOWS` report
the floating clients after the tiled ones, so the overview, the single-display rule's
`CLIENT-SLOTS`, group pruning, group removal and saving a group's contents all see a floating
client without changes.  `WORKSPACE-FRAME-OF` finds a floating frame like a tiled one, so
focusing, rotating tabs and tab counts work.  `WORKSPACE-FRAME-RECTS` appends the floating
frames after the layout's rectangles -- clamped inside the region, cascaded by a 32-pixel step
so two of them are not exactly on top of each other -- so `APPLY-WORKSPACE-LAYOUT`, the
overview, and anything else that walks frame rectangles sees the floating window at its own
place.  `WORKSPACE-TILED-FRAMES` is what a split targets, so splitting a group never reaches
into the floating list.

**A client is in one frame of a group.**  The floating list made a latent gap in
`ASSIGN-CLIENT` visible: dropping a client into a frame of the group it was already in added it
there and left it in the frame it came from, so a frame move produced a client in two stacks.
A move now removes the client from the frame it was in, and a frame that empties goes as it
would have if the client had closed -- the same rule for a tiled and a floating frame
(`WORKSPACE-FORGET-EMPTY-FRAME`).  This matters for D157 because a rule floats a *new*
window, but an overview drop into a floating frame is the same move.

**A floating window takes the keyboard but not the launch slot.**  Focus is one question and
"where does the next tiled client go" is another, and the second must not follow a dialog into
the middle of the screen.  `WORKSPACE-NOTE-FOCUS` sets the focused client always and the target
frame only when that client is tiled.  This is what keeps a `:SINGLE` display -- monocle --
showing the tile the user was in while the dialog floats above it, rather than jumping to
whichever frame happens to be first.

**A floating frame is made for one client.**  Removing the last client of a floating frame
removes the frame, because there is no slot to keep; a tiled frame keeps one empty frame per
group for the next launch (D144).  A client added to a group it is already in stays where it is
even with `:float` -- moving a window out of the arrangement it was tiled in is a different
request, and none of this session's commands asks for it.

**Not done.**  Nothing moves or resizes a floating window yet (no drag, no binding, no
`frame-rect` command), and a floating client's size request is the frame's rectangle rather than
its own preferred size, so a dialog is the cascade's size until a resize binding exists.  A
floating frame is lost when a configuration installs a new region tree, because the client
carry-over is by group name and nothing carries the floating placement (D149).  No test drives
a real client through it; every claim is the model's arithmetic and a headless compositor.

## D157 -- A rule names a window by its app id or title and says where it goes; the first match wins

**Date:** 2026-12-03
**Status:** implemented and tested (**828 tests, 0 failed** overall; 18 new: 11 on the schema
and 7 on placement against a headless compositor).
**Slice:** window rules, the first of the candidates the session's handoff recorded

Every launch went to the focused region's selected group, so a browser could not be told to
open on the group it belongs to and a picture-in-picture window could not be told to float.
The configuration's schema refused `(rule ...)` outright; it is now a section like the others,
checked with the same suggestions and referential checks.

**A rule matches on what the client says about itself.**  `:APP-ID` is the client's
`xdg_toplevel.set_app_id`, and `:TITLE` is its `set_title` -- read from the role, not from the
framework's `WINDOW-TITLE`, which falls back to the app id when there is no title; a rule that
matched the fallback would fire on windows it was never written for.  Both compare
case-insensitively, because a title is prose and a capital letter is not worth a window in the
wrong place, and both are exact strings: there are no patterns, prefixes or regular expressions
in this dialect yet.  A rule must give at least one of the two; a rule with neither would take
every launch, so the checker refuses it and says why.

**A rule wins over the focused region.**  The point of writing `:region right` is to send a
window there while the pointer and the keyboard are somewhere else; the first rule in file order
that matches decides, and a later rule never overrides an earlier one, which is why a file that
repeats a matcher is refused (the second could never apply).  A name the running tree does not
have is ignored rather than fatal: a rule outlives a configuration change, and a launch is a bad
place to raise an error.  With the region decided, `:WORKSPACE` names a group of *that* region
and falls back to the group the region is showing; with no rule at all the answer is exactly
what it was before this decision, which is what keeps the default path testable and unchanged.

**A rule's `:LAYOUT` is the destination group's layout.**  A layout is per-group state
(D148, D152), so the rule sets it on the group it sends the window to and the next window the
rule sends there is arranged the same way.  That is also how a rule asks for a floating group;
`:FLOAT t` is the different, narrower request and uses D156's floating frame: this window is not
in the arrangement, but the rest of the group still is.

**Where the rules live.**  `PARSE-CONFIG` produces them, `APPLY-CONFIG` stores them on the
compositor (`COMPOSITOR-RULES`) rather than reaching through its `CONFIG` slot, because
placement must not depend on which configuration object is current, and `MULTIPLE-VALUE-BIND`
free of the config package's types keeps `on-new-toplevel` in `compositor.lisp` where the
placement policy already was.  Rules are consulted when a window maps and never afterwards, so
applying a configuration does not move the windows already on screen; `:reapply` is not in the
schema, so a file cannot ask for that yet either.

**Not done.**  No `:output`, `:size`, `:opacity`, `:state` or `:reapply`; no layer-shell rules
(`layer-rule` is still refused); no pattern, prefix or regular-expression matching; nothing
matches on a client's class or transient-for parent, because neither is published yet; and a
rule cannot put a window on another output's region tree because there is no `(output ...)`
section (per-output trees remain unimplemented).  No rule has been exercised against a real
client: the app id and the title are read from faked toplevels in a headless session.

## D158 -- A floating window is moved and resized by the same Super-drag, and its first size is the client's

**Date:** 2026-12-03
**Status:** implemented and tested (**837 tests, 0 failed** overall; 9 new: six on the drag and
three on a client's own move and resize requests).
**Slice:** the holes D156 left in the floating frame

D156 gave a floating window a rectangle and no way to change it: the size was the cascade's,
and the only drags were of lines.  A floating window that cannot be moved or resized is a tile
with a different shape, so this slice closes that and the two defects the first attempt showed.

**The gesture is the boundary gesture, on a window instead of a line.**  Super and the left
button inside a floating window moves it; within eight pixels of an edge or a corner it
resizes from those edges, with the opposite edges held still, so dragging the left side moves
the left side under the hand and leaves the right side where it is.  The tolerance is wider
than a boundary's five because a floating window's edge is also where its shadow and its
client-side decoration live.  A floating window is drawn over the tiles, so it hears the press
before a boundary line behind it, and without the modifier the press is the client's, exactly
as before.

**The grab writes the frame's rectangle and lays the screen out again**, which is the same
contract a boundary drag has with a ratio (D150): a scene node moved by hand would be undone by
the next layout pass, because a floating frame's rectangle *is* where the window is.  The
rectangle is clamped inside the region -- dragging a window past an edge stops its far edge at
the region's rather than losing it -- and no side may go below `+FLOATING-MINIMUM-SIZE+` (64),
which is the point where a window has no title area left to grab.  There is nothing to commit
on release and nothing in the state file, so a restart cascades the window again, as D156
already said.

**The first rectangle is the client's own size.**  `WINDOW-PREFERRED-SIZE` reads the surface's
committed buffer and bounds it by the toplevel's `min`/`max` size hints, so a dialog opens at
the size its author chose instead of two thirds of the screen; a client with no buffer yet
still gets the cascade's two thirds.  That moved one thing in D156: the cascade counts
*floating* frames only, so the first floating window in a group is at the region's corner
rather than 32 pixels in, and the second is offset from the first.

**A client's own request ends as its rectangle.**  A client-side-decorated window is moved by
its own title bar through `xdg_toplevel.move`, and resized through `xdg_toplevel.resize`; the
framework runs both as move and resize grabs on the scene node.  `GRAB-ENDED` now writes the
node's position (and, for a resize, the size the drag asked for) back into the floating frame,
so a Firefox or GTK window does not snap to where it was the next time anything is laid out.  A
tiled window is not in a floating frame, so nothing is written and the layout pass puts it back
where the arrangement says -- which is the tiling answer, and it is tested.

The write-back is an `:after` method on the framework's `MOVE-GRAB` and `RESIZE-GRAB`, which are
shared with tinywl and the framework's own tests, so it runs only when the grab's owner is a
`COPPICE-COMPOSITOR`.  Without that guard the framework suite and tinywl's move tests fail with
"no method for `COMPOSITOR-OUTPUTS`"; a method on another system's class is a method on that
class everywhere, not only in the image that defined it.

**Not done.**  No resize cursor over a floating window's edge (the pointer does not change
shape), which the boundary drag lacks too; no keyboard move or resize; no snapping to region
edges or to other windows; a window cannot be dragged into another group or onto another output
(nothing binds the overview, and there is no `(output ...)` section); the rectangle is a scene
node position, so a client-side-decorated window's geometry offset is not modelled, which was
already true of `PLACE-WINDOW`; and nothing here has met a real pointer, a real client or a
second output -- every claim is a headless compositor with faked toplevels and injected events.

## D159 -- The pointer shows what the gesture under it would do, and the compositor's picture can outrank a client's

**Date:** 2026-12-03
**Status:** implemented and tested (**845 tests, 0 failed** overall; 8 new: six on the shape a
position asks for and two on the cursor plane's view of the image).
**Slice:** a resize cursor over a boundary and a floating window's edge, the first of the
candidates the session's handoff recorded

A boundary drag required the user to know, from memory, that a line exists five pixels either
side of a spot and that Super enables it.  The pointer said nothing: over a split it was the
client's cursor or the session's arrow.  The gesture is the compositor's, so the picture of it
is too.

**A shape is chosen from the same hit test the press uses.**  `CURSOR-SHAPE-AT` asks
`FLOATING-FRAME-AT` and `BOUNDARY-AT` -- the functions that decide whether a press grabs
something -- so the arrow cannot promise a gesture at a place the press would not perform.  A
vertical line and a horizontal one are `:EW` and `:NS`; a floating window's corner is the
diagonal its drag grows the window along, its edge is the axis, and its body is a four-way
move arrow.  The shapes are 16 x 16 ASCII tables turned into premultiplied ARGB8888 once, with
the hotspot at the middle of the box because a double arrow is centred on the pointer; the
plain arrow stays the framework's, pointing with its corner.

**A shape is shown only while the gesture would happen.**  The drag needs Super (D150, D158),
so a hover without the modifier is the arrow: a resize cursor there would promise a press that
the client receives.  A drag in flight keeps its shape even if the modifier is let go, because
the grab owns the pointer; when the grab ends the shape is re-asked, since the release never
reaches `ON-POINTER-BUTTON`.  Pressing or releasing the modifier while the pointer rests does
not change the picture -- the shape follows the next motion, which is the event a person
produces before pressing anyway.

**Three framework additions were needed, and each is a general capability.**  A cursor image
the compositor owns must be replaceable, so `SET-SCENE-CURSOR-IMAGE` swaps the pixels in place
and has its own hotspot slot, because the built-in arrow's corner and a resize arrow's centre
are different anchors.  A client's cursor image is a *statement about the client's content*
(an I-beam over text), not about a gesture only the compositor knows, so the scene gained
`SCENE-CURSOR-OVERRIDE-P`: while it is true the compositor's image is drawn and the client's
is not.  And a policy needs to hear a motion without a grab -- there was only
`ON-POINTER-BUTTON` -- so `ON-POINTER-MOTION` is the motion counterpart, called before the
seat hears anything so the picture and the press agree.  The VT cursor plane reads the same
three facts (`VT-CURSOR-IMAGE`), so a real card draws the resize arrow too rather than only
the software path doing so.

**A symbol in an export list is not an import.**  The first version added `#:on-pointer-motion`
to the `#:cf` package's `:export` list only.  `CF` imports its headless names explicitly, so
that line interned a *fresh* `CF:ON-POINTER-MOTION`, the method specialised on the new symbol,
and the framework's call went to its own -- everything compiled, nothing was ever called.
Adding it to the `:import-from` list was the fix.  The lesson is the general one: in a package
that imports rather than uses, a name has to be in both lists, and a method that silently never
runs is the failure mode.

**Not done.**  No `cursor-shape-v1`, so a client cannot ask for the arrow to change over its
own widgets (and a client's own `wl_pointer.set_cursor` is still overridden by the compositor's
shape while Super is held, which is deliberate but means the client's I-beam disappears there);
no themed or Xcursor images, no per-shape size setting, and no HiDPI-specific artwork -- the
16 x 16 image is drawn at the output scale like the arrow, so at scale 2 it is a nearest-
neighbour 32 x 32; the shape does not change when the modifier is pressed without motion; there
is no resize cursor over a *tiled* frame's edge because there is no gesture there; and nothing
has been tried with a real pointer, a real theme or a card whose cursor plane draws it.

## D160 -- A key moves or resizes a floating window, and a nudge that reaches the edge lands on it

**Date:** 2026-12-03
**Status:** implemented and tested (**852 tests, 0 failed** overall; 7 new: six on the commands and
the binding that carries them, one on the configuration dialect).
**Slice:** keyboard move and resize with snapping, the candidate the session's handoff recorded
first after D159.

D158 gave a floating window a pointer gesture, and the pointer is not always the tool at hand: a
tiling user reaches for a key, and a keyboard-only session could float a window (D157) but not
then put it anywhere.  Two commands close that, and they are the pointer's own arithmetic.

**The commands are the drag's geometry, with a direction instead of a pointer.**  `MOVE-FLOATING`
and `RESIZE-FLOATING` take a direction -- `:LEFT`, `:RIGHT`, `:UP`, `:DOWN` -- and call
`MOVE-FLOATING-RECT` and `RESIZE-FLOATING-RECT`, the functions the grab uses.  Nothing is
duplicated: the region clamp, the 64-pixel floor and "the opposite edges stay where they were"
are the code the press runs, so a key and a hand cannot disagree about where a floating window
may be.  A move translates, so the size is untouched; a resize names the edge that moves, so
`:UP` is the top edge, and a negative step pulls that edge in -- which is how the same two
commands both grow and shrink a window.

**A step is the pointer's own tolerance.**  `+FLOATING-NUDGE-STEP+` is 8 pixels, the same as
`+FLOATING-RESIZE-TOLERANCE+`: a nudge reaches the distance at which the pointer would be said to
be on the edge.  With snapping on -- the default -- an edge that comes within that distance of
the region's edge *while moving towards it* lands flush against it, so one press reaches the edge
without counting pixels, and `:snap nil` moves by exactly the step every time.  Only the edge the
nudge moves towards is considered, and only when the nudge brought it nearer: without that
comparison the step away from a snapped edge would land exactly one tolerance out and be pulled
back, which would make a window that touched an edge impossible to move off it.

**The window is the focused one.**  A key has no hit test, so keyboard focus is what "this
window" means: a command acts on the focused client when it is in a floating frame and returns
NIL when it is tiled.  That makes a binding harmless in a group of tiles rather than an error,
and it is why the region a nudge clamps to is the frame's own region, not the focused region: a
floating window cannot be pushed out of the region that holds it.

**Configuration.**  The dialect gained a `move-direction` type (`:LEFT`, `:RIGHT`, `:UP`, `:DOWN`)
and a `pixels` type (a non-zero whole number up to 4096, so a step of zero -- a key that does
nothing -- is refused when the file is checked rather than silently doing it).  Both commands are
in `*COMMAND-SCHEMA*`, so a binding is checked before it runs:
`(bind "Super+Left" (move-floating :left :step 24))` and
`(bind "Super+Shift+Right" (resize-floating :right :step 40 :snap nil))` are the shape the tests
drive end to end through injected keys.

**Not done.**  No default bindings were added: the built-in set is deliberately small (Alt+Escape,
Alt+j/k, Alt+1-9) and a Super+arrow default is a taste question the user has not answered, so the
commands ship as bindable and documented rather than assumed.  Snapping is to the region's edges
only -- not to another floating window's edge, not to a tiled frame's, and not to a grid -- and a
pointer drag does not snap, because a continuous gesture that jumps fights the hand while a
discrete one that lands helps it.  There is no key repeat or acceleration, no moving a floating
window to another group or output, and the pointer's shape is not re-asked after a nudge, so a
shape under a resting pointer is stale until the next motion (the D159 rule for a modifier pressed
without motion).  Nothing here has met a real pointer, a real client or a card; every claim is a
headless compositor with faked toplevels and injected events.

## D161 -- The overview draws every group of every region as a tile, and a press on one chooses it

**Date:** 2026-12-03
**Status:** implemented and tested (**869 tests, 0 failed** overall; 17 new: fifteen on the grid,
the pictures, the pixels and what a key, click, drag and close box do, one on the command
dialect, one on the scene's draw list).
**Slice:** the rendered overview, chosen from the candidates the handoff recorded.

D146 made the overview a computed view and a set of commands, and left the screen alone.  This
is the screen: a modal overlay that draws every group of every region as a tile, with each
group's own arrangement scaled into its tile, a snapshot of each frame's window, and the keys
and pointer acting on what is drawn.  The shape is the **grid of every group** rather than a
picture of the current screen, because the reason to open an overview is to reach a group that
is not on screen -- a region's other group, or the other side of a split -- and a view of only
the selected groups would be a picture of what the person is already looking at.

**Nothing is stored, and the tiles are the model's answer computed now.**  `OVERVIEW-LAYOUT`
walks the outputs, the leaves of each region tree and each region's groups, and calls the same
`WORKSPACE-FRAME-RECTS` the screen uses for every group, selected or not.  Two pure functions
do the arithmetic that is new: `OVERVIEW-GRID` picks the columns and rows from the tile count
and the screen's shape -- rounded from the screen's aspect, then nudged by one when a
neighbouring count divides the tiles exactly, so nine groups are three by three rather than four
by three with three holes -- and `OVERVIEW-FIT` gives the scale and offset that put a region's
rectangle inside a tile without stretching it or blowing it up past its own size.  Both are
tested on numbers, because a grid is arithmetic and a wrong scale is invisible until it is a
pixel.

**A tile's picture is a snapshot taken once, when the overview opens.**  The reason is
cf.switcher's -- a client repaints when it likes, so a live thumbnail is either a panel that
repaints with it or a picture whose freshness depends on what else was damaged -- and there is
a second reason: a drag can carry a window to another tile, and the picture of it should be the
picture the person picked up.  The overlay's background is opaque, so the windows under it are
culled out of the frame rather than painted over, and no window policy learns that the overview
is up.

**The overlay is built once per opening and then only two rings move.**  Rebuilding the node
list on a keypress would change the draw list's order, and a changed order is a full repaint by
definition; so the tiles, labels, frame rectangles, pictures and close boxes are created in
`OVERVIEW-DRAW` and the selection and drop rings are two more nodes that `OVERVIEW-MOVE-
HIGHLIGHT` and `OVERVIEW-SHOW-DROP` move and resize.  The rings are drawn under the pictures,
inset by one pixel of frame border, which is why a selected window reads as outlined rather
than as tinted.

**It is modal through the framework's three seams, and it needed one export to use them.**  The
keyboard goes through `SWITCHER-KEY`, which the framework asks before a grab or a binding; the
pointer through `ON-POINTER-BUTTON` and `ON-POINTER-MOTION`, as `:AROUND` methods that hand the
event to the overview while it is up and call `next-method` otherwise.  `SWITCHER-KEY` was
imported into `cf` but not exported from it, so the seam could only be reached through the
backend package; exporting it is the framework change this slice needed, and it is the same
one-line fix D159 records for `ON-POINTER-MOTION`.  Everything else is coppice's.

While the overview is up every key press is consumed, including the ones it does not use.  A
key that fell through would be typed into a client the person cannot see, and Alt+Tab would
draw the framework's switcher on top of the grid -- the two overlays share one overlay root, so
the second would erase the first.

**A press records, a release acts.**  Pressing a picture moves the ring to it and starts a
possible drag; releasing without moving chooses it (`OVERVIEW-SELECT`: show the group, focus the
tab, lay out, focus the keyboard), releasing on the background closes the overview, and
releasing on an empty frame chooses that frame as the next launch's slot.  Moving more than four
pixels with the button down makes it a drag, which draws the drop ring round the frame under
the pointer and, on release, calls `MOVE-CLIENT` -- so a drop across regions is a membership
change under the one-display rule (D145), and a drop on the window's own frame changes nothing.
A press on a close box asks the window to close through `xdg_toplevel.close`, and the overview
goes with it, because its pictures are snapshots of windows that no longer match.

**Keys.**  Tab and j/k (and Up/Down) walk every client, wrapping; h/l (and Left/Right) jump to
the next tile that has one, so a region's other group is one key away; Return chooses, `c`
closes the window under the ring, Escape hides the overview.  Stepping over empty tiles is
deliberate: a ring nothing happens to is worse than a ring that skipped.

**A framework bug the view found, which mattered beyond the view.**  The scene's draw-list
collector returned `NIL` for a node that was not visible instead of returning the items it had
already collected, so an invisible node silently discarded every item before it.  The overview
has one invisible node -- the drop ring, hidden until a drag starts -- and it took the sheet,
the tiles, the labels and the selection ring with it: the overlay drew frames and pictures on a
black screen.  The same bug applies to the desktop, because hiding a group hides its clients by
setting their nodes invisible: a hidden window in the middle of a group would drop the draw
items of the windows before it, and the damage diff would then never repaint them.  The fix is
one form: the accumulator is returned outside the visibility test.  A scene test now checks that
a hidden node in the middle of three visible ones leaves the other two drawn, and a coppice test
reads a pixel of the painted overview so the overlay's drawing is not only a claim about nodes.

**A repair that the view exposed.**  `OVERVIEW-SELECT` selected a group with `REGION-SELECT` and
laid out, but selecting is not showing: the group that was on screen kept its windows visible,
so choosing an entry from another group left two groups drawn on one region.  It now hides the
old group and shows the new one, the same order `SWITCH-WORKSPACE` uses, and the click test
asserts the old group's window is hidden.

**Not done.**  No default binding: the built-in set stays small and the command ships as
`(bind "Super+o" (overview-toggle))`.  A frame with several clients draws only its shown tab --
no tab strip, so the extra members of a stack are choices on the keyboard but not visible ones.
Frames carry no titles, and the only text is a tile's region and group.  There is no drag ghost
(a ring says where it would land), no animation or fade, and no scrolling grid: more tiles than
fit make smaller tiles rather than a second page.  A client that closes while the overview is up
leaves a picture of itself behind until the overview is closed.  Tiles of every output share one
grid, so a second output's groups are not placed where that output is; nothing here has met a
second output, a real pointer or a card, and the pixels (as opposed to the nodes) are a gate's
business, not these tests'.

## D162 -- A file describes each output's region tree in its own block, named by its connector

**Date:** 2026-12-03
**Status:** implemented and tested (**882 tests, 0 failed** overall; 13 new: seven on the
behaviour and six on the dialect).
**Slice:** per-output region trees, chosen from the candidates the handoff recorded.

D143 made the region tree configuration, and every output got the same description sized to
itself, because a session had one output.  Two monitors at once is the case that breaks: a
laptop panel wants one arrangement and a wide monitor wants another, and a rule that says
which screen a window belongs on needs a name to say it with.

**A block per output, checked as that output's one tree.**  `(output "eDP-1" (region ...)
(split ...))` is the one section whose body is more sections, so it is read in two steps:
`EXPAND-OUTPUTS` checks the block's shape -- one name, at least one part, no nesting, and no
session-wide section inside it -- and tags every form in it with the output's name, and then
the existing `CHECK-REGION-FORMS` runs once per output, which is what keeps the old rules
exactly as they were: the splits must place every region the block declares, exactly once,
forming one tree.  A split that joined a region on one output to a region on another is
therefore not a check that has to be written; it cannot be said.

**A file describes outputs one way or the other.**  With no `(output ...)` block, the
top-level regions are one tree that describes every output, as before.  With blocks, the
top-level regions are refused rather than treated as a fallback for the outputs nobody named,
because this slice's answer for an unnamed output is the default one-region screen, and a
global tree beside it would be a section with no effect.  A file that mixed the two would be
read as saying two things about the same output.

**An unnamed output keeps the screen it had.**  A file with blocks for two outputs, run on a
machine where only one of them is plugged in, puts a one-region tree on the other -- the same
tree a session with no configuration file starts on, with the group names, the grouping
model, the lifecycle and the count the output already had (`DEFAULT-REGION-TREE`).  Writing a
file for a docked machine and carrying it to a laptop therefore cannot break the laptop, and
a reload keeps the groups rather than resetting them because a cable was not in the file.

**Names come from the backend.**  A DRM session names its output after the connector it
programmed -- `eDP-1`, `HDMI-A-1` -- because that is the name a person reads on the monitor
and the name the state file should remember a group under; a headless or nested session has no
connector and keeps `output-1`, and `START`/`MAKE-COPPICE` take `:OUTPUT-NAME` for a session
that wants another.  Names are compared case-insensitively, so `"edp-1"` finds `eDP-1`.

**A rule may name an output, and the region name then means that output's region.**  A rule's
`:OUTPUT` sends the window there; its `:REGION` is looked up on that output rather than on
whichever output has the focus, which is what makes two outputs that both have a region called
`main` usable.  An output name the session does not have is ignored, exactly as an unknown
region name is (D157), so a rule written for a docked machine still places the window on the
laptop rather than failing the launch.

**Group layouts are keyed by the output and the region.**  `GROUP-LAYOUTS` was keyed by region
name alone, which two outputs with a `main` would have shared.  It is now keyed by
`(output-name . region-name)`, with `(nil . region-name)` for the one-tree form, so a `(group
main "1" :layout ...)` inside a block is about that output's main and only that one.

**Not done.**  No `--output-name` flag and no naming of a nested session after its parent's
output, so a nested window is `output-1`.  Nothing hotplugs: an output added after the
configuration was applied has no tree until `APPLY-CONFIG` runs again, and this slice does not
add a second output to a running session.  A binding that names a region still resolves the
name across every output and takes the first match, because bindings have no output key --
with two `main` regions, `(switch-workspace "2" :region "main")` means one of them and there is
no way to say which; the region and rule keys are the two places that can say it.  An error
inside a block is reported at the line the block starts on, because the reader records a line
for the forms the file has at the top level; the message names the region, group or split
instead.  No per-output bindings and no per-output set of rules, no `:size`, `:scale` or `:transform` key
(a tree is structure, not a presentation setting), and nothing here has met a real second
output -- the tests add a second COPPICE-OUTPUT to the model, which is what a dock would add,
but no card was programmed.

---

## D163 -- A frame is drawn: a border with a colour and a radius, and one bar that is a title or a tab strip

**Date:** 2026-12-04
**Status:** implemented: the `(decoration ...)` section with per-rule overrides, the content
inset, the rounded border and background in the active and inactive colours, the title bar,
the tab strip with click-to-select, and `zxdg_decoration_manager_v1` negotiation behind
`:bar :auto`.  Rich text and window buttons remain out of the slice, as this record says.
**Slice:** borders, corner radius, title bars and tab strips, all configured by the user

D144 made a frame the unit of arrangement: a stack of clients with one shown, so one
client is a window, two or more are tabs, and zero is an empty slot.  The frame is also the
right unit of *drawing*.  A border belongs around a frame; a title belongs to the client a
frame is showing; a tab strip is the frame's stack made visible.  Drawing them per client
would draw three borders around a tab group and lose the tab strip entirely.

**Geometry is outer and inner.**  A layout still divides the region's rectangle into frame
rectangles; decoration does not change the layout.  `FRAME-CONTENT-RECT` insets a frame's
outer rectangle by the border width and the bar height, and that inner rectangle is what
the shown client is configured to (`PLACE-WINDOW`).  Floating, the overview, drag clamping
and hit testing all use the same helper, so a floating window's border is part of where it
may be dragged to, and an empty frame's bar is still visible.  The bar is at the top in v1;
the key is `:bar-position` so a bottom bar is a value, not a rewrite.

**One bar, two readings.**  A frame's bar shows the title of the shown client when the frame
holds one, and one tab per client when it holds several.  That is the same bar because it is
the same question -- "what is in this frame?" -- and it is what makes "show the window name"
and "show tabs" the same configuration key rather than two features.  A tab is focusable:
a press selects the client under the pointer's tab, which is exactly `ROTATE-FRAME` choosing
an index, so a click and a key do the same thing.

**What the configuration says.**  A `(decoration ...)` section gives the defaults, and a
`(rule ...)` may override any of the keys for the windows it matches (D157):

```lisp
(decoration :border-width 2
            :border-active "#4a90d9"      ; CSS order: #RRGGBB or #RRGGBBAA
            :border-inactive "#2a2a2a"
            :radius 8
            :background-active "#1e1e1e"
            :background-inactive "#181818"
            :bar :auto                    ; :auto, :always, :never
            :bar-height 26
            :bar-font "Inter 10"
            :title-colour-active "#ffffff"
            :title-colour-inactive "#a0a0a0"
            :tab-max-width 220
            :tab-gap 2)

(rule :app-id "firefox" :bar :never :radius 0)
```

`:bar :auto` (the default) draws a bar for a client that asks for server-side decoration
and no bar for one that draws its own, so a GTK header bar is not doubled; `:always` draws
it anyway, and `:never` does not.  The border is independent of the bar: a client-side
decoration still gets the frame's border unless `:border-width` is 0.  Colours are written
in CSS order and converted to the compositor's premultiplied `0xAARRGGBB` at apply time;
a colour is a value the schema checks, not a number a user has to derive.

**Server-side decoration is a protocol, not a guess.**  `zxdg_decoration_manager_v1` is
vendored and planned as `cf.types.decoration` (framework.md §1); this slice implements it so
a client can ask for server-side decorations and a compositor can answer.  `:auto` reads
that negotiation.  A client that never binds the manager is treated as "no preference" and
gets the bar, because a window with no title at all is worse than a doubled one; `:never`
exists for the person who disagrees.

**Rounded corners are a renderer primitive, not four pictures.**  The seam gains
`FILL-ROUNDED-RECT` and `STROKE-ROUNDED-RECT`; pixman builds an antialiased mask once per
(width, height, radius), caches it, and composites it, and GLES2 draws the same shape in a
shader (a signed-distance rounded rectangle) or as a tessellated fan, with the same cached
geometry.  Radius 0 takes the existing rectangle path, so every current test keeps its exact
pixels.  The frame's background and border are rounded; the client's pixels stay rectangular
inside the inset content rectangle in v1, because clipping a client to a rounded mask is a
separate effect with its own damage rules (and phase 7's subject).

**Damage is small.**  A decoration is scene nodes like any other: a background, a border and
one text image per bar row, updated in one place when the frame's geometry, focus, title or
tab order changes.  A focus change damages the border and bar of two frames, not the screen;
a title change damages one bar.  The scene's existing diff does the rest.  Decoration
objects live with the frame, so hiding a group hides its decorations with its clients.

**Not in this slice.**  Window buttons (close, maximize, minimize) and their hit regions; a
vertical bar or a tab strip on the side; dragging a tab out of a frame (D155's consume and
expel are the keyboard path); rounded clipping of a client's own pixels; and per-window
decoration not driven by a rule or the client's negotiation.  Each is a value or an edge of
the model above, not a redesign.

---

## D164 -- Text is shaped by Pango and cached as an image; the bitmap font stays as the fallback

**Date:** 2026-12-04
**Status:** implemented (phase 6).
**Slice:** the font stack behind title bars, tab strips and any later drawn text

The user asked whether FreeType, HarfBuzz and Pango are the right choice.  They are the
right *family*, with one addition and one caveat.

**Decision.**  Text is laid out and shaped by Pango, rasterised through PangoCairo into an
ARGB32 cairo image surface, and composited as a cached image by whichever renderer the
session uses.  Underneath, FreeType rasterises glyphs, HarfBuzz shapes them (Pango uses it),
and fontconfig selects fonts.  The pieces have one job each: fontconfig answers *which
font*, HarfBuzz answers *which glyphs and where*, FreeType answers *which pixels*, Pango
answers *in what order, with what fallback, and how to ellipsise* -- and that last answer is
the one that is expensive to write and easy to get wrong.

**Why not FreeType and HarfBuzz alone.**  Shaping one Latin title is easy; the hard parts
are itemisation (a title that mixes scripts), bidi, per-glyph font fallback (a CJK name in a
Latin font), and ellipsis at a pixel width.  Pango already has all four, and a title bar is
exactly single-line text with a maximum width.  Writing those ourselves is more code than
the whole decoration slice and would be worse for every non-Latin user.

**Why Cairo, and what it costs.**  PangoCairo is the least code between a layout and pixels:
render into an image surface, copy the result out, and composite it with the existing image
node.  Text is drawn when a title or a tab changes, not per frame, so the cairo surface is
off the hot path and the cost is the dependency, not the time.  The dependency is real:
Pango brings GLib and Cairo.  The purity rule forbids libwayland and libwlroots, not
libraries with a job, and this one has a job the project should not reimplement.  If GLib is
later judged too heavy, `cf.text` is the seam that hides it: Pango can give glyph runs and
positions that FreeType rasterises directly, at the cost of writing the compositor's own
layout for the one-line case.

**The alternatives, and why they lost.**  HarfBuzz + FreeType + fontconfig with our own
layout avoids GLib but reimplements fallback and ellipsis -- the two things a title bar
needs.  libraqm (HarfBuzz + FriBidi + FreeType) removes GLib but not the fallback problem.
`stb_truetype`, `libschrift` and friends are Latin-only and would fail the first CJK window
title.  Skia is a 2D engine where a text shaper is wanted, and its size is not paid for by
anything else in this slice.  Pango is the smallest stack that is correct for the desktop
the project is for.

**Caching.**  `CF.TEXT` owns a bounded cache keyed by (text, font description, colour,
scale, maximum width, ellipsis mode); a hit is an image node to composite, a miss renders
one image and inserts it.  The cache is per compositor, freed on stop, and invalidated when
the configuration's font changes.  Rendering is at the output's integer scale in v1, so a
retina title is sharp rather than resampled; fractional scale joins it when the output
does.  The key includes the colour because the cheapest correct approach is to render the
glyphs in their colour once, not to tint a mask per frame.

**Configuration.**  `:bar-font "Inter 10"` (a Pango description: family, size, style,
weight), with fontconfig doing substitution.  Plain text only: no Pango markup, no styled
runs, no rich text, because a window title is a client's string and interpreting it as markup
is an injection the compositor does not need.  The font is a value the schema checks for
shape, and a font Pango cannot resolve falls back through fontconfig and is logged, not
fatal.

**The bitmap font stays.**  `CF.FONT`'s 5x7 table is small, dependency-free and already
tested; it remains the fallback when Pango is not present, the reference font in headless
tests that must not depend on the host's fonts, and the switcher's font until the switcher
is moved over.  A session whose `libpango` is missing logs that titles use the fallback and
draws them anyway, which is better than a compositor that will not start over a font.

**Not in this slice.**  Rich text or markup, multi-line layout, text input, colour emoji
beyond what Pango and the font provide, and a font chooser UI.  The first three are phase 7
or later; the last is a configuration file.

**Landed.**  `cl-compositor-framework/src/text.lisp` is `CF.TEXT`: CFFI bindings for Pango,
PangoCairo, cairo and GObject, loaded on first use so a machine without them simply answers
`NIL`; the layout is shaped at `96 * scale` dpi, measured from its logical pixel extents,
and drawn into an ARGB32 image whose rows are copied out tightly packed.  A maximum width
is `PANGO_ELLIPSIZE_END` in single-paragraph mode, so a title is one line cut with an
ellipsis rather than wrapped.  Two bounded caches memoise measurements and images, keyed
by text, font, colour, scale and maximum width; `CLEAR-CACHE` is called when a
configuration is applied and when a session stops.  The scene's `text-node` gained `font`
and `max-width` slots: a node with a font is shaped when `CF.TEXT` is available and falls
back to the bitmap font (truncated with `CF.FONT`'s own ellipsis) when it is not, and
`node-width`/`node-height` follow the path actually taken.  The frame bar's title and tabs
pass their font and the room inside the tab, which is what makes a narrow tab ellipsise.
`CF.TEXT:*PANGO-ENABLED*` is the switch the headless tests bind to `NIL`; the shaped path
has its own tests, guarded by `AVAILABLE-P`, and the bitmap path is still the pixel
reference.

---

## D165 -- Primary selection and data-control share the seat's selections

**Date:** 2026-12-05
**Status:** implemented (phase 6).
**Slice:** the two clipboard protocols beside `wl_data_device_manager`

Phase 6's protocol order put primary selection and data-control next.  They are one
slice because they are the same problem from two sides: the primary selection is X11's
middle-click clipboard, and data-control is a clipboard manager's view of both
selections.  Implementing either alone would have left the other's objects unable to
see the same data.

**Primary selection is focus-gated; the normal selection is not.**  The protocol says
only the client with the keyboard hears a non-null primary offer.  Each
`zwp_primary_selection_device_v1` therefore remembers the offer it was last shown, the
seat calls `PRIMARY-SELECTION-FOCUS-CHANGED` after the keyboard enter/leave events, and
a client that loses focus is sent `selection` with a null id only if it had something
to lose.  The client that owns the source is not offered its own selection, the same
rule `wl_data_device` follows, because GTK reads its own offer as "somebody else took
the clipboard".

**Data-control is the standard staging protocol, not wlr's.**  `ext_data_control_v1`
is the standardized successor to `wlr-data-control-unstable-v1`, it is what
wl-clipboard 2.3 negotiates, and it carries both selections in one device.  The server
advertises it to every client: this slice has no privilege separation, and a compositor
that adds one would gate the bind, not the protocol.

**A selection source is a shared idea, not one class.**  A seat's selection can be a
`wl_data_source`, a `zwp_primary_selection_source_v1` or an
`ext_data_control_source_v1`.  Four generics -- mime types, send, cancelled, target --
are all an offer needs, with methods on each source class, so an offer of any kind
forwards a receive to whatever source is behind it.  This is what makes a selection set
through data-control visible to a normal client, and a normal client's selection
visible to a clipboard manager, without either protocol naming the other.

**Mirroring is a seat hook.**  `SET-SEAT-SELECTION` and `SET-SEAT-PRIMARY-SELECTION`
call `NOTE-SELECTION-CHANGE`; data-control registers
`NOTIFY-DATA-CONTROL-SELECTION-CHANGE` once per seat when its first device is made.
The data device and the primary selection module never call data-control directly.

**What a replacement does.**  A selection set over an existing one now sends
`cancelled` to the old source before it stops being current; wl_data_source's own
documentation asks for that and the primary selection protocol says it explicitly.  The
new selection is installed first, so a client that reacts by destroying the old source
cannot clear the new one on the way out.

**Tested at the wire and with a real client.**  Six raw-wire tests cover focus gating,
the descriptor crossing to a primary source, both directions of data-control mirroring,
a data-control source becoming a normal selection, `used_source`, and `invalid_offer`.
Live against the headless compositor, wl-clipboard 2.3 copied and pasted both the
primary and the normal selection exactly once each; its primary path goes through
data-control, which is the path this decision is about.

---

## D166 -- Layer surfaces are panels, not windows

**Date:** 2026-12-05
**Status:** implemented (phase 6).
**Slice:** `wlr-layer-shell`, version 4

The protocol order after decorations put `wlr-layer-shell` next.  It is what a desktop's own
chrome speaks: a bar, a wallpaper, a notification, a lock screen.  None of them is a window --
none has a title, an application id or a place in the focus stack -- so the slice needed a
second kind of role beside xdg-shell, not another xdg-shell role.

**The protocol is a role, and its state is double-buffered.**  `get_layer_surface` links a
`zwlr_layer_surface_v1` from the wl_surface's shell slot, and the same three commit hooks
xdg-shell uses call its methods.  Everything the client sets -- layer, size, anchor, exclusive
zone, the four margins, keyboard interactivity -- is pending until the next `wl_surface.commit`,
which is the protocol's own difference from xdg-shell's immediate `set_title`.  The handshake
is xdg-surface's: a bufferless first commit, a configure carrying a size, an ack, then a buffer,
and a buffer before the ack is `invalid_surface_state`.  A zero dimension is legal only with
both opposite anchors on that axis, because zero asks the compositor to assign the span; without
them it is `invalid_size`.  Version 4 is advertised: set_layer, the manager's destructor and
on_demand interactivity are in, and version 5's `set_exclusive_edge` is not needed while a
corner-anchored zone is treated as zero.

**Placement is the compositor's one unanswered question.**  The state machine cannot answer a
zero size or an exclusive zone: both need the output and the other surfaces.  The server
therefore calls `layer-surface-committed` with the surface and the role, and the framework
answers by calling back `configure-layer-surface` with the size it decided.  The default method
echoes the client's request, zero included, which is all a transport-only server can honestly
say.  A configure is sent only when the decided size changed, so a buffer commit that arranged
every layer surface costs no protocol traffic.

**The basic policy.**  `cf.backend.headless`'s `src/layer-shell.lisp` arranges every layer
surface after any of them commits, which is what makes a bar's exclusive zone move a
notification that was not committed.  A positive zone reserves its distance plus the margin on
an edge; a zone on a corner, two parallel edges, all four edges or no edge reserves nothing, as
the protocol says.  A zero zone places the surface inside the usable area; -1 places it against
the output's edges.  A zero dimension spans between its opposite anchors, margins and usable
area included.  The four layers stack around ordinary windows -- background, bottom, windows,
top, overlay -- by inserting a node at its layer's boundary rather than raising it over
everything.  Keyboard interactivity decides focus: `exclusive` on the top or overlay layer
holds the keyboard, `on-demand` is focusable by click, and `none` is never focused; a window
cannot take the keyboard while an exclusive surface exists.  That last rule is the lock-screen
and password-prompt case stated once, in the focus policy both the map and click paths ask.

**Popups from a layer surface are supported.**  `get_popup` adopts an xdg_popup created with a
null xdg_surface parent, and `popup-parent-surface` gives placement the layer surface's
wl_surface, so a panel's menu is configured relative to the panel.  It is not added to a
toplevel's popup list, because it has no toplevel: raising a layer surface does not yet raise
its menus with it, and the "only the topmost popup may be destroyed" rule is not enforced for
them.

**Not in this slice.**  Layer rules -- a namespace choosing a layer or a named bar's place --
are the roadmap's separate item and need a configuration consumer.  Multi-output placement is
not modelled: the framework has one output, so an exclusive zone is the whole output's.  The
`set_exclusive_edge` disambiguation and wlr's older data-control variant are not implemented.

**Landed.**  `cl-wayland-protocols` generates `wlr-layer-shell-unstable-v1` from the vendored
XML.  `cl-wayland-server/src/layer-shell.lisp` is the state machine: the state struct, the
committed accessors, the manager and every request, the configure/ack bookkeeping,
`close-layer-surface`, and the two compositor hooks `layer-surface-committed` and
`layer-surface-closed`; `objects.lisp` holds the two classes and the layer-popup parent link.
`cf.backend.headless` advertises the global at version 4 and `src/layer-shell.lisp` is the
policy: the usable area, one surface's rectangle, layer stacking, arrangement, keyboard
interactivity and the exclusive-focus rule.  Twenty-two tests cover the wire (configure, ack,
buffer-before-ack, zero size, every request applied at commit, the four error codes, destroy,
close, and a layer surface as a popup parent), the arithmetic (a full-width bar, a zero-zone
notification, margins, centring, a corner zone reserving nothing, layer order) and a real
client against the headless compositor, whose pixels reach the screen.  Live, a real
GTK4 client (`gtk4-layer-demo`, namespace `demo`) created a layer surface, was configured
200x200, acked, mapped and was configured again; waybar and swaybg were refused because they
bind `wl_compositor` version 4 and this compositor advertises 3, which is now a roadmap item.

---

## D167 -- Idle inhibition is state now, policy when there is an idle timer

**Date:** 2026-12-05
**Status:** implemented (phase 6).
**Slice:** `idle-inhibit`, version 1

The protocol order after layer-shell put `idle-inhibit` next.  It is the smallest protocol
in the desktop set: a client creates an inhibitor for one of its surfaces, and while the
inhibitor lives the compositor should not blank, dim, lock or power down the output that
shows it.  There are no events, no error enum and no double-buffered state -- the object's
existence is the request -- so the interesting decisions are where the state lives and
what the compositor can honestly do with it before it has an idle timeout.

**An inhibitor is not a role.**  Any surface may have one: a toplevel playing a video, a
layer surface showing a presentation, or a bare surface a client maps for itself.
`create_inhibitor` therefore checks only that the surface belongs to the same connection;
it does not ask for a role, and it does not link the inhibitor from the surface's shell
slot.  The live set is a list on the `wl_surface`, because that is the question the
compositor asks, and more than one client object may inhibit the same surface.  The
manager keeps its own list only so that destroying it can unlink the objects from it.

**The inhibitor outlives its surface, but stops inhibiting.**  The protocol says an
inhibitor is not honoured while its surface is destroyed, unmapped, hidden or occluded, and
takes effect again if the surface becomes visible.  Destroying the client's inhibitor
resource when the surface dies would be wrong -- the client still owns the id and must be
able to destroy it -- so the server clears the inhibitor's surface pointer and marks it
inert, while the object stays in the client's table.  `surface-destroyed` is the new
server hook for referrers that are not roles; it runs after the role's lost hook and before
the buffers are released.

**A manager's destructor leaves its children alone.**  `zwp_idle_inhibit_manager_v1.destroy`
destroys the manager and nothing else, as Wayland constructors generally do; the inhibitors
survive and keep inhibiting, with their manager pointer cleared so nothing can write to the
dead id.  This is the same shape as the layer shell's manager, and it is what lets a client
create and keep inhibitors across a manager it no longer needs.

**The compositor's answer is a query, not a counter.**  `surface-idle-inhibited-p` is true
when a surface is mapped and holds at least one live inhibitor.  Mapping is part of the
answer because the protocol makes visibility a condition of honouring the request; this
implementation checks mapping and not occlusion, because the framework has one output and
no occluded-surface model.  `cf:idle-inhibited-p` asks the question of every surface
committed to a headless compositor, which is the form a policy wants.

**What this slice does not do.**  There is no idle timeout, screen blanking, dimming or
session-lock flow yet: nothing consults `idle-inhibited-p` outside the tests.  The protocol
state, the surface-lifetime handling and the query are real and tested; the timer that
would make an inhibitor observable is the session item in the roadmap, and when it lands it
reads this answer rather than reimplementing the condition.  Advertising the global before
that timer exists is deliberate: a client may inhibit whenever it likes, and the state must
be correct before the policy is added, not retrofitted under a live timer.

**Landed.**  `cl-wayland-protocols` generates `idle-inhibit-unstable-v1` from the vendored
XML.  `cl-wayland-server/src/idle-inhibit.lisp` holds the global, the manager, the
inhibitor, destruction, surface loss and `surface-idle-inhibited-p`; `objects.lisp` holds
the two classes and the surface's inhibitor list; `surface.lisp` adds the
`surface-destroyed` hook.  `cf.backend.headless` advertises the global and
`src/idle-inhibit.lisp` answers `idle-inhibited-p`.  Ten tests cover the advertised
version, creation and its links, mapping making the inhibitor effective, destroying one of
two, the manager's destructor, surface destruction leaving a legal but inert inhibitor, a
toplevel carrying an inhibitor without the role being disturbed, the `invalid_object`
refusal of a non-surface, and the headless compositor's answer.  The full suite is 26
suites and 964 tests, all passing.

---

## D168 -- Presentation feedback is bound to a commit and answered by the frame

**Date:** 2026-12-05
**Status:** implemented (phase 6).
**Slice:** `presentation-time`, version 3

The protocol order after idle-inhibit put `presentation-time` next.  It is the first slice
whose answer is a timestamp rather than a state: a client asks how long its frame took to
become visible, which is what video players need to keep audio and video together and what
a compositor's frame pacing is measured by.

**A feedback belongs to the next commit, not to a frame in the abstract.**  The spec says
`wp_presentation.feedback` associates with `wl_surface.commit`; the object is created
armed and the commit that follows is the submission it times.  The state lives on the
surface in two lists -- armed and submitted -- because a client may ask several times for
one submission and every feedback must receive the same answer.  A newer commit answers
the previously submitted set with `discarded` before submitting its own: the older pixels
will never be seen.  An unmapping commit presents nothing, so its armed feedback is
discarded at once too.

**The event is the destructor.**  The feedback interface has no destroy request; a client
cannot withdraw a feedback.  `presented` and `discarded` are destructor events, and the
server destroys the resource after queueing one, which also releases the client's id.  A
feedback whose surface is destroyed is answered `discarded` while its id remains valid;
there is nothing to present and the client is still connected.

**The clock is CLOCK_MONOTONIC, and the claims are the ones the compositor can support.**
`clock_id` is announced once at bind as 1, the clock the event loop already uses, so the
timestamp is sampled from the same epoch as every deadline and a client can query it with
`clock_gettime`.  The timestamp is sampled once per presented surface and shared by all
feedbacks of that submission.  `refresh`, the retrace sequence and the `kind` flags are
zero: a headless target has no vertical retrace to count and makes no vsync,
hardware-timestamp or zero-copy claim it cannot prove.  Zero is the protocol's "no useful
prediction", and it is honest rather than a guess.

**Which output is a compositor question.**  `sync_output` must name each bound `wl_output`
instance that matches the output the surface was shown on.  The server cannot know, so it
asks `presentation-sync-outputs`, with NIL as the transport-only default.  The framework
answers with the `wl_output` resource that client bound: one output is the framework's
model, so that instance is the right one.  A client that never bound `wl_output` gets no
`sync_output` and still gets its `presented`.  Multi-output placement and the DRM
backend's real refresh interval are later work; the second is a method on
`presentation-refresh`, which currently returns 0.

**Two new surface hooks, and a teardown aggregator.**  `surface-commit-noted` runs after
the commit is current and before the compositor's `surface-committed`, so a compositor
that presents synchronously from its hook sees the feedback already submitted.
`surface-presented-noted` runs from the default `surface-presented` after the frame
callbacks fire; a compositor that specialises `surface-presented` must call the next
method at its real presentation moment.  The idle-inhibit slice had already put one method
on `surface-destroyed`; CLOS keeps only one method per specializer, so the per-protocol
teardown work moved into `forget-surface-idle-inhibitors` and
`forget-surface-presentation-feedbacks`, and `src/surface-teardown.lisp` -- compiled after
both modules -- is the single method that calls them.

**What is not claimed.**  Occlusion is not modelled: a mapped surface the compositor draws
gets its feedback even if another window covers it, because the framework has no
occluded-surface state.  The timestamp is the compositor's presentation moment (the frame
that painted the surface), not a hardware flip completion; the DRM backend can later
supply `hw_clock` and a real retrace count.  No toolkit was driven live for this slice:
the tests use raw connections and one real render, and the clients that typically bind
this protocol (video players) are not installed here.

**Landed.**  `cl-wayland-protocols` generates `presentation-time` from the vendored XML.
`cl-wayland-server/src/presentation-time.lisp` holds the global, the feedback state
machine, the timestamp encoding and the two compositor hooks; `objects.lisp` holds the two
classes and the surface lists; `surface.lisp` adds `surface-commit-noted` and
`surface-presented-noted`; `events.lisp` sends the four events.  `cf.backend.headless`
advertises the global and `src/presentation-time.lisp` answers `presentation-sync-outputs`
with the client's bound output.  Eleven tests cover the clock announcement, arming,
submission, a valid shared timestamp, supersession, an unmapping commit, surface
destruction, manager destruction, the `invalid_object` refusal, a request made after a
commit, and a real render that sends `sync_output` before `presented`.  The full suite is
27 suites and 975 tests, all passing.

---

## D169 -- A named cursor is a request the pointer carries, not a surface

**Date:** 2026-12-05
**Status:** implemented (phase 6).
**Slice:** `cursor-shape-v1`, version 2

The protocol order after presentation-time put `cursor-shape-v1` next.  It is the modern
alternative to `wl_pointer.set_cursor`: the client names one of the CSS cursors and the
compositor draws its own picture, so a toolkit no longer has to ship a cursor surface for
an I-beam or a resize arrow.

**The state lives on the pointer, and a surface and a shape replace each other.**  A
manager hands a client a device for one `wl_pointer`; `set_shape` names a shape, and the
requested keyword is recorded on the pointer beside the cursor surface `set_cursor` names.
There is exactly one pointer image, so accepting either request clears the other.  A
surface and a shape can therefore be mixed in any order, and a later `set_cursor` goes back
to pixels without any extra state to reconcile.

**The two gates are the protocol's, not a policy choice.**  `set_shape` must name the
serial of the latest `wl_pointer.enter` sent to that pointer, and the pointer must be over a
surface belonging to the requesting client.  Neither failure is an error: the request is
ignored, the previous image stays, and the client may try again after the next enter.  The
shape value *is* validated first, because the protocol defines `invalid_shape` for a value
the device's version does not know; `dnd_ask` and `all_resize` are version 2, so a version-1
device naming 35 or 36 is refused rather than treated as a stale request.

**The manager and device destructors are the ordinary ones.**  Destroying the manager leaves
its devices alive and unlinks them from it.  Destroying a device leaves the cursor shape in
force, exactly as the XML says.  Destroying the *pointer* makes its devices inert rather
than destroying them: their ids remain legal and `set_shape` on one is ignored.  The tablet
half of the manager is refused with `invalid_object`, because this server implements no
tablet protocol and could not hand out a real tool.

**Drawing is a compositor answer, and the framework has a default.**  The server announces
`pointer-cursor-shape-changed` with the shape keyword; a compositor may ignore it or turn
it into its own art.  The framework draws 16x16 ASCII tables in `cf.backend.headless`:
distinct pictures for the arrow, I-beam, pointing hand, fist, crosshair, hourglass,
four-way arrow, not-allowed circle and the four resize arrows, with the remaining names
aliased to the nearest of those (the four edge resizes share two axis arrows, the diagonals
share two corner arrows, a context menu or drag alias falls back to the arrow).  Hotspots
are the shape's own: the arrow's corner, the hand's fingertip, the middle of an I-beam or a
resize arrow.  `sync-cursor-image` asks the scene for the focused client's shape each frame,
which is the same polling rule the client surface image already follows.

**The scene grew a third pointer picture.**  It already knew a client surface and a
compositor-owned image with an override flag; the named shape is a second compositor-drawn
picture, but one the client chose.  Precedence is the client's surface, then the client's
shape, then the compositor's own image, and `CURSOR-OVERRIDE-P` still puts the compositor's
gesture picture above both.  That is what lets coppice show a resize arrow during a Super
drag and hand the pointer back to the client's I-beam when the gesture ends, without either
side overwriting the other's pixels.

**Not in this slice.**  The tablet-tool path, which needs a tablet protocol first.  Not every
one of the thirty-six names has unique art; the aliases are listed above and a compositor
with a cursor theme is expected to replace the default.  A moving cursor observed in a real
toolkit was not verified live: GTK and Qt bind this protocol on their own, but nothing here
can prove which shape they chose without a screenshot, so the test drives the protocol and
checks the rendered pixels instead.

**Landed.**  `cl-wayland-protocols` generates `cursor-shape-v1`.  `cl-wayland-server/src/cursor-shape.lisp`
holds the manager, the device, the shape enum, the serial and focus gates and the
`pointer-cursor-shape-changed` hook; `objects.lisp` holds the classes and the pointer's
enter serial, shape and device list.  `cl-compositor-framework/src/cursor-shape.lisp` holds
the tables and `cursor-shape-image`; the scene can store a named-shape picture and
`sync-cursor-image` keeps it current; `headless.lisp` advertises the global.  Twelve tests
cover the advertised version, device creation and linkage, the serial and focus gates, an
invalid shape, version gating, `set_cursor` replacing a shape, device and manager
destruction, inert devices after pointer release, `get_pointer` and tablet refusals, and a
real frame where an I-beam's white middle replaces the arrow's black corner.  The full
suite is 28 suites and 987 tests, all passing.

---

## D170 -- Logical outputs, fractional scale and crop-and-scale are one geometry slice

**Date:** 2026-12-05
**Status:** implemented (phase 6).
**Slice:** `xdg-output` v3, `fractional-scale` v1, `viewporter` v1, and output announcement

The protocol order put hotplug and the three scaling protocols together, and they are
one slice because they answer one question from three sides: what rectangle does a
surface or an output occupy, and at what density?  `xdg-output` describes an output's
logical rectangle, `fractional-scale` tells a surface what density to draw at, and
`viewporter` makes a buffer's pixels fit a surface size that its dimensions no longer
determine.  A fractional-scale client uses the last two together, which is why neither
is very useful alone.

**xdg-output is what wl_output cannot say.**  `wl_output` reports the pins and the mode;
where that output sits and how large it is in layout coordinates is `xdg-output`'s job.
The server keeps NAME, DESCRIPTION and the logical rectangle on the `wl_output`
resource, and the manager sends `logical_position`, `logical_size`, `name` and
`description` when an object is made and after a change.  Version 3 is advertised and
implemented as the spec asks: the properties end with `wl_output.done`, not the
deprecated `xdg_output.done`, while a version-1 or version-2 object gets its own done.
Name is sent once; description is re-sent when it may have changed.  A resize updates
the logical size, and `NOTIFY-XDG-OUTPUT-CHANGED` is the compositor's call to do it.

**Hotplug is the protocol half, and only that half.**  `cf:add-output-global` registers a
second `wl_output` with its own logical position and size, and `cf:remove-output-global`
withdraws it, so clients see `wl_registry.global` and `global_remove` exactly as a
hotplug produces them.  A client that bound the output keeps its resource, as Wayland
says.  What this compositor still does not do is *render* a second output: the framework
has one scene and one target, so the second output is describeable but no window is
placed on it.  Multi-output rendering and per-output scenes remain the roadmap's
separate item.  The limit is deliberate: a protocol-level hotplug that moves windows
would need the scene and region model first, and pretending otherwise would be worse
than saying what is missing.

**Fractional scale is an answer in 120ths.**  A manager makes one object per surface;
`preferred_scale` carries the density times 120 (240 for 2x), sent at creation and again
through `NOTIFY-FRACTIONAL-SCALE-CHANGED`.  `SURFACE-PREFERRED-SCALE` is the compositor
hook; the framework answers from its output scale.  The framework's output scale is
still an integer, so a truly fractional *output* scale is not a configuration this
slice can produce; the protocol, the per-surface answer and the notification are real,
and a later fractional output scale will use them unchanged.  A client that receives
1.5 uses `viewporter` to present a 1.5x buffer at the 1x surface size.

**Viewporter's state is double-buffered and its errors are at commit.**  `set_source` and
`set_destination` write pending state; the next `wl_surface.commit` validates and applies
it.  The pending copy is seeded from the committed copy once per commit cycle, so setting
only the source leaves the destination in force and vice versa.  Request-time checks are
the ones that need nothing else: a non-positive size or negative coordinate is
`bad_value`.  Commit-time checks need the new buffer: a fractional source with no
destination is `bad_size`, and a source outside the buffer's display area is
`out_of_buffer`.  A destroyed surface makes the object inert (`no_surface`); a second
object for one surface is `viewport_exists`; destroying the viewport removes the state at
the next commit, as the XML asks.

**Rendering a crop needs no renderer change.**  Cropping by source rectangle is the same
linear map as scaling the whole buffer, seen from the other end: the item draws the whole
buffer into an expanded destination rectangle and the scene clips it to the viewport's
destination.  That works through the existing pixman and GLES2 scale/transform path,
including rotated and buffer-scaled buffers, and it keeps damage and opaque rectangles in
the destination's coordinates.  The scene now carries a per-item viewport clip, intersected
with the opaque and damage clips it already computes.  A destination with no source is the
ordinary scale path; a source with no destination is a crop at 1:1.

**What this slice does not claim.**  One output is rendered, so a second advertised output
is a description rather than a place a window can live.  Fractional *output* scale is an
integer in the framework today.  `xdg-output` describes only the output resources the
framework tracks as primary across a resize; an extra output keeps the geometry it was
announced with.  The tablet path and `wl_output` scale changes are later.  No real
toolkit was driven live for this slice; the tests use raw clients and rendered pixels.

**Landed.**  `cl-wayland-protocols` generates `xdg-output-unstable-v1`,
`fractional-scale-v1` and `viewporter`.  `cl-wayland-server/src/xdg-output.lisp`,
`fractional-scale.lisp` and `viewporter.lisp` hold the state machines; `objects.lisp`
holds the output's logical slots, the surface's viewport and fractional-scale slots, and
the new classes; `surface.lisp` adds `surface-viewport-commit`; the surface teardown
aggregator clears the new objects.  The framework sets output slots, advertises the three
globals, updates outputs on resize, answers `surface-preferred-scale`, and implements
`add-output-global`/`remove-output-global`; the scene reads viewport geometry and clips a
cropped item.  Twenty tests cover xdg-output at v3 and v2, a resize, manager destruction,
adding and removing an output, fractional scale at 240ths, duplicate refusal,
re-announcement and manager destruction, and viewporter geometry, crops, unstaging,
destroy-at-commit, manager/device lifetime and all five error paths, with pixel checks.
The full suite is 30 suites and 1007 tests, all passing.

## D171 -- A capture is one frame the compositor writes into a client's buffer

**Date:** 2026-12-05
**Status:** implemented (phase 6).
**Slice:** `wlr-screencopy` v3 and a screenshot client

Every protocol in this phase so far moved geometry *into* the compositor: where a surface
is, how large an output is, what density to draw at.  `wlr_screencopy_manager_v1` is the
one that moves pixels *out*, and it is the consumer half of the frame work: a screenshot
tool, a recorder or a portal asks for an output's frame and gets exactly what the screen
shows.

**A capture is one object and one copy.**  The manager makes a frame object for an output
or a region of it; the frame announces the `wl_shm` buffer shape it needs, ending with
`buffer_done` at version 3; the client allocates that buffer and sends `copy`; the frame
answers `flags` and `ready` (or `failed`) and is then spent.  There is no persistent
capture state on the manager and no second frame from one object, so the manager's
destruction correctly leaves its frames usable: a frame's answers come from the output it
named and the compositor's pixels, not from the manager.  A second `copy` on one frame is
`already_used`; a buffer whose size or format does not match the announcement is
`invalid_buffer`.  Both are protocol errors on the frame and disconnect the client, because
a buffer that does not fit would either read past the frame or write past the client's
mapping, and no later request can repair that.

**The compositor answers two questions.**  `screencopy-output-geometry` says how large an
output's frame is in layout coordinates and at what scale, so the announced buffer is the
target's own device size; `screencopy-frame-octets` returns the pixels.  The framework's
answers are the target it renders into, which makes the capture honest for a headless
session and for a nested one alike: a nested session captures the parent's buffer it is
drawing into, which is what the parent is showing.  A frame that is due is rendered before
the pixels are taken, so a capture between a client's commit and the next idle render
reports the committed pixels rather than the older ones.  The timestamp is the presentation
clock `presentation-time` already announces -- CLOCK_MONOTONIC -- sampled at the copy,
because a headless target has no vertical retrace to wait for.

**Writing into a client's pixels needs a second mapping.**  A `wl_shm` pool is mapped
read-only in this server, which is the whole of the render path's need and the safe default
for a client's memory.  A capture is the one request that must write into a client's pool,
so `shm-pool-writable-mapping` maps the same file read-write the first time a copy needs it
and drops the mapping when the pool is resized or released: a stale mapping shorter than a
grown pool would let a buffer created after the resize point past its end.  The copy itself
is one `memcpy` per row through both strides, and a file that refuses a writable mapping --
sealed, or opened read-only -- is the frame's `failed` event rather than an error in this
image.

**Three things the protocol asks for that this slice does not deliver, and says so.**
`overlay_cursor` is recorded and not honoured in the exclusion direction: the captured
frame is the composited frame, so a compositor that draws its pointer always includes it,
and one that uses a hardware cursor plane cannot.  `copy_with_damage` answers at once with
the whole captured rectangle as damage: the compositor keeps no per-manager damage log, so
"everything changed" is true and costs the client a full copy rather than a partial one.
Only `wl_shm` buffers are offered, so no `linux_dmabuf` event is sent and a client cannot
ask for a dma-buf copy -- version 3 is still advertised, because `buffer_done` is what
tells a client the buffer list ended.  A region is in layout coordinates and is clipped to
the output; a region that clips to nothing is `failed` before any buffer shape is sent.

**The consumer is a client, and a separate process.**  `scripts/screenshot.lisp` is an
ordinary `wayland.client` program: it binds the manager, `wl_shm` and the first advertised
`wl_output`, allocates the announced buffer, copies one frame and writes the pixels as a
PNG.  `scripts/screenshot.sh` runs it, and `scripts/screenshot-gate.sh` runs the real tool
as a child process against a headless compositor with a window in it, decoding both PNGs
and checking their pixels.  `wayland.client` gained the six request methods the tool needs
and nothing else; choosing among several outputs, naming an output, and the portal's
screencopy path remain product decisions with their own consumers.

**What this slice does not claim.**  One output is rendered, so a capture of the announced
second output answers `failed` rather than a copy of the first output's contents; that is
the honest answer and it is tested.  A region capture with a scaled output multiplies by
the output's integer scale, and there is no transform support to convert through.  No live
third-party client (grim, a recorder) was driven; the evidence is the client library's own
tool as a separate process, raw-wire tests, and pixel comparisons.

**Landed.**  `cl-wayland-protocols` generates `wlr-screencopy-unstable-v1`.  The server's
`wlr-screencopy.lisp` holds the manager and frame state machines, the clipping, the copy and
the two compositor generics; `objects.lisp` holds the classes and the output's scale;
`shm.lisp` holds the writable mapping; `events.lisp` sends the six events.  The framework
sets the output's scale, defines `cf-output` so a resource knows its compositor, advertises
the global, answers both generics from its target and renders a due frame first.
`cl-wayland-client/src/screencopy.lisp` sends the requests.  Eleven tests cover the buffer
events at v3 and v1, a whole-output copy with pixel checks, a clipped region, a region that
clips away, `copy_with_damage`, both protocol errors, manager destruction, a second output
that cannot be captured, and the client library's own capture.  The full suite is 31 suites
and 1018 tests, all passing.

## D172 -- Activation is a token passed between clients, and a taskbar sees the windows

**Date:** 2026-12-05
**Status:** implemented (phase 6).
**Slice:** `xdg-activation` v1, `wlr-foreign-toplevel-management` v3, and click-to-focus
raising

The two protocols answer one question from two ends: may this client bring a window
forward, and what may a bar see and ask for?  A launcher needs the first so that a
program it started can raise itself rather than opening behind the window that is
already focused; a taskbar needs the second so that a person can see the session's
windows and do something with one.  The focus policy is the third leg: a click now
focuses *and raises*, which is the behaviour the two protocols assume.

**An activation token is a one-shot capability on the display.**  A client asks for
`xdg_activation_token_v1`, fills in the serial and seat of the input event that
caused the launch (or leaves them out for a launch that no input caused), names an
application id or a requesting surface, and commits.  The answer is a token string,
or the empty string when the compositor refuses.  The string travels out of band --
`XDG_ACTIVATION_TOKEN` is the usual channel -- and is redeemed by the client to be
activated with an `activate` request naming its own surface.  The table therefore
lives on the `display`, not on either client's object, and a token is removed when it
is redeemed, so the same string activates once.  A serial-less token is accepted as a
launch; a token whose serial is not in the display's recent window is answered with
the empty string, which the protocol explicitly allows a client to keep going after.
Tokens expire after thirty seconds, which is what keeps a session that makes tokens
it never uses from growing a list.

**The taskbar's list is the compositor's statement.**  The manager and the handles are
the protocol layer's; which windows exist is the framework's, announced on the first
mapped commit and withdrawn on unmap or destruction.  Titles and application ids are
pure protocol data, so they are sent from the xdg_toplevel requests that set them: a
rename reaches a bar without the compositor having to notice.  The state array is a
compositor statement and is recomputed from the toplevel's own slots -- activated,
fullscreen, maximized, minimized -- with the fullscreen entry gated on the handle's
version and a notification that changes nothing sending nothing.  A handle outlives
its window: `closed` makes it inert, and only `destroy` remains legal until the client
releases it.  A manager that binds late is sent the windows that already exist, each
with its full property set before the first `done`.

**Every handle request is a hook.**  `activate` reaches
`foreign-toplevel-activate-requested`, which the framework answers by showing and
raising the window and giving it the keyboard; `close` sends `xdg_toplevel.close`, the
shell's own request; `set_fullscreen` and `unset_fullscreen` go through the same
fullscreen machinery an xdg-shell client's own request uses, so the configure and the
compositor's placement cannot disagree.  `set_maximized` and `set_minimized` are hooks
whose default logs and does nothing: this framework has no maximized or iconified
layout, and claiming a state in the `state` event that it cannot configure would be a
lie to both the taskbar and the client.  They stay on the roadmap with the layout that
would make them true.  `set_rectangle` is validated and stored; it is a hint for
minimising and icon placement that nothing consumes yet.

**Outputs are per client.**  The `output_enter` event can only name a `wl_output` the
receiving bar owns, so the compositor answers `foreign-toplevel-outputs` for a given
client connection.  The framework answers with the client's bound output when it has
one, and with nothing when it has bound none -- which is the honest answer and not an
error.

**Click-to-focus now raises.**  The framework's `on-pointer-button` focused the window
under the pointer and left stacking to the compositor; every compositor that wanted
click-to-raise had to say so itself.  A taskbar's activate and an activation token both
raise, so a click that focused without raising would be the odd one out.  The default
now raises the clicked window with its popups, after focusing it, and only for windows:
a layer surface is the compositor's arrangement, not the click's, so a click on a bar
does not lift it above the windows it was placed over.

**What this slice does not claim.**  Maximize, minimize and urgent hints have no
layout behind them and their hooks are no-ops.  The serial check is the display's
recent window, not a per-client ring, which is the level the rest of this server
validates serials at.  `set_rectangle` is stored and unused.  A taskbar sees the
compositor's one output.  No third-party bar (waybar, `wlrctl`) was driven live; the
evidence is the client library, the raw-wire and library tests, and
`scripts/toplevels.sh`, which listed the author's running session's windows
(app id, title, active state) as an ordinary client.

**Landed.**  `cl-wayland-protocols` generates `xdg-activation-v1` and
`wlr-foreign-toplevel-management-unstable-v1`.  The server's `xdg-activation.lisp`
holds the token table, the validation and the activate path; `foreign-toplevel.lisp`
holds the managers, handles, announcements, property events and per-request hooks;
`objects.lisp` holds the classes and the display's two registries; `events.lisp` sends
the events; `xdg-shell.lisp` notifies the handles when a title, application id or
parent changes.  The framework advertises both globals, announces and withdraws
windows, answers the hooks, sends the state on a focus change and on fullscreen, and
raises on a click.  `cl-wayland-client` gained the request methods, and
`scripts/toplevels.sh` is a list/activate/close consumer.  Eight tests cover the token
flow across two clients, a refused serial, a serial-less launch, the initial window
list, a rename, the activated state, activate and close, an inert handle after
`closed`, and the click-to-focus raise.  The full suite is 32 suites and 1026 tests,
all passing.

## D173 -- A session lock is a client's claim, and the compositor's frame

**The protocol slice lands, the flow does not.**  `ext-session-lock` v1 is the last
protocol in the order the user chose, and its state machine is small: a manager that
makes a lock, a lock that is answered with `locked` or `finished`, and a lock surface
per output with a configure/ack handshake.  What the *session* does about being locked
-- an idle timer that asks for one, blanking after a delay, logind's sleep and lid,
who holds the keyboard after unlocking -- is a consumer with state of its own, and it
needs its own approval the way every state-changing policy has.  So this slice
implements what the protocol says and leaves a hook where the flow will attach.

**The locked event's precondition is the hook's job, not a timer's.**  The XML is
explicit: `locked` must not be sent until a frame that leaves none of the unlocked
session visible has been presented on every output.  That makes the compositor's
decision and the frame it draws one act, so `session-lock-requested (compositor lock)`
returns true only after it has drawn and presented that frame; the server sends
`locked` the moment it does.  A compositor that cannot make that promise answers NIL
and the server sends `finished`, which is the protocol's own refusal.  The default
method refuses, because a transport with no outputs cannot promise a locked screen;
the framework accepts, hides every surface that is not a lock surface, clears the
output to opaque black, and presents one frame inside the call.

**One lock at a time, and a dead lock client does not unlock.**  The display remembers
the lock in force, so a second client's `lock` request is answered `finished`; the
protocol allows the refusal and it keeps two clients from each believing they own the
screen.  The harder rule is the one about death: the protocol says a client that dies
while its lock is in force must not unlock the session, and that a permanent lock is
acceptable.  `destroy-session-lock` therefore keeps the display's lock slot when the
lock was locked, even though its resource is gone, and every later request is refused.
A compositor that wants a recovery path -- restarting a lock client, a magic key --
adds it deliberately; this one does not get one by accident.

**The lock surface's size is exact, and so is the buffer.**  Unlike xdg-shell and the
layer shell there is no "0 means you choose": a lock surface covers an output, so
`session-lock-surface-size` answers the output's layout rectangle and the configure
names it.  That makes the protocol's three commit errors checkable rather than
advisory: a commit before the first ack has no size to be measured against
(`commit_before_first_ack`), a null buffer is refused at any time (`null_buffer`), and
the buffer that becomes current must be the acked size through the surface's buffer
scale (`dimensions_mismatch`).  The ack itself is the layer shell's rule -- consume
the serial and every older one -- so a client cannot pretend to have answered the
newest configure by acking the oldest.

**Placement is above everything and outside the window stack.**  The framework draws
a lock surface through a node in the scene's overlay, at the output's origin, which is
the one place that is above every window without being part of the stack: a lock
surface is not focusable by Alt+Tab and not arranged by the layer shell.  What is
hidden is hidden by visibility, not by removal, so the window stack keeps its order
and unlocking is a restoration rather than a reconstruction; a window that maps while
locked is given a node and immediately made invisible, and the frame paints the locked
background wherever nothing visible covers it.  The keyboard is cleared when the lock
is accepted and given to the lock surface when it maps, through the same
`shell-takes-keyboard-focus` question every other role answers; no window and no layer
surface takes it while the session is locked.

**Unlocking restores the session and nothing more.**  `unlock_and_destroy` asks the
framework to show the windows again and take the lock surfaces' pictures out of the
scene, and it clears the keyboard rather than choosing a new owner: restoring the
window that had it before the lock is a flow decision, and getting it wrong silently
is worse than leaving the keyboard unowned for one policy step.

**A display can reach its compositor.**  Every protocol hook before this one had a
surface or an output to dispatch on; a lock has neither, so `display-compositor` is
the compositor's own slot on the display, filled in by `make-headless-compositor`.
That is the class-based policy seam the rest of the framework uses -- no hook table --
with one link so a request that names no object can still find its policy.

**Landed.**  `cl-wayland-protocols` generates `ext-session-lock-v1`.  The server's
`session-lock.lisp` holds the manager, the lock, the lock surface and the five hooks
(`session-lock-requested`, `session-lock-surface-size`, `-committed`, `-closed`,
`-unlocked`); `objects.lisp` holds the classes, the display's lock slot and its
compositor link; `events.lisp` sends `locked`, `finished` and `configure`.
`cl-compositor-framework/src/session-lock.lisp` is the policy: hide and restore,
overlay placement, the keyboard rule, and the size answer; the headless compositor
advertises the global.  `cl-wayland-client/src/session-lock.lisp` has the request
methods.  Twenty-two tests cover the advertisement, an accepted and a refused lock, a
second client refused, the configure's exact size, all four protocol errors, the ack
rules, a destroyed lock surface, the framework's hiding, drawing, focus and
restoration, and a lock client that dies while the session is locked.  The full suite
is 33 suites and 1048 tests, all passing.

**What this slice does not claim.**  There is no idle-triggered lock, no blanking
delay, no logind integration and no unlock restore; the framework's locked background
is opaque black and the cursor still draws, and a real lock client (swaylock,
gtklock) was not driven live -- the evidence is the framework tests through real
connections and the raw-wire tests, not a third-party client.  One output is rendered,
so one lock surface covers it.

## D174 -- An idle timer asks for a lock, and the flow owns what the protocol left open

**The flow lands, logind does not.**  D173 landed `ext-session-lock` and left four
questions to a policy: what asks for a lock, what a blank is, who has the keyboard
after unlocking, and what happens to input while locked.  This slice answers all four
for the compositor's own session, and starts the program that holds the lock.  It does
not talk to logind: suspend and lid handling need a D-Bus connection the tree does not
have, and adding one is a slice of its own (see the roadmap).

**The clock is a function, the timer is only its caller.**  The idle state is two
absolute delays measured from the last input -- `:TIMEOUT` asks for a lock, `:BLANK`
turns the screen black -- plus the timestamp of that input, and `idle-tick` advances
the state from a given monotonic time.  A test therefore advances minutes of idleness
by calling it with a timestamp instead of sleeping, and the reactor timer is a
one-second repeat whose only job is to call it with the clock.  Both delays are
absolute, so `:BLANK` smaller than `:TIMEOUT` means "black first, lock later", which
is the usual arrangement; a policy with neither delay never starts the timer.

**An inhibitor is a client saying "not yet".**  `idle-inhibited-p` (D167) is asked on
every tick, and a mapped surface holding an inhibitor both keeps the session awake and
wakes a blanked screen: the clock restarts from the moment the last inhibitor went
away, rather than from whenever somebody last touched the mouse.  A locked session is
not idle either -- the lock client owns the screen and its own idea of when to dim --
so the clock is recorded but nothing transitions until the unlock, which restarts the
period.  That is deliberate: a lock that lasts an hour must not blank, or ask for a
second lock, the moment it ends.

**A blank is a frame with no items in it, not a removed scene.**  The screen is
painted the blank's own opaque colour (black by default) and the pointer is hidden;
every surface keeps its node, its buffer and its place.  The frame's item list is
empty, so the damage diff removes everything once and paints the blank over it, and a
frame that follows while still blank draws nothing but still walks the items -- a
client's buffer comes back and its callback fires, so nothing stalls because the
screen is off.  Waking is one full frame and no re-layout.  Turning the output off at
the DPMS level and back on is the backend's business and no backend offers it yet, so
a "blank" here means black pixels, not a dark monitor.

**The timeout asks a hook; the compositor names the program.**  A lock under
ext-session-lock is a client's, so the framework cannot hold the session itself: the
timeout calls `request-session-lock`, whose default says in the log that no lock client
is configured.  coppice's `(idle :lock-command (...))` is that program; the flow starts
it through `/usr/bin/env` with this session's `WAYLAND_DISPLAY` and `XDG_RUNTIME_DIR`
and the rest of the environment untouched, because a lock client started with the
parent's socket would lock another compositor or none.  One attempt is made per idle
period (a manual `(lock)` binding is the same attempt), so a client that is slow to
connect is not started twice, and input forgets the attempt so a later period may try
again.  A client that exits while the session is locked leaves it locked -- D173's
rule -- and is logged at error level; one that exits after unlocking is logged as
having done its job; one that never locked is a warning.

**Unlocking gives the keyboard back to the window that had it.**  D173 left the
question open on purpose.  The answer here is the window that held the keyboard when
the lock was accepted, if it is still mapped and may take focus; a window that closed
while locked leaves the keyboard unowned, which is what a closed window gets at any
other time.  The lock surface's pointer ownership ends with the unlock and
`update-pointer` re-points the seat at whatever is under the cursor.

**While the session is locked, input is the lock client's and nobody else's.**  The
compositor's key path short-circuits before the switcher, a grab and the keybinding
table: an Alt+Escape that quit the compositor behind a lock would be an unlocked
session.  A pointer press is delivered to the lock surface -- which is what
`update-pointer` focuses while locked, because a hit test would otherwise name a window
the lock is hiding -- and the compositor's own press policy is not consulted.  The
pointer is hidden for the lock's duration, using a reason list so that a blank and a
lock can overlap and the pointer comes back only when the last reason ends.  A drag in
flight is cancelled when the lock is accepted.

**Where it attaches.**  `cl-compositor-framework/src/idle.lisp` is the clock, the
blank and the request hook; `session-lock.lisp` gains the focus save and restore, the
cursor hiding and the input-ready pointer focus; `render-frame` and
`scene-render-items` learn what a blank frame is; the key, button and motion injection
paths record activity and route a locked session.  coppice's `src/lock.lisp` is the
launcher and supervision, `(idle ...)` is a configuration section, `(lock)` is a
command a key may be bound to, and `scripts/lock-demo.sh` is the consumer that drives
the flow end to end -- a demonstration client that authenticates nobody and unlocks on
a key or a timer, not a product lock screen.

**Landed.**  Twelve new framework tests -- eight for the clock and the blank (the
timeout, one attempt per period, input restarting the clock, no delays, an inhibitor, a
locked session, waking, and a blank frame's pixels and buffer release) and four for what
the flow adds to the lock (the pointer hidden, keys and clicks belonging to the lock
client, a window that closed while locked, and the keyboard going back) -- plus five
configuration tests and six coppice tests.  The full suite is 34 suites and 1072 tests,
all passing.

## D175 -- logind is a socket, not a library

**The other half of the session item, spoken rather than linked.**  D174 landed the
session lock flow and said plainly that logind was missing: a suspend and a session lock
request arrive as D-Bus signals, and the tree had no D-Bus client.  D63 had refused one
for the same reason it refused a udev one, and left the resume to a pair of clocks.  That
refusal was about scope, not about the protocol being unwise; this slice takes the
protocol on.  Point 6 of D63 -- "No D-Bus, no lid handling" -- is therefore superseded for
sleep and for a session lock request; the resume arithmetic D63 introduced stays, and is
still why a wake repaints.  The alternative dependencies were libdbus (not installed here), libsystemd's
sd-bus (present, and the interface logind is designed for), and a foreign library is the
wrong first answer for a stack whose whole claim is that it speaks its own wires.  So
`cl-compositor-framework/src/dbus.lisp` is a D-Bus client: authenticate on a Unix socket,
send a method call, read the reply, and listen for signals.

**The wire is small, and three rules are the whole difficulty.**  A message is a header
of (code, variant) fields, 8-byte padding, and a body.  First, every header field begins
on an 8-byte boundary *of the message*; a field aligned against its own little buffer
produces a header that looks right and is rejected.  Second, the declared body length is
the marshalled length with **no trailing padding**, so a message whose body ends off an
8-byte boundary is legal and ends there; `busctl`'s AddMatch for `PrepareForSleep` is 262
octets, not 264.  dbus-broker answers the padded form by closing the connection with
"invalid body", which is how the rule was found.  Third, replies are matched by serial:
the broker pushes `NameAcquired` as an ordinary signal as soon as `Hello` returns, so the
next message on the socket is not the reply.  The handshake is `EXTERNAL` with the peer's
uid hex-encoded twice (the hex of the decimal digits), and the bus checks it against the
socket's credentials rather than trusting it.

**Only the part a subscriber needs is implemented, and the rest is an error.**  The
client speaks little-endian, the four message types, and the argument types logind uses:
string, object path, signature, uint32 and boolean.  Everything else raises a condition
naming the type instead of guessing, because a silently wrong encoding is discovered at
the bus, as a disconnect, with no clue which field was wrong.  A failed write becomes a
connection error rather than an I/O detail: every caller's answer is the same, which is
that the connection is finished.

**The monitor is best-effort on purpose.**  A container has no system bus, a seatd
session has no logind session, and a headless test has neither.  `open-logind-monitor`
returns NIL after one info line in each of those cases, so a compositor with no sleep
signals is a compositor with less policy rather than one that cannot start.  The session
is identified by `XDG_SESSION_ID` first and `GetSessionByPID` second: logind puts the id
in the session environment, and the pid lookup only answers when the kernel's session
scope holds the process, which a compositor launched from a terminal scope is not.  That
order is not a preference; the pid lookup failed on this machine while the environment
named the session correctly.

**Each signal is a hook, and coppice's policy is the same lock path as everything else.**
`PrepareForSleep(true)` asks to lock before the machine goes down, `Session.Lock` asks to
lock now, and `Session.Unlock` is noted and left to the lock client, because D173 makes
the lock a client's and killing the client to obey the signal would turn a session
manager's request into a way past the lock screen.  coppice answers sleep and Lock with
`lock-now`, which is the idle timeout's and the `(lock)` binding's own path, so there is
one launcher and one supervision.  Waking logs whether the session came back locked and
starts nothing.  The monitor is opened by `main`, polled once per cycle in `advance`, and
closed by `stop`; `start` does not touch the bus, which is what keeps every unit test
hermetic.

**What is deliberately absent.**  There is no delay inhibitor, so the machine is not held
until the lock client has painted: the request is made before the sleep and the resume
repaints, which is why the session is locked when it comes back, but a very fast suspend
can reach the kernel first.  The lid is not read either; logind reports a lid-close policy
as a sleep or a session lock, and a compositor that invented its own lid handling would
disagree with the session manager.  A product lock client with PAM is still nobody's
decision here (D174's demo authenticates nothing).

**Landed.**  `cf.dbus` is the protocol and `cf.backend.headless`'s `logind.lisp` is the
subscription and the hooks; coppice's `src/logind.lisp` is the policy, with
`start-logind-monitor`, `poll-logind-monitor` and `stop-logind-monitor`.  Twenty-seven tests
are new: thirteen for the wire and a connection scripted over a socket pair (the decoder
against messages captured from `busctl`, the encoder's framing and body length, serial
matching across an intervening signal, an error reply's name and text, a refused handshake,
a hung-up socket, and address parsing), ten for the monitor (the session from the
environment, the address the connector is asked for, an error reply from logind, an
unreachable bus, the three signals, an unrelated signal, a closed connection disabling the
monitor once, and an idempotent close), and four for coppice's policy (sleep locks, waking
does not, a logind lock uses the idle path, an unlock signal leaves the client alone, and a
session with no monitor still runs).  The full suite is **36 suites and 1099 tests**, all
passing, and `check-loads.sh` and `purity-check.sh` stay green.  The connector seam exists
because the test suite did not catch the one bug this slice shipped and fixed within the
same session: the keyword default that names the system bus was dropped when the
`:CONNECTION` seam was added, so every unit test passed while a real run asked for address
NIL and disabled the monitor.  A live re-run at the commit found it.

**Evidence, live and end to end.**  A headless coppice with
`(idle :timeout 600 :blank 900 :lock-command ("scripts/lock-demo.sh" "--unlock-after" "6"
"--colour" "203040"))` logged `logind: watching /org/freedesktop/login1/session/_33 for
sleep and lock signals`; `loginctl lock-session 3` produced `logind: the session has been
asked to lock`, `lock: started …`, and `session locked by client 1`; a screenshot taken
while locked read `srgba(32,48,64,1)` at (20,20), the demo's colour; the demo then
unlocked, the log read `session unlocked` and `lock: the lock client exited (0) after
unlocking`, and SIGTERM exited 0.  Before the tests were written, the same client
received a real `Session.Lock` signal from logind and answered a real `ListSessions` over
the system bus, so the wire was proven against the service, not only against a capture.

## D176 -- A sleep waits for the locked frame, and the hold is a descriptor

**The gap D175 named, closed with the mechanism logind provides.**  D175 said plainly that
there was no delay inhibitor: the lock request was made before the machine went down and the
resume repainted, so the session was locked on the way back, but a fast suspend could reach
the kernel first.  logind's answer is the *delay inhibitor*: a client calls
`Inhibit("sleep", who, why, "delay")` and logind replies with a Unix descriptor.  While that
descriptor is open logind considers the sleep delayed; closing it is what lets the machine
go.  That is exactly the shape this compositor needs -- the hold has to exist before the
sleep signal arrives, and the release belongs to the moment the locked frame is on screen.

**Descriptor passing is the new wire work, and it is a handshake step.**  A D-Bus call can
carry a descriptor only if the connection negotiated it *before* `BEGIN`, so
`authenticate` gained `:UNIX-FD`: after `OK` it sends `NEGOTIATE_UNIX_FD` and records whether
the answer was `AGREE_UNIX_FD`.  A connection that did not negotiate refuses to send a
descriptor and refuses to receive one; the argument type is `"h"`, whose body value is an
index into the descriptors that travel as `SCM_RIGHTS` ancillary data.  Sending means the
descriptors ride the *first* write of the message's octets, so a short write stays correct;
receiving means every read is a `recvmsg` and the descriptors are collected, then attached
to the message whose signature names them when it is framed.  Attaching at framing time,
rather than at read time, is not an optimisation: one read can carry the octets of several
messages, and during the handshake the negotiation's own answer is read through the same
path.  Received descriptors are `MSG_CMSG_CLOEXEC`, a message that names more descriptors
than arrived kills the connection rather than guessing, and closing a connection closes
descriptors it has not handed to a caller.

**The hold belongs to the monitor, and the compositor decides when it may go.**  The
descriptor is taken when the monitor opens, because a delay inhibitor has to exist before the
sleep starts -- arranging one on the signal is too late.  It is held for the whole of a quiet
session, which is what `systemd-inhibit --list` shows, and it is *not* closed by a lock taken
for its own sake: only a sleep that is waiting is released.  `prepare-for-sleep` therefore
gained a return contract: true means the compositor is arranging a lock and will call
`release-sleep-inhibitor` when the locked frame is presented, and NIL means nothing more is
coming -- the session is already locked, or there is no lock program, or it would not start --
so the sleep must not wait.  coppice's method starts the client through `lock-now` (the idle
timeout's own path), answers true when it started or when a client is already starting, and
NIL when the session is already locked or cannot lock.  The release is the lock protocol's
own moment: coppice's `session-lock-requested` after-method closes the descriptor, because
that is the one hook that knows the locked frame is on screen.  Waking takes a new descriptor
for the next sleep.

**The hold is bounded, because an unbounded one is worse than the race it fixes.**  A lock
client that hangs, or a compositor whose policy claimed a frame that never comes, would
otherwise keep the machine awake.  `poll-logind-monitor` releases a sleep that has waited
longer than `*sleep-inhibitor-grace-seconds*` -- four seconds, deliberately below logind's
default `InhibitDelayMaxSec` of five -- and says so as a warning.  A compositor that has not
painted by then has a lock client that is not going to, and a machine that sleeps unlocked is
the state D175 already accepted; a machine that will not sleep at all is new and worse.
Closing the monitor closes whatever hold it has, so a compositor that stops does not keep the
machine awake.  A bus that refuses descriptor passing leaves the monitor with no hold: the
sleep then behaves exactly as it did before this decision, and nothing else changes.

**Landed.**  `cf.dbus` has `connection-unix-fd-p`, `reader-fd`, `message-fds`, descriptor
sending and receiving, and the negotiation; `cf.backend.headless`'s `logind.lisp` has
`take-sleep-inhibitor`, `close-sleep-inhibitor`, `release-sleep-inhibitor`, the two monitor
slots and the grace parameter; coppice has the return contract and `release-sleep-hold`, and
`session-lock-requested` releases through it.  Seventeen tests are new: seven for the wire (a
descriptor round-tripping through an encoded message, an index with no descriptors, an
agreed negotiation, a refused one, sending without negotiation, a real descriptor arriving
with its reply across a socket pair, and a message naming more descriptors than arrived),
seven for the monitor (the hold at open, a sleep with a frame coming, the locked frame
releasing it, a sleep with nothing coming, the grace expiring, waking taking a new one, and
closing letting go), and three for coppice (a sleep is held only when a lock is coming, a
locked frame releases a waiting sleep, and a lock taken for its own sake leaves the hold
alone).  The full suite is **36 suites and 1116 tests**, all passing; `check-loads.sh` and
`purity-check.sh` stay green.

**Evidence, live against the real bus.**  A headless coppice with the demo lock client logged
`logind: a sleep will wait for the session to be locked`, and `busctl`'s `ListInhibitors`
showed the row `"sleep" "coppice" "the session is locked before the machine sleeps" "delay"
1000 …` beside NetworkManager's and UPower's.  `loginctl lock-session 3` locked the session
(`session locked by client 1`, pixel `srgba(32,48,64,1)` at (20,20)) and the inhibitor was
still listed while locked, with no `the sleep is no longer held` line: a lock taken for its
own sake does not disarm the hold.  After the client unlocked, SIGTERM exited 0 and
`ListInhibitors` no longer contained `coppice`, so the descriptor went with the monitor.

**What is still not proven.**  A real suspend was not performed -- that would suspend the
machine running the test -- so the `PrepareForSleep` half of the path is covered by the
scripted bus and by the live `Inhibit` call, not by a real sleep.  The grace is four seconds
because logind's default delay is five; a system with a different `InhibitDelayMaxSec` would
want the parameter changed.  The lid is still not read directly, and the demo lock client
still authenticates nobody.

## D177 -- A sub-surface is a surface with a role and a commit rule

**The gap that kept third-party lock screens and toolkits out.**  `wl_subcompositor` was on
the list, unimplemented, while the framework grew decorations, popups and layer surfaces
around a single `wl_surface` per window.  A `wl_subsurface` is that surface's second role:
another surface, placed at a position inside it and stacked among its siblings, so a client
can compose a window out of several buffers -- a video plane beside its chrome, a bar's
popup, a lock screen's background -- instead of one buffer per window.

**The interface is small; the commit rule is the whole slice.**  A sub-surface that *behaves
as synchronized* -- its own mode is synchronized, or its parent behaves that way, applied
recursively -- does not apply its own commit.  It caches the state and the parent's commit is
the moment it becomes visible, which is what lets a client draw in step with the window
around it rather than a frame ahead.  This tree's `wl_surface` already had a pending/current
pair, so caching is a note rather than a copy: the child's pending state stays where it is,
and a flag says a commit is waiting.  `WL-SURFACE.COMMIT` consults
`SURFACE-COMMIT-CACHED-P` and either applies at once or caches; applying a cached commit is
`APPLY-SURFACE-COMMIT`, the same function a normal commit runs, so the compositor sees the
child's commit exactly as it sees any other -- damage, a node, a frame request, a
presentation answer.  Placement is the other double buffer: `set_position`, `place_above`
and `place_below` write *the parent's* pending state, so a parent surface keeps the pending
stacking orders and a pending position per child, seeded from the committed state when the
first request in a commit cycle writes them.  A new sub-surface is added at the parent's
commit for the same reason; `wl_subsurface.destroy` is immediate, as the protocol says.

**A desynchronized surface is not always free to apply.**  A desynchronized child of a
synchronized parent waits anyway, which is the recursion the spec spells out and the reason
`SURFACE-EFFECTIVELY-SYNCHRONIZED-P` walks the parent chain rather than reading one flag.
`set_desync` is immediate state and applies a commit that was waiting -- which is what
wlroots does -- unless a parent still holds the chain.  A synchronized child with no commit
of its own still has its own children's placement applied when the ancestor commits: that
state is part of the tree, not of a buffer.

**In the scene a sub-surface is a sibling node, gathered around its parent every frame.**
`surface-scene-node` is a buffer node throughout the framework -- grabs, hit testing, lock
and layer policy all compare it -- so a wrapper tree node per window would have been a
different, much larger change.  Instead each sub-surface gets its own node at the root, and
`sync-subsurface-nodes` runs once per frame exactly as `sync-popup-positions` does: it
places a child at its parent's position plus its committed offset, sets its visibility from
the parent's and from the protocol's mapping rule (a child is mapped only when its own
buffer and its parent's are), and reorders the run -- children below, the parent, children
above -- with `scene-order-nodes`.  That helper moves the children to the parent's place and
leaves the parent's node where the compositor put it, so a drag, a layout change or a click
to raise is untouched by a child being added.  A surface's content damage and frame
callbacks go through the ordinary commit hook when the parent's commit applies the child,
so a synchronized child's damage is not painted early and its callback does not fire for a
frame it was not in.

**Errors and teardown are the protocol's, not ours.**  `get_subsurface` refuses a surface
that already has a role or an existing sub-surface (`bad_surface`), and a parent that is the
surface itself or one of its descendants (`bad_parent`, through the same parent chain);
`place_above` and `place_below` refuse anything but the parent or another sibling, including
the sub-surface itself (`bad_surface`).  A destroyed `wl_subsurface` unmaps its surface
immediately; a destroyed parent detaches and unmaps its children, which keep their ids but
lose the role's effect; a destroyed child surface leaves the role object inert but
destroyable.  All three go through the existing teardown aggregator, which is why a node is
forgotten with the association rather than at the next unmapped commit.

**Landed.**  `cl-wayland-server/src/subcompositor.lisp` is the state machine, with the
commit hooks in `surface.lisp`; the framework's `headless.lisp` places and orders the nodes
and `scene.lisp` has `scene-order-nodes`; the client library has the eight requests and
`scripts/subsurface-demo.sh` is the consumer (a window with a child above or below it,
synchronized or not).  Seventeen tests are new: the commit rule, placement, destruction and
the two error codes -- a synchronized child waits for the parent, a desynchronized one does
not, a desynchronized child of a synchronized parent waits too, `set_desync` applies what
was waiting, a cached callback does not fire early, `set_position` and `place_below` /
`place_above` take effect at the parent's commit, a child is hidden with its parent, and the
protocol's refusals.  The full suite is **37 suites and 1133 tests**, all passing;
`check-loads.sh` and `purity-check.sh` stay green.

**Evidence, live.**  `wayland-info` binds the new global and reports `wl_subcompositor,
version 1`.  A headless coppice with `scripts/subsurface-demo.sh --offset 40,30` drew a
200x150 window whose child surface was green at (45,35) inside the parent's colour; the same
command with `--place below` showed the parent's colour at that pixel instead, and both runs
exited 0.  The demo was written in this tree's own client library, which is what proves the
client side of the protocol rather than the server's own tests.

**What this does not do.**  It does not make swaylock run: swaylock 1.8.6 binds
`wl_compositor` at version 4 before it looks for `wl_subcompositor`, and this server still
offers version 3, so the next dependency is `damage_buffer`, not another sub-surface
feature.  The sub-surface path was exercised with this tree's demo client and with
`wayland-info`, not with a third-party client that uses sub-surfaces.  There is no
`wl_subsurface` refusal for a surface that is also a cursor image -- the role check looks at
shell roles and an existing sub-surface, not at the seat's pointer image -- and a roleless
surface that loses its sub-surface role falls back to the framework's origin placement,
which is the same answer a bare surface has always had.

## D178 -- wl_compositor v4, and a buffer outlives its resource while a surface shows it

**The version bump D177 named as the last thing before swaylock.**  `wl_compositor`
advertised version 3 because that is the lowest version a real pointer-using client needs,
and version 4 promises `damage_buffer`.  Wrongly declining to offer 4 kept out every client
that binds it unconditionally -- waybar, swaybg and swaylock -- so this slice pays for the
promise.  The request itself is small; what it costs is a second kind of damage.

**Two kinds of damage, and one conversion at commit.**  `wl_surface.damage` states
rectangles in surface-local (layout) coordinates; `damage_buffer` states them in the
buffer's own pixels, unaffected by the buffer scale and the buffer transform.  The protocol
is explicit that the two cannot be mixed until the commit, because a transform or scale
request may arrive between them, so the surface keeps a pending buffer-coordinate list
apart from the surface-local one and `commit` makes both current.  The conversion then
happens where the transform table and the surface's layout size live -- the framework's
`surface-committed` -- not in the protocol layer, which has neither; `cf.render` gained
`buffer-rect-to-surface-rect`, the inverse of the existing `surface-rect-to-buffer-rect`,
built by inverting the same affine map so the two directions cannot disagree about a scale
or a quarter turn.  Rectangles are rounded outwards and clipped to the layout rectangle: a
pixel too many costs a repaint, a pixel too few leaves a stale one.  A rectangle that
lands on no buffer, or a surface with no buffer at all, is dropped rather than guessed at.

**swaylock runs, and found a lifetime bug the tests could not.**  A headless coppice with
`swaylock -c 102030` now locks the session and paints #102030 over the whole output: a real
third-party C client, binding `wl_compositor` 4, `wl_subcompositor`, `ext-session-lock`,
`wl_shm` and `wl_seat`, with a lock surface and an indicator sub-surface.  Getting there
turned up two things.  First, the lock surface's node lives in the scene's **overlay** (the
session-lock policy puts it above the window stack), and a sub-surface of it must be
gathered around that overlay node, not around a root child: `scene-order-nodes` now orders
within the anchor's own parent, whatever it is, and adopts the children into it.  Before
that fix it removed the lock surface from the overlay and the screen was black, which is
how the assumption was found.  Second, and more important: **a buffer's pixels outlive the
`wl_buffer` resource while a surface still shows them.**  swaylock paints, receives the
release, and then destroys the buffer and the pool; the picture must stay.  This tree tied
the pool's mapping to the buffer resources and drew nothing from a destroyed one, so the
lock screen went black and a later frame could read an unmapped pool.  The fix is the
refcount wlroots calls a buffer lock: a surface *retains* its current buffer when the commit
makes it current and unretains it when another buffer replaces it or the surface dies, and
`wl_buffer.destroy` only marks the resource gone and finishes the destruction when the last
retain goes.  `BUFFER-USABLE-P` is what the scene asks, so a destroyed-but-retained buffer
is still drawn and a destroyed-and-finished one is not, and the renderer's cached copy and
the pool's mapping live exactly as long as the pixels are on screen.

**Landed.**  Server: the global at version 4, `wl-surface.damage-buffer`, the pending and
committed buffer-damage lists, and the retain/unretain/finish rule in `shm.lisp` with the
generic pair in `surface.lisp`.  Framework: `cf.render:buffer-rect-to-surface-rect`, the
conversion in `surface-committed`, and the scene's `buffer-usable-p` check; the client
library has `wl-surface.damage-buffer`.  Four tests cover the conversion (buffer scale, a
quarter turn, clipping, both kinds in one commit, an empty rectangle, a surface with no
buffer) and four cover the lifetime (a destroyed buffer still shown keeps its pixels, the
pool stays mapped until the surface moves on, the surface dying releases it, and a
replaced pending buffer is finished at once).  The full suite is **39 suites and 1145
tests**, all passing; `check-loads.sh` and `purity-check.sh` stay green.

**Evidence, live.**  `swaylock -c 102030` locked a headless coppice: the log read
`session locked by client 1` and the screenshot was `srgba(16,32,48,1)` at (20,20), the
centre and the far corner -- the client's colour over every pixel, drawn through a lock
surface with an indicator sub-surface.  Killing swaylock left the session locked, as D173
says it must, and stopping the compositor exited 0.

**What this still does not do.**  A real suspend was still not performed, so the logind
delay inhibitor is proven by the `Inhibit` call and not by a sleep; swaylock was exercised
with a colour background and no password attempt, so PAM is untested and the demo stays the
only client whose unlock path is proven.  `wl_compositor` v4's `damage_buffer` is converted
without viewport-source awareness: with a `wp_viewport` source rectangle the conversion
uses the destination, which is the same approximation the surface-local direction already
had.  A client that destroys a buffer *before* the compositor has released it is still not
protected -- the retain keeps the pixels readable, but the client has written over them.

## D179 -- A window stays in the windows' band

**Found by running the consumers D178 named.**  `waybar` and `swaybg` now work against this
compositor: a bar on the top layer, a wallpaper on the background layer, and a client
window with a sub-surface all at once, no protocol errors.  But sampling the frame showed a
window drawn *over* an opaque top-layer bar whenever the window mapped after the bar.  That
is not a cosmetic detail: the root's order is a list, a new window is appended on top, and
the protocol says the top and overlay layers are above ordinary windows, so every window
opened after login covered the bar.

**The fix is a boundary, not a restack.**  `layer-above-windows-node` is the lowest root
child in a layer above the windows, and `raise-window-with-popups` now inserts the window
and its popups directly below it instead of appending them.  `on-new-toplevel` raises a
window that way when it maps, which is the path that was broken, and every click-to-raise,
cycle, activation and workspace switch goes through the same function.  Raising within the
band is unchanged, so two windows still stack by recency and a click still brings one
forward; only the top and overlay layers are out of reach.  The alternative -- re-stacking
every layer node once per frame -- was rejected because it would also move a layer
surface's own popups out from under it on every frame, which the anchor's-parent ordering
helper (D177) has no way to keep together without a popup tree the layer shell does not
expose.

**Tests and evidence.**  Three tests in `layer-shell.lisp`: a window that maps after a
panel stays below it, a raised window stops below the top layer while the overlay layer
stays above both, and with nothing above the windows a raise is still a raise.  The full
suite is **39 suites and 1148 tests**, all passing; loads and purity stay green.  Live: an
opaque `waybar` style over `swaybg -c 203040`, with `scripts/subsurface-demo.sh` opening a
window afterwards, reads the bar's colour at (100,10) and (100,28), the window at (100,80),
the window's sub-surface at (60,60), and the wallpaper at (700,500), and the compositor
exits 0.  With waybar's default translucent style the bar is transparent outside its
modules, which is the style's business and why the opaque check is the one that decides.

**What this does not do.**  A layer surface's own popups are not kept above it when another
layer surface arranges; the popup is raised like a window when it maps, which is right until
a later arrange reorders the parent.  An exclusive zone reserves its edge for the layer
surfaces and is reported through `layer-usable-area`, but windows are not pushed out of it
yet, so a fullscreen-height window still sits under the bar.  Those are the remaining layer
rules, not stacking.

## D180 -- Layers are configured by namespace, and their zones are the layout's

**The layer rules D179 left out, and the zones it did not honour.**  D166 landed the layer
shell and D179 made windows stop below a top panel, but a bar still drew over the window
area rather than shrinking it, and a client's choice of layer could not be corrected by the
configuration.  Both are policy, so both belong here: the protocol says which layers exist
and what an exclusive zone means; where a bar goes and what the rest of the screen may use
are the session's decisions.

**A layer rule is namespace to layer, matched first-wins.**  `(layer-rule :namespace
"waybar" :layer :top)` is checked like every other section -- a namespace and a layer, both
required, a duplicate refused, a suggestion for a misspelling -- and stored on the
compositor beside the window rules.  The framework grew `effective-layer (compositor
layer-surface)`, defaulting to the layer the client asked for; coppice answers with its
rule's layer.  Stacking, the usable area and keyboard interactivity all read the effective
layer rather than the protocol's state, so a bar moved to the background stops being a
bar in every sense, and a reload arranges the layer surfaces again rather than waiting for
a commit.  The comparison is exact and case-sensitive: a namespace is the client's own
protocol identifier, not a label.

**The usable area is the region tree's root.**  `layer-usable-area` already subtracted
every mapped positive zone; the missing step was for the layout to know.  Coppice's region
tree is now built and resized to that rectangle, so tiling, floating placement and the
cascade inherit it, and `sync-usable-area` resizes the tree only when the area changed.
The framework announces the area from an arrangement (`usable-area-changed`), which is the
only moment a zone can change, and coppice's method rebuilds and lays out.  The cascade
default starts at the area's origin and wraps inside its size, so a new window is never
placed under a bar.  A fullscreen request configures the usable size and moves the node to
the area's origin, so the bar stays visible and the window's top row is not hidden under
it; a compositor that would rather give the client the whole output specialises the hook.
That is a policy choice, recorded as one.

**Landed.**  `cl-compositor-framework`: `effective-layer`, `usable-area-changed`, the
compositor's remembered area, the cascade and fullscreen arithmetic, and `layer-node-rank`
taking the compositor so a rule reaches stacking.  `coppice`: the `(layer-rule ...)`
section (schema, check, duplicate rule, storage), `compositor-layer-rules`,
`layer-rule-layer`, the `effective-layer` method, `sync-usable-area`, and the
`usable-area-changed` method.  Ten tests are new: two framework tests (the area is
announced once per change; a cascade starts at the usable origin), one framework fullscreen
test (the configure asks for the usable size and the node sits at its origin), five config
tests (the section parses in order, needs both keys, validates the layer and refuses a
duplicate, and applying stores and removes it) and two coppice tests (a rule decides the
effective layer; a bar's zone becomes the region tree's root).  The full suite is **39
suites and 1158 tests**, all passing; `check-loads.sh` and `purity-check.sh` stay green.

**Evidence, live.**  With an opaque `waybar` (height 30, `exclusive`) and
`scripts/subsurface-demo.sh` opening a 200x150 window: the bar reads #101010 at (400,8) and
(100,10), and the window's colour starts at (100,40) -- the zone moved the layout down by
30 pixels.  With `exclusive` off and `(layer-rule :namespace "waybar" :layer :background)`
in the configuration, (100,10) reads the window's colour, so the rule put the bar under the
window, while (400,8) still shows the bar where the window does not cover it.  Both runs
exited 0 with no protocol errors.

**What this does not do.**  A layer surface's own popup is still reordered when a later
arrangement re-stacks its parent (D179 says the same), because the layer shell exposes no
per-surface popup list to keep together.  Smart-hide bars, an `:exclusive` rule key and
per-output layer rules are not implemented; a rule cannot change a zone, only the layer.
The usable area is the compositor's one output, so with several outputs the zones would be
one output's -- multi-output rendering (D181) is the prerequisite, and it lands there.


## D181 -- Several outputs, one scene

**The prerequisite every recent limit named.**  D170 added xdg-output, fractional scale and
hotplug *protocol* state, and then every slice since said the same thing in a different
place: a second output was a rectangle clients could describe and nothing was drawn into
it.  Screen capture answered `failed` for it, an exclusive zone was the whole compositor's,
a fullscreen request ignored the output it named, and `wl_surface.enter` named one output
because there was one.  Multi-output rendering is the slice that makes the second output a
place windows are on.

**The scene stays one tree; an output is a view of it.**  The alternative -- a scene per
output -- would have meant every node position, every policy and every hit test learning an
output, and 98 call sites that ask for "the scene".  Instead the compositor keeps one tree
in one **layout space** that is the union of the outputs' rectangles, exactly the space
xdg-output already describes, and each output draws the part of it inside its own rectangle
at its own scale.  `scene-draw-list` grew `:origin-x`, `:origin-y` and `:clip`: the first
two subtract the output's position before the item is built, the third drops everything
outside the output's device rectangle.  Translation shifts every rectangle an item carries
-- its own, its surface origin, its opaque regions, its content damage and a viewport's
destination -- because moving only x and y leaves damage and occlusion behind in the old
place.  One order of the same list still serves both the damage diff and the draw, which is
the property D74 was built on.

**An output is now an object with its own target, damage history and zones.**  A
`headless-output` holds the logical rectangle and position, the scale, the render target,
the previous draw list, the frame history, the damage scratch region, the usable area and
the cascade.  `compositor-width`, `compositor-target`, `compositor-last-items` and friends
are now the *primary* output's, so single-output code -- the backends, the frame readback,
every existing test -- keeps meaning what it meant.  Each frame draws every output in turn,
each diffed against the list *it* drew last: moving a window on the second output repaints
that output and provably nothing on the first.  A surface that straddles two outputs is
drawn on both and still gets one buffer release and one frame callback, because those are
answers to a client and not per output.

**What belongs to an output.**  A window is placed on the output under the pointer, at
default; it keeps that output, and its cascade, its scale and its frame come from it.  A
layer surface belongs to the output its client named (or the one under the pointer), so an
exclusive zone shrinks *that* output and no other, and `layer-usable-area` takes an output
and returns coordinates in the shared space.  A fullscreen request now uses the output it
names, configuring that output's usable size and moving the node to its usable origin.  A
screen capture reads the target of the output it names, so the second output's pixels are
its own.  Lock surfaces already covered one output each in the protocol layer; they are now
placed at their output's origin and the pointer goes to the lock surface of the output it
is over.  `wl_surface.enter`/`leave` are computed per frame from the outputs a surface's
pixels reach, so a client that spans two outputs is told so.

**Backends with one physical output keep one.**  The frame preparer, presenter and repairer
are the primary output's seam -- a nested parent buffer, a VT's pair of scanout buffers --
and are called once.  A second output on such a backend draws the part the framework owns.
Wiring a second connector to a real card is DRM work and not this decision.

**Landed.**  `cl-compositor-framework`: the `headless-output` class and its accessors, the
per-output frame loop (`render-output-frame`), `frame-damage` taking an output, the
translated and clipped draw list, per-output usable areas and `usable-area-changed`
carrying the output, per-output fullscreen, screencopy and session-lock geometry,
output-aware `enter-surface`/`surface-outputs`/`surface-reaches-output-p`, placement under
the pointer, per-output clamping and cascade, `add-output-global` now making a real
rendering output (`make-headless-output`) and `remove-output-global` moving its windows to
the primary one.  `coppice`: one `coppice-output` per framework output at that output's
position, `sync-usable-area` and `sync-output-size` per output, and `add-output` /
`remove-output` as the control surface a hotplug will use.  Thirteen tests are new: ten in
a new `multi-output` suite (the translated and clipped draw list, each output drawing only
its own part, a scale-2 output drawing at its own scale, a frame on one output being that
output's damage, which outputs a surface reaches and is told about, an exclusive zone being
one output's, fullscreen filling the output it names, a window mapping under the pointer,
and removing an output moving its windows) plus three that changed with the contract (a
second output is now captured from its own frame, an output with no target still fails,
and coppice's second output gets its own regions, groups and place).  The full suite is
**40 suites and 1170 tests**, all passing; `check-loads.sh` and `purity-check.sh` stay
green.

**What this does not do.**  No DRM or VT session drives two connectors yet: the framework
renders several outputs, but a backend still hands the compositor one target.  Per-output
layer *rules* (a rule that applies to one output only), smart-hide bars and an `:exclusive`
rule key are not implemented; a namespace rule applies wherever the surface is.  The pointer
is one pointer in the shared space, and clamping for a grab is the bounding box of the
outputs, so a gap between two outputs is a place a drag can be in.  Window rules can name an
output but nothing moves a window between outputs yet, and fullscreen policy is still the
usable area rather than the whole output.


## D182 -- A blank switches the screen off

**What D174 left as "black pixels".**  The idle blank was a frame with no items in it: the
output kept scanning black, which is the honest whole of a blank for a backend with no
screen.  A VT session has a screen, and a monitor that is being driven black still glows,
still burns its backlight and still keeps its scaler awake.  Turning the connector's signal
off is the difference between a blank and a dark room, and it is one property write.

**The seam is a backend hook, because the card is the backend's.**  `headless-compositor`
grew `output-power`, a function of `(compositor on-p)` exactly like the frame preparer and
presenter, and `call-output-power` answers NIL when no hook is installed: headless and
nested sessions, where the blank frame *is* the blank.  `blank-outputs` calls it after the
frame that painted the black is presented -- a connector switched off before its pixels are
on screen would leave the previous frame showing -- and `unblank-outputs` calls it before
the waking frame is requested, so the output is already on when the pixels arrive.  Neither
order is arbitrary; both are the race the other order loses.

**The VT backend writes the connector's DPMS property, and nothing else.**  `drm-connector-dpms`
reads the property's id and its name-to-value table; `dpms-enum-value` looks up `On` or
`Off` in the *driver's* table, because some drivers number `On` first and some last; and
`drm-set-connector-dpms` commits that one property.  The CRTC keeps its mode, its
framebuffer and its plane, so waking is one more commit and not a modeset -- which is what
makes DPMS different from closing the scanout, and why a VT switch, a pulled cable or a
legacy (non-atomic) CRTC simply declines: `vt-output-set-power` answers NIL and the frame
is the blank.  A refusal from the card is logged and answered with NIL, never signalled: an
idle blank must not become an error somebody has to read.

**Landed.**  `cl-compositor-framework`: `compositor-output-power`, `call-output-power`, the
two call sites in `idle.lisp`, `drm-connector-dpms`, `dpms-enum-value`,
`drm-set-connector-dpms`, `vt-output-set-power` and the `*dpms-setter*` seam, installed by
`install-vt-frame-hooks`.  Two framework tests (a blank asks for the signal off after the
frame and on before the waking one; a compositor with no hook still blanks) and five DRM/VT
tests (off and on name the connector; a legacy CRTC is not asked; a screen we do not own is
not asked; a refusal is answered; the enum is read in the driver's words).  The full suite
is **40 suites and 1177 tests**, all passing; `check-loads.sh` and `purity-check.sh` stay
green.

**What this does not do.**  No real monitor has been walked: a DPMS test takes the screen,
which needs its own approval, so the evidence is a recording card and the seam.  A blank
does not dim; there is one DPMS property write and no ladder.  Hotplug while blanked is the
VT's existing business -- the screen comes back as it did -- and a session that blanks and
then switches VT powers the connector off on the way out and on again when the blank ends,
because the hook is asked per blank rather than per switch.

**Corrected by D185.**  The mechanism above is wrong for atomic drivers: an atomic request
that names a connector's DPMS property is refused with EINVAL by the DRM core, so on real
hardware the blank was a black frame and the monitor never lost its signal.  The
CPU-side shape -- blank frame first, then the switch; switch on first, then the waking
frame -- stands.  The property is the CRTC's ACTIVE, not the connector's DPMS.


## D183 -- The configuration is evaluated, and that is all it ever was

**D141 implemented.**  D141 asked for a configuration with the flexibility of `init.el` and
left the safety argument where it belongs -- in the checker, not the loader.  This is the
slice that makes the file code: it is read and evaluated in `COPPICE-USER`, form by form,
before the first frame, and the declarative sections became sugar rather than a language.

**The sections are macros that record the form they were written as.**  `(region main
:groups ("1" "2"))` expands to one call that pushes the quoted form onto a list; the list is
handed to the same `CHECK-CONFIG-FORMS` the data dialect used, so the schema and the
referential checks are *the same code* on both paths, and an evaluated file and a data file
that say the same thing produce the same `CONFIG` (a test asserts it, line numbers aside).
The arguments are deliberately not evaluated: a bare region name is a name, as every
document says, and a dialect in which it had to be quoted would be a data format wearing
Lisp's clothes.  A section whose parts are computed asks for the recording explicitly --
`(record-section (list 'layout :default :master :master-count (panel-count)))` -- and code
around a section works unchanged, so `(when ...)`, `dolist`, `defun` and `setf` are all
available.  The one rule a person must know is that one: sugar for what is written, an
explicit call for what is computed.

**Hooks are wired with the same advice a file gets.**  `*startup-hook*` runs after the
session exists and its configuration is in force; `*config-reloaded-hook*` after a reload;
`*window-mapped-hook*`, `*focus-changed-hook*`, `*workspace-switched-hook*` and
`*window-closed-hook*` are wired by advising `cf:on-new-toplevel`, `cf:focus-surface`,
`coppice:switch-workspace` and the group's `workspace-remove-window` -- one call per event,
in the code that already knows the event, instead of a call sprinkled into four functions
that a user then has to find.  `add-hook` keeps a function in a hook at most once (a reload
repeats every call it wrote), `:append` decides order, and `run-hooks` calls each function
inside a handler: one broken reaction is logged and the rest still run.

**Advice is a table, not a chain.**  `advise` installs one dispatcher per symbol and keeps
`(position . function)` in a hash table, so advising the same position again replaces what
was there -- which is exactly what re-evaluating the same file means -- and `unadvise` gives
the original function back.  A wrapper chain would nest one level per load; this design is
why reload can be repeated indefinitely.

**The checker keeps its bargain, and the loader keeps the debugger door.**  `--check-config`
still reads the file as data with the safe reader -- `*READ-EVAL*` NIL, every `#` dispatch
macro refused, size and depth caps -- and evaluates nothing, so it refuses `#.` in a file the
evaluated loader would happily run; the test says so in those words.  The evaluated loader
reads with the ordinary readtable (a configuration is code, and `#'` is code's) under
`*READ-EVAL*` NIL.  A condition during evaluation is reported as a `CONFIG-ERROR` naming the
file; with `--debug-config` (`*debug-config*`) it is signalled as it is, so a terminal drops
into the debugger at the failing form.  Reload re-evaluates and re-applies the whole file
and leaves the running session untouched when the file does not validate; a definition the
new file no longer contains stays in the image, which is D140's asymmetry, kept.

**Plugins are a file, a package and a contract.**  `(load-plugin "which-key")` reads
`$XDG_CONFIG_HOME/coppice/plugins/which-key.lisp` into `COPPICE.PLUGIN/WHICH-KEY`
(`*plugin-path*` overrides the directory), where it may define anything, add hooks and
advise; a missing plugin is an error at start rather than at the first key press.

**Landed.**  `coppice/src/init.lisp` (a new file: the section-recording call, the six hooks,
advice, plugin loading, `load-config`, `eval-config-file`, `config-for-start`,
`reload-config-for`, `(coppice:reload-config)`), the section macros and the two packages in
`src/package.lisp`, `CHECK-CONFIG-FORMS` factored out of `parse-config` in `src/config.lisp`,
the session's loader and startup hook in `src/session.lisp`, and `--debug-config` and its
usage line in `src/main.lisp`.  Sixteen tests are new, in a `wayland.test.init` suite: a
section recorded as written (a bare name stays a name), a config that defines and calls its
own code and computes a section, the evaluated and data paths agreeing, `--check-config`
refusing `#.` while the loader runs it, a broken file reported as a `CONFIG-ERROR` naming the
file, `--debug-config` letting a raw condition through, hook order and idempotence, one bad
hook not silencing the rest, the four event wirings, advice before/after/around and its
replacement per position, a plugin loaded into its own package and adding a hook, a session
running its startup hook, a window mapping through its hook, a reload applying a new layout
and running its hook, and a reload that does not validate changing nothing.  The full suite
is **41 suites and 1193 tests**, all passing; `check-loads.sh` and `purity-check.sh` stay
green.

**Evidence, live.**  A session started headless (400x300, `--config` naming a file that
defines a function, adds a `startup-hook`, advises `switch-workspace` and computes its
`layout` section with `record-section`) logged `coppice: startup hook ran` and came up; the
same binary's `--check-config` on a file containing `#.` answered "the #. reader macro is not
allowed in a configuration file".  Exit 0 both ways.

**What this does not do.**  No `define-command` or `(commands)` (D140's other half), no
`plugin-unload`, no SIGHUP or inotify reload trigger -- `reload-config` is the command and a
binding can name it -- no per-section diffing on reload (the file is checked whole and
applied whole), no `(rule ... :reapply t)`, and no code rollback.  An error inside a section
*form* is reported without a line number: an evaluated form has no line the loader can
recover, and the checker's line numbers are the data path's; a file that wants the line
should be checked with `--check-config` first.

---

## D184 -- The lock client is an external program, and swaylock is the one that was walked

**Question.** Should coppice own a lock screen that authenticates -- PAM inside the
compositor, a password prompt drawn in the scene -- or is the lock client a program of its
own, chosen by the user?

**Answer.** A program of its own, which is the shape D174 already had.  The compositor
implements `ext-session-lock-v1` (D173), runs an idle clock (D174, D182) and starts
whatever `(idle :lock-command ...)` names with this session's socket; the client draws the
lock surfaces, asks a person for a password, runs its own PAM conversation and decides
when the session is released.  PAM never enters the compositor, and there is no in-tree
lock UI to keep.  The program is a line in the user's own configuration, so replacing the
lock tool is a config edit and not a change to the compositor; `swaylock` is the client
this session happened to walk, never a default.

**Why.** Every compositor in this family does the same.  sway split `swaylock` out in
2018 and it works with any compositor that speaks `ext-session-lock-v1`; Hyprland ships
`hyprlock`; `gtklock` and `waylock` are the same shape.  GNOME's lock UI lives in
gnome-shell, not mutter, and KDE's screen locker is a separate process started by
ksmserver.  A compositor that authenticated would own a password path, a PAM
conversation, a prompt font and a failure policy -- a product that already exists, made
by people who do only that, and exactly the product decision D174 left open.

**The contract the supervision relies on.**  The child must stay in the foreground,
because `SUPERVISE-LOCK-CLIENT` reads the process the compositor started: an exit while
locked is the error that says the lock screen has died, and an exit after unlocking is
the normal ending.  A client that daemonizes breaks the second reading.  `swaylock -f`
forks *after* locking, so the supervised parent exits while the lock is held and the log
reports "the lock client exited and the session stays locked" at error level: true of the
process, false of the session.  The documented form is therefore
`("swaylock" "-c" "101010")`, without `-f`.  The older docs recommended
`("swaylock" "-f")` in one place and named a never-built `("coppice-lock" "-f")` in
another; both are wrong for this reason.

**Landed.**  Nothing in `coppice` needed changing: `src/lock.lisp` already launches the
command through `env` with the session's `WAYLAND_DISPLAY` and `XDG_RUNTIME_DIR`, tracks
the child, remembers whether it locked, and leaves the session locked when it dies.  This
slice changed the documented product path -- `docs/config-and-control.md` §5.2 and §5.9,
the README paragraph, and the roadmap/PLAN status -- and kept `scripts/lock-demo.sh` as
the scripted harness that drives the flow without a person (it authenticates nobody and
says so).  A load-order wart the live log exposed is fixed too: `retain-buffer`,
`unretain-buffer` and `buffer-usable-p` were specialised in `shm.lisp` before their
`defgeneric` in `surface.lisp`, so every start printed three "redefining ... in
DEFGENERIC" warnings.  The functions stayed in `shm.lisp` and the methods moved to
`surface.lisp`, beside `claim-buffer` and `release-buffer`.

**Evidence.**  Headless first, with swaylock 1.8.6: `lock: started swaylock -d -c 101010`,
`session locked by client 1`, `seat seat0: keyboard focus on surface 10`, the output's
pixels changed to the client's fill (`#FF101010`), one lock surface in the overlay; killing
the client logged `the lock client exited (143) and the session stays locked` with the lock
still in force.

Then a real VT: `--drm --card /dev/dri/card1 --connector HDMI-A-1`, 3840x2160, the monitor
the tty1 session uses, with the compositor started from a text console.  swaylock locked
the session and took the keyboard; a **wrong** password produced
`swaylock [pam.c:125] pam_authenticate failed: invalid credentials` and the session stayed
locked; the **right** password produced `session unlocked`, `seat seat0: keyboard focus
cleared (serial 0)`, `client 2: session unlocked, lock 3 destroyed` and `lock: the lock
client exited (0) after unlocking`.  The compositor stopped cleanly.

**What this does not do.**  No in-tree PAM, lock UI or password handling; a session with
no `:lock-command` still never locks; choosing a lock client, and its font, colour,
indicator and failure policy, is the user's.  The VT run had no blank, so a lock waking a
connector whose signal is off (`:blank` smaller than `:timeout`, D182) is still proven only
by the unit tests, not on hardware.  And this is evidence for `swaylock`; `gtklock` and
`hyprlock` should work for the same protocol reason and were not run.

---

## D185 -- DPMS is the CRTC's ACTIVE property, not the connector's

**What D182 got wrong, and the card that said so.**  D182 chose "one atomic commit naming
only the connector's DPMS property", on the theory that the CRTC's mode, framebuffer and
plane would stay programmed and waking would cost one commit.  The first walk on real
hardware refused it, every time:

```
vt: the card refused an atomic commit (errno 22); it named: 138/3233857728 DPMS=3
vt: the card refused to switch the screen off: ... Invalid argument (errno 22)
```

The blank was a black frame; the monitor never lost its signal.

**Why.**  That is not a driver quirk.  The kernel refuses it by design:
`drm_atomic_uapi.c` answers `EINVAL` to an atomic request that names a connector's DPMS
property ("legacy ... can only be set via legacy uAPI"), because the property is a
compatibility shim.  The kernel's own legacy DPMS handler,
`drm_atomic_connector_commit_dpms`, implements a power request by setting the CRTC's
`ACTIVE` state; on atomic drivers that property *is* DPMS.

**The correction.**  `DRM-SET-CRTC-ACTIVE` writes `ACTIVE = 1/0` on the scanout's CRTC in
one commit, allowed to be a modeset because an active change is one, and names nothing
else.  `ACTIVE` off keeps the CRTC enabled with its mode, framebuffer and plane, which is
what the kernel promises userspace: the driver "must not release any shared resources if
active is set to false but enable still true", and "a DPMS On always succeeds".  So the
cheap wake D182 wanted is still the shape; only the property was wrong.  `DPMS`-property
helper functions are gone, and `*dpms-setter*` now takes `(device crtc-id on-p)`.

**Evidence.**  The refusal above is from card1/HDMI-A-1 (D184's VT run, phase B); the unit
tests cover the seam and the ordering, and nothing less than a card can test the commit
itself, since the recording device never reaches the ioctl.  The corrected commit was then
walked on the same screen with the same harness: `vt: the screen is off (CRTC 108 ACTIVE 0)`
at the blank -- the monitor visibly powered down -- then `vt: the screen is on (CRTC 108
ACTIVE 1)` as the lock started, and the session locked, took the keyboard, unlocked and
logged `the lock client exited (0) after unlocking`.  The order is the one D182 asked for:
signal off after the black frame, signal on before the locked frame.

---

## D186 -- Maximize is a frame's area, minimize is leaving the arrangement

**Question.** `xdg_toplevel.set_maximized` and `set_minimized` have been recorded no-ops
since D172: the protocol layer stores the request and the compositor has no layout
behind it.  What do they mean in this model?

**Maximize: the frame takes the group's area.**  A frame is the layout's unit (D144), so
the state lives on the frame, `frame-maximized-p`.  `workspace-frame-rects` replaces a
maximized frame's rectangle with the region's, `workspace-visible-clients` answers with
that frame's shown tab alone, and `sync-decorations` hides the other frames' chrome.  The
rest of the layout is untouched, which is what makes restoring a recomputation rather
than a remembered geometry: clear the flag, lay out again, and the frame is back in the
split it was in -- even if the output has changed size since.  Every tab of a frame is
maximized together, because the frame is what the layout divides; a tab that joins a
maximized frame is told so by the same layout pass.  A floating frame is maximized the
same way (a maximized floating window fills the area).  The default key is Super+m.

**Minimize: the client leaves the layout, not the process.**  A minimized client is
removed with `workspace-remove-window`, the same path a close takes, so its space goes
back to the neighbours and the keyboard moves on; it is remembered in the group's
`workspace-minimized` list, stays mapped with its buffer and client, and its node is
hidden.  The way back is `(unminimize)`, a bar's `unset_minimized`, a bar's `activate`, or
an xdg activation token.  All four reach `restore-minimized-window`, which puts the
client back through `workspace-add-window` -- the layout's insertion rule decides where,
so a restored window never resurrects a geometry that no longer fits the screen.  A group
that is not the one on its region is shown first, so a bar's click brings the window to
the person rather than into a hidden group.  The default keys are Super+n and
Super+Shift+n.

**The protocol.**  xdg-shell gains `toplevel-maximize-requested`,
`toplevel-maximize-ended` and `toplevel-minimize-requested` generics, a `maximized` entry
in the recomputed state array, `set-toplevel-maximized`/`unset-toplevel-maximized` (they
take the area from the compositor, because only the layout knows it and a maximize is a
layout question, not a screen one) and `set-toplevel-minimized`/`clear-toplevel-minimized`
(a flag plus a taskbar notification; a configure cannot carry a minimized state, so
nothing is sent to the client).  The default methods log and do nothing, which is the
honest answer for a transport-only server.

**The activation seam.**  `show-and-focus-surface` is a generic now.  A minimized client
has no frame, so the framework's default -- make the node visible and focus it -- would
draw a window the model does not contain.  Coppice's method restores it into its group and
shows that group; the token path and the taskbar path therefore agree.

**Commands.**  `(toggle-maximized)`, `(minimize)` and `(unminimize)` are in the command
schema, and Super+m, Super+n and Super+Shift+n are bound by default: a key that hides a
window with no key to bring it back is worse than no key at all.

**Evidence.**  Eight new tests (seven in `wayland.test.coppice`, one in
`wayland.test.config`): the frame's area, hidden neighbours, the state array in the
configure, the client's own request, a bar's request, the Super+m binding, minimize
leaving the arrangement and the keyboard moving, the way back, activation, and a bar's
unset_minimized.  Suite **41 suites / 1201 tests**, loads and purity green.

Live, with a real client (`weston-terminal`) in a headless 800x600 session: before the
toggle the client's buffer was `(32 32 796 594)` at its tiled slot; after
`(toggle-maximized)` the frame was maximized, one client was visible, and the buffer was
`800x600` at `(0 0)`; switching group away and back kept it maximized; the toggle back
returned the buffer to `796x594`; `(minimize)` removed it from the group's windows, left
it in the minimized list with its node hidden and its process alive; `(unminimize)` put
it back, visible and focused.

**What this does not do.**  Maximize is per frame, so a tab group maximizes as a whole;
no "maximize vertically" or "maximize horizontally"; no per-window remember of a restore
rectangle across sessions (the frame's slot is recomputed); a minimized window comes back
through the insertion rule rather than into the exact split it left, because the tree has
no tombstone for it; no close/kill bindings or scratchpad; follow-mouse focus and urgent
hints remain open.

**One correction in passing.**  `apply-workspace-layout` used to pass `:visible NIL` to a
client the layout does not show, and `place-window` treated NIL as "leave it as it is" --
so a hidden tab or a frame behind a maximized one kept its node visible if nothing else
had hidden it.  It now hides explicitly, which is what makes max and min's hiding exact.

---

## D187 -- A close asks, a kill disconnects, and the scratchpad is a list

**Close and kill are different promises.**  `xdg_toplevel.close` is a request: the
client decides, because a document may need saving and a window's life is its client's.
`(close-window)` is that ask, the same one a bar's close box and the overview's close box
make, and it is idempotent.  `(kill-window)` is the compositor's decision and ends the
client's connection with `srv:disconnect-client`, which is the one thing a client cannot
ignore; it takes every window of that connection -- a toolkit with several windows shares
one -- so it logs the client's process id and gets a chord of its own.

**The scratchpad is a list, not a hidden group.**  `compositor-scratchpad` holds windows
kept out of every arrangement.  A window is on the list whether it is showing or not;
what tells the two apart is whether it has a frame, so there is no second state to
forget.  Moving a window there takes it out with `workspace-remove-window` -- the close
path, so its space goes back to the neighbours -- and hides it.  Showing it puts it into
the *selected* group as a floating frame, centred in the region at the client's own
preferred size clamped to four fifths of the region; hiding takes it out and leaves it on
the list.  Toggling while it is showing on another group moves it to this one rather than
hiding and showing again, so the key means the same thing everywhere.  A window that
closes while on the list is dropped by `prune-workspaces`, like any other dead client.

**Commands and keys.**  `(close-window)`, `(kill-window)`, `(move-to-scratchpad)` and
`(scratchpad-toggle)`, in the command schema; Super+Shift+q closes, Super+Shift+x kills,
Super+minus toggles the scratchpad and Super+Shift+minus moves the focused window to it.

**Evidence.**  Five new tests (four in `wayland.test.coppice`, one in
`wayland.test.config`): closing asks and is idempotent and does nothing without focus;
killing ends the client's connection; the scratchpad takes a window out of the
arrangement, centres it at its own size, hides and returns it, and shows over whichever
group is selected.  Suite **41 suites / 1206 tests**, loads and purity green.

Live, with `weston-terminal` in a headless 800x600 session: `close-window` made the
client exit and its window leave the model; `kill-window` logged
`kill: closing client 2 (pid 41343) at the user's request` and the client exited;
`move-to-scratchpad` hid it with the client still alive, `scratchpad-toggle` showed it as
a floating frame at `(80 60 640 480)` -- centred, at its own size -- and focused it, and
the second toggle hid it again with the client alive.

**What this does not do.**  No confirmation for kill and no per-window choice of signal;
a kill ends the connection, not the process, so a client that ignores a closed socket
lingers until it next reads (all ordinary toolkits exit at once).  The scratchpad holds
any number of windows but the toggle shows the newest and does not cycle; its rectangle
is computed from the client's size each time rather than remembered; and close and kill
act on the focused window, so a minimized or scratchpad-hidden window is closed through a
bar's close box.

---

## D188 -- The configuration's remaining extension points: commands, unload, triggers, diffing

**What was still missing.**  D183 made the file code and left five things named as not
built: `define-command`/`(commands)` (D140's other half), `plugin-unload`, SIGHUP and
inotify reload triggers, section-by-section diffing and `(rule ... :reapply t)`.  This is
the slice that finishes them.

**Commands are ordinary functions plus a registry entry.**  `(define-command volume-up
(&optional (step 5)) "Raise the volume by STEP." ...)` `defun`s the command where the form
is written -- `COPPICE-USER` for a configuration, the plugin's package for a plugin -- and
registers its name, required and optional arity, keyword options and docstring.  Only names
the image did not have at build time need a registry; the built-ins are functions the
schema already knows, which is D14's one path.  The checker reads optional arguments and
`&key` options now, and where the options begin is *decided* rather than guessed: after the
required arguments, a keyword starts them when no optional position is left to fill or when
it is a declared option -- because `(move-floating :left)` is a keyword position argument.
`(commands)` answers the whole list, built-ins and the file's own, with `:name`,
`:function`, `:doc`, `:arguments`, `:keys` and `:user`.

**Hooks and advice record who installed them.**  `add-hook` and `advise` take the value of
`*extension-context*`: `:core` for the compositor's own event wiring, a fresh
`(:config . N)` generation for a load, and the plugin's package for a plugin.  A reload
evaluates under a new generation and removes the previous one's hooks and advice on
success, so a file that repeats `(add-hook ...)` has one copy of it; a failed load removes
the new generation's hooks.  `(plugin-unload "name")` removes the hooks, advice and
commands the plugin installed and deletes its package.  A piece of advice that displaced a
core one is remembered and comes back when the replacing context goes, so unloading a
plugin cannot silently unwrap the hook wiring.

**Triggers.**  SIGHUP is no longer a stop signal: it reloads.  SIGINT and SIGTERM still
stop cleanly.  A session with a configuration file also polls its write date once a second
and reloads when it changes -- a stat per second, where inotify is a descriptor, a watch
set and an event queue for the same answer.  Both triggers run in the reactor between
messages, and both report a file that does not validate instead of signalling into the
loop; the date is recorded before the attempt, so a broken file is reported once.

**Diffing.**  `apply-config` takes the configuration that was in force and compares section
by section: bindings by the action form that made them (a fresh closure is never `eq` to
the last one, while the form is data), the region tree by its regions, tree and output
blocks, the layouts by theirs, the layer rules and the idle policy by value.  A
binding-only reload therefore keeps the region and group objects, does not restart the
idle clock and does not touch the layers.  `(rule ... :reapply t)` is a new rule key: after
a file is applied, each existing window whose rule says so is put where the rule says
(region, group, layout and float), with focus left alone.

**Evidence.**  Eleven new tests in the session: a config-defined command called through its
binding and through `(commands)`, its arity and options checked, the plugin unloaded (its
command, hook and advice gone, the package deleted, a second unload refused), a reload
that does not duplicate a hook, a binding-only reload that keeps the region and group
objects, a layout-changing reload that applies the new layout, a changed file applied by
the poll and not twice, a broken file refused and reported once while the session keeps its
configuration, SIGHUP applying the file, and a `:reapply` rule moving an existing window
(and a rule without it leaving the window alone).  Suite **41 suites / 1217 tests**, loads
and purity green.

**What this does not do.**  No ASDF system offered from the plugin directory, no sandbox,
no early-init file, no package manager and no code rollback: a reload's definitions and
advice apply as they are evaluated, which is D183's rule, so a file that fails halfway has
already made its definitions.  A layout a plugin registered stays in the registry after
`plugin-unload`, because deleting a package cannot undo a `defclass` and the registry keeps
the class object.  The file watcher is a poll, not inotify; the trigger is at most a second
late.  And a command defined by a file cannot have destructuring parameters or `&aux`; the
checker refuses the lambda-list keywords it cannot describe.

---

## D189 -- Layer rules by output, by zone policy, and a bar that hides for fullscreen

**What D180 left open.**  D180's layer rule was `(:namespace NAME :layer LAYER)` and
nothing else: one bar's namespace could be put in one layer, the client's exclusive zone
was always honoured, and the roadmap's "smart-hide bars" had no mechanism.  D181 made
every other layer decision per output; the rule was not.

**Three keys.**  `:OUTPUT` names a connector, so two bars with one namespace can be
configured differently; NIL or `"*"` means every output, and the comparison is against
the output the surface is on, case-insensitively because a connector label comes from the
card.  `:EXCLUSIVE` decides whether the client's zone counts: absent or true keeps it, NIL
ignores it, which is what a panel that draws over the layout means.  The checked rule
records `:CLIENT` or `:IGNORE` rather than a boolean, because a key that is absent and one
that is NIL do not mean the same thing.  `:HIDE T` is smart hide: while a *visible* window
on the surface's output is fullscreen, the bar is hidden and its zone stops counting; it
comes back when fullscreen ends.  A fullscreen window in a group nobody is looking at does
not hide anything, because the bar is hiding for a window a person can see.

**The seams, and why they are in the framework.**  Two generics join the policy to the
protocol: `effective-exclusive-zone (compositor layer-surface)` (default: the client's
number) and `layer-surface-hidden-p (compositor layer-surface)` (default: NIL).  The
usable area, the surface's own placement and the arrangement all read them, so a hidden
bar's pixels and the space it reserves change in the same arrangement -- a bar that is
invisible but still reserves thirty pixels would be a hole at the top of every layout.
The framework hides and shows the node in `arrange-layer-surfaces`; coppice answers the
two questions from its rules and from a fullscreen window on the same output.

**The trigger.**  Fullscreen is the framework's decision (D181), so coppice advises
`toplevel-fullscreen-requested` and `toplevel-fullscreen-ended` and calls
`refresh-layer-layout`: arrange the layers, recompute the usable area, place the windows.
One arrangement keeps the pixels, the zone and the layout from disagreeing for a frame.

**Evidence.**  Four new tests (three in `wayland.test.coppice`, one in
`wayland.test.config`): a rule that names an output applies only there, a rule with
`:exclusive nil` leaves the whole output usable while the client still asks for its zone,
and a smart-hide bar disappears and releases its zone for a fullscreen window and returns;
the config test checks the three keys' checked values (including that an absent
`:exclusive` means `:CLIENT`).  Suite **41 suites / 1221 tests**, loads and purity green.

Live, with real clients -- waybar and weston-terminal in a headless 800x600 session, the
rule `(:namespace "waybar" :layer :top :exclusive :client :hide t)`: the usable area was
`800x570` with the bar up; fullscreen hid the bar's node and the area became `800x600`;
unsetting fullscreen brought the bar back and the area returned to `800x570`.  The
`toplevel-fullscreen-ended` advice alone was enough -- the bar was visible before any
manual refresh.

**What this does not do.**  Smart hide is about fullscreen, not about the pointer: a
bar that slides away when the hand leaves it is the client's business (the protocol has
no hidden state, and the bar is not told it was hidden -- its configure still carries the
size it would have had).  There is no `:exclusive-zone` number to override the client's
own zone with a different one, and no bar-specific reveal edge.  And the VT/DRM backend
still hands the compositor one target, so the per-output rules are proven on headless
outputs; a second physical connector remains the hardware half of D181.

---

## D190 -- A typical configuration ships, and a session starts programs from it

**The gap.**  A session with no `--config` had two states: the user's file if there was
one, and otherwise the bare built-in defaults -- Alt+Escape, Alt+j/k and Alt+1..9.  A
fresh machine therefore started with no terminal key, no bar, no wallpaper, no decoration
and no idle policy, and a new user had no example to copy.  The configuration model was
documented (§5.1) but there was nothing in it.

**The search order.**  A session reads the user's file, else the first
`coppice/init.lisp` under `$XDG_DATA_DIRS` (`/usr/local/share:/usr/share` by default),
else the file shipped in this tree, `coppice/config/init.lisp`.  `--check-config` with no
path checks the same file, so the tool and the session agree about which file is in
force.  The shipped file is a *typical* desktop, not a minimum: a terminal key, workspaces
with master/stack, scrolling and monocle layouts, eight-pixel gaps and rounded borders, a
bar and wallpaper at startup, rules for Firefox, pavucontrol and a picture-in-picture
window, layer rules that put the bar on top and hide it for a fullscreen window, and an
idle policy that locks through swaylock.  It is also the example a person copies to
`~/.config/coppice/init.lisp`.

**Starting programs.**  A configuration needs a way to launch the terminal it binds and
the bar it wants at startup, so `SPAWN` starts a program through ENV with this session's
`WAYLAND_DISPLAY` and `XDG_RUNTIME_DIR` -- a nested session's terminal connects to the
inner compositor -- detached and unsupervised, because a bar outlives a configuration
reload.  A program that cannot start is logged and answered with NIL, and
`PROGRAM-FOUND-P` lets a startup hook skip what the machine does not have, so a laptop
without waybar gets no warning per session.  The SPAWN command takes a checked command
line, so `(bind "Super+Return" (spawn ("kitty")))` needs no defined command; the shipped
file shows both a `&rest` command (`launch`) and one with a required argument (`volume`).

**Checking a file that is Lisp.**  The shipped file cannot pass `--check-config` if the
checker refuses code, and D183 had already promised that the check "reads without
evaluating" and checks the declarative forms it can see.  So a top-level form whose head
is not a section is now skipped and counted, with one exception: a `define-command` is
registered for the length of the check (its arity is what a binding below is checked
against), and a head one or two edits from a section name is still refused as a typo, so
the check stays useful for a data file.  The report says how many forms were code, which
is the honest statement of what a check without evaluation can mean.

**Evidence.**  Six new tests: the shipped file checks clean (15 sections, 5 code forms),
a code file's `define-command` lets its binding check and a mistyped section is still
refused with the intended name, the user file wins over the system one and the system one
is the fallback, `spawn` builds the ENV command with the launcher's keywords (through the
`*spawner*` seam -- the test image must not fork), `program-found-p` on PATH and on a
path, and the shipped file evaluates to a config with the terminal binding and a master
layout.  Suite **41 suites / 1227 tests**, loads and purity green.

**What this does not do.**  No install step writes the file to `$XDG_DATA_DIRS`; a
packaged build sets `*system-config-file*` or installs `coppice/config/init.lisp`, and a
checkout uses its own copy.  The default is a starting point, not a taste: it starts
waybar and swaybg only when they are on PATH and locks through swaylock, and a machine
without those gets the rest of it.  `startup`, `env`, `device` and `control` remain
unimplemented as *sections* -- the shipped file uses the startup hook that exists.  And
`spawn` is not a process manager: nothing tracks or restarts what it starts.

---

## D191 -- The shipped configuration carries the default key map

**The gap.**  D190 shipped a configuration a fresh session reads, but its keys were a
terminal, a lock and an overview: focus, moving a window, changing group, making or
deleting one, and choosing a layout were REPL calls or a file's own work.  A user coming
from sway or i3 expects those on day one, and the file is also the *default*, so a session
with no user file is the one that most needs the whole map.

**The commands it needed.**  Five of them did not exist, and each is the key's meaning
rather than sugar:

- **Directional focus.**  `focus-window`'s `:direction` gains `:left`, `:right`, `:up` and
  `:down`.  The neighbour is read from the group's own layout geometry, and it must lie
  beyond the focused window along the axis *and overlap it across it* -- so the window
  above a stack is the one in that column, not the tall master whose middle is nearer.
  This is the rule the first implementation lacked; with distance alone, "up" from the
  bottom of a stack went to the master.
- **Moving a window in the layout.**  `move-window` swaps the focused window's frame with
  that neighbour (`container-swap-frames`): the frames trade places, so tabs and a
  maximized state travel with the window, and the keyboard stays on it.  A floating frame
  has no slot in the tree to give, so it is left to `move-floating`.
- **Between groups.**  `move-window-to-workspace` takes what `switch-workspace` takes (a
  name, an index, a group, `:next`/`:previous`) and follows the window by default;
  `:follow nil` leaves the screen alone and puts the keyboard back where it was.  It is
  `assign-client`, so a `:tags` region adds a tag instead of moving the window out of one
  -- one command, the region's grouping decides what filing means.
- **Making and deleting a group.**  `create-workspace` adds one (first free number, or
  `:name`) and shows it unless `:select nil`; `delete-workspace` removes an empty one and
  refuses a group that still holds clients or a region's last group, because windows
  deleted by a key would be a worse answer than a refused key.
- **Choosing a layout.**  `set-layout` names a registry policy and keeps the gaps and margin
  in force -- they are the screen's spacing, not the policy's; `cycle-layout` steps through
  `layout-types`, skipping a name that builds the policy already running (`:master` and
  `:master-stack` are one layout), so a press always changes the geometry.

`switch-workspace`'s target resolution moved into `region-target-group`, and its show/hide
and focus into `select-group`, so a switch, a creation and a deletion share one path;
`config-binding-source` is exported so a test (or a REPL) can read back the form a binding
was written as.

**The map.**  Super arrows *and* the vim row for focus, the same with Shift for moving;
Tab and Shift+Tab for layout order; digits to show a group and Shift+digits to file a
window into it; brackets to step a group and Shift+brackets to take the window with you;
Shift+n / Shift+c for a group in and out; `Super+t` cycles the layout with
`Super+Shift+t` and `Super+Shift+f` for master and floating; `Super+Ctrl+h`/`l` for the
divider; the window, scratchpad, overview, lock and volume keys the file already had.
`Super+Escape` becomes the lock key and `Super+l` moves to focus-right, which is what a vim
row means.  `Super+Shift+n` also takes the built-in unminimize binding, so the file binds
unminimize to `Super+Shift+m`.

**Tolerance.**  The number of groups is `--workspaces`, so the file's digit keys cannot
name groups that always exist.  Instead of a strict `switch-workspace "7"` -- which the
checker would refuse in a four-group session, stopping the fallback configuration from
loading -- the file defines `show-group` and `move-to-group`, which look the group up and
do nothing when it is absent.  They are also the file's examples of commands that call the
compositor's own.  A user file that knows its groups can call `switch-workspace` directly
and get the referential check.

**Evidence.**  Twelve new tests: directional focus in a master-and-stack (including the
"nothing that way" answers), the swap and its keyboard behaviour, following a window to a
group and filing it away without following, a tag added in a `:tags` region, creating and
deleting a group (and the two refusals), `set-layout` keeping gaps and margin, an unknown
policy refused, `cycle-layout`'s stepping, the new commands in the schema, their options
checked, `:next`/`:previous` as a group argument, and the shipped file's map read back key
by key.  Suite green, loads and purity green.

**What this does not do.**  No floating-window nudge is bound by default; the eight
direction keys cover the tiled case.  A "move window to output" key waits for a second
physical connector.  Group names are not unique across regions (a binding names a group of
the focused region), and `create-workspace` refuses a duplicate within the region only.

## D192 -- One card drives every connected connector, and a cable change re-lays the outputs out

**The gap.**  Every backend handed the framework one target, so a session programmed one
connector: `--connector` (or the first connected one) and nothing else.  The framework could
already render several outputs and give each its own `wl_output`, damage history, usable area
and regions (D181), and `pump-vt-hotplug` could already notice a cable change on a screen it
had programmed, but no compositor polled it, no second screen was made, and the seam a backend
renders through was the *primary* output's by construction -- a second scanout had no preparer
of its own.

**The framework half.**  `headless-output` gains four optional slots --
`output-frame-preparer`, `-presenter`, `-repairer` and `output-power-hook`.
`render-output-frame` asks the output's own seam first and falls back to the compositor's for
the primary output, which is exactly what a one-screen backend (nested, VT) installs, so nothing
that worked before changes.  `call-output-power` walks the outputs, so a blank switches every
connector's signal off rather than the first one's; the compositor's own slot remains the
primary's hook.  `resize-output` resizes one output, announces it and repaints it whole, and
leaves a backend-prepared target to the backend's next preparer.  `add-output-global` takes
`:target`, including NIL for an output whose frames a backend prepares.  The client's damage is
now consumed in `render-frame` after every output has drawn, not inside each output's frame: a
window that spans two screens is painted on both before its damage is paid (a latent multi-output
defect that only became reachable with two real screens).

**The VT half.**  `open-vt-output` takes `:share`, the screen on the same card whose descriptor
this one borrows: DRM master belongs to the descriptor, not to the connector, so a second screen
must not open the card again.  A sharing screen never opens or closes the card; enabling it
enables its source first when that one has no screen, and disabling it clears its slots without
touching the descriptor.  `install-vt-frame-hooks` takes `:state`, the framework output the
hooks belong to: with it each connector has its own buffers, debt, flip and signal switch, and
without it the hooks stay on the compositor as they always were.  `vt-output-connector-explicit-p`
became an accessor, so a session that drives every connector can pin the screen the card chose
for it -- otherwise a pulled cable would make that screen follow whatever socket is still
plugged in, which is another screen's.

**The session half.**  A VT session owns `screens`, a list of `vt-screen` (a `vt-output` and the
model output built around it), the first screen first; `vt-output` stays as the first one.
`start` opens the first connector, pins it when there is more than one connected, then opens
every other connected connector as a screen of its own (`add-vt-screen`: a framework output with
no target, the backend's hooks on it, the file's tree for that connector, placed beside the
last).  A connector that refuses is logged, not fatal.  `poll-connectors` runs in `advance` at
most once a second: a screen that came back is resized (`cf:resize-output`), renamed when the
card moved it to another socket, and given the file's tree for its new name; a screen that went
away is removed with its windows filed onto the first screen; a connector no screen holds becomes
a new screen; then `sync-output-size` and `relayout-outputs` put everything in its place.  The
first screen is never removed -- a session keeps one to draw into -- and waits for its own socket.
`relayout-outputs` places the outputs left to right in draw order, in the framework's layout
space and the model's, re-fits every usable area and lays out again.  `remove-output` now files
the vanished output's windows into the first screen and hides the frames' chrome, instead of
leaving them in a region tree that no longer exists.  `install-output-region-tree` is the
per-output half of `install-region-tree`, which is what a screen that appears at runtime needs.
`sync-output-size` copies the position too, as its docstring always claimed.

**Limits.**  Each screen's flip is waited for in turn, so a two-screen frame is two flip waits
rather than one shared vblank (a shared wait needs the completion attributed across CRTCs).
The pointer is drawn into each screen's frames: the cursor-plane hook stays the compositor's, so
a second screen has no plane of its own and the pointer is one frame behind there rather than
moved by the card.  A screen's dmabuf formats are the first screen's (`make-coppice` gets one
set).  And a second *physical* monitor is still untested: only HDMI-A-1 is connected on this
machine, DP-1 has no EDID, so the live two-screen walk is deferred; the connector list, the
screens, the layout and the per-output seam are covered by tests.

**Live walk.**  The one-screen VT path was re-walked on the real card from a console: one screen,
`3840x2160`, output `"HDMI-A-1"`, the card's connector list `("HDMI-A-1")`, the screen enabled and
the compositor seam installed; the background pixel `#FF204060` before any client; then a real
`weston-terminal` mapped and focused, frames and presentations advancing, the centre pixel
`#FF000000` (no longer the background); four seconds of the connector poll with the screens still
one and the hotplug count still one -- the one event is the kernel's re-probe after our own
modeset, D92's known first-poll answer, not a change; a clean stop with the screen back.
The harness's first attempt died on the pixel read: `drm-scanout-front` is the *index* of the
buffer the CRTC is scanning in the scanout's own vector, not the buffer, so a check that reads a
scanned-out pixel maps that index through `drm-scanout-buffers` first.

**Evidence.**  Eleven new tests: four framework (a second output's own preparer/presenter is
asked and its target used; a blank switches every output's signal; a one-output backend's
compositor-level power hook still serves the primary; one output resized alone leaves the other's
target alone), seven coppice (a relayout places outputs side by side in both spaces; removing an
output files its windows into the group of the same name on the first; a connector becomes a
screen with its own seam, no framework target, its own name and position, and gives its window
back when it goes; a plugged-in output gets the tree the file describes for it and leaves the
first screen's tree alone; the card's connected connectors are read by name; a poll with no
connector changes nothing; the cursor plane is used for one screen and dropped for two).  Suite
41 suites / 1256 tests green; loads and purity green.

## D193 -- A file names the screen's mode and scale, and the keyboard's layout

**What a person asked for.**  Two session-wide facts a file could not say: which mode a
connector is programmed at and how many device pixels a layout coordinate is, and which
XKB layout, variant, model, options and repeat settings the keyboard has.

**The output.**  An `(output ...)` block may now carry `:mode` and `:scale` before its
tree: `(output "eDP-1" :mode "1920x1080" :scale 2 (region main ...))`.  `:mode` is the
output's size in **layout** coordinates and `:scale` how many device pixels each is, so
the card is asked for a mode of that size times the scale -- `1920x1080` at scale 2 is a
4K panel's own 3840x2160 mode laid out as 1920 by 1080.  A string `"WxH"` and a list
`(W H)` are both accepted.  A block with settings and no sections is allowed, so a file
can pin one panel's mode without describing a tree for it; the one-tree and per-output
rules still hold, and a settings-only block may sit beside a file's one tree.  Applying a
mode reprograms the connector through the VT backend (`set-vt-output-mode` matches a mode
by exact size, gives the screen back and programs it again, keeping the descriptor), then
resizes the framework output and the model; a headless or nested output is simply resized.
A mode the monitor does not offer is logged and the screen keeps what it had.  The scale
goes to `cf:set-output-scale`, which rebuilds a framework-owned target at the new device
size and leaves a backend-prepared one to the backend.

**The keyboard.**  A `(keyboard ...)` section names `:rules :model :layout :variant
:options` and the seat's `:repeat-rate`/`:repeat-delay`.  `:options` may be a string or a
list of strings, which is joined with commas.  The framework gained `install-keymap`: the
compositor now holds the keymap its seat and its input path share, so a key is named and a
client is handed the same map -- one setting instead of two that can disagree.  A key the
device reports is sent to clients with its evdev code (`handle-key` and `inject-key` take
`:code`), so a layout with a keysym on several keys still sends the key that was pressed;
an injected key without a code falls back to a name lookup in the session's keymap.  A
layout the library refuses is logged and leaves the working keymap installed.

**Not in this commit.**  Pointer acceleration, natural scrolling and follow-mouse focus;
gaps and client-side-decoration settings; the scrolling layout's extent presets; cursor
size and theme; and bindings on a scroll gesture.  Each is its own group in the plan.

**Evidence.**  Five new configuration tests (an output's mode and scale from a string and
a list, a settings-only block, refusals for a bad size, scale and unknown key; a keyboard
section kept and its options joined, refusals, and only one section) and four coppice
tests (a mode resizes the screen and its regions, a scale doubles the target while the
layout size stays, a keyboard section installs the layout and the seat's text matches,
and a layout that does not compile leaves the working keymap).  Suite: 41 suites / 1265
tests green; loads and purity green.

## D194 -- A file names what the mouse does, and whether the keyboard follows it

**What a person asked for.**  A mouse setting: whether focus follows the pointer, and how
the mouse accelerates.  The group after the keyboard's, in the one-commit-per-group order
the earlier slice set out.

**The section.**  `(pointer ...)` takes libinput's own vocabulary:
`:accel-speed`, a number from -1 to 1 with 0 the device's own speed; `:accel-profile`,
`:flat` or `:adaptive`; `:natural-scroll`, true or NIL; and the coppice-side
`:focus-follows-mouse` and `:focus-delay`.  An absent key means each device's own answer,
so `:natural-scroll NIL` is a statement (scroll the other way) and leaving the key out is
not.  The section appears once, and a `(pointer ...)` inside an `(output ...)` block is
refused with the other session-wide sections.

**The device half.**  The framework gained `set-pointer-settings`, which keeps the plist on
the compositor and writes it, through `cf.backend.libinput`, to every pointer device open
now and to every device that arrives later.  A device pointer from a `DEVICE_ADDED` event
is only valid for that event, so the driver now keeps a reference of its own per sysname
and gives it back on removal or on close -- without that a reload could only affect the
next mouse plugged in.  Acceleration is written only when the device offers it, and a
profile only when the device lists that bit.  Natural scrolling without a setting keeps the
per-device default (on for a touchpad, off for a wheel); a setting wins for every device
that can scroll, which is what a person asking for it means.

**The focus half.**  `focus-follows-mouse` is coppice's policy, not libinput's: an `:after`
method on `cf:on-pointer-motion` focuses the window under the pointer through the same
`shell-takes-keyboard-focus` question a press asks, so a bar, a notification, a lock screen
and a drag-and-drop in flight are all left alone.  Following never raises a window -- a
press still decides the stacking -- so the keyboard and the topmost window may differ, which
is the point of not moving the hand to the keyboard.  A `:focus-delay` arms a one-shot
reactor timer that every further motion replaces, so the delay is "how long the pointer has
rested"; `focus-follow-fired` is the step the timer takes, callable on its own so the test
drives the clock instead of sleeping.

**A missing macro, found on the way.**  D193 documented `(keyboard ...)` as a section form
a Lisp file may write, but `coppice.config` had no `keyboard` macro -- only the data reader
knew the name -- so the shipped file's commented example would have been a call to an
undefined function.  `keyboard` and `pointer` are both macros now, and a test evaluates a
file that writes them.

**Shipped file and docs.**  `coppice/config/init.lisp` and `docs/config-and-control.md`
gain a commented pointer example and a paragraph; the roadmap's input items record the
session's acceleration and scrolling direction, and follow-the-mouse focus with its delay.

**Evidence.**  Three configuration tests (the section kept, with an explicit NIL distinct
from an absent key; refusals for each value type; and only one section, plus a refusal
inside an `(output ...)` block), three libinput tests (the natural-scrolling decision, the
profile bit, and that every C call these settings make resolves in the library), eight
coppice tests (the settings reach the compositor, a later file turns following off, a
motion does not steal the keyboard by default, it does when asked, a delay waits for the
pointer to rest and restarts on every motion, a delay alone does not turn following on, a
hidden window does not take the keys by being hovered, and a negative delay is refused), and
one init test (the two section macros are recorded as written).  Suite: 41 suites / 1281
tests green; loads and purity green.

## D195 -- A file names the session's spacing and who draws the chrome

**What a person asked for.**  A gaps width, and client-side decorations on or off.  The
third group of the configuration slice, after output and keyboard (D193) and the pointer
(D194).

**The spacing.**  A `(gaps :width N :margin M)` section is the session's spacing: `:width`
is the space between neighbouring frames, the layout's `:gaps`, and `:margin` the space
between the outer frames and a region's edge, which is the layout's `:margin`.  The
fallback happens where a spec becomes a layout: `layout-from-spec` fills a spacing the
spec does not name from the compositor, and keeps the one it does, so `(region left :layout
:dwindle :gaps 2)` is two pixels in a session that says eight, and `:margin 0` written in
a file is a statement rather than silence.  The alternative -- baking zeros into every
spec, which is what D193's parser did -- cannot tell "no gaps" from "not said", so the
zeros moved out of `layout-spec` and `merged-layout-spec` and into the one call that knows
the session.  The section rides in the layout signature, so editing it alone rebuilds every
group's layout and re-spaces the screen; a group created later inherits from its region's
layout, which already carries the spacing.

**Who draws the chrome.**  `(decoration :client-side t)` says the session expects its
clients to draw their own decorations.  It is a key of the `(decoration ...)` section only,
not of `(rule ...)`: it is a statement about the protocol answer every client receives, and
a rule that changed it would promise a per-window mode the compositor had already answered
for.  The framework gained the answer hook: `toplevel-decoration-mode-answer (surface
toplevel requested)` is asked by `get_toplevel_decoration`, `set_mode` and `unset_mode`, the
default agrees with the client and answers `:server-side` when the client asked for
nothing, and coppice's method answers `:client-side` for every window in a session that
asked for it.  The mode in force is recorded on the toplevel next to the requested one, so
the frame follows the answer and not the request -- otherwise a client whose `server-side`
request was answered `client-side` would get the compositor's bar over its own header bar.
The chrome itself needs no new rule: `:bar :auto` already draws no bar for a client whose
answer is client-side, so `:client-side t` with the shipped decoration is a session of
undecorated windows with their borders.  `:bar :always` still draws a bar (the person asked
for one), and a client that cannot negotiate decorations keeps one, because only the
compositor can give it a title.  Applying a configuration that changes the expectation
answers the windows already on screen again, through `answer-decoration-modes`.

**A guard for the section forms.**  D194 found that `coppice.config` had no `keyboard`
macro; this group could have repeated it with `gaps`.  Both are macros now, and a test
walks the schema and asks for each section's `macro-function`, so the schema and the macro
namespace cannot drift again without a failing test naming the section.

**Shipped file and docs.**  `coppice/config/init.lisp` says its spacing once with a
`(gaps ...)` section instead of on every layout line, and records what `:client-side t`
would do; `docs/config-and-control.md` gains the spacing bullet, the `:client-side` bullet
in the decoration section and the two sections in its sample and schema list; the framework
and roadmap docs carry the answer hook and the two settings.

**Evidence.**  Three configuration tests (a decoration section expecting client-side
decorations, including that a rule may not; a gaps section kept, and refusals for each type,
an unknown key and a second section), five coppice tests (the session's spacing reaches every
layout that names none and insets the client, a region's own gaps win, editing the section
re-spaces, the negotiation is answered from the session, and the mode in force decides the
bar), one init test (every schema section is a macro a file can write), and three new
assertions in the server's decoration test (the mode in force after the default answer, a
client-side answer, and unsetting).  The re-answer of windows already on screen is not
unit-tested: a negotiated decoration object needs a client, which the coppice tests do not
have.  Suite: 41 suites / 1290 tests green; loads and purity green.

## D196 -- A scrolling column's width is a fraction, and a scroll can be a key

**What a person asked for.**  The scrolling layout's `extent_presets` and
`default_extent_fraction`, as Umbriel has them; and an example of a scroll that runs a
command -- hold a modifier and wheel down to change group.  The fourth group of the
configuration slice.

**The column's extent.**  A scrolling layout now answers per column rather than for the
whole strip: the width of a column is, most specific first, the group's
`:column-width` in pixels (what a drag or `adjust-column-width` writes), the column's own
**extent** -- a fraction of the region -- then the layout's `:column-width`, then the
layout's `:default-extent`, and finally the share of the region a strip uses when nobody
has said anything, with a lone column still taking the whole width.  The extent lives on
the *frames* of the column (`frame-extent`), not in a table keyed by column, because
columns are rebuilt whenever a frame is consumed or expelled: a column's frames are kept
with one extent between them, and the first frame that has one answers for the column.
`(cycle-extent)` steps the focused column through the layout's `:extent-presets` -- a
third, a half, two thirds and the whole region when the file names none, which is
Umbriel's list -- and `(set-extent 2/3)` chooses one outright; both wrap or refuse rather
than fail a key, and a group whose layout is not a scrolling one answers NIL.  The two
options are layout keys, so they are checked by the same schema and reach a group through
the same specificity chain as `:column-width`.  `scrolling-column-size` grew a column and a
column count in its arguments, because "the width" is no longer one number.

**The scroll binding.**  `ScrollUp`, `ScrollDown`, `ScrollLeft` and `ScrollRight` are key
names the binding table holds, so `(bind "Super+ScrollDown" (switch-workspace :next))` is
checked, reloaded and replaced like any other binding -- no new section, no second table.
The framework gained the seam the same way the button path has one:
`on-pointer-axis (compositor axis value)` is asked before the focused client hears the
event, and `inject-pointer-axis` now answers true for a scroll the compositor took.  The
default answer is NIL, so a session with no scroll bindings behaves exactly as before, and
a locked session still sends everything to the lock client.  A binding consumes a matching
scroll whether or not it runs: what the client must not do is scroll a window the modifier
just took the scroll for.  One gesture is one command -- the first event runs it and the
next 150 ms of events are consumed silently -- because a wheel reports one event per notch
but a touchpad reports a stream for one flick.  The cooldown is in time rather than in
scroll units, which is what makes it work for a wheel, a touchpad and a nested session's
parent, whose amounts are in units of its own.

**Not in this slice.**  A window-rule `:extent` (Umbriel's per-application
`default_scrolling_extent`), tab groups inside a column taking their own extents, and any
animation when a column changes width.

**Shipped file and docs.**  `coppice/config/init.lisp` shows a strip with the four presets
and a half-width default, binds `Super+r` and `Super+Shift+r` to the extents, and binds
`Super+ScrollDown`/`Up` to the groups; `docs/config-and-control.md` gains the extent
paragraph in the layouts section, the binding table rows and a paragraph on scroll
bindings; the framework doc records the axis seam, and the roadmap both settings.

**Evidence.**  Three configuration tests (presets and a default extent kept, with refusals
for an empty list, a fraction over one and a non-list; a binding whose key is a scroll
direction, including duplicate refusal; the two extent commands checked with their
arguments), eight coppice tests (a column takes the layout's default extent, a column's own
extent outranks it, cycling walks the presets and wraps both ways, `set-extent` refuses a
width that is not a fraction, a master layout has no extent to cycle, a modifier and the
wheel runs a command and an unmodified scroll does not, the sign of the axis picks the
binding, and a configured scroll binding switches groups end to end), and the shipped
configuration still evaluates with its new bindings.  Suite: 41 suites / 1301 tests green;
loads and purity green.

## D197 -- The pointer's picture has a size and a theme

**What a person asked for.**  A cursor size, and a theme: which art the pointer is drawn
from.  The last group of the configuration slice, and the one the plan called the heaviest
because a theme means reading Xcursor files.

**The section.**  `(cursor :size 24 :theme "Adwaita")`.  `:size` is the picture's side in
layout pixels, from 8 to 256; `:theme` is a theme directory name, refused if it contains a
path separator so a configuration cannot walk out of the icon directories.  A session with
no section keeps the built-in 16-pixel tables, which is what every session had before, and
a section is applied at startup and on the reload that changes it.

**The reader.**  The framework gained `cf.backend.xcursor`: no library, no fork, the format
read as bytes.  Three facts decide whether it works, and all three are unit-tested against
files the tests write: every word is little-endian whatever the machine; the pixels are
ARGB32 with *straight* alpha and are premultiplied on the way in, because Wayland's shm
format is premultiplied and a translucent cursor that is not multiplied glows; and a theme
files its art by *nominal* size, so a request picks the nearest picture (a tie goes to the
larger) rather than demanding an exact one.  A file that is not an Xcursor file, a chunk
that points past the end, a truncated image and a file with no image are conditions --
`xcursor-error` -- which the compositor catches and answers with its own art.

**Sizes and themes together.**  A cursor picture is presented in a `size` x `size` layout
box, and the renderer scales it by the output scale as it scales any cursor image.  The
theme's picture is therefore chosen for SIZE times the largest output scale: a 24-pixel
cursor on a 2x screen takes the theme's 48-pixel art and is presented at 24 layout pixels,
so the renderer never enlarges a picture -- which is the whole point of asking for a size.
Built-in tables are resampled to the size by nearest neighbour, at the hotspot's pixel, so
the pixel-art arrows stay sharp and an arrow that points with its corner still does.

**Names.**  A theme's files are named the X cursor names, so the mapping is a table: the
gesture shapes look for `sb_h_double_arrow`, `sb_v_double_arrow`, `top_left_corner`,
`top_right_corner`, `fleur` and `left_ptr`, with the CSS names (`ew-resize` and company)
as second choices; `cursor-shape-v1`'s keywords look for `xterm`, `hand2`, `crosshair`,
`watch` and the rest.  A name the theme does not carry, or a file it cannot read, falls
back to the framework's table -- a theme is a preference not met, never a session without a
pointer.  The directories searched are `$XCURSOR_PATH`, `~/.icons`, `$XDG_DATA_HOME/icons`,
each `$XDG_DATA_DIRS/icons` and `/usr/share/pixmaps`; a test binds the list, so the answer
never depends on the machine it runs on.

**The seam.**  `cursor-shape-image-for (compositor shape)` is what `sync-cursor-image`
asks for a client's named shape, and coppice's method answers from the theme and the size.
The scene's own override picture is unchanged: the compositor's gesture shape still wins
while the modifier is held (D159), and a configuration change redraws both pictures --
`refresh-cursor` forces the compositor's shape and forgets the client-named one.

**Not in this slice.**  Theme inheritance (`index.theme`'s `Inherits=`), animated cursors
(the files' per-image delay), a size per output, and the `$XCURSOR_THEME`/`$XCURSOR_SIZE`
environment defaults.

**Shipped file and docs.**  `coppice/config/init.lisp` gains a commented `(cursor ...)`
example, `docs/config-and-control.md` the section in its sample, a paragraph and the schema
list, and the framework doc the module and the named-shape seam; the roadmap's "themed
cursor" item is closed.

**Evidence.**  Twelve framework tests (a file read into its pictures, the little-endian byte
order and premultiplication, a transparent pixel, the nearest picture and the tie, a file
that is not a cursor, a short file, a file with no image, a truncated image, resampling and
its hotspot, a bad size, a theme directory and its refusal of a walking name, and a file
read at a size), two configuration tests (the section kept with a symbol name, and refusals
for the size range, a path in the theme, a wrong type and a second section), and five
coppice tests (the session's size reaches the shapes and the arrow, a theme's file supplies
the picture with its hotspot, a shape the theme lacks comes from the table, a broken file is
a fallback, a client-named shape is themed, and a reload redraws the scene's cursor).
Suite: 42 suites / 1320 tests green; loads and purity green.

## D198 -- Two phase-6 items are dropped: the Umbriel TOML table and `coppice-cmd`

**What a person asked for.**  Neither.  Asked what was left in phase 6, the author struck
two items off the list rather than ordering them: the migration table from Umbriel's TOML
keys and the `coppice-cmd` wrapper.  They were deleted from `docs/roadmap.md`, not left
struck through, because that file is a plan for the work that remains and a line that will
never be done is noise in it.

**Why the table goes.**  Umbriel is the predecessor this project's feature set is measured
against, but no configuration exists to migrate: the roadmap already carries the
authoritative key reference for coppice's own sections, and a second table naming another
compositor's spellings would document a program nobody runs here.  If someone appears with
an Umbriel config to port, the table is a documentation task that can be done then, against
a real file, instead of a guess now.

**Why the wrapper goes.**  The eval channel is not built yet, and §2.2 of the configuration
doc already says the transport is Lisp text: `socat`, `nc` and `emacsclient --eval` are the
clients, and a wrapper would be a second program to write, version and keep in step with a
socket it adds nothing to.  The docs no longer promise it; a script writes one form and
reads the printed value.

**What remains.**  The control channel itself is untouched and still the largest open item
in phase 6: the opt-in SLYNK server, the 0600 eval socket with its peer check, safe-point
execution under a deadline, errors as values, the read-only flag and peer/form logging.
Only the convenience wrapper around it is gone.

**Evidence.**  Documentation only.  Suite: 42 suites / 1320 tests green -- unchanged by
this decision.

## D199 -- A file's own layout is a layout the checker knows, and the shipped plugin carries one

**What a person asked for.**  The phase-6 item "layout subclasses as the geometry extension
point, and an example plugin with the extension API reference".  The class-and-registry
half already existed (D148): a policy is a `LAYOUT` subclass, one required generic
(`LAYOUT-FRAME-RECTS`) and a `DEFINE-LAYOUT` name, and the configuration's `:type` is looked
up in that registry.  What was missing was the experience of using it: no shipped example
carried a policy, the reference was scattered across three sections, and `--check-config`
refused the result.

**The hitch.**  `--check-config` evaluates nothing by design, so a file that wrote

    (coppice:define-layout :centred (options) ...)
    (layout :default :centred :margin 8)

was told its first form was code it could not check and its second form named an unknown
layout type.  The extension point worked at runtime and failed at exactly the moment a
person checks the file they just wrote.

**The fix.**  `PARSE-CONFIG` now binds the registry to a copy (`COPY-LAYOUT-REGISTRY`) and
registers the name each `DEFINE-LAYOUT` form declares, which is the treatment
`DEFINE-COMMAND-FORM` already gave `define-command` for a binding below it.  Only the name
is taken -- the class and the method are code the checker does not run, and the constructor
is never called.  The copy is what makes the name last exactly as long as the check: after
`--check-config` returns, the image has not gained a policy from a file it never loaded.  A
name no form declared is still refused, with the registry's names as the expected list.

**The example.**  `coppice/config/plugins/example.lisp` now carries all four shapes a plugin
can add, smallest first: a command (`greet`), a hook (the startup greeting), a query
(`workspace-names-now`) and a layout (`:centred`, the first frame two thirds of the region
and the rest sharing the row beneath it, honouring the section's `:gaps` and `:margin`).  It
is the file `docs/config-and-control.md` now quotes, so the documented policy and the
shipped one cannot drift.  The layout keeps its own name in the registry on
`PLUGIN-UNLOAD`, which is the documented asymmetry a layout shares with a `defclass`; the
test therefore binds the registry to a copy so an example cannot change the cycling order
another test asserts.

**The reference.**  §5.5 gains a table of what an extension may call and from which of the
three packages -- `COPPICE.CONFIG` (sections), `COPPICE.INIT` (hooks, advice, plugins) and
`COPPICE` (the compositor: queries, commands, the layout protocol and its geometry helpers)
-- with the statement that anything outside it is internal.  §5.5's layout bullet named
`layout-rectangles`, which is the count-based arithmetic the built-ins also implement for
testing and is *not* required of a policy; that is corrected to `layout-frame-rects`.  §5.7
now says a `--check-config` run learns a name from the `define-layout` form it sees, and
that a policy arriving from a plugin loaded at runtime is invisible to a check of the file.

**Evidence.**  Two tests.  Configuration: a file that defines `:check-only` and then names it
in a layout section checks clean, the image's registry is unchanged afterwards, and a name
no form declared is still an unknown layout type.  Init: the shipped plugin loads from the
system's own directory, its command is in `(commands)`, its hook is installed, its name is
in `layout-types` with its docstring, the registry builds the class it defined, and three
windows in a 800x600 region are laid out as 800x400 over two 400x200.  Suite: 42 suites /
1322 tests green; loads and purity green.

## D200 -- Every exported function answers DOCUMENTATION, and advice stops erasing it

**What a person asked for.**  The phase-6 item "package `coppice`: exported command/query
functions with docstrings and lambda lists; one path shared by keybindings, scripts and the
REPL".  The path already was one -- a command is the function a key, a script and the REPL
call -- but the documentation half had never been audited.

**The audit.**  448 symbols are exported.  148 of them answered no `DOCUMENTATION`: 265 of
the package's symbols are slot readers and writers (which a REPL finds through the class,
not the name), and the rest were plain functions and the accessors a `DEFSTRUCT` generates.
The worse finding was among the plain functions: `switch-workspace` and
`workspace-remove-window` are documented in the source and answered NIL anyway.

**Why.**  `ADVISE` installs its dispatcher through `(setf (symbol-function name) ...)`, and
SBCL keeps a function's documentation with the *name*: replacing the definition replaces,
and discards, the docstring.  The compositor advises both of those symbols itself, in the
event wiring that raises the workspace-switched and window-closed hooks -- so the command
the configuration doc tells people to type at a REPL was the first one a person would find
undocumented.  Advice was never wrong about behaviour; it was wrong about the thing the
stability surface promises.

**The fix.**  `ADVISE` reads the docstring before it wraps and puts it back afterwards, and
`UNADVISE` restores a definition that still carries it.  A test asserts that the advised
`switch-workspace` documents itself and that advising a test function does not erase its
docstring, so the wiring cannot regress this.

**The rest.**  The two undocumented plain functions got docstrings.  A `DEFSTRUCT` has no
per-slot documentation, and SBCL's `DOCUMENTATION` for an accessor reads the name's
function documentation, so the five structure families -- decoration, config-binding,
overview-entry, overview-view and vt-screen -- attach their accessors' docstrings beside
the `defstruct` with `(setf (documentation 'accessor 'function) ...)`.  That is the CLtL2
`DOCUMENTATION` setf, an SBCL facility the project already accepts while its stated
portability position is "core avoids SBCL-specifics, portability work after phase 6"
(PLAN §5 risks, "SBCL lock-in").

**One docstring, not two.**  `(commands)` used to answer the schema entry's `:DOC`, which
the built-ins never carried -- so a built-in's registry copy said nothing even though its
function was documented.  `COMMAND-DOCUMENTATION` now answers the entry's `:DOC` when a
file gave one and the function's own docstring otherwise.  Six entries were briefly given
duplicate `:DOC` strings during this slice; they were removed, because two copies of a
sentence drift and the function is the one a REPL reads.

**The docs.**  `docs/config-and-control.md` §3 was still describing the deleted IPC design:
it listed `focus`, `move`, `resize`, `close`, `workspace`, `windows`, `screenshot`,
`subscribe` and `defer`, none of which exist.  It now names the real surface (session,
model, the commands a key calls, the configuration surface and the layout protocol), says
which section holds the package-by-package table (§5.5), and states the promise as the
tests enforce it.

**Evidence.**  Two tests added: every exported function is a MOP-visible slot accessor or
answers `DOCUMENTATION`, and every built-in command in `(commands)` has a docstring,
answers the REPL's `DOCUMENTATION`, and lists its positional arguments.  A third holds the
advice fix.  Suite: 42 suites / 1325 tests green; loads and purity green.

## D201 -- The eval channel: a 0600 socket whose forms run at a reactor safe point

**What a person asked for.**  The phase-6 control channel: an opt-in SLYNK server, a 0600
eval socket with a peer check, safe-point execution under a deadline, errors as values
rather than a debugger, a read-only flag, and peer/form logging.  It is the item gate
clause 8 waits on -- "forms over the eval channel agree with what is on screen".

**The socket.**  `coppice --eval-socket [PATH]` opens it; with no path it is
`$COPPICE_SOCKET` or `coppice-eval.sock` beside the Wayland socket, because that is the
per-user runtime directory with the same lifetime and permissions.  The file is created with
mode 0600, and each accepted peer's uid is read with `SO_PEERCRED` and compared with this
process's: a peer of another uid is logged and closed before it becomes a connection object.
A stale socket left by a session that crashed is replaced -- connecting is the test, so a
path nobody listens on answers `ECONNREFUSED` and is removed -- while one somebody is
listening on is refused rather than silently taken over.

**Why the read handler does not evaluate.**  The reactor already had the queue the design
needed (`POST`, run at the top of a cycle).  So a connection's readable callback only reads
and queues; each form is evaluated from a posted command, where no protocol handler is on
the stack (D9).  That is the whole safe-point story, and it is why a client that writes six
forms in one read cannot interleave them with a frame.  Reads are non-blocking, and output is
buffered with the connection's epoll interest moving between `:READ` and `:READ-WRITE`, so a
client that stops reading cannot make the compositor grow a buffer without bound.

**Wire and answers.**  Forms in; every value `PRIN1`ed on one line, several forms answered in
order; a condition printed as `;;; error: <condition>` so a shell script sees one without a
parser.  The reader delimits, so multi-line forms work and a form split across two reads
waits for the rest: the connection keeps an octet buffer and a text buffer, and an unfinished
UTF-8 sequence at the end of a read is kept rather than guessed at.

**A bug this slice found.**  The first version cleared the text buffer after `(coerce buffer
'string)` -- and SBCL's `COERCE` answers the argument itself when it is already a character
vector, so the fill pointer that was cleared was the text's own and every form read as empty.
The code now copies into a fresh string and says why.  It is exactly the kind of thing a
smoke test with a real socket catches and a function-level test does not.

**The deadline.**  `--eval-deadline` (default 5 s) wraps the evaluation in `SB-EXT:WITH-TIMEOUT`.
Interrupting Lisp is blunt: the form is aborted at the next interruption point and whatever it
had already changed stands.  The docs say so; the test runs `(loop)`, sees the error line, and
then asks for `(+ 2 2)`.

**The read-only flag.**  `--eval-read-only` refuses a form whose head names a registered
command or is a definition/assignment head (`setf`, `defun`, `load`, ...).  It is a guard
against a script that meant to query -- the docs already promised no sandbox -- and the test
checks both halves: `(coppice:close-window)` is refused, `(length (coppice:workspaces))` is
answered.

**SLYNK.**  `coppice --slynk [PORT]` loads `slynk` on demand and starts it on 127.0.0.1
(4005 by default).  It is not a dependency: a session that does not ask never pays for it, and
one that asks on a machine without the system logs what to install and keeps running.  The
two contracts stay distinct -- a person's REPL has the debugger; the eval channel never does.

**The docs.**  §2.2 named `(coppice:focus :direction :down)`, `(coppice:dispatch :spawn
"kitty")` and an `enqueue` function that never existed, promised a token file that was never
built, and described a `(control :eval-socket t)` section and a watchdog that do not exist.
It now shows the real names and the real flags, states the auth and the read-only caveat as
implemented, and §2.1's SLYNK example uses the real query names.

**Evidence.**  Nine tests in a new suite (`tests/unit/eval-channel.lisp`): a form and its
value, the socket's mode, several forms in one write, a form split across writes, an error as
a value with the channel still up, the deadline and the session surviving it, the read-only
refusal beside an answered query, no channel without the flag and no socket left behind, a
live socket refused and a stale one replaced.  Suite: 43 suites / 1334 tests green; loads and
purity green.

**Not in this slice.**  A token file for a shared runtime directory (the docs no longer
promise one), rate limiting or a peer connection cap, and a line-oriented protocol for
non-Lisp clients -- each has to be asked for.

## D202 -- A nudge lands on a window's edge, in line with one, or on a grid, and the map binds it

**Date:** 2026-12-07
**Status:** implemented and tested (**1338 tests, 0 failed** overall; 4 new tests on the lines a
nudge may land on, plus the configuration dialect's `:grid` checks and one more row of the
shipped map's own test).
**Slice:** the phase-6 roadmap's next Layouts item, "snapping a floating window to another
window's edge or to a grid, and a default key" (D160 had left both open).

D160 made a key nudge a floating window and land it flush against the region's edge, and said
in its own "Not done" that snapping was to the region's edges only and that no default
bindings existed.  A window in the middle of a screen is the case that was left: the lines a
person means are the windows already there, and a key that can only find the screen's edge is
a key that still needs a pointer.

**One question, answered by a list of lines.**  `SNAP-EDGE` asks where one edge of the moving
rectangle lands.  The lines it may land on are the region's matching edge; every other frame's
edges in the same group, both flush against it and in line with it; and, when a binding names
one, the lines of a grid measured from the region's origin.  A tiled frame's rectangle comes
from the same `WORKSPACE-FRAME-RECTS` the layout draws with, and a floating frame's from its
own remembered rectangle, so the lines are where the pixels are rather than a second idea of
where the windows are.  The frame being moved is left out: a window cannot snap to the place
it already is.

**Flush, and in line.**  A window moving right meets a neighbour with its right edge at the
neighbour's left; a window further along has its right edge at the neighbour's right.  Both
read as "in line with that one" to a person, so both are candidates rather than only the
collision.  The same reading on the other axis gives the top and bottom, and the nearest
candidate wins, so a narrow window beside a wide one lines up its far edge instead of stopping
short of the flush one it was never going to touch.

**The grid is opt-in.**  `MOVE-FLOATING` and `RESIZE-FLOATING` take `:grid`, a whole number of
pixels, and the default is no grid.  That is not timidity: the registered nudge step is eight
pixels and a window's size is whatever its client asked for, so a moving edge is generally
off any grid line, and a default grid would quietly turn a step of 40 into 42 whenever a line
was within tolerance.  A binding that wants a grid says so -- `(move-floating :left :grid 16)`
-- and the nudge keeps D160's exact-step reading otherwise.  A window's edge and the region's
edge are tried first and the grid only when neither is within reach, because the requirement
is that a window near another window lands aligned with it, not that it lands on the grid
first.

**Nearer than before, not merely near.**  D160's rule was that the edge must have come nearer
to the region's edge, which is what stops a window that touched an edge being unable to leave
it: a step away lands exactly one tolerance out and a bare distance test would pull it back.
That rule is now stated on absolute distances and applies to every line, so it reads the same
for a neighbour's edge and for a grid line.  Two consequences are deliberate.  A line the nudge
crossed still counts, because snapping *through* a line should land on it rather than just
short; the region's edge never exposed this because the move clamps at it.  And a resize that
moves an edge off a line it was already on is not pulled back, which is the same stickiness
rule read the other way.

**A snapped resize may not undo the clamp.**  A resize already stops at the smallest window
and at the region's edge, so a candidate line that would make the rectangle smaller than
`+FLOATING-MINIMUM-SIZE+` or push it outside the region is not taken; the resize's answer
stands.  A move is translated as a whole and then clamped into the region again, so a grid
line a pixel past the screen's edge cannot carry the window off it.

**A bug this slice found.**  The first version had `SNAP-EDGE` answer the edge's current
coordinate when no line was found and the callers compare the answer with the coordinate to
decide whether anything snapped.  That is wrong exactly when a line is where the edge already
is: the comparison read it as "nothing found", and the grid was then tried and won.  The test
that failed was a neighbour whose left edge sat exactly under the moving window's right edge
after the step -- the simplest possible flush snap.  `NEAREST-REACHED-LINE` now answers NIL
when nothing is near, which is a state no coordinate can be mistaken for.

**The default keys.**  `coppice/config/init.lisp` now binds `Super+Alt` and an arrow to
`(move-floating :direction ...)` and the same with Shift to `(resize-floating :direction ...)`.
Super with an arrow already swap-moves the tiled window and Super+Ctrl moves the master
divider, so Super and Alt together is the pair that was left; the built-in Alt map uses Alt
alone and is untouched.  D160 declined to guess these; the roadmap item asks for them, so this
is the answer to that taste question rather than a reversal of the reasoning.

**Pointer drags still do not snap.**  D160's reason holds: a continuous gesture that jumps
fights the hand, and a discrete one that lands helps it.  The snapping is the key's, and the
shipped map now presents it as such.  A drag that ends near a neighbour is where the person
put it.

**The docs.**  §5.6's keyboard paragraph says what a nudge may land on and that a window's
edge beats the grid, the binding example adds `:grid`, the default-map table gains the two
Super+Alt rows, the sentence that told a user to bind the nudge themselves is replaced, and the
"What does not" list no longer claims snapping to a window's edge, a grid or a default nudge
key is missing.  `docs/roadmap.md` ticks the item.

**Evidence.**  Four new tests in the coppice suite: a nudge lands flush against a neighbour; a
narrow neighbour makes the moving window line up with its far edge; a grid line is taken when
the binding asks for one and loses to a nearer neighbour's edge; a resize lands its moving edge
flush against a neighbour.  The configuration dialect accepts `:grid` as a whole number or
NIL and refuses zero, negative and fractional steps (three new refusals), and the shipped map's
test asserts `("MOVE-FLOATING" :left)` for Super+Alt+Left and
`("RESIZE-FLOATING" :left)` for Super+Alt+Shift+Left.  Suite: 43 suites / 1338 tests green;
loads and purity green.

**Not in this slice.**  Snapping during a pointer drag or to a window in another group or
region; a grid that is a session setting rather than a binding's argument; snapping a floating
window's origin and its far edge at once (a window whose size is not a multiple of the grid
cannot have both); and key repeat or acceleration.  Nothing here has met a real pointer, a
real client or a card.

## D203 -- The bindings line was already met, so it names what covers it

**What was asked.**  The phase-6 roadmap keeps a line reading "move/resize/swap/focus
bindings" between the floating-window item and per-group layouts.  It predates D191 and
D196, which shipped the map and the resize keys, so the question was whether it is stale, a
tick, or a narrower remainder.

**What the code says.**  Focus: `Super` with an arrow or the vim row runs
`(focus-window :direction ...)`, `Super+Tab` and `Super+Shift+Tab` run
`focus-next-window` / `focus-previous-window`.  Move and swap: the same eight keys with
`Shift` run `(move-window :direction ...)`, which swaps the focused window's frame with that
neighbour (D191).  Resize: `Super+Ctrl+h` / `l` move the master divider by
`adjust-master-ratio`, and `Super+r` / `Super+Shift+r` step a scrolling column through the
layout's extents (D154, D196); `resize-floating` was unbound until D202, which bound it with
`Super+Alt+Shift` and an arrow.  Floating move is the same pair without `Shift`.  Each key
was read back from `coppice/config/init.lisp`, and the shipped map's own test asserts the
forms.

**The one thing that is not a binding.**  A dwindle frame split's ratio has no command at
all: `LAYOUT-BOUNDARIES` says where the line is and the pointer drag writes it (D151), but
nothing nudges it from a key.  That is a missing command rather than an unbound one, so no
binding could exist for it; adding `adjust-frame-ratio` would be a new command and is not
this line.  Saying so here is the point of checking rather than ticking blind.

**The result.**  The line is ticked and rewritten to name the keys and the decisions that
cover it, so the next reader does not have to repeat the audit.  No code, tests or
behaviour changed; the suite stays at 43 suites / 1338 tests.

## D204 -- A binding says which screen its region is on, and the pair is checked

**What a person asked for.**  The phase-6 Layouts item "an output name a binding can use,
and hotplug".  The second half turned out to be done: D170 announces and withdraws an
output, D181 gives a running session another output with its own regions and takes it
away, and D192 adds and removes a screen as a cable moves, with the tree the file
describes for it.  What was missing was the first half: `region-named` could already
narrow a name to an output, and a `(rule ...)` already passed its `:output` down, but a
binding had no way to say which screen it meant.

**The pair, not a syntax in the name.**  `:output` on `switch-workspace` and
`split-region` says which screen the `:region` is on: `(switch-workspace "code" :region
"left" :output "HDMI-A-1")`.  The obvious alternative was one region name with the output
in it -- "HDMI-A-1:left" -- and it is worse in both places that matter.  A region name is
a label a person chose, so a separator inside it either forbids that character or has to be
escaped, and the checker would have to split a string to say what is wrong instead of
naming the block and the regions in it.  A keyword is already checked by the schema, and
`(rule ... :region ... :output ...)` had settled the same question the same way (D162).

**With no region, the output is the target.**  `(switch-workspace "code" :output "HDMI-A-1")`
shows the group on that output's primary region.  A two-monitor file that divides one
screen into sides and leaves the other whole should not have to name a region to put a
group on the second, and "this monitor" is the thing the person means.  With neither key
the focused region is still the answer, so every existing binding is unchanged.
`output-designator` is the new seam: an output object or its name, case-insensitively, with
an error that lists the outputs when the name matches none -- the same shape
`region-designator` already had for regions.

**The checker knows both halves.**  A region reference used to be a name and a line.  It is
now a name, an output and a line, taken from the binding's or rule's own `:output`, and the
check has four cases.  When the file uses `(output ...)` blocks and the reference names one,
the region must be declared in *that* block, and a failure lists that block's regions rather
than every region in the file.  When it names an output the file does not describe, the
failure says so, because an output with no block keeps one region and that region has no
name.  When a block has only settings -- `(output "DP-1" :mode (1280 720))` is allowed --
its region has no name either, and the hint says to name the region in the block.  When the
file has no blocks at all, every output is divided by the one global tree and the old check
against the file's regions is what applies.  A file that declares no region section still
checks nothing, so a binding there resolves when it runs, as it always did.

**Hotplug is not re-done.**  The roadmap line said the second output "is not yet a place
windows are rendered", which stopped being true at D181 and D192.  The line is ticked with
the three decisions that built it, and what is left of the subject is the *next* line --
remembering a group's output across a hotplug, and a region tree in the state file -- plus
the live walk on a real second monitor, which is a harness rather than a test.

**The docs.**  §5.6's binding paragraph shows the pair and the output-alone form, says the
file's `(output ...)` blocks are what a pair is checked against, and notes that a
settings-only block gives its output one unnamed region.  The "What does not" list no
longer claims a region name cannot be qualified by output.  `docs/roadmap.md` ticks the
item with the decisions behind the hotplug half.

**Evidence.**  Two new tests: one reads a file with two output blocks and asserts that the
pair passes, that an output alone passes, that a rule's pair passes, that a region declared
only on another output is refused with exactly that output's names, that an output with no
block is refused with the described outputs, and that a settings-only block says to name a
region in it; the other is a running session with two outputs and two bindings, where
`Super+F1` switches HDMI's `main` to group 2 and leaves the first screen where it was, and
`Super+F2`, which names only an output, switches the first screen's primary region.  Suite:
43 suites / 1340 tests green; loads and purity green.

**Not in this slice.**  A key that moves a window to another output, a region designator
that is output-qualified in one string, `:output` on commands that take no region, and the
live walk on a second physical monitor.

## D205 -- A vanished output's windows come back with it, and the tree stays configuration

**What a person asked for, and the two answers that shaped it.**  The roadmap line reads
"hotplug restore of group→output mapping, and a region tree in the state file".  D192
already files a vanished output's windows onto the first screen so nothing is lost; what it
does not do is remember where they came from.  The two halves were put to the person
because the second contradicts the decision log: D143, D149 and D150 all say a region tree
is structure the configuration describes and must not be written to the state file.  The
answers were to keep the tree out of the state file and to bring the windows back
automatically, so this slice does the mapping and drops the other half rather than
reversing three decisions.

**Remembering is memory, not state, because a client is not.**  The compositor keeps one
entry per output name: the group the output was showing, and for every client the names of
the region and group it was in.  It cannot be the state file: a file outlives the clients
it would have to name, and restoring a window means moving a live surface, not reading a
symbol.  What the state file should keep -- which group each present output shows -- it
already keeps (D138), so a restart still shows the groups it showed; the mapping from a
group to a screen between a cable going out and coming back lasts one session, which is
exactly the span in which the client exists.

**Where it is written and read.**  `REMEMBER-OUTPUT-WINDOWS` runs in `remove-output` before
its clients are filed away, so the entry is the arrangement the screen had and not the one
it was moved to.  `RESTORE-OUTPUT-WINDOWS` selects the recorded group on the returning
output's primary region and moves each remembered client to the same-named region and
group, falling back to the primary region and then to that region's selection when a name
no longer exists.  A client that closed while the monitor was away is skipped; a client the
person filed elsewhere in the meantime is moved back, because coming back is what the
recording is for.

**The ordering that makes the names right.**  `add-output` restores by default, which is
what a REPL call and a test want.  A VT screen that appears has a tree to install first --
the file's block for that connector, or the default one-region screen -- and the region and
group names a window goes back to are that tree's, not the default tree the output object
starts with.  So `add-vt-screen` passes `:restore-windows nil` and calls
`RESTORE-OUTPUT-WINDOWS` after `INSTALL-OUTPUT-REGION-TREE`: without the keyword, a window
remembered on a region called "right" would be sent to the primary region because the
default tree has only one, and the install that follows could not recover it.

**What a returning window loses.**  It comes back as a tile in its group, not as the
floating frame it may have been: a floating rectangle is geometry the layout does not keep
and this record does not carry it.  In a `:tags` region a client that belonged to several
groups is recorded once per group and put back in each; in a `:desktops` region it can only
have been in one.  Focus is not restored -- the output is placed, not necessarily focused,
and `assign-client` moves the windows without stealing the keyboard.

**Evidence.**  Two new tests: a window assigned to group 2 of a second output, removed with
it, and found again in the returning output's group 2 rather than the first screen's; and
an output showing group 3, removed and added again, showing group 3.  Suite: 43 suites /
1342 tests green; loads and purity green.

**Not in this slice.**  Floating geometry and focus restoration, remembering a window's
output across a session restart (the client does not survive it), and the live two-monitor
walk -- the only connector on this machine is HDMI-A-1, so the walk stays a harness rather
than a claim.

## D206 -- An overview tile shows its tabs and titles, a drag carries a footprint, and a close refreshes

**What a person asked for.**  The phase-6 Window management item, "an overview tile's tab
strip and frame titles, a drag ghost, and an overview that follows a window closing while it
is up".  D161 had left all four open, and said so in its own "Not done": a frame with several
clients drew only its shown tab, frames had no titles, a drag said where it would land with a
ring and nothing about what it carried, and a client that closed while the overview was up
left a picture of itself until the overview was closed.

**The strip is at the bottom, because the top is taken.**  A frame's close box sits in its
top-right corner and a single window's title goes top-left, so the tab strip is a row along
the frame's bottom edge: one segment per live client, divided equally, the shown one in the
highlight colour and the rest in the frame's.  The height is eight pixels capped at a third of
the frame, and a frame too short or too narrow for a readable strip gets none -- the same rule
that already leaves out a frame that scaled away.  A press on a segment is a press on the
client's entry, so choosing a tab is choosing that window: the model shows the tab
(`WORKSPACE-FOCUS-WINDOW` does that) and the overview goes, as any choice does.

**Titles come from the window, and a stacked frame puts one in each tab.**  A frame's title is
its shown client's `xdg_toplevel` title, drawn over the picture for a single window and inside
each tab for a stack, truncated by the same `FONT:TRUNCATE-TEXT` the labels use.  A window with
no title draws nothing rather than the word "untitled": the label strip still names the region
and group, so the frame is never anonymous.  The tile's own label stays title-free, which is
what keeps a tile from having two headings.

**The ghost is a footprint, and it is drawn over the pictures.**  It is one rectangle in the
ghost colour, held where the press grabbed the window (the pointer records the offset into the
entry's rectangle at the press), sized to the entry's scaled rectangle, shown while a drag is
in flight and hidden on release.  A picture of the dragged window would be nicer and is not
what this does: taking a snapshot per motion would add a node to the overlay during the drag,
and D161's rule is that a changed draw-list order is a full repaint.  The drop ring still says
where the window would land; the ghost says what is in the hand.  It is created after the
pictures so a footprint is not hidden underneath one.

**A close refreshes rather than hides.**  `OVERVIEW-CLOSE-ENTRY` used to hide the overview
because the pictures would otherwise lie; now it only asks the client to close, and
`OVERVIEW-REFRESH` rebuilds the view when the window has actually left its group.  The trigger
is a `:AFTER` piece of core advice on `WORKSPACE-REMOVE-WINDOW`, the one place a group forgets
a window, added beside the existing `:BEFORE` piece that runs the closed hook -- so a window
that closes for its own reasons, not only one closed from the overview, is followed too.  The
refresh keeps the ring on the client it was on, or on the same position when that client has
gone, and drops a press in flight: the rectangles the press started on belong to the old grid.
The view is built fresh (the constructor is cheap, the nodes are new), and the compositor's
`COMPOSITOR-OVERVIEW` is replaced before the draw, so nothing can reach the old one.

**Evidence.**  Four tests, three new and one changed: a two-window frame's strip has two tabs,
the shown one marked and each carrying its title, and pressing the other tab makes that window
the frame's shown one and takes the overview away; a single window's title is drawn; a drag
makes the ghost visible at the entry's size and a release hides it; and the close box asks the
client to close, leaves the overview up while the client decides, and the overview follows the
window out when it leaves its group, with its picture gone.  Suite: 43 suites / 1345 tests
green; loads and purity green.

**Not in this slice.**  A strip that scrolls when a frame has more tabs than segments; a
picture in the ghost (see above); a title that is elided in the middle rather than at the end;
and an animation when a tile's contents change.  The refresh also takes fresh snapshots of
every window, which is the same cost a second opening pays and not a per-frame one.

## D207 -- A rule names a floating window's size, and the checker will not take a dead key

**What the line had left.**  The phase-6 Window management item reads "window rules that name
an output or a size, and `:reapply` for windows already on screen".  Two thirds were already
built: `:output` came with per-output region trees (D162) and is resolved against that
output's tree, and `:reapply` came with the reload work (D188), where applying a configuration
puts the windows a rule names where it says.  Only `:size` was missing, so that is the slice.

**A size needs `:float t`, and the checker says so.**  A tiled window's size is the
arrangement's: the layout divides the region and the frame takes its share, so a `:size` on a
tiled window is a key that can never do anything.  Accepting it would be worse than refusing
it, because the file would look like it said what the window's size is and the screen would
keep saying otherwise.  So a rule with `:size` and no `:float t` is a configuration error,
with the hint that says where a size belongs, and the two keys together are the honest way to
ask for a dialog that opens at a size.

**One parser for a size, and a name clash worth recording.**  `:size` takes the same two
forms `:mode` takes -- `"800x600"` or `(800 600)`, both numbers positive integers -- so the
parsing moved into `PARSE-SIZE-VALUE` and `:mode` calls it too, rather than the two growing
apart.  The first version was called `PARSE-SIZE`, which is also the name of the command
line's `--size` parser in `main.lisp`; `main.lisp` loads after `config.lisp`, so the CLI's
two-value parser silently replaced the checker's and the first test of the feature failed with
a list of one number.  The name is now `PARSE-SIZE-VALUE`, and the lesson is the one the tree
keeps relearning: a `DEFUN` in one file can quietly undo a helper in another, and only a real
run says which one is in the image.

**The placement is the floating frame's rectangle, because that is the state.**  D156 made a
floating frame's `RECT` its whole place and size, so `SIZE-FLOATING-WINDOW` walks the outputs,
regions and groups for the floating frame holding the client, keeps the position the cascade
gave it, sets the size, clamps the rectangle inside the region and applies the layout.  It is
called from `PLACE-NEW-WINDOW` after `ASSIGN-CLIENT` has made the frame, and from
`REAPPLY-WINDOW-RULES` after the rule has put an existing window where it belongs, so a
`(rule ... :reapply t)` that gains a size resizes the window it already has instead of only
applying to the next launch.  A client that is not floating, or has gone, answers NIL rather
than erroring, which is what keeps a rule harmless when its window closed.

**The docs were stale as well as incomplete.**  §5.6 still said `:reapply` "does not exist
yet (D157)" and the "What does not" list still claimed no `:reapply` and no size rule.  The
paragraph now describes `:reapply` as the exception to "a rule is about a new window", with
the region, group, layout, float and size a launch gets and the keyboard left alone, and the
list keeps only a rule that names a layer surface and a state file that remembers a tree.

**Evidence.**  Three new tests: the dialect takes both size forms, refuses a size without
`:float t` with the hint that explains why, and refuses a size that is not two positive
numbers; a rule with a size gives a new floating window that size instead of the client's
request; and a `:reapply` rule with a size resizes a window that is already floating.  Suite:
43 suites / 1348 tests green; loads and purity green.

**Not in this slice.**  A size for a tiled window (refused, above), so a rule cannot pin a
tile; a `:reapply` that turns a tiled window in the same group into a floating one, because
D156's "a client added to a group it is already in stays where it is" blocks the float before
the size could apply -- that is a change to how a move decides float, not to rules; and a
position beside the size (`:position` or a corner), which would be a second rectangle key and
is not what the line asked for.

---

## D208 -- A nested session draws at the parent output's scale

**What was wrong.** Two sessions side by side, Umbriel on the left and coppice nested on
the right, and coppice's text is blurry.  The parent runs at a fractional scale --
`scale = 1.5` in `~/.config/umbriel/config.toml` on a 3840x2160 panel -- and tells the
world so in `wl_output.scale: 2` (`wayland-info` against Umbriel).  The nested backend
never asked: `NESTED-SCALE` read the *inner* compositor's own scale, which coppice's
command line defaulted to 1, and nothing in the parent's `wl_output` was bound at all.
So the session drew a scale-1 buffer and Umbriel resampled it, which is exactly the
roadmap's unchecked line, "scale from the parent output".

**The fix is one number read once.**  `BIND-PARENT-GLOBALS` now binds the parent's
`wl_output` (version 3, which also carries the connector name) and keeps the last `scale`
event on the backend.  `ADOPT-PARENT-SCALE` runs after the first roundtrip -- the events
arrive with it -- and before `CREATE-BUFFERS`, and sets the inner compositor's scale from
it, so the output this session offers its clients, the buffers it hands the parent and
the scene it draws are one number again (`NESTED-SCALE`).  `START-NESTED`'s `:scale` now
defaults to NIL, meaning "the parent's"; a number still overrides it, and coppice's own
`--scale` still does too, because the CLI only passes one when a person said so.
Headless and VT sessions keep 1, and nothing else about them changed.

**Why an integer is the right answer even at 1.5.**  A nested output has one scale for
its clients, its buffers and its scene, and `wl_output.scale` is an integer, so the
parent reports the value it asks a client without `wp_fractional_scale_v1` to draw at:
2.  Taking it means the inner clients rasterize at density 2 and the parent downscales
2 -> 1.5, which is a supersampled frame: sharp text at the right apparent size, at four
times the buffer memory of scale 1.  The alternative -- a fractional inner scale -- would
need the inner output to carry 120ths and its clients to use viewporter, which is a
larger change than the blur was worth here.  `wp_fractional_scale_v1` on the *parent*
side, to read 180 rather than 2, is what a later slice would add if a 1.5-scale parent
ever reported something other than the ceiling.

**Evidence.**  Nested inside Umbriel, from the session's own log:

```
wayland-server [info] nested: the parent draws at scale 2, so this session does too
wayland-server [info] nested: the parent gave us 1264x1386
coppice: nested session on /run/user/1000/coppice-scale-test, 1264x1386, 9 workspaces
```

and `wayland-info` inside that session: `interface: 'wl_output', ... scale: 2`.  The
session stopped cleanly on SIGTERM (exit 0).  Suite: 43 suites / 1354 tests green.

**Not in this slice.**  Fractional scale from the parent (above); more than two buffers
and a merged reactor wait, which are the same roadmap line's other two clauses; and a
VT's scale, which comes from the mode the connector is programmed with and is already an
integer.

**Corrected by D213.**  The scale this entry adopts was never passed on to the parent
surface's `buffer_scale`, so the nested window was drawn at twice its size with quarter
damage: waybar clipped and cursor trails.  D213 also records a registry race this entry's
probe did not hit.

---

## D209 -- GTK never asks, so a decoration rule is the answer

**What was asked.**  A click on waybar opened pavucontrol, and the window wore two title
bars: the compositor's bar with "Volume Control" above GTK's own header bar, and dragging
by the client's own bar pulled the window out of the frame.  "Is client side decorations
on?  At the same time server side title bars?  If so there should be no CSD if titlebars
are enabled."

**What the protocol can and cannot do.**  It cannot make a toolkit drop its header bar.
`zxdg_toplevel_decoration_v1` is the *client* saying what it wants; the compositor can
answer something else, and a client that asked is required to draw what it was answered.
GTK3 3.24.52 in its client-side mode does not ask at all: it draws a header bar and never
binds the manager.  That is the whole finding, and it is one line of evidence:

```
# inside a headless coppice with the user's configuration
interface: 'zxdg_decoration_manager_v1', version: 1, name: 6     # wayland-info

# WAYLAND_DEBUG=client pavucontrol -- every mention of decoration
{Default Queue} wl_registry#2.global(6, "zxdg_decoration_manager_v1", 1)
```

The global is announced, the client sees it, and there is no `get_toplevel_decoration`
and no `set_mode` after it.  So `:bar :auto` has nothing to consult -- `CLIENT-PREFERS-
CLIENT-SIDE-DECORATION-P` answers NIL -- and the compositor falls back to the protocol's
default, which is server-side: border and bar around a window that already draws a
header bar.  The double title bar is not two settings switched on at once; it is one
setting with no answer to agree with.

**The decision: a rule, not a new mode.**  A window's chrome is already per-window --
`DECORATION-FOR-WINDOW` merges a rule's decoration keys over the session's -- so the
answer costs a line and can be added as clients are met:

```lisp
(rule :app-id "pavucontrol" :float t :bar :never)
```

The user's file now carries it, with the reason in a comment.  `:bar :never` keeps the
frame's border and gives the client the whole content rectangle, so the window looks like
what the toolkit drew.  The alternatives were considered and not taken: `(decoration ...
:bar :never)` for the whole session loses the tab strip, which is where a stacked frame's
tabs are clicked; `(decoration ... :client-side t)` only changes the answer given to
clients that ask, so it does nothing for GTK and breaks the terminals that expect
server-side frames; and a fourth `:bar` mode -- "bar only when the frame is a tab stack"
-- is the generic version of this rule, but it invents policy the user did not ask for,
and it still cannot give a single kitty window a title bar.  A per-app rule is the
smallest thing that fixes the window in front of the person.

**Evidence.**  `--check-config` accepts `(rule :app-id "pavucontrol" :bar :never)` (the
spelling is the flattened decoration keys, not a `:decoration` plist).  Suite green.

**Not in this slice.**  A way to ask GTK to stop drawing its header bar -- there is
none in the protocol; a bar mode that depends on the frame's tab count; and a
toolkit-agnostic detection of "this client draws its own chrome but does not negotiate",
which would be a guess about pixels rather than a statement about policy.

---

## D210 -- The drag modifier is a configuration section

**What was wrong.**  The gesture that moves a floating window, resizes it from an edge and
drags a region split's line was hardcoded to Super (`DRAG-MODIFIER-P`, Mod4), on the
reasoning that the built-in key map uses Alt and a pointer gesture should not share a
modifier with the keys that walk windows and groups.  That is right for a session on its
own, and wrong for this one: nested inside Umbriel, whose own bindings take Super before a
nested window ever sees it, no part of the gesture could be reached, and a person with a
mouse and no Super key lost it everywhere.

**The decision.**  `(drag :modifier :super|:alt|:ctrl)`, a session-wide section, with
Super when the file says nothing so the shipped behaviour does not change.  The keyword
is checked against the section's own table (`*DRAG-MODIFIERS*`: :super is Mod4, :alt is
Mod1, :ctrl is Control -- the same masks a binding may name), stored on the compositor as
one mask, and read by `DRAG-MODIFIER-P` for the press, the floating grab, the boundary
grab and the gesture cursor shape alike, so what the pointer shows and what the press does
cannot disagree.  `APPLY-DRAG` is the section's application, so a reload moves the gesture
without restarting the session, and the reload diffing treats it like every other
session-wide section: unchanged means not reapplied.

**Evidence.**  Two new tests in `wayland.test.config` (the section is kept, a name is
case-folded, an absent section leaves the gesture alone, :shift / a number / a duplicate
section are refused) and one in `wayland.test.coppice` (with `(drag :modifier :alt)` a
Super press starts no drag and an Alt press does, and the rectangle follows the pointer).
The user's file now says `(drag :modifier :alt)` beside the key map that already moved to
Alt.  Suite: 43 suites / 1354 tests green.

**Not in this slice.**  More than one modifier on the gesture (the mask is expressible,
the schema is not); a per-region gesture; and the plain left button on the compositor's
own chrome without any modifier, which is the other half of "moving a window with a
mouse" and is a policy about the bar, not about the modifier.

---

## D211 -- A tiled window refuses a client's move or resize request

**What was wrong.**  Dragging pavucontrol by GTK's header bar pulled the window out of its
frame: the client slid across the screen while the compositor's border and bar stayed
where the arrangement put them, and on release the layout pass snapped it back.  The
framework runs a client's `xdg_toplevel.move` as an interactive move grab on the window's
scene node (`srv:TOPLEVEL-MOVE-REQUESTED`), with no notion of tiling; coppice writes the
grab's result into the *frame's* rectangle only for a floating frame (`GRAB-ENDED` on a
`move-grab`), and a tiled client is restored by the next layout pass.  So the drag was
never going to be right for a tile: it moved the one thing the arrangement does not own.

**The decision: refuse it.**  A tiled window's rectangle is the layout's, so a move or
resize request on one starts no grab at all: `:around` methods on
`srv:toplevel-move-requested` and `srv:toplevel-resize-requested` for `cf-surface` check
`TILED-WINDOW-P` (the window has a frame, and it is not a floating one) and answer NIL
with a debug log line.  A client in no frame yet -- one being placed -- falls through to
the framework, as does every floating window, whose grab is unchanged: it moves, and the
release writes the rectangle into the frame.  The same applies to a resize from a client's
own invisible edge, which had the same shape of glitch and the same lack of an owner.

**Why not float it instead.**  Dragging a tiled window's own title bar could promote the
frame to floating and then move it, which is what a mouse-driven desktop usually does.
That is a policy change to how a window leaves the arrangement -- it would need a decision
of its own, a rule or command to say when a drag floats, and tests for the frame's tab
stack, its maximized state and its place when it comes back -- and it is not what the
person asked for: they asked for the window to stop leaving its frame.  The refusal is the
smaller, predictable answer; the promotion stays available as a later decision.

**Evidence.**  `a-client-move-request-of-a-tiled-window-is-refused` and
`a-client-resize-request-of-a-tiled-window-is-refused` replace the test that used to
assert the old behaviour ("a tiled client may ask to move as well ... the pass puts it
back"); the two floating-window tests still assert the grab and the rectangle.  Suite:
43 suites / 1354 tests green.

**Not in this slice.**  Float-on-drag (above); a key that floats the focused window, which
would be the other way to get out of the arrangement (maximize and minimize have keys,
float does not); and the same refusal for a client that asks while its frame is maximized,
where the rectangle is the frame's area but the state is neither tiled nor floating in the
file's vocabulary.

---

## D212 -- A program this session starts inherits the environment its file names

**What a person asked for.**  "There are still some applications that still use Xwindows by
default, but using environment variables can be told to launch in wayland.  Can you also add
this feature and include in both config files."  Firefox wants `MOZ_ENABLE_WAYLAND=1`, GTK
wants `GDK_BACKEND=wayland`, Qt wants `QT_QPA_PLATFORM`, SDL wants `SDL_VIDEODRIVER`, and a
session with no Xwayland is a session where the wrong default is not a slower program but a
program that cannot start.  The dialect had no way to say any of that: `env` was one of the
four sections the configuration never had (`device`, `startup`, `env`, `control`), and a
binding's `spawn` passed only `WAYLAND_DISPLAY` and `XDG_RUNTIME_DIR`.

**The section is a list of pairs, and the values are the session's.**  `(env NAME VALUE
NAME VALUE ...)` is read by `CHECK-ENV-PAIRS` rather than by the schema's positional
machinery, because the count is not fixed: a name is letters, digits and underscores not
starting with a digit, each name appears once, and a value is any string (an empty one
included).  An odd count, a name that is not a name, a number for a value, a repeated name
and a second `(env ...)` are all configuration errors with the file and line, so a typo
costs a refused start rather than a variable that silently never arrives.  The pairs live
on the compositor (`COMPOSITOR-ENVIRONMENT`) and are applied by `APPLY-ENVIRONMENT`, with
the reload diffing every other session-wide section gets.

**Where they appear is deliberate: in a child, not in this image.**  `SPAWN` and the lock
launcher build the child's command as `/usr/bin/env NAME=VALUE ... program args`, so the
variables land in the program the session starts and in everything *it* starts -- a bar
spawned at startup hands them to the pavucontrol a click launches -- while `coppice`'s own
environment is untouched.  The session's `WAYLAND_DISPLAY` and `XDG_RUNTIME_DIR` are
appended last, so a file that names `WAYLAND_DISPLAY` by mistake still gets a child that
connects to this session.  Writing the variables with `setenv` was the alternative and was
rejected: it would rewrite the image's environment (and therefore every later child and any
REPL the session is inspected from) to describe programs that are not the compositor, and
it is not testable without forking a real program.

**One refactor fell out of the warning column.**  `SPAWN` reads the environment through
`CURRENT-SPAWN-ENVIRONMENT`, a no-argument query, instead of `(and *compositor*
(spawn-environment *compositor*))`.  The first version produced a cold-build warning --
"undefined variable: COPPICE::*COMPOSITOR*" attributed to `spawn.lisp`, with the variable
provably `:SPECIAL` in the same compilation unit -- and the query form removed it and reads
better: `spawn` asks what this session's words are, and does not carry the dynamic variable
into a `let` initializer to ask.  `git worktree` at the previous commit builds clean, so the
comparison was made rather than assumed.

**Evidence.**  `an-env-section-is-checked-and-kept` and
`an-env-section-must-be-name-value-pairs` in `wayland.test.config`; in
`wayland.test.init`, `a-spawned-program-is-told-to-speak-wayland` records what `spawn`
hands the launcher with `*spawner*` replaced and checks the pairs are there beside
`WAYLAND_DISPLAY=`, and that `(uiop:getenv "COPPICE_TEST_TOOLKIT")` is still NIL in the
image afterwards.  The shipped file and the user's copy both carry the six-variable block
and `--check-config` reads 83 and 85 sections respectively.  Suite: 43 suites / 1357 tests
green.

**Not in this slice.**  A `startup` section (a startup program is still an `add-hook`), a
variable for the compositor's own image, per-rule or per-program environments, and
unsetting a variable a parent already set -- `/usr/bin/env` can add and override, and a
`NAME` with no `=VALUE` would be the spelling for "remove", which nothing has needed.

---

## D213 -- The adopted scale also has to be told to the parent, and every global needs a roundtrip

**What broke.**  Two screenshots after D208 landed: waybar drawn at twice its size and
clipped off the right edge of the nested window, and cursor trails left across a black
window.  Both in the nested session, both regressions, and both from one omission.

**The omission.**  `CREATE-PARENT-SURFACE` called `wl_surface.set_buffer_scale` from
`NESTED-SCALE` -- the *inner compositor's* scale -- and it is called before
`ADOPT-PARENT-SCALE` runs, when that number is still 1.  So the session then made buffers
twice the size of its layout (scale 2) and handed them to a parent surface that still said
`buffer_scale = 1`: the parent drew 2x pixels 1:1, which enlarges every window, every bar
and every glyph by two and clips them at the configured size.  The trails are the same
fact in the damage path: the presenter divides a frame's damage by the session's scale to
get `wl_surface.damage` coordinates, and a surface whose `buffer_scale` is 1 has no
division to do -- so the parent repainted a quarter of what changed and the rest of each
cursor image stayed on screen.  In a headless session at scale 2 nothing was wrong, because
there the scale is known before the surface exists; only the nested *adoption* path was
broken, which is why D208's own probe (a screenshot of a plain scale-2 session, and
`wayland-info` inside the nested one) did not show it.

**The fix.**  `SYNC-PARENT-BUFFER-SCALE` is now a function of its own, called by
`CREATE-PARENT-SURFACE` and again by `ADOPT-PARENT-SCALE` after the scale is set and before
`CREATE-BUFFERS` makes the buffers that size.  It is idempotent -- `buffer_scale` is a
property of the surface, applied on the next commit -- so calling it twice costs nothing
and neither order is special.

**A latent bug found on the way.**  With a *coppice* session as the parent, the nested one
did not adopt at all: `BIND-PARENT-GLOBALS` scanned the registry globals after waiting only
for `wl_compositor` and `wl_shm`, so a parent that announced those first left `wl_output`
(and `wl_seat`, and `xdg_wm_base`) out of the list.  For Umbriel the order happened to suit;
for coppice it did not, and the nested session silently ran at scale 1 with no input
devices.  A roundtrip after the registry request, before the binds are chosen, makes the
list complete: the parent answers every `global` before the sync's `done`.

**Evidence.**  Nested inside a headless coppice at scale 2 (`--size 1600x900 --scale 2`) on
2026-12-08: the inner logs

```
wayland-server [info] nested: the parent draws at scale 2, so this session does too
coppice: nested session on /tmp/…/coppice-inner, 1280x800, 9 workspaces
```

and a `wlr-screencopy` capture of the parent shows the nested waybar at its intended size --
the full module strip ("0% … Verizon_X93QCV (63%) … Caps Num 20:50") inside the window,
crisp, where the broken run had ten enormous glyphs running off the edge.  With a coppice
parent the same capture is the evidence for the roundtrip: before it, no adoption line and
no input.  Suite: 43 suites / 1357 tests green; cold build clean.

**Not fixed here, and worth saying.**  A nested session still adopts only the integer the
parent reports (2 for a 1.5-scale output, D208), so the parent downsamples; exact fractional
scaling inside a nested session needs the inner output to carry 120ths and its clients to
use viewporter, which is the item D208 left open.  And the two regressions existed only in
the nested adoption path -- a VT session's scale is chosen by `--scale`, which is why the
4K walks never saw them.

---

## D214 -- A new window is placed inside its chrome, not over it

**What broke.**  Launch a terminal: it has the active border and rounded corners.  Launch a
second: the first turns inactive as it should, and the second has **no border and square
corners** -- and it stayed that way.  Both windows drew their own header bar (kitty
negotiates client-side decorations), so what was missing was the compositor's border, not
the bar.

**Why.**  The border and the bar are the client's *inset*: `apply-workspace-layout` asks
`FRAME-DRAWING-DECORATION` for the content rectangle before placing the client.  A frame
created by `WORKSPACE-ADD-WINDOW` starts with no decoration -- the `frame` class's
`decoration` slot initialises to NIL -- and `FRAME-DRAWING-DECORATION` falls back to
`+plain-decoration+` (no border, no radius, no bar) until something resolves it.  What
resolves it is `SYNC-DECORATIONS`, and `APPLY-LAYOUT` runs the layout **first** and the
decorations after:

```
(dolist (output ...) (dolist (region ...) (region-apply-layout region)))
(sync-decorations compositor)
```

So the new client was given the whole frame rectangle, the chrome nodes were drawn
afterwards *around* it, and the client -- painted over them -- covered the border.  The
window was geometrically inside a frame that had a border; the border was simply hidden
under it.  Nothing repaired it later, because `SYNC-DECORATIONS` had already set the
frame's decoration and every later layout used it: the damage was done in the one pass
where the two disagreed.  That is also why the *first* window looked right: the second
window's map ran a layout for the whole screen, which re-placed the first window with its
decoration now resolved.  Each window heals the previous one, and the newest one is always
broken -- which is exactly the screenshot.

**The fix.**  `ASSIGN-CLIENT` resolves the decoration of the frame the client landed in
before the layout at the end of the same call:

```lisp
(let ((landed (workspace-frame-of group client)))
  (when landed
    (setf (frame-decoration landed) (decoration-for-window client compositor))))
```

`SYNC-DECORATIONS` sets the same value again a moment later, so the two cannot disagree;
doing it here is what makes the *first* pass right.  A rule's overrides come with it,
because `DECORATION-FOR-WINDOW` is the same function the sync uses.

**Evidence.** `a-new-window-is-placed-inside-its-chrome-at-once` in
`wayland.test.coppice`: with a two-pixel border and no bar, a fake window's frame answers
`:bar :never` and border 2 *before any explicit layout*, and the client's node sits at
(2, 2) rather than (0, 0).  Live, in a headless session at 1000x600 with the shipped
configuration and two `kitty` clients spawned through the eval channel: the second window
now wears the active blue border with its rounded corner, where it previously had none and
the first had already turned inactive.  Suite: 43 suites / 1358 tests green.

**Not in this slice.**  Empty frames (a slot a user split but has not launched into) still
get their decoration from the sync pass rather than at creation; nothing covers their
chrome so nothing is hidden, but a frame drawn between the two passes would be plain.  Nor
is the ordering of layout-then-chrome changed: the layout genuinely needs the decoration
first, and both places now resolve it, which is cheaper than reversing two passes that
depend on each other.

---

## D215 -- The chrome is redrawn where a press and a hover change the focus

**What was wrong.**  Clicking a window that did not have the keyboard focused it, and its
border kept the inactive colour; it became blue only when something else happened to lay
the screen out.  The keyboard path was fine -- `focus-window` is a command, and every
command path in coppice ends in `APPLY-LAYOUT`, whose last step is `SYNC-DECORATIONS`.
The pointer path is not a command: the framework's click-to-focus lives in
`CF:ON-POINTER-BUTTON`'s default method, which calls `focus-surface` and sends the button,
and nothing on that path asks coppice to redraw anything.  The same was true of the
hover path -- follow-the-mouse calls `focus-surface` from `pointer.lisp` -- so a window
focused by resting the pointer over it kept the colour of the window before it.

**The fix.**  `SYNC-DECORATIONS` is called where the focus can move without a command:

- `CF:ON-POINTER-BUTTON`'s cleanup, on every press (the same `prog1` that already restores
  the cursor shape on release).  A press the compositor took for a drag changes no focus
  and costs one walk over the frames; a press that reaches the framework focuses the window
  under the pointer and the chrome follows.
- `focus-under-pointer`'s follow-the-mouse step, after `focus-surface`.

Both are coppice's own code, so no advice is involved and a session with no configuration
behaves the same.  `SYNC-DECORATIONS` resolves the active colour from
`(first (compositor-focus-stack))`, which `focus-surface` has already updated by the time
either caller returns.

**Why not the advice seam.**  `coppice/src/init.lisp` already advises `cf:focus-surface`
to run the user's `*focus-changed-hook*`, and putting the redraw there would have covered
every path at once.  It is installed by the configuration machinery, so a session started
with `:config-path nil` -- every unit test, and any future bare session -- would not have
it, and the fix would be invisible exactly where it is regression-tested.  The two
explicit calls are where coppice's own focus changes happen; a third party calling
`cf:focus-surface` from a plugin is the case the hook exists for.

**Evidence.**  `clicking-a-window-colours-its-border-active` in `wayland.test.coppice`:
two windows, red active and blue inactive borders; the last-mapped window starts active,
a press on the other moves both colours, and the test reads the *rendered* pixels rather
than the decoration values.  Live, headless at 1000x600 with two `kitty` clients and the
shipped configuration, clicking at (100,100) through the eval channel swapped the colours
exactly:

```
row 300          active (#4c7899)          inactive (#2f343f)
before click     x = 601, 602, 990, 991    x = 8, 9, 591, 592
after click      x = 8, 9, 591, 592        x = 601, 602, 990, 991
```

The test's own first attempt failed for a reason worth recording: the pointer starts at
(0,0) and its picture is drawn over the frame's top-left corner, so a pixel read there is
the cursor's outline, not the border.  The existing colour test had moved the pointer away
before rendering and I had not; the new test now parks the pointer first and says why.

**Not in this slice.**  A focus change made by a plugin or a third party outside these
paths still waits for the next layout; giving `cf:focus-surface` a generic seam for it is
a framework change, not a coppice one.  And a press that lands on a *layer surface* now
redraws the chrome with no window focused -- correct, since the keys really did leave the
windows, but it is the first time a bar click recolours every frame.  Suite: 43 suites / 1359 tests
green.

---

## D216 -- Hiding a frame's chrome is a drawing, so it is recorded

**What was wrong.**  A workspace nobody had launched anything in showed a frame with a
title bar, at the geometry of a frame on another workspace, wearing that frame's active
colours and its client's title -- and the user was right that it was a copy of the frame
on the other workspace.  It was that frame's own scene nodes.

`CF:ON-SURFACE-COMMIT` redraws the bar of the frame the committing client is in, because
a title or an application id arrives with a commit and the bar is what says it.  The
redraw is `RESYNC-FRAME-DECORATION`, which repeats `SYNC-FRAME-DECORATION` with the
rectangle, the focus and the visibility the *last drawing* used -- the node record's RECT,
ACTIVE and VISIBLE slots.  `HIDE-FRAME-DECORATION` turned the nodes' own visibility off
and left those slots alone, so VISIBLE still said true from before the group was hidden.
A terminal renames itself with every prompt, so a commit from a window in a hidden group
was a matter of seconds: the record was read back as "visible", and the hidden frame's
background, border and old title were drawn again, over whatever the shown group had on
screen.  Nothing told them to go away until the next `SYNC-DECORATIONS` -- a workspace
switch, a layout change -- hidden them again, which is why the ghost came and went.

The geometry of the ghost is ws1's master frame to the pixel, its colours are the active
ones it had while it held the keyboard, and it was drawn *over* the empty group's frame
because a frame with no client inserts its block at the bottom of the stack.

**The fix.**  `HIDE-FRAME-DECORATION` records `(setf (frame-decoration-nodes-visible
nodes) nil)` as well as hiding the nodes.  VISIBLE is documented as "the values the last
drawing used", and a hidden block is not on the screen, so the record was simply wrong;
with it right, `RESYNC-FRAME-DECORATION` still updates the title nodes (cheap, and the
text is right when the group comes back) with `:visible nil`, which draws nothing.

The same slot is what `FRAME-TAB-AT` answers from, so hidden frames' tabs also stopped
being pressable, which they had been: a click on a tab of a group nobody is looking at
would have rotated it.

**Why not guard the commit instead.**  `CF:ON-SURFACE-COMMIT` could skip the resync when
the client is not displayed, and that would be a second rule beside the first: two places
deciding whether chrome is on screen.  The record is the one answer, and it is now kept
truthful.

**Evidence.**  `a-commit-in-a-hidden-group-does-not-bring-its-chrome-back` in
`wayland.test.coppice`: a window on group 1 behind a green active border and a bar,
`SWITCH-WORKSPACE "2"`, then a title change and `CF:ON-SURFACE-COMMIT` on the group-1
window.  Before the fix the rendered pixel at (0,0) was the hidden frame's active border
and the hidden frame's background covered the shown group's; after it, both are the
shown group's inactive colours, and switching back still draws group 1's own chrome with
the title the client last committed.  Suite: 43 suites / 1361 tests green.

---

## D217 -- A frame's chrome is positioned after the block is placed, not before

**What was wrong.**  The first time a frame's decoration was ever drawn, its background
and its border were put at the output's origin.  `SYNC-FRAME-DECORATION` wrote both
rectangles and *then* called `PLACE-DECORATION-NODES`, which exists to put the block
beneath the frame's shown client -- and a placement moves its nodes, to the anchor, which
for a frame with no client is (0, 0) at the bottom of the stack.  So the two shapes kept
the size they had been given and lost the position: an empty group shown for the first
time drew its frame's background and border at the top-left corner of the screen, one
size too big for the corner, until the next layout moved them.  The function's own
comment says "the block has to be placed before anything is positioned"; the code did the
opposite.

**The fix.**  The order is what the comment says.  The tab text nodes are created first
(placement moves them), then the block is placed, and only then are the background, the
border, the tabs, the accent and the title positioned.  A frame that is drawn again, the
common case, creates nothing and skips the placement, so nothing changes for it.

**Evidence.**  `a-group-drawn-for-the-first-time-puts-its-frame-at-the-margin` in
`wayland.test.coppice`: a session with `(gaps :width 8 :margin 12)`, a four-pixel border
and an empty group 2 that has never been on screen; after the switch, the border's pixel
is at x = 12 and nothing of the frame is at the output's origin.  Live, the same
empty-workspace drawing shows the frame at (8, 8, 1879, 2061) in the scene's draw list
instead of (0, 0, 1879, 2061).  Suite: 43 suites / 1361 tests green.

---

## D218 -- A session starts on its first group; --restore-workspace asks for the last one

**What was wrong.**  A restarted session came up showing the group the previous one had
been on, because D138 restored what the state file said before anything else happened.
That was the point of the file, and it is still the right answer for a desktop that is
rebooted -- but it is the wrong answer for the common case of starting a session to see
what the last change did.  Restarting to look at a fix therefore started on whatever
group the previous, unrelated debugging session ended on: the first three terminals then
landed in that group, and "go to group 1" looked as if it had done nothing because the
user was already past it.  The state file is a memory of where a *person* was; a new
session's place is its first group unless somebody says otherwise.

**The fix.**  `INITIALIZE-COPPICE` takes `RESTORE-WORKSPACE`, default NIL, and consults
the state file only when it is true; `MAKE-COPPICE` and `START` pass it through, and the
command line has `--restore-workspace` for the session that wants the old behaviour --
the one a launcher on a VT can ask for, and the one to leave out while developing.
`RESTORE-STATE` itself is unchanged: it still does what it says when it is called, so a
test or a plugin can ask for the remembered group at any time.

The file is still written on every switch and on the way out.  Remembering and restoring
are now two separate decisions, which is what makes the opt-in usable: a session that
starts on group 1 still records where its person went, so the next `--restore-workspace`
finds it.

**Why not a configuration section.**  The restore happens while the compositor is being
built, before `APPLY-CONFIG` and before any hook, which is why the flag is a command-line
option rather than a section: a file that wants to start somewhere specific does it with
a `*startup-hook*` -- the code that runs after the sections are in force -- and the
default needs no configuration at all.

**Evidence.**  `a-new-session-starts-on-the-first-workspace` and
`a-new-session-shows-the-workspace-it-remembers-when-asked` in `wayland.test.coppice`:
the same state file recording `("output-1" "3")`, made by two `MAKE-COPPICE` calls that
differ only in `:restore-workspace`.  `the-command-line-asks-for-the-remembered-workspace`
pins the flag's spelling.  `coppice.sh --check-config` still accepts a user file with the
startup hook that pins group 1, and a headless session started against a state file
saying `"2"` now shows group 1 while writing `"1"` back when the hook switches.  Suite:
43 suites / 1363 tests green.

---

## D219 -- Text the eval channel cannot read is an answer, not the end of the session

**What was wrong.**  The control surface (D200, D201) reported a condition from a form as
a value: `;;; error: ...`, one line, the session untouched.  That held for a form that
*evaluated* badly and for one that ran past its deadline.  It did not hold for a form that
could not be *read*: `(list no-such-package:thing)` -- what a typo in a bar's script looks
like -- closed the compositor instead of answering.

`EXTRACT-FORMS` answers the leftover text with `NIL` when the reader refuses what arrived
(it drops the rest of the buffer, because half a sentence is not worth reading).
`DRAIN-FORMS` copied that leftover back into the connection's buffer with
`(loop for character across leftover ...)`, and `ACROSS` on NIL is a type error -- "The
value NIL is not of type VECTOR when binding #:V0" -- signalled *before* the `(when
condition ...)` that would have written the reader's complaint.  The error then left the
drain, the posted command, and the reactor cycle, and reached the top of the session.

Found while probing a rendering question through a session's eval socket: three forms that
named `cf.scene:node-size` -- a symbol that package does not have -- killed three throwaway
sessions with the message above, and the backtrace of the third named `DRAIN-FORMS` as the
frame that signalled.

**The fix.**  `EXTRACT-FORMS` now answers the empty string instead of `NIL` when the
reader refuses, so its three answers have one type each: a list of forms, a string of
leftover text, and a condition or NIL.  `DRAIN-FORMS` guards the copy as well, because a
caller that hands it nothing must not take the session with it.  The reader's condition is
now written to the client as an answer, which is what the code below it always said it did.

**Evidence.**  `text-that-cannot-be-read-does-not-close-the-session` in
`wayland.test.eval-channel`: `(list no-such-package:thing)` answers with `;;; error:
Package NO-SUCH-PACKAGE does not exist.` and `(+ 40 2)` after it answers 42.  Without the
fix the same test raises out of the drain, which is the crash.  Suite: 43 suites / 1364
tests green.

**Not in this slice.**  Nothing else about the channel changed: the read-only guard, the
deadline, the 0600 socket and the peer check are the ones D201 shipped.  The lesson worth
keeping: **a guarded path is only guarded where the guard starts** -- the error handling in
`drain-forms` began after the line that could not fail safely.

---

## D220 -- A frame that could not be drawn keeps the clients' damage

**What was wrong.**  Dragging the pointer quickly down a GTK menu left a trail of blue
rectangles where the highlighted row had been: 32x32 patches (the pointer's footprint at
scale 2) and one whole row highlight, each holding the row's *old* pixels.  The trail was
in coppice's own framebuffer -- `scripts/screenshot.sh` pointed at the session showed it,
while a capture of what the parent compositor displayed did not -- and a frame that had
drawn it differed from a full repaint by 28,024 pixels.  So the compositor had painted
something it later believed was painted, and nothing ever repaired it.

A nested session is given one buffer by its parent and waits for the parent's frame
callback before it may draw into it again (the one-frame-in-flight rule).  A frame
attempted during that wait cannot be prepared at all: `RENDER-OUTPUT-FRAME` answers NIL
and paints nothing.  `RENDER-FRAME` consumed the clients' damage for *every* output after
the draw loop regardless, and it consumed the list belonging to the frame that was last
*drawn* -- whose items carry the *same surfaces* that hold the damage which just arrived.
So a client that committed during the wait had its repaint thrown away: the frame it
belonged to was never drawn, no later frame knew about it, and the surface's buffer kept
the new pixels while the screen kept the old ones.  The dirty flag was cleared the same
way, so nothing re-armed a frame either.

That is why the trail needs a *fast* pointer: slow motion commits rarely, and a commit
that lands between two frames finds a free buffer.  Fast motion commits continuously, so
a third of them land in the wait -- 281 of the 575 frame attempts in the session this was
found in painted nothing -- and each one lost its damage.  It is also why injecting the
same motions through `CF:INJECT-POINTER-MOTION` never reproduced it: one injected motion
is one cycle, one frame request, and the buffer is free by then.

**The fix.**  `RENDER-FRAME` collects the outputs that actually drew.  Their damage is
consumed, and only theirs; if none drew, nothing is consumed and the compositor stays
dirty, so the frame the parent's callback releases is the one that paints it.  The
per-output loop was already the rule for a different reason (D192: a surface spanning two
screens is painted on both before its damage is paid, and one output that cannot draw must
not clear what the other still owes); the case of *no* output drawing was the hole.

`SCENE-CONSUME-DAMAGE`'s docstring has said since it was written that "a frame that could
not be drawn (no buffer from the parent yet) must keep its damage for the frame that can".
The call site did not honour it.

**Evidence.**  `a-frame-that-could-not-be-drawn-keeps-the-clients-damage` in
`wayland.test.render`: a mapped surface with a real shm buffer, a frame preparer that
refuses one frame the way a nested backend does, then the same surface's damage read back.
Without the fix it answers NIL and the compositor is not dirty -- the client's repaint is
gone; with it, the damage is still there and the next frame clears it after painting.  The
test needs a CF-SURFACE rather than a bare one: the protocol layer's default method for
`SURFACE-DAMAGE-SINCE-FRAME` stores nothing, which is how the first version of this test
came out green for the wrong reason.  Suite: 43 suites / 1365 tests green.

**Not in this slice.**  Nothing about the damage arithmetic itself changed: the draw list
diff, the opaque culling, the nested buffer-slot debt (D49) and the VT repairer are as they
were.  What changed is when a client's damage counts as paid.  The lesson: **damage is
paid by a frame that drew, not by a frame that was attempted.**

---

## D221 -- A scale that changes after the session was made reaches the scene

**What was wrong.**  A nested session is born at scale 1 and adopts its parent's density
after its first roundtrip (`ADOPT-PARENT-SCALE`, in the nested backend's uncommitted
scale work): `(setf (COMPOSITOR-SCALE ...) 2)`.  That setter wrote
`(OUTPUT-SCALE (compositor-primary-output ...))` and nothing else, and the *scene* keeps
its own copy of the same number -- the one every caller that does not pass `:scale`
explicitly converts layout coordinates into device pixels with.  So the session's output
said 2 and its scene said 1.  The frame loop passes `:scale (output-scale output)` for
every draw list, which is why the picture was right and the bug stayed invisible; but
everything that falls back to `SCENE-SCALE` -- the background region when it is asked for
the whole scene instead of one output's rectangle, `SNAPSHOT-SURFACE`'s copy of a window,
the switcher's thumbnails, a hit test -- converted at the wrong density.  Found by
reading the state of the session the previous decision was diagnosed in: `:OUTPUT (1264
1386 2) :SCENE-SCALE 1 :TARGET (2528 2772)`.

**The fix.**  Two changes, one rule: the scene's scale *is* the primary output's scale.

- `SET-OUTPUT-SCALE` sets the scene's scale when the output it changes is the primary
  one.  That is the function that means "this screen's density changed", and it already
  forgets the frame history and rebuilds a target the framework owns, because a buffer
  painted at one density cannot be partly repainted at another; the scene's number
  belongs in that list.
- `(SETF COMPOSITOR-SCALE)` calls `SET-OUTPUT-SCALE` instead of poking the slot, so the
  adoption path gets all of it -- the scene's number, the target, the wl_output event and
  the full repaint -- and cannot diverge again.  It returns the value, as a setter should.

**Evidence.**  `a-scale-that-changes-after-the-session-was-made-reaches-the-scene` in
`wayland.test.render`: a compositor made at scale 1, `(setf (CF:COMPOSITOR-SCALE c) 2)`,
then the output's layout width (unchanged), its device width (doubled), the scene's scale
(2), and a rectangle at layout (10,10) whose first device pixel is (20,20).  Without the
fix the scene's assertion is the one that fails -- the pixel assertion passes either way,
which is exactly why the bug went unnoticed.  End to end on this machine: a nested session
inside a scale-2 parent now reports `output scale 2, scene scale 2, target 2528x2772,
output 1264x1386`; before the fix the same log line said 1.  Suite: 43 suites / 1366
tests green.

**Not in this slice.**  A *second* screen at a different density still has no scale of its
own in the scene: one scene carries one number and each output's draw is given its own
`SCALE`, so a split-density desktop works for drawing and not for a caller that asks the
scene.  Giving the scene a scale per output is a bigger change than this bug; it is
recorded here as the shape the next one would take.  The lesson: **a number that exists
twice has to be changed in one place.**

## D222 -- The configuration is setters, and loading is applying

**What changed.**  `init.lisp` had already become Lisp (D141), but the configuration
around it was still a small declarative system: the section macros recorded their forms,
a checker validated the forms against a schema, and a `CONFIG` object was built and
applied in one step.  The schema was removed in the previous slice; this one removes the
rest of the scaffolding, because once the file is ordinary Lisp there is nothing left for
a configuration object to describe.

The file now changes the running compositor as each form runs.  Each component has an
ordinary setter, and the setter lives in the file that owns the component:

| Component | Setter | File |
|---|---|---|
| default and per-group layouts, spacing | `set-default-layout`, `set-workspace-layout`, `set-gaps` | `layout.lisp` |
| regions, splits, a group's layout | `define-region`, `split`, `define-split`, `set-group-layout` | `region.lisp` |
| output mode and scale, window rules, layer rules | `configure-output`, `add-window-rule`, `add-layer-rule` | `compositor.lisp` |
| chrome | `set-decoration` | `decoration.lisp` |
| pointer picture and pointer settings | `set-cursor`, `set-pointer` | `cursor.lisp`, `pointer.lisp` |
| drag modifier | `set-drag-modifier` | `drag.lisp` |
| environment of started programs | `set-environment-variables` | `spawn.lisp` |
| idle policy | `set-idle-policy` | `lock.lisp` |
| keyboard | `set-keyboard` | `session.lisp` |
| key bindings | `define-key` | `config.lisp` |

`DEFINE-KEY` is the one macro, because its body is code that must run when the key is
pressed.  A binding goes into the compositor's key table immediately, and the pair is
remembered so the next load can remove exactly what this one added.

**What was removed.**

- `defclass config`, all its slots and accessors, and the `config-binding` structure.
- `make-config`, `finish-config` and `apply-config`.  There is no second representation
  to finish or apply: a setter changes the output, the region tree, the key table or the
  compositor slot it names.
- `current-config`, replaced by the compositor's `config-file` slot and the exported
  `compositor-config-file` reader.
- `*command-functions*`, `*user-commands*`, `register-command`, `define-command`,
  `commands`, `command-entry` and the registry that kept them.  A command is an ordinary
  function; a binding calls it directly and the function's lambda list is the only check.
  The eval channel's read-only mode now refuses definition, assignment and load heads
  only, because there is no registry to ask which function mutates.
- The schema-specific tests, and the `config-schema`/`parse-config`/`check-config-forms`
  entry points they used.

**What a load does.**  `BEGIN-CONFIGURATION` removes the previous file's keys, rules,
layer rules, templates and session settings and puts the layouts back to the built-in
default; it does not touch a region tree or move a client.  Then `load` evaluates the
file in `COPPICE-USER`, with `*compositor*` bound to the session.  A form that signals
stops there: the forms before it have already changed the session, exactly as at a REPL;
the loader reports the condition with the file and the session keeps running.  There is no
rollback, because there is no prior configuration object to restore.

At startup the session is created first and the file loaded into it, because the setters
need an output and a compositor.  A named file that fails tears the new session down.

`--check-config` evaluates the file against a throwaway headless compositor and closes it
afterwards; that is the only honest check once a setter changes a session.

**Why.**  The configuration object was a description that duplicated state already on the
compositor: the layouts were on groups, the rules on the compositor, the keys in the key
table, the decoration in a slot.  Building the description, validating it and then copying
it into the real objects was three steps where one would do, and the copy step needed
`finish-config` for regions and `apply-config` for everything else.  Loading code is
applying it; the Emacs model this project already chose (D141) does not have an apply
phase either.

**Evidence.**  `wayland.test.config` is rewritten around direct setters: a file defines a
function and a loop, loads into a headless compositor, and the test reads the key table,
the group layouts, the region tree, the decoration, the rules and the session settings
from the compositor.  `wayland.test.init` covers loading, reload, a failing load,
`--check-config`, hooks, advice, plugins and the shipped configuration's key map.
`wayland.test.coppice` covers the setters' effects on placement, gaps, output size and
hotplug.  Suite: 43 suites / 1264 tests green.

**Not in this slice.**  An old `init.lisp` is not translated: the section names are gone
rather than aliased, and `define-command` is gone too, so a file written for the dialect
fails with an undefined function and is edited once.  A failed load can leave a partial
configuration in force; the session reports it and keeps running rather than rolling back.

## D223 -- A window is placed by its window geometry, not by its buffer

**What changed.**  A client's scene node draws its buffer, and a client with client-side
decorations puts a shadow outside the window it declares with
`xdg_surface.set_window_geometry`.  Placement had ignored the difference: `place-window`
put the buffer's top-left at the frame's content origin, so the window the person sees was
drawn one shadow down and to the right of its slot and spilled past the frame's border on
the far sides.  pavucontrol's geometry is `(14 12 524 399)` inside a 552x428 buffer, which
is exactly the shift the volume-control window showed.

**Decision.**

1. **A slot is a window-geometry rectangle.**  `PLACE-CLIENT-NODE` subtracts the
   surface's geometry offset before moving the node, and `PLACE-WINDOW` is built on it, so
   every layout, maximize, overview and region path inherits the rule.  A surface that set
   no geometry -- undecorated, or not committed yet -- is its own buffer and keeps the
   old arithmetic.  The configure size is unchanged: an `xdg_toplevel.configure` already
   means a window-geometry size, so the client is asked for the content rectangle either
   way.
2. **A frame remembers where it put its content.**  `FRAME-CONTENT-ORIGIN` is set by the
   layout.  A client may declare a different geometry after it mapped (GTK allocates its
   shadow a commit late, and a state change can drop it), so `ON-SURFACE-COMMIT` puts the
   node back at that origin with the offset the client has now.  A grab owns the node's
   position while it runs and places by the geometry as it is, so a commit during a drag
   is left to the grab.
3. **Writing a drag back into the model speaks both spaces.**  A client-requested move or
   resize of a floating window ends with the frame's rectangle recovered from the node's
   window geometry plus the frame's own border and bar (`FRAME-CONTENT-INSETS`, the one
   statement of the chrome/content division that `FRAME-CONTENT-RECT` already subtracted).
   Previously the node position was written down as the rectangle, which counted neither
   the shadow nor the chrome, so a decorated floating window jumped by the decoration when
   dragged by its own title bar.

**Why.**  The framework already treats the node as the buffer's origin -- `node-geometry`
is the window's box inside it, and the grab and clamp arithmetic say so -- but placement
never asked.  It is the same distinction D42/D43 settled for dragging and clamping,
applied to where a window goes.  The result is that a CSD client's shadow is drawn where
the client drew it and the visible window fills the slot the layout gave it.

**Evidence.**  `wayland.test.coppice` gained three cases: a tiled window with a declared
geometry is placed by it; a decorated floating window dragged by its own title bar comes
back to the rectangle the pointer made; a client that changes its geometry is put back at
the frame's content origin.  A headless session with real pavucontrol places its node at
`(-12 46)` for a content origin of `(2 58)` and a geometry offset of `(14 12)`, and the
524x399 window exactly fills the 524x399 content rectangle.  Suite: 43 suites / 1267
tests green.

## D224 -- A frame's border is over its client, and a client's shadow is clipped

**What changed.**  D223 placed each client by its window geometry, and the window then
filled its frame's content rectangle -- but the client's *buffer* is larger than its
window: a client-side decoration paints a shadow around the window it declared.  With
the buffer drawn whole, the shadow covered the frame's border (so the window looked a
pixel or two too large and the border looked eaten), and it spilled outside the frame
onto the gap and the neighbouring window.  The frame's border was also drawn *beneath*
its client, so the client's square bottom corners sat over the border's rounded ones:
the content rectangle is square, the border ring is not.

**Decision.**

1. **A buffer node draws a part of its buffer.**  `BUFFER-NODE-CLIP` is a rectangle in
   surface-local coordinates, NIL for the whole buffer.  `MAKE-BUFFER-ITEM` intersects
   the item with it (and with a viewport's destination when there is one), and clips the
   node's opaque rectangles with it, so a pixel that is not drawn cannot hide anything
   above it.  Coppice sets it to the client's window geometry on every placement
   (`PLACE-CLIENT-NODE`), and the commit that changes a client's geometry re-places and
   re-clips it.  A client that declares no geometry is its own window and is unclipped.
2. **A frame's border is drawn above its client.**  `SCENE-PLACE-NODE-ABOVE` is the
   counterpart of `SCENE-PLACE-NODE-BELOW`.  The background, bar, title and tab accent
   stay beneath the client (D216's block logic is unchanged); the border is placed above
   it and re-placed on every decoration sync, because a client raised by a click or by
   its own map moves above the block it was drawn beneath.  The decoration is synced
   after the raise, never before it.
3. **Chrome is not hit-testable.**  `NODE-HIT-TEST-P`, default true, lets a compositor
   say that a node it drew is not a thing to click; the hit test passes through it.  All
   of a frame's decoration nodes are marked so.  Without this, a border drawn above its
   client covers the whole client rectangle for hit testing, and every press on the
   window would land on the border.

**Why.**  The window is the rectangle the client declared; the frame's ring is the
compositor's; and the shadow between them belongs to neither.  Drawing the ring above
the client makes the corner the frame's, which is what someone reads as the window's
shape, and clipping the buffer is the only way to stop pixels the client drew outside
its window from painting over chrome the compositor drew.

**Evidence.**  A headless session with real pavucontrol now renders the border at full
`#4c7899` along every edge, with the rounded corners intact and no shadow outside the
frame; before, the same pixels were the border blended with the client's shadow.  The
scene suite covers a clipped buffer's drawn region, a clipped opaque buffer not hiding
the background outside its clip, placing a node above a sibling, and a non-hit-testable
node being passed through; the coppice suite covers the placement's clip and the border
drawing after its client.  Suite: 43 suites / 1272 tests green.

---

## D225 — The focused client follows the keyboard wherever it moved

**What was wrong.**  With two windows in a group, pressing the maximize key after
*clicking* the window wanted maximized the other one.  The keyboard really had moved --
the framework's click-to-focus in `CF:ON-POINTER-BUTTON` calls `cf:focus-surface` -- but
the group's focused client, `WORKSPACE-FOCUSED`, is set only by
`WORKSPACE-FOCUS-WINDOW`/`WORKSPACE-NOTE-FOCUS`, which the command paths call.  Nothing
on the pointer path did, so the person was working in one window while every command
still meant the window before it: `TOGGLE-MAXIMIZED-WINDOW` looked up
`(workspace-focused group)`, got the stale window's frame, and maximized that.  The same
gap was in follow-the-mouse (`focus-under-pointer` calls `focus-surface` directly) and in
activation: an xdg-activation token or a taskbar's `activate` reaches
`CF:SHOW-AND-FOCUS-SURFACE`, whose default method focuses the surface, and coppice's
override only handled the minimized case.  Activation carried a second mistake of the
same family: a window whose group was not the one on its region was made visible and
raised *over* the group on screen, because a region displays one group (`REGION-SHOW`).

**The fix.**

1. **`SYNC-FOCUSED-WINDOW`** (`coppice/src/compositor.lisp`) makes the model agree with
   the seat: it reads `(srv:seat-keyboard-focus seat)`, finds the frame and group that
   hold that client, and calls `WORKSPACE-FOCUS-WINDOW`, which also makes it the frame's
   shown tab and target.  The group's region also makes its output the focused one, as a
   window's map and an overview tile already do, so a key meaning "this screen" follows a
   click on the other monitor.  A surface that is not a client of a frame -- a bar, a
   menu, a lock screen, a window that has just mapped -- leaves the model alone, and so
   does a seat with no keyboard focus: a session losing the keys is not a window taking
   them.
2. **Called at the three seams where the keyboard moves without a command**, each right
   after `focus-surface`: `CF:ON-POINTER-BUTTON`'s press cleanup (the same `prog1` that
   already synced the cursor and the chrome, D215), `focus-under-pointer`, and
   `CF:SHOW-AND-FOCUS-SURFACE` after `call-next-method` (with `sync-decorations`, since
   an activation now recolours the frame it focuses).
3. **`ENSURE-GROUP-SHOWN`** makes a window's group the one its region is showing when the
   region is showing another one.  Activation calls it *before* the raise, because
   `SELECT-GROUP` lays the group out and gives its remembered window the keyboard, which
   would undo the activation's own focus if it came second.  `RESTORE-MINIMIZED-WINDOW`
   had the same three lines inline and now shares it.

**Why.**  The group's focused client and the seat's keyboard focus are one fact seen from
two sides, and a command that asks for "the focused window" has to get the window the
person is typing in.  The command paths keep the two together by construction; these
three do not, so they say what they mean explicitly, in coppice's own code, rather than
through the configuration's advice -- the same reason D215 gave for the chrome.

**Evidence.**  Four tests in `wayland.test.coppice`:
`a-click-moves-the-focus-model-with-the-keyboard` (two windows; a press on the first
leaves `workspace-focused` on it and `toggle-maximized-window` maximizes *its* frame --
the test fails without the fix at both the model assertion and the maximize assertion),
`following-the-mouse-moves-the-focus-model-with-the-keyboard`,
`activating-a-window-shows-its-group-and-focuses-it` (a window in hidden group 2 is
activated: the group is shown and its window is the focused client), and
`a-click-on-another-screen-makes-it-the-focused-one` (the window is on output 2 and the
focus is put back on output 1; a press at (450,50) makes output 2 focused, and the
maximize key then answers that window's frame).  Suite: 43 suites / 1276 tests green.

**Not in this slice.**  A plugin that calls `cf:focus-surface` itself still moves only
the seat; the generic seam D215 deferred for the chrome would cover it for both, and is a
framework change.

---

## D226 — The chrome is resolved after the keyboard moves

**What was wrong.**  Three terminals in group 1, then group 2 to open a terminal and a
floating Volume Control, then back to group 1 -- and every frame was drawn inactive, so
it looked as if no terminal had the keyboard.  The keyboard was on the right terminal:
the group's focused client and the seat both said so.  It was the *chrome* that was
wrong.  `SYNC-DECORATIONS` decides which frame is active from
`(first (compositor-focus-stack))`, and four commands ran `APPLY-LAYOUT` -- which syncs
the chrome -- *before* `CF:FOCUS-SURFACE` moved the keyboard: `SELECT-GROUP`,
`DELETE-WORKSPACE`, `OVERVIEW-SELECT`, and `ADVANCE`'s re-focus after an output change or
a close.  While switching, the leaving group's window is still the front of the focus
stack, so the layout coloured every visible frame inactive; then the focus moved, and
nothing redrew the chrome -- `APPLY-LAYOUT` had already requested the frame, and the
frame that was drawn was the stale arrangement.

**The fix.**  `SYNC-DECORATIONS` runs again after the keyboard moves, at those four
sites.  `OVERVIEW-SELECT`'s own `cf:request-frame` went with it, since `sync-decorations`
requests one.  The chrome is still a value resolved from the keyboard, which is D215's
rule; what changed is that no caller leaves it resolved from the *previous* keyboard.

**Why not reorder instead.**  The focus could move before the final `APPLY-LAYOUT` -- the
group's geometry is already placed by `SHOW-WORKSPACE` -- and the layout's own sync would
then be last.  That works, and it was the alternative; but it makes the colours depend on
statement order in four functions, and an explicit sync after the focus says what the
chrome needs and survives someone reordering the layout later.

**Evidence.**  `a-group-switch-colours-the-group-it-returns-to` in
`wayland.test.coppice`: two windows with red and blue borders, switch to group 2, a
window there, switch back, render -- the frame holding the keyboard is `#ff0000` and the
other `#0000ff`.  Before the fix it reads blue and blue, which is exactly the reported
screen.  `deleting-the-shown-group-colours-the-group-it-reveals` and
`clicking-the-overview-colours-the-client-it-focuses` cover two of the other three sites,
and each was confirmed to fail with its own sync removed; the `advance` site needs a
close or an output change to reach and shares the same one-line rule.

The same walk with three real `weston-simple-shm` clients in group 1, two in group 2,
group 1 again, then a rendered frame: the focus stack said the remembered terminal had
the keyboard before and after the fix, and the pixels were the difference --

```
                       focused frame        the other two frames
before the fix         #xFF0000FF            #xFF0000FF
after                  #xFFFF0000            #xFF0000FF
```

Suite: 43 suites / 1279 tests green.

**Not in this slice.**  A plugin that calls `cf:focus-surface` itself still leaves the
chrome to the next layout (D225's framework seam).  And the framework switcher builds its
list from the focus stack filtered only for mapped windows, so it can offer a window of a
group that is not the one on screen; letting Alt+Tab cross groups or not is a policy
question of its own, not a one-line fix.

---

## D227 — A maximized frame keeps the group's margin

**What was wrong.**  `TOGGLE-MAXIMIZED-WINDOW` gave the frame the *region's* rectangle,
`(x, y, width, height)`, while every layout policy insets the space it divides by the
layout's `:margin`.  So a maximized window was the only window on the screen with no gap
around it: it grew by a margin on all four sides, touched the edge of the display, and
looked like a different window rather than the same window larger.  With the shipped
configuration's `(set-gaps :width 8 :margin 8)` that is 8 pixels on every side, and it is
the same margin the frame came back to on restore.

**The fix.**  `WORKSPACE-FRAME-RECTS` (`coppice/src/workspace.lisp`) computes the group's
area with `INSET-RECT` and the effective layout's `LAYOUT-MARGIN` -- the same helper and
the same value every policy in `src/layouts/` uses -- and gives a maximized frame that
rectangle.  A floating frame that is maximized takes the same area, because a maximized
frame is not a tiled one and floating chrome is inside the region too.

**Why.**  "The group's area" is the phrase the layout section has used since D148, and
`:margin` is part of what a layout's area means: `master-stack`, `dwindle`, `scrolling`,
`stacking`, `monocle` and `floating` all inset by it, each in one `INSET-RECT` call.  A
maximize that skipped it was the one place in the model that spelled the area differently,
and the visible result was a frame that contradicted every other frame on the screen.  The
alternative -- a separate "maximized margin" setting -- would have been a second answer to
a question the session had already answered once.

**Evidence.**  `maximizing-a-frame-keeps-the-layouts-margin` in
`wayland.test.coppice`: an 800x600 output, `(set-gaps :width 8 :margin 12)`, one fake
window maximized.  Before the fix the window's scene node is at `(0 0)` and its client is
asked for `800x600`; after, at `(12 12)` and `776x576`, and the configure still carries the
`maximized` state.  Restoring puts the frame back where the layout puts it.  Every existing
maximize test passed unchanged, because they run with no margin.

The same session rendered, an 800x600 output, `(set-gaps :width 8 :margin 8)`, a 2-pixel
red border and one window maximized -- the numbers are `cf:frame-pixel`, so they are the
pixels the person would see:

```
                          x = 0 .. 9 (row 300)            right border   top border
before D227   FF000000 FF000000 FF1E1E1E FF1E1E1E ...     798..799       0..1
after          FF000000 (x8)  FFFF0000 FFFF0000 ...       790..791       8..9
```

the screen's own background where the gap should be, and the frame one margin in on all
four sides.  Suite: 43 suites / 1280 tests green.

---

## D228 — A rounded mask is built band by band, not pixel by pixel

**What was wrong.**  Maximizing a window was slow the first time and fast the second, which
is not a thing a layout change should be.  The pixman renderer draws a rounded rectangle
through a coverage mask it builds once per (width, height, radius, thickness) and caches on
the renderer (`ROUNDED-MASK`), and `MAKE-ROUNDED-MASK` computed the coverage of **every
pixel** of the shape in Lisp -- a float `SQRT` per pixel, twice for a border, because a
band's coverage is the outer shape's coverage minus the inner one's.  A frame's background
at 1900x1000 with the shipped `:radius 6` cost 107 ms and its 2-pixel border 224 ms, and a
maximize is exactly the moment a *new* size appears: the tiled sizes were already cached
from the first frame, the maximized size was not.  The second maximize found it in the
cache, which is the asymmetry the person noticed.  Nothing about the shape had changed --
only the order in which its sizes were first seen.

**The fix.**  The coverage of a pixel depends on the shape only through its distance to the
outline, and `ROUNDED-COVERAGE` computes that distance per axis from the pixel's centre
clamped to the shape's flat middle: a pixel whose centre is at least the radius from both
ends has **zero** distance on that axis.  The mask is therefore built in bands, and a row
or a column of a side is one coverage computation and one `FILL`:

1. `FLAT-SPAN` gives the pixels of an axis whose coverage does not depend on it.  For a
   filled shape that is `[RADIUS, EXTENT - RADIUS)` after the clamp `ROUNDED-COVERAGE`
   already applies.  For a border the span is where the outer shape **and** the band's
   inner shape are both flat -- the hole ends the span before the corner does -- and a band
   thick enough to have no hole leaves the outer shape to decide alone.
2. Between the two flat bands every pixel has one coverage: the fill's 255, the band's 0.
3. A column outside the flat columns crosses the flat rows, where the coverage depends on
   that axis alone, so one answer fills the column.
4. A row outside the flat rows has one coverage between the flat columns and the corner
   squares at its ends.  Those four squares -- `(WIDTH - |JX|) × (HEIGHT - |JY|)` pixels --
   are the only ones asked individually.

`COVERAGE-AT` is now the one place the pixel-centre-and-half-pixel-ramp question is asked,
so a mask is a statement about the coverage function rather than a second implementation of
it.  At 1900x1000 the background mask went from 107 ms to 0.7 ms and the border from 224 ms
to 0.34 ms; at 3840x2160 the border is 1.7 ms.

**Why the exact band geometry, and not a bigger cache.**  A cache only moves the cost to
the first frame at each size, which is the frame somebody is waiting for -- the complaint
was about that frame.  Nor was the per-pixel loop made cheaper (a table of distances, a
compiled inner loop): the loop was the wrong shape for the problem, because a rounded
rectangle's coverage is constant along almost all of its rows and columns.  The bands are
derived from the same clamped radius and the same inner shape `ROUNDED-RING-COVERAGE` uses,
so the two paths cannot drift.

**Evidence.**  `a-mask-is-the-coverage-of-every-pixel` in `wayland.test.render` compares
`MAKE-ROUNDED-MASK` against a scan of the shape with `ROUNDED-COVERAGE` and
`ROUNDED-RING-COVERAGE` for eighteen shapes chosen for what the bands get wrong when they
are wrong: no radius, a radius smaller than the border, a border as thick as the radius, a
border as thick as the shape, an axis too short for two radii, and odd and even extents.
`a-flat-span-is-the-part-of-a-shape-beside-its-straight-edge` pins the span itself,
including the clamping and the no-hole case.  A throwaway sweep of 60,000 shapes (extents
1..25, radius 0..11, thickness 0..7) found no differing byte.

The same headless session, three windows at 1900x1000, `:border-width 2 :radius 6`, one
`run-idles` per draw:

```
                          before D228    after D228
first draw, tiled layout      294 ms        25 ms
draw of the maximized frame   341 ms         2 ms
draw after restore              1 ms         1 ms
draw of the second maximize     2 ms         1 ms
```

which is the reported behaviour reproduced and then removed: the slow draw is the one that
builds a mask for a size nothing has drawn at yet.  Suite: 43 suites / 1282 tests green.

---

## D229 — A session draws with the GPU unless it is told not to

**What was wrong.**  `--gl` reached `start` as `:gl t` and only the *headless* branch of
`START` ever read it.  The `:drm` branch built its compositor with
`:renderer (or renderer (cf.render:reference-renderer))` and never looked at `gl`, so
`coppice --drm --gl` -- the spelling `scripts/coppice.sh` documented as "take a VT and
draw with the GPU" -- drew with pixman.  Nothing said so: the flag was accepted, the
session started, and the pixels came from the CPU.  `cl-tinywl` had the step
(`(when gl (make-gles2-renderer))` in its `START-VT`) from the beginning; coppice never
copied it.

**The fix.**  Acceleration is the default and the flags describe the exception.

1. **`parse-arguments` asks for the GPU unless `--no-gl` is given**, so the default is
   written once, in the command line, rather than by every caller or by a launcher.
   `--gl` is still accepted and still asks for the GPU: a script that names the default it
   already has is not a mistake, and removing the spelling would turn somebody's working
   command line into `unknown option`.  The last of `--gl`/`--no-gl` wins, as every option
   here works.
2. **`START`'s `:DRM` branch opens the GPU renderer before the seat**, the order
   `cl-tinywl` uses, so a machine that cannot draw with it says so on a terminal somebody
   can read rather than after taking the screen away from the text console.
3. **`GPU-RENDERER-OR-REFERENCE` is what both branches ask**, and its answer to a refused
   GPU is the reference renderer plus a warning, not an error.  That is README's first
   ground rule kept while the default changes: `wl_shm` and dumb buffers are the ground
   floor and the GPU is the faster way to the same pixels, so a compositor must not become
   unable to start on a machine without EGL.  A silent fallback would make a broken GPU
   stack look like a slow one; the warning is the difference.
4. **`scripts/coppice.sh` does not pass `--gl`.**  Its examples lose the flag and gain
   `--no-gl`, and its header says where the default lives.  A launcher that passed a
   renderer choice would be a second place deciding how a session draws.
5. **A nested session draws through the parent's buffers**, so `--no-gl` is what it gets
   either way; `--help` says so rather than leaving the flag looking broken.

**Why the default and not a launcher flag.**  `--gl` being opt-in made the *documented*
VT command line the wrong one, and a person had to know that a compositor in 2026 draws
with the GPU to type it.  What the compositor should make easy is the fast path; the
deliberate slow path has a name because there is a reason to want it -- a driver that
draws wrong colours, a screenshot that must match the reference renderer pixel for pixel,
a machine whose EGL is broken.

**What is deliberately not START's default.**  `START` keeps `:gl nil`, so a caller that
builds a compositor programmatically -- every test in this tree -- is not made to open a
driver, and `:config-path nil` sessions behave as they did.  The command line is where
"the GPU unless told otherwise" belongs, because the command line is the only caller with
a person behind it.

**Evidence.**  `the-command-line-runs-on-the-gpu` in `wayland.test.coppice`: no arguments
gives `:gl t`, `--drm` gives `:gl t`, `--no-gl` gives NIL, `--gl` still gives `:gl t`, and
`--gl --no-gl` gives NIL.  The renderer choice itself was exercised here, with
`(coppice::gpu-renderer-or-reference)` answering a `GLES2-RENDERER` on this machine, and a
throwaway redefinition of `MAKE-GLES2-RENDERER` that signals `GLES2-ERROR` making it answer
the `PIXMAN-RENDERER` after logging

```
session: the GPU could not be opened (GLES2 renderer: probe: this machine has no usable
EGL); drawing with the reference renderer. Pass --no-gl to ask for this.
```

A headless session by command line started and served a client in both modes (`./scripts/coppice.sh
--headless` and the same with `--no-gl`).  The VT path is not exercised here -- this
machine's DRM/VT gates are not part of the hermetic suite -- so `:DRM`'s renderer line is
read, not run: it is the same two lines `cl-tinywl`'s `START-VT` has had since D138's
neighbour, applied to the same `vt:open-vt-output` call.  Suite: 43 suites / 1283 tests
green.

---

## D230 — A command line with no mode takes the screen

**What was wrong.**  `coppice` typed at a text console started and drew nothing.  With no
mode, `parse-arguments` asked one question -- does WAYLAND_DISPLAY name a live socket --
and answered `:nested` when it did and **`:headless`** when it did not.  On a TTY there is
no parent, so the answer was the test backend: the session ran for real (it took the
socket, ran the startup hook, started `swaybg`, answered Alt+Escape) and drew every frame
into memory.  The first thing a person sees from a console is a compositor that appears to
work and shows nothing, which reads as a rendering bug rather than as the wrong mode.

**The fix.**  `DEFAULT-MODE` replaces the inline question and answers one of two modes:
`:NESTED` beside a live parent and `:DRM` otherwise.  A session either runs inside the
compositor it was started from or takes the screen, because those are the two things a
person starting a compositor means.  `:HEADLESS` -- memory, injection input -- has to be
asked for by name, which is what it already said about itself in the usage text.  The
seat-refused message stops advising `--drm`, since that is now what `coppice` does by
itself, and names `--headless` as the way to run without a seat.

**Why not fall back to headless when the seat is refused.**  It was the obvious way to
avoid turning a working invocation into an error, and it is the bug again with a warning
in front of it: a machine whose seat is not available would draw nothing, and the person
would have to read the log to find out.  A refused seat is a session that cannot do what
was asked, and saying so is the answer.  The refusal also costs nothing to reach -- it
happens before anything is programmed -- so the error is the first thing printed.

**Evidence.**  `the-command-line-takes-the-screen-when-there-is-no-parent` in
`wayland.test.coppice`: `DEFAULT-MODE` with a parent answers `:nested`, without one
`:drm`, a bare command line never answers `:headless` (the assertion is written as a
member test, so it holds on a machine with a parent and on one without), and a
WAYLAND_DISPLAY naming a socket that is not there is not a parent.

Run here with WAYLAND_DISPLAY unset, which is what a TTY looks like, on a machine whose
seat is already owned by the session it was started from:

```
$ env -u WAYLAND_DISPLAY ./scripts/coppice.sh
coppice: a VT session needs a seat this user may take, and this one was refused
(session open-seat failed: Function not implemented (errno 38)): start coppice from a
text console, not from inside a compositor that already owns the screen (--headless
draws into memory and takes no seat)
```

before, the same command line started a headless session and drew nothing.  The VT path
itself is exercised on the machine's own console, not here.  Suite: 43 suites / 1284
tests green.

---

## D231 — The card is the one with a screen on it, not card0

**What was wrong.**  `coppice` on a text console refused to start:
`/dev/dri/card0 failed: No such file or directory`.  The card was a default, spelled out
in three places -- `START`'s `:card`, `OPEN-VT-OUTPUT`'s `:path`, `cl-tinywl`'s `START-VT`
-- as `/dev/dri/card0`, which is a guess.  On this machine there is no `card0` at all: the
only GPU is `/dev/dri/card1` (amdgpu, `HDMI-A-1` connected), which is why every DRM
example in `docs/testing.md` passes `--card /dev/dri/card1` by hand.  D230 made
`coppice` on a console take the VT, so a guess that had been wrong all along became the
first thing a person meets: the right mode, and then no screen.

**The fix.**  A card is not a screen -- what makes it one is a connector with something
plugged into it -- and a card answers that question without DRM master, so the choice is
asked instead of assumed.

1. **`VT:CHOOSE-CARD`** (`cl-compositor-framework/src/vt.lisp`) walks `DRM-DEVICE-PATHS`
   and answers the first card with a connected connector, preferring a card whose driver
   is not virtual: vkms reports a connected connector always, so a machine with vkms
   loaded beside a real GPU would otherwise hand a session the screen nobody is looking
   at.  With no card reporting a screen it answers the first card -- a device that exists,
   so the seat's own refusal is what a person reads -- and with no card at all, NIL.
2. **`CARD-HAS-A-SCREEN-P`** opens the card, reads the inventory and closes it again, and
   answers NIL for a card it cannot open: a node this process may not read is not one a
   session can take either, and the reason belongs to the seat's open.
3. **`START`'s `:card` defaults to NIL** and resolves through `CHOOSE-CARD` after the seat
   opens and before the screen is programmed, so a machine with no card at all gets one
   sentence naming `/dev/dri` instead of a per-path failure.  `cl-tinywl`'s `START-VT` does
   the same, since it had the identical bug and the same wrong default.  `--card` is
   unchanged and still wins over the choice.
4. **`OPEN-VT-OUTPUT`'s own default is left alone** -- it is a framework call whose
   caller now always passes a path -- but its docstring says where the answer comes from.

**Why not a better guess.**  Trying `card0` and then `card1` until one opens would pick
the card that *opens*, which is not the card that has a screen: a second GPU, a render
node's sibling with no outputs, or a vkms test bed would answer yes.  The question worth
asking is the one the kernel answers, and it is four ioctls on a machine that has already
opened the card.

**Evidence.**  On this machine, which is the machine that failed:

```
choose-card                    /dev/dri/card1
has-a-screen /dev/dri/card1    T
virtual /dev/dri/card1         NIL
```

and `/dev/dri` holds exactly `card1` and `renderD128`.  `a-session-takes-the-card-that-has-a-screen`
in `wayland.test.coppice` pins the preference over a directory of three card nodes, with
the two questions as function designators so no card is opened: a real card with a screen
wins over a virtual one, a virtual card is better than no screen, a card with a screen
wins over the cards without one, no screen anywhere leaves the first card, and no card at
all answers NIL.  Suite: 43 suites / 1285 tests green.

**Not verified here.**  The session's own path -- seat, then `choose-card`, then the
screen -- needs a VT, and this environment refuses the seat (D230's evidence).  The three
pieces it is made of are each checked: `choose-card` here, `open-vt-output` by the DRM
gates, and the seat by starting a session on a console.  `coppice --drm --card PATH` is
unchanged for anyone who wants to name the card.

## D232 — An opaque item is a promise the renderer has to keep

**What was wrong.**  Stray border lines and old terminal text appeared in the eight-pixel
gaps between frames, and in the strip between the bar and the first frame, and stayed
there.  They survived every partial repaint and every *whole* one; switching workspace
(happening to change the stacking order) and locking the screen made them vanish, and
then the next window that mapped brought them back.  They were measured, not guessed:
two-pixel columns of the border colour at the exact columns of a frame's vertical borders
where the frame *used* to be — 64 pixels between the first two stack frames, 128 across
the column — and, in one session, the tail of a terminal's last line in the gap where
that terminal had been before it was made smaller.

**Why it was not a damage bug.**  A frame's damage was right in every case the harness
could construct (25 transitions, incremental frame compared to a full one, pixel for
pixel), the scene's node rectangles were right while the pixels were wrong, and forcing a
whole frame did not repair the pixels.  The last one is the tell: pixels that no repaint
repairs are pixels that *nothing draws*, not pixels that nothing damaged.

**What it was.**  A layer-shell surface — the wallpaper, sending what a shell sends before
it has loaded a picture: create a one-pixel buffer, attach it, commit, destroy the
`wl_buffer` — kept its place in the scene and lost its paint.

1. `WAYLAND.SERVER:BUFFER-USABLE-P` answers **T** for it, correctly: a destroyed buffer's
   pixels stay readable while a surface still shows them (`SHM-BUFFER-USABLE-P` reads the
   buffer's retained state, not the resource's).
2. `SCENE:COLLECT-DRAW-ITEMS` asks exactly that question, so it built a draw item — and an
   item's opaque rectangle removes the background from everything it covers
   (`SCENE:BACKGROUND-REGION`).  One pixel stretched over the output therefore claimed the
   **whole screen** as hidden.
3. `RENDER:BUFFER-DRAWABLE-P` for a shared-memory buffer asked the resource instead:
   `(not (RESOURCE-DESTROYED-P buffer))` — **NIL**.  The GLES2 renderer refuses in
   `COMPOSITE-BUFFER` on that answer and paints nothing.  The reference renderer never asks
   it, which is why the bug needed the GPU path and why `buffer-lifetime`'s own
   destroyed-buffer test passed all along.

So: item present (background suppressed), paint refused (nothing drawn) — a hole in the
screen.  It only shows where something *else* stopped covering it, which is why it
appeared as the chrome or a client vacated a strip, and why it healed when a lock screen
hid the wallpaper: hiding the surface removed the opacity claim, the background was
painted there again, and the hole closed.

**The fix.**  `buffer-drawable-p` for `SHM-BUFFER` asks the server's question —
`BUFFER-USABLE-P` — and then that the size is positive and the pool still mapped.  The
rule it restores is one sentence: *a renderer must draw every buffer the scene builds an
item for, because the item's opacity is what tells the compositor not to paint under it*.
For a dma-buf the two already agree (the scene's question is the stricter one there, so a
destroyed dma-buf yields no item and no hole), which is why only the shm method changes.

**Evidence.**  In the session that reproduced it, `buffer-drawable-p` answered NIL for the
wallpaper's current buffer while `buffer-usable-p` answered T; two green markers painted
by hand into both scanout buffers at `(2305,456)` and `(1200,34)` survived a whole-frame
repaint — pixels nothing repairs — and after the one-line change the same markers, and
every stale strip, were painted over by the wallpaper.  Creating a terminal (the report's
own trigger: the new window resizes every frame in the stack) then left **zero** border-
coloured pixels outside the frames, twice: once with six stack frames, once after closing
two windows and reflowing to four.

`a-destroyed-buffer-a-surface-still-shows-is-still-drawable` in `wayland.test.render`
pins it: a retained, destroyed shm buffer is drawable, and the same buffer finished is
not.  The test fails on the old predicate and passes on this one.  Suite: 43 suites /
1286 tests green; purity and loads green.

## D233 — A session says which display it is, and takes the agent socket back

**What was wrong.**  A `git push` from a shell that a coppice session had started could not
reach the SSH agent, and failed with

```
ssh_askpass: exec(/usr/lib/ssh/ssh-askpass): No such file or directory
git@github.com: Permission denied (publickey).
```

The obvious theory — the polkit agent the configuration starts must handle this, since the
shipped comment said so — is wrong, and the comment was the reason the theory existed.  SSH
never asks polkit.  It asks `SSH_AUTH_SOCK`'s agent and, with no terminal, `SSH_ASKPASS`;
polkit's agent answers D-Bus `PolicyKit1` calls and nothing else.  The comment was corrected
in the same change, because a wrong explanation in the one file a person reads first costs
more than the bug.

The popup people remember *does* exist, but it is gcr's.  `gcr-ssh-agent.socket` is enabled
in the systemd user manager and its `ExecStartPost` runs `systemctl --user set-environment
SSH_AUTH_SOCK=/run/user/1000/gcr/ssh`; the agent keeps the key in the secret service and
calls `/usr/lib/gcr-prompter` when it has to sign.  Run with that socket, `git ls-remote`
spawned exactly those two processes and blocked until the dialog was answered.  Whether that
can happen is decided by one inherited variable, and the variable lives in the user manager,
not in the session.

**Why the session did not have it.**  A compositor started by a login manager inherits the
session manager's environment; one started from a text console inherits the login
environment, which has no agent socket in it.  Measured on the machine where this was found:
`/usr/bin/umbriel` carried `SSH_AUTH_SOCK=/run/user/1000/gcr/ssh` in its own environment,
while the `sbcl` running coppice carried `XDG_SESSION_TYPE=tty` and nothing else, and every
child — terminal, shell, the tool that pushed — therefore carried nothing.  `/usr/bin/niri-session`
and umbriel's launcher show the other half of the same problem from the other side:
`systemctl --user import-environment` and `dbus-update-activation-environment`, which
`scripts/coppice.sh` did not do at all.  The user manager was still advertising
`WAYLAND_DISPLAY=wayland-0` — the nested session's parent — while the session in front of a
person was `coppice-1`, so anything bus-activated opened on the other compositor.

**The decision.**  Two transfers, in opposite directions, both in the launcher's hands or in
the session's, and both best effort.

1. `scripts/coppice.sh` reads `SSH_AUTH_SOCK` out of `systemctl --user show-environment` when
   the environment has none, and exports it before the image loads.  It imports nothing else:
   `PATH` and `EDITOR` belong to the shell that started the session, and the user manager is
   not a source of truth for them.
2. Once the Wayland socket is bound, the session publishes its own name with `systemctl
   --user set-environment WAYLAND_DISPLAY=…` and `dbus-update-activation-environment
   --systemd WAYLAND_DISPLAY=…` (`PUBLISH-DISPLAY-NAME`, called from `MAIN`).  It cannot be
   the launcher's job: coppice chooses the socket name, so the name does not exist until
   `START` has made it.  It is not `START`'s job either, for the reason the logind monitor is
   not: a compositor a test builds must not reach for the user manager.

A missing command is skipped and a failing one is one warning; a machine with no user manager
is a session with a smaller environment, not a session that refuses to start.  Nothing is
unpublished when the session stops: what a dead session leaves in the user manager is a name
whose socket does not answer, which fails loudly at connect time instead of quietly sending a
client somewhere else.

**Evidence.**  `publishing-tells-both-the-user-manager-and-d-bus` and
`publishing-skips-commands-that-are-not-there` in `wayland.test.coppice` fake the two
commands on `PATH` and assert the exact assignment each is given, and that a machine with
neither is silent and still answers the name.  The launcher's block was run on its own in
four environments: unset and a live user manager (took `/run/user/1000/gcr/ssh`), already set
(left alone), no `systemctl` at all (exit 0, nothing exported), and a `systemctl` that fails
(exit 0, nothing exported).  What is *not* verified yet is the whole path in a live
TTY-started session — compositor, published name, then a push answered by `gcr-prompter` —
which needs a VT and the person at it.
