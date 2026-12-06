# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

CI infrastructure that builds **position-independent (`-fPIC`), relocatable desktop
builds of [ExecuTorch](https://github.com/pytorch/executorch)** and publishes them as
attested, hash-pinned tarballs. Upstream ExecuTorch does not build with `-fPIC` by
default, which makes it hard to link into a JVM via JNI; that gap is the reason this
repo exists. This repo produces *artifacts*, not a library — there is almost no
long-lived compiled product here, just a build recipe + packaging + CI + a small set
of first-party custom ops.

Every release builds three variants on Linux (`linux-x86_64`, `linux-aarch64`) and macOS
(`macos-arm64`); Windows ships `logging` and `devtools`:
- `bare` — logging off (smallest)
- `logging` — logging on (**ship default**)
- `devtools` — devtools + event tracer (profiling/debug)

## Key commands

```bash
# Run the full shell unit-test suite (test/*.test.sh: naming, variants, packaging, gate
# classification, version derivation, pin generation, buildinfo, perms, OpenVINO, workspace size).
# These are hermetic — no build, no container, no ET checkout — and run in ~2s. CI runs this on
# every PR (.github/workflows/unit.yml) on BOTH ubuntu-latest and macos-latest, so it must be green
# from a clean checkout on GNU and BSD userland: a check that needs a built prefix does NOT belong in
# the glob (see test/extras_members.sh). Its only dependency is PyYAML (requirements/unit.txt); on
# macOS, install it into a venv, since Homebrew Python refuses pip installs.
bash test/run.sh

# Run one unit test
bash test/lib_variants.test.sh

# Print the full effective cmake flags (configure base + variant + common, deduped) without
# building. Platform-aware: this is how you inspect the Windows CRT without a 15-minute build.
./build-runtime.sh --print-flags --variant devtools
./build-runtime.sh --print-flags --variant logging --platform windows-x86_64-static

# Structural smoke-check of an already-built prefix
bash test/build_smoke.sh /path/to/out

# LSTM AOT round-trip (needs an export venv — see extras/README.md)
ETNP_PREFIX=<built-prefix> python -m pytest extras/lstm/test/test_lstm_roundtrip.py

# The two OpenVINO runtime gates. The first checks the vendored bundle at the OpenVINO C API
# (resolve + import a blob); the second runs the fixture .pte through ExecuTorch against that
# bundle and compares to the eager golden. Neither subsumes the other.
bash test/openvino_smoke.sh <bundle-dir>
bash test/openvino_fixture_run.sh <built-prefix> <bundle-dir> <fixture-dir>
```

### Building the runtime locally

`build-runtime.sh` is the single build entrypoint. On Linux it **must run inside the manylinux_2_28
container pinned by digest in `.build-image`**; on macOS it runs natively. It **never clones
ExecuTorch** — the caller always supplies a checked-out ET source tree (with submodules) via
`--et-src`:

```bash
docker run --rm -v "$PWD":/work -v /path/to/executorch:/executorch \
  -w /work "$(cat .build-image)" \
  bash -lc 'export PATH=/opt/python/cp312-cp312/bin:$PATH; \
    ./build-runtime.sh --variant logging --prefix /work/out --et-src /executorch'
```

On macOS (Apple silicon), no container: Xcode Command Line Tools, Homebrew bash (bash 4+), and a
Python 3.12 venv (the build pip-installs torch; Homebrew Python refuses that outside a venv).
`--platform macos-arm64` is required; the build refuses a platform that doesn't match the host.

```bash
. ~/.venvs/etnp/bin/activate          # python3.12 -m venv ~/.venvs/etnp, once
pip install -r requirements/macos-build.txt
./build-runtime.sh --platform macos-arm64 --variant logging \
  --prefix "$PWD/out" --et-src /path/to/executorch
```

Useful flags/env for iteration:
- `SKIP_ET_BUILD=1` — reuse an existing `--prefix` install, skip the ~10–15min ET compile.
- `--extras-only` — rebuild *only* the custom ops (phase 2) against an existing prefix.
- `--build-dir` — the CMake build tree (persisted for incremental rebuilds); default is
  `<dirname of --prefix>/et-build-<variant>`.
- `HOST_UID`/`HOST_GID` — chown built artifacts back to the host user (mounted-volume ergonomics).

## Architecture

### Build recipe: two phases

`build-runtime.sh` runs two distinct phases:
1. **Phase 1 — ExecuTorch build+install.** Configures ET with the platform's configure base
   (the `linux` preset on Linux, flat flag lists on macOS and Windows) plus the variant flags and
   common flags, builds, installs to `--prefix`. Then it *repairs the
   install for relocatability* (see below) and does license passthrough.
2. **Phase 2 — extras (`build_extras`).** Builds `extras/` against the just-installed
   prefix and installs the custom-op archives + headers + `lib/cmake/ETNPExtras`. Also
   installs Google Highway's license (Highway is fetched by the extras build; shipping
   `libhwy.a` without its license is treated as a hard compliance failure).

`--extras-only` runs phase 2 alone against a downloaded release prefix — this is how the
PR gate rebuilds a branch's custom ops without paying for a full ET compile.

### Relocatability repair (the core value-add)

After `cmake --install`, the recipe rewrites the exported CMake configs so the tarball is
portable. This is the heart of what makes the artifact usable downstream — treat these
`sed` steps as load-bearing, not incidental:
- Rewrites any leaked absolute `--prefix` in `lib/cmake` to `${PACKAGE_PREFIX_DIR}`.
- Normalizes absolute system-lib paths (`/usr/lib64/libm.so`, etc.) to bare `-l<name>`
  so consumers on Debian/Ubuntu multiarch (where these live elsewhere) can link. (Linux only.)
- Hard-fails on any absolute Apple SDK/toolchain path in `lib/cmake` (`toolchain_path_leaks` in
  `scripts/lib/relocate.sh`). This is a scan, not a rewrite: none exist at the current pin.

### macOS deployment-target gate

`scripts/check-macos-minos.sh` proves every object in every `lib/*.a` carries an
`LC_BUILD_VERSION` for macOS with `minos` ≤ the target (14.0) and that each archive is arm64 only.
It runs at the end of every macOS build (including `--extras-only`) and again in CI on the packaged
tarball. The likeliest failure is the extras phase: it is a separate CMake project, so it gets the
Apple target flags explicitly through `extras_cmake_flags`, or AppleClang builds it at the host
SDK's minos. A higher minos only produces a linker warning for consumers, which is why this is a
gate rather than trust.

### Windows CRT gate

`scripts/check-windows-crt.sh` is the Windows counterpart: it proves every `lib/*.lib` carries its
platform's CRT (/MD or /MT). It runs at the end of every Windows build, including `--extras-only`,
for the same reason: the extras get their CRT through `extras_cmake_flags`, and a mismatch links
cleanly and then corrupts the heap at runtime.

### Vendored ExecuTorch patches

`scripts/patch-et-sources.sh` applies the vendored patch set (`patches/*.patch`) to the
caller-supplied ExecuTorch checkout during the build's patch phase, before configure. The XNNPACK
**workspace-size** accessor (the read-only `workspace_size_bytes` backend option — the consumer
contract in `docs/xnnpack-workspace-size-consumer.md`) is a local addition; code depending on it
will not build against a stock ExecuTorch. `et-devtools-headers.patch` installs the etdump headers
that upstream links but does not install (devtools variant only).

Two further patches ship upstream's `.ptd` writer: `et-flat-tensor-serialize.patch` exports
`extension_flat_tensor_serialize` and installs the flat-tensor/named-data-map headers, and
`et-flat-tensor-serialize-binary.patch` fixes the Windows text-mode corruption and the silent
open/write failures in `save_ptd`. The binary fix is destined for upstream — drop that patch when
upstream lands one. See `docs/ptd-writer-consumer.md`.

On Windows only, `scripts/patch-et-windows-flatcc.sh` forces a Release build of ET's host flatcc
CLI: upstream passes `flatcc_ep` no build type, so it builds `flatcc_d.exe` and the devtools build
fails looking for `flatcc.exe`.

- **Keep `patches/*.patch` and `test/fixtures/etpatch/` in lockstep when the ET pin moves.** The
  hermetic patch test patches the real anchor text, so a stale fixture makes the patch test pass
  while the real build fails — regenerate the patches and refresh the fixtures in the same commit.
- **Also refresh two hand-kept lists when the ET pin moves:** `_ET_LINUX_PARITY_FEATURES` in
  `scripts/lib/configure-base.sh` (diff ET's `linux.cmake` + `llm.cmake` presets at the new tag;
  macOS follows it), and `TORCH_RELEASE` in `scripts/lib/torch.sh` (the one torch pin; check the CPU
  index serves it for every platform).
- **Idempotency is a contract:** a second run reports `already patched`; a moved anchor is a HARD
  error, never a silent skip.
- **A dropped patch is caught twice:** the post-build `nm` guard in `build-runtime.sh` proves
  `xnn_get_workspace_size` survived compilation, and the gate's behavioural probe
  (`test/xnnpack_workspace_run.sh`) proves the value is reachable and reflects a live arena.

### Single-source-of-truth libraries

`scripts/lib/*.sh` are sourced by both the build and the packaging/CI so the two can
never drift. When changing anything they define, change it here, not at a call site:
- `configure-base.sh` — platform → cmake configure base (`--preset linux` vs the flat Windows and
  macOS flag lists; Windows builds at ET's C++20 default and ships OPTIMIZED but not QUANTIZED/LLM
  kernels), **and** `crt_for_platform`, the one platform→CRT mapping consumed by the build,
  the relocatability gate, and the CI CRT scan. Its macOS counterparts are `macos_deployment_target`
  and `macos_arch` (configure base, extras phase via `extras_cmake_flags`, minos gate).
- `variants.sh` — variant → cmake flag string (contract C3).
- `cmakeflags.sh` — common variant-independent cmake flags, **and** `effective_cmake_flags`, which
  composes + dedupes the full set. The build, `--print-flags`, and `BUILDINFO` provenance (C5) all
  go through it, so they cannot diverge.
- `naming.sh` — asset/tarball/sha/fixtures naming (contract C1).
- `torch.sh` — the torch pin, and `torch_version_for_platform` (`+cpu` on Linux/Windows, plain on
  macOS). It decides both what the build installs and what BUILDINFO records.
- `portable.sh` — GNU/BSD userland helpers: `sed_inplace` (never bare `sed -i`), `ncpu` (never
  `nproc`), `sha256_file` (never bare `sha256sum`), and `require_bash4` (macOS `/bin/bash` is 3.2).

### OpenVINO (`linux-x86_64` + both Windows platforms)

All three Linux x86-64 variants and both Windows platforms (`windows-x86_64`,
`windows-x86_64-static`) build the ExecuTorch OpenVINO delegate (`EXECUTORCH_BUILD_OPENVINO=ON`,
gated in `common_cmake_flags` on `ov_enabled_for_platform`). The backend resolves the OpenVINO C
API at runtime — via `dlopen` on POSIX, via `LoadLibraryExW` on Windows (both upstream) — so the
build needs **no** OpenVINO SDK; the delegate is a small static archive (`libopenvino_backend.a` on
POSIX, `openvino_backend.lib` under MSVC). The OpenVINO runtime itself ships as a **separate**
hash-pinned asset (contract C10) assembled by `scripts/vendor-openvino.sh` from the Apache-2.0
PyPI wheel; `scripts/lib/openvino.sh` is the SSOT for its version, members, and naming. Consumers
must set `OPENVINO_LIB_PATH` to the absolute path of `libopenvino_c.so` (or `openvino_c.dll` on
Windows) — see the two handover docs in `docs/`.

### Custom ops: `extras/`

Each subdir under `extras/` is one op bundle (`lstm` is op #1) with `runtime/` (torch-free
C++ kernel + static-init registrar), `aot/` (torch export definition), `test/` (mandatory —
`extras/CMakeLists.txt` FATAL_ERRORs an op with no `test/` dir), and `extra.yaml`.

- **`extra.yaml` is the single source of truth for op name + schema.** Both the C++
  registrar (via a header generated by `generate_schema_header.py`) and the Python AOT
  read from it, so the two faces cannot drift.
- **The `lstm` bundle ships two ops from one `extra.yaml`:** `etnp::lstm` (inference
  forward) and `etnp::lstm_backward` (training). The autograd formula that makes a joint
  forward+backward export work is registered by importing
  `extras/lstm/aot/etnp_lstm_op.py`.
- Op archives are pure static-initializer registration libs (like `libxnnpack_backend.a`);
  consumers **must** whole-archive them via the installed `ETNPExtras.cmake` helper.
- A **post-link nm-guard** (`cmake/assert_extras_registered.cmake`; not under MSVC, which has no
  `nm`) and a registry lookup (`extras/link_probe.cpp`, every native build) prove each op's
  registrar TU survived `--gc-sections`/whole-archive — a dropped registrar is otherwise
  invisible until "operator not found" at model-load time.
- **USDT probe names are a committed contract** (Linux only): provider `etnp`, probes
  `lstm_xnn_cache__hit`/`__miss`/`__evict`, defined in `extras/lstm/runtime/etnp_usdt.h`
  and enforced by a POST_BUILD `readelf` guard (`scripts/check-usdt-notes.sh`). Renaming a
  probe is breaking; see `docs/lstm-xnn-cache-usdt.md`.

### CI workflows

- **`.github/workflows/release.yml`** — the *only* release trigger is pushing a tag
  `v<etver>-<pkgrev>` (e.g. `v1.4.1-1`; bump `<pkgrev>` to re-roll the same ET version).
  Matrix of {variant} × {platform}; the **Linux** platforms are a single JSON source-of-truth in the
  workflow `env.PLATFORMS`. Windows is a **separate `build-windows` job, not in `env.PLATFORMS`**
  (it needs MSVC on a non-container runner); it has its own {variant} × {platform} matrix over
  `windows-x86_64` (/MD) and `windows-x86_64-static` (/MT). macOS is likewise a separate
  `build-macos` job (`macos-15`, no container) over `macos-arm64`. Jobs: `setup` → `build` +
  `build-windows` + `build-macos` (attest each tarball) → the `.ptd` gates (`ptd-gate`,
  `ptd-gate-windows`, `ptd-gate-macos`) → `pin` (generates `EtRuntimePin.cmake`) → `release`.
  Every macOS job installs Homebrew bash through `.github/actions/macos-bash` and cmake/ninja from
  `requirements/macos-build.txt`.
- **`.github/workflows/extras-gate.yml`** — PR gate for `extras/**` / `build-runtime.sh`
  changes. `scripts/classify-gate.sh` picks a mode from the changed files:
  - `tier1` — pure kernel/runtime/test edit → torch-free consumer smoke on both arches.
  - `tier2` — AOT/schema/`extra.yaml` change → also run the live torch round-trip.
  - `full` — any `build-runtime.sh` change (or no matching release) → full-build release
    dry-run, so a green gate means the eventual release tag will build.

  tier1/tier2 download a published release tarball and rebuild only the branch's extras
  on top of it (via `--extras-only`), skipping the ~15min ET compile.

  The macOS legs follow their own `macos_mode`. If the matching release has no macOS logging
  tarball, they run full (`full-build-macos`, `full-gates-macos`, plus `full-aot` for fixtures)
  while Linux keeps its tier; otherwise `fast-gate-macos` runs the tier1 smoke natively.
  `test/lib/extras_gate_macos.py` keeps `full-build-macos` matched to `build-macos`.

  The Windows legs follow the Linux mode: `fast-gate-windows` in tier1/tier2,
  `full-build-windows` + `full-gates-windows` in full, always on both CRT platforms.

## Downstream consumption

Downstream projects do **not** build this recipe. They pull a release's generated
`EtRuntimePin.cmake` (records URL + SHA-256 for every variant/platform), `FetchContent`
the pinned tarball (re-verified on every build), and `find_package(ExecuTorch ...)`
against `lib/cmake/ExecuTorch` in the extracted prefix. See README.md "Consuming
downstream" and `docs/handover-to-engine.md`.

## Conventions

- Shell scripts run under `set -euo pipefail`. `grep` exits 1 on no-match, which aborts
  under `set -e`/`pipefail` — existing code guards these with `|| true`; keep that pattern.
- **Don't embed complex Python in a shell script.** Shell scripts stay shell — this is not a
  push toward Python. It is a rule about mixing two languages in one file. A short inline
  one-liner is fine (reading a field out of `gh api` JSON, a `python3 -c "import yaml;
  yaml.safe_load(open(f))"` parse check). Real logic is not: helper functions, control flow,
  accumulated assertion state — anything worth running or testing on its own. That goes in a
  `.py` file the script calls, because a heredoc has no linting, can't be run directly, and
  gives tracebacks pointing at `<stdin>` with line numbers matching nothing. Structural tests
  that parse workflow YAML are the usual case: put the checks in `test/lib/<name>.py` and keep
  a thin `<name>.test.sh` invoker, which `test/run.sh`'s `*.test.sh` glob still needs.
  (`test/extras_gate_full_split.test.sh` predates this rule and violates it — fix it when
  next touched, don't copy it.)
- **Comments state what is, not what was.** No "previously", "used to", "an earlier X did Y",
  "found by the spike", or task/stage labels in shipped code, tests or consumer docs. Keep the
  *why* (the failure a line prevents), drop the story of how it was discovered; git log is the
  history. Specs, plans and `spike/` notes are history documents and are exempt.
- The recipe is idempotent: re-runs must not fail on already-patched sources or existing
  build trees.
- Design docs and plans live in `docs/superpowers/{specs,plans,notes}/`; op-specific docs
  in `docs/`. `spike/` holds throwaway spike artifacts and logs — not part of the product.
  Both are temporary and will be pruned, so **nothing permanent links to them**: code
  comments, tests, patches, workflows and `docs/*.md` must not cite `docs/superpowers/` or
  `spike/`. If a comment needs a rationale too long to inline, it goes in a real doc under
  `docs/` and the comment links that.
- **Branching**: work happens on a branch (`feature/*`, `fix/*`, `docs/*`, `chore/*`) and
  lands on `main` through a PR. Direct commits to `main` are limited to the most trivial
  of fixes.
