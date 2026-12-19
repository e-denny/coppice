#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Edgar Denny
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Take a screenshot of the session in $WAYLAND_DISPLAY.
#
#   ./scripts/screenshot.sh                    ./screenshot.png
#   ./scripts/screenshot.sh /tmp/shot.png
#   ./scripts/screenshot.sh --region 0,0,640,480 /tmp/corner.png
#   ./scripts/screenshot.sh --include-cursor   ./screenshot.png
#
# It is an ordinary client: it binds zwlr_screencopy_manager_v1, wl_shm and
# wl_output, allocates the buffer the compositor asks for and writes what comes
# back as a PNG.  Nothing about it knows which compositor is on the other end.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

exec sbcl --noinform --non-interactive --no-userinit --no-sysinit \
  "${sbcl_evals[@]}" \
  --load "$repo_root/scripts/screenshot.lisp" \
  --eval '(uiop:quit (rattoon-screenshot:main))' \
  -- "$@"
