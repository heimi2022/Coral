# TMA Load system path

`CoreAxi` instantiates `TmaWrapper` and connects the Core's existing TMA
command/completion channels to `TMA.sv`. TMA reads descriptors and writes data
through `Dtcm1MB.io.tma`, independently of the LSU and matrix ports.

`io.tma_axi` is a separate AXI master with a 32-bit byte address, 512-bit data,
and a 1-bit ID. CoreTlul and the Chisel subsystem pass this interface through;
it is not connected to the existing external-memory bridge or DDR controller.
Only AR/R are active for now. Store commands are backpressured at the wrapper
entrance until the Store engine is implemented.

Descriptors occupy one aligned 64-byte line in scalar DTCM. Words at offsets
0x00 and 0x04 contain `ddr_base_line` and `ddr_stride_lines`, each encoded in
64-byte units in the low 26 bits. The remaining bits are reserved and zero.
The instruction operands supply the destination, descriptor line, shape and
DTCM stride. Completion is delivered after all reads and DTCM writes finish.

TMA shares the Core's gated clock and Core reset. Its busy signal does not
override clock gating. The wrapper has no independent reset-drain or stale-write
discard logic. Reset or clock gating during a transfer is outside the current
supported operating conditions; software must keep the shared clock running
and avoid reset until transfers finish. External AXI transaction recovery after
reset is deferred.

Run the end-to-end tests:

```bash
bash tests/cocotb/run_tma_system.sh
```

The runner prepares all test targets, then runs tests one at a time, reusing
cached build outputs. Their dependency chain generates RTL before compiling the
shared simulator. Building the test targets also selects the simulator's correct
Bazel execution configuration, avoiding a duplicate target-configuration build.
It stops at the first failure. Both Bazel and nested simulator compilation use
one job; the matrix RTL generator uses a 1900 MiB heap and SerialGC. A resource
guard interrupts this build if available memory drops below 512 MiB, or below
900 MiB with more than 1 GiB of swap in use. It does not change WSL settings or
terminate editor processes. Optional arguments select individual testcase names.

The tests execute raw RISC-V instructions on the production Core, use the
compiled SRAM functional models, and provide a separate delayed AXI DDR model.
They cover CPU descriptor updates, cross-page reads, high DTCM addresses,
dependent LSU reads, ROB retirement, AXI faults, and blocking the unimplemented
Store direction. The old in-flight reset and forced-clock-gate cases are skipped
and excluded from the suite because their guarantees were explicitly removed.

## Current validation

The reset-recovery hang was traced to the issue queue's idle selection. After
all visible entries were reserved, an empty priority encoder selected the last
visible slot. Its direction bit could hold the Load-only TMA interface's ready
low, even after the engine had drained. With no completion forwarded across the
Core reset, the queue had no event to recheck the waiting TMA.

When no candidate is due for checking, the queue now presents its oldest entry
to execution readiness logic while keeping candidate.valid low. The engine's
ready transition can then trigger a normal Tracker recheck. The dedicated
regression failed in both extension configurations before this fix and passed
after it. All 10 TMA queue tests and 12 memory issue/range tests passed.

Before switching TMA to the shared Core clock/reset, the production RTL and
shared system simulator were regenerated and rebuilt. All five Bazel system
tests passed: `cpu_load_and_dependencies`,
`cpu_load_axi_fault`, `core_reset_drains_old_load`,
`load_continues_during_clock_gate`, and `store_stays_outside_load_engine`.
The reset case checks that all 12 old AXI beats drain, old data writes remain
discarded, only the fresh TMA retires, and a dependent LSU load sees the new data.
Those system results apply to the previous clock/reset policy, not the current
shared-clock/reset wiring. These are Load-path checks; the TMA Store engine is
still unimplemented.
