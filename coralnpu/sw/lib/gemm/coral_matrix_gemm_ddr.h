#ifndef CORAL_MATRIX_GEMM_DDR_H_
#define CORAL_MATRIX_GEMM_DDR_H_

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
  uint32_t address;
  uint32_t stride_bytes;
} coral_ddr_matrix_t;

typedef struct {
  coral_ddr_matrix_t a;
  coral_ddr_matrix_t b_transposed;
  coral_ddr_matrix_t a_scale;
  coral_ddr_matrix_t b_scale;
  coral_ddr_matrix_t c;
  uint32_t m;
  uint32_t n;
  uint32_t k;
  uint32_t dtcm_address;
  uint32_t dtcm_bytes;
} coral_matrix_gemm_ddr_desc_t;

/* BAD_ARGUMENT and BAD_WORKSPACE are retained for API compatibility. */
enum {
  CORAL_GEMM_DDR_OK = 0,
  CORAL_GEMM_DDR_BAD_ARGUMENT = -1,
  CORAL_GEMM_DDR_UNSUPPORTED_SHAPE = -2,
  CORAL_GEMM_DDR_BAD_WORKSPACE = -3,
};

/*
 * Synchronous MXINT8 GEMM: A[M][K] * B_transposed[N][K]^T -> C[M][N] (FP32).
 * Scales are E8M0 bytes, laid out as A_scale[K/32][M], B_scale[K/32][N].
 * Pass a non-null descriptor. The supported shapes have M=N=512 and
 * K=128, 256, 512, 1024, 1152, 1408, 1664, 1920, 2048, 2304, 2816,
 * 3328, 3840, 4096, 4352, 4864, 5376, 5888, 6400, 6912, 7424, 7936, or 8192.
 * Other shapes return CORAL_GEMM_DDR_UNSUPPORTED_SHAPE without doing any work.
 * The following layout and workspace requirements are not checked at runtime.
 * DDR bases and row strides must be 64B aligned; C must not alias the inputs.
 * Each stride must cover a full row, and each accessed extent must fit in
 * the 32-bit DDR address space. Reserve at least 1 MiB of matrix DTCM
 * at 0x10000 for the current CoreAxi configuration, not scalar DTCM.
 * The caller must grant exclusive use of the workspace and matrix unit.
 * Calls may be repeated sequentially, but must not overlap or be reentrant.
 * Returns CORAL_GEMM_DDR_OK after C has been written to DDR for valid inputs.
 */
int coral_matrix_gemm_ddr(const coral_matrix_gemm_ddr_desc_t *desc);

#ifdef __cplusplus
}
#endif

#endif
