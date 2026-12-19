#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Edgar Denny
# SPDX-License-Identifier: GPL-3.0-or-later
#
# List the windows of the session in $WAYLAND_DISPLAY, or act on one.
#
#   ./scripts/toplevels.sh                       list: number, app-id, title, active
#   ./scripts/toplevels.sh activate 2            bring the second window forward
#   ./scripts/toplevels.sh activate --app-id editor
#   ./scripts/toplevels.sh close --title "Notes"
#
# It is an ordinary client: it binds zwlr_foreign_toplevel_manager_v1 and reads
# what the compositor says, then asks for one thing with a request the protocol
# defines.  Nothing about it knows which compositor is on the other end.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

exec sbcl --noinform --non-interactive --no-userinit --no-sysinit \
  "${sbcl_evals[@]}" \
  --load "$repo_root/scripts/toplevels.lisp" \
  --eval '(uiop:quit (rattoon-toplevels:main))' \
  -- "$@"
