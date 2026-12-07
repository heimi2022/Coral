# TMA Load/Store system path

`CoreAxi` instantiates `TmaWrapper` and connects the Core's existing TMA
command/completion channels to `TMA.sv`. TMA reads descriptors and transfers data
through `Dtcm1MB.io.tma`, independently of the LSU and matrix ports.

`io.tma_axi` is a separate AXI master with a 32-bit byte address, 512-bit data,
and a 1-bit ID. CoreTlul and the Chisel subsystem pass this interface through;
it is not connected to the existing external-memory bridge or DDR controller.
The wrapper accepts both directions. Load uses AR/R; Store uses AW/W/B.
Both directions share one command FIFO and execute one command at a time.

Descriptors occupy one aligned 64-byte line in scalar DTCM. Words at offsets
0x00 and 0x04 contain `ddr_base_line` and `ddr_stride_lines`, each encoded in
64-byte units in the low 26 bits. The remaining bits are reserved and zero.
The instruction operands supply the DTCM data line, descriptor line, shape and
DTCM stride. Load completes after read returns and DTCM writes finish. Store
completes after all write responses return. DDR is assumed error-free: RRESP and
BRESP remain AXI interface fields but are not checked. All returned Load data
is written to DTCM, and TMA completion carries only the ROB age, not a fault.
Software must supply valid aligned addresses, shapes and descriptors. DDR bus
errors, timeouts and transaction recovery are not supported.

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
dependent LSU accesses, ROB retirement, ignored AXI response codes and a
Load/Store/Load data round trip. The Store dependency test checks that an older
LSU write is visible to TMA, while a younger conflicting LSU write cannot change
the data being transferred. The old in-flight reset and forced-clock-gate cases are skipped
and excluded from the suite because their guarantees were explicitly removed.

## Current validation

The shared Core clock/reset wiring compiled. Both the `coralnpu` and
`coralnpu_chisel_subsystem_lib` Scala targets passed, the production
`MatrixCoreMiniAxi` RTL and Verilator model were regenerated, and the
`CoralNPUChiselSubsystem.sv` top-level emitter succeeded with `tma_axi`
present.

The current system suite contains `cpu_load_and_dependencies`,
`cpu_load_ignores_rresp`, `cpu_store_and_dependencies`, `cpu_store_ignores_bresp`, and
`cpu_load_store_round_trip`. The Core-only
in-flight reset and forced-clock-gating tests are skipped and excluded because
reset recovery and keeping the clock enabled while TMA is busy are explicitly
out of scope.

The earlier Store-fault test exposed younger nonconflicting LSU writes becoming
visible before a delayed B error. The chosen policy is to remove TMA exceptions,
not serialize younger stores: range ordering and nonconflicting overlap remain
unchanged. This does not add precise-exception support for other fault sources.
All five revised system tests passed with the error-free DDR contract, using
regenerated production CPU RTL, the Verilator model and SRAM functional models.
The standalone top-level, Store stress and Load interface/request/receive suites
also passed. The
response-code tests deliberately inject non-OKAY codes with valid model data to
verify that those codes no longer change completion or drop data; they do not
claim recovery from a real DDR error.

## TMA RTL Load/Store integration

`TMA.sv` now instantiates both engines. After reading a descriptor, it selects
Load or Store using the saved direction. Descriptor reads, Load writes and
Store reads share the DTCM port in separate phases. Only Store-phase DTCM
returns are sent to the Store engine. The top subtracts `DTCM_BASE` for all
three request types. AW/W/B connect directly to Store; AR/R connect to Load.
Completion selects the active engine's held valid and the saved ROB age;
the next queued command starts after completion handshakes.

Run the lightweight standalone Icarus suites from the repository root:

```bash
bash tests/cocotb/run_tma_top.sh
bash tests/cocotb/run_tma_store.sh
```

The top-level suite checks queued Load/Store data round trips through behavioral
DDR/DTCM memories, 4KB splitting, independent strides, request backpressure,
four outstanding write bursts, ignored RRESP/BRESP, completion backpressure and execution
on subsequent commands. It also tests queue depth 1, an alternate DTCM base,
and wider ROB ages, and reruns descriptor-queue and Load-only regressions.
The standalone suites do not exercise the production SRAM or CPU path; use the
system suite for that coverage. The wrapper now passes both command directions
directly to `TMA.sv`; the existing `CoreAxi` port connections are unchanged.
