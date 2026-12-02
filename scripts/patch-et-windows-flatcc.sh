#!/usr/bin/env bash
# Force a Release build of ET's host flatcc CLI on Windows. third-party/CMakeLists.txt builds it via
# the flatcc_ep ExternalProject (through the third-party/flatcc-host wrapper project) and passes no
# CMAKE_BUILD_TYPE, so the single-config Ninja sub-build takes flatcc's own Debug default and writes
# a debug-postfixed bin/flatcc_d.exe. ET imports bin/flatcc.exe, so etdump schema generation then
# fails with "'...\flatcc_ep\bin\flatcc.exe' is not recognized". Only the devtools variant reaches
# this: flatcc_ep is configured only when EXECUTORCH_BUILD_DEVTOOLS=ON. flatbuffers_ep needs no such
# fix, because its build forces Release internally.
#
# Idempotent: safe to re-run against an already-patched tree, matching this repo's convention that
# the recipe never fails on already-patched sources. NOT gated on the host OS internally -- the
# caller (build-runtime.sh) decides WHEN to invoke this inside its own IS_WINDOWS check; this script
# always performs the edit when called, which is what makes it testable hermetically on any host
# (test/patch_et_windows_flatcc.test.sh).
#
# The checks below verify the POST-condition, not sed's exit status: sed exits 0 whether or not a
# pattern matched, so a moved anchor would otherwise be a silent no-op.
#
# Usage: patch-et-windows-flatcc.sh <et-src>
set -euo pipefail
ET_SRC="${1:?usage: patch-et-windows-flatcc.sh <et-src>}"
[ -d "$ET_SRC" ] || { echo "patch-et-windows-flatcc.sh: no such tree: $ET_SRC" >&2; exit 1; }
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/portable.sh"
TP="$ET_SRC/third-party/CMakeLists.txt"
[ -f "$TP" ] || { echo "patch-et-windows-flatcc.sh: missing $TP" >&2; exit 1; }

echo ">> patching flatcc_ep CMAKE_ARGS to force -DCMAKE_BUILD_TYPE=Release"
if ! grep -qF -- '-DCMAKE_BUILD_TYPE=Release' "$TP"; then
  # POSIX newline-in-replacement (backslash + literal newline): BSD sed would insert GNU's `\n` as a
  # plain 'n'.
  sed_inplace 's#\(^    -DFLATCC_INSTALL=ON\)$#\1\
    -DCMAKE_BUILD_TYPE=Release#' "$TP"
fi
grep -qF -- '-DCMAKE_BUILD_TYPE=Release' "$TP" || {
  echo "patch-et-windows-flatcc.sh: -DFLATCC_INSTALL=ON anchor not found in $TP" >&2
  echo "  -- the ET pin probably moved; regenerate this script's pattern against the new pin." >&2
  exit 1; }
[ "$(grep -cF -- '-DCMAKE_BUILD_TYPE=Release' "$TP")" -eq 1 ] || {
  echo "patch-et-windows-flatcc.sh: -DCMAKE_BUILD_TYPE=Release appears more than once in $TP" >&2
  exit 1; }
