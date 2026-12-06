// etnp::lstm.out must see weights updated in place after a training step.
//
// The forward op caches XNNPACK-packed weights by pointer and validates them with a fingerprint
// that samples only a few elements. A training step updates weights in place, so an update that
// misses every sampled element is invisible to the fingerprint; lstm_backward.out drops the cached
// packing to cover it. Each case runs forward + backward, changes ONE unsampled element, and
// compares the next forward with the same values at a fresh address. Torch-free, through the
// operator registry.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <vector>

#include <executorch/extension/tensor/tensor_ptr.h>
#include <executorch/runtime/core/evalue.h>
#include <executorch/runtime/core/memory_allocator.h>
#include <executorch/runtime/core/span.h>
#include <executorch/runtime/kernel/kernel_runtime_context.h>
#include <executorch/runtime/kernel/operator_registry.h>
#include <executorch/runtime/platform/runtime.h>

using executorch::extension::make_tensor_ptr;
using executorch::runtime::EValue;
using executorch::runtime::KernelRuntimeContext;
using executorch::runtime::MemoryAllocator;
using executorch::runtime::OpFunction;
using executorch::runtime::Span;

namespace {
constexpr int T = 2, B = 1, I = 4, H = 4, G = 4 * H;

// [0] w_ih [G,I], [1] w_hh [G,H], [2] b_ih [G], [3] b_hh [G].
struct Weights {
  std::vector<float> p[4];
};

std::vector<float> ramp(int n, float scale) {
  std::vector<float> v(static_cast<size_t>(n));
  for (int i = 0; i < n; ++i) {
    v[static_cast<size_t>(i)] = scale * static_cast<float>(i % 7 - 3);
  }
  return v;
}

bool call(const char* op, std::vector<EValue>& ev) {
  auto fn = executorch::runtime::get_op_function_from_registry(op, {});
  if (!fn.ok()) {
    std::fprintf(stderr, "FAIL: %s not registered\n", op);
    return false;
  }
  std::vector<EValue*> args;
  for (EValue& e : ev) {
    args.push_back(&e);
  }
  std::vector<uint8_t> temp(1024 * 1024);
  MemoryAllocator alloc(static_cast<uint32_t>(temp.size()), temp.data());
  KernelRuntimeContext ctx(/*event_tracer=*/nullptr, &alloc);
  (*fn)(ctx, Span<EValue*>(args.data(), args.size()));
  if (ctx.failure_state() != executorch::runtime::Error::Ok) {
    std::fprintf(stderr, "FAIL: %s rejected the call\n", op);
    return false;
  }
  return true;
}

bool forward(Weights& w, bool bias, std::vector<float>& out) {
  auto in = ramp(T * B * I, 0.3f);
  std::vector<float> h0(B * H, 0.1f), c0(B * H, 0.2f), hn(B * H), cn(B * H);
  out.assign(T * B * H, 0.0f);
  auto t_in = make_tensor_ptr({T, B, I}, in.data());
  auto t_h0 = make_tensor_ptr({B, H}, h0.data());
  auto t_c0 = make_tensor_ptr({B, H}, c0.data());
  auto t_wih = make_tensor_ptr({G, I}, w.p[0].data());
  auto t_whh = make_tensor_ptr({G, H}, w.p[1].data());
  auto t_bih = make_tensor_ptr({G}, w.p[2].data());
  auto t_bhh = make_tensor_ptr({G}, w.p[3].data());
  auto t_out = make_tensor_ptr({T, B, H}, out.data());
  auto t_hn = make_tensor_ptr({B, H}, hn.data());
  auto t_cn = make_tensor_ptr({B, H}, cn.data());
  std::vector<EValue> ev = {
      EValue(*t_in), EValue(*t_h0), EValue(*t_c0), EValue(*t_wih), EValue(*t_whh),
      bias ? EValue(*t_bih) : EValue(), bias ? EValue(*t_bhh) : EValue(),
      EValue(*t_out), EValue(*t_hn), EValue(*t_cn)};
  return call("etnp::lstm.out", ev);
}

bool backward(Weights& w, bool bias) {
  auto in = ramp(T * B * I, 0.3f);
  std::vector<float> h0(B * H, 0.1f), c0(B * H, 0.2f), go(T * B * H, 1.0f);
  std::vector<float> gin(T * B * I), gh0(B * H), gc0(B * H), gwih(G * I), gwhh(G * H),
      gbih(G), gbhh(G);
  auto t_go = make_tensor_ptr({T, B, H}, go.data());
  auto t_in = make_tensor_ptr({T, B, I}, in.data());
  auto t_h0 = make_tensor_ptr({B, H}, h0.data());
  auto t_c0 = make_tensor_ptr({B, H}, c0.data());
  auto t_wih = make_tensor_ptr({G, I}, w.p[0].data());
  auto t_whh = make_tensor_ptr({G, H}, w.p[1].data());
  auto t_bih = make_tensor_ptr({G}, w.p[2].data());
  auto t_bhh = make_tensor_ptr({G}, w.p[3].data());
  auto t_gin = make_tensor_ptr({T, B, I}, gin.data());
  auto t_gh0 = make_tensor_ptr({B, H}, gh0.data());
  auto t_gc0 = make_tensor_ptr({B, H}, gc0.data());
  auto t_gwih = make_tensor_ptr({G, I}, gwih.data());
  auto t_gwhh = make_tensor_ptr({G, H}, gwhh.data());
  auto t_gbih = make_tensor_ptr({G}, gbih.data());
  auto t_gbhh = make_tensor_ptr({G}, gbhh.data());
  std::vector<EValue> ev = {
      EValue(*t_go), EValue(), EValue(), EValue(*t_in), EValue(*t_h0), EValue(*t_c0),
      EValue(*t_wih), EValue(*t_whh),
      bias ? EValue(*t_bih) : EValue(), bias ? EValue(*t_bhh) : EValue(),
      EValue(*t_gin), EValue(*t_gh0), EValue(*t_gc0), EValue(*t_gwih), EValue(*t_gwhh),
      EValue(*t_gbih), EValue(*t_gbhh)};
  return call("etnp::lstm_backward.out", ev);
}

float max_diff(const std::vector<float>& a, const std::vector<float>& b) {
  float m = 0.0f;
  for (size_t i = 0; i < a.size(); ++i) {
    m = std::fmax(m, std::fabs(a[i] - b[i]));
  }
  return m;
}
}  // namespace

int main() {
  executorch::runtime::runtime_init();
  struct Case {
    const char* name;
    int param;
    size_t idx;  // not sampled: weights sample the first and last 8, biases the first 4
    bool bias;
  };
  const Case cases[] = {{"w_ih", 0, G * I / 2, true},     {"w_hh", 1, G * H / 2, true},
                        {"b_ih", 2, G / 2, true},         {"b_hh", 3, G / 2, true},
                        {"w_ih/no-bias", 0, G * I / 2, false},
                        {"w_hh/no-bias", 1, G * H / 2, false}};
  // Every weight set stays alive until exit. A freed one could hand its address to a later
  // "fresh" copy, which would then hit the cache entry left behind by the freed set.
  std::deque<Weights> sets;
  int failures = 0;
  for (const Case& c : cases) {
    sets.push_back(Weights{{ramp(G * I, 0.11f), ramp(G * H, 0.07f), ramp(G, 0.05f), ramp(G, 0.03f)}});
    Weights& live = sets.back();
    std::vector<float> before, after, want;
    if (!forward(live, c.bias, before) || !backward(live, c.bias)) {
      return 1;
    }
    live.p[c.param][c.idx] += 5.0f;  // in-place update; the pointer does not change
    sets.push_back(live);
    if (!forward(live, c.bias, after) || !forward(sets.back(), c.bias, want)) {
      return 1;
    }
    if (max_diff(before, want) < 1e-3f) {
      std::fprintf(stderr, "FAIL: case=%s the update does not change the output\n", c.name);
      ++failures;
    }
    if (max_diff(after, want) > 1e-6f) {
      std::fprintf(stderr, "FAIL: case=%s forward used stale packed weights (max diff %g)\n",
                   c.name, max_diff(after, want));
      ++failures;
    }
  }
  if (failures == 0) {
    std::printf("OK: etnp::lstm.out sees in-place weight updates after lstm_backward\n");
  }
  return failures == 0 ? 0 : 1;
}
