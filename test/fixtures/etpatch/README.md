Verbatim copies of ExecuTorch v1.6.0 (commit 4776f71) and its vendored XNNPACK sources (92a7ad5), used as
hermetic fixtures for test/patch_et_sources.test.sh and test/patch_et_windows_flatcc.test.sh. They
exist so the patch tests run against the real anchor text without needing a multi-GB ET checkout. The
`Xnn*`/`XNN*`/`xnnpack.h`/`runtime.c` files back the workspace-size patches. `etdump-CMakeLists.txt`
backs the devtools header-install patch. `flat_tensor-serialize-CMakeLists.txt`,
`named_data_map-CMakeLists.txt` and `serialize.cpp` back the `.ptd` writer packaging patch and the
Windows binary-mode fix. `thirdparty-CMakeLists.txt` backs the flatcc Release fix in
scripts/patch-et-windows-flatcc.sh. CMakeLists files carry a directory prefix because this is a
flat directory and a bare `CMakeLists.txt` would be ambiguous.

Refresh these when the ET pin moves, in the same commit that refreshes patches/*.patch — a stale
fixture makes the patch test pass while the real build fails.
