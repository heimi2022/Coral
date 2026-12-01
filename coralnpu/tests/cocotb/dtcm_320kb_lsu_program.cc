#include <stdint.h>

// Exercise each 16B lane of every row in the dedicated 64 KiB unit.
// Keep the existing linker layout: this test does not relocate the stack.
int main(void) {
  volatile uint32_t* const words = (volatile uint32_t*)(uintptr_t)0x110000;
  volatile uint32_t* const result = (volatile uint32_t*)(uintptr_t)0x11f00;
  *result = 0;
  for (uint32_t i = 0; i < 4096; ++i) {
    words[i * 4] = 0xa53c0000U ^ (i * 0x10001U);
  }
  for (uint32_t i = 0; i < 4096; ++i) {
    if (words[i * 4] != (0xa53c0000U ^ (i * 0x10001U))) {
      *result = 0xbad00000U | i;
      return 1;
    }
  }
  // Byte and halfword stores must preserve the neighbouring bytes.
  volatile uint8_t* const bytes = (volatile uint8_t*)words;
  volatile uint16_t* const halves = (volatile uint16_t*)words;
  bytes[1] = 0x12;
  halves[1] = 0x3456;
  words[16383] = 0x89abcdef;
  if (words[0] != 0x34561200U || words[16383] != 0x89abcdefU) {
    *result = 0xbad10000U;
    return 2;
  }
  *result = 0x600d3200U;
  return 0;
}
