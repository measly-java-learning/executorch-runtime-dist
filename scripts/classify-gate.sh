#!/usr/bin/env bash
# Decide the extras-gate mode from a PR's changed-files list.
#   classify-gate.sh <changed-files-file>   # prints mode=/etver=/release_tag=/macos_mode=
# Order: build-runtime.sh change -> full ; OpenVINO vendoring/SSOT/gate change -> full ; no matching release -> full ;
#        AOT/schema change -> tier2 ; else -> tier1.
# macos_mode is the macOS legs' own mode. tier1/tier2 rebuild extras on top of a published tarball,
# so they need the release to carry the macOS logging asset. A release without it sends the macOS
# legs to full and leaves the Linux legs at their tier.
# A gh lookup FAILURE (distinct from an empty result) exits non-zero rather than silently
# falling back to full — an infra error is re-runnable, not a build-recipe change.
# Test hooks: GATE_ET_TAG overrides the ET-pin read (else `build-runtime.sh --print-et-tag`);
#             GATE_RELEASE_TAG (set,
# maybe empty) overrides the gh lookup entirely (empty = no release); GATE_RELEASE_ASSETS
# (newline-separated asset names) is the release's asset list under that override, and defaults
# to none; GATE_GH_CMD overrides the `gh` binary; GATE_RETRY_SLEEP overrides the retry backoff
# (0 in tests).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
CHANGED="${1:?usage: classify-gate.sh <changed-files-file>}"
# shellcheck source=lib/naming.sh
. "$ROOT/scripts/lib/naming.sh"

# etver from the branch's ET pin (v1.4.1 -> 1.4.1). Ask build-runtime.sh to PRINT the tag
# rather than regex-scraping the source: the script that defines DEFAULT_ET_TAG reports it
# through the shell, so any valid quoting (single/double/none) works and a brittle sed can't
# silently yield an empty tag.
ettag="${GATE_ET_TAG:-$("$ROOT/build-runtime.sh" --print-et-tag)}"
etver="${ettag#v}"

# emit <mode> [release_tag] [macos_mode]; macos_mode defaults to mode.
emit() { printf 'mode=%s\netver=%s\nrelease_tag=%s\nmacos_mode=%s\n' "$1" "$etver" "${2:-}" "${3:-$1}"; }

# Runs a gh query with retries. Prints its output; exits 3 if every attempt fails, because an infra
# error is re-runnable and must not be mistaken for an empty answer.
gh_retry() { # <what> <gh args...>
  local what="$1" out attempt; shift
  for attempt in 1 2 3; do
    if out="$("$GH" "$@" 2>/dev/null)"; then printf '%s\n' "$out"; return 0; fi
    [ "$attempt" -lt 3 ] && sleep "${GATE_RETRY_SLEEP:-$((attempt * 3))}"
  done
  echo "classify-gate.sh: '$what' failed after 3 attempts (transient?); refusing" >&2
  echo "  to default to a full build on an infra error — re-run this job." >&2
  exit 3
}

# (1) any build-runtime.sh change forces a full build (it owns phase 1 + packaging)
if grep -qx 'build-runtime.sh' "$CHANGED"; then
  emit full ""; exit 0
fi

# (1b) an OpenVINO vendoring/SSOT change alters a PUBLISHED artifact's contents (the C10 bundle:
# its members, pinned version, or license set). Likewise the workspace-size surface (patch script,
# fixture emitter, patches, gate probe) alters what a built prefix contains.
# The OpenVINO and workspace GATE scripts are routed here too: they run only in `full`, so
# classifying an edit to one as tier1 would start a workflow that never executes the thing being
# edited. tier1/tier2 only rebuild extras against a downloaded release and would never exercise
# any of this, so force a full run.
#
# The ccache scripts are here for the same reason as the OpenVINO and workspace gate scripts: they
# execute ONLY in full-build/full-aot. A PR bumping CCACHE_VERSION and its SHA - which the plan
# anticipates - touches nothing else, so without this it would route to tier1 and never run the
# installer it changed.
#
# The .ptd writer emitter, consumer project and gate scripts are the same shape: they execute only
# in `full` (full-aot mints the fixture, full-gates runs it), and an edit must exercise them, not
# classify as tier1 and skip every job that uses them.
#
# .build-image is here because it pins the container every build runs in: a digest bump changes the
# compiler, glibc and CPython under every job, so it must run the full gate rather than tier1.
#
# extras-gate.yml itself is in the list because a change to the GATE DEFINITION must run the gate.
# Before this rule, editing it started the workflow (it is in the `paths:` filter) and then routed
# to tier1, so the `full` jobs skipped — a PR could restructure them into something broken and
# merge green. Found exactly that way: the PR that split `full` into parallel jobs went green
# without running any of them.
if grep -qxE 'scripts/(vendor-openvino\.sh|lib/openvino\.sh|patch-et-sources\.sh|patch-et-windows-byproducts\.sh|emit-xnnpack-fixtures\.py|emit-ptd-fixtures\.py)|patches/.*|test/xnnpack_workspace(_run\.sh|/.*)|test/ptd_writer(_run(-windows)?\.sh|/.*)|test/openvino(_smoke(-windows)?\.sh|_fixture_run(-windows)?\.sh|/.*)|\.github/workflows/extras-gate\.yml|\.build-image|scripts/(lib/ccache\.sh|install-ccache\.sh|ccache-stats\.sh)' "$CHANGED"; then
  emit full ""; exit 0
fi

# (2) resolve the newest matching package release.
# A transient `gh` failure must NOT be silently treated as "no release" (which would waste
# a ~15min full build and mislabel the PR). Distinguish: an empty result from a SUCCESSFUL
# call means genuinely no release -> full; a FAILED call after retries is an infra problem
# -> exit non-zero so the (re-runnable) job fails visibly.
GH="${GATE_GH_CMD:-gh}"
if [ -n "${GATE_RELEASE_TAG+x}" ]; then
  release_tag="$GATE_RELEASE_TAG"
else
  tags="$(gh_retry "gh release list" release list --limit 100 --json tagName --jq '.[].tagName')"
  release_tag="$(printf '%s\n' "$tags" | grep -E "^v${etver}-" | sort -V | tail -n1 || true)"
fi
if [ -z "$release_tag" ]; then
  emit full ""; exit 0
fi

# (2b) does that release carry the macOS asset the macOS fast-gate leg extracts?
if [ -n "${GATE_RELEASE_TAG+x}" ]; then
  assets="${GATE_RELEASE_ASSETS:-}"
else
  assets="$(gh_retry "gh release view $release_tag" release view "$release_tag" --json assets --jq '.assets[].name')"
fi
macos_mode=""
printf '%s\n' "$assets" | grep -qxF "$(tarball_name "$etver" logging macos-arm64)" || macos_mode=full

# (3) AOT / schema change -> tier2 (the live round-trip must run)
if grep -qE '^extras/([^/]+/)?aot/|(^|/)generate_schema_header\.py$|(^|/)extra\.yaml$' "$CHANGED"; then
  emit tier2 "$release_tag" "$macos_mode"; exit 0
fi

# (4) default: pure-kernel / runtime / test edit
emit tier1 "$release_tag" "$macos_mode"
