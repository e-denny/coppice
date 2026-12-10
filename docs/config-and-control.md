# Configuration and control (`coppice`)

Two subjects: how the compositor is **configured** (declarative, s-expression, reloadable —
D11) and how it is **controlled at runtime** (D14). The second is where Lisp changes the
architecture of a compositor, so it comes first: **`coppice` has no IPC message layer.**

---

## 1. No message layer

Compositors grow message layers — `swaymsg`, `riverctl`, Umbriel's JSON socket, i3's IPC —
because their running state is not addressable from outside the process. A C or Rust
compositor cannot be asked "what is focused?"; it can only be sent a request that some
dispatch table knows how to answer. So the layer accumulates: a command registry, a wire
format, request/reply framing, an event stream, subscriptions, schema versioning, a client
library, and tests for all of it.

In Lisp the state *is* addressable, from any thread, at any time, by any process that can
open a socket:

```lisp
(coppice:focus :direction :down)
(coppice:workspace-windows "2")
(coppice:dispatch :spawn "kitty")
```

That is the message layer, and it is already in the language. Consequently `coppice` does
**not** build:

| Not built | Because |
|---|---|
| command registry + argument schemas | functions have lambda lists, docstrings and `check-type` |
| JSON request/reply protocol | `read` and `print` are the protocol |
| event bus and subscriptions | `(push fn *hooks*)` is the subscription |
| schema versioning | the image has one version, and redefinition is how you upgrade |
| client library | `socat` is the client |
| IPC conformance tests | the tests are the ordinary function tests |

What is *kept* is a transport for processes that are not the image — a script, a bar, a
test harness — because those cannot call a function directly. That transport evaluates
forms; it does not define a second protocol on top of Lisp.

## 2. The three ways to talk to a running compositor

### 2.1 The image (canonical)

This is not a theory: StumpWM has shipped it for X11 for two decades. `C-t :` in a running
StumpWM is `eval` — an input box whose text is read and evaluated on the spot, in
`STUMPWM-USER` — and its rc file is Lisp loaded at startup, so a keystroke, a file and a
REPL form are the same mechanism (`docs/prior-art.md`). What that precedent also shows is
where the wire creeps back in: for a real REPL a StumpWM user starts Swank from their rc and
connects an editor to *that*, and `stumpish` is the shell client for it. §2.2 is the same
transport without the server vocabulary — Lisp text in, printed values out.

Attach SLY/SLIME to the compositor's SLYNK server and use it like any other Lisp process:
inspect the scene tree, redefine a layout function, look at a client's surface state, fix a
bug in a running session.

```lisp
(coppice:workspaces)                          ; the groups of the focused output
(mapcar #'coppice:workspace-name *)           ; CLOS readers, not string keys
(describe (coppice:focused-window))
(coppice:reload-config)
```

Discipline (because a compositor is a real-time-ish server):

- Evaluations run **between dispatches**, not inside a protocol handler (D9).
- Long work is posted to the reactor (`reactor:post`), which runs it at the top of a
  cycle and returns immediately, rather than blocking the loop.
- The debugger is available to a human who asked for it.  Sitting in a debugger prompt stops
  all clients — that is a property of the architecture, not a bug, and it is why the eval
  channel below never enters one.

### 2.2 The eval channel (scripts, tools, tests)

A Unix socket that reads s-expressions and returns the values of the evaluations.  It is
opt-in: `coppice --eval-socket [PATH]` opens it, and with no path it is
`$COPPICE_SOCKET` or `coppice-eval.sock` beside the Wayland socket.

```sh
$ printf '(coppice:focus-window :direction :down)' | socat - UNIX-CONNECT:$COPPICE_SOCKET
NIL

$ printf '(mapcar (function coppice:workspace-name) (coppice:workspaces))' | socat - UNIX-CONNECT:$COPPICE_SOCKET
("1" "2" "3")

$ printf '(coppice:switch-workspace "12")' | socat - UNIX-CONNECT:$COPPICE_SOCKET
;;; error: no group named "12" in the focused region
```

- **Wire format:** forms in, printed values out; every value of a form is `PRIN1`ed on one
  line, and several forms in one write are answered in order.  Errors are printed as
  `;;; error: <condition>` comments so a shell script sees them without a parser.  Multi-line
  forms and a form split across two reads work because the reader, not a line splitter,
  delimits them.
- **Execution:** the read handler only reads.  A form is evaluated from a reactor command, at
  the top of a cycle where no protocol handler is on the stack (D9), with a wall-clock
  deadline (`--eval-deadline`, default 5 s) that interrupts a runaway form.  Interrupting Lisp
  is a blunt instrument: the state the form already changed stands.  The session is otherwise
  untouched -- the test suite runs `(loop)` past the deadline and then asks for `(+ 2 2)`.
- **No debugger, no thread control, no interruption of live handlers.**  Errors are values.
- **Auth:** the socket file is mode 0600 in the per-user runtime directory, and the peer's
  uid is read with `SO_PEERCRED` and must be this process's; a peer of another uid is
  logged and closed before it reaches a connection object.  There is no token file: the
  directory's mode and the uid check are the whole answer, and both are checked.
- **Read-only (`--eval-read-only`):** a form whose head names a registered command, or is a
  definition or assignment head (`setf`, `defun`, `load`, …), is refused with
  `;;; error: the channel is read-only`.  It is a guard against a script that meant to
  query, not a sandbox: a mutation reached through a function of another name is not seen.
- **Logging:** every evaluation logs the peer pid and the form at `:debug`, a connection and
  a refusal at `:debug`/`:warn`, and the channel's opening and closing at `:info`.
- **Lifetime:** the channel belongs to the session -- `stop` closes its connections and
  removes the socket file -- and `(coppice:session-eval-channel session)` is the object.
  A stale socket left by a session that crashed is replaced; one somebody is listening on is
  refused rather than taken over.

Since the transport is just Lisp text, there is no client library to write or version:
`socat`, `nc`, `emacsclient --eval`, or a five-line Lisp script all work. There is no
wrapper program: a script writes `(coppice:focus-window :direction :down)` as one line and
reads the printed value.

**The human REPL** is separate and equally opt-in: `coppice --slynk [PORT]` starts a SLYNK
server on 127.0.0.1 (port 4005 by default) and an editor attaches to it.  SLYNK is not a
dependency of the system -- it is loaded on demand -- so a session that does not ask never
pays for it, and one that asks on a machine without it logs what to install and keeps
running.  The two are different contracts: SLYNK is a full Lisp session for a person and its
debugger is available; the eval channel never enters one.

### 2.3 Wayland clients (bars, launchers, lockers)

Panels, notification daemons, launchers and lock screens stay **separate Wayland clients**,
not in-image code, so a crash in a bar does not take the session with it. They talk to the
compositor through protocols, not IPC: `wlr-layer-shell`, `wlr-foreign-toplevel` (window
list and activation), `xdg-activation`, `ext-session-lock`, `wlr-screencopy`.

A bar written in Lisp may use the eval channel to ask for workspace state, or simply keep its
own connection and subscribe by evaluating one form:

```lisp
;; sent once over the eval channel; the closure lives in the compositor and writes
;; events to the caller's stream
(coppice:subscribe
 (lambda (event)
   (print-event-to-my-socket event)))
```

That is the entire "event bus": a closure and a stream. It has no schema, no version, no
subscription registry, and no backpressure logic beyond what the stream itself does.

### 2.4 Compatibility, only where someone actually needs it

If a third-party bar requires a foreign protocol (`swaymsg`'s IPC, say), the answer is a
small compatibility *adapter* maintained outside the compositor's core — phase 7, only on
request, only as far as a real tool needs. It is not the architecture.

## 3. Stability surface

Functions are the API, so the API is discoverable and documented in the ordinary way:

- Package `coppice` exports the stable commands, queries and layout protocol, each with a
  docstring and a real lambda list: the session (`start`, `run`, `advance`, `stop`), the
  model (`workspaces`, `workspace-windows`, `workspace-frames`, `outputs`, the region and
  frame accessors), the commands a key calls (`focus-window`, `move-window`,
  `switch-workspace`, `set-layout`, `move-window-to-workspace`, `close-window`,
  `maximize-window`, `overview-toggle`), the configuration surface (`current-config`,
  `config-schema`, `commands`, `reload-config`), and the four layout generics with the
  geometry helpers a policy builds on.  §5.5 is the table of which package holds what.
- `(documentation 'coppice:focus-window 'function)` and `(apropos "WORKSPACE")` answer
  "what can I call?" without reading a protocol document.  A test holds the promise: every
  exported function answers `DOCUMENTATION` (slot accessors included -- a `DEFSTRUCT`
  accessor's docstring is attached to its name by the file that defines it), every command
  in `(commands)` carries a docstring and its positional arguments, and an advised command
  keeps the docstring advice would otherwise cover with its dispatcher.
- Internal functions and modules are not exported; a script that reaches into them with
  `::` is on its own, which is a much smaller promise than a versioned IPC schema and
  costs nothing to make.
- Deprecation is a warning from a function, not a protocol version bump.

## 4. Safety, honestly

Evaluating a form in the compositor is exactly as powerful as running a shell as that user.
That is the trade: no schema, no sandbox, full power.

- The channel is **opt-in** (`--eval-socket` on the command line) and off unless asked
  for, so a default session has no listener at all.
- Mode 0600 + peer-credential check means sandboxed applications (Flatpak, etc.), which get
  a private `$XDG_RUNTIME_DIR`, cannot reach it.
- `--eval-read-only` refuses a form whose head names a registered command or a definition;
  it is advisory (documented as such) and exists to protect against accidents, not attackers.
- The deadline protects the loop from `(loop)`; it cannot make an interrupted mutation safe,
  so forms are expected to be short.  A form that runs long is interrupted and answered with
  the error, and the session keeps its state -- including whatever the form had changed.

## 5. Configuration (D11, D141)

**Status (D139, D141, D183, D188).**  Implemented and tested: the evaluated Lisp config in
`COPPICE-USER`, the section macros, the safe reader's checker (`--check-config`), the
schema and atomic application, hooks, advice, the plugin loader and `plugin-unload`,
`define-command` and `(commands)`, `reload-config` with SIGHUP and a file-watch trigger,
section-by-section diffing on reload, `(rule ... :reapply t)` and `--debug-config`.  What
is not done is listed in §5.5.

### 5.1 The file is Lisp, the way init.el is

**Which file.**  A session with no `--config` reads, in order: `$XDG_CONFIG_HOME/coppice/init.lisp` (usually `~/.config/coppice/init.lisp`); the first `coppice/init.lisp` under `$XDG_DATA_DIRS` (`/usr/local/share:/usr/share` by default); and then the configuration shipped in this tree, `coppice/config/init.lisp` (D190).  The last is a *typical* starting point, not a minimum: a full key map (focus and move by direction, groups by number and by step, making and deleting a group, the layout, the windows and the session), nine workspaces with layouts, gaps and rounded borders, window and layer rules, a bar and wallpaper at startup, and an idle policy that locks.  Copy it to `~/.config/coppice/init.lisp` and edit; the built-in defaults (Alt+Escape, Alt+j/k, Alt+1..9) remain underneath whatever the file says.

`init.lisp` is read and evaluated.  That is the whole configuration model: whatever the
image can do, the file can do -- define a function, redefine one, add a hook, advise a
command, load a plugin, compute a value.  This is the Emacs arrangement, chosen for the same
reason: a configuration language with an escape hatch has the syntax of code and the power
of neither, and a compositor whose state is an image should be as extensible as the editor
whose state is an image.

The declarative sections in §5.2 are macros in `COPPICE.CONFIG`, not a separate language,
so a file that only sets a layout and a few bindings still reads like data and is checked
like it.  `COPPICE-USER` uses `COPPICE.CONFIG` and imports the hooks, advice and plugin
loader from `COPPICE.INIT`.

A section macro records the form it was written as, without evaluating its arguments: in
`(region main :groups ("1" "2"))`, `main` is a *name* and not a variable, which is what
every document above means by a region name.  A section whose parts are computed asks for
the recording explicitly:

```lisp
(defun panel-count () 2)
(record-section (list 'layout :default :master :master-count (panel-count)))
```

Both end up as one form in one list, which the same schema checker reads, so a file may
also wrap a section in `(when ...)` or build it with a helper function.  The evaluated file
and a data file therefore meet the same checks; what differs is only how the forms got
there.

Reading and evaluation are separate steps, and that is what keeps the checker honest:

- **Startup evaluates.**  The ordinary reader runs in `COPPICE-USER`, form by form, before
  the first frame is presented.  A definition or a binding takes effect on the next event.
- **`--check-config` reads without evaluating.**  It uses the safe reader: `*READ-EVAL*`
  NIL, every `#` dispatch macro refused, a 512 KiB size cap, 32 levels of nesting, and line
  numbers.  A top-level form whose head is not a section is code it cannot run, so it is
  skipped and counted (a `define-command` it sees is registered for the length of the
  check, so a binding below may name it); a head one or two edits from a section name is
  still refused as a typo.  It checks the syntax and every declarative form it can see, and
  it says how many forms it did not check.  A clean check means the file is well formed,
  not that it works.
- **A config error at startup is survivable.**  The file is reported, with the form when
  the checker found it, and the session continues on the previous configuration (or the
  defaults), because a compositor that refuses to start over a typo is worse than one that
  starts and says what is wrong.  `--debug-config` lets the condition through instead, so a
  terminal drops into the debugger at the failing form where a backtrace is what you want.

### 5.2 Shape

```lisp
;; ~/.config/coppice/init.lisp
(output "DP-1" :mode '(2560 1440) :refresh 165 :scale 1.0
                :transform :normal :position '(0 0)
                :workspaces ("1" "2" "3" "4"))
(output "HDMI-A-1" :scale 1.5 :position '(2560 0) :workspaces ("5" "6"))

(layout :default :master :master-count 1 :master-ratio 0.6)
(workspace-layout "3" :scrolling)

(gaps :width 8 :margin 12)                       ; the session's spacing, once
(workspace-layout "3" :scrolling                  ; a strip: a new column is half
                  :extent-presets (1/3 1/2 2/3 1) :default-extent 1/2)

(idle :timeout 300 :blank 600 :lock-command ("swaylock" "-c" "101010"))
                              ; any ext-session-lock client: your tool, your flags
(bind "Super+Escape" (lock))

(bind "Super+Return"  (spawn ("kitty")))
(bind "Super+j"       (focus-window :direction :next))
(bind "Super+s"       (split-region :direction :row :ratio 1/2))
(bind "Super+r"       (cycle-extent))            ; a column: a third, a half, all of it
(bind "Super+ScrollDown" (switch-workspace :next))
(bind "Super+ScrollUp"   (switch-workspace :previous))
(bind "Super+Shift+1" (move-window-to-workspace "1"))
(bind "XF86AudioRaiseVolume" (spawn ("wpctl" "set-volume" "@DEFAULT_AUDIO_SINK@" "5%+")))

(keyboard :layout "us" :variant "colemak" :repeat-rate 25 :repeat-delay 600)

(pointer :accel-speed 0.2 :accel-profile :adaptive :natural-scroll t
         :focus-follows-mouse t :focus-delay 0.15)

(cursor :size 24 :theme "Adwaita")               ; the pointer's picture
(drag :modifier :alt)                            ; what a press drags with (Super default)
(env "MOZ_ENABLE_WAYLAND" "1" "GDK_BACKEND" "wayland")  ; every program this session starts
(output "eDP-1" :mode "1920x1200" :scale 1)      ; a panel's size, if not its preferred
(output "HDMI-A-1" :mode "1920x1080" :scale 1 (region main :groups ("1" "2")))

(rule :app-id "firefox" :workspace "2" :layout :master)
(rule :title "Picture-in-Picture" :workspace "media" :float t)
(layer-rule :namespace "waybar" :layer :top :output "*" :exclusive t)

(bind "Super+Shift+w" (launch "waybar"))        ; what a session starts is a binding
```

The section forms are ordinary functions and macros, so a file may be nothing but them, or
mix them with its own definitions; the moment it does more, it is Lisp:

```lisp
(load-plugin "media-keys")

(defun workspace-name (index)
  (if (zerop index) "main" (format nil "~D" index)))

(layout :default :master :master-count (if (wide-screen-p) 2 1))
(bind "Super+Return" (spawn "kitty"))
(bind "Super+1" (switch-workspace (workspace-name 0)))
(bind "Super+r" (rotate-frame :direction :next))
```

A file made only of sections asks for state and sets nothing in motion; one that computes,
defines or loads can do more, and that is the point.
`:spawn` is a command string for `/bin/sh -c`, never Lisp. Binding actions are calls to the
same exported functions the eval channel uses, so a binding, a script and a REPL call are
the same code path.

**Implemented (D139, D149, D157, D188, D190).**  The safe reader refuses every `#` dispatch
macro, caps the file at 512 KiB and a form at 32 levels, and reports the line a form starts
on.  The schema covers `layout`, `workspace-layout`, `region`, `split`, `group`, `output`,
`keyboard`, `pointer`, `cursor`, `drag`, `env`, `gaps`, `decoration`, `rule`,
`layer-rule`, `idle`, `bind` and `record-section`, with
suggestions for
unknown sections and keys and referential checks against the session's workspace names and
the regions and groups the file itself declares; binding actions are checked command forms,
including the ones a file defines with `define-command`.  Evaluation, hooks, advice,
plugins, reload, `(current-config)`, `(config-schema)` and `(commands)` all exist.  What is
not implemented is the three sections this list never had: `device`, `startup` and
`control` -- a startup program is an `add-hook *startup-hook*` with `spawn`, which the
shipped file shows (D190), and the keyboard is the `(keyboard ...)` section rather than a
`(device ...)` entry.

### 5.3 Applying and reloading

```
read and evaluate → collect the sections it registered → validate → resolve references
     → build desired state → diff against current → apply (transaction) → publish
     → run config-reloaded-hook
```

- **Evaluated:** definitions, loads and computed section values are code and take effect
  when the file runs; on reload they are redefined, not rolled back (§5.5).
- **Atomic for state:** output changes go through the same commit path as hotplug
  (`framework.md` §3); failure restores the previous state. A bad reload cannot leave the
  session outputless.
- **Diffed:** unchanged sections are not reapplied, so changing one binding does not
  re-create outputs, restart the idle clock or re-flow windows.  The comparison is by the
  forms and values the file wrote: bindings by their key, modifiers and action form, the
  region tree and layouts by their sections, the layer rules and the idle policy by value.
- **Rules apply to new windows** unless `(rule … :reapply t)` says otherwise, in which
  case applying the file moves the windows the rule names to where it says they belong.
- **Triggers:** `SIGHUP` (reload), `(coppice:reload-config)`, and an edit on disk, which
  a one-second poll of the file's write date notices.  The poll is a stat per second;
  inotify is a descriptor, a watch set and an event queue for the same answer, so the
  cheaper mechanism is the one that is used.  A file that fails to validate is reported
  once (the date is recorded before the attempt) rather than every second.
- **Failure:** the running state stays in force, errors are logged with file and line, and
  the same list is returned by the call.  At startup the session continues on the previous
  configuration (or the defaults) unless `--debug-config` asked for the debugger.

### 5.4 Diagnostics

- `coppice --check-config [path]` validates without starting, exit 1 on error.  A path
  that is Lisp reports the sections it checked and the top-level forms it could not; with
  no path it checks the same file a session would read (§5.1).
- Errors carry `:file`, `:line`, `:form`, `:expected`, `:got`, `:hint`.
- `--debug-config` enters the debugger at a failing form at startup, instead of the default
  report-and-continue; a terminal is where a backtrace helps.
- Warnings (deprecated key, unconnected output, unknown device) do not abort.
- `(coppice:current-config)` and `(coppice:config-schema)` are REPL-inspectable: the running
  image is the source of truth.

### 5.5 Extending coppice: functions, redefinition, hooks and plugins

**Status:** implemented (D141, D183, D188; supersedes D140's opt-in default and D11's
read-as-data default).  What exists: evaluation in `COPPICE-USER`, the six hooks with
`add-hook`, `remove-hook` and `run-hooks`, advice with `advise`/`unadvise`, `load-plugin`
and `plugin-unload`, `define-command` and `(commands)`, and `(coppice:reload-config)` with
SIGHUP, a file-watch trigger and section-by-section diffing.  What does not: an ASDF
system offered from the plugin directory, a sandbox, an early-init file, a package manager
and code rollback.

**One language, a few conventions.**  The file is Lisp.  The section forms are functions and
macros in `COPPICE.CONFIG`, and `COPPICE-USER` uses that package and `COPPICE`, so a file may
be any mix of:

- `(layout ...)`, `(workspace-layout ...)` and `(bind ...)`, which register the same checked
  data the declarative style describes;
- `defun`, `defmacro`, `defmethod`, `setf`, loops and condition handling, with definitions
  living in `COPPICE-USER`;
- `(load-plugin "name")`, which loads `$XDG_CONFIG_HOME/coppice/plugins/name.lisp` into
  `COPPICE.PLUGIN/NAME`.  `*plugin-path*` is the load path; `load` and `require` are the
  other ways in, and an ASDF system placed in the plugin directory loads with
  `(asdf:load-system ...)`.  There is no package manager: a plugin is a file, a package and
  a contract, not an archive entry.

**Hooks.**  Events the compositor raises have hook variables, named with a `-hook` suffix,
and `add-hook` (`:append` for order), `remove-hook` and `run-hooks` work on them.  The hooks
are `*startup-hook*`, `*config-reloaded-hook*`, `*window-mapped-hook*`,
`*window-closed-hook*`, `*workspace-switched-hook*` and `*focus-changed-hook*`.  A hook is
how a plugin reacts to a window without redefining the function that placed it.

The events are wired with the same `advise` a file gets: `cf:on-new-toplevel` for a mapped
window, `cf:focus-surface` for a focus change, `coppice:switch-workspace` for a group
switch, and the group's own `workspace-remove-window` for a window leaving it.  A hook
function that signals is logged and the others still run, so one broken reaction cannot
take the rest with it; `add-hook` keeps a function in a hook at most once, which is what
makes a reload's repeated `add-hook` harmless.

**Advice.**  `(advise 'coppice:switch-workspace :around ...)` wraps a named function with
`:before`, `:after` or `:around` code, and `unadvise` removes it.  One piece of advice per
position: advising the same position again replaces what was there, which is what a reload
of the same file means, and `unadvise` gives the original function back.  Advice is for changing the behaviour
of a function you do not own, including a built-in command.  For a documented generic, a
`:before`, `:after` or `:around` method is the Lisp way and is preferred; advice is for the
plain functions and commands that have no method dispatch.  It composes with redefinition in
the obvious, documented way: redefining the advised function replaces the wrapper, so advice
is applied after the definition it wraps, or re-applied on reload.  The stable targets are
registered commands and documented generics; advising an internal function is at your own
risk.

**What an extension may do.**  The four named extension points from D140 remain:

- **Define commands.**  `(define-command volume-up (&optional (step 5)) "Raise the volume
  by STEP." ...)` defines an ordinary function -- in `COPPICE-USER`, so a plugin defines it
  in its own package -- and registers its name, arity, keyword options and docstring, so
  `(commands)` lists it and `(bind "XF86AudioRaiseVolume" (volume-up 3))` is checked before
  it runs.  A command is callable from a binding, the eval channel, a REPL and another
  command: one path, no registry protocol (D14).  `(commands)` answers a list of plists
  with `:name`, `:function`, `:doc`, `:arguments`, `:keys` and `:user`.
- **Define a layout.**  Subclass `coppice:layout`, specialize `layout-frame-rects` (and,
  when it differs, `layout-insertion`, `layout-display` or `layout-boundaries`), and
  register a name with `coppice:define-layout`; the name is then a `(layout ...)`
  section's `:type`, and `--check-config` learns it from the `define-layout` form it
  sees.  The geometry is arithmetic, so it is testable without a screen.  §5.7 is the
  whole story, and the shipped example plugin carries one.
- **React through hooks and advice** instead of patching a function that already has a name.
- **Redefine a built-in function or method**, including `coppice:focus-window` or a layout
  method.  It is supported and it is how the compositor itself is developed; policy is
  called through symbols between dispatches, so a redefinition takes effect on the next
  event.  A different lambda list works where the call sites still fit and fails where they
  do not.  Redefinition is the last resort; a command, a hook or a layout is what to write
  when the behaviour has a name.

**The extension API, in one table.**  Everything a configuration or a plugin may rely on
is exported from one of three packages: `COPPICE.CONFIG` holds the section macros,
`COPPICE.INIT` the hooks, advice and plugin loader, and `COPPICE` the compositor -- its
queries, its commands and the layout protocol.  A plugin's package uses `CL`,
`COPPICE.CONFIG` and `COPPICE.INIT`, so `COPPICE` is written with its prefix there, and a
configuration evaluated in `COPPICE-USER` is the same.  Anything not in this table is
internal and moves between releases; the four extension points above are the promise.

| To | Call | Package |
|---|---|---|
| describe the session | `layout`, `workspace-layout`, `region`, `split`, `group`, `output`, `decoration`, `rule`, `layer-rule`, `bind`, `idle`, `keyboard`, `pointer`, `gaps`, `cursor`, `drag`, `env`; `section`; `record-section` | `coppice.config`, `coppice.init` |
| define a command | `define-command`, `commands` | `coppice.init`, `coppice` |
| react to an event | `add-hook`, `remove-hook`, `run-hooks`, and the six `*...-hook*` variables | `coppice.init` |
| change a function you do not own | `advise`, `unadvise`, `advised-p` | `coppice.init` |
| load another file | `load-plugin`, `plugin-unload`, `*plugin-path*` | `coppice.init` |
| define a layout | `layout` (the class), `layout-frame-rects`, `layout-insertion`, `layout-display`, `layout-boundaries`, `define-layout`, `register-layout`, `layout-types`, `layout-documentation`, `make-layout` | `coppice` |
| build geometry for a layout | `inset-rect`, `split-rects`, `tile-sizes`, `cascade-rect`, `clamp-frame-rect`, `pair-frames-with-rects` | `coppice` |
| read the model | `workspaces`, `workspace-name`, `workspace-windows`, `workspace-frames`, `workspace-shown-windows`, `workspace-layout-setting`, `workspace-focused`, `focused-window`, `window-context`, `current-config`, `config-schema` | `coppice` |
| drive the session | `focus-window`, `move-window`, `switch-workspace`, `move-window-to-workspace`, `set-layout`, `cycle-layout`, `adjust-master-ratio`, `cycle-extent`, `maximize-window`, `minimize-window`, `close-window`, `overview-toggle` | `coppice` |
| start a program | `spawn`, `spawn-command`, `program-found-p` | `coppice.init` |

`layout-rectangles` is deliberately not in the required set: it is the count-based
arithmetic the built-in policies also implement so their geometry can be tested without a
group.  A policy needs one method, `layout-frame-rects`.

**When it runs.**  Command-line flags choose what must exist before anything else -- the
output, its size, the workspace count -- and the session is created first.  The file is then
evaluated form by form, its recorded sections checked, and applied; `startup-hook` runs once
the session can draw and the configuration is in force.  A definition takes effect on the
next dispatch.

**Errors and reload.**  A form that signals is reported with file and line; the session
continues on the previous configuration (or the defaults) unless `--debug-config` asked for
the debugger.  `reload-config` re-evaluates the file and reapplies the sections:
declarative state is diffed, applied and rolled back on failure, while definitions are
redefined and a definition the new file no longer contains stays in the image until restart.
That asymmetry is deliberate (D140): loading code into a throwaway package and swapping it
would break every closure and binding that captured the old one, so it would be a rollback
that does not roll back.  A reload evaluates under a fresh generation and removes the
previous load's hooks and advice, so a file that repeats `(add-hook ...)` has one copy of
it; a failed load removes the new generation's hooks, while the definitions and advice it
made stay, because code applies as it is evaluated.  `(plugin-unload "name")` removes the
hooks, advice and commands a plugin installed and deletes its package; definitions nobody
registered stay, and a layout it registered stays in the registry, the same asymmetry.

**Security.**  The config is trusted local code with the compositor's authority, the way
`init.el` is.  The boundary is the file's ownership and the user's own home directory, not a
sandbox.  `--check-config` is the guarded path: it reads with the safe reader, checks the
declarative forms it can see, evaluates nothing, and says so.  The eval channel remains
separately opt-in and authenticated (§2.2).  A file pasted from a wiki is code; the answer to
that is a checker and a recoverable startup, not a different language.

**Not built.**  No sandbox, no early-init file, no package manager, no code rollback, and no
evaluation during `--check-config`.

### 5.6 The window model: regions, groups, frames (D142-D157)

Four objects decide where a window goes, and each one owns one question.  They are worth
knowing before writing a configuration, because every binding eventually names one of them.

**Output -> regions.**  An output's area is a tree of regions.  A region is a rectangle with
its own grouping model, its own ordered set of groups, one selected group, and its own
layout; a region split divides a rectangle between two regions by direction and ratio.  A
layout therefore belongs to a region rather than to a screen: an ultra-wide monitor can run
dwindle on the left and floating on the right at the same time, each with its own groups
(D143).  Today an output has one region; `SPLIT-REGION` makes two.

**A region's grouping model -> what a group means.**  A region is `:desktops` or `:tags`
(D142):

- `:desktops` -- conventional virtual desktops.  A client is in one group of the region;
  selecting another group hides it, and assigning it to a second group moves it.
- `:tags` -- a tag set, in the StumpWM / `dwl` / `mango` sense.  A client may be in several
  groups of the region at once and is arranged differently in each; selecting a group shows
  every client that carries it.

Both are the same membership relation, and `:desktops` is `:tags` plus the rule *no client in
two groups*, so the frames, layouts, overview and single-display rule are shared code.  The
choice is per region, so one half of a split screen can be tags and the other desktops.  The
old names are kept: a group is still a `WORKSPACE` in the code and in `workspace-layout`,
which is what a group was called before the tag case made "workspace" the wrong word for it.

**A region's group set is fixed or alive.**  `:fixed` (the default) decides the groups when
the region is made and keeps every one of them, empty or not -- nine empty desktops waiting
is a legitimate configuration.  `:dynamic` creates a group when a launch needs one, always
keeping an empty group after the selected one, and removes a group once its last client has
gone -- except the group being shown and never below `:minimum` groups.  The two habits
people ask for are the same knob seen from either end: a dynamic region whose minimum is
nine starts with nine empty groups and then follows the clients (D147).

**A group arranges frames.**  A frame holds a stack of clients with one shown: one client is
an ordinary window, two or more are tabs, and zero is an **empty slot** (D144).  An empty
frame is real: a user splits an empty frame into two, chooses one, and the next launch fills
it instead of going wherever the layout would have put it.  Where a client goes with no
chosen frame is the layout's answer -- appended in layout order for master/stack, split off
the focused frame with alternating axis for dwindle, cascaded for floating.

**A client is displayed once.**  Every client's memberships live in one region, and a region
selects one group, so a client cannot appear twice across any number of outputs; the rule is
kept in the one function that changes membership rather than checked afterwards (D145).  That
is what makes a drag between layouts safe, and it is the reason a tag set cannot be shared
between two regions: a client answers to tags in the region it was assigned to.

**The overview is a view.**  `(overview)` returns one entry per client per group it is in:
client, region, group, frame, rectangle, and whether it is the displayed one.  The rectangles
come from running each group's layout over its region, so a tag client appears twice at two
different places with exactly one entry displayed, and a group that is not selected still
reports where its clients would be.  `(overview-frames)` adds the empty frames, which are the
drop targets.  `(overview-select entry)`, `(overview-move entry region :group g :frame f)`
and `(overview-close entry)` are the click, the drag and the close; the drag is
`ASSIGN-CLIENT`, so the single-display rule is what a drag obeys (D146).

**The overview is drawn, and it is modal while it is up.**  `(overview-toggle)` -- or
`(overview-show)` and `(overview-hide)` -- covers the screen with a grid of tiles, one tile for
every group of every region, including the groups that are not on screen: that is the point of
opening it, since a region's other group is otherwise a switch away.  Inside a tile the group's
own arrangement is scaled to fit, each frame is a rectangle, an empty frame is a rectangle and
nothing else, and a window's frame carries a snapshot of its picture with a label strip above
it naming the region and group.  A frame with several windows draws a strip of tabs along its
bottom, one segment per window with that window's title, the shown one marked -- and a press
on a segment chooses that window, so a stack's other tabs are visible choices rather than
keyboard-only ones.  A frame with one window puts its title over the picture instead; a frame
too small for a readable strip or title gets neither, because an ellipsis is not a name.
While it is up the overview owns the keyboard and
the pointer: Tab and j/k walk every client, h/l jump to the next tile with a client, Return
chooses the window under the ring, `c` closes it, Escape hides the overview, and a key it does
not use is swallowed rather than typed into a window the person cannot see.  The pointer
presses and releases are its too: a click chooses the picture it landed on, a drag of more than
four pixels carries the window to the frame under the pointer (a drop into another region is a
membership change, so the single-display rule applies), and a drag also carries the window's
footprint under the pointer, while the drop ring says where it would land.  A press on a
frame's close box asks the window to close, and a click on the background closes the overview.
Every tile is built from the model when the overview opens, so it cannot disagree with the
screen, and the pictures are snapshots taken then -- a window dragged to another tile is the
picture the person picked up.  A window that closes while the overview is up rebuilds it
instead of taking it away: the picture of the window that has gone is removed, and the ring
stays on the window it was on or on the same position when that one has gone (D161, D206).

A configuration describes the tree with three sections: a `region` for a leaf, a `split`
that joins two operands, and a `group` that names a group of a region and may give it its
own layout.  A region is placed by the split that names it rather than by a rectangle of its
own, so the screen's division is the same tree the compositor resizes when the output
changes size, and a split still has no gap (D143).  The sections may appear in any order;
the tree is checked once the whole file has been read.

An `(output ...)` block holds one output's share of those sections, so two screens can be
divided differently (D162).  Its one argument is the output's name -- a DRM session names its
output after the connector it programmed, `eDP-1` or `HDMI-A-1`, and a headless or nested
session calls it `output-1` -- and its body is checked as that output's one tree, by the
same rule a whole file obeys:

```lisp
(output "eDP-1"                                   ; the laptop panel
  (region main :groups ("1" "2" "3"))
  (region aux :layout :dwindle)
  (split :row 0.7 main aux))

(output "HDMI-A-1" (region main :groups ("1" "2") :layout :scrolling))
```

A block may also name the screen itself before its tree: `:mode` is the output's size in
layout coordinates and `:scale` is how many device pixels each of them is, so `:mode
"1920x1080" :scale 2` asks a 4K panel for its own 3840x2160 mode and lays it out as 1920 by
1080.  A block with settings and no sections names only that, which is how one file can set
a laptop panel's mode without also writing its tree.  The mode is programmed when the file
is applied, which for a panel means one more modeset after the session's first; a mode the
monitor does not offer is logged and the screen keeps the one it has.

**A `(cursor ...)` section names the pointer's picture.**  `:size` is the picture's side in
layout pixels and `:theme` an X cursor theme -- a directory under `$XCURSOR_PATH`,
`~/.icons`, `$XDG_DATA_HOME/icons` or a directory in `$XDG_DATA_DIRS/icons`.  The files are
the Xcursor ones a toolkit asks for (`left_ptr`, `sb_h_double_arrow`, `xterm`), read by
`cf.backend.xcursor` without a library, and the picture is chosen for the output's scale: a
24-pixel cursor on a 2x screen uses the theme's 48-pixel art, so the renderer is never asked
to enlarge a cursor.  A name the theme does not carry, or a file that cannot be read, falls
back to the compositor's own 16-pixel tables, scaled to `:size` -- a missing cursor file is
a preference not met, not an error the session has to survive.  The size applies to every
picture the compositor draws: the arrow, the resize arrows, and the shapes `cursor-shape-v1`
lets a client name.

```lisp
(cursor :size 24 :theme "Adwaita")   ; 16 pixels and the built-in art without a section
```

**A `(drag ...)` section names the modifier a press drags with.**  The gesture is a
modifier and the left button: inside a floating window it moves it, on its edge or corner it
resizes it, and within a few pixels of a region split's line it resizes the two sides.  The
modifier is Super unless the section says otherwise, because the built-in key map uses Alt
and a pointer gesture should not share a modifier with the keys that walk windows and
groups.  A session nested inside a compositor that takes Super -- or on a keyboard with no
Super key -- names another one instead of losing the gesture.  The same modifier draws the
resize arrow while it is held over a line or an edge, so what the pointer says and what the
press does cannot disagree.

```lisp
(drag :modifier :alt)   ; :super (the default), :alt or :ctrl
```

**An `(env ...)` section names the environment every program the session starts is given.**
It is a list of NAME VALUE pairs, checked when the file is read: a name is letters, digits
and underscores not starting with a digit, each name appears once, and a value is any
string.  The variables are the *session's*, not the process's -- `spawn`, the lock launcher
and everything they start (a bar's own children included) get them, and `coppice`'s own
environment is left alone.  It exists because a toolkit that would rather speak X11 has to
be told otherwise, and a compositor with no Xwayland is a session where the wrong default
means the program cannot run:

```lisp
(env "MOZ_ENABLE_WAYLAND" "1" "GDK_BACKEND" "wayland"
     "QT_QPA_PLATFORM" "wayland;xcb" "SDL_VIDEODRIVER" "wayland")
```

The session's own `WAYLAND_DISPLAY` and `XDG_RUNTIME_DIR` are set last, so a file cannot
point a child at the wrong socket by accident.  A program started from another terminal --
not by this session -- does not see them.

A tiled window's rectangle is the layout's, so a client that asks to move or resize itself
while it is tiled is refused rather than dragged out of its frame: the request is logged and
the arrangement keeps the geometry.  A floating window is unaffected -- the drag is written
into the frame's rectangle on release -- and a drag of the compositor's own bar or a
boundary is the same gesture.

With no `(output ...)` block the top-level regions are one tree that describes every output,
as before; a file may not describe trees both ways, because this dialect has one answer per
output, though a settings-only block may sit beside the one tree.  An output
the file does not name keeps a one-region screen with the groups it already had, so a file
written for a docked machine still starts on a laptop.  A rule may name an output, and its
region then means that output's region:

```lisp
(rule :app-id "mpv" :output "HDMI-A-1")             ; play on the big screen
(rule :app-id "org.gnome.Nautilus" :output "eDP-1" :region "aux")
```

**A `(pointer ...)` section names what the mouse does.**  Its device keys are libinput's
own: `:accel-speed` is a number from -1 to 1 with 0 the device's speed, `:accel-profile` is
`:flat` or `:adaptive`, and `:natural-scroll` decides the scrolling direction for every
pointer that can scroll -- without that key a touchpad scrolls with the content and a wheel
keeps libinput's direction, so a mouse is not inverted just because the laptop has a
touchpad.  The settings reach the mice open now and the ones plugged in later, and a key a
section leaves out is each device's own answer, which is why `:natural-scroll NIL` means
"the other way" rather than "whatever the device does".

```lisp
(pointer :accel-speed 0.2 :accel-profile :adaptive :natural-scroll t
         :focus-follows-mouse t :focus-delay 0.15)
```

`:focus-follows-mouse` moves the keyboard to the window under the pointer, and `:focus-delay`
is how long the pointer must rest before it does, so a pointer crossing the screen does not
collect every window on the way.  Following the mouse never raises a window: a press still
decides the stacking, so the window with the keys and the window on top can be different,
which is what a hand that stays on the mouse expects.

```lisp
;; Two arrangements on one screen: dwindle left with desktops, floating right with tags.
(region :left  :grouping :desktops :lifecycle :fixed
        :workspace-count 5 :layout :dwindle)
(region :right :grouping :tags :lifecycle :dynamic :minimum 1
        :groups ("code" "web" "chat" "media") :layout :floating)
(split :row 0.5 left right)

;; Three regions: a strip on the left and the first tree nested in the rest.
(region :console :groups ("term") :layout (:stacking :step 32))
(region :code :groups ("src") :layout :dwindle)
(split :row 0.25 :console (split :column 0.6 :left :right))

(group left web :layout (master-stack :master-count 2))   ; a group's own layout wins
(group left code :layout :scrolling :column-width 1200)
(workspace-layout "chat" :master :master-count 2)         ; by group name, on every side
(layout :default :scrolling)                              ; a region with no :layout
(bind "Super+o" (rotate-frame))
```

- A name may be a keyword, a symbol or a string and is matched case-insensitively, so
  `:left`, `left` and `"left"` are the same region.
- `:groups` names the groups and decides how many there are; `:workspace-count N` is the
  numbering shorthand; a region with neither has one group, called "1".  A `(group ...)`
  section adds the group it names when the region does not have it, so groups may be
  declared one at a time instead of listed once.
- A region's layout is `:layout` -- a type, or a form `(:dwindle :gaps 8)` -- merged with
  the layout keys written on the section; where both name a key, the one on the section
  wins.  Layout options without a `:layout` are refused rather than guessed at.
- The most specific layout wins: a `(group ...)` for that group, then a
  `(workspace-layout ...)` for its name, then the region's `:layout`, then
  `(layout :default ...)`, then the built-in one.
- `(gaps ...)` is the session's spacing: `:width` is the space between neighbouring
  frames and `:margin` the space between the outer frames and a region's edge, and every
  layout that names neither takes them.  A layout that names one -- `(region left :layout
  :dwindle :gaps 2)`, or a `(group ...)` with its own `:margin 0` -- keeps it, so one line
  spaces the screen and the exceptions stay exceptions.  Editing the section re-spaces the
  groups already arranged; a group added later inherits from the region's layout.
- The tree is checked as a whole: every declared region must be placed exactly once, a
  split may only name a region the file declares, and the split sections must join into one
  tree.  A split's operands are region names or nested splits, which is how three regions
  become one tree.
- Every output gets its own region objects, sized to that output.  A file with no
  `(output ...)` block divides every output the same way; a file with blocks divides each
  named output its own way and leaves an unnamed one on a one-region screen.
- A `:dynamic` region prunes as D147 says, and a group declared by `:groups` or `(group ...)`
  is a seed like any other: it can be removed once it is empty, unselected and above the
  minimum.  A region that must keep an empty group needs a larger `:minimum`, or `:fixed`.
- Applying a tree to a session that already has clients moves each client to the group of
  the same name in the region of the same name, and closes nothing.  Applying a
  configuration with no region tree leaves the current one alone, because structure is
  configuration and the session no longer holds the description it started with.

**A window rule names a window and where it goes.**  A `(rule ...)` section matches a new
window on what its client says about itself -- `:app-id`, the application id, and `:title`,
what the window calls itself -- and says where it belongs:

```lisp
(rule :app-id "firefox" :workspace "2" :layout :master)
(rule :title "Picture-in-Picture" :workspace "media" :float t)
(rule :app-id "org.gnome.Nautilus" :region :right :workspace "files")
```

`:region` sends the window to a named side of a split even when another region has the
keyboard, which is the point of writing a rule, and `:output` sends it to another screen --
the region name is then looked up on that output, so two outputs may each have a `main`.  An
output or region name the session does not have is ignored; the first rule in file order that matches
decides and a later one never overrides it, so a specific rule belongs above a general one.
`:workspace` names a group of the destination region and falls back to the group the region is
showing; `:layout` is given to that group, which is per-group state, so the next window the rule
sends there is arranged the same way; `:float t` puts the window in a floating frame of the
group instead of a tile, and `:size` gives that frame the size the rule names -- `:size
"800x600"` or `:size (800 600)` -- so a dialog opens at the size it is meant to have.  A rule
with a size must also say `:float t`: a tiled window's size is the arrangement's, and the
checker says so rather than accepting a key that could never apply.  Both matchers compare the
whole string case-insensitively -- there are
no patterns yet -- and a rule must give at least one of them, because a rule that names no
window would take every launch.  A name the running tree does not have is ignored rather than
refusing the launch, so a rule that outlives a configuration change still places the window.  A
rule is about a **new** window unless it says `:reapply t`, in which case applying a
configuration puts the windows it names where it says -- the same region, group, layout, float
and size a launch gets -- with the keyboard left where it was (D157, D188, D207).

**A layer rule names a layer surface and the layer it is drawn in.**  Layers are not
windows and do not map, so their placement has its own section: a `(layer-rule ...)`
matches the namespace a client asked the layer shell for and puts it in one of the four
layers the protocol defines:

```lisp
(layer-rule :namespace "waybar" :layer :top)
(layer-rule :namespace "swaybg" :layer :background)
```

The namespace is the client's own string, compared exactly and case-sensitively, and the
first matching rule wins.  A surface no rule names keeps the layer it asked for.  The layer
is read at the moment of stacking and of the usable-area arithmetic, so a rule also decides
which side of an ordinary window the surface is on (D180).

Three more keys make a rule about one output and one policy (D189):

- `:output` names a connector (`"DP-1"`); omitted or `"*"` is every output.  Two bars with
  one namespace can then be configured differently, and the comparison is against the
  output the surface is actually on.
- `:exclusive` decides whether the client's exclusive zone counts: absent or `t` honours
  it, `nil` ignores it, so a panel that draws over the layout instead of beside it
  reserves nothing.
- `:hide t` is smart hide: while a visible window on the surface's output is fullscreen,
  the bar is hidden and its zone stops counting, so the fullscreen window gets the whole
  output; the bar returns when fullscreen ends.  A fullscreen window in a hidden group
  hides nothing.

The two policy answers are framework generics
(`effective-exclusive-zone`, `layer-surface-hidden-p`) that the usable area, the
placement and the arrangement all read, so a hidden bar's pixels and its reserved space
change together.

**A bar's exclusive zone shrinks the layout.**  An `exclusive` layer surface anchored to an
edge reserves that edge, and this compositor's region tree is rebuilt around the area that
is left: tiling, the floating cascade and a fullscreen window all stop at the bar instead of
going under it.  A window that is fullscreen therefore fills the usable area -- the bar stays
visible -- which is a policy choice and not the protocol's (D180).  The zone is the
protocol's number plus its margin, and a corner-anchored surface reserves nothing, as the
spec says.

**A floating frame is outside the tiled tree.**  A group's frames are the tree a layout
divides plus any floating frames, which the layout never sees: a floating frame keeps its own
rectangle and sits over the tiles.  A floating window starts at the size its client asked for
-- the buffer it committed, bounded by its `min`/`max` size hints -- at the region's corner,
and each one after that is cascaded a little further in.  Super and the left button inside it
moves it; within eight pixels of an edge or a corner it resizes from there, with the opposite
edges held still, the rectangle clamped inside the region and no side below 64 pixels.  The
window keeps the keyboard, but the slot the next tiled launch fills stays where the user was
working, so a monocle keeps showing its tile with the dialog above it.  A client that moves
itself from a title bar it drew (`xdg_toplevel.move`) or asks to be resized ends as the same
rectangle, so the drag is not undone by the next layout pass.  Closing the floating window
takes its frame with it, because the frame was made for that client and has no slot to keep
(D156, D158).

**Dragging a boundary.**  Super and the left button within five pixels of a line starts a
drag: motion writes the line's ratio and the screen follows, and the release leaves the
line where it is.  Two kinds of line are draggable, and they are the two the model can
answer for: a **region split** divides the screen and every layout on both sides follows
it, and a line **inside a group** belongs to that group, so the policy says where its lines
are (`LAYOUT-BOUNDARIES`): dwindle's frame splits, master/stack's column divider while a
stack exists, and the focused column's right edge in scrolling.  A policy with nothing to
divide answers nothing, so a press on its boundary stays the client's.  The modifier is
required because a split has no gap -- a line is the edge of a client's rectangle -- so a
bare press there belongs to the client.  The same gesture on a **floating window** moves it,
or resizes it when the press is on an edge or a corner; a floating window is drawn over the
tiles, so it hears the press before a line behind it.  The pointer says so while Super is
held: a double arrow on a line's axis, the diagonal at a floating window's corner, a
four-way arrow on its body, and an arrow everywhere else -- a shape only while the gesture
would happen, because without the modifier the press is the client's (D159).  A region split's ratio is not saved: a region tree
is configuration, so a restart rebuilds the division from the file (D150-D152).

The keyboard does the same two things, with the drag's own arithmetic.  `move-floating` and
`resize-floating` act on the focused window when it is floating: a move translates it, and a
resize moves the edge the direction names (`:up` is the top edge) while the opposite edges stay
put, so a negative step pulls that edge in.  The step is eight pixels by default -- the distance
at which the pointer would be said to be on the edge -- and a nudge that brings the moving
edge within that distance of the region's edge, another window's edge or a grid line lands
on it while moving towards it: the edge ends flush against a neighbour, in line with one, or
on the grid, so one press reaches the line without counting pixels.  A window's edge and the
region's edge win over the grid, so a window that has a neighbour to line up with does that
first.  `:grid` names the grid's step, `:step` the distance, and `:snap nil` moves by exactly
the step every time.  A tiled window is left alone rather than refused, so the same keys are
harmless in a group of tiles.  A pointer drag does not snap: a continuous gesture that jumps
fights the hand, while a discrete one that lands helps it (D160, D202).

```lisp
(bind "Super+Escape" (end-grab))   ; the drag's own way out; not bound by default
```

A binding names a command and its arguments, positionally and by keyword:
`(rotate-frame :direction :next)`, `(split-region :direction :row :ratio 1/2)`,
`(focus-window :direction :previous)`, `(switch-workspace "3")`, `(quit)`.  A region, a
group and a step are how a key says where and how much: `(switch-workspace "code" :region
:left)` shows a group on the side of a split a binding names, and `:output` says which
screen that region is on -- `(switch-workspace "code" :region "left" :output "HDMI-A-1")`
-- because two outputs may both call a side "left".  With no `:region` the output's primary
region is meant, so `(switch-workspace "code" :output "HDMI-A-1")` shows a group on the
second monitor without knowing how its tree is divided.  A file that describes its outputs
with `(output ...)` blocks is checked pair by pair: the region must be one that block
declares, and a block with only settings gives its output one region with no name to reach.
`(adjust-master-ratio -0.05)` or `(resize-column 40)` move a divider's value by a step,
clamped to the range the layout accepts, and `(move-floating :left :step 24)`,
`(resize-floating :right :snap nil)` or `(move-floating :left :grid 16)` nudge a floating
window (D160, D202).  The commands a binding may call are `quit`,
`switch-workspace`, `focus-next-window`, `focus-previous-window`, `focus-window`,
`move-window`, `move-window-to-workspace`, `create-workspace`, `delete-workspace`,
`set-layout`, `cycle-layout`, `rotate-frame`, `split-region`, `resize-column`,
`adjust-master-ratio`, `consume-frame`, `expel-frame`, `end-grab`, `move-floating`,
`resize-floating`, `overview-toggle`, `toggle-maximized`, `minimize`, `unminimize`,
`close-window`, `kill-window`, `move-to-scratchpad`, `scratchpad-toggle` and `spawn`; each
declares the arguments
and the keys it takes, and a
region name is checked against the regions the file declares, as a group name is against
the groups (a number is an index, and `:next` or `:previous` steps from the group shown).

`(focus-window :direction :left)` focuses the window whose frame is nearest that way on
screen -- the window above a stack, not the tall master beside it, because the neighbour
has to overlap the focused window across the direction as well as lie beyond it -- and
answers nothing when there is nothing there.  `(move-window :direction :left)` swaps the
focused window's frame with that neighbour, so the window travels with its tabs and its
maximized state and the keyboard stays on it; a floating frame has no slot in the tree and
is moved by `move-floating` instead.  `(move-window-to-workspace "2")` files the focused
window into group 2 and follows it, `:follow nil` leaves the screen where it was, and in a
`:tags` region the command adds a tag rather than moving the window out of one.
`(create-workspace)` adds a group -- named with the first free number unless `:name` says
otherwise -- and shows it, `:select nil` makes one without stealing the screen, and
`(delete-workspace)` removes an empty group and refuses one that still holds windows.
`(set-layout :dwindle)` gives the group a policy and keeps the gaps and margin in force;
`(cycle-layout)` steps through the registry and skips a name that builds the policy already
running, so a key press always changes the geometry.  `(toggle-maximized)` fills
the focused frame's group area with the window and hides the rest, `(minimize)` takes the
focused window out of the arrangement without closing it, and `(unminimize)` puts the most
recently minimized window of the group back -- a bar's activate does the same for the
window it names.  `(close-window)` asks the focused window's client to close and
`(kill-window)` ends that client's connection, which no client can ignore;
`(move-to-scratchpad)` keeps the focused window out of every arrangement and
`(scratchpad-toggle)` shows it as a floating frame centred over the selected group, or
hides it again.  Everything else in the image is still reachable from the
REPL, which is the same call without the binding in front of it.

**The default key map.**  `coppice/config/init.lisp` is the fallback configuration, so its
bindings are what a session has out of the box when no user file exists (D190, D191).  The
built-in Alt map (Alt+Escape quits, Alt+j/k focus, Alt+1..9 show a group) stays underneath
it, and a bind for the same key replaces the built-in one; the shipped file restates the
Super commands it shares with the built-in set so that it reads as one map rather than
half of one.

| Keys | Command | What it does |
|---|---|---|
| `Super+Return` | `(launch "kitty")` | the terminal the file names |
| `Super+q` / `Super+Shift+q` | `close-window` / `kill-window` | ask a client to close / end its connection |
| `Super+Left` `Down` `Up` `Right`, `Super+h` `j` `k` `l` | `(focus-window :direction ...)` | focus the window that way on screen |
| `Super+Tab` / `Super+Shift+Tab` | `focus-next-window` / `focus-previous-window` | walk the group's windows in layout order; on a frame's tabs, that cycles them |
| `Super+Shift+Left` `Down` `Up` `Right`, `Super+Shift+h` `j` `k` `l` | `(move-window :direction ...)` | swap the focused window's frame with its neighbour that way |
| `Super+Alt+Left` `Right` `Up` `Down` | `(move-floating :direction ...)` | nudge the focused floating window; a nudge that reaches another window's edge or the region's edge lands on it |
| `Super+Alt+Shift+Left` `Right` `Up` `Down` | `(resize-floating :direction ...)` | resize the focused floating window from that edge, with the same snapping |
| `Super+1` ... `Super+9` | `(show-group "N")` | show workspace (or tag) N |
| `Super+Shift+1` ... `Super+9` | `(move-to-group "N")` | file the focused window there; in a tag region it adds a tag |
| `Super+bracketleft` / `Super+bracketright` | `(switch-workspace :previous)` / `:next` | step a group, wrapping |
| `Super+Shift+bracketleft` / `bracketright` | `(move-window-to-workspace :previous)` / `:next` | take the focused window a group back or forward |
| `Super+Shift+n` / `Super+Shift+c` | `create-workspace` / `delete-workspace` | a group in / an empty group out |
| `Super+t` / `Super+Shift+t` / `Super+Shift+f` | `cycle-layout` / `(set-layout :master)` / `(set-layout :floating)` | the group's layout |
| `Super+r` / `Super+Shift+r` | `cycle-extent` / `(cycle-extent :direction :previous)` | a scrolling column's width, one preset forward or back |
| `Super+Ctrl+h` / `Super+Ctrl+l` | `(adjust-master-ratio -0.05)` / `0.05` | move the divider |
| `Super+m` / `Super+n` / `Super+Shift+m` | `toggle-maximized` / `minimize` / `unminimize` | a frame fills the area / a window leaves it / comes back |
| `Super+minus` / `Super+Shift+minus` | `scratchpad-toggle` / `move-to-scratchpad` | the scratchpad |
| `Super+o` | `overview-toggle` | the grid of groups |
| `Super+Escape` | `lock` | start the lock client now |
| `XF86AudioRaiseVolume` / `XF86AudioLowerVolume` | the file's `volume` command | `wpctl` by one step |
| `Super+ScrollDown` / `Super+ScrollUp` (and `ScrollLeft`/`ScrollRight`) | `(switch-workspace :next)` / `:previous` | the wheel with a modifier is a key |

**A scroll is a binding too.**  A wheel notch or a touchpad flick is named `ScrollUp`,
`ScrollDown`, `ScrollLeft` or `ScrollRight`, and `(bind "Super+ScrollDown" ...)` puts a
command under it in the same table the keys use -- so it is checked, reloaded and replaced
like any other binding.  One gesture is one command: the first event runs it and the ones
that follow inside 150 ms are consumed without running it again, which is what makes one
flick one step through the groups instead of thirty.  A scroll with no modifier held, or
one whose modifiers match no binding, is the focused client's, so ordinary scrolling is
untouched.

The digits are tolerant on purpose: the number of groups is a command-line choice
(`--workspaces`), so the file's `show-group` and `move-to-group` look the group up and do
nothing when the session has fewer.  A session that starts with fewer groups therefore
starts -- a shipped file that refused to load because group 9 was missing would be a worse
default than a key that does nothing.  `Super+Shift+n` also replaces the built-in
unminimize binding, which the file moves to `Super+Shift+m`; Super and Alt together are left
for a floating window, because Super with an arrow already moves the tiled one.

What exists today (D142-D162): the model, the commands and the configuration.  `(screens)`,
`(workspaces)`, `(overview)`, `(overview-frames)`, `(split-region ...)`,
`(workspace-split-frame ...)`, `(workspace-focus-frame ...)`,
`(workspace-add-window group client :frame frame :float t)`, `(workspace-tiled-frames ...)`,
`(workspace-floating-frames ...)`, `(rotate-frame)`, `(assign-client ...)`,
`(move-client ...)`, `(matching-rule ...)`, `(end-grab)`, the group lifecycle
(`(region-add-group ...)`, `(region-remove-group ...)`, `(region-prune-groups ...)`,
`(region-ensure-empty-ahead ...)`, `(switch-workspace :next)`), every layout type in the
registry as a `(layout ...)` type, the `region`, `split`, `group`, `output` and `rule`
sections that build and populate the tree, the pointer drag of a region split's line and of a group's lines
under dwindle, master/stack and scrolling, the bindings that name a region, a group or a step
(D150-D154), the floating frame, the rules that fill it, the drag that moves and resizes
it (D156-D158), the keys that nudge and resize it with snapping to the region's edge,
another window's edge or a grid (D160, D202), and the overview, drawn as a grid of every group with pictures and drop targets and
chosen by keys, click, drag or a close box (D161), and a tree per output, named after the
connector the session programmed, with an unnamed output left on a one-region screen (D162).
`(add-output :name "HDMI-A-1" ...)` gives a running session another output -- a framework
output with a target and a `wl_output` global, and its own regions, groups, layout,
exclusive zones and cascade -- and `(remove-output output)` takes it away again, moving its
windows to the output that is left; a window maps on the output under the pointer (D181).
The windows and the shown group are remembered under the output's name, so an output added
again with that name is the screen it was: each window goes back to its region and group,
and the group the output showed is shown again (D205).  `:restore-windows nil` asks for a
fresh screen instead, which is what a caller that installs its own tree first wants.
A VT session drives every connected connector by itself: with no `--connector` each one
becomes a screen of its own, named after the connector and placed side by side left to
right, and a cable plugged in or pulled out is noticed within a second -- a new screen is
added with the tree the file describes for it, a vanished one is removed with its windows
filed onto the first screen, and a monitor that comes back gets those windows again in the
region and group they were in, showing the group it showed before (D192, D205).  The
remembering lasts one session: a client cannot be given back by a state file it does not
outlive.
What does not: a themed cursor or `cursor-shape-v1`, so
a client cannot ask for an arrow of its own, a way to name a client or an overview entry, so
the drag and the overview's commands stay REPL calls, a dragged `master-count` (a count is discrete, not a line), a
snap while a pointer drag is in flight (a continuous gesture that jumps fights the hand, so
snapping is what a key press does), a
tab strip in an overview tile (a stacked frame shows only its shown tab), a titled frame, an
animation or a drag ghost, a tiled grid that paginates, the overview opening when a window
closes behind it, a rule that names a layer surface, and a state file that remembers a region
tree -- structure belongs to the configuration, so a restart rebuilds it from the file, and
the windows a vanished output held are remembered in the image rather than in the file,
because they last only as long as their clients (D143, D205).
A second screen on a card has its own target, its own frame and its own regions, but the
pointer is drawn into its frames rather than moved by a cursor plane of its own, and its
dmabuf formats are the first screen's.

### 5.7 Layouts: the six built in, and writing your own (D148)

A layout is a file in `src/layouts/` and a name in a registry.  Six ship: `:master`
(`:master-stack` is the same policy), `:dwindle`, `:floating`, `:scrolling`, `:monocle`
and `:stacking` (`:tabbed` is sway's name for it).  Each answers three questions, and the
defaults are the common case, so a policy that only tiles implements one of the three
generic functions:

| Generic | Answers | Default |
|---|---|---|
| `LAYOUT-FRAME-RECTS` | where each frame goes: one rectangle per frame | required |
| `LAYOUT-INSERTION` | where a new client's frame goes | `:column` |
| `LAYOUT-DISPLAY` | which clients of the group are on screen | `:frame` |
| `LAYOUT-BOUNDARIES` | the lines of the arrangement a pointer may drag | none (D151) |

`LAYOUT-INSERTION` is `:column` (append a frame), `:split` (divide the focused frame, as
dwindle does), `:float` (give it its own rectangle) or `:scroll` (a new column at the
right).  `LAYOUT-DISPLAY` is `:frame` (one client per frame, the frame's tab), `:stack`
(every client of every frame, which is what a pile is) or `:single` (only the focused
frame, which is what a monocle is).  `LAYOUT-BOUNDARIES` is the fourth question and the
one that decides whether a line inside a group can be dragged: it returns the lines the
arrangement is divided by, and a policy with nothing to divide returns nothing, because a
line it would ignore is not a control worth offering.  `:dwindle` returns its frame
splits, `:master` returns the column divider while a stack exists (`:master-count` and
`:master-ratio` are the group's own settings), and `:scrolling` returns the focused
column's right edge, which writes the group's `:column-width` in pixels (D151, D152).  A
scrolling column's width is, most specific first: the group's `:column-width` in pixels, the
column's own **extent** (a fraction of the region the column carries with it), the layout's
`:column-width`, the layout's `:default-extent`, and then the share of the region a strip
uses when a column has said nothing.  `:extent-presets` are the fractions `(cycle-extent)`
steps a column through and `(set-extent 2/3)` picks one outright, so a strip can hold a
window worth a third of the screen and another worth all of it.  The group is handed to the geometry function, not
just its frame tree, so a policy can read the focused client and the group's own
settings -- `(workspace-layout-setting group :column-width)`, which is where per-group
state goes, because a region's layout object is shared by its groups.

Here is a policy in full, the way a user writes one -- the shipped example plugin carries
exactly this class in `coppice/config/plugins/example.lisp`, so it is a file to copy rather
than code to reconstruct:

```lisp
;; ~/.config/coppice/plugins/centred.lisp, after (load-plugin "centred") or straight in
;; init.lisp.  A file dropped there is read into COPPICE.PLUGIN/CENTRED.
(defclass centred (coppice:layout) ())

(defmethod coppice:layout-frame-rects ((layout centred) group x y width height)
  "The first frame two thirds of the region, the others sharing the strip below it."
  (multiple-value-bind (x y width height)
      (coppice:inset-rect x y width height (coppice:layout-margin layout))
    (let* ((frames (coppice:container-frames (coppice:workspace-frames group)))
           (main (first frames))
           (rest (rest frames))
           (gap (coppice:layout-gap layout))
           (main-height (if rest (max 1 (- height (floor height 3))) height))
           (strip-y (+ y main-height (if rest gap 0)))
           (strip-height (max 1 (- height main-height (if rest gap 0))))
           (strip (when rest (coppice:tile-sizes width (length rest) gap))))
      (coppice:pair-frames-with-rects
       frames
       (append (when main (list (list x y width main-height)))
               (loop for column in strip
                     for offset = 0 then (+ offset column gap)
                     collect (list (+ x offset) strip-y column strip-height)))))))

(coppice:define-layout :centred (options)
  "One big frame, the rest in a row under it."
  (make-instance 'centred
                 :name :centred
                 :gap (getf options :gaps 0)
                 :margin (getf options :margin 0)))
```

`define-layout` registers the name, and the name is immediately legal in a configuration:

```lisp
(layout :default :centred :margin 8)
```

`--check-config` cannot evaluate the class, but it reads the `(coppice:define-layout
:centred ...)` form it sees and registers the name for the length of the check, the same
way it registers a `define-command` for a binding below it.  So a file that defines its
policy and then names it checks clean.  A layout that arrives from a plugin loaded at
runtime is invisible to `--check-config` -- the check is of the file, not of the image --
so check the file that defines the layout, or put the definition in the file the checker
reads.

The options a section may carry are shared by every policy: `:master-count`,
`:master-ratio`, `:gaps`, `:margin`, `:column-width`, `:step`.  A policy reads the ones it
knows and ignores the rest, which is what lets a user switch `:type` without editing the
rest of the section.  `(layout-types)` lists what the image has, and
`(layout-documentation :centred)` is the docstring the file gave.

`LAYOUT-BOUNDARIES`, described above, is the fourth question; the classes in
`src/layouts/` are the answers, and a policy that needs neither lines nor insertion can
implement only the geometry.  `:scrolling` also answers with two whole-column operations
that are not boundaries: `CONSUME-FRAME` moves the focused frame into the column before it
and `EXPEL-FRAME` gives it a column of its own after the one it is in, both binding-shaped
with an optional `:group` and both no-ops where there is nothing to merge or split (D155).

**What is not there yet.**  No transitions between layouts, and no animations when a
scrolling column is consumed or expelled.

### 5.8 Decorations: borders, titles and tabs (D163, D164)

**Status:** design accepted and implemented.  The `(decoration ...)` section and its
per-rule overrides are checked like every other section; the content inset, the rounded
border in the active or inactive colour, the rounded background and the title bar are
drawn; a frame with several clients draws a tab strip whose tabs are clicked to select
the client they name; and `zxdg_decoration_manager_v1` is negotiated, so `:bar :auto`
follows the client's answer.  Title and tab text is shaped by Pango and drawn from a
cached image, at the space each is given, with the bitmap font as the no-Pango fallback.

A frame is the unit of decoration, because it is the unit of arrangement: one client is a
window, several are tabs, and empty is a slot.  Its outer rectangle comes from the layout;
`FRAME-CONTENT-RECT` insets it by the border and the bar, and that inner rectangle is what
the shown client is configured to.  Floating frames, drag clamping and the overview use the
same helper, so the border is part of where a window is.

```lisp
(decoration :border-width 2
            :border-active "#4a90d9"        ; CSS order: #RRGGBB or #RRGGBBAA
            :border-inactive "#2a2a2a"
            :radius 8
            :background-active "#1e1e1e"
            :background-inactive "#181818"
            :bar :auto                      ; :auto, :always, :never
            :bar-height 26
            :bar-font "Inter 10"            ; a Pango description
            :title-colour-active "#ffffff"
            :title-colour-inactive "#a0a0a0"
            :tab-max-width 220
            :tab-gap 2)

(rule :app-id "firefox" :bar :never :radius 0)
```

- **One bar, two readings.**  A frame with one client shows its title; a frame with several
  shows one tab per client, the shown one highlighted.  A press on a tab selects that
  client, the same operation as `ROTATE-FRAME` with an index.
- **Active and inactive.**  A frame containing the focused client uses the active colours;
  the rest use the inactive ones.  A focus change damages two borders and two bars, not the
  screen.
- **`:bar :auto`** draws a bar for a client that asks for server-side decoration and none
  for one that draws its own; `:always` and `:never` override that.  A client that never
  binds the manager has no preference and gets the bar.  The compositor agrees with the
  mode a client requests rather than overriding it, because decorating a client that has
  drawn its own header bar draws two.  The border is independent: a client-side decoration
  still gets the frame's border unless its width is 0.
- **Per-rule overrides.**  Every key above is also a `(rule ...)` key, and the first matching
  rule wins (D157).  A rule with `:border-width 0` and `:radius 0` is a borderless window.
- **Rounded corners** apply to the frame's background and border: the background is a rounded
  rectangle and the border is the same shape stroked, so the corner is an arc rather than two
  rectangles meeting.  The client's pixels stay rectangular inside the inset content in v1;
  clipping a client to a rounded mask is a later effect with its own damage rules.  A radius of
  zero takes the rectangle path, so little or no rounding costs no more than before.
- **Server-side decoration** is negotiated with `zxdg_decoration_manager_v1`; a client that
  never binds it is treated as "no preference" and gets the bar in `:auto`.
- **`:client-side t`** says the session expects its clients to draw their own decorations:
  every negotiation is answered `client-side`, whatever the client asked for, and the frame
  follows that answer, so with `:bar :auto` no window gets a title bar.  It is a section
  key and not a rule key, because it is about the protocol answer every client receives
  rather than one window's chrome; `:bar :always` still draws a bar, and a client that
  cannot negotiate decorations keeps one, since only the compositor can give it a title.  A
  reload that changes it answers the windows already on screen again.
- **Text** is laid out by Pango and drawn from a cached image (`cf.text`, D164), at the
  output's scale, with an ellipsis at the space the bar or tab gives it; the 5x7 bitmap
  font remains the fallback when Pango is absent.  A client with no title shows its
  application id, and a frame with no client draws an empty bar, so an empty slot is
  visible before it is filled.

What is not in the slice: window buttons and their hit regions, side or bottom bars, dragging
a tab out of a frame, and rich text in a title.

### 5.9 Idle: blanking and the session lock (D174)

```lisp
(idle :timeout 300            ; five minutes: ask for a lock
      :blank 600              ; ten minutes: screen black
      :lock-command ("swaylock" "-c" "101010"))
```

- **Both delays are absolute**, measured from the last input, so `:blank` smaller than
  `:timeout` is "black first, lock later".  Either may be omitted, and a file with no
  `(idle ...)` section never starts the timer: a session that did not ask to lock must not.
  The values are seconds, and a blank or lock timeout of zero is refused rather than read as
  "immediately".
- **`:lock-command` is a program and its arguments**, one string per word, because the
  compositor cannot lock itself: under `ext-session-lock` the lock is a client's.  Which
  client is a line in your own configuration -- `swaylock`, `hyprlock`, `gtklock`, or a
  lock screen you write -- and the compositor does not change when you replace it.  They
  are interchangeable because they speak the same protocol; `swaylock`'s whole path was
  walked on a real VT (D184): keyboard under the lock, a password through PAM, a wrong
  password redrawing, the right one unlocking.  `scripts/lock-demo.sh` is the scripted
  harness that drives the flow without a person.  The command is
  started through `env` with this session's `WAYLAND_DISPLAY` and `XDG_RUNTIME_DIR` and the
  rest of the environment untouched, so a nested session's lock client locks the inner
  compositor.  The program is started once per idle period, its output goes where the
  compositor's does, and its exit is logged: after unlocking, at info; without locking, as a
  warning; while the session is still locked, as an error, because the session then stays
  locked (D173).  That reading needs a client that stays in the foreground: one that
  daemonizes after locking -- swaylock's `-f` -- leaves the supervised child having
  exited while the lock is held, which the compositor cannot tell from a lock screen that
  died, so the examples have no `-f`.
- **A blank** paints the screen the blank's own opaque colour (black), hides the pointer and
  gives every mapped client its buffer and frame callback back, so nothing stalls.  Input
  wakes it with one full frame.  A backend that can also stop driving the connector does so
  -- the VT backend sets the CRTC's ACTIVE property to 0 after the black frame is on the
  screen and to 1 before the waking frame, which is DPMS in atomic form: the mode, the
  framebuffer and the plane stay programmed (D182, corrected by D185); headless and nested
  sessions keep the black frame, which is the whole blank there.
- **An idle inhibitor** — a client such as a video player that asked the output not to blank
  or lock — keeps the session awake and wakes a blanked screen; the countdown restarts from
  the moment the last inhibitor went away.
- **A sleep and a lock request are the same lock.**  logind's `PrepareForSleep` and a
  `Session.Lock` request (from `loginctl lock-session`, a lid policy that asks for a lock, or
  anything else that tells the session manager to lock) call `:lock-command` through the
  same path as `(lock)`, so there is one program and one supervision.  A `Session.Unlock` is
  noted in the log and left to the lock client, because the session lock is the client's to
  release.  The subscription is best-effort: a container with no system bus, or a session
  with no logind session, starts with no sleep signals and says so once at info level.  The
  session is identified by `XDG_SESSION_ID`, falling back to this process's id.  logind is
  also asked for a delay inhibitor, a descriptor it hands back, so the machine waits for the
  locked frame instead of racing it; the hold is released the moment the lock protocol
  reports the frame presented, taken again when the machine wakes, and given up after four
  seconds if no frame arrives (D176).  A lock taken for its own sake releases nothing.
- **`(lock)`** is a command a key may be bound to: `(bind "Super+l" (lock))` locks now, as
  the timeout would.  While the session is locked no binding, grab or switcher runs, keys and
  clicks go to the lock client, and the pointer is hidden; unlocking returns the keyboard to
  the window that had it when the lock was accepted.

`scripts/lock-demo.sh` is a demonstration lock client that drives the whole flow end to end
(`--unlock-after` for a session with no input, `--colour` for the fill).  It authenticates
nobody and is not a product lock screen.  The product path is whatever your configuration
names in `:lock-command`: an external client such as `swaylock`, `hyprlock` or `gtklock`,
which the compositor starts and supervises without knowing which one it is.  `swaylock`
was walked through the wrong and the right password on a real VT (D184).

## 6. Testing

- Reader: `#.` inert; oversized file rejected; unknown keys reported with line numbers; depth
  cap enforced.
- Schema: valid/invalid fixture per section; every error names the offending key.
- Reload: a broken config changes nothing (assert outputs, binds, workspace assignment);
  a good one changes exactly what it says.
- Atomic output config: an impossible mode must not blank the display.
- Eval channel: forms round-trip; errors are values, never debugger entries; deadline aborts
  `(loop)`; peer check rejects another uid; socket mode is 0600; a slow reader cannot grow
  the compositor.
- Functions: ordinary unit tests, which is the point — the control surface has no separate
  conformance suite to maintain.

## 7. Non-goals

- A message layer, command registry, JSON schema, event bus or subscription protocol (D14).
- A TOML reader (D11).
- Remote control. The socket is local, `0600`, peer-checked; there is no TCP listener,
  because a compositor is not a network service.
- A sandbox around the eval channel. It is a shell; treat it like one.
