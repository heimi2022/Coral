#include <cassert>
#include <cstdio>
#include <cstring>

#include "coral_tma.h"

int main(int argc, char **argv) {
  static_assert(alignof(coral_tma_descriptor_t) == 64, "descriptor alignment");
  coral_tma_descriptor_t descriptors[4] = {};
  descriptors[0].ddr_base_line = 0x81234000U >> 6;
  descriptors[0].ddr_stride_lines = 1024U >> 6;
  descriptors[1].ddr_base_line = 0x45678040U >> 6;
  descriptors[1].ddr_stride_lines = 0x00010040U >> 6;
  // Encoding limits only; software must still keep transfers within memory.
  descriptors[2].ddr_base_line = 0xffffffc0U >> 6;
  descriptors[2].ddr_stride_lines = 0xffffffc0U >> 6;
  descriptors[3].ddr_base_line = 0;
  descriptors[3].ddr_stride_lines = 64U >> 6;

  const unsigned char expected[4][64] = {
      {0x00, 0x8d, 0x04, 0x02, 0x10, 0x00, 0x00, 0x00},
      {0x01, 0x9e, 0x15, 0x01, 0x01, 0x04, 0x00, 0x00},
      {0xff, 0xff, 0xff, 0x03, 0xff, 0xff, 0xff, 0x03},
      {0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00},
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
