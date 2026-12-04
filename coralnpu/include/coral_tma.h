#ifndef CORAL_TMA_H_
#define CORAL_TMA_H_

#include <stddef.h>
#include <stdint.h>

#define CORAL_TMA_DESCRIPTOR_BYTES 64U
#define CORAL_TMA_STRIDE_MASK 0xffffU
#define CORAL_TMA_DST_STRIDE_SHIFT 16U
#define CORAL_TMA_ROW_BLOCKS_MASK 0x7fffU
#define CORAL_TMA_ROWS_MASK 0xffffU
#define CORAL_TMA_ROWS_SHIFT 15U
#define CORAL_TMA_DIRECTION_SHIFT 31U
#define CORAL_TMA_CONTROL_DIRECTION_MASK UINT32_C(0x80000000)
#define CORAL_TMA_DDR_TO_DTCM 0U
#define CORAL_TMA_DTCM_TO_DDR 1U

/* Little-endian descriptor, fetched in one 64-byte DTCM read.
 * Place in scalar DTCM and keep unchanged until the command completes.
 * Addresses and unsigned strides are byte quantities and multiples of 64.
 * strides[15:0] = src_stride; strides[31:16] = dst_stride.
 * shape_control[14:0] = row_blocks (1..32767, each block is 64 bytes).
 * shape_control[30:15] = rows (1..65535, literal count).
 * shape_control[31] = direction (0: DDR->DTCM, 1: DTCM->DDR).
 * Direction selects which of src_base/dst_base is DDR; strides follow src/dst.
 * Zero all reserved words. Transfer ranges must fit the respective memories.
 */
typedef struct __attribute__((aligned(64))) {
  uint32_t src_base;
  uint32_t dst_base;
  uint32_t strides;
  uint32_t shape_control;
  uint32_t reserved[12];
} coral_tma_descriptor_t;

#ifdef __cplusplus
#define CORAL_TMA_LAYOUT_ASSERT(condition) static_assert(condition, #condition)
#else
#define CORAL_TMA_LAYOUT_ASSERT(condition) _Static_assert(condition, #condition)
#endif

CORAL_TMA_LAYOUT_ASSERT(sizeof(coral_tma_descriptor_t) == 64);
CORAL_TMA_LAYOUT_ASSERT(offsetof(coral_tma_descriptor_t, src_base) == 0x00);
CORAL_TMA_LAYOUT_ASSERT(offsetof(coral_tma_descriptor_t, dst_base) == 0x04);
CORAL_TMA_LAYOUT_ASSERT(offsetof(coral_tma_descriptor_t, strides) == 0x08);
CORAL_TMA_LAYOUT_ASSERT(offsetof(coral_tma_descriptor_t, shape_control) == 0x0c);
CORAL_TMA_LAYOUT_ASSERT(offsetof(coral_tma_descriptor_t, reserved) == 0x10);

#undef CORAL_TMA_LAYOUT_ASSERT

#endif  // CORAL_TMA_H_
