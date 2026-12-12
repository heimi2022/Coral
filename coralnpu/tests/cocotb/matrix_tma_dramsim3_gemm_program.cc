#include "sw/lib/gemm/coral_matrix_gemm_ddr.h"

#ifndef GEMM_K
#define GEMM_K 128
#endif

namespace {

constexpr bool kPadded = GEMM_K == 256;
constexpr coral_matrix_gemm_ddr_desc_t kGemm = {
    {0x20000000U, GEMM_K + (kPadded ? 64U : 0U)},
    {kPadded ? 0x20040000U : 0x20010000U, GEMM_K + (kPadded ? 128U : 0U)},
    {kPadded ? 0x20080000U : 0x20020000U, kPadded ? 576U : 512U},
    {kPadded ? 0x20084000U : 0x20024000U, kPadded ? 640U : 512U},
    {0x20100000U, kPadded ? 2112U : 2048U},
    512, 512, GEMM_K, 0x10000U, 1024U * 1024U,
};

}  // namespace

int main() {
  return coral_matrix_gemm_ddr(&kGemm);
}
