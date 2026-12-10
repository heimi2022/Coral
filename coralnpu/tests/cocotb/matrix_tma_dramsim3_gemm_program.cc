#include "include/coral_matrix_gemm.h"
#include "include/coral_tma.h"

#include <stdint.h>

namespace {

constexpr uintptr_t kDdrA = 0x20000000U;
constexpr uintptr_t kDdrB = 0x20010000U;
constexpr uintptr_t kDdrAScale = 0x20020000U;
constexpr uintptr_t kDdrBScale = 0x20024000U;
constexpr uintptr_t kDdrC = 0x20100000U;

constexpr uintptr_t kDtcmBase = 0x00010000U;
constexpr uintptr_t kDtcmBlockBytes = 256U * 1024U;
constexpr uintptr_t kInputAOffset = 0;
constexpr uintptr_t kInputBOffset = 0x10000U;
constexpr uintptr_t kInputAScaleOffset = 0x20000U;
constexpr uintptr_t kInputBScaleOffset = 0x21000U;
constexpr uintptr_t kCBuffer0 = kDtcmBase + 2U * kDtcmBlockBytes;
constexpr uintptr_t kCBuffer1 = kDtcmBase + 3U * kDtcmBlockBytes;

constexpr size_t kHalf = 256;
constexpr size_t kK = 128;
constexpr unsigned kGroups = 16;

constexpr coral_tma_descriptor_t make_descriptor(uintptr_t ddr_base,
                                                  uint32_t ddr_stride_lines) {
  return {static_cast<uint32_t>(ddr_base >> 6), ddr_stride_lines, {}};
}

constexpr coral_tma_descriptor_t make_output_descriptor(unsigned group) {
  const unsigned quadrant = group / 4;
  const unsigned row = (group % 4) * 64;
  const unsigned m_half = quadrant / 2;
  const unsigned n_half = quadrant % 2;
  const uintptr_t ddr_base = kDdrC +
      ((m_half * kHalf + row) * 512 + n_half * kHalf) * sizeof(float);
  return make_descriptor(ddr_base, 32);
}

// DDR 布局固定在本性能用例中，静态生成描述符，避免启动时逐项写 DTCM。
coral_tma_descriptor_t tma_descriptors[8 + kGroups] __attribute__((aligned(64))) = {
    make_descriptor(kDdrA, 2),
    make_descriptor(kDdrB, 2),
    make_descriptor(kDdrAScale, 8),
    make_descriptor(kDdrBScale, 8),
    make_descriptor(kDdrA + kHalf * kK, 2),
    make_descriptor(kDdrB + kHalf * kK, 2),
    make_descriptor(kDdrAScale + kHalf, 8),
    make_descriptor(kDdrBScale + kHalf, 8),
    make_output_descriptor(0), make_output_descriptor(1),
    make_output_descriptor(2), make_output_descriptor(3),
    make_output_descriptor(4), make_output_descriptor(5),
    make_output_descriptor(6), make_output_descriptor(7),
    make_output_descriptor(8), make_output_descriptor(9),
    make_output_descriptor(10), make_output_descriptor(11),
    make_output_descriptor(12), make_output_descriptor(13),
    make_output_descriptor(14), make_output_descriptor(15),
};

struct ComputeGroup {
  const int8_t *a;
  const int8_t *b;
  const uint8_t *a_scale;
  const uint8_t *b_scale;
  float *c;
  uint32_t store_rs1;
};

static inline __attribute__((always_inline)) void emit_tma(
    uint32_t rs1, uint32_t rs2, bool store) {
  if (store) {
    __asm__ volatile("mv a0, %0\n\tmv a1, %1\n\t.word 0x00b5008b"
                     : : "r"(rs1), "r"(rs2) : "a0", "a1", "memory");
  } else {
    __asm__ volatile("mv a0, %0\n\tmv a1, %1\n\t.word 0x00b5000b"
                     : : "r"(rs1), "r"(rs2) : "a0", "a1", "memory");
  }
}

static inline void issue_tma(uintptr_t dtcm_base, unsigned dtcm_stride_lines,
                             unsigned rows, unsigned row_blocks, bool store,
                             unsigned descriptor_index) {
  const coral_tma_descriptor_t *descriptor = &tma_descriptors[descriptor_index];
  const uint32_t rs1 = static_cast<uint32_t>((dtcm_base >> 6) & 0x7fffU) |
      (static_cast<uint32_t>(reinterpret_cast<uintptr_t>(descriptor) >> 6) << 15);
  const uint32_t rs2 = (dtcm_stride_lines & 0x3ffU) |
      ((rows & 0x3ffU) << 10) | ((row_blocks & 0xffU) << 20);

  emit_tma(rs1, rs2, store);
}

static inline void load_input_half(unsigned block, unsigned descriptor_base) {
  const uintptr_t dtcm = kDtcmBase + block * kDtcmBlockBytes;

  issue_tma(dtcm + kInputAOffset, 2, kHalf, 2, false, descriptor_base + 0);
  issue_tma(dtcm + kInputBOffset, 2, kHalf, 2, false, descriptor_base + 1);
  issue_tma(dtcm + kInputAScaleOffset, 4, 4, 4, false, descriptor_base + 2);
  issue_tma(dtcm + kInputBScaleOffset, 4, 4, 4, false, descriptor_base + 3);
}

static inline __attribute__((always_inline)) ComputeGroup compute_group(unsigned group) {
  const unsigned quadrant = group / 4;
  const unsigned row = (group % 4) * 64;
  const unsigned m_half = quadrant / 2;
  const unsigned n_half = quadrant % 2;
  const uintptr_t a_block = kDtcmBase + m_half * kDtcmBlockBytes;
  const uintptr_t b_block = kDtcmBase + n_half * kDtcmBlockBytes;
  const uintptr_t c_buffer = n_half ? kCBuffer1 : kCBuffer0;
  const uintptr_t c = c_buffer + row * 256 * sizeof(float);
  ComputeGroup task;
  task.a = reinterpret_cast<const int8_t *>(a_block + kInputAOffset + row * kK);
  task.b = reinterpret_cast<const int8_t *>(b_block + kInputBOffset);
  task.a_scale = reinterpret_cast<const uint8_t *>(a_block + kInputAScaleOffset + row);
  task.b_scale = reinterpret_cast<const uint8_t *>(b_block + kInputBScaleOffset);
  task.c = reinterpret_cast<float *>(c);
  const auto *descriptor = &tma_descriptors[8 + group];
  task.store_rs1 = static_cast<uint32_t>(c >> 6) |
      (static_cast<uint32_t>(reinterpret_cast<uintptr_t>(descriptor) >> 6) << 15);
  return task;
}

template <unsigned Reg>
static inline __attribute__((always_inline)) void load_a(
    const ComputeGroup &task, unsigned k_offset, unsigned scale_group) {
  coral_mlae8(Reg, task.a + k_offset, 128);
  coral_mlate8(Reg, task.a_scale + scale_group * 256, 256);
}

template <unsigned Reg>
static inline __attribute__((always_inline)) void load_b(
    const ComputeGroup &task, unsigned column, unsigned k_offset,
    unsigned scale_group) {
  coral_mlbe8(Reg, task.b + column * 128 + k_offset, 128);
  coral_mlbte8(Reg, task.b_scale + scale_group * 256 + column, 256);
}

template <unsigned Reg>
static inline __attribute__((always_inline)) void store_c(
    const ComputeGroup &task, unsigned column) {
  coral_msce32(Reg, task.c + column, 256 * sizeof(float));
}

static inline __attribute__((always_inline)) void store_group(unsigned group) {
  // 每条 TMA 写回 64 行，每行 16 个 64B 块，共 64 KiB。
  constexpr uint32_t rs2 = 16U | (64U << 10) | (16U << 20);
  emit_tma(compute_group(group).store_rs1, rs2, true);
}

static void compute_and_store() {
  coral_msettileki(64);
  coral_msettilemi(64);
  coral_msettileni(64);
  load_a<CORAL_A0>(compute_group(0), 0, 0);
  load_b<CORAL_B1>(compute_group(0), 0, 0, 0);
  coral_mzero(CORAL_C0);
  coral_mmacc_w_b(CORAL_C0, CORAL_B1, CORAL_A0);

  // 每次展开八组，化简行偏移计算，同时限制 ITCM 中的代码体积。
#pragma GCC unroll 8
  for (unsigned group = 0; group < kGroups; ++group) {
    // 固定布局按组号生成地址，避免在矩阵指令之间读取标量任务表。
    const auto task = compute_group(group);
    // 沿用原来的四 C Reg 调度：偶数 K 用 A0/B1,B2,B3,B1。
    // 当前组 C0 已在上一组尾部提前发射，避免函数边界重新启动流水。
    load_b<CORAL_B2>(task, 64, 0, 0);
    coral_mzero(CORAL_C1);
    coral_mmacc_w_b(CORAL_C1, CORAL_B2, CORAL_A0);
    load_b<CORAL_B3>(task, 128, 0, 0);
    coral_mzero(CORAL_C2);
    coral_mmacc_w_b(CORAL_C2, CORAL_B3, CORAL_A0);
    load_b<CORAL_B1>(task, 192, 0, 0);
    coral_mzero(CORAL_C3);
    coral_mmacc_w_b(CORAL_C3, CORAL_B1, CORAL_A0);
    load_a<CORAL_A2>(task, 64, 2);

    // 首组已有四条计算排队，此时提交预取，尽早在输出写回前搬完输入。
    if (group == 0) load_input_half(1, 4);

    // 在当前计算已发射后插入上一块写回，后面立即跟随矩阵命令。
    if (group != 0) store_group(group - 1);

    // 奇数 K 用 A2/B3,B0,B1,B3；下一条计算先于前一块 C 的写出。
    load_b<CORAL_B3>(task, 0, 64, 2);
    coral_mmacc_w_b(CORAL_C0, CORAL_B3, CORAL_A2);
    load_b<CORAL_B0>(task, 64, 64, 2);
    coral_mmacc_w_b(CORAL_C1, CORAL_B0, CORAL_A2);
    store_c<CORAL_C0>(task, 0);
    load_b<CORAL_B1>(task, 128, 64, 2);
    coral_mmacc_w_b(CORAL_C2, CORAL_B1, CORAL_A2);
    store_c<CORAL_C1>(task, 64);
    load_b<CORAL_B3>(task, 192, 64, 2);
    coral_mmacc_w_b(CORAL_C3, CORAL_B3, CORAL_A2);
    if (group + 1 < kGroups) {
      const auto next = compute_group(group + 1);
      load_a<CORAL_A0>(next, 0, 0);
      load_b<CORAL_B1>(next, 0, 0, 0);
      coral_mzero(CORAL_C0);
      coral_mmacc_w_b(CORAL_C0, CORAL_B1, CORAL_A0);
    }
    store_c<CORAL_C2>(task, 128);
    store_c<CORAL_C3>(task, 192);
  }
  store_group(kGroups - 1);
}

}  // namespace

int main(void) {
  load_input_half(0, 0);
  compute_and_store();
  return 0;
}
