#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Edgar Denny
# SPDX-License-Identifier: GPL-3.0-or-later
#
# A demonstration lock client: take the session in $WAYLAND_DISPLAY with
# ext-session-lock, cover the output, and give it back on a key press or a timer.
#
#   ./scripts/lock-demo.sh                       lock; unlock on a key press
#   ./scripts/lock-demo.sh --unlock-after 3      lock; unlock after three seconds
#   ./scripts/lock-demo.sh --colour 203040       fill the lock surface with that colour
#
# It authenticates nobody, and it is not a product lock screen: it exists so the
# compositor's idle-triggered lock flow can be driven end to end without a person
# at the keyboard.  A real lock client asks PAM for a password; that is a product
# decision of its own (see docs/roadmap.md).

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

exec sbcl --noinform --non-interactive --no-userinit --no-sysinit \
  "${sbcl_evals[@]}" \
  --load "$repo_root/scripts/lock-demo.lisp" \
  --eval '(uiop:quit (rattoon-lock-demo:main))' \
  -- "$@"
