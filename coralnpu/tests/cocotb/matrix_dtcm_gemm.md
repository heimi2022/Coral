# DTCM GEMM utilization

Run the current CPU-issued 128 x 128 x 128 multicreg GEMM:

```bash
bash tests/cocotb/run_matrix_gemm_dtcm.sh /tmp/coral_matrix_gemm_dtcm
```

This uses the same `coral_gemm_mx_multicreg` library as the former large GEMM,
with real CPU dispatch, matrix dependencies, C SRAM and 1 MiB matrix DTCM
(plus a 64 KiB scalar-only port-0 region). The
performance model keeps the same CPU/RVV/matrix configuration and omits
waveform instrumentation to reduce compilation cost. The
testbench preloads inputs through the external AXI slave and reads back every
FP32 output. It checks retirement of 4 CONFIG, 24 LOAD, 8 MATMUL, 4 MZERO
and 4 STORE instructions before publishing verified metrics.
It also checks that the two M tiles use C0/C1 and C2/C3 respectively, and
that successive K tiles alternate A0/A3 while keeping B1/B2. This narrow-N
register plan avoids overwriting a preceding K tile's B2 when loading A.

The `matrix_dtcm_gemm_c_api_dtcm_gemm_high` target repeats the same workload
with A/B at 0x92000/0x96000 and C at 0x100000..0x10ffff, the last 64 KiB of
the matrix region. Both variants check every output byte and retirement count.
The old 320 KiB performance numbers below remain a historical baseline;
the 1 MiB region has four 256 KiB arbitration units instead of four 64 KiB
units, so a different placement can change contention and elapsed cycles.

With the same RTL (including the four-entry store metadata FIFO), the
software scheduling comparison is:

| Software schedule | Launch-to-halt cycles | Logical utilization |
| --- | ---: | ---: |
| Original A/B and C mapping | 3201 | 63.98% |
| C-pair alternation only | 3205 | 63.90% |
| C-pair alternation plus A0/A3, B1/B2 | 2689 | 76.16% |

The final schedule reduces cycles by 16.00% relative to the original mapping.
Groups with three or four N tiles retain their wider register plan.

The simulator exposes selected control signals through VPI without recording
a waveform. `gemm_profile.json` partitions the measured interval using
activation read requests sampled before their accepting rising edges:

| Phase | Cycles |
| --- | ---: |
| Startup before the first activation request | 327 |
| Activation feed | 2048 |
| Gaps between activation requests | 0 |
| Drain, final C store and CPU halt | 314 |
| Total | 2689 |

There are no DTCM read/write arbitration stalls or PE command backpressure
cycles in this run. The first load starts at cycle 146, the first MATMUL is
accepted at 290, and activation feed starts at 327. Feed ends before cycle
2375; the last MATMUL completes at 2412, the last store starts at 2420 and
completes at 2679, and the CPU halts at 2689. Each 16 KiB C store takes 259
cycles from command start to its final DTCM write.

90% end-to-end utilization would require at most 2275 cycles. With the current
64-by-64 output tiles, the last C tile alone needs at least 256 writes after
its producing MATMUL completes. Even ignoring all startup and drain overhead,
2048 / (2048 + 256) is only 88.89%. This is a limit of this schedule and
measurement interval, rather than evidence of gaps in the steady feed.

The measured interval is the `execute_from` call through CPU halted, including
launch, scalar control, DTCM loads and C stores. Preload and result readback
are outside the interval. Utilization is `M*K*N / cycles / 1024`, relative to
the 32 x 32 PE peak. It is logical throughput, not per-PE active-time sampling.
The 2 ns simulation clock does not establish physical timing closure.

The former `run_matrix_gemm_wave.sh` has been removed: it required the
matrix AXI master. Use `run_tma_dramsim3_gemm.sh` for the current DDR GEMM.
Its dimensions, memory backend and launch overhead differ from this test, so
the resulting percentages cannot be compared as an isolated RTL speedup.
