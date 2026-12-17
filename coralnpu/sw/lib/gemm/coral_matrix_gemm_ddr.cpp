#include "coral_matrix_gemm_ddr.h"

#include "coral_matrix.h"
#include "coral_tma.h"

namespace {

constexpr uintptr_t kDtcmBlockBytes = 256U * 1024U;
constexpr uintptr_t kInputAOffset = 0;
constexpr uintptr_t kInputBOffset = 0x10000U;
constexpr uintptr_t kInputAScaleOffset = 0x20000U;
constexpr uintptr_t kInputBScaleOffset = 0x21000U;
constexpr size_t kHalf = 256;
constexpr unsigned kGroups = 16;
constexpr unsigned kKSlice = 256;
constexpr unsigned kTransitionDescriptorBase = 8 + kGroups;
constexpr unsigned kK1024ExtraInputBase = kTransitionDescriptorBase + 12;
constexpr unsigned kK1024TransitionBase = kK1024ExtraInputBase + 8;
constexpr uintptr_t kScaleSliceBytes = kHalf * (kKSlice / 32);
constexpr uintptr_t kK1024ScaleOffset = kDtcmBlockBytes - 4 * kScaleSliceBytes;
constexpr unsigned kK2048 = 2048;
constexpr unsigned kK2048Slices = kK2048 / kKSlice;
constexpr unsigned kSlabRows = 64;
constexpr unsigned kK2048InputDesc = 8 + kGroups;
constexpr unsigned kMaxStreamedK = 8192;
constexpr unsigned kMaxStreamedSlices = kMaxStreamedK / kKSlice;
constexpr unsigned kStreamedARows = 2 * kHalf / kSlabRows;
constexpr unsigned kStreamedADesc = kK2048InputDesc;
constexpr unsigned kStreamedBDesc = kStreamedADesc + 2 * kStreamedARows * kMaxStreamedSlices;
static_assert(kInputAOffset + kSlabRows * kKSlice <= kInputBOffset);
static_assert(kInputBOffset + kHalf * kKSlice <= kInputAScaleOffset);
static_assert(kInputAScaleOffset + kSlabRows * (kKSlice / 32) <= kInputBScaleOffset);
static_assert(kInputBScaleOffset + kScaleSliceBytes <= kDtcmBlockBytes);

// Descriptors are never overwritten after issue until the final fence.
// Load the zeroed reserved fields with the ELF rather than clearing them in CRT.
coral_tma_descriptor_t tma_descriptors[kStreamedBDesc + 4 * kMaxStreamedSlices]
    __attribute__((section(".data.tma_descriptors"))) = {};

void set_descriptor(unsigned index, const coral_ddr_matrix_t &matrix,
                    uint32_t offset) {
  tma_descriptors[index].ddr_base_line = (matrix.address + offset) >> 6;
  tma_descriptors[index].ddr_stride_lines = matrix.stride_bytes >> 6;
}

template <unsigned K = 0>
uint32_t output_offset(const coral_matrix_gemm_ddr_desc_t &desc, unsigned group) {
  const unsigned quadrant = group / 4;
  const unsigned row = (group % 4) * 64;
  const unsigned m_half = quadrant / 2;
  const unsigned n_half = (K >= 512 ? quadrant ^ m_half : quadrant) % 2;
  return (m_half * kHalf + row) * desc.c.stride_bytes +
      n_half * kHalf * sizeof(float);
}

template <bool IncludeA = true>
void set_input_descriptors(const coral_matrix_gemm_ddr_desc_t &desc, unsigned half) {
  const unsigned index = half * 4;
  if (IncludeA) {
    set_descriptor(index, desc.a, half * kHalf * desc.a.stride_bytes);
  }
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

template <unsigned K>
static inline uintptr_t split_data_base(uintptr_t base, unsigned slice) {
  if constexpr (K == 1024) {
    return base + (slice % 2) * kDtcmBlockBytes + (slice / 2) * 0x20000U;
  }
  return base + slice * kDtcmBlockBytes;
}

template <unsigned K>
static inline uintptr_t split_scale_base(uintptr_t base, unsigned slice) {
  if constexpr (K == 1024) {
    return base + (2 + slice % 2) * kDtcmBlockBytes +
        kK1024ScaleOffset + (slice / 2) * 2 * kScaleSliceBytes;
  }
  return split_data_base<K>(base, slice) + kInputAScaleOffset;
}

template <unsigned K>
constexpr uintptr_t split_b_scale_offset() {
  return K == 1024 ? kScaleSliceBytes : kInputBScaleOffset - kInputAScaleOffset;
}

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

template <unsigned K, bool IncludeA = true>
static inline void load_input_half(uintptr_t base, unsigned block) {
  const uintptr_t dtcm = base + block * kDtcmBlockBytes;
  const unsigned descriptor_base = block * 4;

  if (IncludeA) {
    issue_tma(dtcm + kInputAOffset, K / 64, kHalf, K / 64, false, descriptor_base);
  }
  issue_tma(dtcm + kInputBOffset, K / 64, kHalf, K / 64, false, descriptor_base + 1);
  issue_tma(dtcm + kInputAScaleOffset, 4, K / 32, 4, false, descriptor_base + 2);
  issue_tma(dtcm + kInputBScaleOffset, 4, K / 32, 4, false, descriptor_base + 3);
}

template <unsigned K>
static inline __attribute__((always_inline)) ComputeGroup compute_group(
    uintptr_t base, unsigned group, unsigned k_block = 0) {
  const unsigned quadrant = group / 4;
  const unsigned row = (group % 4) * 64;
  const unsigned m_half = quadrant / 2;
  const unsigned n_half = quadrant % 2;
  const uintptr_t a_block = K >= 512 ? split_data_base<K>(base, k_block) :
      base + m_half * kDtcmBlockBytes;
  const uintptr_t b_block = K >= 512 ? a_block : base + n_half * kDtcmBlockBytes;
  // K=1024 uses one C slot per bank; the other alternating layouts use four.
  const unsigned c_bank = K != 256 ? group % 2 : n_half;
  const unsigned c_slot = K == 1024 ? 0 :
      (K != 256 ? (group / 2) % 4 : group % 4);
  const uintptr_t c = base + (2U + c_bank) * kDtcmBlockBytes +
      c_slot * (64U * kHalf * sizeof(float));
  ComputeGroup task;
  task.a = reinterpret_cast<const int8_t *>(
      a_block + kInputAOffset + row * (K >= 512 ? kKSlice : K));
  task.b = reinterpret_cast<const int8_t *>(b_block + kInputBOffset);
  task.a_scale = reinterpret_cast<const uint8_t *>((K >= 512 ?
      split_scale_base<K>(base, k_block) : a_block + kInputAScaleOffset) + row);
  task.b_scale = reinterpret_cast<const uint8_t *>(K >= 512 ?
      split_scale_base<K>(base, k_block) + split_b_scale_offset<K>() :
      b_block + kInputBScaleOffset);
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

template <unsigned Reg, unsigned Stride, unsigned ScaleStride>
static inline __attribute__((always_inline)) void load_split_a(
    const ComputeGroup &task, unsigned k, unsigned scale) {
  coral_mlae8(Reg, task.a + k, Stride);
  coral_mlate8(Reg, task.a_scale + scale * ScaleStride, ScaleStride);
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

    if (K != 128) {
      set_descriptor(8 + group, desc.c, output_offset(desc, group));
    }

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

    if (K == 128) {
      // Queue the stores and next MATMUL before preparing this slab's writeback.
      // Its TMA store uses this descriptor in the next iteration or after the loop.
      set_descriptor(8 + group, desc.c, output_offset(desc, group));
    }
  }
  store_group<K>(base, kGroups - 1);
}

template <unsigned K>
void run_resident(const coral_matrix_gemm_ddr_desc_t &desc) {
  const uintptr_t base = desc.dtcm_address;
  if (K == 128) {
    // Let the first A transfer run while the CPU prepares B and scale descriptors.
    set_descriptor(0, desc.a, 0);
    issue_tma(base + kInputAOffset, K / 64, kHalf, K / 64, false, 0);
    set_input_descriptors<false>(desc, 0);
    load_input_half<K, false>(base, 0);
  } else {
    set_input_descriptors(desc, 0);
    load_input_half<K>(base, 0);
  }
  compute_and_store<K>(desc);
}

template <unsigned K>
void load_split_operand(const coral_matrix_gemm_ddr_desc_t &desc, bool is_a,
                        unsigned half, unsigned k_block, unsigned index) {
  const auto &matrix = is_a ? desc.a : desc.b_transposed;
  const auto &scale = is_a ? desc.a_scale : desc.b_scale;
  const uintptr_t dtcm = split_data_base<K>(desc.dtcm_address, k_block);
  const uintptr_t scale_dtcm = split_scale_base<K>(desc.dtcm_address, k_block);
  set_descriptor(index, matrix, half * kHalf * matrix.stride_bytes + k_block * kKSlice);
  issue_tma(dtcm + (is_a ? kInputAOffset : kInputBOffset),
            kKSlice / 64, kHalf, kKSlice / 64, false, index);
  set_descriptor(index + 1, scale,
                 k_block * (kKSlice / 32) * scale.stride_bytes + half * kHalf);
  issue_tma(scale_dtcm + (is_a ? 0 : split_b_scale_offset<K>()),
            4, kKSlice / 32, 4, false, index + 1);
}

template <unsigned K>
void prefetch_split_next(const coral_matrix_gemm_ddr_desc_t &desc,
                         unsigned quadrant, unsigned k_block) {
  // TL -> TR replaces B; TR -> BR replaces A; BR -> BL replaces B.
  const bool is_a = quadrant == 1;
  const unsigned half = quadrant != 2;
  constexpr unsigned slices = K / kKSlice;
  constexpr unsigned descriptor_base = K == 1024 ?
      kK1024TransitionBase : kTransitionDescriptorBase;
  const unsigned index = descriptor_base + 2 * slices * quadrant + 2 * k_block;
  load_split_operand<K>(desc, is_a, half, k_block, index);
}

template <bool Even, bool ClearC = false, unsigned AStride = kKSlice,
          unsigned AScaleStride = kHalf>
static inline __attribute__((always_inline)) void accumulate_split_tile(
    const ComputeGroup &task, unsigned k) {
  static_assert(Even || !ClearC, "Only the first tile clears C");
  const unsigned scale = k / 32;
  if (Even) {
    load_split_a<CORAL_A0, AStride, AScaleStride>(task, k, scale);
    load_b<kKSlice, CORAL_B1>(task, 0, k, scale);
    if constexpr (ClearC) coral_mzero(CORAL_C0);
    coral_mmacc_w_b(CORAL_C0, CORAL_B1, CORAL_A0);
    load_b<kKSlice, CORAL_B2>(task, 64, k, scale);
    if constexpr (ClearC) coral_mzero(CORAL_C1);
    coral_mmacc_w_b(CORAL_C1, CORAL_B2, CORAL_A0);
    load_b<kKSlice, CORAL_B1>(task, 192, k, scale);
    if constexpr (ClearC) coral_mzero(CORAL_C3);
    coral_mmacc_w_b(CORAL_C3, CORAL_B1, CORAL_A0);
    load_b<kKSlice, CORAL_B3>(task, 128, k, scale);
    if constexpr (ClearC) coral_mzero(CORAL_C2);
    coral_mmacc_w_b(CORAL_C2, CORAL_B3, CORAL_A0);
  } else {
    load_split_a<CORAL_A2, AStride, AScaleStride>(task, k, scale);
    load_b<kKSlice, CORAL_B3>(task, 0, k, scale);
    coral_mmacc_w_b(CORAL_C0, CORAL_B3, CORAL_A2);
    load_b<kKSlice, CORAL_B0>(task, 64, k, scale);
    coral_mmacc_w_b(CORAL_C1, CORAL_B0, CORAL_A2);
    load_b<kKSlice, CORAL_B1>(task, 128, k, scale);
    coral_mmacc_w_b(CORAL_C2, CORAL_B1, CORAL_A2);
    load_b<kKSlice, CORAL_B3>(task, 192, k, scale);
    coral_mmacc_w_b(CORAL_C3, CORAL_B3, CORAL_A2);
  }
}

template <unsigned CReg, unsigned BReg, unsigned Col, unsigned KOffset = 192>
static inline __attribute__((always_inline)) void finish_split_tile(
    const ComputeGroup &task) {
  load_b<kKSlice, BReg>(task, Col, KOffset, KOffset / 32);
  coral_mmacc_w_b(CReg, BReg, CORAL_A2);
  store_c<CReg>(task, Col);
}

void run_k512(const coral_matrix_gemm_ddr_desc_t &desc) {
  const uintptr_t base = desc.dtcm_address;
  load_split_operand<512>(desc, true, 0, 0, 0);
  load_split_operand<512>(desc, false, 0, 0, 2);
  coral_msettileki(64);
  coral_msettilemi(64);
  coral_msettileni(64);

#pragma GCC unroll 1
  for (unsigned group = 0; group < kGroups; ++group) {
    const auto low = compute_group<512>(base, group, 0);
    const auto high = compute_group<512>(base, group, 1);
    const unsigned quadrant = group / 4;
    const bool change_quadrant = group % 4 == 3 && group + 1 < kGroups;
    const bool starts_quadrant = group % 4 == 0;

    coral_mzero(CORAL_C0);
    coral_mzero(CORAL_C1);
    coral_mzero(CORAL_C2);
    coral_mzero(CORAL_C3);
    accumulate_split_tile<true>(low, 0);
    if (group == 0) {
      load_split_operand<512>(desc, true, 0, 1, 4);
    } else {
      // Queue the new quadrant's first low-K tile before its high-K prefetch.
      if (starts_quadrant) prefetch_split_next<512>(desc, quadrant - 1, 1);
      store_group<512>(base, group - 1);
    }
    accumulate_split_tile<false>(low, 64);
    // Keep low-K compute queued instead of submitting both initial prefetches together.
    if (group == 0) load_split_operand<512>(desc, false, 0, 1, 6);
    accumulate_split_tile<true>(low, 128);
    accumulate_split_tile<false>(low, 192);
    // The tracker prevents the prefetch from overwriting older Matrix Loads.
    if (change_quadrant) prefetch_split_next<512>(desc, quadrant, 0);

    accumulate_split_tile<true>(high, 0);
    accumulate_split_tile<false>(high, 64);
    accumulate_split_tile<true>(high, 128);
    load_a<kKSlice, CORAL_A2>(high, 192, 6);
    finish_split_tile<CORAL_C0, CORAL_B3, 0>(high);
    finish_split_tile<CORAL_C1, CORAL_B0, 64>(high);
    finish_split_tile<CORAL_C2, CORAL_B1, 128>(high);
    finish_split_tile<CORAL_C3, CORAL_B3, 192>(high);
    set_descriptor(8 + group, desc.c, output_offset<512>(desc, group));
  }
  store_group<512>(base, kGroups - 1);
}

void run_k1024(const coral_matrix_gemm_ddr_desc_t &desc) {
  constexpr unsigned slices = 1024 / kKSlice;
  const uintptr_t base = desc.dtcm_address;
  load_split_operand<1024>(desc, true, 0, 0, 0);
  load_split_operand<1024>(desc, false, 0, 0, 2);
  coral_msettileki(64);
  coral_msettilemi(64);
  coral_msettileni(64);

#pragma GCC unroll 1
  for (unsigned group = 0; group < kGroups; ++group) {
    const unsigned quadrant = group / 4;
    const bool change_quadrant = group % 4 == 3 && group + 1 < kGroups;

#pragma GCC unroll 1
    for (unsigned slice = 0; slice < slices; ++slice) {
      const auto task = compute_group<1024>(base, group, slice);
      const bool initial_prefetch = group == 0 && slice + 1 < slices;
      const unsigned next_descriptor = slice == 0 ? 4 :
          kK1024ExtraInputBase + 4 * (slice - 1);

      if (slice == 0) {
        // Queue AB loads before reusing any C register still read by a store.
        accumulate_split_tile<true, true>(task, 0);
      } else {
        accumulate_split_tile<true>(task, 0);
      }
      if (initial_prefetch) {
        load_split_operand<1024>(desc, true, 0, slice + 1, next_descriptor);
      } else if (slice == 0 && group != 0) {
        store_group<1024>(base, group - 1);
      }
      accumulate_split_tile<false>(task, 64);
      if (initial_prefetch) {
        load_split_operand<1024>(desc, false, 0, slice + 1, next_descriptor + 2);
      }
      accumulate_split_tile<true>(task, 128);
      if (slice + 1 < slices) {
        accumulate_split_tile<false>(task, 192);
      } else {
        load_a<kKSlice, CORAL_A2>(task, 192, 6);
        finish_split_tile<CORAL_C0, CORAL_B3, 0>(task);
        finish_split_tile<CORAL_C1, CORAL_B0, 64>(task);
        finish_split_tile<CORAL_C2, CORAL_B1, 128>(task);
        finish_split_tile<CORAL_C3, CORAL_B3, 192>(task);
      }

      // Tracker orders each replacement after the old quadrant's last reads.
      if (change_quadrant) prefetch_split_next<1024>(desc, quadrant, slice);
    }
    set_descriptor(8 + group, desc.c, output_offset<1024>(desc, group));
  }
  store_group<1024>(base, kGroups - 1);
}

template <unsigned K>
uintptr_t streamed_input_bank(uintptr_t base, unsigned group, unsigned slice) {
  // Keep alternating across output slabs, even when a slab has odd K slices.
  constexpr unsigned slices = (K + kKSlice - 1) / kKSlice;
  return base + ((group * slices + slice) % 2) * kDtcmBlockBytes;
}

template <unsigned K>
void load_streamed_slice(const coral_matrix_gemm_ddr_desc_t &desc,
                         unsigned group, unsigned slice) {
  const unsigned quadrant = group / 4;
  const unsigned m_row = quadrant / 2 * kHalf + group % 4 * kSlabRows;
  const unsigned n_col = ((quadrant ^ (quadrant / 2)) % 2) * kHalf;
  const uintptr_t bank = streamed_input_bank<K>(desc.dtcm_address, group, slice);
  const unsigned index = kK2048InputDesc + 4 * (group * kK2048Slices + slice);
  const unsigned a_desc = K == 2048 ? index :
      kStreamedADesc + 2 * (m_row / kSlabRows * kMaxStreamedSlices + slice);
  const unsigned b_desc = K == 2048 ? index + 2 :
      kStreamedBDesc + 2 * (n_col / kHalf * kMaxStreamedSlices + slice);
  const unsigned k_offset = slice * kKSlice;
  constexpr unsigned data_lines = kKSlice / 64;
  const unsigned slice_k = K - k_offset < kKSlice ? K - k_offset : kKSlice;
  const unsigned scale_rows = slice_k / 32;
  const unsigned scale_row = k_offset / 32;

  // A first appears in quadrants 0/2; each B half is first used by group 0/4.
  const bool init_a = K == 2048 || quadrant % 2 == 0;
  const bool init_b = K == 2048 || group == 0 || group == 4;
  if (init_a) set_descriptor(a_desc, desc.a, m_row * desc.a.stride_bytes + k_offset);
  issue_tma(bank + kInputAOffset, data_lines, kSlabRows, slice_k / 64, false, a_desc);
  if (init_a) {
    set_descriptor(a_desc + 1, desc.a_scale, scale_row * desc.a_scale.stride_bytes + m_row);
  }
  issue_tma(bank + kInputAScaleOffset, 1, scale_rows, 1, false, a_desc + 1);
  if (init_b) {
    set_descriptor(b_desc, desc.b_transposed,
                   n_col * desc.b_transposed.stride_bytes + k_offset);
  }
  issue_tma(bank + kInputBOffset, data_lines, kHalf, slice_k / 64, false, b_desc);
  if (init_b) {
    set_descriptor(b_desc + 1, desc.b_scale, scale_row * desc.b_scale.stride_bytes + n_col);
  }
  issue_tma(bank + kInputBScaleOffset, 4, scale_rows, 4, false, b_desc + 1);
}

template <unsigned K>
void run_streamed(const coral_matrix_gemm_ddr_desc_t &desc) {
  constexpr unsigned slices = (K + kKSlice - 1) / kKSlice;
  static_assert(K >= 1152 && K % 128 == 0 && slices <= kMaxStreamedSlices);
  const uintptr_t base = desc.dtcm_address;
  load_streamed_slice<K>(desc, 0, 0);
  coral_msettileki(64);
  coral_msettilemi(64);
  coral_msettileni(64);

#pragma GCC unroll 1
  for (unsigned group = 0; group < kGroups; ++group) {
    const auto output = compute_group<1024>(base, group);
#pragma GCC unroll 1
    for (unsigned slice = 0; slice < slices; ++slice) {
      const uintptr_t bank = streamed_input_bank<K>(base, group, slice);
      const ComputeGroup task{
          reinterpret_cast<const int8_t *>(bank + kInputAOffset),
          reinterpret_cast<const int8_t *>(bank + kInputBOffset),
          reinterpret_cast<const uint8_t *>(bank + kInputAScaleOffset),
          reinterpret_cast<const uint8_t *>(bank + kInputBScaleOffset),
          output.c,
          output.store_rs1,
      };
      if (slice == 0) {
        accumulate_split_tile<true, true, kKSlice, kSlabRows>(task, 0);
      } else {
        accumulate_split_tile<true, false, kKSlice, kSlabRows>(task, 0);
      }
      // The previous slice's loads are already queued. Tracker guards the
      // overwrite of that bank, including K0 of the next slab.
      if (slice + 1 < slices) {
        load_streamed_slice<K>(desc, group, slice + 1);
      } else if (group + 1 < kGroups) {
        load_streamed_slice<K>(desc, group + 1, 0);
      }
      if (slice == 0 && group != 0) store_group<1024>(base, group - 1);
      if constexpr (K % kKSlice != 0) {
        if (slice + 1 == slices) {
          load_split_a<CORAL_A2, kKSlice, kSlabRows>(task, 64, 2);
          finish_split_tile<CORAL_C0, CORAL_B3, 0, 64>(task);
          finish_split_tile<CORAL_C1, CORAL_B0, 64, 64>(task);
          finish_split_tile<CORAL_C2, CORAL_B1, 128, 64>(task);
          finish_split_tile<CORAL_C3, CORAL_B3, 192, 64>(task);
          continue;
        }
      }
      accumulate_split_tile<false, false, kKSlice, kSlabRows>(task, 64);
      accumulate_split_tile<true, false, kKSlice, kSlabRows>(task, 128);
      if (slice + 1 < slices) {
        accumulate_split_tile<false, false, kKSlice, kSlabRows>(task, 192);
      } else {
        load_split_a<CORAL_A2, kKSlice, kSlabRows>(task, 192, 6);
        finish_split_tile<CORAL_C0, CORAL_B3, 0>(task);
        finish_split_tile<CORAL_C1, CORAL_B0, 64>(task);
        finish_split_tile<CORAL_C2, CORAL_B1, 128>(task);
        finish_split_tile<CORAL_C3, CORAL_B3, 192>(task);
      }
    }
    set_descriptor(8 + group, desc.c, output_offset<1024>(desc, group));
  }
  store_group<1024>(base, kGroups - 1);
}

}  // namespace

int coral_matrix_gemm_ddr(const coral_matrix_gemm_ddr_desc_t *desc) {
  if (desc->m != 512 || desc->n != 512) {
    return CORAL_GEMM_DDR_UNSUPPORTED_SHAPE;
  }
  switch (desc->k) {
    case 128:
      run_resident<128>(*desc);
      break;
    case 256:
      run_resident<256>(*desc);
      break;
    case 512:
      run_k512(*desc);
      break;
    case 1024:
      run_k1024(*desc);
      break;
    case 1152:
      run_streamed<1152>(*desc);
      break;
    case 1408:
      run_streamed<1408>(*desc);
      break;
    case 1664:
      run_streamed<1664>(*desc);
      break;
    case 1920:
      run_streamed<1920>(*desc);
      break;
    case 2048:
      run_streamed<2048>(*desc);
      break;
    case 2304:
      run_streamed<2304>(*desc);
      break;
    case 2816:
      run_streamed<2816>(*desc);
      break;
    case 3328:
      run_streamed<3328>(*desc);
      break;
    case 3840:
      run_streamed<3840>(*desc);
      break;
    case 4096:
      run_streamed<4096>(*desc);
      break;
    case 4352:
      run_streamed<4352>(*desc);
      break;
    case 4864:
      run_streamed<4864>(*desc);
      break;
    case 5376:
      run_streamed<5376>(*desc);
      break;
    case 5888:
      run_streamed<5888>(*desc);
      break;
    case 6400:
      run_streamed<6400>(*desc);
      break;
    case 6912:
      run_streamed<6912>(*desc);
      break;
    case 7424:
      run_streamed<7424>(*desc);
      break;
    case 7936:
      run_streamed<7936>(*desc);
      break;
    case 8192:
      run_streamed<8192>(*desc);
      break;
    default:
      return CORAL_GEMM_DDR_UNSUPPORTED_SHAPE;
  }
  // CoreAxi's fence.i dispatch interlock waits for MatrixCore and TMA to drain.
  __asm__ volatile("fence.i" ::: "memory");
  return CORAL_GEMM_DDR_OK;
}
