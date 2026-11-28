"""Structural assertions on the macOS jobs in release.yml and extras-gate.yml.

A green `full` gate is meant to say the release tag will build on macOS too. That holds only if the
gate's macOS build matrix equals the release's, the release cannot publish without its macOS build
and .ptd gate, and every macOS job sets itself up the same way: no container (Docker cannot produce
Mach-O), bash 4+ before any repo script runs (/bin/bash on the runner is 3.2), and an explicit
--platform on every build-runtime.sh call (the default platform is Linux, which the host check
refuses on macOS).
"""
import pathlib
import sys

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
BASH_ACTION = "./.github/actions/macos-bash"


def load(name):
    return yaml.safe_load((ROOT / ".github/workflows" / name).read_text())


def as_list(v):
    if v is None:
        return []
    return [v] if isinstance(v, str) else list(v)


def is_macos(job):
    return str(job.get("runs-on", "")).startswith("macos")


def check_macos_job(wf_name, name, job, fails):
    where = f"{wf_name}:{name}"
    if "container" in job:
        fails.append(f"{where} is a macOS job with a container")
    steps = job.get("steps", [])
    bash_at = [i for i, s in enumerate(steps) if s.get("uses") == BASH_ACTION]
    run_at = [i for i, s in enumerate(steps) if "run" in s]
    if not bash_at:
        fails.append(f"{where} does not use {BASH_ACTION}")
    elif run_at and bash_at[0] > run_at[0]:
        fails.append(f"{where} runs a step before installing bash 4+")
    for s in steps:
        run = str(s.get("run", ""))
        if "build-runtime.sh" in run and "--platform" not in run:
            fails.append(f"{where} calls build-runtime.sh without --platform")


def main() -> int:
    release = load("release.yml")
    gate = load("extras-gate.yml")
    rj, gj = release["jobs"], gate["jobs"]
    fails = []

    for wf_name, jobs, required in (
        ("release.yml", rj, ("build-macos", "ptd-gate-macos")),
        ("extras-gate.yml", gj, ("full-build-macos", "full-gates-macos", "fast-gate-macos")),
    ):
        for name in required:
            if name not in jobs:
                fails.append(f"{wf_name} has no {name} job")
    if fails:
        for f in fails:
            print(f"FAIL: {f}")
        return 1

    # Every macOS job, in both workflows, by runner rather than by name, so a new one is covered.
    macos_jobs = 0
    for wf_name, jobs in (("release.yml", rj), ("extras-gate.yml", gj)):
        for name, job in jobs.items():
            if is_macos(job):
                macos_jobs += 1
                check_macos_job(wf_name, name, job, fails)
    if macos_jobs != 5:
        fails.append(f"expected 5 macOS jobs across the two workflows, found {macos_jobs}")

    # The gate builds exactly what the release builds, on the same runner.
    rel_m = rj["build-macos"]["strategy"]["matrix"]
    gate_m = gj["full-build-macos"]["strategy"]["matrix"]
    for axis in ("variant", "platform"):
        if sorted(rel_m[axis]) != sorted(gate_m[axis]):
            fails.append(f"full-build-macos {axis} {gate_m[axis]} != build-macos {rel_m[axis]}")
    if rj["build-macos"]["runs-on"] != gj["full-build-macos"]["runs-on"]:
        fails.append("full-build-macos and build-macos run on different runners")

    # The release's .ptd gate covers every macOS build leg, waits for the fixture producer, and
    # downloads its own leg's artifact.
    ptd = rj["ptd-gate-macos"]
    if ptd["strategy"]["matrix"] != rel_m:
        fails.append("ptd-gate-macos matrix != build-macos matrix")
    missing = {"build", "build-macos"} - set(as_list(ptd.get("needs")))
    if missing:
        fails.append(f"ptd-gate-macos needs {sorted(missing)} (ptd-fixtures comes from build)")
    if "dist-${{ matrix.variant }}-${{ matrix.platform }}" not in yaml.dump(ptd["steps"]):
        fails.append("ptd-gate-macos does not download its matrix's dist artifact")

    # The release cannot publish a pin without the macOS build and its gate.
    missing = {"build-macos", "ptd-gate-macos"} - set(as_list(rj["pin"].get("needs")))
    if missing:
        fails.append(f"pin does not need {sorted(missing)}")

    # Gate routing: the macOS legs follow classify's macos_mode, and full-aot runs when either
    # side is full, since full-gates-macos consumes its fixtures.
    if "macos_mode" not in gj["classify"].get("outputs", {}):
        fails.append("classify does not export macos_mode")
    for name, want in (
        ("full-build-macos", "macos_mode == 'full'"),
        ("full-gates-macos", "macos_mode == 'full'"),
        ("fast-gate-macos", "macos_mode == 'tier1'"),
        ("full-aot", "macos_mode == 'full'"),
    ):
        if want not in str(gj[name].get("if", "")):
            fails.append(f"{name}'s if does not test {want}")
    missing = {"full-build-macos", "full-aot"} - set(as_list(gj["full-gates-macos"].get("needs")))
    if missing:
        fails.append(f"full-gates-macos needs {sorted(missing)}")
    if "fetch" not in as_list(gj["fast-gate-macos"].get("needs")):
        fails.append("fast-gate-macos does not need fetch")
    if "macos-arm64" not in yaml.dump(gj["fetch"]["steps"]):
        fails.append("fetch never downloads the macOS tarball")

    # full-gates-macos downloads the artifact full-build-macos uploads.
    uploads = [
        s["with"]["name"]
        for s in gj["full-build-macos"]["steps"]
        if str(s.get("uses", "")).startswith("actions/upload-artifact")
    ]
    if uploads != ["mac-tarball-${{ matrix.variant }}-${{ matrix.platform }}"]:
        fails.append(f"full-build-macos uploads {uploads}, expected one mac-tarball per leg")
    downloads = [
        s["with"]["name"]
        for s in gj["full-gates-macos"]["steps"]
        if str(s.get("uses", "")).startswith("actions/download-artifact")
    ]
    if "mac-tarball-logging-macos-arm64" not in downloads:
        fails.append("full-gates-macos does not download the logging mac-tarball")

    for f in fails:
        print(f"FAIL: {f}")
    if fails:
        return 1
    print("ok: macOS jobs mirror the release, gate every leg, and set up bash and --platform")
    return 0


if __name__ == "__main__":
    sys.exit(main())
