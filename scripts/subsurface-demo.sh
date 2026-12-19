#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Edgar Denny
# SPDX-License-Identifier: GPL-3.0-or-later
#
# A demonstration sub-surface client: a window with a second surface inside it, in
# $WAYLAND_DISPLAY.
#
#   ./scripts/subsurface-demo.sh                    a window, a child above it
#   ./scripts/subsurface-demo.sh --offset 40,30     move the child
#   ./scripts/subsurface-demo.sh --place below      put the child under the parent
#   ./scripts/subsurface-demo.sh --mode desync      the child applies its own commit
#   ./scripts/subsurface-demo.sh --hold 5           stay up for five seconds
#
# It is the consumer wl_subcompositor needs in order to be exercised end to end;
# without --hold it exits as soon as the frames it asked for have arrived.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

exec sbcl --noinform --non-interactive --no-userinit --no-sysinit \
  "${sbcl_evals[@]}" \
  --load "$repo_root/scripts/subsurface-demo.lisp" \
  --eval '(uiop:quit (rattoon-subsurface-demo:main))' \
  -- "$@"
