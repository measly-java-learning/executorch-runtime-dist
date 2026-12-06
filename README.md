# ExecuTorch Runtime Dist

The purpose of this repository is to provide PIC assets for desktop builds of [ExecuTorch](https://github.com/pytorch/executorch) for use with JNI.  
Meta has a JNI interface layer for ExecuTorch, but it is focused on Android and requires fbjni.  The default build configuration for ExecuTorch is *not* to build with `-fPIC`, making it difficult to link into a JVM via JNI.

This repository hosts CI infrastructure to create and attest these builds such that they can be safely and responsibly consumed elsewhere.

## Variants

Each release builds three variants of the runtime:

- `bare` — logging off (smallest).
- `logging` — logging on. **Ship default.**
- `devtools` — devtools + event tracer (profiling/debug).

| Platform | Variants | Toolchain | Floor |
|---|---|---|---|
| `linux-x86_64`, `linux-aarch64` | all three | manylinux_2_28, gcc-toolset-14 | glibc 2.28 |
| `macos-arm64` | all three | Apple Clang (Xcode on `macos-15`) | macOS 14.0, arm64 only |
| `windows-x86_64` (/MD), `windows-x86_64-static` (/MT) | `logging`, `devtools` | MSVC 2022 | — |

Each tarball unpacks to a single top-level directory containing:

```
lib/                   # includes lib/cmake/ExecuTorch/executorch-config.cmake
include/
LICENSE
THIRD-PARTY-NOTICES/
BUILDINFO
```

`THIRD-PARTY-NOTICES/` carries the license files of everything statically linked into `lib/`,
including **Eigen (MPL-2.0)** behind `libeigen_blas.a`.

## Bundled first-party op & dependencies

This runtime ships the custom `etnp::lstm.out` and `etnp::lstm_backward.out` operators in every
variant on every platform (see `docs/lstm-op-consumer-guide.md`). Building it pulls one additional pinned
dependency beyond ExecuTorch's own third-party set:

- **Google Highway 1.4.0** (SIMD; SHA256 `e72241ac9524bb653ae52ced768b508045d4438726a303f10181a38f764a453c`)
  — fetched by the `extras/` build and linked into `libetnp_ops_lstm.a`
  (`etnp_ops_lstm.lib` on Windows). Its license
  is passed through into the tarball's `THIRD-PARTY-NOTICES/`.

XNNPACK (already part of ExecuTorch) is reused from the built prefix; no new XNNPACK
dependency is introduced.

On Linux, every variant also emits **USDT tracepoints** for the op's XNNPACK FC cache
(`etnp:lstm_xnn_cache__hit`/`__miss`/`__evict`) — a zero-dependency way to see cache
hit/miss/eviction behavior at runtime. See `docs/lstm-xnn-cache-usdt.md`. `BUILDINFO`
records whether a build carries them (`usdt=on|off`).

The `devtools` variant additionally installs the ExecuTorch devtools headers
(`include/executorch/devtools/etdump/etdump_flatcc.h` and the `data_sinks/` headers, plus
`include/flatcc/flatcc_builder.h`), so a consumer can `#include` `ETDumpGen` and construct an
event tracer, not merely link it. `BUILDINFO` records the capability as
`event_tracer=on|off`, sourced from the same variant definition as the
`-DEXECUTORCH_ENABLE_EVENT_TRACER` cmake flag — `on` for `devtools`, `off` for `bare` and
`logging`.

## Cutting a release

Releases are built once per ExecuTorch version and published as attested,
hash-pinned tarballs. Pushing a version tag is the **only** CI trigger.

1. Pick the tag `v<etver>-<pkgrev>` (e.g. `v1.4.1-1`; bump `<pkgrev>` to re-roll
   the same ExecuTorch version, for example after a recipe fix).
2. Push the tag:

   ```bash
   git tag v1.4.1-1
   git push origin v1.4.1-1
   ```

3. `.github/workflows/release.yml` takes it from there: it checks out this repo
   and a matching checkout of `pytorch/executorch` (with submodules) at the
   derived ExecuTorch tag and builds every variant × platform in the table above: Linux inside
   the digest-pinned manylinux_2_28 container (`.build-image`), macOS natively on a `macos-15`
   runner, Windows with MSVC on `windows-2022`. It gates and attests each tarball's build
   provenance, and publishes a GitHub Release containing:
   - one tarball per variant × platform, each with its matching `.sha256` file
   - a ready-to-paste `EtRuntimePin.cmake`
   - the OpenVINO CPU runtime bundle `openvino-runtime-<ovver>-<platform>.tar.gz` and its
     `.sha256` — a separate, hash-pinned asset versioned by the OpenVINO version,
     published per platform (`linux-x86_64`, `windows-x86_64`, the latter also serving
     `windows-x86_64-static`). Its per-platform `ET_RUNTIME_OPENVINO_URL_<platform>` /
     `ET_RUNTIME_OPENVINO_SHA256_<platform>` vars and `et_runtime_openvino_url()` selector land in
     EtRuntimePin.cmake (the selector returns empty strings for a platform with no bundle). The
     legacy singular `ET_RUNTIME_OPENVINO_{PLATFORM,URL,SHA256}` (linux-x86_64 only) is
     **deprecated** — removal tracked in
     https://github.com/measly-java-learning/executorch-runtime-dist/issues/48. Consumers set
     `OPENVINO_LIB_PATH` to the absolute path of `lib/libopenvino_c.so`; see
     `docs/openvino-python-consumer.md` and `docs/openvino-jni-consumer.md`.

## Building locally

`build-runtime.sh` is the single entrypoint for the build recipe. On Linux it must run
**inside** the manylinux_2_28 container pinned by digest in `.build-image`; on macOS it runs
natively. It never clones ExecuTorch itself — the caller always supplies the source tree:

```
build-runtime.sh --variant <bare|logging|devtools> --prefix <install-dir> \
                  --et-src <et-checkout> [--et-tag <label>] [--build-dir <dir>] \
                  [--platform <platform>]
```

- `--et-src` must point at a checkout of `pytorch/executorch` at the target tag,
  **with submodules** — CI supplies this via a second `actions/checkout`; locally
  you provide it yourself (e.g. a mounted directory).
- `--et-tag` is just the version label recorded alongside the build (default `v1.6.0`).
- `--build-dir` is the CMake build tree; it defaults to
  `<dirname of --prefix>/et-build-<variant>`, and is left in place (not deleted)
  so it can be inspected or reused for an incremental rebuild.
- `SKIP_ET_BUILD=1` (env var) reuses an existing `--prefix` install and skips the
  ~10-minute ExecuTorch compile — useful when only re-packaging.
- `--platform` defaults to `linux-x86_64`. The build refuses a platform that doesn't match
  the host OS, so a macOS build must pass `--platform macos-arm64`.

To build locally with the same recipe CI uses, mount both the repo and an
ExecuTorch checkout (with submodules, at the tag you want) into the manylinux
container — the mount stands in for CI's `actions/checkout` of ExecuTorch:

```bash
docker run --rm -v "$PWD":/work -v /path/to/executorch:/executorch \
  -w /work "$(cat .build-image)" \
  bash -lc 'export PATH=/opt/python/cp312-cp312/bin:$PATH; \
    ./build-runtime.sh --variant logging --prefix /work/out --et-src /executorch'
```

On an Apple silicon Mac, build natively. You need the Xcode Command Line Tools, Homebrew bash
(the scripts need bash 4+, and macOS's `/bin/bash` is 3.2), and a Python 3.12 virtualenv: the
build pip-installs torch, and Homebrew's Python refuses pip installs outside a venv.

```bash
brew install bash
python3.12 -m venv ~/.venvs/etnp
. ~/.venvs/etnp/bin/activate
pip install -r requirements/macos-build.txt
./build-runtime.sh --platform macos-arm64 --variant logging \
  --prefix "$PWD/out" --et-src /path/to/executorch
```

The macOS build ends by checking that every object in the prefix targets macOS 14.0 and arm64
only (`scripts/check-macos-minos.sh`).

## Verifying an artifact

Each release asset ships with a `.sha256` file and a build-provenance attestation.
Verify both before consuming a tarball:

```bash
sha256sum -c executorch-runtime-1.4.1-logging-linux-x86_64.tar.gz.sha256   # macOS: shasum -a 256 -c
gh attestation verify executorch-runtime-1.4.1-logging-linux-x86_64.tar.gz \
  --repo measly-java-learning/executorch-runtime-dist
```

## Consuming downstream

Downstream projects (e.g. an engine embedding ExecuTorch via JNI) should not
build this recipe themselves. Instead, pull a specific release's generated
`EtRuntimePin.cmake` from the GitHub Release page and paste it into the
consuming project (e.g. as `cmake/EtRuntimePin.cmake`), then `FetchContent`
the pinned, hash-verified tarball it points at:

```cmake
include(cmake/EtRuntimePin.cmake)

et_runtime_dist_url("logging" "linux-x86_64" ET_URL ET_SHA)

include(FetchContent)
FetchContent_Declare(et_runtime
  URL       "${ET_URL}"
  URL_HASH  "SHA256=${ET_SHA}"
)
FetchContent_MakeAvailable(et_runtime)

find_package(ExecuTorch REQUIRED
  PATHS "${et_runtime_SOURCE_DIR}/lib/cmake/ExecuTorch" NO_DEFAULT_PATH)
```

Because the pin file records both the download URL and the SHA-256 hash for
every variant/platform pair, `FetchContent` re-verifies the tarball on every
build — the same guarantee `sha256sum -c` gives you locally.

Select rows through `et_runtime_dist_url(<variant> <platform> <out_url> <out_sha>)` rather than
reading `ET_RUNTIME_URL_<variant>_<platform>` directly. The variables are still there and still
supported, but building their names from your own variant/platform values makes a combination this
release never published expand to an empty string — which surfaces as a puzzling `FetchContent`
error rather than as the real problem. The selector fails at configure time instead, naming the
variant and platform it could not find. Only the pair it returns is ever downloaded, so unused
variants cost nothing.

### Choosing a Windows artifact: `/MD` vs `/MT`

Windows ships two artifacts that differ **only** in the C runtime they were compiled against. MSVC
bakes that choice into every object file, and every statically-linked object in your final DLL must
agree — so pick the one matching how *you* compile:

| Consumer | Platform | CRT | Why |
|---|---|---|---|
| CPython extension | `windows-x86_64` | `/MD` (dynamic) | **Required.** CPython is itself `/MD`. A `/MT` extension puts two CRTs and two heaps in one process, corrupting anything allocated on one side and freed on the other. Ship the VC++ runtime DLLs with your wheel (e.g. `delvewheel`) or depend on the redistributable. |
| Java / JNI | `windows-x86_64-static` | `/MT` (static) | Self-contained: the CRT is folded into your JNI DLL, so end users need no VC++ redistributable. Compile your JNI DLL `/MT` to match. |

Both are correct for JNI — `/MT` is preferred only because it removes the redistributable
dependency, which matters on locked-down workstations. JNI is safe with either because its ABI is
pure C and never passes CRT-owned resources across the boundary.

Mixing them is **not reliably caught at link time.** Measured: a `/MD` consumer linked against a
`/MT` artifact with no `LNK2005` and not even an `LNK4098` warning. `LNK4098` is only a warning even
when it fires. The failure that matters is at **runtime** — two CRTs mean two heaps, and memory
allocated on one side and freed on the other corrupts. Match the artifact to your build deliberately;
do not rely on the linker to tell you.

```cmake
# JNI consumer: select the static-CRT artifact
et_runtime_dist_url("logging" "windows-x86_64-static" ET_URL ET_SHA)
FetchContent_Declare(et_runtime
  URL       "${ET_URL}"
  URL_HASH  "SHA256=${ET_SHA}"
)
# ...and compile your own JNI target to match:
set_property(TARGET my_jni_lib PROPERTY MSVC_RUNTIME_LIBRARY "MultiThreaded")
```

### Using the macOS artifact

- **Deployment target ≥ 14.0, arm64.** Every object is built for macOS 14.0 on arm64. Build your
  own library with `CMAKE_OSX_DEPLOYMENT_TARGET` 14.0 or later and `CMAKE_OSX_ARCHITECTURES=arm64`.
  A lower target only gets a linker warning ("built for newer macOS version than being linked"),
  and the result can then crash on an older macOS. There is no x86_64 slice and no universal2 build.
- **JNI loads a `.dylib`.** `System.loadLibrary("foo")` looks for `libfoo.dylib` on macOS, so build
  your JNI target as a `SHARED` library; CMake names it that way.
- **Whole-archive by target.** Registration archives (the XNNPACK backend, the ops libraries, the
  `etnp` extras) must be whole-archived, as on Linux. Use
  `$<LINK_LIBRARY:WHOLE_ARCHIVE,<target>>` (CMake ≥ 3.24), which becomes `-force_load` on Apple.
  A hand-written `-Wl,-force_load,<path>.a` drops the target's own link dependencies; for the
  extras that means undefined `hwy::*` symbols. See `docs/lstm-op-consumer-guide.md`.
- **Not on macOS:** the OpenVINO delegate and bundle (`et_runtime_openvino_url` returns empty
  strings for `macos-arm64`) and the USDT probes (`BUILDINFO` records `usdt=n/a`).

### Writing `.ptd` checkpoints

Every tarball exports the ExecuTorch target `extension_flat_tensor_serialize`, so a consumer can
link `save_ptd` by name and include the installed flat-tensor reader headers. See
`docs/ptd-writer-consumer.md` for the two `Module(pte, ptd)` constructors, enumerating a `.ptd` with
`FlatTensorDataMap`, alignment, and the `ET_EXPERIMENTAL` deprecation warning.
