#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Edgar Denny
# SPDX-License-Identifier: GPL-3.0-or-later
#
# The first-frame gate (clause 22): a real terminal opens once, at its slot, with
# nothing drawn before it.
#
#   /usr/bin/kitty                     -> the client: it picks a size of its own when it
#                                         is told "you choose", which is the flash
#   scripts/first-frame-gate.lisp      -> a coppice session, the configure it sent, the
#                                         sizes the window was drawn at, and the pixels
#
# What this gate is for: the compositor must know a window's slot at the commit that
# asks the client for its size, so the client's first buffer is already the right one.
# A unit test can assert the handshake on fakes; only a real client can say whether the
# size it was given is the size it drew (D246).
#
# Requires /usr/bin/kitty; exit status 77 means it is not installed, which the gate
# reports as SKIP rather than as a failure.

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

runtime_dir="$(mktemp -d "${TMPDIR:-/tmp}/cl-wayland-first-frame.XXXXXX")"
chmod 700 "$runtime_dir"
log="$runtime_dir/gate.log"

cleanup() { rm -rf "$runtime_dir"; }
trap cleanup EXIT

client="$(command -v kitty 2>/dev/null)"
if [ -z "$client" ]; then
  printf 'first-frame-gate: kitty is not installed; skipping\n' >&2
  exit 77
fi

fail() {
  printf 'first-frame-gate: %s\n' "$*" >&2
  for file in "$log" "$runtime_dir/kitty.log"; do
    [ -f "$file" ] && { printf '  --- %s ---\n' "$(basename "$file")" >&2
                        tail -n 20 "$file" | sed 's/^/  /' >&2; }
  done
  exit 1
}

XDG_RUNTIME_DIR="$runtime_dir" WAYLAND_DISPLAY=wayland-0 \
  KITTY="$client" FIRST_FRAME_RUNTIME_DIR="$runtime_dir" \
  FIRST_FRAME_LOG_DIR="$runtime_dir" CL_WAYLAND_ROOT="$repo_root" \
  sbcl --noinform --non-interactive --no-userinit --no-sysinit \
  "${sbcl_evals[@]}" \
  --load "$repo_root/scripts/first-frame-gate.lisp" > "$log" 2>&1
status=$?

cat "$log"

[ "$status" -eq 0 ] || fail "a window was drawn at the wrong size, or before its slot was known"

printf 'first-frame-gate: %s checks passed\n' "$(grep -ac '^  ok   ' "$log")"
