#!/usr/bin/env bash
# classify-gate.sh picks tier1/tier2/full from a changed-files list, with the gh
# release lookup stubbed via GATE_RELEASE_TAG and the ET tag via GATE_ET_TAG.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/assert.sh"
root="$here/.."
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fail=0

run() {  # run <changed-lines> ; sets $out (mode/etver/release_tag)
  printf '%s\n' "$1" > "$tmp/ch"
  out="$(GATE_ET_TAG="${GATE_ET_TAG:-v1.3.1}" "$root/scripts/classify-gate.sh" "$tmp/ch")"
}
mode() { printf '%s\n' "$out" | sed -n 's/^mode=//p'; }
check() { [ "$(mode)" = "$2" ] || { echo "FAIL [$1]: mode=$(mode) want=$2"; fail=1; }; }

# a build-runtime.sh change is always full, even with a release present
GATE_RELEASE_TAG="v1.3.1-2" run "build-runtime.sh"                ; check buildsh full
# pure kernel edit, release exists -> tier1
GATE_RELEASE_TAG="v1.3.1-2" run "extras/lstm/runtime/lstm_cell.cc"; check kernel tier1
# AOT change -> tier2
GATE_RELEASE_TAG="v1.3.1-2" run "extras/lstm/aot/etnp_lstm_op.py" ; check aot   tier2
# schema generator -> tier2
GATE_RELEASE_TAG="v1.3.1-2" run "extras/generate_schema_header.py"; check schema tier2
# extra.yaml (op name/schema) -> tier2
GATE_RELEASE_TAG="v1.3.1-2" run "extras/lstm/extra.yaml"          ; check yaml  tier2
# fixture-defining files live under aot/ -> tier2 (guards the classification bug this fixes)
GATE_RELEASE_TAG="v1.3.1-2" run "extras/lstm/aot/lstm_case.py"    ; check case  tier2
GATE_RELEASE_TAG="v1.3.1-2" run "extras/lstm/aot/emit_fixtures.py"; check emit  tier2
# no matching release -> full (even for a pure kernel edit)
GATE_RELEASE_TAG="" run "extras/lstm/runtime/lstm_cell.cc"        ; check norelease full
# etver is derived from the ET tag (GATE_ET_TAG override, via run())
GATE_RELEASE_TAG="v1.3.1-2" run "extras/lstm/runtime/lstm_cell.cc"
printf '%s\n' "$out" | grep -q '^etver=1.3.1$' || { echo "FAIL etver parse"; fail=1; }

# etver derived from the REAL build-runtime.sh --print-et-tag when GATE_ET_TAG is unset
# (integration: proves classify reads the pin without regex-scraping the source)
printf 'extras/lstm/runtime/lstm_cell.cc\n' > "$tmp/ch"
out="$(GATE_RELEASE_TAG="v1.3.1-2" "$root/scripts/classify-gate.sh" "$tmp/ch")"
printf '%s\n' "$out" | grep -q '^etver=1.5.1$' || { echo "FAIL: etver via --print-et-tag"; fail=1; }

# transient gh failure (no GATE_RELEASE_TAG) exits non-zero — must NOT silently emit full
printf 'extras/lstm/runtime/lstm_cell.cc\n' > "$tmp/ch"
if GATE_ET_TAG="v1.3.1" GATE_GH_CMD="false" GATE_RETRY_SLEEP=0 \
     "$root/scripts/classify-gate.sh" "$tmp/ch" >/dev/null 2>&1; then
  echo "FAIL: gh failure should exit non-zero, not succeed"; fail=1
fi

# a working gh stub (no GATE_RELEASE_TAG) resolves the newest matching tag -> tier1
cat > "$tmp/ghstub" <<'STUB'
#!/usr/bin/env bash
printf 'v1.2.0-9\nv1.3.1-1\nv1.3.1-2\n'   # emulates: gh release list --json tagName --jq '.[].tagName'
STUB
chmod +x "$tmp/ghstub"
out="$(GATE_ET_TAG="v1.3.1" GATE_GH_CMD="$tmp/ghstub" "$root/scripts/classify-gate.sh" "$tmp/ch")"
[ "$(mode)" = "tier1" ] || { echo "FAIL: stub resolve mode=$(mode)"; fail=1; }
printf '%s\n' "$out" | grep -q '^release_tag=v1.3.1-2$' || { echo "FAIL: stub newest tag"; fail=1; }

# macos_mode: the macOS legs' own mode. A release without the macOS logging asset sends only the
# macOS legs to full; with it, they follow the Linux tier. Every full classification is full for both.
macos_mode() { printf '%s\n' "$out" | sed -n 's/^macos_mode=//p'; }
mac_asset="executorch-runtime-1.3.1-logging-macos-arm64.tar.gz"
lin_asset="executorch-runtime-1.3.1-logging-linux-x86_64.tar.gz"
GATE_RELEASE_TAG="v1.3.1-2" GATE_RELEASE_ASSETS="$lin_asset" run "extras/lstm/runtime/lstm_cell.cc"
assert_eq "$(mode)/$(macos_mode)" "tier1/full" "release without the macOS asset: linux tier1, macOS full"
GATE_RELEASE_TAG="v1.3.1-2" GATE_RELEASE_ASSETS="$lin_asset
$mac_asset" run "extras/lstm/runtime/lstm_cell.cc"
assert_eq "$(mode)/$(macos_mode)" "tier1/tier1" "release with the macOS asset: both tier1"
GATE_RELEASE_TAG="v1.3.1-2" GATE_RELEASE_ASSETS="$mac_asset" run "extras/lstm/aot/etnp_lstm_op.py"
assert_eq "$(mode)/$(macos_mode)" "tier2/tier2" "AOT change with the macOS asset: both tier2"
GATE_RELEASE_TAG="v1.3.1-2" run "extras/lstm/aot/etnp_lstm_op.py"
assert_eq "$(mode)/$(macos_mode)" "tier2/full" "asset list defaults to none under the tag override"
# Only the exact logging asset counts: another variant, or a sha sidecar, is not a tarball to extract.
GATE_RELEASE_TAG="v1.3.1-2" GATE_RELEASE_ASSETS="executorch-runtime-1.3.1-bare-macos-arm64.tar.gz
$mac_asset.sha256" run "extras/lstm/runtime/lstm_cell.cc"
assert_eq "$(macos_mode)" "full" "a bare-only or sha-only macOS asset does not count"
GATE_RELEASE_TAG="v1.3.1-2" GATE_RELEASE_ASSETS="$mac_asset" run "build-runtime.sh"
assert_eq "$(mode)/$(macos_mode)" "full/full" "build-runtime.sh change: full for both"
GATE_RELEASE_TAG="" run "extras/lstm/runtime/lstm_cell.cc"
assert_eq "$(macos_mode)" "full" "no release: macOS full"

# Without the override, the asset list comes from `gh release view <tag>`.
cat > "$tmp/ghassets" <<STUB
#!/usr/bin/env bash
case "\$1 \$2" in
  "release list") printf 'v1.3.1-2\n' ;;
  "release view") [ "\$3" = "v1.3.1-2" ] || exit 1; printf '%s\n' "$lin_asset" "$mac_asset" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$tmp/ghassets"
printf 'extras/lstm/runtime/lstm_cell.cc\n' > "$tmp/ch"
out="$(GATE_ET_TAG="v1.3.1" GATE_GH_CMD="$tmp/ghassets" "$root/scripts/classify-gate.sh" "$tmp/ch")"
assert_eq "$(mode)/$(macos_mode)" "tier1/tier1" "gh release view supplies the asset list"
# A failing asset lookup is an infra error, like a failing release list: exit non-zero, never full.
cat > "$tmp/ghviewfail" <<'STUB'
#!/usr/bin/env bash
[ "$1 $2" = "release list" ] && { printf 'v1.3.1-2\n'; exit 0; }
exit 1
STUB
chmod +x "$tmp/ghviewfail"
GATE_ET_TAG="v1.3.1" GATE_GH_CMD="$tmp/ghviewfail" GATE_RETRY_SLEEP=0 \
  "$root/scripts/classify-gate.sh" "$tmp/ch" >/dev/null 2>&1
assert_eq "$?" "3" "gh release view failure exits 3, not a silent macOS full"

# An OpenVINO vendoring/SSOT change alters a published artifact's contents, and the gate scripts
# and workspace-size surface only run in `full`, so each must get the full treatment rather than a
# kernel-only tier1 gate.
for f in scripts/vendor-openvino.sh scripts/lib/openvino.sh \
         test/openvino_smoke.sh test/openvino_fixture_run.sh test/openvino/ov_runner.cpp \
         scripts/patch-et-sources.sh scripts/patch-et-windows-byproducts.sh \
         patches/et-xnnpack-workspace-size.patch test/xnnpack_workspace_run.sh \
         .github/workflows/extras-gate.yml; do
  cf="$(mktemp)"; printf '%s\n' "$f" > "$cf"
  out="$(GATE_ET_TAG=v1.3.1 GATE_RELEASE_TAG=v1.3.1-1 bash "$here/../scripts/classify-gate.sh" "$cf")"
  assert_contains "$out" "mode=full" "full-surface change ($f) forces a full gate"
done

# .ptd writer surface: the emitter runs in full-aot, the gate scripts and consumer project only in
# full-gates/full-gates-windows. A tier1 classification would start a workflow that never runs any
# of them, so each path on its own must force `full`.
for f in scripts/emit-ptd-fixtures.py test/ptd_writer_run.sh test/ptd_writer_run-windows.sh \
         test/ptd_writer/ptd_roundtrip.cpp; do
  cf="$(mktemp)"; printf '%s\n' "$f" > "$cf"
  out="$(GATE_ET_TAG=v1.3.1 GATE_RELEASE_TAG=v1.3.1-1 bash "$here/../scripts/classify-gate.sh" "$cf")"
  assert_contains "$out" "mode=full" "full-surface change ($f) forces a full gate"
done

# Editing the gate definition must RUN the gate. This is not a stylistic rule: PR #29 restructured
# the `full` jobs and went green without executing a single one of them, because extras-gate.yml
# started the workflow but classified as tier1.
cf="$(mktemp)"; printf '%s\n' '.github/workflows/extras-gate.yml' > "$cf"
out="$(GATE_ET_TAG=v1.3.1 GATE_RELEASE_TAG=v1.3.1-1 bash "$here/../scripts/classify-gate.sh" "$cf")"
assert_contains "$out" "mode=full" "a change to the gate definition runs the gate"
# The sibling workflow must NOT be swept in: release.yml is not validated by extras-gate, so
# routing it to `full` would buy a 19-minute job that proves nothing about it.
cf="$(mktemp)"; printf '%s\n' '.github/workflows/release.yml' > "$cf"
out="$(GATE_ET_TAG=v1.3.1 GATE_RELEASE_TAG=v1.3.1-1 bash "$here/../scripts/classify-gate.sh" "$cf")"
assert_contains "$out" "mode=tier1" "release.yml is not routed to full"

# A routing rule is only as good as the workflow's `paths:` filter: if extras-gate.yml does not
# TRIGGER for a file, classify-gate.sh never runs and the rule above is dead code. This guards the
# reachability half, which a script-only test cannot see.
wf="$here/../.github/workflows/extras-gate.yml"
for p in scripts/vendor-openvino.sh scripts/lib/openvino.sh scripts/lib/cmakeflags.sh \
         test/openvino_smoke.sh test/openvino_fixture_run.sh 'test/openvino/**' \
         scripts/patch-et-sources.sh scripts/patch-et-windows-byproducts.sh \
         scripts/emit-xnnpack-fixtures.py \
         'patches/**' test/xnnpack_workspace_run.sh 'test/xnnpack_workspace/**' \
         scripts/emit-ptd-fixtures.py test/ptd_writer_run.sh test/ptd_writer_run-windows.sh \
         'test/ptd_writer/**' scripts/check-macos-minos.sh .github/actions/macos-bash/action.yml \
         requirements/macos-build.txt; do
  assert_contains "$(cat "$wf")" "'$p'" "extras-gate workflow triggers on $p"
done

[ "$fail" -eq 0 ] && [ "$ASSERT_FAILS" -eq 0 ] && echo "OK: classify-gate" || exit 1
