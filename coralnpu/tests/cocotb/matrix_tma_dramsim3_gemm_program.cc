#include "sw/lib/gemm/coral_matrix_gemm_ddr.h"

#ifndef GEMM_K
#define GEMM_K 128
#endif

namespace {

constexpr bool kPadded = GEMM_K >= 256;
constexpr bool kSplitK = GEMM_K == 512;
constexpr bool kFourSlices = GEMM_K == 1024;
constexpr bool kEightSlices = GEMM_K == 2048;
constexpr bool kLongStream = GEMM_K > 1024 && GEMM_K != 2048;
constexpr coral_matrix_gemm_ddr_desc_t kGemm = {
    {0x20000000U, GEMM_K + (kPadded ? 64U : 0U)},
    {kLongStream ? 0x20500000U : kEightSlices ? 0x20110000U : kFourSlices ? 0x20090000U :
         (kSplitK ? 0x20060000U : (kPadded ? 0x20040000U : 0x20010000U)),
     GEMM_K + (kPadded ? 128U : 0U)},
    {kLongStream ? 0x20a00000U : kEightSlices ? 0x20230000U : kFourSlices ? 0x20120000U :
         (kSplitK ? 0x200c0000U : (kPadded ? 0x20080000U : 0x20020000U)),
     kPadded ? 576U : 512U},
    {kLongStream ? 0x20a40000U : kEightSlices ? 0x20240000U : kFourSlices ? 0x20128000U :
         (kSplitK ? 0x200c4000U : (kPadded ? 0x20084000U : 0x20024000U)),
     kPadded ? 640U : 512U},
    {kLongStream ? 0x20b00000U : kEightSlices ? 0x20300000U :
         kFourSlices ? 0x20200000U : 0x20100000U,
     kPadded ? 2112U : 2048U},
    512, 512, GEMM_K, 0x10000U, 1024U * 1024U,
};

}  // namespace

int main() {
  return coral_matrix_gemm_ddr(&kGemm);
}
