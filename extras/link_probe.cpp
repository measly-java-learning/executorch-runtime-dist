// Registration probe. Linked with every extras archive whole-archived, it exits nonzero unless each
// op named on the command line is in the ExecuTorch registry. The nm-guard inspects the same binary
// without running it. Linked without whole-archive (etnp_extras_neg_probe) it must fail.
#include <cstdio>

#include <executorch/runtime/kernel/operator_registry.h>
#include <executorch/runtime/platform/runtime.h>

int main(int argc, char** argv) {
  executorch::runtime::runtime_init();
  if (argc < 2) {
    std::fprintf(stderr, "usage: link_probe <op-name>...\n");
    return 2;
  }
  int missing = 0;
  for (int i = 1; i < argc; ++i) {
    if (!executorch::runtime::registry_has_op_function(argv[i])) {
      std::fprintf(stderr,
                   "FAIL: %s is not registered: its registrar was dropped at link, so a model "
                   "using it would fail to load\n",
                   argv[i]);
      ++missing;
    }
  }
  if (missing == 0) {
    std::printf("OK: all %d extras ops are registered\n", argc - 1);
  }
  return missing == 0 ? 0 : 1;
}
