# ExecuTorch Runtime — Engine Consumption Handover (Repo B)

> **What this is:** a cold-start hand-off for the agent working in the **DJL ExecuTorch engine**
> (Repo B — the out-of-tree engine that builds `libexecutorch_djl.so`). `executorch-runtime-dist`
> (**Repo A**) now builds, attests, and **publishes** the ExecuTorch runtime. The engine should
> **download** it instead of building it from source in its own CI.
>
> This document is your input: the **frozen contract** (C1–C11), the **one contract change** made
> during Repo A's implementation, your **punch-list**, and **concrete consumption recipes**. Assume no
> prior context. Producer repo: `measly-java-learning/executorch-runtime-dist`.
>
> **Already have the engine context and just need the current work items?** Read
> [`handover-windows-static-cxx17.md`](handover-windows-static-cxx17.md) instead — a task-scoped
> work order for adopting the `/MT` Windows artifact and checking the C++ standard (C++20 on
> Windows). Note that §1 below names an old release tag; always resolve the latest release rather
> than trusting it.

---

## 0. TL;DR — what changes for the engine

1. Repo A publishes **hash-pinned, attested** `et-install` tarballs per ET version (3 variants ×
   `linux-x86_64`) on a GitHub Release. The engine consumes those.
2. The engine's ET-runtime resolution becomes **3-way** (see §4): explicit `ET_INSTALL` escape hatch →
   build-from-source via Repo A → **default: `FetchContent` the pinned tarball**.
3. **`native/build.sh` drops Stage A** — the ET build recipe now lives in Repo A. `native/build_variants.sh`
   **downloads** the three variant tarballs instead of building them.
4. **One contract change** from the original plan (§3): Repo A's `build-runtime.sh` **no longer clones
   ExecuTorch** — the caller provides the source via `--et-src`. This only affects the engine's
   *from-source fallback*, which must now check out ET itself.

---

## 1. What's published (concrete)

- **Producer:** `measly-java-learning/executorch-runtime-dist`
- **Release tag:** `v1.3.1-2` (format `v<etver>-<pkgrev>`; `pkgrev` bumps on a re-roll of the same ET version)
- **Per release, for `variant ∈ {bare, logging, devtools}` × `platform = linux-x86_64`:**
  - `executorch-runtime-1.3.1-<variant>-linux-x86_64.tar.gz`
  - sibling `…​.tar.gz.sha256` (sha256sum format)
  - one GitHub **build-provenance attestation** per tarball
  - `EtRuntimePin.cmake` — a paste-in snippet carrying the URLs + SHA256s (see §5a)
- **Ship default variant:** `logging`.
- **Asset URL shape:**
  `https://github.com/measly-java-learning/executorch-runtime-dist/releases/download/v1.3.1-2/executorch-runtime-1.3.1-<variant>-linux-x86_64.tar.gz`

> Do **not** hardcode SHA256s in the engine — paste the release's `EtRuntimePin.cmake`, which is the
> single source of truth for URLs + hashes for that release.

---

## 2. The Contract (C1–C11) — frozen

- **C1 — Asset names:** `executorch-runtime-<etver>-<variant>-<platform>.tar.gz`, plus a sibling `<asset>.sha256`.
- **C2 — Tarball layout:** one top-level dir `executorch-runtime-<etver>-<variant>-<platform>/` containing
  **exactly** `lib/` (incl. `cmake/ExecuTorch/executorch-config.cmake`), `include/`, `LICENSE`,
  `THIRD-PARTY-NOTICES/`, `BUILDINFO`. The tree is **relocatable** (no absolute build-prefix in any
  `*.cmake`) and `lib/` binaries are **position-independent** (proven by linking into a `.so`).
- **C3 — Variants:** `bare` (LOGGING=OFF), `logging` (LOGGING=ON — **ship default**), `devtools`
  (LOGGING=ON + DEVTOOLS=ON + EVENT_TRACER=ON).
- **C4 — Platform:** `linux-x86_64` (glibc ≥ 2.28 floor), `linux-aarch64`, `windows-x86_64` (MSVC,
  `/MD` dynamic CRT), `windows-x86_64-static` (MSVC, `/MT` static CRT). The `<platform>` token scales
  to future targets — this is an enumeration change, **not** a Contract Delta.
  **Engine note:** on Windows prefer **`windows-x86_64-static`**. Its `/MT` CRT is folded into your
  JNI DLL, so end users need no VC++ redistributable — compile the JNI target `/MT` to match
  (`set_property(TARGET <t> PROPERTY MSVC_RUNTIME_LIBRARY "MultiThreaded")`). The `/MD`
  `windows-x86_64` build exists for CPython extensions, which must match CPython's own CRT. Do NOT
  rely on the linker to catch a mismatch — measured, a `/MD` consumer linked a `/MT` artifact with no
  error and no LNK4098 warning. The failure is at runtime: two CRTs, two heaps, corruption when an
  allocation crosses the boundary.
  `macos-arm64` (Apple Clang, arm64 only, every object built for macOS 14.0). **Engine note:** on
  macOS the JNI library is `libexecutorch_djl.dylib` (`System.loadLibrary` maps to `.dylib`), and it
  must be built with `CMAKE_OSX_DEPLOYMENT_TARGET` ≥ 14.0 and `CMAKE_OSX_ARCHITECTURES=arm64`. A
  lower target links with only a "built for newer macOS version" warning and can then crash on an
  older macOS. There is no x86_64 or universal2 artifact.
- **C5 — `BUILDINFO`:** `key=value` lines — `et_version, et_commit, torch_version, variant, platform,
  cmake_flags, toolchain, build_utc, package_tag`. Informational (engine may log it); no functional consumer.
- **C6 — `EtRuntimePin.cmake`:** flat cmake `set()`s — `ET_RUNTIME_VERSION`, `ET_RUNTIME_ET_VERSION`, and per
  row `ET_RUNTIME_URL_<variant>_<platform>` + `ET_RUNTIME_SHA256_<variant>_<platform>`. **Primary consumer.**
- **C7 — Integrity/provenance:** `<asset>.sha256` (sha256sum format); one build-provenance attestation per
  tarball; verify via `gh attestation verify <tarball> --repo measly-java-learning/executorch-runtime-dist`.
- **C8 — From-source entrypoint:** `build-runtime.sh --variant <v> --prefix <dir> --et-src <et-checkout>
  [--et-tag <label>] [--build-dir <dir>]` → relocatable `et-install` at `<dir>`; non-zero on failure.
  **Two caller-owned boundaries:** (1) on Linux, must run **inside `manylinux_2_28`** (container); on
  macOS, runs natively with `--platform macos-arm64` from a Python 3.12 venv and bash 4+; and (2) the caller
  **provides the ExecuTorch checkout** (with submodules) via `--et-src` — **the recipe does not clone.**
  `--et-tag` is a version label (default `v1.6.0`); `et_commit` is read from the checkout. `--build-dir`
  defaults to `<dirname of --prefix>/et-build-<variant>` (persisted/inspectable). Env `SKIP_ET_BUILD=1`
  reuses an existing `--prefix` install (guarded by `executorch-config.cmake`), mirroring the engine's own
  Stage A flag. The engine clones Repo A at tag `v<etver>-<pkgrev>` (C9) to invoke it.
- **C9 — Release tag:** `v<etver>-<pkgrev>` (e.g. `v1.3.1-2`); `pkgrev` increments for re-rolls of the same ET version.
- **C10 — OpenVINO runtime asset (per platform):**
  `openvino-runtime-<ovver>-<platform>.tar.gz` + `.sha256`, versioned by **OpenVINO** version
  (independent of `<etver>`). One top-level dir containing a flat `lib/` (the CPU-only runtime set:
  on Linux, seven libraries plus the unversioned `libopenvino_c.so` symlink we add; on Windows, six
  unversioned DLLs, no symlink), `licenses/` (Apache 2.0 + third-party notices + hwloc
  BSD-3-Clause on Linux; no hwloc entry on Windows — it is folded into `tbbbind_2_5.dll`), and
  `BUILDINFO`. Vendored from the Apache-2.0 PyPI wheel; every Linux library carries
  `RPATH=$ORIGIN` so the directory self-resolves without `LD_LIBRARY_PATH`. Pinned per platform as
  `ET_RUNTIME_OPENVINO_URL_<platform>` / `ET_RUNTIME_OPENVINO_SHA256_<platform>`, read through
  `et_runtime_openvino_url(<platform> url sha)` — which returns empty strings for a platform with
  no bundle. The legacy singular `ET_RUNTIME_OPENVINO_{PLATFORM,URL,SHA256}` (linux-x86_64 only)
  is **deprecated** — removal tracked in
  https://github.com/measly-java-learning/executorch-runtime-dist/issues/48. Consumers set
  `OPENVINO_LIB_PATH` to the absolute path of `lib/libopenvino_c.so` (or `lib/openvino_c.dll` on
  Windows). See `docs/openvino-python-consumer.md` and `docs/openvino-jni-consumer.md`.
- **C11 — XNNPACK workspace-size backend option:** the XNNPACK delegate ships a **read-only** backend
  option — backend `XnnpackBackend`, key `workspace_size_bytes` — reporting the process-wide XNNPACK
  workspace arena size in bytes as an `int`, **saturating at `INT_MAX`** (it never wraps negative).
  It reads **0 until the first XNNPACK-delegated method loads** — the arena is created lazily during
  delegate init, so a zero is not a broken accessor. `set_option` on this key returns
  `Error::InvalidArgument`. The figure is process-wide across all XNNPACK delegate instances because
  the build pins `EXECUTORCH_XNNPACK_SHARED_WORKSPACE=ON`, and it includes allocator alignment
  padding as a **high-water mark** (the arena grows and is never shrunk). **Not upstream:** this is a
  vendored patch in this distribution — code depending on it will not build against a stock
  ExecuTorch. See `docs/xnnpack-workspace-size-consumer.md`.

---

## 3. Contract Delta since the original hand-off (the ONE thing that changed)

- **C8 reshaped — caller-owned source (`--et-src`, no clone) + build reuse.** The original C8 had
  `build-runtime.sh` clone ExecuTorch itself. That was inconsistent with how it actually lands: in CI the
  source arrives via `actions/checkout`, and the engine's fallback likewise checks out ET. So `build-runtime.sh`
  now **requires `--et-src <checkout>`** (with submodules) and never clones — symmetric with the already
  caller-owned container boundary. `--et-tag` became a label only. `SKIP_ET_BUILD=1` reuses an existing
  `--prefix` install (keyed to the install prefix, no marker written — **C2 unaffected**).
  **Engine impact (⚠ C8 only):** the from-source fallback must `actions/checkout` (or `git clone --recursive`)
  `pytorch/executorch` at the pinned ET tag and pass `--et-src`, instead of relying on the recipe to fetch it.

Everything else in C1–C9 is unchanged from the original hand-off.

---

## 4. Your punch-list (Contract point → engine touch-point)

| C# | Engine artifact it drives | Status |
|----|---------------------------|--------|
| C1 | `EtRuntimePin.cmake` URL/filename construction; `native/build_variants.sh` download filenames | ok |
| C2 | `native/CMakeLists.txt`: `ET_INSTALL = <fetched>/executorch-runtime-<etver>-<variant>-<platform>`; `find_package` PATHS. `LICENSE`/`THIRD-PARTY-NOTICES/` are informational. | ok |
| C3 | `EtRuntimePin.cmake` rows; `build_variants.sh` variant list; `docs/benchmarking.md` variant meaning | ok |
| C4 | `EtRuntimePin.cmake` platform key; engine platform detection. **Windows: select `windows-x86_64-static` and build the JNI target `/MT`. macOS: select `macos-arm64`, build the JNI `.dylib` at deployment target ≥ 14.0, arm64** | **⚠ new Windows and macOS platforms available; engine detection must map Windows → the `-static` row and Apple silicon macOS → `macos-arm64`** |
| C5 | Informational only (engine may log it) | ok |
| C6 | `native/CMakeLists.txt`: `include(EtRuntimePin.cmake)` + read `ET_RUNTIME_*` + `FetchContent(URL, URL_HASH SHA256=…)`. **Primary consumer.** | ok |
| C7 | `FetchContent` `URL_HASH` uses the SHA; optional engine-CI `gh attestation verify` before use | ok |
| C8 | `native/build.sh` from-source fallback: clone Repo A @ pinned tag, enter `manylinux_2_28`, **check out `pytorch/executorch` with submodules**, then `build-runtime.sh --variant logging --prefix <tmp> --et-src <et-checkout>` | **⚠ source now caller-provided via `--et-src`; recipe no longer clones — the fallback must check out ET itself** |
| C9 | Engine from-source fallback clone tag; `EtRuntimePin.cmake` version comment | ok |

**The only ⚠ is C8.** Every other row is unchanged behavior.

### Implied engine work
The ET-runtime resolution in `native/CMakeLists.txt` / `native/build.sh` becomes **3-way**:
1. **`ET_INSTALL` provided** → use it as-is (unchanged escape hatch).
2. **build-from-source toggle** → clone Repo A @ pinned tag, check out ET, run `build-runtime.sh` **inside
   `manylinux_2_28`** with `--et-src` (C8), point `ET_INSTALL` at the produced prefix.
3. **default** → `FetchContent` the pinned `logging` / `linux-x86_64` tarball with `URL_HASH` (C1/C2/C6).

Plus: `native/build.sh` **drops Stage A** (the ET build recipe now lives in Repo A); `native/build_variants.sh`
**downloads** the three variant tarballs instead of building them.

---

## 5. Consumption recipes (concrete)

### 5a. Default — `FetchContent` the pinned tarball (C6, primary path)
Paste the release's `EtRuntimePin.cmake`, then in `native/CMakeLists.txt`:
```cmake
include(EtRuntimePin.cmake)   # sets ET_RUNTIME_URL_* / ET_RUNTIME_SHA256_* / ET_RUNTIME_VERSION
include(FetchContent)
FetchContent_Declare(et_runtime
  URL       "${ET_RUNTIME_URL_logging_linux-x86_64}"
  URL_HASH  "SHA256=${ET_RUNTIME_SHA256_logging_linux-x86_64}")
FetchContent_MakeAvailable(et_runtime)
set(ET_INSTALL "${et_runtime_SOURCE_DIR}/executorch-runtime-${ET_RUNTIME_ET_VERSION}-logging-linux-x86_64")
find_package(executorch CONFIG REQUIRED PATHS "${ET_INSTALL}/lib/cmake/ExecuTorch")
# link the JNI shim (a SHARED lib) against the `executorch` target
# ⚠ but the XNNPACK backend and the kernel/ops archives register via STATIC INITIALIZERS and
#    MUST be whole-archive'd at this final .so link, or they GC away — see §6 "Whole-archive".
```

### 5b. From-source fallback (C8) — **the ⚠ change is here**
Must run **inside `manylinux_2_28`**; the engine (caller) checks out ET and passes `--et-src`:
```bash
git clone --branch v1.3.1-2 https://github.com/measly-java-learning/executorch-runtime-dist runtime-dist
git clone --recursive --branch v1.3.1 https://github.com/pytorch/executorch et-src   # caller-owned source
export PATH=/opt/python/cp312-cp312/bin:$PATH
./runtime-dist/build-runtime.sh --variant logging --prefix "$PWD/et-install" --et-src "$PWD/et-src"
# ET_INSTALL="$PWD/et-install"; set SKIP_ET_BUILD=1 on a re-run to reuse an existing install
```

### 5c. Escape hatch
`ET_INSTALL` explicitly provided → use as-is; skip both fetch and build.

### 5d. Verify an artifact (C7)
```bash
sha256sum -c executorch-runtime-1.3.1-logging-linux-x86_64.tar.gz.sha256
gh attestation verify executorch-runtime-1.3.1-logging-linux-x86_64.tar.gz \
  --repo measly-java-learning/executorch-runtime-dist
```

---

## 6. Notes / gotchas

- **Tarball is exactly the C2 members** — no `bin/`, no `share/`, no dotfiles. The `find_package` target is
  `executorch`; consume it into a **SHARED** library (the whole point of the PIC guarantee).
- **⚠ Whole-archive the backend + kernel/ops archives at the JNI `.so` link (engine-side responsibility).**
  The tarball ships **relocatable static archives** — `--whole-archive`/`-force_load` is a property of the
  *final* link that produces `libexecutorch_djl.so`, so it cannot be baked into a `.a` and Repo A cannot do
  it for you. `libxnnpack_backend.a`, `libportable_ops_lib.a`, `liboptimized_native_cpu_ops_lib.a`,
  `libquantized_ops_lib.a` (and friends) are **pure static-initializer registration TUs**
  (`RegisterCodegenUnboxedKernelsEverything.cpp`, XNNPACK backend registration). Nothing references their
  symbols, so a normal archive link — especially with `--gc-sections` — drops them and you get
  **backend-not-found / unregistered-operator** errors at *load/execute* time even though everything
  compiled and linked cleanly. The shipped upstream `executorch-config.cmake` exposes these as plain target
  names in `EXECUTORCH_LIBRARIES` with **no** `--whole-archive` wrapping, so linking `${EXECUTORCH_LIBRARIES}`
  — or just the `executorch` target — does **not** protect you. Wrap them explicitly at the JNI link:
  ```cmake
  target_link_libraries(executorch_djl PRIVATE
    executorch
    -Wl,--whole-archive
      xnnpack_backend portable_ops_lib optimized_native_cpu_ops_lib quantized_ops_lib
    -Wl,--no-whole-archive)
  ```
  On macOS (and on Linux too, if you prefer one spelling), link the targets through
  `$<LINK_LIBRARY:WHOLE_ARCHIVE,...>` (CMake ≥ 3.24), which CMake turns into `-force_load` per
  archive on Apple and `--whole-archive` elsewhere:
  ```cmake
  target_link_libraries(executorch_djl PRIVATE executorch
    "$<LINK_LIBRARY:WHOLE_ARCHIVE,xnnpack_backend,portable_ops_lib,optimized_native_cpu_ops_lib,quantized_ops_lib>")
  ```
  Don't hand-write `-Wl,-force_load,<path>.a`: linking an archive by path drops the target's own
  link dependencies. For the `etnp` extras that means undefined `hwy::*` symbols; use the shipped
  `etnp_extras_whole_archive()` helper (`docs/lstm-op-consumer-guide.md`).
  Wrap only the registration archives you actually need for the shipped variant (at minimum
  `xnnpack_backend` + the portable/optimized ops lib); over-wrapping just inflates the `.so`. This is the
  same fix already applied on the JNI path — it re-emerges here because a setuptools/CMake extension links
  differently. Repo A's PIC gate links only the `executorch` target and never loads a model, so it will
  **not** catch a whole-archive regression for you.
- **Whole-archiving `optimized_native_cpu_ops_lib` redistributes Eigen.** It reaches
  `libeigen_blas.a` through `optimized_kernels -> cpublas -> eigen_blas`, so the resulting
  `.so` contains MPL-2.0 code. MPL-2.0 §3.2/§3.3 make that a notice obligation on *your*
  distribution, not just on this tarball: pass the Eigen notices under `THIRD-PARTY-NOTICES/`
  (match on `*eigen*` — the exact filename is path-derived and can shift with the vendoring
  path upstream) through to whatever you ship.
- **glibc ≥ 2.28 floor (Linux)** — comes from the manylinux_2_28 build image. Consumers must be on
  glibc ≥ 2.28 (RHEL8 / AlmaLinux 8 / Ubuntu 20.04+).
- **macOS differences** — no OpenVINO delegate or bundle (`et_runtime_openvino_url` returns empty
  strings for `macos-arm64`, and `BUILDINFO` records `openvino_version=n/a`); no USDT probes
  (`usdt=n/a`); `torch_version` has no `+cpu` suffix, because the PyTorch CPU index serves the macOS
  wheel without one.
- **BUILDINFO `cmake_flags`** records the exact effective build flags (including `-DCMAKE_BUILD_TYPE=Release`)
  from a single source shared with the build — useful for auditing what produced the artifact.
- **Windows imposes C++20.** From ET v1.6.0 the Windows artifacts export `cxx_std_20` on
  `executorch_core`, so every Windows target that links an ExecuTorch target compiles at C++20 under
  MSVC, whatever the engine sets. Linux and macOS export no standard; the engine states its own
  (C++17 or later). See `docs/handover-windows-static-cxx17.md`, Stream B.
- **Windows ships the optimized CPU kernels** (`optimized_native_cpu_ops_lib`, through
  `optimized_kernels -> cpublas -> eigen_blas`), matching Linux and macOS. The quantized and LLM
  kernels are still Linux/macOS only, because they do not compile under MSVC.
- **New ET version / re-roll:** Repo A pushes a new `v<etver>-<pkgrev>` tag; the engine updates its pasted
  `EtRuntimePin.cmake` and the fallback clone tag accordingly.
