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
  The deadline is deliberately below the stall guard's limit (`*stall-seconds*`, 10 s), so a
  form that overstays is reported by the channel rather than counted against the session; a
  deadline raised past the limit makes the form a stalled cycle, and the guard ends the
  session (D240).
- **No debugger, no thread control, no interruption of live handlers.**  Errors are values.
- **Auth:** the socket file is mode 0600 in the per-user runtime directory, and the peer's
  uid is read with `SO_PEERCRED` and must be this process's; a peer of another uid is
  logged and closed before it reaches a connection object.  There is no token file: the
  directory's mode and the uid check are the whole answer, and both are checked.
- **Read-only (`--eval-read-only`):** a form whose head is a definition, assignment or load
  (`setf`, `defun`, `load`, …) is refused with `;;; error: the channel is read-only`.  It is
  a guard against a script that meant to query, not a sandbox: a mutation reached through
  a function call is not seen, and there is no command registry to consult.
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
  `maximize-window`, `overview-toggle`), the configuration surface (the setters,
  `compositor-config-file`, `reload-config`), and the four layout generics with the
  geometry helpers a policy builds on.  §5.5 is the table of which package holds what.
- `(documentation 'coppice:focus-window 'function)` and `(apropos "WORKSPACE")` answer
  "what can I call?" without reading a protocol document.  A test holds the promise: every
  exported function answers `DOCUMENTATION` (slot accessors included -- a `DEFSTRUCT`
  accessor's docstring is attached to its name by the file that defines it), a documented
  command has a docstring, and an advised command keeps the docstring advice would
  otherwise cover with its dispatcher.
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
- `--eval-read-only` refuses a form whose head is a definition, assignment or load; it is
  advisory (documented as such) and exists to protect against accidents, not attackers.
- The deadline protects the loop from `(loop)`; it cannot make an interrupted mutation safe,
  so forms are expected to be short.  A form that runs long is interrupted and answered with
  the error, and the session keeps its state -- including whatever the form had changed.

## 5. Configuration (D11, D141)

**Status (D139, D141, D183, D188, D222).**  Implemented and tested: the evaluated Lisp
config in `COPPICE-USER`, the setters that change the running compositor, hooks, advice,
the plugin loader and `plugin-unload`, `reload-config` with SIGHUP and a file-watch
trigger, and `:reapply t`-style reapplying through `ADD-WINDOW-RULE`.  What is not done is
listed in §5.5.

### 5.1 The file is Lisp, and loading it is the configuration

**Which file.**  A session with no `--config` reads, in order: `$XDG_CONFIG_HOME/coppice/init.lisp` (usually `~/.config/coppice/init.lisp`); the first `coppice/init.lisp` under `$XDG_DATA_DIRS` (`/usr/local/share:/usr/share` by default); and then the configuration shipped in this tree, `coppice/config/init.lisp` (D190).  The last is a *typical* starting point, not a minimum: a full key map, nine workspaces with layouts, gaps and rounded borders, window and layer rules, a bar and wallpaper at startup, and an idle policy that locks.  Copy it to `~/.config/coppice/init.lisp` and edit; the built-in defaults (Alt+Escape, Alt+j/k, Alt+1..9) remain underneath whatever the file says.

`init.lisp` is loaded into the image and evaluated.  That is the whole configuration model: whatever the image can do, the file can do -- define a function, redefine one, add a hook, advise a command, load a plugin, compute a value.  This is the Emacs arrangement, chosen for the same reason: a configuration language with an escape hatch has the syntax of code and the power of neither.

There is no schema, no reader and no checker.  Each component has a setter, and the setter changes the running compositor as it runs:

| Component | Setter |
|---|---|
| the default layout | `(set-default-layout TYPE &rest OPTIONS)` |
| a group's layout | `(set-workspace-layout NAME TYPE &rest OPTIONS)` |
| a region | `(define-region NAME &rest OPTIONS)` |
| a split | `(define-split DIRECTION RATIO FIRST SECOND &key OUTPUT)`; nest `(split ...)` |
| a group's own layout | `(set-group-layout REGION NAME &rest OPTIONS)` |
| an output's mode, scale and adaptive sync (scale may be fractional) | `(configure-output NAME &rest OPTIONS)` |
| the session's chrome | `(set-decoration &rest OPTIONS)` |
| motion: curve names, effect names, defaults and per-event tables | `(set-animations &rest OPTIONS)`, `(define-curve NAME SPEC)`, `(define-effect NAME &rest OPTIONS)` |
| the session's spacing | `(set-gaps &rest OPTIONS)` |
| the idle policy | `(set-idle-policy &rest OPTIONS)` |
| managed Xwayland | `(set-xwayland &rest OPTIONS)` |
| the keyboard | `(set-keyboard &rest OPTIONS)` |
| the pointer | `(set-pointer &rest OPTIONS)` |
| the pointer's picture | `(set-cursor &rest OPTIONS)` |
| the drag modifier | `(set-drag-modifier :super)` |
| the environment of started programs | `(set-environment-variables NAME VALUE ...)` |
| a window rule | `(add-window-rule &rest OPTIONS)` |
| a layer rule | `(add-layer-rule &rest OPTIONS)` |
| a key | `(define-key KEY &body BODY)` |

Every setter is an ordinary function except `DEFINE-KEY`, which is a macro because its body is code that runs when the key is pressed.  A binding's action is Lisp, so it can call any function the image has:

```lisp
(define-key "Super+Return" (launch "kitty"))
(define-key "Super+q"      (close-window))
(define-key "Super+Ctrl+l" (adjust-master-ratio 0.05))
```

Nothing evaluates a value at a different time from ordinary Lisp: `(set-default-layout :master :master-count (if wide-screen-p 2 1))` passes the result of the expression.  A list-valued option is a list, so a `:groups` option is written `'( "1" "2")` or `(list "1" "2")`, the way any other function call takes a list.

### 5.2 Shape

```lisp
;; ~/.config/coppice/init.lisp

(configure-output "eDP-1" :mode "1920x1200" :scale 1)
(configure-output "HDMI-A-1" :mode (list 1920 1080) :scale 1)

(set-default-layout :master :master-count 1 :master-ratio 0.6)
(set-workspace-layout "3" :scrolling
                      :extent-presets '(1/3 1/2 2/3 1) :default-extent 1/2)
(set-gaps :width 8 :margin 12)

(define-region "main" :output "eDP-1" :groups '("1" "2" "3" "4"))
;; One tree for every output the file does not describe, or:
(define-region "left"  :output "HDMI-A-1" :groups '("code" "web") :layout :dwindle)
(define-region "right" :output "HDMI-A-1" :grouping :tags :groups '("chat"))
(define-split :row 1/2 "left" "right" :output "HDMI-A-1")
(set-group-layout "left" "web" :layout :master :master-count 2)

(set-decoration :border-width 2 :radius 6
                :border-active "#4c7899" :border-inactive "#2f343f"
                :bar :auto :bar-height 26)
(add-window-rule :app-id "firefox" :workspace "2")
(add-window-rule :title "Picture-in-Picture" :float t :size "640x360")
(add-window-rule :app-id "pavucontrol" :decoration '(:bar :never))
(add-layer-rule :namespace "waybar" :layer :top :hide t)
(add-layer-rule :namespace "swaybg" :layer :background)

(set-idle-policy :timeout 300 :blank 600
                 :lock-command '("swaylock" "-c" "101010"))
(set-xwayland :enabled t)
(set-keyboard :layout "us" :variant "colemak" :repeat-rate 25 :repeat-delay 600)
(set-pointer :accel-speed 0.2 :accel-profile :adaptive :natural-scroll t
             :focus-follows-mouse t :focus-delay 0.15)
(set-cursor :size 24 :theme "Adwaita")
(set-drag-modifier :super)
(set-environment-variables "MOZ_ENABLE_WAYLAND" "1"
                           "GDK_BACKEND" "wayland"
                           "QT_QPA_PLATFORM" "wayland;xcb")

(define-key "Super+Return"  (launch "kitty"))
(define-key "Super+q"       (close-window))
(define-key "Super+j"       (focus-window :direction :down))
(define-key "Super+Shift+j" (move-window :direction :down))
(define-key "Super+1"       (switch-workspace "1"))
(define-key "Super+Escape"  (lock-now))
```

A region is a leaf of the screen's tree, a split joins two operands, and a per-output
region names its output.  `DEFINE-SPLIT` is the top-level tree; `(split ...)` builds a
nested node:

```lisp
(define-region "left"   :output "HDMI-A-1" :groups '("1"))
(define-region "top"    :output "HDMI-A-1" :groups '("2"))
(define-region "bottom" :output "HDMI-A-1" :groups '("3"))
(define-split :row 1/2 "left" (split :column 1/2 "top" "bottom")
              :output "HDMI-A-1")
```

The file is evaluated in `COPPICE-USER`, which uses `COPPICE`, `COPPICE.CONFIG` and
`COPPICE.INIT`, so a definition, a setter, a compositor command, a hook and a plugin call
all read without a package prefix.  A file may be nothing but setters, or it may do more:

```lisp
(load-plugin "media-keys")

(defun workspace-name (index)
  (if (zerop index) "main" (format nil "~D" index)))

(set-default-layout :master :master-count (if (wide-screen-p) 2 1))
(define-key "Super+1" (switch-workspace (workspace-name 0)))

(add-hook *startup-hook*
          (lambda (compositor)
            (declare (ignore compositor))
            (spawn "waybar")))
```

### 5.3 Loading and reloading

```
reset the session to a fresh file's state → evaluate the file → run config-reloaded-hook
```

- **There is no configuration object.**  `BEGIN-CONFIGURATION` removes what the previous
  file installed -- its keys, rules, layer rules, templates and session settings -- and
  puts the layouts back to the built-in default.  It does not touch a region tree or move
  a client; only a file that installs a tree changes structure.  Then the file is
  evaluated, and each setter changes the compositor as it runs.
- **A form that signals stops the load.**  The forms before it have already done what they
  did, exactly as at a REPL; the loader reports the condition with the file, and the
  session keeps running.  There is no rollback, because there is no second state to roll
  back to.
- **Rules apply to new windows** unless `:reapply t` says otherwise, in which case adding
  the rule moves the windows it names to where it says they belong.
- **Triggers:** `SIGHUP` (reload), `(coppice:reload-config)`, and an edit on disk, which a
  one-second poll of the file's write date notices.  A file that fails to load is reported
  once (the date is recorded before the attempt) rather than every second.
- **Failure at startup:** the session was already created, so `START` tears it down and
  signals the condition.  A reload leaves the session running with the changes made so far
  unless `--debug-config` asked for the debugger.

### 5.4 Diagnostics

- `coppice --check-config [path]` evaluates the file against a throwaway headless
  compositor, exit 1 when it signals.  Because a configuration is code and its setters
  change a session, that throwaway session is the only honest check; the hooks it
  installed are removed before it returns.
- A load failure names the file and the condition that was signalled.  With
  `--debug-config` the condition reaches the debugger instead, which is what a terminal
  wants and what a session manager must not have.
- Warnings (a theme without a file, an output that is not connected, an XKB layout that does
  not compile) are logged and do not abort.
- `(coppice:compositor-config-file)` names the file the running session is on, and the
  running image is the source of truth: `(coppice:workspaces)`, `(coppice:screens)` and the
  key table are ordinary readers.

### 5.5 Extending coppice: functions, redefinition, hooks and plugins

**Status:** implemented (D141, D183, D188, D222; supersedes D140's opt-in default and
D11's read-as-data default).  What exists: evaluation in `COPPICE-USER`, the setters in the
files they configure, the six hooks with `add-hook`, `remove-hook` and `run-hooks`, advice
with `advise`/`unadvise`, `load-plugin` and `plugin-unload`, and
`(coppice:reload-config)` with SIGHUP and a file-watch trigger.  What does not: an ASDF
system offered from the plugin directory, a sandbox, an early-init file, a package manager
and code rollback.

**One language, a few conventions.**  The file is Lisp.  The setters are functions in
`COPPICE.CONFIG`, and `COPPICE-USER` uses `COPPICE`, `COPPICE.CONFIG` and `COPPICE.INIT`, so a
file may be any mix of:

- setters: `set-default-layout`, `define-region`, `define-key` and the rest of §5.1;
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

**Advice.**  `(advise 'coppice:switch-workspace :around ...)` wraps a named function with
`:before`, `:after` or `:around` code, and `unadvise` removes it.  One piece of advice per
position, which is what makes a reload idempotent.  A documented generic is still better
served by a method; advice is for the plain functions and commands that have no method
dispatch.

**What an extension may do.**

- **Define a command.**  `(defun volume-up (&optional (step 5)) "Raise the volume by STEP."
  ...)` defines an ordinary function in `COPPICE-USER` (or a plugin's package).  A binding
  calls it like any other function; the function's lambda list is the only check, because
  there is no registry or schema between the key and the call.
- **Define a layout.**  Subclass `coppice:layout`, specialize `layout-frame-rects` (and,
  when it differs, `layout-insertion`, `layout-display` or `layout-boundaries`), and
  register a name with `coppice:define-layout`; the name is then a `:layout` option.  The
  geometry is arithmetic, so it is testable without a screen.  §5.7 is the whole story.
- **React through hooks and advice** instead of patching a function that already has a name.
- **Redefine a built-in function or method**, including `coppice:focus-window` or a layout
  method.  It is supported and it is how the compositor itself is developed.

**The extension API, in one table.**  Everything a configuration or a plugin may rely on is
exported from one of three packages: `COPPICE.CONFIG` holds the setters, `COPPICE.INIT` the
hooks, advice and plugin loader, and `COPPICE` the compositor -- its queries, its commands,
its setters and the layout protocol.  A plugin's package uses `CL`, `COPPICE.CONFIG` and
`COPPICE.INIT`.

| To | Call | Package |
|---|---|---|
| set the session | `set-default-layout`, `set-workspace-layout`, `define-region`, `split`, `define-split`, `set-group-layout`, `configure-output`, `set-decoration`, `set-animations`, `define-curve`, `define-effect`, `set-gaps`, `set-idle-policy`, `set-xwayland`, `set-keyboard`, `set-pointer`, `set-cursor`, `set-drag-modifier`, `set-environment-variables`, `add-window-rule`, `add-layer-rule`, `define-key` | `coppice.config`, `coppice` |
| react to an event | `add-hook`, `remove-hook`, `run-hooks`, and the six `*...-hook*` variables | `coppice.init` |
| change a function you do not own | `advise`, `unadvise`, `advised-p` | `coppice.init` |
| load another file | `load-plugin`, `plugin-unload`, `*plugin-path*` | `coppice.init` |
| define a layout | `layout` (the class), `layout-frame-rects`, `layout-insertion`, `layout-display`, `layout-boundaries`, `define-layout`, `register-layout`, `layout-types`, `layout-documentation`, `make-layout` | `coppice` |
| build geometry for a layout | `inset-rect`, `split-rects`, `tile-sizes`, `cascade-rect`, `centred-window-rect`, `clamp-frame-rect`, `pair-frames-with-rects` | `coppice` |
| read the model | `workspaces`, `workspace-name`, `workspace-windows`, `workspace-frames`, `workspace-shown-windows`, `workspace-layout-setting`, `workspace-focused`, `focused-window`, `window-context`, `compositor-config-file` | `coppice` |
| drive the session | `focus-window`, `move-window`, `switch-workspace`, `move-window-to-workspace`, `set-layout`, `cycle-layout`, `adjust-master-ratio`, `cycle-extent`, `maximize-window`, `minimize-window`, `close-window`, `overview-toggle` | `coppice` |
| start a program | `spawn`, `spawn-command`, `program-found-p` | `coppice.init` |

**When it runs.**  Command-line flags choose what must exist before anything else -- the
output, its size, the workspace count -- and the session is created first.  The file is then
loaded into that session; `startup-hook` runs once the session can draw and the
configuration has been evaluated.  A definition takes effect on the next dispatch.

**Errors and reload.**  A form that signals is reported with its file; the forms before it
have already changed the session, and the session keeps running.  `reload-config` resets
what the previous file installed, then evaluates the file afresh: definitions are
redefined, a definition the new file no longer contains stays in the image until restart,
and a region tree changes only when the new file installs one.  A reload evaluates under a
fresh generation and removes the previous load's hooks and advice, so a file that repeats
`(add-hook ...)` has one copy of it.  There is no rollback of definitions or of a partial
load: code applies as it is evaluated (D140, D222).

**Security.**  The config is trusted local code with the compositor's authority, the way
`init.el` is.  The boundary is the file's ownership and the user's own home directory, not a
sandbox.  The eval channel remains separately opt-in and authenticated (§2.2).  A file
pasted from a wiki is code; the answer to that is a recoverable startup, not a different
language.

**Not built.**  No sandbox, no early-init file, no package manager, no code rollback.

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
keyboard-only ones.  A frame with one window draws its title in the frame's own bar and
nowhere else, so what the overview shows is the frame's chrome scaled with the frame: a
decoration that draws no bar (titles switched off) gets no title in the overview either, and
the picture is the client's rectangle -- inside the border and the bar -- rather than the
frame's.  A bar's title is shaped at the bar's scaled size -- the decoration's own family and a
size proportional to the bar -- so the tile's title is the picture's, not the overlay's;
a strip scaled too short for the font gets none, because an ellipsis is not a name.  A
frame's close box is scaled with the frame too, and sits in the bar.
While it is up the overview owns the keyboard and
the pointer: Tab and j/k walk every client, h/l jump to the next tile with a client, Return
chooses the window under the ring, `c` closes it, Escape hides the overview, and a key it does
not use is swallowed rather than typed into a window the person cannot see.  The one press it
does not take is one the configuration has bound: a binding is the compositor's own key, so
the console chord (Ctrl+Alt+F1..F12) and a screenshot binding still run behind the overlay.  The pointer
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

A configuration describes the tree with three setters: `DEFINE-REGION` for a leaf, `DEFINE-SPLIT`
(and the nested `SPLIT`) to join two operands, and `SET-GROUP-LAYOUT` to name a group of a
region and give it its own layout.  A region is placed by the split that names it rather
than by a rectangle of its own, so the screen's division is the same tree the compositor
resizes when the output changes size, and a split still has no gap (D143).  The setters may
be called in any order; the tree is joined once the whole file has been loaded.

A region that names `:output` belongs to that output's tree, so two screens can be divided
differently (D162).  The name is the output's -- a DRM session names its output after the
connector it programmed, `eDP-1` or `HDMI-A-1`, and a headless or nested session calls it
`output-1`.  `CONFIGURE-OUTPUT` names the screen's own mode and scale; `DEFINE-REGION` and
`DEFINE-SPLIT` take `:output` and form that output's tree:

```lisp
(configure-output "eDP-1")                        ; the laptop panel
(define-region "main" :output "eDP-1" :groups '("1" "2" "3"))
(define-region "aux"  :output "eDP-1" :layout :dwindle)
(define-split :row 0.7 "main" "aux" :output "eDP-1")

(configure-output "HDMI-A-1")
(define-region "main" :output "HDMI-A-1" :groups '("1" "2") :layout :scrolling)
```

`CONFIGURE-OUTPUT` also names the screen itself: `:mode` is the output's size in layout
coordinates and `:scale` is how many device pixels each of them is, so `:mode "1920x1080"
:scale 2` asks a 4K panel for its own 3840x2160 mode and lays it out as 1920 by 1080.  The
scale may be fractional -- `3/2`, `1.5` or `"1.5"`, all stored as 3/2 -- and that is the
useful setting for a 4K panel that wants 2560x1440 rather than 1920x1080: the card still
gets its 3840x2160 mode, and naming only `:scale` keeps whatever mode the card prefers.
`:adaptive-sync t` asks the card for variable refresh on that connector (`NIL` turns it off);
a card without the `VRR_ENABLED` property keeps its screen and logs why.
A call with settings and no regions names only that, which is how one file can set a laptop
panel's mode without also writing its tree.  The mode is programmed when the file is
applied, which for a panel means one more modeset after the session's first; a mode the
monitor does not offer is logged and the screen keeps the one it has.

A fractional scale is one number for the compositor and two answers for clients: `wl_output`
carries its ceiling (2 for 3/2), so a client that cannot draw fractionally renders at that
density and is sampled down rather than upscaled, while a client that speaks
`wp_fractional_scale_v1` is told 180/120 and draws at 1.5 times its layout size through a
viewport.  `wl_output.mode` is the device size, the layout size times the scale, rounded.

**Colour management and HDR** (D259) are framework seams today rather than a
`CONFIGURE-OUTPUT` option: an output carries a `cf:output-color-description` (sRGB by
default), `cf:set-output-color-description` changes it live, and clients using
`wp_color_manager_v1` can read it and declare their own surface encodings. The renderer
tone-maps a differing surface description into the output's description; `coppice` does not
yet expose a setter for the HDR encodings, and the DRM backend does not yet program the
connector's HDR metadata blob.

**VRR and tearing control** (D260): `:adaptive-sync t` on `CONFIGURE-OUTPUT` asks for
variable refresh on that screen; the output records `cf:output-adaptive-sync-p` and the VT
backend programs the connector's `VRR_ENABLED` property, remembering the request across a
VT switch. Clients using `wp_tearing_control_v1` mark a surface as suitable for asynchronous
presentation; a frame is flipped asynchronously when every surface drawn on the output asks
for it and the card advertises the async-flip capability, with a refused async flip falling
back to a normal one.

**`SET-CURSOR` names the pointer's picture.**  `:size` is the picture's side in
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
(set-cursor :size 24 :theme "Adwaita")  ; 16 pixels and the built-in art without the call
```

**`SET-DRAG-MODIFIER` names the modifier a press drags with.**  The gesture is a
modifier and the left button: inside a floating window it moves it, on its edge or corner it
resizes it, and within a few pixels of a region split's line it resizes the two sides.  A
frame's own chrome needs no modifier: the title bar focuses the window and, when the window
floats, dragging the bar moves it; a floating window's border or edge resizes it.  The
modifier is Super unless the file says otherwise, because the built-in key map uses Alt
and a pointer gesture should not share a modifier with the keys that walk windows and
groups.  A session nested inside a compositor that takes Super -- or on a keyboard with no
Super key -- names another one instead of losing the gesture, and can still move and resize
a floating window from its title bar and border.  The same modifier draws the resize arrow
while it is held over a line or an edge, and without it the pointer shows the move or resize
shape only over the chrome a bare press would use, so what the pointer says and what the
press does cannot disagree (D250).

```lisp
(set-drag-modifier :alt)   ; :super (the default), :alt or :ctrl
```

**`SET-ENVIRONMENT-VARIABLES` names the environment every program the session starts is
given.**  It is a list of NAME VALUE pairs; a name is a string, each name appears once, and a
value is any string (an alist of pairs is accepted too).  The variables are the *session's*, not the process's -- `spawn`, the lock launcher
and everything they start (a bar's own children included) get them, and `coppice`'s own
environment is left alone.  It exists because a toolkit that would rather speak X11 has to
be told otherwise, and a compositor with no Xwayland is a session where the wrong default
means the program cannot run:

```lisp
(set-environment-variables "MOZ_ENABLE_WAYLAND" "1"
                           "GDK_BACKEND" "wayland"
                           "QT_QPA_PLATFORM" "wayland;xcb"
                           "SDL_VIDEODRIVER" "wayland")
```

The session's own `WAYLAND_DISPLAY` and `XDG_RUNTIME_DIR` are set last, so a file cannot
point a child at the wrong socket by accident; when managed Xwayland is enabled the session's
`DISPLAY` is appended after them too.  A program started from another terminal -- not by this
session -- does not see them.

**`SET-XWAYLAND` runs X11 through `xwayland-satellite` on demand (D12, D262).**  `:ENABLED t`
creates the X11 listening socket and display lock, gives every program this session starts
`DISPLAY=:N`, and starts `xwayland-satellite` only when an X client first connects; the
satellite receives the listening descriptors as `-listenfd` arguments.  `:COMMAND` replaces the
program and arguments as a list of words, defaulting to `("xwayland-satellite")`.  A satellite
that exits is logged and restarted with an exponential backoff, so a broken installation does
not become a fork loop; turning the setting off, omitting it on a reload, or stopping the
session terminates the child and removes the socket and lock.  The built-in defaults leave it
off; the shipped configuration enables it when `xwayland-satellite` is found on `PATH`.  A
configuration check evaluates the setter without opening a socket or claiming a display.

```lisp
(set-xwayland :enabled t)                     ; or :enabled nil to turn it off
(set-xwayland :enabled t :command '("/usr/local/bin/xwayland-satellite"))
```

**The session's own environment is inherited, and it is smaller on a VT (D233).**  A session
started by a login manager gets what the session manager arranged; one started from a text
console gets the login environment and nothing more, and in particular no `SSH_AUTH_SOCK`,
although the socket is published to the user manager at login by whichever agent runs there
(`gcr-ssh-agent`, whose `gcr-prompter` dialog is the password box, or `ssh-agent` under a
user unit).  `scripts/coppice.sh` therefore takes `SSH_AUTH_SOCK` back from
`systemctl --user show-environment` when it has none, which is one command and no policy:
a program in this session reaches the agent it is entitled to, and a git push from a window
asks with a dialog instead of "no askpass program".  Nothing else is imported -- `PATH`,
`EDITOR` and the like belong to the shell that started the session, not to the session
manager.

The same variable a session *is* travels the other way.  Once the Wayland socket is bound,
the session tells the user manager and the D-Bus activation environment that
`WAYLAND_DISPLAY` is its own name (and, when managed Xwayland is enabled, also
`DISPLAY=:N`), because the services on the other side -- a portal, a passphrase prompter, any
bus-activated program -- read *that* copy, not the session's.  The
launcher cannot do it, since coppice chooses the socket name; a session that skips it
leaves those services addressing the compositor it was nested in, or the one on the VT it
was started from, which is how a dialog belonging to this session opens on the other one.
Both directions are best effort: no user manager, no session bus or no agent is a session
with a smaller environment, not a session that refuses to start, and the name a session
leaves behind when it stops is a dead socket rather than a misdirecting one.

A tiled window's rectangle is the layout's, so a client that asks to move or resize itself
while it is tiled is refused rather than dragged out of its frame: the request is logged and
the arrangement keeps the geometry.  A floating window is unaffected -- the drag is written
into the frame's rectangle on release -- and a drag of the compositor's own bar or a
boundary is the same gesture.

Regions with no `:output` are one tree that describes every output the file does not
describe.  An output the file does not name keeps the tree it already had; a screen
plugged in later with no description starts as one region holding the groups it was
created with, so a file written for a docked machine still starts on a laptop.  A rule may name an output, and its
region then means that output's region:

```lisp
(add-window-rule :app-id "mpv" :output "HDMI-A-1")             ; play on the big screen
(add-window-rule :app-id "org.gnome.Nautilus" :output "eDP-1" :region "aux")
```

**`SET-POINTER` names what the mouse does.**  Its device keys are libinput's
own: `:accel-speed` is a number from -1 to 1 with 0 the device's speed, `:accel-profile` is
`:flat` or `:adaptive`, and `:natural-scroll` decides the scrolling direction for every
pointer that can scroll -- without that key a touchpad scrolls with the content and a wheel
keeps libinput's direction, so a mouse is not inverted just because the laptop has a
touchpad.  The settings reach the mice open now and the ones plugged in later, and a key a
    a call leaves out is each device's own answer, which is why `:natural-scroll NIL` means
"the other way" rather than "whatever the device does".

```lisp
(set-pointer :accel-speed 0.2 :accel-profile :adaptive :natural-scroll t
             :focus-follows-mouse t :focus-delay 0.15)
```

`:focus-follows-mouse` moves the keyboard to the window under the pointer, and `:focus-delay`
is how long the pointer must rest before it does, so a pointer crossing the screen does not
collect every window on the way.  Following the mouse never raises a window: a press still
decides the stacking, so the window with the keys and the window on top can be different,
which is what a hand that stays on the mouse expects.

```lisp
;; Two arrangements on one screen: dwindle left with desktops, floating right with tags.
(define-region "left"  :grouping :desktops :lifecycle :fixed
               :workspace-count 5 :layout :dwindle)
(define-region "right" :grouping :tags :lifecycle :dynamic :minimum 1
               :groups '("code" "web" "chat" "media") :layout :floating)
(define-split :row 0.5 "left" "right")

;; Three regions: a strip on the left and the first tree nested in the rest.
(define-region "console" :groups '("term") :layout :stacking :step 32)
(define-region "code" :groups '("src") :layout :dwindle)
(define-split :row 0.25 "console" (split :column 0.6 "left" "right"))

(set-group-layout "left" "web" :layout :master :master-count 2)  ; a group's own layout wins
(set-group-layout "left" "code" :layout :scrolling :column-width 1200)
(set-workspace-layout "chat" :master :master-count 2)           ; by group name, on every side
(set-default-layout :scrolling)                                 ; a region with no :layout
(define-key "Super+o" (rotate-frame))
```

- A name may be a keyword, a symbol or a string and is matched case-insensitively, so
  `:left`, `left` and `"left"` are the same region.
- `:groups` names the groups and decides how many there are; `:workspace-count N` is the
  numbering shorthand; a region with neither has one group, called "1".  `SET-GROUP-LAYOUT`
  adds the group it names when the region does not have it, so groups may be declared one
  at a time instead of listed once.
- A region's layout is `:layout` -- a type, or a list `(:dwindle :gaps 8)` -- merged with
  the layout keys written beside it; where both name a key, the direct one wins.  Layout
  options without a `:layout` are refused rather than guessed at.
- The most specific layout wins: `SET-GROUP-LAYOUT` for that group, then
  `SET-WORKSPACE-LAYOUT` for its name, then the region's `:layout`, then
  `SET-DEFAULT-LAYOUT`, then the built-in one.
- `SET-GAPS` is the session's spacing: `:width` is the space between neighbouring frames
  and `:margin` the space between the outer frames and a region's edge, and every layout
  that names neither takes them.  A layout that names one -- `(define-region "left" :layout
  :dwindle :gaps 2)`, or a `SET-GROUP-LAYOUT` with its own `:margin 0` -- keeps it, so one
  line spaces the screen and the exceptions stay exceptions.  Changing the setter re-spaces
  the groups already arranged; a group added later inherits from the region's layout.
- The tree is joined as a whole: every declared region must be placed exactly once, a
  split may only name a region the file defines, and the top-level splits must form one
  tree.  A split's operands are region names or nested splits, which is how three regions
  become one tree.
- Every output gets its own region objects, sized to that output.  Regions with no `:output`
  divide every output the file does not describe; regions that name one divide that output
  its own way.  An existing output the file does not name keeps its tree, and a screen
  plugged in later with no description starts on a one-region screen.
- A `:dynamic` region prunes as D147 says, and a group declared by `:groups` or `SET-GROUP-LAYOUT`
  is a seed like any other: it can be removed once it is empty, unselected and above the
  minimum.  A region that must keep an empty group needs a larger `:minimum`, or `:fixed`.
- Applying a tree to a session that already has clients moves each client to the group of
  the same name in the region of the same name, and closes nothing.  Applying a
  configuration with no region tree leaves the current one alone, because structure is
  configuration and the session no longer holds the description it started with.

**`ADD-WINDOW-RULE` names a window and where it goes.**  A rule matches a new
window on what its client says about itself -- `:app-id`, the application id, and `:title`,
what the window calls itself -- and says where it belongs:

```lisp
(add-window-rule :app-id "firefox" :workspace "2" :layout :master)
(add-window-rule :title "Picture-in-Picture" :workspace "media" :float t)
(add-window-rule :app-id "org.gnome.Nautilus" :region "right" :workspace "files")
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
with a size should also say `:float t`: a tiled window's size is the arrangement's.  Both
matchers compare the whole string case-insensitively -- there are no patterns yet -- and a rule
with neither names no window, so it matches nothing.  A name the running tree does not have is ignored rather than
refusing the launch, so a rule that outlives a configuration change still places the window.  A
rule is about a **new** window unless it says `:reapply t`, in which case applying a
configuration puts the windows it names where it says -- the same region, group, layout, float
and size a launch gets -- with the keyboard left where it was (D157, D188, D207).

**`ADD-LAYER-RULE` names a layer surface and the layer it is drawn in.**  Layers are not
windows and do not map, so their placement has its own setter: a rule matches the namespace
a client asked the layer shell for and puts it in one of the four layers the protocol
defines:

```lisp
(add-layer-rule :namespace "waybar" :layer :top)
(add-layer-rule :namespace "swaybg" :layer :background)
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
rectangle and sits over the tiles.  A group running the `:floating` layout is the same
gesture from the other direction -- its frames stay leaves of the tree, but the layout gives
each its own rectangle, so they are free to move and resize exactly like floating frames
(D249, D250).  A floating window opens in the middle of its group's
region, at the size its client asked for -- the buffer it committed, bounded by its
`min`/`max` size hints -- and each one after that steps a little further down and right, so
two dialogs are not one on top of the other.  A rule that names a window `:float t` gives
an open, already-tiled window a floating frame of its own when the rule also says
`:reapply t`.  Super and the left button inside a floating window moves it; within eight
pixels of an edge or a corner it resizes from there, with the opposite
edges held still, the rectangle clamped inside the region and no side below 64 pixels.  A
press on a frame's title bar focuses and raises its window, and on a floating window starts
the same move without a modifier; a press on a floating window's border or within its edge
tolerance resizes it without one too, because the bar and border are the compositor's own
chrome rather than the client's pixels.  The window keeps the keyboard, but the slot the
next tiled launch fills stays where the user was working, so a monocle keeps showing its
tile with the dialog above it.  A client that moves itself from a title bar it drew
(`xdg_toplevel.move`) or asks to be resized ends as the same rectangle, so the drag is not
undone by the next layout pass.  Closing the floating window takes its frame with it, because
the frame was made for that client and has no slot to keep (D156, D158, D234, D250).

**Dragging a boundary.**  Super and the left button within five pixels of a line starts a
drag: motion writes the line's ratio and the screen follows, and the release leaves the
line where it is.  Two kinds of line are draggable, and they are the two the model can
answer for: a **region split** divides the screen and every layout on both sides follows
it, and a line **inside a group** belongs to that group, so the policy says where its lines
are (`LAYOUT-BOUNDARIES`): dwindle's frame splits, master/stack's column divider while a
stack exists, and the line between the focused column and its neighbour in scrolling (its
right edge when it is the first column, its left edge otherwise).  A policy with nothing to
divide answers nothing, so a press on its boundary stays the client's.  The modifier is
required because a split has no gap -- a line is the edge of a client's rectangle -- so a
bare press there belongs to the client.  The same gesture on a **floating window** -- a
floating frame, or a frame the `:floating` layout keeps at its own rectangle -- moves it, or
resizes it when the press is on an edge or a corner; a floating window is drawn over the
tiles, so it hears the press before a line behind it.  The pointer says so while Super is
held: a double arrow on a line's axis, the diagonal at a floating window's corner, a
four-way arrow on its body, and an arrow everywhere else.  Without Super the pointer still
shows that shape over chrome a bare press can take -- a floating window's bar or border --
and stays the arrow over the client's own pixels, because a shape only appears where the
gesture would happen (D159, D250).  A region split's ratio is not saved: a region tree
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
(define-key "Super+Escape" (end-grab))   ; the drag's own way out; not bound by default
```

A binding names a command and its arguments, positionally and by keyword:
`(rotate-frame :direction :next)`, `(split-region :direction :row :ratio 1/2)`,
`(focus-window :direction :previous)`, `(switch-workspace "3")`, `(quit)`.  A region, a
group and a step are how a key says where and how much: `(switch-workspace "code" :region
:left)` shows a group on the side of a split a binding names, and `:output` says which
screen that region is on -- `(switch-workspace "code" :region "left" :output "HDMI-A-1")`
-- because two outputs may both call a side "left".  With no `:region` the output's primary
region is meant, so `(switch-workspace "code" :output "HDMI-A-1")` shows a group on the
second monitor without knowing how its tree is divided.  A binding that names `:output`
and `:region` is resolved against that output's tree; an output with only settings has one
unnamed region, so a region name reaches nothing there.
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
the focused frame's group area with the window and hides the rest -- the group's area
being the region inside the layout's `:margin`, so a maximized window keeps the gap every
other arrangement of the same group has (D227) -- `(minimize)` takes the
focused window out of the arrangement without closing it, and `(unminimize)` puts the most
recently minimized window of the group back -- a bar's activate does the same for the
window it names.  The focused window is the one with the keyboard, so a click, a rest of
the pointer in a follow-the-mouse session, or a bar's activate changes what the next key
acts on, and makes the screen that window is on the focused output (D225).
`(close-window)` asks the focused window's client to close and
`(kill-window)` ends that client's connection, which no client can ignore;
`(move-to-scratchpad)` keeps the focused window out of every arrangement and
`(scratchpad-toggle)` shows it as a floating frame centred over the selected group, or
hides it again.  Everything else in the image is still reachable from the
REPL, which is the same call without the binding in front of it.

**The default key map.**  `coppice/config/init.lisp` is the fallback configuration, so its
bindings are what a session has out of the box when no user file exists (D190, D191).  The
built-in Alt map (Alt+Escape quits, Alt+j/k focus, Alt+1..9 show a group) stays underneath
it, and a bind for the same key replaces the built-in one.

The shipped file's modifier is a variable, not a literal: `PREFIX` below is `Super` when
coppice has the machine's keyboard (a TTY session), and `Alt` when it runs nested inside a
compositor that already holds Super -- Umbriel or any other -- because that parent uses
Super for its own bindings and never passes it down.  The file computes it once from the
session it is being loaded into:

```lisp
(defparameter *prefix*
  (if (and *session* (eq (session-mode *session*) :drm)) "Super" "Alt"))

(defun key (chord) (format nil "~A+~A" *prefix* chord))
(define-key (key "Return") (launch "kitty"))     ; Super+Return, or Alt+Return nested
```

A configuration copied from the file inherits the rule by keeping `(key ...)`; a session
on its own TTY gets the desktop convention, one nested in another compositor gets a prefix
that reaches it.  A headless session has no keyboard, so it takes Alt too.

The floating-window layer takes a second modifier, `FLOAT` below: Alt when PREFIX is
Super, and the file's `(key2 ...)` helper.  When PREFIX is Alt that layer uses Ctrl
instead, because Alt+Alt is not a chord and Alt+arrow already focuses; the nested map has
always used Alt+Ctrl for a nudge.

| Keys | Command | What it does |
|---|---|---|
| `PREFIX+Return` | `(launch "kitty")` | the terminal the file names |
| `PREFIX+q` / `PREFIX+Shift+q` | `close-window` / `kill-window` | ask a client to close / end its connection |
| `PREFIX+Left` `Down` `Up` `Right`, `PREFIX+h` `j` `k` `l` | `(focus-window :direction ...)` | focus the window that way on screen |
| `PREFIX+Tab` / `PREFIX+Shift+Tab` | `focus-next-window` / `focus-previous-window` | walk the group's windows in layout order; on a frame's tabs, that cycles them |
| `PREFIX+Shift+Left` `Down` `Up` `Right`, `PREFIX+Shift+h` `j` `k` `l` | `(move-window :direction ...)` | swap the focused window's frame with its neighbour that way |
| `PREFIX+FLOAT+Left` `Right` `Up` `Down` | `(move-floating :direction ...)` | nudge the focused floating window; a nudge that reaches another window's edge or the region's edge lands on it |
| `PREFIX+FLOAT+Shift+Left` `Right` `Up` `Down` | `(resize-floating :direction ...)` | resize the focused floating window from that edge, with the same snapping |
| `PREFIX+1` ... `PREFIX+9` | `(show-group "N")` | show workspace (or tag) N |
| `PREFIX+Shift+1` ... `PREFIX+9` | `(move-to-group "N")` | file the focused window there; in a tag region it adds a tag |
| `PREFIX+bracketleft` / `PREFIX+bracketright` | `(switch-workspace :previous)` / `:next` | step a group, wrapping |
| `PREFIX+Shift+bracketleft` / `bracketright` | `(move-window-to-workspace :previous)` / `:next` | take the focused window a group back or forward |
| `PREFIX+Shift+n` / `PREFIX+Shift+c` | `create-workspace` / `delete-workspace` | a group in / an empty group out |
| `PREFIX+t` / `PREFIX+Shift+t` / `PREFIX+Shift+f` | `cycle-layout` / `(set-layout :master)` / `(set-layout :floating)` | the group's layout |
| `PREFIX+r` / `PREFIX+Shift+r` | `cycle-extent` / `(cycle-extent :direction :previous)` | a scrolling column's width, one preset forward or back |
| `PREFIX+Ctrl+h` / `PREFIX+Ctrl+l` | `(adjust-master-ratio -0.05)` / `0.05` | move the divider |
| `PREFIX+m` / `PREFIX+n` / `PREFIX+Shift+m` | `toggle-maximized` / `minimize` / `unminimize` | a frame fills the area / a window leaves it / comes back |
| `PREFIX+minus` / `PREFIX+Shift+minus` | `scratchpad-toggle` / `move-to-scratchpad` | the scratchpad |
| `PREFIX+o` | `overview-toggle` | the grid of groups |
| `PREFIX+Escape` / `PREFIX+Shift+Escape` | `lock` / `(quit)` | start the lock client now / end the session |
| `XF86AudioRaiseVolume` / `XF86AudioLowerVolume` | the file's `volume` command | `wpctl` by one step |
| `PREFIX+ScrollDown` / `PREFIX+ScrollUp` (and `ScrollLeft`/`ScrollRight`) | `(switch-workspace :next)` / `:previous` | the wheel with a modifier is a key |

**A scroll is a binding too.**  A wheel notch or a touchpad flick is named `ScrollUp`,
`ScrollDown`, `ScrollLeft` or `ScrollRight`, and `(define-key (key "ScrollDown") ...)` puts
a command under it in the same table the keys use -- so it is checked, reloaded and replaced
like any other binding.  One gesture is one command: the first event runs it and the ones
that follow inside 150 ms are consumed without running it again, which is what makes one
flick one step through the groups instead of thirty.  A scroll with no modifier held, or
one whose modifiers match no binding, is the focused client's, so ordinary scrolling is
untouched.

The digits are tolerant on purpose: the number of groups is a command-line choice
(`--workspaces`), so the file's `show-group` and `move-to-group` look the group up and do
nothing when the session has fewer.  A session that starts with fewer groups therefore
starts -- a shipped file that refused to load because group 9 was missing would be a worse
default than a key that does nothing.  `PREFIX+Shift+n` also replaces the built-in
unminimize binding, which the file moves to `PREFIX+Shift+m`; the prefix and FLOAT
together are left for a floating window, because the prefix with an arrow already moves
the tiled one.

What exists today (D142-D162): the model, the commands and the configuration.  `(screens)`,
`(workspaces)`, `(overview)`, `(overview-frames)`, `(split-region ...)`,
`(workspace-split-frame ...)`, `(workspace-focus-frame ...)`,
`(workspace-add-window group client :frame frame :float t)`, `(workspace-tiled-frames ...)`,
`(workspace-floating-frames ...)`, `(rotate-frame)`, `(assign-client ...)`,
`(move-client ...)`, `(matching-rule ...)`, `(end-grab)`, the group lifecycle
(`(region-add-group ...)`, `(region-remove-group ...)`, `(region-prune-groups ...)`,
`(region-ensure-empty-ahead ...)`, `(switch-workspace :next)`), every layout type in the
registry as a layout name, the `define-region`, `define-split`, `set-group-layout`,
`configure-output` and `add-window-rule` setters that build and populate the tree, the pointer drag of a region split's line and of a group's lines
under dwindle, master/stack and scrolling, the bindings that name a region, a group or a step
(D150-D154), the floating frame, the rules that fill it, the drag that moves and resizes
it (D156-D158), the keys that nudge and resize it with snapping to the region's edge,
another window's edge or a grid (D160, D202), and the overview, drawn as a grid of every group with pictures and drop targets and
chosen by keys, click, drag or a close box (D161), and a tree per output, named after the
connector the session programmed; an unnamed existing output keeps its tree and a screen
plugged in later starts on one region (D162).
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
tab strip in an overview tile (a stacked frame shows only its shown tab), a titled frame or a
drag ghost, a tiled grid that paginates, the overview opening when a window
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
| `LAYOUT-FLOATS-P` | whether every frame keeps its own rectangle and can be dragged | `nil` (D250) |

`LAYOUT-INSERTION` is `:column` (append a frame), `:split` (divide the focused frame, as
dwindle does), `:float` (give it its own rectangle) or `:scroll` (a new column at the
right).  `LAYOUT-DISPLAY` is `:frame` (one client per frame, the frame's tab), `:stack`
(every client of every frame, which is what a pile is) or `:single` (only the focused
frame, which is what a monocle is).  `LAYOUT-BOUNDARIES` is the fourth question and the
one that decides whether a line inside a group can be dragged: it returns the lines the
arrangement is divided by, and a policy with nothing to divide returns nothing, because a
line it would ignore is not a control worth offering.  `:dwindle` returns its frame
splits, `:master` returns the column divider while a stack exists (`:master-count` and
`:master-ratio` are the group's own settings), and `:scrolling` returns the line between
the focused column and its neighbour, which writes the group's `:column-width` in pixels
(D151, D152).  A
scrolling column's width is, most specific first: the group's `:column-width` in pixels, the
column's own **extent** (a fraction of the region the column carries with it), the layout's
`:column-width`, the layout's `:default-extent`, and then the share of the region a strip
uses when a column has said nothing.  `:extent-presets` are the fractions `(cycle-extent)`
steps a column through and `(set-extent 2/3)` picks one outright, so a strip can hold a
window worth a third of the screen and another worth all of it.  A strip starts at the
region's left edge while its columns fit -- the first half-width window takes the left
half and the second opens beside it on the right -- and is shifted left by the focused
column's overflow once they do not fit, so a third half-width column puts the second on
the left, takes the right, and pushes the first off the edge (D248).  Because a scrolling
strip lays its columns out from the focused one, a focus change runs the layout for every
way the focus moves -- a key, a click, follow-the-mouse, an activation, a window taking
the keyboard when it maps -- so the windows move with the strip and not only the chrome
(D247).  Replacing a group's layout records the rectangles in force as each frame's own
first, so converting a group from a tiling layout to `:floating` leaves its windows where
they are -- the key frees them to be moved rather than rearranging them (D249), and the
layout answers `LAYOUT-FLOATS-P` so a drag, a key nudge and the pointer shape treat those
frames as floating too (D250).  The group
is handed to the geometry function, not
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
(set-default-layout :centred :margin 8)
```

`--check-config` evaluates the file against a throwaway compositor, so the
`(coppice:define-layout :centred ...)` form registers the name before a setter below it
names it.  A layout that arrives from a plugin loaded at runtime is in the image by the
time the setter that names it runs, because loading is evaluation and the order in the
file is the order of the calls.

The options a setter may carry are shared by every policy: `:master-count`,
`:master-ratio`, `:gaps`, `:margin`, `:column-width`, `:step`.  A policy reads the ones it
knows and ignores the rest, which is what lets a user switch `:type` without editing the
rest of the call.  `(layout-types)` lists what the image has, and
`(layout-documentation :centred)` is the docstring the file gave.

`LAYOUT-BOUNDARIES`, described above, is the fourth question; the classes in
`src/layouts/` are the answers, and a policy that needs neither lines nor insertion can
implement only the geometry.  `:scrolling` also answers with two whole-column operations
that are not boundaries: `CONSUME-FRAME` moves the focused frame into the column before it
and `EXPEL-FRAME` gives it a column of its own after the one it is in, both binding-shaped
with an optional `:group` and both no-ops where there is nothing to merge or split (D155).

**What is not there yet.**  Layout changes between frames are still instant and moving a
scrolling column is not animated; workspace switches crossfade and the overview animates,
which is `SET-ANIMATIONS` (D251).

### 5.8 Decorations: borders, titles and tabs (D163, D164)

**Status:** design accepted and implemented.  `SET-DECORATION` and `ADD-WINDOW-RULE`'s
`:decoration` plist are the chrome and its per-window overrides; the content inset, the rounded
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

The inner rectangle is also what a client is told *before* it has drawn: a window joins its
frame at the commit that asks for its size, its initial configure carries that size, and the
frame -- border, bar and background -- is not drawn until the client's first buffer arrives,
so a window opening is one window appearing rather than a box with nothing in it (D246).

The frame's block travels with its client in the stack.  A window that is focused, clicked or
mapped has its client node raised, and the background, title, tabs and accent are re-placed
directly beneath the client and the border directly above it on every sync, so overlapping
windows show each window's own chrome and border (D249).

```lisp
(set-decoration :border-width 2
            :border-active "#4a90d9"        ; CSS order: #RRGGBB or #RRGGBBAA
            :border-inactive "#2a2a2a"
            :radius 8
            :background-active "#1e1e1ee6"  ; translucent, so the blur has a backdrop
            :background-inactive "#181818e6"
            :blur 12                        ; backdrop blur radius, layout pixels
            :shadow-blur 20                 ; 0 turns the shadow off
            :shadow-colour "#00000080"
            :shadow-x 0
            :shadow-y 4
            :bar :auto                      ; :auto, :always, :never
            :bar-height 26
            :bar-font "Inter 10"            ; a Pango description
            :title-colour-active "#ffffff"
            :title-colour-inactive "#a0a0a0"
            :tab-max-width 220
            :tab-gap 2)

(add-window-rule :app-id "firefox" :decoration '(:bar :never :radius 0))
```

- **One bar, two readings.**  A frame with one client shows its title; a frame with several
  shows one tab per client, the shown one highlighted.  A press on a tab selects that
  client, the same operation as `ROTATE-FRAME` with an index.
- **Active and inactive.**  A frame containing the focused client uses the active colours;
  the rest use the inactive ones.  A focus change damages two borders and two bars, not the
  screen.  The colours are resolved after the keyboard moves, so a group switch colours the
  frame it returns to rather than the one it left (D226).
- **`:bar :auto`** draws a bar for a client that asks for server-side decoration and none
  for one that draws its own; `:always` and `:never` override that.  A client that never
  binds the manager has no preference and gets the bar.  The compositor agrees with the
  mode a client requests rather than overriding it, because decorating a client that has
  drawn its own header bar draws two.  The border is independent: a client-side decoration
  still gets the frame's border unless its width is 0.
- **Per-rule overrides.**  Every key above may also appear in a rule's `:decoration` plist, and the first matching
  rule wins (D157).  A rule with `:border-width 0` and `:radius 0` is a borderless window.
- **Rounded corners** apply to the frame's background, its border and the client inside it:
  the background is a rounded rectangle, the border is the same shape stroked, and the
  client is clipped to the frame's inner radius (radius minus border width) on the corners
  its content rectangle shares with the frame.  A top bar leaves the bottom client corners
  rounded, a bottom bar leaves the top ones, and a barless frame rounds all four (D257).  A
  radius of zero takes the rectangle path, so little or no rounding costs no more than before.
- **Server-side decoration** is negotiated with `zxdg_decoration_manager_v1`; a client that
  never binds it is treated as "no preference" and gets the bar in `:auto`.
- **`:client-side t`** says the session expects its clients to draw their own decorations:
  every negotiation is answered `client-side`, whatever the client asked for, and the frame
  follows that answer, so with `:bar :auto` no window gets a title bar.  It is a
  `SET-DECORATION` key and not a rule key, because it is about the protocol answer every client receives
  rather than one window's chrome; `:bar :always` still draws a bar, and a client that
  cannot negotiate decorations keeps one, since only the compositor can give it a title.  A
  reload that changes it answers the windows already on screen again.
- **Text** is laid out by Pango and drawn from a cached image (`cf.text`, D164), at the
  output's scale, with an ellipsis at the space the bar or tab gives it; the 5x7 bitmap
  font remains the fallback when Pango is absent.  A client with no title shows its
  application id, and a frame with no client draws an empty bar, so an empty slot is
  visible before it is filled.
- **`:blur`** frosts what is already on the screen under the frame's rounded background
  before the translucent `:background-*` colour is painted over it (D251).  It is a
  radius in layout pixels and defaults to 0 (off); the frame needs a translucent
  background for the blur to be visible.  The GLES2 renderer blurs in two offscreen
  passes and the reference renderer uses the same nine-tap kernel on the CPU, so a
  blur is defined in pixels rather than per renderer.
- **`:shadow-blur`, `:shadow-colour`, `:shadow-x`, `:shadow-y`** draw a soft shadow
  under a frame that has a shown client, following the frame's rectangle and corner
  radius (D251).  A zero `:shadow-blur` (the default) draws none; an empty frame slot
  never draws a shadow, because there is no window to lift off the desktop.

What is not in the slice: window buttons and their hit regions, side or bottom bars, dragging
a tab out of a frame, and rich text in a title.

### 5.8.1 Motion: curves, event tables, window transitions and drag physics (D251, D252, D253, D254, D258)

```lisp
(set-animations :enabled t                 ; master switch for every transition
                :duration 0.25             ; seconds; 0 (the built-in default) is instant
                :curve :ease-out           ; default for every event
                :windows-in '(:style :popin :scale 0.5
                              :curve (:spring 1.0 900.0))
                :windows-out '(:style :popin :scale 0.8
                               :curve (:spring 1.0 1400.0))
                :windows-minimize '(:scale 0.8 :curve (:spring 1.0 900.0))
                :windows-move '(:curve (:spring 1.0 800.0))
                :windows-resize '(:curve (:spring 1.0 900.0))
                :windows-opacity '(:curve (:spring 1.0 900.0))
                :workspaces '(:style :slide :curve (:spring 1.0 800.0))
                :overview '(:curve (:spring 1.0 800.0)
                            :workspace-curve (:spring 1.0 1000.0))
                :scratchpad '(:dim 0.8 :blur nil)
                :dialogs '(:dim 0.3)
                :border '(:curve (:spring 1.0 900.0))
                :dim-unfocused '(:dim 0.0)
                :layers '(:enabled nil)
                :windows-drag '(:physics t :stiffness 36.0 :damping 6.5
                                :coupling 100.0 :pointer-response 2.0
                                :max-displacement-px 200.0
                                :settle-after-pause-s 0.25))
```

Every event table takes `:enabled`, `:duration` and `:curve`, inheriting the top-level
values when it names none.  Its own extras:

| Event | Extras | What it animates |
| --- | --- | --- |
| `:windows-in` | `:style`, `:scale`, `:effect` | a window opening: `:popin`, `:zoom`, `:slide`, `:fade`, `:none` |
| `:windows-out` | `:style`, `:scale`, `:effect` | a window closing, keeping its last frame until the end |
| `:windows-minimize` | `:scale`, `:effect` | floating minimize and restore toward the bottom centre |
| `:windows-move` | none | a window's position during reflow, maximize and restore |
| `:windows-resize` | none | its frame size while the client stays at native pixel scale and is clipped |
| `:windows-opacity` | none | focus/target changes to a window rule's `:opacity` |
| `:workspaces` | `:style`, `:effect` | workspace switching: `:slide`, `:fade`, `:reveal` |
| `:overview` | `:workspace-curve`, `:effect` | open/close and the selection ring's navigation |
| `:scratchpad` | `:dim`, `:blur` | the backdrop behind a visible scratchpad |
| `:dialogs` | `:dim` | the shade over a parent while a parented toplevel is attached |
| `:border` | none | the focus-border colour |
| `:dim-unfocused` | `:dim` | the dark shade over unfocused window content |
| `:layers` | none | layer-shell map fades |
| `:windows-drag` | `:physics` plus tuning | the elastic-sheet drag |

Move and resize run on independent timelines, so a slow move can still resize quickly.
While a size animates, the frame's chrome follows the animating rectangle, but the client's
own pixels keep their native scale: its node rides the frame's origin and is clipped to the
animating content rectangle, so a terminal's text does not stretch with the window and then
snap back when the animation ends (D253).  A client commit during the animation still
refreshes its window-geometry clip, even though the animation owns the node's position, so
a wider buffer is not left clipped to its old width when the motion settles (D254).  A
pointer grab suppresses layout animation because the drag is the motion.  `:slide` for workspaces moves the old group out and the new
one in by one region width; `:reveal` wipes the incoming group in over the outgoing one with
a horizontal clip that follows the group order (left to right forward, right to left back),
without blending the two pictures (D253).  Dim and blur stay active with animation off.

**Curves.**  A curve is a built-in name (`:linear`, `:ease`, `:ease-in`, `:ease-out`,
`:ease-in-out`, `:ease-in-cubic`, `:ease-out-cubic`, `:ease-in-out-cubic`,
`:ease-out-quad`, `:snappy`, `:bounce`, `:elastic`), a cubic Bézier as four numbers
(`'(0.05 0.9 0.1 1.0)`) or a comma-separated string, a spring as `(:spring damping
stiffness)` or `"spring:1,900"`, a function from 0..1 to 0..1, or a name registered
with `DEFINE-CURVE`.  Spring damping below 1 overshoots, 1 arrives without overshoot,
above 1 approaches more slowly, and greater stiffness settles faster; a spring chooses
its own duration, so `:duration` does not apply to it.

```lisp
(define-curve :my-bezier '(0.05 0.9 0.1 1.0))
(define-curve :my-bounce '(:spring 0.5 200))
```

**Effects.**  `:effect` names a shader preset from the registry in `cf.render`; the
transition applies it to the picture nodes it animates (the client's buffer, snapshot or
text) at full strength at the start and fades it to identity as the transition settles.
The shipped presets are `:pixelate`, `:wave`, `:ripple` and `:swirl`; `:none` clears it.
They are honoured by the window open, close and minimize, workspace and overview
transitions.  The `:reveal` style remains a spatial clip wipe rather than a shader
effect.

Each preset has a GLES2 fragment shader and a CPU warp function so both renderers draw
the same shape; a configuration can register its own name with both halves:

```lisp
(define-effect :mirror
  :glsl "precision mediump float;
         varying vec2 v_texcoord;
         uniform sampler2D texture_sampler;
         uniform vec2 uv_origin;
         uniform vec2 uv_scale;
         void main() {
             vec2 uv = vec2(1.0 - v_texcoord.x, v_texcoord.y);
             gl_FragColor = texture2D(texture_sampler, uv_origin + uv * uv_scale);
         }"
  :pixel (lambda (u v progress width height)
           (declare (ignore progress width height))
           (values (- 1d0 u) v)))

(set-animations :windows-in '(:effect :mirror :duration 0.2))
```

The shader contract is GLSL ES 1.00: `v_texcoord` runs from `(0,0)` at the rectangle's
top-left to `(1,1)` at its bottom-right; `uv_origin` and `uv_scale` map that logical
square to the sampler; `progress` runs `0..1`, with `0` the identity; `size` is the
rectangle in device pixels and `texel_size` its reciprocal.  The fragment shader samples
`texture2D(texture_sampler, uv_origin + uv * uv_scale)`.  The CPU function receives `(U V
PROGRESS WIDTH HEIGHT)` and returns the source `(U V)`.  A shader-only effect still draws
on the GLES2 renderer and leaves the picture unchanged on the reference pixman renderer,
which has no shader compiler.  An unknown `:effect` name is refused when the configuration
is read rather than drawing nothing silently.

**Drag physics.**  With `:windows-drag :physics t` (and the master switch on), dragging a
floating window bends its content like an elastic sheet pinned under the pointer and
settles when released or held still.  Out-of-range tuning values are clamped and logged;
they apply from the next drag.  `:stiffness` (1..10000, default 36) is how strongly the
sheet returns to rest, `:damping` (1..100, default 6.5) how fast wobble decays,
`:coupling` (0..10000, default 100) the rigidity between neighbours, `:pointer-response`
(0..10, default 2) how far pointer motion loads the sheet (0 keeps the window rigid),
`:max-displacement-px` (1..4000, default 200) the excursion cap, and
`:settle-after-pause-s` (0.1..5, default 0.25) the rendering pause after which the sheet
snaps back to rest.  The window's content is drawn as one snapshot warped over the
deforming mesh, and the frame's shadow, background, border, title, tabs, highlight and
shade follow the same lattice field, so there are no tile seams and the whole frame bends
with the client; the live client node returns when it settles (D253, D256).  The snapshot
is kept directly above the frame's background and title on every motion, so a layout sync
cannot re-place the opaque chrome over the dragged picture (D255).

```
./scripts/coppice.sh --check-config
```

A reload resets all animation tables to the built-in instant defaults (master on,
duration zero, curve `:ease-out-cubic`), clears curves registered with `DEFINE-CURVE`,
and clears effects registered with `DEFINE-EFFECT` back to the shipped presets.  The old
`:workspace-duration`, `:overview-duration` and `:easing` spellings still work and are
equivalent to setting the matching table.

### 5.9 Idle: blanking and the session lock (D174)

```lisp
(set-idle-policy :timeout 300  ; five minutes: ask for a lock
                  :blank 600   ; ten minutes: screen black
                  :lock-command '("swaylock" "-c" "101010"))
```

- **Both delays are absolute**, measured from the last input, so `:blank` smaller than
  `:timeout` is "black first, lock later".  Either may be omitted, and a file that never
  calls the setter never starts the timer: a session that did not ask to lock must not.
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
- **`(lock-now)`** is a command a key may be bound to: `(define-key "Super+l" (lock-now))` locks now, as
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

- Loading: a file is evaluated as Lisp; a computed value and a loop reach the setters; a
  form that signals is reported with the file and the session keeps running with the
  changes the earlier forms made.
- Setters: one fixture per component; a list option is a list, a colour is converted, a key
  is parsed into a mask and a key name.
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
