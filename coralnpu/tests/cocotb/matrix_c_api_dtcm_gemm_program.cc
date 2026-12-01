#include "include/coral_matrix_gemm.h"

#ifndef GEMM_HIGH_ADDRESS
#define GEMM_HIGH_ADDRESS 0
#endif

/* Leave the first 8 KiB of DTCM for firmware data and keep the stack above C. */
int main(void) {
  return coral_gemm_mx_multicreg(
      (const int8_t *)(uintptr_t)(GEMM_HIGH_ADDRESS ? 0x92000U : 0x12000U), 128,
      (const int8_t *)(uintptr_t)(GEMM_HIGH_ADDRESS ? 0x96000U : 0x16000U), 128,
      (const uint8_t *)(uintptr_t)(GEMM_HIGH_ADDRESS ? 0x9e000U : 0x1e000U), 512,
      (const uint8_t *)(uintptr_t)(GEMM_HIGH_ADDRESS ? 0x9e800U : 0x1e800U), 512,
      (float *)(uintptr_t)(GEMM_HIGH_ADDRESS ? 0x100000U : 0x20000U), 128 * sizeof(float),
      128, 128, 128);
}
