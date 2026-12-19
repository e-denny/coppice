#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Edgar Denny
# SPDX-License-Identifier: GPL-3.0-or-later
#
# The Xwayland gate: a real headless rattoon session starts the real
# xwayland-satellite on demand, a real libxcb client (xprop) connects, the
# satellite is killed and restarted, and teardown removes the X11 socket and lock.
# A machine without xwayland-satellite or xprop is a skip (77).

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if ! command -v xwayland-satellite >/dev/null 2>&1; then
  printf 'xwayland-gate: skip xwayland-satellite is not installed\n'
  exit 77
fi
if ! command -v xprop >/dev/null 2>&1; then
  printf 'xwayland-gate: skip xprop is not installed\n'
  exit 77
fi

runtime_dir="$(mktemp -d "${TMPDIR:-/tmp}/cl-wayland-xwayland-gate.XXXXXX")"
log="$(mktemp "${TMPDIR:-/tmp}/cl-wayland-xwayland-gate-log.XXXXXX")"
chmod 700 "$runtime_dir"
cleanup() { rm -rf "$runtime_dir" "$log"; }
trap cleanup EXIT

XWAYLAND_GATE_RUNTIME_DIR="$runtime_dir" \
  sbcl --noinform --non-interactive --no-userinit --no-sysinit \
  "${sbcl_evals[@]}" \
  --load "$repo_root/scripts/xwayland-gate.lisp" > "$log" 2>&1
status=$?

cat "$log"

case "$status" in
  0)  exit 0 ;;
  77) exit 77 ;;
  *)  printf 'xwayland-gate: the gate failed\n' >&2
      tail -n 40 "$log" >&2
      exit 1 ;;
esac
