#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Edgar Denny
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Run the test suite (Rove) from a clean image.  Exit status is the verdict, so
# `make check` and CI see a failing assertion as a failing command.
#
#   ./scripts/run-tests.sh                     every suite, which is the verdict
#   ./scripts/run-tests.sh screencopy          the suites whose names contain that word
#   ./scripts/run-tests.sh buffer server       any suite matching any word, in run order
#   ./scripts/run-tests.sh --list              the suite names, one per line
#   TEST_VERBOSE=1 ./scripts/run-tests.sh wire every assertion instead of dots
#
# A word is a case-insensitive substring of the suite's package name, and a word that
# matches nothing fails the run rather than passing it, so a typo cannot read as green.
# The full suite takes minutes; name the suites you touched while working and leave the
# whole run for the last check.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Colour is for humans at a terminal; logs and CI get plain text.
color_eval=""
if [ ! -t 1 ] || [ -n "${NO_COLOR:-}" ]; then
  color_eval='(setf rove:*enable-colors* nil)'
fi

# Compiling twenty-odd test systems in one image is a large, sharp allocation
# peak.  The default heap is enough most of the time and not every time, so the
# suite gets room: a heap exhaustion during compilation reads as a test failure
# and is not one.
exec sbcl --dynamic-space-size "${CL_WAYLAND_TEST_HEAP_MB:-4096}" \
  --non-interactive --no-userinit --no-sysinit \
  "${sbcl_evals[@]}" \
  --eval '(asdf:load-system "cl-wayland-tests")' \
  ${color_eval:+--eval "$color_eval"} \
  --eval '(wayland.test.runner:main)' \
  -- "$@"
