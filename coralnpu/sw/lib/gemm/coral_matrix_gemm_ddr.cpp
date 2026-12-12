#include "coral_matrix_gemm_ddr.h"

#include "coral_matrix.h"
#include "coral_tma.h"

namespace {

constexpr uintptr_t kMatrixDtcmBase = 0x00010000U;
constexpr uintptr_t kDtcmBlockBytes = 256U * 1024U;
constexpr unsigned kWorkspaceBytes = 4U * kDtcmBlockBytes;
constexpr uintptr_t kInputAOffset = 0;
constexpr uintptr_t kInputBOffset = 0x10000U;
constexpr uintptr_t kInputAScaleOffset = 0x20000U;
constexpr uintptr_t kInputBScaleOffset = 0x21000U;
constexpr size_t kHalf = 256;
constexpr unsigned kGroups = 16;

// Each issued command keeps its own descriptor until the final fence.
// Load the zeroed reserved fields with the ELF rather than clearing them in CRT.
coral_tma_descriptor_t tma_descriptors[8 + kGroups]
    __attribute__((section(".data.tma_descriptors"))) = {};

void set_descriptor(unsigned index, const coral_ddr_matrix_t &matrix,
                    uint32_t offset) {
  tma_descriptors[index].ddr_base_line = (matrix.address + offset) >> 6;
  tma_descriptors[index].ddr_stride_lines = matrix.stride_bytes >> 6;
}

uint32_t output_offset(const coral_matrix_gemm_ddr_desc_t &desc, unsigned group) {
  const unsigned quadrant = group / 4;
  const unsigned row = (group % 4) * 64;
  const unsigned m_half = quadrant / 2;
  const unsigned n_half = quadrant % 2;
  return (m_half * kHalf + row) * desc.c.stride_bytes +
      n_half * kHalf * sizeof(float);
}

void set_input_descriptors(const coral_matrix_gemm_ddr_desc_t &desc, unsigned half) {
  const unsigned index = half * 4;
  set_descriptor(index, desc.a, half * kHalf * desc.a.stride_bytes);
  set_descriptor(index + 1, desc.b_transposed,
                 half * kHalf * desc.b_transposed.stride_bytes);
  set_descriptor(index + 2, desc.a_scale, half * kHalf);
  set_descriptor(index + 3, desc.b_scale, half * kHalf);
}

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

template <unsigned K>
static inline void load_input_half(uintptr_t base, unsigned block) {
  const uintptr_t dtcm = base + block * kDtcmBlockBytes;
  const unsigned descriptor_base = block * 4;

  issue_tma(dtcm + kInputAOffset, K / 64, kHalf, K / 64, false, descriptor_base);
  issue_tma(dtcm + kInputBOffset, K / 64, kHalf, K / 64, false, descriptor_base + 1);
  issue_tma(dtcm + kInputAScaleOffset, 4, K / 32, 4, false, descriptor_base + 2);
  issue_tma(dtcm + kInputBScaleOffset, 4, K / 32, 4, false, descriptor_base + 3);
}

template <unsigned K>
static inline __attribute__((always_inline)) ComputeGroup compute_group(
    uintptr_t base, unsigned group) {
  const unsigned quadrant = group / 4;
  const unsigned row = (group % 4) * 64;
  const unsigned m_half = quadrant / 2;
  const unsigned n_half = quadrant % 2;
  const uintptr_t a_block = base + m_half * kDtcmBlockBytes;
  const uintptr_t b_block = base + n_half * kDtcmBlockBytes;
  const uintptr_t c_buffer = base + (2U + n_half) * kDtcmBlockBytes;
  const uintptr_t c = c_buffer + row * 256 * sizeof(float);
  ComputeGroup task;
  task.a = reinterpret_cast<const int8_t *>(a_block + kInputAOffset + row * K);
  task.b = reinterpret_cast<const int8_t *>(b_block + kInputBOffset);
  task.a_scale = reinterpret_cast<const uint8_t *>(a_block + kInputAScaleOffset + row);
  task.b_scale = reinterpret_cast<const uint8_t *>(b_block + kInputBScaleOffset);
  task.c = reinterpret_cast<float *>(c);
  const auto *descriptor = &tma_descriptors[8 + group];
  task.store_rs1 = static_cast<uint32_t>(c >> 6) |
      (static_cast<uint32_t>(reinterpret_cast<uintptr_t>(descriptor) >> 6) << 15);
  return task;
}

template <unsigned K, unsigned Reg>
static inline __attribute__((always_inline)) void load_a(
    const ComputeGroup &task, unsigned k_offset, unsigned scale_group) {
  coral_mlae8(Reg, task.a + k_offset, K);
  coral_mlate8(Reg, task.a_scale + scale_group * 256, 256);
}

template <unsigned K, unsigned Reg>
static inline __attribute__((always_inline)) void load_b(
    const ComputeGroup &task, unsigned column, unsigned k_offset,
    unsigned scale_group) {
  coral_mlbe8(Reg, task.b + column * K + k_offset, K);
  coral_mlbte8(Reg, task.b_scale + scale_group * 256 + column, 256);
}

template <unsigned Reg>
static inline __attribute__((always_inline)) void store_c(
    const ComputeGroup &task, unsigned column) {
  coral_msce32(Reg, task.c + column, 256 * sizeof(float));
}

template <unsigned K>
static inline __attribute__((always_inline)) void store_group(
    uintptr_t base, unsigned group) {
  // 每条 TMA 写回 64 行，每行 16 个 64B 块，共 64 KiB。
  constexpr uint32_t rs2 = 16U | (64U << 10) | (16U << 20);
  emit_tma(compute_group<K>(base, group).store_rs1, rs2, true);
}

template <unsigned K>
static void compute_and_store(const coral_matrix_gemm_ddr_desc_t &desc) {
  const uintptr_t base = desc.dtcm_address;
  const auto first = compute_group<K>(base, 0);
  coral_msettileki(64);
  coral_msettilemi(64);
  coral_msettileni(64);
  load_a<K, CORAL_A0>(first, 0, 0);
  load_b<K, CORAL_B1>(first, 0, 0, 0);
  coral_mzero(CORAL_C0);
  coral_mmacc_w_b(CORAL_C0, CORAL_B1, CORAL_A0);
  coral_mzero(CORAL_C1);
  coral_mzero(CORAL_C2);
  coral_mzero(CORAL_C3);

  // Keep both specializations small enough for the legacy 8 KiB ITCM.
#pragma GCC unroll 1
  for (unsigned group = 0; group < kGroups; ++group) {
    // 固定布局按组号生成地址，避免在矩阵指令之间读取标量任务表。
    const auto task = compute_group<K>(base, group);
    // A/B 共用四个物理槽；先完成前半 K，再把已释放的槽用于后半 K。
    load_b<K, CORAL_B2>(task, 64, 0, 0);
    coral_mmacc_w_b(CORAL_C1, CORAL_B2, CORAL_A0);
    load_b<K, CORAL_B1>(task, 192, 0, 0);
    coral_mmacc_w_b(CORAL_C3, CORAL_B1, CORAL_A0);
    load_b<K, CORAL_B3>(task, 128, 0, 0);
    coral_mmacc_w_b(CORAL_C2, CORAL_B3, CORAL_A0);
    load_a<K, CORAL_A2>(task, 64, 2);

    // Prepare the second input half only after the first four MATMULs are queued.
    if (group == 0) {
      set_input_descriptors(desc, 1);
      load_input_half<K>(base, 1);
    }

    // Prepare this slab's descriptor while MatrixCore works on it. The
    // corresponding TMA store is issued in the next group (or at the end).
    set_descriptor(8 + group, desc.c, output_offset(desc, group));

    // 在当前计算已发射后插入上一块写回，后面立即跟随矩阵命令。
    if (group != 0) store_group<K>(base, group - 1);

    // K=256 keeps the four accumulators live for two extra K tiles.
    if (K == 256) {
      load_b<K, CORAL_B3>(task, 0, 64, 2);
      coral_mmacc_w_b(CORAL_C0, CORAL_B3, CORAL_A2);
      load_b<K, CORAL_B0>(task, 64, 64, 2);
      coral_mmacc_w_b(CORAL_C1, CORAL_B0, CORAL_A2);
      load_b<K, CORAL_B1>(task, 128, 64, 2);
      coral_mmacc_w_b(CORAL_C2, CORAL_B1, CORAL_A2);
      load_b<K, CORAL_B3>(task, 192, 64, 2);
      coral_mmacc_w_b(CORAL_C3, CORAL_B3, CORAL_A2);
      load_a<K, CORAL_A0>(task, 128, 4);
      load_b<K, CORAL_B1>(task, 0, 128, 4);
      coral_mmacc_w_b(CORAL_C0, CORAL_B1, CORAL_A0);
      load_b<K, CORAL_B2>(task, 64, 128, 4);
      coral_mmacc_w_b(CORAL_C1, CORAL_B2, CORAL_A0);
      load_b<K, CORAL_B1>(task, 192, 128, 4);
      coral_mmacc_w_b(CORAL_C3, CORAL_B1, CORAL_A0);
      load_b<K, CORAL_B3>(task, 128, 128, 4);
      coral_mmacc_w_b(CORAL_C2, CORAL_B3, CORAL_A0);
      load_a<K, CORAL_A2>(task, 192, 6);
    }

    constexpr unsigned last_k = K - 64;
    constexpr unsigned last_scale_group = last_k / 32;

    // 每块最后一次累加后立即提交 Store/Zero，与另外三个 C 块的计算交叠。
    // Scoreboard 保证 Zero 等该块 Store 完成，下一组使用前不再重复清零。
    load_b<K, CORAL_B3>(task, 0, last_k, last_scale_group);
    coral_mmacc_w_b(CORAL_C0, CORAL_B3, CORAL_A2);
    store_c<CORAL_C0>(task, 0);
    if (group + 1 < kGroups) coral_mzero(CORAL_C0);
    load_b<K, CORAL_B0>(task, 64, last_k, last_scale_group);
    coral_mmacc_w_b(CORAL_C1, CORAL_B0, CORAL_A2);
    store_c<CORAL_C1>(task, 64);
    if (group + 1 < kGroups) coral_mzero(CORAL_C1);
    load_b<K, CORAL_B1>(task, 128, last_k, last_scale_group);
    coral_mmacc_w_b(CORAL_C2, CORAL_B1, CORAL_A2);
    store_c<CORAL_C2>(task, 128);
    if (group + 1 < kGroups) coral_mzero(CORAL_C2);
    load_b<K, CORAL_B3>(task, 192, last_k, last_scale_group);
    coral_mmacc_w_b(CORAL_C3, CORAL_B3, CORAL_A2);
    store_c<CORAL_C3>(task, 192);
    if (group + 1 < kGroups) coral_mzero(CORAL_C3);

    if (group + 1 < kGroups) {
      const auto next = compute_group<K>(base, group + 1);
      load_a<K, CORAL_A0>(next, 0, 0);
      load_b<K, CORAL_B1>(next, 0, 0, 0);
      coral_mmacc_w_b(CORAL_C0, CORAL_B1, CORAL_A0);
    }
  }
  store_group<K>(base, kGroups - 1);
}

bool valid_matrix(const coral_ddr_matrix_t &matrix, unsigned rows, unsigned bytes) {
  return ((matrix.address | matrix.stride_bytes) & 63U) == 0 &&
      matrix.stride_bytes >= bytes &&
      uint64_t(matrix.address) + uint64_t(rows - 1) * matrix.stride_bytes + bytes
          <= (uint64_t{1} << 32);
}

template <unsigned K>
void run_resident(const coral_matrix_gemm_ddr_desc_t &desc) {
  set_input_descriptors(desc, 0);
  load_input_half<K>(desc.dtcm_address, 0);
  compute_and_store<K>(desc);
}

}  // namespace

int coral_matrix_gemm_ddr(const coral_matrix_gemm_ddr_desc_t *desc) {
  if (desc == nullptr || !desc->m || !desc->n || !desc->k) {
    return CORAL_GEMM_DDR_BAD_ARGUMENT;
  }
  if (desc->m != 512 || desc->n != 512 || (desc->k != 128 && desc->k != 256)) {
    return CORAL_GEMM_DDR_UNSUPPORTED_SHAPE;
  }
  if (desc->dtcm_address != kMatrixDtcmBase || desc->dtcm_bytes < kWorkspaceBytes) {
    return CORAL_GEMM_DDR_BAD_WORKSPACE;
  }
  if (!valid_matrix(desc->a, desc->m, desc->k) ||
      !valid_matrix(desc->b_transposed, desc->n, desc->k) ||
      !valid_matrix(desc->a_scale, desc->k / 32, desc->m) ||
      !valid_matrix(desc->b_scale, desc->k / 32, desc->n) ||
      !valid_matrix(desc->c, desc->m, desc->n * sizeof(float))) {
    return CORAL_GEMM_DDR_BAD_ARGUMENT;
  }

  if (desc->k == 128) {
    run_resident<128>(*desc);
  } else {
    run_resident<256>(*desc);
  }
  // CoreAxi's fence.i dispatch interlock waits for MatrixCore and TMA to drain.
  __asm__ volatile("fence.i" ::: "memory");
  return CORAL_GEMM_DDR_OK;
}
