#!/usr/bin/env bash
# Hermetic coverage for the Windows flatcc Release fix (scripts/patch-et-windows-flatcc.sh). No ET
# checkout, no build: operates on the real third-party/CMakeLists.txt fixture. Proves that
# flatcc_ep's CMAKE_ARGS gains -DCMAKE_BUILD_TYPE=Release exactly once and inside flatcc_ep, that a
# second run is byte-identical, and that a moved anchor is a hard error.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/assert.sh"
. "$here/../scripts/lib/portable.sh"
script="$here/../scripts/patch-et-windows-flatcc.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mk_tree() { # <root>
  mkdir -p "$1/third-party"
  cp "$here/fixtures/etpatch/thirdparty-CMakeLists.txt" "$1/third-party/CMakeLists.txt"
}

mk_tree "$tmp/et"
tp="$tmp/et/third-party/CMakeLists.txt"
bash "$script" "$tmp/et" >"$tmp/out1" 2>&1
assert_eq "$?" "0" "first run succeeds"
assert_eq "$(grep -cF -- '-DCMAKE_BUILD_TYPE=Release' "$tp")" "1" \
  "CMAKE_BUILD_TYPE=Release appears exactly once"
# It must land in flatcc_ep's CMAKE_ARGS, not in some other ExternalProject that happens to share
# the anchor's indentation.
region="$(awk '/^  flatcc_ep$/,/BUILD_BYPRODUCTS/' "$tp")"
assert_contains "$region" '-DCMAKE_BUILD_TYPE=Release' "the flag lands inside flatcc_ep"
# Upstream already suffixes the flatc/flatcc byproducts with .exe on a Windows host. If that ever
# regresses, the Release fix alone no longer makes the devtools build work.
assert_contains "$(cat "$tp")" 'BUILD_BYPRODUCTS <INSTALL_DIR>/bin/flatcc${_executorch_host_executable_suffix}' \
  "upstream's host-suffixed flatcc byproduct is present"

# Idempotency: build-runtime.sh re-runs against a persisted checkout that may already be patched.
cp "$tp" "$tmp/after1.txt"
bash "$script" "$tmp/et" >"$tmp/out2" 2>&1
assert_eq "$?" "0" "second run succeeds"
diff -q "$tmp/after1.txt" "$tp" >/dev/null 2>&1
assert_eq "$?" "0" "second run is byte-identical to the first (true idempotency)"

# Drift: the -DFLATCC_INSTALL=ON anchor is gone -> hard error, not a silent no-op.
mk_tree "$tmp/drift"
sed_inplace '/-DFLATCC_INSTALL=ON$/d' "$tmp/drift/third-party/CMakeLists.txt"
out="$(bash "$script" "$tmp/drift" 2>&1)"
assert_eq "$?" "1" "missing FLATCC_INSTALL=ON anchor is a hard error"
assert_contains "$out" "pin probably moved" "drift failure explains itself"

bash "$script" >/dev/null 2>&1
assert_eq "$?" "1" "missing argument is an error"
bash "$script" "$tmp/nonexistent" >/dev/null 2>&1
assert_eq "$?" "1" "nonexistent tree is an error"

exit "$ASSERT_FAILS"
