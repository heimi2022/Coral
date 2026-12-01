# CoreAxi 1 MiB Matrix DTCM

The default CoreAxi configuration instantiates `Dtcm1MB`, which wraps
`DTCM_1MB.sv`. Its first 1 MiB are accessible to all three logical ports;
the last 64 KiB are accessible only to port 0 (LSU, external AXI slave and
Debug). Matrix addresses are 14-bit 64B row indices.

With the default 8 KiB ITCM, the byte address map is:

| Region | Start | Last byte |
| --- | --- | --- |
| Matrix DTCM | 0x10000 | 0x10ffff |
| Port-0-only DTCM | 0x110000 | 0x11ffff |
| Core control CSR | 0x120000 | 0x120fff |
| Simulated external memory | 0x130000 | 0x1fffff |

The 16B LSU adapter uses a 17-bit word index. Bits [1:0] select one of the
four 16B lanes; bits [16:2] select a 64B SRAM row. The hardware exposes the
extra unit, but existing firmware linker scripts and stack placement are
unchanged. Moving the stack and scalar data into that unit is a separate step.

Run the SRAM tests:

```bash
bash tests/cocotb/run_dtcm_1mb.sh
```

Run integration and matrix regression tests, sharing one Verilator model:

```bash
bazel test \
  //tests/cocotb:dtcm_320kb_integration_axi_debug_320kb \
  //tests/cocotb:dtcm_320kb_integration_lsu_dedicated_64kb \
  //tests/cocotb:matrix_dtcm_gemm_c_api_dtcm_gemm \
  //tests/cocotb:matrix_dtcm_gemm_c_api_dtcm_gemm_high \
  --jobs=4 --test_output=errors --test_timeout=1800
```

The AXI test checks every byte of the 1088 KiB memory, then checks Debug
byte/halfword/word reads and writes at the shared/dedicated boundary and
the last word. The CPU test writes and reads one word in every 16B lane
of the dedicated unit, checks byte masks and the final word, and verifies
all 64 KiB through AXI, including untouched sentinel bytes. GEMM checks
all 64 KiB of FP32 results. The high-address variant reads A/B in the upper
part of the matrix region and writes C at 0x100000..0x10ffff. This covers
the 21st byte-address bit and the final 64B matrix row (index 0x3fff).

`sram_4096_16B.v` is the compiler macro used for synthesis and four-state
simulation. The wrapper selects `sram_4096_16B_sim.sv` only under Verilator,
matching the old 1024-row macro's simulation arrangement. Running Icarus
with `-DVERILATOR` checks this functional model's logic, but does not replace
running the actual Verilator integration tests above.
