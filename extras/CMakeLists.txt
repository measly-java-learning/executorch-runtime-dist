# Standalone extras build, configured by build-runtime.sh AFTER the ET install.
# Globs each op bundle under extras/*/runtime and aggregates their registrar TUs.
# One op today (lstm); a glob now, a manifest/codegen only once ops #2-3 exist.
cmake_minimum_required(VERSION 3.24)
project(etnp_extras LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

# --- USDT tracepoints (Linux only; opt-out) ---------------------------------
# Probes are nop + non-alloc .note.stapsdt notes: no linked runtime dep, free
# when untraced. The header is __linux__-gated too; this option is the opt-out.
# Default ON on Linux, forced OFF elsewhere so future non-Linux targets build.
option(ETNP_ENABLE_USDT "Emit USDT tracepoints for the extras (Linux only)" ON)
# The marker word recorded in BUILDINFO usdt=: "on"/"off" mean USDT is supported and was
# enabled/disabled (-DETNP_ENABLE_USDT=OFF on Linux); "n/a" means the platform has no USDT at all.
if(NOT CMAKE_SYSTEM_NAME STREQUAL "Linux")
  set(ETNP_USDT_EFFECTIVE OFF)
  set(ETNP_USDT_EXPECT_WORD "n/a")
elseif(ETNP_ENABLE_USDT)
  set(ETNP_USDT_EFFECTIVE ON)
  set(ETNP_USDT_EXPECT_WORD "on")
else()
  set(ETNP_USDT_EFFECTIVE OFF)
  set(ETNP_USDT_EXPECT_WORD "off")
endif()
if(ETNP_USDT_EFFECTIVE)
  include(CheckIncludeFileCXX)
  check_include_file_cxx("sys/sdt.h" ETNP_HAVE_SYS_SDT_H)
  if(NOT ETNP_HAVE_SYS_SDT_H)
    # Fail loudly rather than silently ship a probe-less artifact when USDT was
    # requested (same stance as the Highway-license "refuse to ship incomplete").
    message(FATAL_ERROR
      "ETNP_ENABLE_USDT=ON but <sys/sdt.h> not found. Install systemtap-sdt-devel "
      "or configure with -DETNP_ENABLE_USDT=OFF.")
  endif()
endif()

# ExecuTorch from the prefix we were just installed next to.
find_package(ExecuTorch CONFIG REQUIRED)

# ExecuTorch link set shared by every test/probe target below. Defined here in the
# driver core — NOT in a later appended block — so no target depends on the order in
# which the test/probe sections were appended to this file.
set(_ET_LINK
  executorch optimized_native_cpu_ops_lib xnnpack_backend
  extension_module_static extension_data_loader extension_tensor)

set(ETNP_EXTRAS_LIBS "")
set(ETNP_EXTRAS_ALL_EXPECT_TUS "")
set(ETNP_EXTRAS_ALL_EXPECT_OPS "")
file(GLOB _op_dirs RELATIVE "${CMAKE_CURRENT_LIST_DIR}" "${CMAKE_CURRENT_LIST_DIR}/*")
foreach(_d IN LISTS _op_dirs)
  set(_rt "${CMAKE_CURRENT_LIST_DIR}/${_d}/runtime/CMakeLists.txt")
  if(EXISTS "${_rt}")
    # Mechanism refuses to build an extra with no test (strategy Decision 3).
    if(NOT EXISTS "${CMAKE_CURRENT_LIST_DIR}/${_d}/test")
      message(FATAL_ERROR "extra '${_d}' has no test/ dir — every extra must ship a test")
    endif()
    # Reset per op so a bundle that forgets its PARENT_SCOPE set cannot inherit the
    # previous bundle's registrar TUs (the nm-guard would then pass for the wrong
    # reason). TODO(op#2): generalize the test wiring below (currently the
    # lstm-specific `if(TARGET etnp_ops_lstm)` block) + the "test/ dir exists"
    # check into per-op handling.
    set(ETNP_EXTRAS_EXPECT_TUS "")
    set(ETNP_EXTRAS_EXPECT_OPS "")
    add_subdirectory("${CMAKE_CURRENT_LIST_DIR}/${_d}/runtime" "${CMAKE_BINARY_DIR}/${_d}")
    list(APPEND ETNP_EXTRAS_LIBS "etnp_ops_${_d}")
    list(APPEND ETNP_EXTRAS_ALL_EXPECT_TUS ${ETNP_EXTRAS_EXPECT_TUS})
    # link_probe with no names would check nothing, so a bundle must declare its ops.
    if(NOT ETNP_EXTRAS_EXPECT_OPS)
      message(FATAL_ERROR "extra '${_d}' sets no ETNP_EXTRAS_EXPECT_OPS")
    endif()
    list(APPEND ETNP_EXTRAS_ALL_EXPECT_OPS ${ETNP_EXTRAS_EXPECT_OPS})
  endif()
endforeach()

# no-duplicate-op-names guard: one etnp_ops_<op> per op dir, so a dup dir name is
# impossible; assert the TU list has no repeats (dup registrar => dup op name).
list(LENGTH ETNP_EXTRAS_ALL_EXPECT_TUS _n)
list(REMOVE_DUPLICATES ETNP_EXTRAS_ALL_EXPECT_TUS)
list(LENGTH ETNP_EXTRAS_ALL_EXPECT_TUS _nd)
if(NOT _n EQUAL _nd)
  message(FATAL_ERROR "duplicate registrar TU across extras: ${ETNP_EXTRAS_ALL_EXPECT_TUS}")
endif()
message(STATUS "etnp_extras: libs=[${ETNP_EXTRAS_LIBS}] expect_tus=[${ETNP_EXTRAS_ALL_EXPECT_TUS}]")

# Turn the probe macros on in each op archive (header is also __linux__-gated).
if(ETNP_USDT_EFFECTIVE)
  foreach(_lib IN LISTS ETNP_EXTRAS_LIBS)
    target_compile_definitions(${_lib} PRIVATE ETNP_USDT_ENABLED=1)
  endforeach()
endif()

# --- per-op tests (built against the extras libs, whole-archived) ---
if(TARGET etnp_ops_lstm)
  add_executable(lstm_kernel_test lstm/test/lstm_kernel_test.cpp)
  target_link_libraries(lstm_kernel_test PRIVATE
    ${_ET_LINK} "$<LINK_LIBRARY:WHOLE_ARCHIVE,etnp_ops_lstm>")
  add_executable(lstm_backward_kernel_test lstm/test/lstm_backward_kernel_test.cpp)
  target_link_libraries(lstm_backward_kernel_test PRIVATE
    ${_ET_LINK} "$<LINK_LIBRARY:WHOLE_ARCHIVE,etnp_ops_lstm>")
  add_executable(lstm_training_cache_test lstm/test/lstm_training_cache_test.cpp)
  target_link_libraries(lstm_training_cache_test PRIVATE
    ${_ET_LINK} "$<LINK_LIBRARY:WHOLE_ARCHIVE,etnp_ops_lstm>")
  # Actually RUN them as part of the build: a kernel test that is only compiled is
  # decoration. Guarded because a cross build cannot execute its output.
  if(NOT CMAKE_CROSSCOMPILING)
    add_custom_command(TARGET lstm_kernel_test POST_BUILD
      COMMAND $<TARGET_FILE:lstm_kernel_test>)
    add_custom_command(TARGET lstm_backward_kernel_test POST_BUILD
      COMMAND $<TARGET_FILE:lstm_backward_kernel_test>)
    add_custom_command(TARGET lstm_training_cache_test POST_BUILD
      COMMAND $<TARGET_FILE:lstm_training_cache_test>)
  endif()
endif()

# --- registration guards ---
# Two checks on the same whole-archived binary. The nm one is static, so it also covers
# cross-compiled targets, but MSVC has no nm. The runtime one looks each op up in the registry, and
# runs wherever the build can execute its output, MSVC included.
add_executable(etnp_extras_link_probe link_probe.cpp)
set(_probe_whole "")
foreach(_lib IN LISTS ETNP_EXTRAS_LIBS)
  list(APPEND _probe_whole "$<LINK_LIBRARY:WHOLE_ARCHIVE,${_lib}>")
endforeach()
target_link_libraries(etnp_extras_link_probe PRIVATE ${_ET_LINK} ${_probe_whole})
if(NOT MSVC)
  add_custom_command(TARGET etnp_extras_link_probe POST_BUILD
    COMMAND ${CMAKE_COMMAND} -DSO=$<TARGET_FILE:etnp_extras_link_probe> -DNM=nm
            "-DEXPECT_TUS=${ETNP_EXTRAS_ALL_EXPECT_TUS}"
            -P ${CMAKE_CURRENT_LIST_DIR}/../cmake/assert_extras_registered.cmake
    VERBATIM)
endif()
if(NOT CMAKE_CROSSCOMPILING)
  add_custom_command(TARGET etnp_extras_link_probe POST_BUILD
    COMMAND $<TARGET_FILE:etnp_extras_link_probe> ${ETNP_EXTRAS_ALL_EXPECT_OPS}
    VERBATIM)
endif()

# USDT note guard: prove the probe notes survived the whole-archive link (or are
# absent when disabled) and that the committed provider/probe/arity contract holds.
# readelf is in binutils (as nm is for the registrar guard above).
# Linux only: the notes are ELF (readelf), and USDT does not exist elsewhere (marker "n/a"). On
# macOS the binary is Mach-O and readelf is absent, so even --expect off cannot run there.
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  add_custom_command(TARGET etnp_extras_link_probe POST_BUILD
    COMMAND bash "${CMAKE_CURRENT_LIST_DIR}/../scripts/check-usdt-notes.sh"
            --expect ${ETNP_USDT_EXPECT_WORD} $<TARGET_FILE:etnp_extras_link_probe>
    VERBATIM)
endif()

# --- negative-control probe ---
# SAME ET deps as the real probe, but the extras archives are linked PLAIN (no
# whole-archive), so this is a VALID, fully-resolved binary in which the linker
# legitimately omits the unreferenced registrar TU. It exists to prove the guard
# fails for the RIGHT reason (dropped registrar in a valid binary) — NOT because of
# an unresolved-symbol link error like a bare `.a`-only link would give.
# EXCLUDE_FROM_ALL: normal builds never build it; no POST_BUILD guard attached.
add_executable(etnp_extras_neg_probe EXCLUDE_FROM_ALL link_probe.cpp)
target_link_libraries(etnp_extras_neg_probe PRIVATE ${_ET_LINK} ${ETNP_EXTRAS_LIBS})
# Dead-code stripping, spelled per linker.
if(MSVC)
  target_link_options(etnp_extras_neg_probe PRIVATE /OPT:REF)
elseif(APPLE)
  target_link_options(etnp_extras_neg_probe PRIVATE LINKER:-dead_strip)
else()
  target_link_options(etnp_extras_neg_probe PRIVATE LINKER:--gc-sections)
endif()

# Render ETNPExtras.cmake with the concrete whole-archive lib list and install it.
string(REPLACE ";" " " ETNP_EXTRAS_INSTALL_LIBS "${ETNP_EXTRAS_LIBS}")
configure_file("${CMAKE_CURRENT_LIST_DIR}/cmake/ETNPExtras.cmake.in"
               "${CMAKE_BINARY_DIR}/ETNPExtras.cmake" @ONLY)
install(FILES "${CMAKE_BINARY_DIR}/ETNPExtras.cmake"
        DESTINATION lib/cmake/ETNPExtras)

# Provenance marker: records effective USDT state for package.sh -> BUILDINFO usdt=.
# Written to the prefix root (read at package time, NOT staged into the tarball —
# same treatment as .et_commit). Value fixed at configure time; path at install time.
install(CODE "file(WRITE \"\${CMAKE_INSTALL_PREFIX}/.etnp_usdt\" \"${ETNP_USDT_EXPECT_WORD}\\n\")")
