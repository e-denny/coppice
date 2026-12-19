# AGENTS.md

Notes for an agent working in this repository. Read `README.md`, `PLAN.md`,
`DECISIONS.md` and `docs/` for the project itself; this file is about how to work here
without wasting a session.

## What this is

A Wayland stack in Common Lisp, from the socket up, with no libwayland and no wlroots
(D1, D2). Six systems: `cl-wayland-core` (wire, objects, reactor, protocol codegen),
`cl-wayland-client`, `cl-wayland-server`, `cl-compositor-framework` (`cf.*`: scene,
renderer, seat, DRM, libinput), `cl-tinywl` (the parity target), and `rattoon` (the
daily-driver compositor; layouts, workspaces, rules, config). `rattoon` is the product;
everything else is the stack it stands on.

## Where the truth lives

- `DECISIONS.md` — ADR log, numbered `D1`…`D231+`, newest at the bottom. Every
  behaviour or design change gets an entry, with context, decision and consequences.
  A decision is "accepted" only once its consequences show up in `PLAN.md` or `docs/`.
- `docs/roadmap.md` — phase-by-phase working checklists. Do items in the order listed.
- `docs/testing.md` — the test layers, the fixtures, and what each gate proves.
- `docs/architecture.md`, `docs/framework.md`, `docs/protocol-layer.md`,
  `docs/memory-and-rendering.md`, `docs/config-and-control.md` — the subsystem docs.
- Protocol XML is vendored under `protocols/` and pinned. Do not fetch anything from
  the network: the build must work offline.

## Tests

```
./scripts/run-tests.sh --list               # suite names
./scripts/run-tests.sh screencopy           # just the suites whose name contains it
./scripts/run-tests.sh buffer server        # any suite matching any word, in run order
./scripts/run-tests.sh                      # everything
TEST_VERBOSE=1 ./scripts/run-tests.sh wire  # every assertion and its form
```

**The full suite takes minutes** (43 suites, ~1,285 tests, 3m13s warm on this machine and
longer on a cold fasl cache) and there is no reason to pay that on every edit. A subset
still pays the image load, tens of seconds; measure before assuming.

- While iterating: name the suites the change touches. A word is a case-insensitive
  substring of the suite package (`screencopy`, `buffer`, `config`, `wayland.test.shm`),
  and a word that matches nothing **fails** the run, so a typo cannot look green.
- Before saying a fix works: run the suites that cover it, plus the gate or script that
  reproduces the reported symptom.
- Once, at the end, when the change looks finished: the whole suite. Report the exact
  counts from the summary line (`43 suites, 1285 tests, 0 failed`), not "tests pass".
- `make check` is the widest cheap check (suite, fuzz, loads, purity, wayland-info).
  `./scripts/gate.sh` and the other `make` targets are the expensive ones.
- Use `NO_COLOR=1` when capturing output to a log or reading it back with grep.

Tests run on Rove, one test file = one package = one suite. A new test file is a
two-line change: the component in `tests/cl-wayland-tests.asd` and the name in
`+suites+` in `tests/runner.lisp`. The runner fails when a suite is missing or empty.

## Gates, and what this machine can do

- The gates in `scripts/*-gate.sh` use real clients (`weston-simple-shm`,
  `weston-eventdemo`, `kitty`, `wayland-info`, a libwayland C probe) and skip with exit
  77 when their prerequisite is absent. A skip is not a pass; say which it was.
- **This machine has no `/dev/dri/card0`.** The only GPU is `/dev/dri/card1` (amdgpu,
  `HDMI-A-1`); `renderD128` is there too. Anything that hardcodes `card0` fails here —
  that is D231, and the fix is to pick the card with a connected connector, not to pass
  a path by hand.
- A VT session needs a free TTY; a nested session needs a live `WAYLAND_DISPLAY` and
  `XDG_RUNTIME_DIR` (the user runs rattoon nested inside umbriel on `rattoon-1`, or on
  TTY2). The running session's log goes to the tty it was started from, not a file.
- `scripts/lib.sh` is the one hermetic SBCL invocation: this checkout on ASDF's source
  registry plus CFFI from Quicklisp (found at `~/Packages/quicklisp/setup.lisp`). Use
  it via the scripts rather than inventing a `sbcl` command line.
- A cold image compiles the vendored protocols; `CL_WAYLAND_HEAP_MB` (default 4096) is
  the heap, and a first load legitimately takes minutes. Do not kill it early.

### Waiting on long commands

Do not poll with `pgrep -f <script>`: the pattern matches the shell or pipeline that is
doing the waiting, so the loop never ends and the run looks hung when it is done. Poll
the log for the verdict line (`PASSED`/`FAILED`, or the unit's expected output), or wait
on the PID. When something really is slow, say what is running and roughly how long it
should take, instead of going quiet — "did this hang?" has been asked in most sessions.

## Debugging playbook

- Reproduce before theorising. The fastest reproductions in this project are a headless
  compositor plus a real client, driven from a script (`scripts/*-gate.sh` shows the
  shape), and a nested session for anything about layout, focus or chrome.
- Look at pixels, not at state, for rendering bugs: capture a PNG and decode it
  (`scripts/screenshot-gate.sh` has a small decoder), or take a screenshot of the live
  session with `./scripts/screenshot.sh` or `grim`.
- When a frame, focus colour, or placement is wrong, the cause is usually *ordering*:
  `apply-layout` runs before `sync-decorations`, or the workspace switch moves the
  keyboard after the chrome was resolved. Both have produced a trail of "wrong window
  focused" bugs (D216–D226).
- The same symptom can come from a layer below. Check whether the question belongs to
  `rattoon` (policy) or `cl-compositor-framework` (scene, seat, render). Fix it in the
  layer that owns it — no protocol workarounds in `rattoon`.
- Purity is a deliverable: `./scripts/purity-check.sh` must stay green, and nothing may
  link, load or map libwayland or wlroots.

## Workflow

- The user often ends a slice with "commit and push". Then commit, push to
  `origin/main`, and report the hashes and the summary counts.
- One decision per commit when it can be split cleanly; keep the tree bisectable, and
  run the suite against the intermediate tree if you split a change.
- Keep the tree clean at the end: no stray PNGs, logs, or experiment files in the repo.
  Use `/tmp` (or `$HOME`) for scratch output.
- `--check-config` validates a configuration file without starting a session:
  `./scripts/rattoon.sh --check-config` (or `rattoon:check-config`).
- A configuration file edit reloads the running session automatically (file watcher),
  and `SIGHUP` reloads it too. A reload re-evaluates the file in `rattoon-user`; it does
  not recompile the compositor's own Lisp, so a fix in `cl-*/src` needs a restart.

## House style

- Docstrings on every function, comment blocks that explain *why* a thing is the way it
  is — the ordering, the invariant, the bug it prevents. Prose, not bullet soup. No
  filler ("simply", "just", "robust", "comprehensive"), no restating the code.
- New files carry the two-line SPDX header (`SPDX-FileCopyrightText: 2026 Edgar Denny`,
  `SPDX-License-Identifier: GPL-3.0-or-later`).
- No speculative abstraction. The framework grows because a compositor needed a module
  (`docs/roadmap.md`, principle 5). The user has asked for removals of schema objects,
  apply/finish steps and command registries before (D222) — a config setter is a
  function that mutates the running compositor, living in the file it configures.
- Prefer extending an existing seam over adding a new one; when a design change is
  wanted, write it as an ADR and update the docs it touches.

## Working with the user

- Keep the scope to what was asked. A one-line keybinding does not need a helper
  function, a new module, or a change in another file. Ask before widening scope.
- The user tests by hand (nested session, TTY, their own `~/.config/rattoon/init.lisp`)
  and reports what they saw; their screenshots arrive as PNGs, named as "the most recent
  screenshot" — `ls -t ~/*.png ~/Pictures/Screenshots/*.png | head` and look at the
  newest ones before guessing at a symptom.
- The user's config is `~/.config/rattoon/init.lisp`; `rattoon/config/init.lisp` is the
  shipped default that a session with no user file reads. A binding added to one usually
  belongs in both, but the user file is the one that is live.
- Report findings, not intentions: what changed, what was verified, what was not.
