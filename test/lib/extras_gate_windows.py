"""Structural assertions on extras-gate's Windows job.

The job exists to prove that a `full` PR will not break the Windows release tag. That guarantee is
only real if the job mirrors release.yml's build-windows: same two platforms, same entrypoint, and
a package step -- because package.sh carries the OpenVINO archive assertion, and a build-only job
would let a packaging regression ship.

It also checks that the custom ops are run, not only compiled, on both CRT platforms: in the fast
gate, in the full gate, and before a release publishes.
"""
import pathlib
import sys

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
JOB = "full-build-windows"
SMOKE = "test/lstm_consumer_smoke-windows.sh"


def main() -> int:
    gate = yaml.safe_load((ROOT / ".github/workflows/extras-gate.yml").read_text())
    release = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())
    fails = []

    if JOB not in gate["jobs"]:
        print(f"FAIL: extras-gate has no {JOB} job")
        return 1
    job = gate["jobs"][JOB]

    # The runner image decides the MSVC version, so every Windows job in both workflows must use the
    # release build's. Matched by runner rather than by name, so a new job is covered too.
    rel_runner = release["jobs"]["build-windows"]["runs-on"]
    if rel_runner == "windows-latest":
        fails.append("build-windows must pin a runner: windows-latest changes compiler unannounced")
    for wf_name, wf in (("extras-gate.yml", gate), ("release.yml", release)):
        for name, j in wf["jobs"].items():
            runner = str(j.get("runs-on", ""))
            if runner.startswith("windows") and runner != rel_runner:
                fails.append(f"{wf_name}:{name} runs on {runner}, but build-windows on {rel_runner}")
    if not str(job.get("runs-on", "")).startswith("windows"):
        fails.append(f"{JOB} must run on a windows runner, got {job.get('runs-on')!r}")

    # Same platform AND variant axes as the release job, or the gate proves less than it claims —
    # this is the property that makes "green full gate" mean "the eventual release tag builds."
    gate_platforms = set(job["strategy"]["matrix"]["platform"])
    rel_platforms = set(release["jobs"]["build-windows"]["strategy"]["matrix"]["platform"])
    if gate_platforms != rel_platforms:
        fails.append(f"platform matrix {sorted(gate_platforms)} != release {sorted(rel_platforms)}")

    gate_variants = set(job["strategy"]["matrix"]["variant"])
    rel_variants = set(release["jobs"]["build-windows"]["strategy"]["matrix"]["variant"])
    if gate_variants != rel_variants:
        fails.append(f"variant matrix {sorted(gate_variants)} != release {sorted(rel_variants)}")

    if job.get("needs") != "classify" and "classify" not in (job.get("needs") or []):
        fails.append(f"{JOB} must depend on classify")
    if "full" not in str(job.get("if", "")):
        fails.append(f"{JOB} must be gated on mode == 'full'")

    steps = yaml.dump(job["steps"])
    for needle, why in [
        ("build-runtime.ps1", "must build through the same entrypoint release.yml uses"),
        ("scripts/package.sh", "must package: package.sh carries the OpenVINO archive assertion"),
        ("checkout-executorch", "must check out the pinned ExecuTorch source"),
        ("test/extras_members.sh", "must assert the custom-op members are installed"),
        ("test/relocatability-windows.sh", "must link the packaged tarball, as build-windows does"),
        ("openvino_backend.lib", "must assert the delegate archive exists: EXECUTORCH_BUILD_OPENVINO is a cache var cmake only warns about when unused"),
    ]:
        if needle not in steps:
            fails.append(f"{JOB} {why} (missing {needle})")

    for wf_name, wf, name in (
        ("extras-gate.yml", gate, "fast-gate-windows"),
        ("extras-gate.yml", gate, "full-gates-windows"),
        ("release.yml", release, "ptd-gate-windows"),
    ):
        smoke_job = wf["jobs"].get(name)
        if smoke_job is None:
            fails.append(f"{wf_name} has no {name} job")
            continue
        if SMOKE not in yaml.dump(smoke_job["steps"]):
            fails.append(f"{wf_name}:{name} does not run {SMOKE}")
        if set(smoke_job["strategy"]["matrix"]["platform"]) != rel_platforms:
            fails.append(f"{wf_name}:{name} does not cover both CRT platforms")

    fetch = yaml.dump(gate["jobs"]["fetch"]["steps"])
    for p in sorted(rel_platforms):
        if p not in fetch:
            fails.append(f"fetch never downloads the {p} tarball for fast-gate-windows")

    for f in fails:
        print(f"FAIL: {f}")
    if fails:
        return 1
    print(f"ok: {JOB} mirrors release build-windows")
    return 0


if __name__ == "__main__":
    sys.exit(main())
