#!/usr/bin/env bash
# Windows wrapper for extras/lstm/test/consumer_smoke.py: links the LSTM runners through the shipped
# ETNPExtras.cmake and compares the fixture .pte outputs with their goldens.
#
# The prefix is self-describing (BUILDINFO carries platform=), so the compiler and CRT come from the
# artifact under test rather than from an argument that could disagree with it.
#
# Usage: lstm_consumer_smoke-windows.sh <et-prefix> <lstm-fixture-dir>
# Must run under the VS dev shell via build-runtime.ps1. `python` needs numpy
# (requirements/extras-build.txt).
set -euo pipefail
PREFIX="${1:?usage: lstm_consumer_smoke-windows.sh <et-prefix> <lstm-fixture-dir>}"
FIXTURES="${2:?usage: lstm_consumer_smoke-windows.sh <et-prefix> <lstm-fixture-dir>}"
HERE="$(cd "$(dirname "$0")" && pwd)"

command -v cygpath >/dev/null 2>&1 \
  || { echo "FAIL: cygpath not on PATH -- run me under Git-Bash via build-runtime.ps1" >&2; exit 1; }
[ -f "$PREFIX/BUILDINFO" ] \
  || { echo "FAIL: $PREFIX/BUILDINFO missing; is this an unpacked tarball?" >&2; exit 1; }
PLATFORM="$(sed -n 's/^platform=\(.*\)$/\1/p' "$PREFIX/BUILDINFO")"
[ -n "$PLATFORM" ] || { echo "FAIL: no platform= line in $PREFIX/BUILDINFO" >&2; exit 1; }
# shellcheck source=../scripts/lib/configure-base.sh
. "$HERE/../scripts/lib/configure-base.sh"
ETNP_RUNNER_CMAKE_ARGS="$(extras_cmake_flags "$PLATFORM")" || exit 2
export ETNP_RUNNER_CMAKE_ARGS
echo ">> prefix platform: $PLATFORM ($ETNP_RUNNER_CMAKE_ARGS)"

FIXTURES_DIR="$(cygpath -m "$FIXTURES")" ETNP_PREFIX="$(cygpath -m "$PREFIX")" \
  python "$(cygpath -m "$HERE/../extras/lstm/test/consumer_smoke.py")"
