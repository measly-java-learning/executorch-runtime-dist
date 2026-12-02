# Engine Work Order — Windows static CRT + C++ standard propagation check

> **Who this is for:** the agent working in the **DJL ExecuTorch engine** (the repo that builds
> `libexecutorch_djl.so` / the JNI DLL). You are expected to know that repo; you are **not** expected
> to know the producer repo, `measly-java-learning/executorch-runtime-dist`.
>
> **Scope:** two independent work streams. Stream A is a concrete adoption task. Stream B checks
> which C++ standard the engine compiles ExecuTorch-including code at. From ExecuTorch v1.6.0 that
> is C++20 on Windows, and it is imposed by the artifact itself.
>
> **Background (only if you need it):** `docs/handover-to-engine.md` in the producer repo is the
> full cold-start hand-off with the frozen C1–C9 contract. Its §1 names an old release tag; ignore
> that and resolve the latest release as described below. Everything you strictly need is here.

---

## 0. First, resolve the release

Do **not** hardcode a release tag, URL, or SHA256 anywhere in the engine. Resolve the latest release
of the producer repo and take its `EtRuntimePin.cmake` asset — that file is the single source of
truth for URLs and hashes:

```bash
gh release download --repo measly-java-learning/executorch-runtime-dist \
  --pattern 'EtRuntimePin.cmake' --dir native/cmake/
```

It defines, per row, `ET_RUNTIME_URL_<variant>_<platform>` and
`ET_RUNTIME_SHA256_<variant>_<platform>`. The rows you care about:

| Platform token | CRT | Intended consumer |
|---|---|---|
| `windows-x86_64` | `/MD` (dynamic) | CPython extensions — must match CPython's own CRT |
| `windows-x86_64-static` | `/MT` (static) | **the JNI DLL — use this one** |

Windows ships the `logging` variant only. Linux ships all three variants on both `x86_64` and
`aarch64`; nothing about Linux changes in this work order.

---

# Stream A — Adopt `windows-x86_64-static` for the JNI DLL

## Why

The `/MT` artifact folds the C runtime into your DLL, so **end users need no VC++ redistributable**.
That is the entire point: Windows consumers of the engine are developers on potentially locked-down
workstations who may not be able to run an installer. The `/MD` row remains published for the Python
side and is not the right choice here.

## A1. Point Windows at the `-static` row

Wherever the engine maps a detected platform to a pin row, Windows must select
`windows-x86_64-static`. The extracted tarball's top-level directory carries the same token:

```
executorch-runtime-<etver>-logging-windows-x86_64-static/
```

so any path construction that interpolates the platform token keeps working — but check for a
hardcoded `windows-x86_64` string, which will now silently resolve to the wrong (dynamic) row.

## A2. Compile the JNI target `/MT` to match

```cmake
set_property(TARGET <your_jni_target> PROPERTY MSVC_RUNTIME_LIBRARY "MultiThreaded")
```

This requires CMake policy `CMP0091` to be `NEW` (automatic with `cmake_minimum_required(VERSION 3.15)`
or later). Apply it to **every** target in the engine that gets linked into the final DLL, not only
the top-level one — a static library compiled `/MD` and linked into a `/MT` DLL reintroduces exactly
the problem you are removing.

## A3. ⚠ Do not expect the linker to catch a mismatch

This was **measured, not assumed**: a `/MD` consumer linked a `/MT` ExecuTorch artifact with no error
and **no `LNK4098` warning**. Do not treat a clean link as evidence you got this right.

The failure mode is at runtime, not link time: two CRTs, two heaps, and corruption when an allocation
crosses the boundary. Since JNI's ABI is pure C and never hands CRT-owned resources (`FILE*`,
allocations, locale) across the JVM boundary, `/MT` is safe *for the JNI DLL specifically* — but only
if the whole DLL is consistently `/MT`.

## A4. Verify the CRT empirically

Confirm what actually got baked into your objects rather than trusting the build files:

```bash
dumpbin -nologo -directives <your>.lib | grep -i defaultlib
```

Expect `LIBCMT` / `LIBCPMT` (static). Seeing `MSVCRT` / `MSVCPRT` means something is still `/MD`.

Two traps worth knowing, both of which cost the producer repo real debugging time:

- **Use the dash form `-nologo -directives`, not `/nologo`.** Under MSYS / Git Bash, a leading `/`
  is path-converted into something like `C:\Program Files\Git\nologo`, and `dumpbin` fails. It can
  fail on *every* library while your check still reports success.
- **Assert on the presence of the expected marker**, never on the absence of the wrong one. An
  absence check passes when the tool fails to run at all.

The producer repo's `scripts/check-windows-crt.sh` is a working implementation of this scan if you
want a reference.

## A5. Prove the redistributable is actually unnecessary

The user-facing claim is "no VC++ redist required," so test that claim directly: load the JNI DLL on
a Windows machine (or container) that has **never** had a VC++ redistributable or Visual Studio
installed. A dev box will not tell you anything — it already has the runtime.

## Stream A — done when

- [ ] Windows resolves the `windows-x86_64-static` pin row; no hardcoded `windows-x86_64` remains
- [ ] Every target linked into the DLL is `MSVC_RUNTIME_LIBRARY "MultiThreaded"`
- [ ] `dumpbin -nologo -directives` shows `LIBCMT`/`LIBCPMT` and no `MSVCRT`/`MSVCPRT`
- [ ] The DLL loads and runs inference on a clean Windows image with no redistributable
- [ ] Existing Linux paths are untouched and still green

---

# Stream B — C++ standard propagation

## The finding

ExecuTorch's public headers require at least C++17 and enforce it with a hard `#error`
(`runtime/platform/compiler.h`). What the installed CMake package says about the standard depends on
the platform:

| Platform | Exported by `find_package(ExecuTorch)` | What the engine gets |
|---|---|---|
| Windows (both rows) | `executorch_core` carries `INTERFACE_COMPILE_FEATURES "cxx_std_20"` | **C++20**, on every target that links an ExecuTorch target, whatever the engine sets |
| Linux, macOS | nothing | whatever the engine sets; ET itself builds at C++17 |

The Windows requirement exists because ExecuTorch vendors PyTorch's c10 headers byte for byte, and
on the MSVC branch they use C++20-only library calls (`std::countl_zero`, `std::bit_width`). The
optimized CPU kernels, which the Windows artifacts ship from ExecuTorch v1.6.0, need the same.
Compile features only ever raise a target's standard: a `set(CMAKE_CXX_STANDARD 17)` or
`cxx_std_17` in the engine does not lower it, and CMake builds the target at the higher of the two.

So on Windows the question to answer is **"does every engine translation unit that links
ExecuTorch compile at C++20 under MSVC?"**. On Linux and macOS it is **"where does the engine's
standard come from?"**: `find_package` supplies none, so the engine must state one.

The failure fingerprints differ:

```
compiler.h(36): fatal error C1189: #error: "You need C++17 to compile ExecuTorch"   <- no standard at all
error C2440 / C7xxx ... (in engine code, Windows only)                             <- engine code that is not C++20-clean
```

## B1. Find what the engine declares

```bash
grep -rn "CXX_STANDARD\|cxx_std_\|std:c++\|std=c++" \
  --include=CMakeLists.txt --include="*.cmake" .
```

On Linux and macOS, a zero-hit result on a project that builds is the interesting case: something
implicit is supplying the standard and you do not control it. Declare it per target:

```cmake
target_compile_features(<target> PRIVATE cxx_std_17)
```

`set(CMAKE_CXX_STANDARD 17)` without `CMAKE_CXX_STANDARD_REQUIRED ON` is only a preference, and a
directory-scope `set()` misses targets created before it or in sibling trees. The per-target form
cannot drift.

## B2. Make the Windows build C++20-clean

Build the engine on Windows against a v1.6.0 or later artifact. Code that compiled at C++17 can fail
at C++20 under MSVC. The usual causes are `u8""` literals (now `char8_t`), comparison-operator
rewriting ambiguities, removed `std::` members (`std::result_of`, `std::iterator` base classes) and
aggregate rules for types with user-declared constructors. Fix them in the engine. Do not try to pin
C++17 on Windows: the vendored c10 headers will not compile there.

## B3. Confirm every TU that includes ET headers is covered

The standard must apply to **the target that compiles the ET-including translation unit**, not merely
to some target in the project. On Windows, linking an ExecuTorch target is what carries `cxx_std_20`,
so a target that includes ET headers without linking an ET target gets nothing. If the JNI shim and
its ET-facing wrapper live in different targets, check both.

## B4. Verify on MSVC specifically

```bash
cmake --build <build-dir> -- -v 2>&1 | grep -o '[/-]std:c++[0-9a-z]*' | sort -u
```

Against a v1.6.0 or later artifact, expect `-std:c++20` (or `/std:c++20`) on every ET-including TU.
`/std:c++17` there means a TU is not linking an ET target. The ET guard keys on `_MSVC_LANG`, so
`/Zc:__cplusplus` is not required.

## Stream B — done when

- [ ] The Windows engine build compiles cleanly against a v1.6.0 or later artifact, with every
      ET-including TU at C++20 (B4)
- [ ] On Linux and macOS, the engine declares its standard explicitly on every ET-including target
- [ ] A line in the engine's build docs noting that the Windows artifacts impose C++20 and the Linux
      and macOS ones impose nothing

## If it does resurface

A Windows-only failure in engine code after an artifact bump is most likely a C++20 incompatibility
(B2). A `C1189` on Linux or macOS means a target lost its standard: an unrelated cleanup deleted a
`set(CMAKE_CXX_STANDARD ...)` line, or a dependency stopped supplying one implicitly.

Report what you find back to the producer repo. Do not file issues against `pytorch/executorch` from
the engine repo.

---

## Reporting back

Both streams are worth a short written result. For Stream B, say which standard each platform's
build compiles at and where it comes from, with the B4 output attached.
