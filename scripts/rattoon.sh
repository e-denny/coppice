#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Edgar Denny
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Start rattoon from this checkout: load the system and hand the command line to
# RATTOON:MAIN, which is where the modes, the flags and their defaults live.
#
#   ./scripts/rattoon.sh                    a session -- nested when WAYLAND_DISPLAY
#                                           names a live compositor, headless otherwise
#   ./scripts/rattoon.sh --nested           a window inside the session you are in
#   ./scripts/rattoon.sh --drm              take a VT; draws with the GPU
#   ./scripts/rattoon.sh --drm --no-gl      the same, with the reference renderer
#   ./scripts/rattoon.sh --check-config     validate the configuration and exit
#   ./scripts/rattoon.sh --drm --eval-socket --slynk
#
# Every argument is rattoon's own (`./scripts/rattoon.sh --help` prints the list);
# none is interpreted here.  The GPU is the compositor's own default (D229), so it is
# not passed from here: one place decides how a session draws, and a machine whose EGL
# cannot be opened is told so and falls back to the reference renderer rather than
# refusing to start.  `--no-gl` is the way to ask for that deliberately.
#
# The one thing this script decides is where the Lisp
# comes from -- this checkout on ASDF's source registry, and CFFI from Quicklisp,
# found by scripts/lib.sh -- which is the same image the test scripts load -- and
# which configuration file a session reads: $XDG_CONFIG_HOME/rattoon/init.lisp,
# the user's own copy, named here so the file this launcher uses is one line you
# can read (RATTOON_CONFIG overrides it).  rattoon's own default resolves to the
# same path; passing it explicitly means an installed copy under $XDG_DATA_DIRS
# cannot quietly take its place.  When the user file is absent, no --config is
# passed at all, so the shipped rattoon/config/init.lisp is used exactly as it
# would be without this script.
#
# It is not fast startup: each launch loads and (on the first one) compiles the
# protocol system into SBCL's fasl cache.  A saved image is the fix, and it is a
# packaging item (docs/roadmap.md), not something this wrapper should hide.
#
# CL_WAYLAND_HEAP_MB overrides the heap (default 4096), because a cold image
# compiles the vendored protocols and that is a sharp allocation peak -- the same
# variable and the same reason as scripts/run-tests.sh.
#
# Two variables leave this script rather than being left to chance, because a session
# started from a text console inherits less than a session a login manager started
# (D233).  SSH_AUTH_SOCK is taken back from the user manager when the login environment
# has none -- that is where gcr-ssh-agent publishes it -- so a program in this session
# can reach an agent.  WAYLAND_DISPLAY goes the other way, and the session itself
# publishes it once its socket is bound: the launcher cannot, because rattoon chooses
# the socket name, and a session that does not publish leaves portals and other
# bus-activated services addressing the compositor it was started from.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

heap_mb="${CL_WAYLAND_HEAP_MB:-4096}"

# The configuration a session reads.  RATTOON_CONFIG names another file; a run that
# passes --config or --check-config already says which file it means, so it wins and
# nothing is added.
config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
config_file="${RATTOON_CONFIG:-$config_home/rattoon/init.lisp}"
arguments=("$@")
names_config=0
for argument in "${arguments[@]}"; do
  case "$argument" in
    --config | --check-config) names_config=1 ;;
  esac
done
if [ "$names_config" -eq 0 ] && [ -f "$config_file" ]; then
  arguments+=(--config "$config_file")
fi

# --help and --check-config open no socket, so they must work on a machine with no
# runtime directory at all: a bare VT, a container, a terminal on a fresh install.
needs_socket=1
for argument in "$@"; do
  case "$argument" in
    --help | -h | --check-config) needs_socket=0 ;;
  esac
done

if [ "$needs_socket" -eq 1 ]; then
  if [ -z "${XDG_RUNTIME_DIR:-}" ]; then
    cat >&2 <<'MESSAGE'
error: XDG_RUNTIME_DIR is not set, so the Wayland socket has nowhere to go.
       A session manager normally sets it; started by hand on a VT:
         export XDG_RUNTIME_DIR="/run/user/$(id -u)"    # what logind creates
       or a private one of your own (the socket refuses a directory others can
       read, so mode 0700).
MESSAGE
    exit 1
  fi
  if [ ! -d "$XDG_RUNTIME_DIR" ]; then
    printf 'error: XDG_RUNTIME_DIR (%s) is not a directory\n' "$XDG_RUNTIME_DIR" >&2
    exit 1
  fi

  # A session started from a text console inherits nothing but the login environment,
  # while the sockets that serve it belong to the user manager: gcr-ssh-agent, for one,
  # publishes SSH_AUTH_SOCK with `systemctl --user set-environment` when it starts at
  # login.  Without taking it back, nothing this session starts can reach an SSH agent --
  # a git push from a window asks for a passphrase on the terminal it was typed in, and
  # one from a program with no terminal asks for an askpass program this machine does not
  # have.  A login manager's session would have handed the variable down; a TTY start has
  # to fetch it.  Best effort: no user manager means a smaller environment, not a session
  # that refuses to start, so a missing systemctl or a failing one is not an error.
  if [ -z "${SSH_AUTH_SOCK:-}" ] && command -v systemctl >/dev/null 2>&1; then
    agent_socket="$(systemctl --user show-environment 2>/dev/null \
      | sed -n 's/^SSH_AUTH_SOCK=//p' || true)"
    if [ -n "$agent_socket" ]; then
      export SSH_AUTH_SOCK="$agent_socket"
    fi
  fi
fi

# The eval channel is on for every session this launcher starts: a running session
# answers `(rattoon:workspaces)`, `(rattoon:switch-workspace "2")` and the rest over a
# 0600 socket beside the Wayland one, which is the same trust boundary as the session
# itself.  It is the only way to ask a live session what its frames and layouts actually
# are, and a defect that shows only on screen in a session nobody can introspect has to
# be diagnosed from pixels alone.  Naming `--eval-socket PATH` yourself keeps your path;
# there is no opt-out, because the cost of a session that cannot be asked a question has
# already been paid once.
names_eval_socket=0
for argument in "${arguments[@]}"; do
  case "$argument" in
    --eval-socket | --eval-socket=*) names_eval_socket=1 ;;
  esac
done
if [ "$needs_socket" -eq 1 ] && [ "$names_eval_socket" -eq 0 ]; then
  arguments+=(--eval-socket)
fi

# The `--` is what makes the arguments the script's own: SBCL ends its option
# processing there and `uiop:command-line-arguments` keeps them verbatim, leading
# "--" and all -- hence the REST, which is the tail RATTOON:MAIN parses.
exec sbcl --noinform --dynamic-space-size "$heap_mb" \
  --non-interactive --no-userinit --no-sysinit \
  "${sbcl_evals[@]}" \
  --eval '(asdf:load-system "rattoon")' \
  --eval '(uiop:quit (rattoon:main (rest (uiop:command-line-arguments))))' \
  -- "${arguments[@]}"
