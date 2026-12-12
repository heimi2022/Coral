# Compressed Retirement Buffer

Generated cores always use the PROB/LROB retirement path. There is no RVVI
black box, and no verification flag selects a different ROB implementation.

## Layout and Compression

The default PROB has 16 physical segments of four instructions (64 entries). The LROB
has 48 logical segments, for a 192-instruction logical window. A nine-bit age
contains a wrap position, an eight-bit instruction index and an implied two-bit
PROB offset; the LROB segment index is the instruction index divided by four.
Physical SID reuse does not change an instruction's logical age.

Each LROB entry contains only V, C and SID. A segment can be compressed when
all four physical entries are valid, complete, control-flow checked and free
of traps. ECALL is excluded from compression. Segments being retired in the
current cycle are not compressed. Compression sets C and returns the SID to
the segment free list; the LROB entry remains valid until ordered retirement.

Uncompressed entries retire individually. Compressed segments retire atomically
in program order; the retirement window stops before a compressed segment that
does not entirely fit. Physical occupancy and logical in-flight instruction
count are distinct. The maximum logical occupancy is 192 instructions, not 192
unfinished instructions: unfinished work still consumes the 64-entry PROB.

Completion and LSU PC queries require an uncompressed, valid age mapping.
Compressed entries cannot accidentally use an SID that has been reassigned.

## Verification Observation

`io.debug.rb` remains a development output, not RVVI. A valid uncompressed
record has its normal PC/instruction information. A compressed record reports
the logical age and `compressed = true`; its PC/instruction/result fields are
not a per-instruction trace. No shadow PC, instruction, vector-write or result
array is added to LROB.

The Cocotb `RetirementTrace` observer reconstructs PC/instruction identity from
age-tagged dispatch observations in Python. It must sample every cycle starting
before dispatch. It does not reconstruct architectural register results.

## Recovery Limitations

An older trap clears both uncompressed and compressed younger ROB records and
returns all SIDs. This is bookkeeping recovery, not architectural rollback.
The core still writes execution results directly to architectural registers;
younger register or memory side effects are not restored. RAT/PRFM rollback
remains deferred until register renaming is implemented. Removing RVVI also
removes the RVVI-based UVM lockstep checker; AXI, functional-output and local
ROB assertions/tests are not a replacement for precise-exception verification.

## Validation

The final RTL generation and eight regression targets passed: retirement trace
observer, RobAge, ROB, vector retirement, matrix issue queue, matrix scoreboard,
MemoryIssueUnit and TMA Core. The ROB suite includes 17 cases, including filling
all 192 logical positions behind an unfinished store, two age wraps, physical
SID reuse, atomic compressed retirement across a partially retired head segment,
and flushing compressed younger segments on an older indexed memory fault.

With the previous four-segment PROB, the 512 x 128 x 512 GEMM passed with the existing 500 MHz, shared 32 GB/s
DRAMsim3 configuration and unchanged GEMM software. Every DDR output matched.
It took 37,147 cycles (88.2117% end-to-end MAC utilization), with eight read
bursts and four write bursts outstanding. The Python observer counted 2,224
instructions retired from compressed segments, all 128 MATMUL instructions and
all 24 TMA instructions. These are workload results, not a precise architectural
rollback claim. VCS/UVM and the C++ SystemC simulator targets were not run.

### Previous Eight-Segment PROB Configuration

This earlier configuration used eight PROB segments of eight entries; LROB had 32 entries.
SID grows from two to three bits, and the physical index from five to six bits.
Logical ages remain nine bits, with a maximum of 256 unretired instructions.

The same GEMM software and shared 32 GB/s DRAMsim3 configuration passed with
every output correct and all 128 MATMUL / 24 TMA retirements observed.

| Metric | Four PROB segments | Eight PROB segments |
| --- | ---: | ---: |
| Physical entries | 32 | 64 |
| Total cycles | 37,147 | 36,693 |
| Startup cycles | 1,441 | 1,569 |
| Activation feed cycles | 32,768 | 32,768 |
| Internal gap cycles | 1,120 | 538 |
| Tail cycles | 1,818 | 1,818 |
| End-to-end utilization | 88.2117% | 89.3031% |
| Compute-window utilization | 96.6950% | 98.3847% |
| Compressed retired instructions | 2,224 | 2,136 |

During the compute window's idle cycles, dispatch reported zero ROB space for
734 cycles with four segments and zero cycles with eight segments. This is an
observed condition, not an exclusive causal stall count. With eight segments,
the 538 idle cycles comprise 329 cycles in controller Idle, 200 non-Idle cycles
reading weights, and nine remaining non-Idle cycles without weight reads.
Startup grows by 128 cycles while internal gaps shrink by 582 cycles, yielding
a net reduction of 454 cycles. The retired compression count measures use of
compression; a smaller count does not itself imply worse performance.

All seven Chisel regression targets passed with the earlier eight-segment default:
RobAge, ROB (17 cases), vector retirement, matrix issue queue, matrix scoreboard,
MemoryIssueUnit and TMA Core. The RobAge mapping test periodically advances
simulation during its exhaustive SID traversal to avoid accumulating long
combinational-only driver interactions. ROB tests derive boundary ages from
physical capacity instead of assuming 32 entries. The 64-entry ROB suite takes
about 16 minutes on this host, so its Bazel test size is `enormous` to give the
default invocation enough time; the successful run used `--test_timeout=1800`.

### Remaining Compute Gaps

A subsequent observation-only GEMM rerun sampled MemoryIssueQueue occupancy and
reproduced exactly 36,693 cycles and 538 internal gap cycles, with all outputs
and retirement counts correct. The gaps comprise two long intervals of 196 and
198 cycles, thirteen eight-cycle intervals, and intervals of six, twelve and
22 cycles.

An exclusive activity breakdown is 325 Idle cycles with a full eight-entry
memory issue queue, four other Idle cycles, 200 non-Idle cycles reading weights,
and nine remaining non-Idle cycles. In the two long intervals, the full queue
blocks lane-zero LUI at PC 0x18d4 for 162 Idle cycles and PC 0x30c for 163 Idle
cycles. Both are instruction 0x00002637, with ROB space still available.
Decode's lsuInterlock compares the preceding LSU count against queue capacity
for every instruction, including non-memory instructions. With zero queue space,
even lane-zero LUI fails 0 < 0 and cannot dispatch. The next MATMUL is accepted
two cycles after MatrixDmaStore completes (16077 -> 16079, 18346 -> 18348),
followed by exposed weight loading before activation feed resumes.

The 200 weight-read cycles and nine transition cycles identify activity during
gaps, not exclusive upstream root causes. Weight arrival/descriptor/bank timing
would require more PE signals to distinguish precisely. No gap cycle in this
run has zero ROB dispatch space or MatrixDmaLoad DTCM request backpressure.
Only Python profiling was changed for this investigation; Decode behavior was
not changed.
