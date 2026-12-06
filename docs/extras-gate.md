# The extras (custom-code) QA gate

## What it is / why it looks unusual
- The runtime build has two phases: a slow ExecuTorch compile (~10–15 min) that installs
  a prefix, and a fast **extras** phase that compiles the custom LSTM op against that
  prefix. A *released tarball is a prebuilt phase-1 prefix*.
- The PR gate downloads an **attested** release tarball, scrubs the shipped extras out,
  rebuilds extras **from your branch** (`build-runtime.sh --extras-only`), and runs your
  kernel against a **published `.pte` + golden** fixture set — so it never pays the ET
  compile.

## Which tier runs (I changed X → …)
| You changed | Gate | Cost |
|---|---|---|
| kernel / runtime / test under `extras/**` (not `aot/`) | **tier1** — torch-free consumer smoke on every platform | cheap |
| AOT def / schema / fixture source (`extras/**/aot/**` — incl. `lstm_case.py` + `emit_fixtures.py` — `generate_schema_header.py`, `extra.yaml`) | **tier1 + tier2** — adds the live round-trip | + torch/export |
| **`build-runtime.sh`** (any change), or no release exists for the pinned ET | **full** — a full-build release dry-run | ~15 min |

Decision logic lives in `scripts/classify-gate.sh` (unit-tested in `test/classify_gate.test.sh`).

**macOS legs pick their own mode** (`macos_mode`). tier1/tier2 extract the published macOS
logging tarball, so they run only when the matching release carries
`executorch-runtime-<etver>-logging-macos-arm64.tar.gz`. A release without it sends just the
macOS legs to full (`full-build-macos` + `full-gates-macos`, plus `full-aot` for their
fixtures); the Linux legs keep their tier. Anything that is full for Linux is full for macOS
too. There is no macOS tier2 round-trip: AOT↔runtime drift is platform-independent, and the
Linux `live-roundtrip` covers it.

**Windows legs** (`fast-gate-windows`) follow the Linux tier and cover both CRT platforms.
There is no Windows tier2 round-trip, for the same reason as macOS.

## Reading a result
- **tier1 green:** the branch kernel reproduces the published golden on every platform, and
  the registration/whole-archive guards passed.
- **tier1 `consumer smoke MISMATCH`:** either a real kernel regression **or** an
  *intentional* numeric change. Never loosen the tolerance — **re-bless** (below).
- **tier1 training check:** `consumer_smoke.py` also runs the training member of the
  fixture set (joint `.pte` + external `.ptd` → loss and parameter gradients). A
  PUBLISHED fixture that predates `lstm_backward` has no `train.pte`; the check then
  prints `consumer smoke SKIP training: ...` and exits 0 — an explicit skip, never a
  silent pass and never a failure.
- **tier2:** additionally proves AOT↔runtime agreement (the "exports fine / op-not-found
  at runtime" class). Only tier2/full re-derive the `.pte` from your AOT source. Since
  the backward op landed, tier2 also runs `test_lstm_backward_aot.py` (float64 gradcheck,
  `nn.LSTM` agreement, inference-export invariance, joint-export proof) and the live
  **training round trip**: the joint `.pte` with external weights reproduces the loss and
  every parameter gradient of torch eager — both for a single step and for two executes
  with a dense in-place weight update between them. Sparse updates, which the forward
  op's packed-weight cache cannot detect by itself, are pinned by
  `lstm_training_cache_test`, which every extras build runs.
- **full:** a faithful dry-run of the release build; green means the release tag will build.

## Reproduce locally
Use the manylinux docker loop (same two caller-owned boundaries as CI):
```bash
# tier1 mechanics against a local ./prefix (extracted logging tarball) + ./fixtures:
docker run --rm -v "$PWD":/work -w /work "$(cat .build-image)" bash -lc '
  export PATH=/opt/python/cp312-cp312/bin:$PATH; pip install -r requirements/extras-build.txt
  rm -f prefix/lib/libetnp_ops_*.a prefix/lib/libhwy.a; rm -rf prefix/lib/cmake/ETNPExtras prefix/include/etnp
  ./build-runtime.sh --extras-only --variant logging --prefix /work/prefix
  FIXTURES_DIR=/work/fixtures ETNP_PREFIX=/work/prefix python extras/lstm/test/consumer_smoke.py'
```
For the full build / live round-trip, mount an ExecuTorch checkout and run
`build-runtime.sh --variant logging --prefix … --et-src …` then the round-trip (see the
design/handover docs).

## Re-blessing fixtures (intentional numeric or AOT change)
The published `.pte`/golden come from `extras/lstm/aot/lstm_case.py` (forward) and
`extras/lstm/aot/lstm_train_case.py` (training), both emitted by
`extras/lstm/aot/emit_fixtures.py`. The training members (`train.pte`, `train.ptd`,
`train_in.bin`, `train_out.bin`, `train_shape`) are additive; the forward members stay
byte-identical unless the forward changes. To change them:
1. Update the case module(s) (and the kernel/AOT as needed).
2. In an env with torch + executorch installed against the pinned ET, run the **live**
   round-trip to confirm agreement: `ETNP_PREFIX=<prefix> pytest extras/lstm/test/test_lstm_roundtrip.py`
   (this now covers the forward AND the training graph).
3. Cut a release — the release build re-mints and publishes
   `etnp-lstm-fixtures-<etver>.tar.gz` from the same source. The next PR's tier1 then
   compares against the new golden.

## Troubleshooting
- **`gh attestation verify` on a fork PR:** fork PRs run with a reduced, secret-less read
  token GitHub won't let the workflow elevate, so attestation verify is **skipped on forks**
  (you'll see a `::notice::`) while `sha256sum -c` is enforced in every case. On a
  **same-repo** PR a genuine verify failure means the asset isn't provenance-attested — do
  not proceed; re-cut the release. `gh` runs only in the ubuntu `fetch`/`classify` jobs (it
  is absent from manylinux).
- **`classify` fails with "gh release list failed after 3 attempts":** a transient GitHub
  API/network error while resolving the release (not a build-recipe change). The classifier
  deliberately refuses to mislabel this as a full build — just re-run the job.
- **No matching release / first release:** classify falls back to **full**; expect ~15 min.
- **Stale-extras false pass:** the scrub step removes `lib/libetnp_ops_*.a`, `lib/libhwy.a`,
  `lib/cmake/ETNPExtras/`, `include/etnp/` before the rebuild — if you add op artifacts,
  extend the scrub list.
- **Toolchain/ABI mismatch:** the Linux legs compile inside manylinux_2_28 on purpose; do
  not run the extras rebuild on the host toolchain. The macOS leg runs natively on
  `macos-15` and passes `--platform macos-arm64`, and the rebuild re-runs the minos scan.
- **aarch64 runner:** tier1's aarch64 leg uses `ubuntu-24.04-arm` + the aarch64 manylinux
  image; the `.pte`/golden are arch-independent, so the same fixtures drive both arches.

## What a green gate does NOT prove
- AOT↔runtime drift on a **pure-kernel** PR (frozen `.pte`) — covered by the AOT path
  trigger and every release.
- Release packaging / license harvest / attestation — only the release build + full-build
  fallback exercise those.
- ET-version compatibility — an ET bump always takes the full-build fallback.
- A change to **`test_lstm_roundtrip.py` alone** classifies tier1 (a `test/` file that
  defines no fixtures), so the live round-trip is not re-run to validate the edited test
  itself. Low-risk (it is the harness, not shipped source or fixtures) — pair such edits
  with an AOT/kernel change, or run the round-trip locally.
