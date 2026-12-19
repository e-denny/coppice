# Prior art, and what is taken from each

Nothing here is copied code. This is the list of ideas, structures and behaviours that the
plan deliberately borrows, plus the failures worth not repeating.

---

## wayflan — the closest thing to phase 0-1

Samuel Hunter's from-scratch Wayland **client** for Common Lisp (BSD-3-Clause). The single
most important precedent for this project: it demonstrates that replacing libwayland in Lisp
produces a better API, not just a purer one.

**Taken:**
- The wire layer's shape: circular in/out buffers, `sendmsg`/`recvmsg` for fd passing, the
  28-fd flush ceiling derived from libwayland's 128-byte cmsg buffer, `MSG_CTRUNC` as fatal.
- The scanner: XML → CLOS metadata → generated `define-interface`/`define-request`/
  `define-event`/`define-enum` forms; enums as keywords; docstrings from protocol text.
- The ASDF extensible-component trick (`:wayflan-client-impl` → our `:wayland-protocol`),
  which makes adding a protocol a one-line build change.
- The stance that undocumented behaviour should mimic libwayland ("good-faith" compatibility),
  rather than being re-invented.
- `wl-proxy-hooks`, the pragmatic hook mechanism for client-side dispatch.

**Not taken:** it is client-only. There is no global/resource model, no per-client object
table, no server-side destroy semantics, no socket accept path. Phase 1 is entirely new
work. We also generate *both* directions from one schema rather than one direction from a
client-specific scanner.

**Attribution:** if any code is adapted rather than reimplemented, the BSD-3-Clause notice is
kept in that file (D13).

## Ulubis — the proof that this can work

Malcolm Still's Common Lisp Wayland compositor (2016-2018, BSD-3). A real compositor with
DRM/GBM and SDL backends, modes, virtual desktops, alt-tab, screenshots, and live hacking
through SLIME.

**Taken:** the ambition, and three concrete lessons:
1. Two backends (one for real hardware, one for development inside X/Wayland) is what makes
   a CL compositor testable. Our headless and nested backends are the same idea, ordered
   earlier.
2. Live modification of a running compositor is the killer feature; it needs a safe
   interruption design, not just a SWANK port (see `architecture.md` §6).
3. Modes/desktops as first-class objects are a good shape for `rattoon`'s layouts.

**Not taken:** it depends on `cl-wayland` — CFFI bindings over libwayland — plus 8 other
CFFI shims (`cl-drm`, `cl-gbm`, `cl-egl`, `cl-libinput`, `cl-xkb`) and CEPL. That stack is
exactly what D1/D2 reject: the protocol lives in C, and the Lisp side is callbacks into
opaque structs. Its roadmap (multi-monitor, Xwayland, screen lock, browsers) is still open,
which is the honest measure of how much the binding approach saves you.

## StumpWM — the control surface, proven for twenty years

Shawn Betts' X11 window manager: written entirely in Common Lisp (CLX for X11, no C client
library), GPL-2.0-or-later, "the Emacs of WMs" by its own description — keyboard-only, no
buttons, icons or title bars, frame-based tiling, about 15k lines. It is a *window manager*,
not a compositor: clients draw themselves and nothing composites. So it is prior art for
**policy and control** and for nothing in the protocol or rendering stack (wayflan and Ulubis
are those). It is also the strongest evidence there is for D14.

**Taken:**
- **The pattern D14 describes, shipped and exercised for two decades.** StumpWM is a Lisp
  image, so adding behaviour is evaluating a form in the running instance. `C-t :` is `eval`:
  an input box whose text is read and evaluated on the spot, in `STUMPWM-USER`, which imports
  the exports of `STUMPWM`. `C-t ;` is `colon`, the command prompt. The rc file
  (`~/.stumpwmrc`) is Lisp loaded at startup, and the same forms work typed into the box,
  loaded from a file, or sent from an editor — one mechanism, three entry points. That is the
  claim this project makes in §1 of `config-and-control.md`, and it is not new.
- **Documentation in the image.** `C-t h v` / `f` / `k` / `c` / `w` look up variables,
  functions, keys, commands and "which keys run this command" in the running WM, from
  docstrings and the key tables. The same reasoning makes docstrings the manual here, and it
  is why a REPL is worth more than a `--help`: the answer is the object, not a description of
  it.
- **`defcommand`: named commands with typed interactive prompts** (`(:string)`, `(:window)`,
  `(:shell "/bin/sh -c ")`), shared by keybindings, the command prompt and completion. We do
  not have this yet — `cl-tinywl`'s bindings are closures in a key table, and everything else
  is the REPL. It is the missing middle between "a key runs a closure" and "type a form at the
  REPL", and it is the shape `rattoon`'s command surface should take.

**Not taken:**
- **The wire in the middle, where it exists.** The built-in live channel is the input box; for
  a real REPL the manual and wiki have you start Swank from the rc
  (`(swank:create-server :port 4004 …)`) and connect SLIME/SLY to *that*, with `stumpish` as
  the shell client. So the canonical control path grows a port, a server to remember to start
  and a client library — the C/Rust compositor's problem with a Lisp server bolted on. Under
  D14 the image is canonical and the socket is a small 0600, deadline-bounded evaluator rather
  than a protocol; D9 states the price of that, and StumpWM states it too from the other side:
  a stuck debugger in a window manager costs a keypress, in a compositor it costs every
  client's next frame.
- **Its rendering model, because it has none.** No buffers, no damage, no scanout, no frame
  clock. Everything phases 0-5 of this project are about is invisible from there — which is
  exactly why it is cited for control and not for architecture.
- **Configuration as "just load a Lisp file into the WM."** Same idea here (D11), but the file
  is data-as-code with a shape (§5 of `config-and-control.md`), a reload reports which form
  failed instead of entering the debugger, and nothing needs restarting to be redefined.
- **An input line inside the window manager.** StumpWM's box draws itself in the WM's own
  mode line. `rattoon` has no in-WM prompt: a form is typed into an editor's REPL attached to
  the image, or piped to the eval socket (§2 of `config-and-control.md`). Whether a compositor
  should own a prompt at all — and if so, that it is a layer-shell client and not the
  compositor drawing a text field — is an open question here, not a decision.

## wlroots and tinywl — the decomposition, not the code

wlroots' README calls itself "about 50,000 lines of code you were going to write anyway".
That is the correct framing: the value is the *decomposition* plus the accumulated
knowledge of which abstractions survive contact with real clients.

**Taken:**
- The module boundaries in `docs/framework.md` §1: backend / renderer / allocator /
  scene / output / seat / per-protocol types / session.
- The backend split (DRM, libinput, headless, nested, multi) and autocreation as a
  convenience, not a policy.
- `tinywl` as a conformance target: same features, same behaviours, ~900 lines of policy.
- The frame-clock discipline: render on vblank/page-flip completion, send frame callbacks
  after presentation.
- The output-layout abstraction and the idea that one output global exists per physical
  output, with the compositor owning arrangement.
- The `wlr_scene` idea of a retained tree with per-output layers and damage propagation —
  the abstraction that makes the difference between a demo and a desktop.

**Not taken:** any code, any ABI, `wl_list`, `wl_signal`/`wl_listener`, opaque structs,
vtables, type-tagged nodes, `wlr_xwayland`'s in-process XWM (D12).

## river — layouts as a protocol

A wlroots compositor in Zig with `river-layout-v3`: window layouts are generated by
*separate processes* speaking a small protocol over a socket, so users write layouts in any
language.

**Taken:** the requirement that layout policy must not be hard-wired into the compositor.
Our expression of it differs: layouts are objects/closures in the image (so they can be
redefined live, which is the Lisp advantage), with the eval channel able to host external
generators if we ever want them (open question 2 in `PLAN.md` §10).

**Not taken:** the `wlr` protocol surface it inherits, or the process-per-layout model as the
only option.

## niri — the scrolling layout, and per-output workspaces

**Taken:** the semantics of the scrolling column layout (`rattoon` v1's second layout):
columns of fixed width, new windows open as new columns, focus moves between columns, widths
adjust by consuming/expelling neighbours, workspaces are per-output and vertical. Umbriel's
scrolling layout is itself inspired by niri, so this is the shortest path to "functionally
similar".

**Not taken:** animations and the visual language (phase 7), and its Rust architecture.

## Umbriel — the feature target

wlroots + C++23 + a SceneFX fork (`umbrielfx`). MIT. Its README, `docs/user/*` and
`SCOPE.md` are the specification for `rattoon`.

**Taken:** the feature taxonomy and the user-facing expectations: scrolling/dwindle/master/
stacking layouts, per-output workspaces, window and layer rules, blur/shadows/animations,
HDR/VRR/tearing/direct scanout/explicit sync, touchpad gestures, input methods, Xwayland,
layer shell, session lock, screencopy, live-reloaded config with diagnostics, and runtime
inspection. Also its discipline: `SCOPE.md` says what the project declines, which is how a
compositor stays maintainable. `rattoon` gets the same document with different contents
(v1 = daily driver, no eye candy, per D10).

**Not taken:** SceneFX's rendering model (we start with a plain scene graph and pixman), TOML
as the config language (rejected in D11: it would be a second grammar under the first), and
its IPC layer entirely: with D14 the control surface is the running image, and the eval
channel covers scripts.

## sway, weston, and the clients — conformance oracles

Not sources of design, but sources of truth about what clients actually expect. Weston's
toy clients (`weston-simple-shm`) and `wayland-info` are the smallest possible conformance
suite; sway's bug tracker is a catalogue of xdg-shell edge cases we will otherwise
rediscover.

## The Common Lisp ecosystem

| Library | Use |
|---|---|
| `cffi` / `cffi-grovel` | the FFI boundary; grovel for ioctl numbers, `struct` layouts, constants |
| `closer-mop` | metaclasses for generated protocol classes |
| `plump` | XML parsing of protocol files (build time only) |
| `alexandria` | utilities, `eswitch`, `once-only` |
| `static-vectors` | pinned octet vectors where mmap is not the answer |
| `sb-posix` | `mmap`/`munmap`/`mprotect` — but **no** `memfd_create`, no epoll, no `sendmsg`; those are CFFI |

Known gaps that shape the design: SBCL gives no portable `sendmsg`/`recvmsg` with ancillary
data, no `epoll`, no `timerfd`, no `eventfd`, no `signalfd`, no DRM, no EGL. All of that is
CFFI, and that is expected — they are kernel/driver APIs, not Wayland (D4).

## License compatibility, for the code we read

This project is GPL-3.0-or-later (D13), which decides what may be *adapted* rather than
merely read:

| Source | License | Copying into this project |
|---|---|---|
| wayflan | BSD-3-Clause | yes, keep the notice |
| wlroots, Umbriel | MIT | yes, keep the notice |
| sway | MIT | yes, keep the notice |
| river, niri, dwl | GPL-3.0 | yes, with attribution (and the result stays GPL-3) |
| StumpWM | GPL-2.0-or-later (GPL-2+) | yes, with attribution — GPL-2+ may be taken under GPL-3 |
| GPL-2.0-only code | GPL-2.0 | no — incompatible with GPL-3 |
| Wayland protocol XML | MIT/HPND | yes, vendored with its notice; generated code is ours |

In practice the rule does not change: implement from behaviour and specification, consult
the prior art for structure, and do not transcribe. The table only matters when convenience
copying is tempting.

## Things the prior art warns about

- **Buffer lifetime bugs** are the most common source of frozen clients (wlroots' issue
  history). Hence the explicit "released exactly once, after presentation" contract.
- **Serial validation** is skipped by small compositors and is a security hole. Hence
  `valid-serial-p` as a first-class framework concept.
- **Advertised-but-unimplemented globals** break real applications in confusing ways. Hence
  the "declare a global only when complete" rule.
- **Blocking in the main loop** (a debugger, a synchronous read, a slow composite) freezes
  every client at once and looks like a compositor crash. Hence D9 and the watchdog.
- **Animations and effects retrofitted** onto an immediate-mode renderer are a rewrite.
  Hence the retained scene graph from phase 2, even though v1 does not animate.
- **"GPU client" stopped meaning "EGL client".** GTK 4.16 made GSK's default renderer Vulkan on
  Wayland (`vulkan > ngl > gl > cairo`, cairo the ultimate fallback), and Qt 6's Qt Quick has
  no direct-OpenGL path left: it renders through QRhi, which picks Vulkan, GL or software at
  runtime. Both present frames as dmabufs through `zwp_linux_dmabuf_v1`, and a Vulkan client
  never asks the compositor for an EGL context -- EGL is the *compositor's* import mechanism,
  not the client's API. So phase 5's slice is `linux-dmabuf` import, tested with a Vulkan
  client as well as a GL one (`PLAN.md` phase 5). The trap is a compositor that tests only
  against GL apps: it passes everything it has ever tried and fails the toolkit default.
