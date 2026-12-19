# MXINT8 CPU Matrix Multiply Smoke Tests

Run from the coralnpu repository:

```bash
bash tests/cocotb/run_matrix_matmul_smoke.sh --test_output=streamed
```

The three tests use Core AXI to initialize and check DTCM. Each issues two
overlapping MMACC commands with different shapes and destination registers.
The tests check instruction retirement, FP32 results, output padding and
unchanged inputs. They run without DRAMsim3.

| Test | First M×N×K | Second M×N×K |
| --- | --- | --- |
| `matrix_cfg_overlap` | 64×64×64 | 3×1×32 |
| `matrix_cfg_overlap_backpressure` | 64×1×64 | 3×64×32 |
| `matrix_cfg_overlap_n_boundary` | 64×33×64 | 3×32×32 |

The `backpressure` name is historical. The DTCM test logs the legacy stall
parameter without injecting DDR stalls.

## Numeric Contract

A/B element bytes are signed two's-complement S1.6, with value `int8 / 64`.
Each group of 32 elements along K shares one scale. Scale bytes are biased
power-of-two exponents, using the bias 127 implemented by the current RTL:
`scale = 2 ** (byte - 127)`. In particular 126, 127, 128 mean 0.5, 1, 2.
Scale bytes themselves are NOT signed S1.6 numbers.

The independent Python reference evaluates:

```text
C[m,n] = sum_g(sum_k_in_group(Araw[m,k] * Braw[n,k])
               * 2 ** (AScale[g,m] + BScale[g,n] - 254 - 12))
```

B is stored as N rows of K bytes, matching the existing transposed B layout.
A scale is stored as K/32 rows of M bytes, and B scale as K/32 rows of N bytes.
Source rows use a 64-byte stride and output rows use a 256-byte stride.
The reference compares the complete destination buffers byte for byte.
