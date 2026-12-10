"""512x128x512 GEMM through TMA and a shared 32 GB/s DRAMsim3 channel."""

from collections import Counter, deque
import gzip
import json
import os
from pathlib import Path
import struct

import cocotb
import numpy as np
from cocotb.triggers import ClockCycles, FallingEdge, ReadOnly, RisingEdge, Timer
from cocotb.utils import get_sim_time
from bazel_tools.tools.python.runfiles import runfiles

from coralnpu_test_utils.core_mini_axi_interface import CoreMiniAxiInterface
from coralnpu_test_utils.dramsim3 import Dramsim3


M = 512
N = 512
K = 128
HALF = 256
A_DDR = 0x20000000
B_DDR = 0x20010000
AS_DDR = 0x20020000
BS_DDR = 0x20024000
C_DDR = 0x20100000


async def profile_execution(dut, samples):
    """Observe control signals without changing the measured instruction stream."""
    scopes = {
        "pe": (dut.core.matrixCore.matrixCore.u_pe_ctrl,
               "rs1_read_valid_o rs2_read_valid_o cmd_valid_i cmd_ready_o "
               "state rs1_i rs2_i rd_i"),
        "ld": (dut.core.matrixCore.matrixCore.dma.u_matrix_dma_load,
               "cmd_pop command_complete dtcm_read_valid_o dtcm_read_ready_i"),
        "st": (dut.core.matrixCore.matrixCore.dma.u_matrix_dma_store,
               "cmd_pop command_complete dtcm_write_valid_o dtcm_write_ready_i"),
        "dispatch": (dut.core.score.dispatch,
                     "io_retirement_buffer_nSpace io_inst_0_valid io_inst_0_ready "
                     "io_inst_0_bits_inst io_inst_0_bits_addr"),
        "sb": (dut.core.score.matrixScoreboard, "io_isFull"),
        "tracker": (dut.core.score.memoryIssue.tracker,
                    "io_candidate_valid conflicts"),
        "mi": (dut.core.score.memoryIssue,
               "io_matrixCandidate_valid io_matrixIssueAllowed"),
        "tma": (dut.tma.engine,
                "state_q ddr_to_dtcm_q dtcm_line_q ddr_base_line_q "
                "done_valid_o done_ready_i"),
    }
    handles = {prefix + "." + name: getattr(scope, name)
               for prefix, (scope, names) in scopes.items() for name in names.split()}
    for name in ("read_addr_valid read_addr_ready read_addr_bits_len "
                 "read_data_valid read_data_ready read_data_bits_last").split():
        handles["axi." + name] = getattr(dut, "io_tma_axi_" + name)
    while True:
        await FallingEdge(dut.io_aclk)
        await ReadOnly()
        samples.append((float(get_sim_time(unit="ns")),
                        {name: int(handle.value) for name, handle in handles.items()}))


def summarize_execution(samples, start_ns, cycles):
    counts, idle_counts = Counter(), Counter()
    idle_heads = Counter()
    feeds, events, tma_intervals = [], [], []
    previous_tma_state, active_tma = 0, None
    for ns, s in samples:
        cycle = round((ns + 1 - start_ns) / 2)
        if not 0 <= cycle < cycles:
            continue
        feed = s["pe.rs1_read_valid_o"]
        if feed:
            feeds.append(cycle)
        elif s["dispatch.io_inst_0_valid"] and not s["dispatch.io_inst_0_ready"]:
            inst = s["dispatch.io_inst_0_bits_inst"]
            if inst & 0x7f == 0x2b:
                kind = {0: "CONFIG", 1: "STORE" if inst & (1 << 25) else "LOAD",
                        2: "MATMUL", 3: "MZERO"}[(inst >> 26) & 3]
            else:
                kind = "TMA" if inst & 0x7f == 0x0b else "SCALAR"
            idle_heads[(kind, s["dispatch.io_inst_0_bits_addr"],
                        s["dispatch.io_retirement_buffer_nSpace"] == 0)] += 1
        conditions = {
            "rob_full": s["dispatch.io_retirement_buffer_nSpace"] == 0,
            "scoreboard_full": s["sb.io_isFull"],
            "tracker_conflict": s["tracker.io_candidate_valid"] and s["tracker.conflicts"],
            "matrix_register_blocked": s["mi.io_matrixCandidate_valid"] and not s["mi.io_matrixIssueAllowed"],
            "load_dtcm_stall": s["ld.dtcm_read_valid_o"] and not s["ld.dtcm_read_ready_i"],
            "store_dtcm_stall": s["st.dtcm_write_valid_o"] and not s["st.dtcm_write_ready_i"],
            "weight_read": s["pe.rs2_read_valid_o"],
            "pe_command_stall": s["pe.cmd_valid_i"] and not s["pe.cmd_ready_o"],
        }
        for name, value in conditions.items():
            counts[name] += bool(value)
            idle_counts[name] += bool(value and not feed)
        for prefix in ("ld", "st"):
            for signal, event in (("cmd_pop", "start"), ("command_complete", "end")):
                if s[prefix + "." + signal]:
                    events.append(dict(cycle=cycle, event=prefix + "_" + event))
        if s["pe.cmd_valid_i"] and s["pe.cmd_ready_o"]:
            events.append(dict(cycle=cycle, event="matmul", a=s["pe.rs1_i"],
                               b=s["pe.rs2_i"], c=s["pe.rd_i"]))
        state = s["tma.state_q"]
        if state in (4, 5) and previous_tma_state != state:
            active_tma = dict(start=cycle, direction="load" if s["tma.ddr_to_dtcm_q"] else "store",
                              dtcm_address=s["tma.dtcm_line_q"] * 64,
                              ddr_address=s["tma.ddr_base_line_q"] * 64,
                              feed_cycles=0)
        if active_tma is not None:
            active_tma["feed_cycles"] += bool(feed)
            if s["tma.done_valid_o"] and s["tma.done_ready_i"]:
                active_tma.update(end=cycle, cycles=cycle - active_tma["start"] + 1)
                tma_intervals.append(active_tma)
                active_tma = None
        previous_tma_state = state
    assert len(feeds) == M * N * K // 1024, len(feeds)
    gaps = [dict(start=a + 1, cycles=b - a - 1)
            for a, b in zip(feeds, feeds[1:]) if b > a + 1]
    return dict(partition=dict(startup_cycles=feeds[0], feed_cycles=len(feeds),
                               internal_gap_cycles=sum(g["cycles"] for g in gaps),
                               tail_cycles=cycles - feeds[-1] - 1),
                counts=dict(counts), feed_idle_counts=dict(idle_counts),
                tma_intervals=tma_intervals, gaps=gaps, events=events,
                idle_dispatch_heads=[dict(kind=kind, pc=hex(pc), rob_full=full, cycles=count)
                                     for (kind, pc, full), count in idle_heads.most_common()],
                note="Activation feed is a scheduling proxy; stall counters overlap.")


def make_inputs():
    a = np.empty((M, K), dtype=np.int8)
    b = np.empty((N, K), dtype=np.int8)
    for row in range(M):
        for index in range(K):
            group, lane = divmod(index, 32)
            value = 0 if lane >= 4 else (3 + row % 29 + lane + group)
            a[row, index] = -value if value and (row + group + lane) & 1 else value
    for row in range(N):
        for index in range(K):
            group, lane = divmod(index, 32)
            value = 0 if lane >= 4 else (2 + row % 23 + 2 * lane + group)
            b[row, index] = -value if value and (row + 2 * group + lane) & 1 else value
    a_scale = np.array([[126 + (row + group) % 3 for row in range(M)]
                        for group in range(K // 32)], dtype=np.uint8)
    b_scale = np.array([[126 + (row + 2 * group) % 3 for row in range(N)]
                        for group in range(K // 32)], dtype=np.uint8)
    return a, b, a_scale, b_scale


def expected_gemm(a, b, a_scale, b_scale):
    expected = np.zeros((M, N), dtype=np.float64)
    for group in range(K // 32):
        dot = (a[:, group * 32:(group + 1) * 32].astype(np.int64) @
               b[:, group * 32:(group + 1) * 32].astype(np.int64).T)
        exponent = (a_scale[group].astype(np.int64)[:, None] +
                    b_scale[group].astype(np.int64)[None, :] - 254 - 12)
        expected += np.ldexp(dot.astype(np.float64), exponent)
    return expected.astype("<f4")


class TmaDramsim3Agent:
    """AXI 512-bit backing store whose accepted beats use DRAMsim3 timing."""

    def __init__(self, dut, backing, clock_ns=2.0):
        self.dut = dut
        self.backing = backing
        output = os.environ.get("CORAL_DRAMSIM3_OUTPUT_DIR")
        if not output:
            output = str(Path(os.environ.get("TEST_UNDECLARED_OUTPUTS_DIR", ".")) /
                         "dramsim3")
        self.dram = Dramsim3(os.environ["CORAL_DRAMSIM3_LIBRARY"],
                            os.environ["CORAL_DRAMSIM3_CONFIG"], output, clock_ns)
        self.reads = deque()
        self.writes = deque()
        self.read_issue = deque()
        self.write_issue = deque()
        self.write_data = deque()
        self.pending = {}
        self.next_context = 0
        self.completed_beats = {"read": 0, "write": 0}
        self.accepted_beats = {"read": 0, "write": 0}
        self.axi_cycles = 0
        self.max_read_outstanding = 0
        self.max_write_outstanding = 0
        self.submit_write_first = False
        self._drive_idle()

    def _drive_idle(self):
        self.dut.io_tma_axi_read_addr_ready.value = 0
        self.dut.io_tma_axi_read_data_valid.value = 0
        for field in ("id", "data", "resp", "last"):
            getattr(self.dut, "io_tma_axi_read_data_bits_" + field).value = 0
        self.dut.io_tma_axi_write_addr_ready.value = 0
        self.dut.io_tma_axi_write_data_ready.value = 0
        self.dut.io_tma_axi_write_resp_valid.value = 0
        self.dut.io_tma_axi_write_resp_bits_id.value = 0
        self.dut.io_tma_axi_write_resp_bits_resp.value = 0

    def _read_done(self, burst):
        return burst["done"] == burst["beats"]

    def _write_done(self, burst):
        return (burst["w_received"] == burst["beats"] and
                burst["dram_done"] == burst["beats"])

    def _advance_dram(self):
        for write, context in self.dram.advance():
            kind, burst, beat = context
            if kind == "read":
                burst["data"][beat] = self.backing.get(
                    burst["addr"] + beat * 64, bytes(64))
                burst["done"] += 1
                self.completed_beats["read"] += 1
            else:
                burst["dram_done"] += 1
                self.completed_beats["write"] += 1

    def _submit_one(self):
        # The single x64 DDR channel shares command/data bandwidth across R/W.
        queues = ((self.write_issue, self.read_issue) if self.submit_write_first
                  else (self.read_issue, self.write_issue))
        for queue in queues:
            if not queue:
                continue
            kind, burst, beat = queue[0]
            tag_context = (kind, burst, beat)
            if self.dram.submit(burst["addr"] + beat * 64,
                                kind == "write", tag_context):
                queue.popleft()
                self.accepted_beats[kind] += 1
                self.submit_write_first = not self.submit_write_first
                return

    def _drive_responses(self):
        read_burst = self.reads[0] if self.reads else None
        can_present_read = (read_burst is not None and
                            read_burst["sent"] < read_burst["beats"] and
                            read_burst["data"][read_burst["sent"]] is not None)
        self.dut.io_tma_axi_read_data_valid.value = int(can_present_read)
        if can_present_read:
            beat = read_burst["sent"]
            self.dut.io_tma_axi_read_data_bits_id.value = 0
            self.dut.io_tma_axi_read_data_bits_data.value = int.from_bytes(
                read_burst["data"][beat], "little")
            self.dut.io_tma_axi_read_data_bits_resp.value = 0
            self.dut.io_tma_axi_read_data_bits_last.value = int(
                beat + 1 == read_burst["beats"])

        write_burst = self.writes[0] if self.writes else None
        can_present_b = write_burst is not None and self._write_done(write_burst)
        self.dut.io_tma_axi_write_resp_valid.value = int(can_present_b)
        self.dut.io_tma_axi_write_resp_bits_id.value = 0
        self.dut.io_tma_axi_write_resp_bits_resp.value = 0

    async def run(self):
        while True:
            await FallingEdge(self.dut.io_aclk)
            self.axi_cycles += 1
            self._advance_dram()
            self._submit_one()

            self.dut.io_tma_axi_read_addr_ready.value = int(len(self.reads) < 8)
            self.dut.io_tma_axi_write_addr_ready.value = int(len(self.writes) < 8)
            self.dut.io_tma_axi_write_data_ready.value = int(bool(self.write_data))
            self._drive_responses()
            await Timer(1, unit="ps")

            ar_fire = (int(self.dut.io_tma_axi_read_addr_valid.value) and
                       int(self.dut.io_tma_axi_read_addr_ready.value))
            aw_fire = (int(self.dut.io_tma_axi_write_addr_valid.value) and
                       int(self.dut.io_tma_axi_write_addr_ready.value))
            r_fire = (int(self.dut.io_tma_axi_read_data_valid.value) and
                      int(self.dut.io_tma_axi_read_data_ready.value))
            w_fire = (int(self.dut.io_tma_axi_write_data_valid.value) and
                      int(self.dut.io_tma_axi_write_data_ready.value))
            b_fire = (int(self.dut.io_tma_axi_write_resp_valid.value) and
                      int(self.dut.io_tma_axi_write_resp_ready.value))

            ar = None
            if ar_fire:
                address = int(self.dut.io_tma_axi_read_addr_bits_addr.value)
                beats = int(self.dut.io_tma_axi_read_addr_bits_len.value) + 1
                assert address % 64 == 0
                assert int(self.dut.io_tma_axi_read_addr_bits_size.value) == 6
                assert int(self.dut.io_tma_axi_read_addr_bits_burst.value) == 1
                assert int(self.dut.io_tma_axi_read_addr_bits_id.value) == 0
                ar = dict(addr=address, beats=beats, sent=0, done=0,
                          data=[None] * beats)

            aw = None
            if aw_fire:
                address = int(self.dut.io_tma_axi_write_addr_bits_addr.value)
                beats = int(self.dut.io_tma_axi_write_addr_bits_len.value) + 1
                assert address % 64 == 0
                assert int(self.dut.io_tma_axi_write_addr_bits_size.value) == 6
                assert int(self.dut.io_tma_axi_write_addr_bits_burst.value) == 1
                assert int(self.dut.io_tma_axi_write_addr_bits_id.value) == 0
                aw = dict(addr=address, beats=beats, w_received=0,
                          dram_done=0, b_sent=False)

            wdata = None
            if w_fire:
                assert self.write_data and self.write_data[0]["w_received"] < self.write_data[0]["beats"]
                burst = self.write_data[0]
                beat = burst["w_received"]
                data = int(self.dut.io_tma_axi_write_data_bits_data.value).to_bytes(
                    64, "little")
                last = int(self.dut.io_tma_axi_write_data_bits_last.value)
                assert last == int(beat + 1 == burst["beats"])
                assert int(self.dut.io_tma_axi_write_data_bits_strb.value) == (1 << 64) - 1
                wdata = (burst, beat, data)

            await RisingEdge(self.dut.io_aclk)

            if ar is not None:
                self.reads.append(ar)
                for beat in range(ar["beats"]):
                    self.read_issue.append(("read", ar, beat))
            if aw is not None:
                self.writes.append(aw)
                self.write_data.append(aw)
            if wdata is not None:
                burst, beat, data = wdata
                self.backing[burst["addr"] + beat * 64] = data
                burst["w_received"] += 1
                self.write_issue.append(("write", burst, beat))
                if burst["w_received"] == burst["beats"]:
                    self.write_data.popleft()
            if r_fire:
                self.reads[0]["sent"] += 1
                if self._read_done(self.reads[0]) and self.reads[0]["sent"] == self.reads[0]["beats"]:
                    self.reads.popleft()
            if b_fire:
                self.writes.popleft()

            self.max_read_outstanding = max(self.max_read_outstanding, len(self.reads))
            self.max_write_outstanding = max(self.max_write_outstanding, len(self.writes))

    def drained(self):
        return not (self.reads or self.writes or self.write_data or self.read_issue or self.write_issue or
                    self.dram.pending)


@cocotb.test()
async def c_api_tma_dramsim3_gemm(dut):
    a, b, a_scale, b_scale = make_inputs()
    expected = expected_gemm(a, b, a_scale, b_scale)
    backing = {}
    for base, data in ((A_DDR, a.reshape(-1)), (B_DDR, b.reshape(-1)),
                       (AS_DDR, a_scale.reshape(-1)), (BS_DDR, b_scale.reshape(-1))):
        raw = data.view(np.uint8).tobytes()
        for offset in range(0, len(raw), 64):
            backing[base + offset] = raw[offset:offset + 64]

    core = CoreMiniAxiInterface(dut, clock_ns=2.0)
    await core.init()
    await core.reset()
    cocotb.start_soon(core.clock.start())
    dram = TmaDramsim3Agent(dut, backing, clock_ns=2.0)
    dram_task = cocotb.start_soon(dram.run())
    elf_path = runfiles.Create().Rlocation(
        "coralnpu_hw/tests/cocotb/matrix_tma_dramsim3_gemm_program.elf")
    with open(elf_path, "rb") as elf:
        entry = await core.load_elf(elf)

    profile_samples = []
    profile_task = cocotb.start_soon(profile_execution(dut, profile_samples))
    start_ns = float(get_sim_time(unit="ns"))
    await core.execute_from(entry)
    await core.wait_for_halted(timeout_cycles=2_000_000)
    halted_ns = float(get_sim_time(unit="ns"))
    profile_task.cancel()
    await ClockCycles(dut.io_aclk, 4)

    assert not int(dut.io_fault.value), "CPU fault during TMA/DRAMsim3 GEMM"
    await ClockCycles(dut.io_aclk, 2048)
    assert dram.drained(), "DRAMsim3 still had transactions after GEMM completion"
    raw_output = b"".join(dram.backing.get(C_DDR + offset, bytes(64))
                            for offset in range(0, M * N * 4, 64))
    actual = np.frombuffer(raw_output, dtype="<f4").reshape(M, N)
    if not np.array_equal(actual, expected):
        mismatch = np.argwhere(actual != expected)
        first = tuple(mismatch[0]) if len(mismatch) else None
        raise AssertionError(
            f"DDR GEMM mismatch count={len(mismatch)} first={first} "
            f"got={actual[first] if first else None} expected={expected[first] if first else None}")

    summary = dram.dram.summary()
    assert summary["ddr_peak_gb_per_s_shared"] == 32.0, summary
    assert summary["completed"] == {"read": 2112, "write": 16384}, summary

    cycles = round((halted_ns - start_ns) / 2.0)
    profile = summarize_execution(profile_samples, start_ns, cycles)
    stores = [item for item in profile["tma_intervals"] if item["direction"] == "store"]
    expected_store_addresses = []
    for quadrant in range(4):
        m_half, n_half = divmod(quadrant, 2)
        for row in range(0, HALF, 64):
            dtcm = 0x10000 + (2 + n_half) * 256 * 1024 + row * HALF * 4
            ddr = C_DDR + ((m_half * HALF + row) * N + n_half * HALF) * 4
            expected_store_addresses.append((dtcm, ddr))
    assert [(item["dtcm_address"], item["ddr_address"]) for item in stores] == expected_store_addresses
    assert all(item["feed_cycles"] > 0 for item in stores[:-1]), stores
    matmuls = [(item["a"], item["b"], item["c"]) for item in profile["events"]
               if item["event"] == "matmul"]
    register_pattern = [(0, 1, 4), (0, 2, 5), (0, 3, 6), (0, 1, 7),
                        (2, 3, 4), (2, 0, 5), (2, 1, 6), (2, 3, 7)]
    assert matmuls == register_pattern * 16, matmuls
    metrics = dict(
        verified=True, dimensions=dict(m=M, k=K, n=N),
        output_tiles="four 256x256 FP32 quadrants",
        output_tma_commands=len(stores), output_tma_bytes_per_command=64 * 1024,
        store_activation_overlap_cycles=sum(item["feed_cycles"] for item in stores),
        dtcm_blocks=dict(inputs="blocks 0/1", c_ping_pong="blocks 2/3"),
        memory=summary, elapsed_cycles=cycles,
        elapsed_ns=halted_ns - start_ns,
        peak_macs_per_cycle=1024, logical_macs=M * N * K,
        logical_macs_per_cycle=(M * N * K) / cycles,
        utilization_percent=(M * N * K) / cycles / 1024 * 100,
        max_tma_read_bursts=dram.max_read_outstanding,
        max_tma_write_bursts=dram.max_write_outstanding,
    )
    output = Path(os.environ.get("TEST_UNDECLARED_OUTPUTS_DIR", "."))
    output.mkdir(parents=True, exist_ok=True)
    (output / "tma_dramsim3_gemm_profile.json").write_text(
        json.dumps(profile, indent=2) + "\n")
    with gzip.open(output / "tma_dramsim3_gemm_samples.json.gz", "wt") as stream:
        json.dump(profile_samples, stream)
    (output / "tma_dramsim3_gemm_metrics.json").write_text(
        json.dumps(metrics, indent=2) + "\n")
    dut._log.info("Verified TMA + DRAMsim3 GEMM: %s", json.dumps(metrics, sort_keys=True))
    dram_task.cancel()
    dram.dram.close()
