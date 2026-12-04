#include <cassert>
#include <cstdio>
#include <cstring>

#include "coral_tma.h"

int main(int argc, char **argv) {
  static_assert(alignof(coral_tma_descriptor_t) == 64, "descriptor alignment");
  coral_tma_descriptor_t descriptors[4] = {};
  descriptors[0].src_base = 0x81234000;
  descriptors[0].dst_base = 0x00050000;
  descriptors[0].strides = (256U << CORAL_TMA_DST_STRIDE_SHIFT) | 1024U;
  descriptors[0].shape_control =
      (CORAL_TMA_DDR_TO_DTCM << CORAL_TMA_DIRECTION_SHIFT) |
      (128U << CORAL_TMA_ROWS_SHIFT) | (256U / 64U);
  descriptors[1].src_base = descriptors[0].dst_base;
  descriptors[1].dst_base = descriptors[0].src_base;
  descriptors[1].strides = (1024U << CORAL_TMA_DST_STRIDE_SHIFT) | 256U;
  descriptors[1].shape_control =
      (CORAL_TMA_DTCM_TO_DDR << CORAL_TMA_DIRECTION_SHIFT) |
      (128U << CORAL_TMA_ROWS_SHIFT) | (256U / 64U);

  // Encoding limits only; these shapes do not describe executable DTCM ranges.
  descriptors[2].src_base = descriptors[0].src_base;
  descriptors[2].dst_base = descriptors[0].dst_base;
  descriptors[2].strides = (65472U << CORAL_TMA_DST_STRIDE_SHIFT) | 64U;
  descriptors[2].shape_control =
      (CORAL_TMA_ROWS_MASK << CORAL_TMA_ROWS_SHIFT) | CORAL_TMA_ROW_BLOCKS_MASK;
  descriptors[3].src_base = descriptors[1].src_base;
  descriptors[3].dst_base = descriptors[1].dst_base;
  descriptors[3].strides = (64U << CORAL_TMA_DST_STRIDE_SHIFT) | 65472U;
  descriptors[3].shape_control =
      descriptors[2].shape_control | CORAL_TMA_CONTROL_DIRECTION_MASK;

  const unsigned char expected[4][64] = {
      {0x00, 0x40, 0x23, 0x81, 0x00, 0x00, 0x05, 0x00,
       0x00, 0x04, 0x00, 0x01, 0x04, 0x00, 0x40, 0x00},
      {0x00, 0x00, 0x05, 0x00, 0x00, 0x40, 0x23, 0x81,
       0x00, 0x01, 0x00, 0x04, 0x04, 0x00, 0x40, 0x80},
      {0x00, 0x40, 0x23, 0x81, 0x00, 0x00, 0x05, 0x00,
       0x40, 0x00, 0xc0, 0xff, 0xff, 0xff, 0xff, 0x7f},
      {0x00, 0x00, 0x05, 0x00, 0x00, 0x40, 0x23, 0x81,
       0xc0, 0xff, 0x40, 0x00, 0xff, 0xff, 0xff, 0xff},
  };
  assert(std::memcmp(descriptors, expected, sizeof(expected)) == 0);
  assert(reinterpret_cast<uintptr_t>(&descriptors[0]) % 64 == 0);
  assert(reinterpret_cast<uintptr_t>(&descriptors[1]) % 64 == 0);

  // Optionally export actual C object bytes for the RTL layout test.
  if (argc == 2) {
    FILE *file = std::fopen(argv[1], "w");
    assert(file != nullptr);
    const auto *bytes = reinterpret_cast<const unsigned char *>(descriptors);
    for (size_t i = 0; i < sizeof(descriptors); ++i) {
      assert(std::fprintf(file, "%02x\n", static_cast<unsigned>(bytes[i])) > 0);
    }
    assert(std::fclose(file) == 0);
  }
  return 0;
}
