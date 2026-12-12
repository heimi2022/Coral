# DDR GEMM

Link `//sw/lib/gemm:coral_matrix_gemm_ddr` from a `coralnpu_v2_binary`
and include `sw/lib/gemm/coral_matrix_gemm_ddr.h`. Fill the descriptor
with DDR byte addresses and row strides, then call `coral_matrix_gemm_ddr`.

The first backend supports MXINT8 with transposed-in-memory B,
FP32 output, M=N=512 and K=128 or K=256. The larger-K streaming
backend is not yet implemented. Reserve the 1 MiB of matrix DTCM
at 0x10000 for the call, and link static data and stack into the
separate scalar DTCM. DDR buffers must meet the layout and alignment
requirements in the public header.

The first two DTCM blocks hold input halves. The other two hold
alternating output slabs, which are written back in 64 KiB commands.
Each accumulator in C0-C3 is kept live for the full K reduction.
The implementation owns its TMA descriptor storage and waits for
writeback before returning, so sequential calls can reuse it.
