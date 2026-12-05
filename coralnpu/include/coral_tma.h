#ifndef CORAL_TMA_H_
#define CORAL_TMA_H_

#include <stddef.h>
#include <stdint.h>

#define CORAL_TMA_DESCRIPTOR_BYTES 64U

/* Little-endian descriptor, fetched in one 64-byte DTCM read.
 * Place in scalar DTCM and keep unchanged until the command completes.
 * Store DDR base >> 6 and unsigned DDR stride >> 6, not byte quantities.
 * Each word uses its low 26 bits; keep the upper 6 bits zero.
 * This encoding covers the aligned addresses of a 32-bit DDR address space.
 * Direction, DTCM addresses/stride and shape come from instruction operands.
 * The same descriptor format is used for both transfer directions.
 * Zero all reserved words. Transfer ranges must fit the respective memories.
 */
typedef struct __attribute__((aligned(64))) {
  uint32_t ddr_base_line;
  uint32_t ddr_stride_lines;
  uint32_t reserved[14];
} coral_tma_descriptor_t;

#ifdef __cplusplus
#define CORAL_TMA_LAYOUT_ASSERT(condition) static_assert(condition, #condition)
#else
#define CORAL_TMA_LAYOUT_ASSERT(condition) _Static_assert(condition, #condition)
#endif

CORAL_TMA_LAYOUT_ASSERT(sizeof(coral_tma_descriptor_t) == 64);
CORAL_TMA_LAYOUT_ASSERT(offsetof(coral_tma_descriptor_t, ddr_base_line) == 0x00);
CORAL_TMA_LAYOUT_ASSERT(offsetof(coral_tma_descriptor_t, ddr_stride_lines) == 0x04);
CORAL_TMA_LAYOUT_ASSERT(offsetof(coral_tma_descriptor_t, reserved) == 0x08);

#undef CORAL_TMA_LAYOUT_ASSERT

#endif  // CORAL_TMA_H_
