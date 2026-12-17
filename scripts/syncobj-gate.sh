#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Edgar Denny
# SPDX-License-Identifier: GPL-3.0-or-later
#
# The explicit-sync gate: DRM synchronization objects through
# cf.backend.drm and cf.syncobj, on a render node with no master and no mode set.
# A machine with no render node or no timeline-syncobj capability is a skip (77).

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

log="$(mktemp "${TMPDIR:-/tmp}/cl-wayland-syncobj-gate.XXXXXX")"
cleanup() { rm -f "$log"; }
trap cleanup EXIT

sbcl --noinform --non-interactive --no-userinit --no-sysinit \
  "${sbcl_evals[@]}" \
  --load "$repo_root/scripts/syncobj-gate.lisp" > "$log" 2>&1
status=$?

cat "$log"

case "$status" in
  0)  exit 0 ;;
  77) exit 77 ;;
  *)  printf 'syncobj-gate: the probe failed\n' >&2
      tail -n 40 "$log" >&2
      exit 1 ;;
esac
