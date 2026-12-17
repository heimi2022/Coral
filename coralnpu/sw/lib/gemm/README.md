# DDR GEMM

Link `//sw/lib/gemm:coral_matrix_gemm_ddr` from a `coralnpu_v2_binary`
and include `sw/lib/gemm/coral_matrix_gemm_ddr.h`. Fill the descriptor
with DDR byte addresses and row strides, then call `coral_matrix_gemm_ddr`.

The first backend supports MXINT8 with transposed-in-memory B,
FP32 output, M=N=512 and K=128, 256, 512, 1024, 1152, 1408, 1664, 1920, 2048, 2304, 2816,
3328, 3840, 4096, 4352, 4864, 5376, 5888, 6400, 6912, 7424, 7936,
or 8192.
Reserve the 1 MiB of matrix DTCM
at 0x10000 for the call, and link static data and stack into the
separate scalar DTCM. The entry point selects a kernel by M, N, and K and
returns `CORAL_GEMM_DDR_UNSUPPORTED_SHAPE` if there is no match. It does not
validate workspace or DDR layout; the caller must meet the requirements in
the public header. A compiler can use the same documented shape list to
check static calls before lowering them to this entry point.
Allow at least 512 B of available scalar DTCM stack space for the GEMM
call; account for the caller's own stack usage separately.

The first two DTCM blocks hold input halves. The other two hold
alternating output slabs, which are written back in 64 KiB commands.
For K=128 and K=512, consecutive slabs alternate between the two output banks,
with four slots per bank. K=256 still alternates banks by quadrant.
For K=512, input blocks 0/1 hold the low/high 256-wide K slices.
For K=1024, input block 0 holds slices 0/2 and block 1 holds slices 1/3.
Blocks 2/3 each hold one 64 KiB C slot at the start and 8 KiB of scales
at the end. Consecutive C slabs alternate between the two slots.
The split-K paths visit top left, top right, bottom right, then bottom left.
For K=512 and K=1024, N transitions replace only B and its scales; the M
transition replaces only A and its scales.
For supported K > 1024, input blocks 0/1 alternate K slices for the current
64-row A slab and 256-row B panel, including their scales. Blocks 2/3 each
hold one 64 KiB output slot. Input bank alternation continues across output slab
boundaries for odd slice counts. A final 128-wide slice retains the 256-byte
DTCM row stride. Each output slab accumulates all K slices
before any C store, so partial sums never leave the matrix registers.
Each accumulator in C0-C3 is kept live for the full K reduction.
The implementation owns its TMA descriptor storage and waits for
writeback before returning, so sequential calls can reuse it.
