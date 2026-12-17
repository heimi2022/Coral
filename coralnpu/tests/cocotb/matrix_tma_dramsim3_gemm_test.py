"""DDR GEMM through TMA and a shared 32 GB/s DRAMsim3 channel."""

from array import array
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

from coralnpu_test_utils.core_mini_axi_interface import CoreMiniAxiInterface, RetirementTrace
from coralnpu_test_utils.dramsim3 import Dramsim3


M = 512
N = 512
HALF = 256
A_DDR = 0x20000000
B_DDR = 0x20010000
AS_DDR = 0x20020000
BS_DDR = 0x20024000
C_DDR = 0x20100000


async def profile_execution(dut, observe, compact=False):
    """Observe control signals without changing the measured instruction stream."""
    scoreboard_signals = " ".join(
        f"valid_{i} issued_{i} ages_{i}_position ages_{i}_index "
        f"access_q_{i}_isMatmul access_q_{i}_readC access_q_{i}_writeC"
        for i in range(24))
    matrix_candidate_signals = " ".join(
        f"io_candidates_{i}_valid io_issueAllowed_{i} "
        f"io_candidates_{i}_bits_robAge_position "
        f"io_candidates_{i}_bits_robAge_index "
        f"io_candidates_{i}_bits_instruction_readC "
        f"io_candidates_{i}_bits_instruction_writeC"
        for i in range(8))
    scopes = {
        "pe": (dut.core.matrixCore.matrixCore.u_pe_ctrl,
               "rs1_read_valid_o rs2_read_valid_o cmd_valid_i cmd_ready_o "
               "state rs1_i rs2_i rd_i"),
        "ld": (dut.core.matrixCore.matrixCore.dma.u_matrix_dma_load,
               "cmd_pop command_complete dtcm_read_valid_o dtcm_read_ready_i"),
        "st": (dut.core.matrixCore.matrixCore.dma.u_matrix_dma_store,
               "cmd_pop command_complete read_fire write_fire "
               "dtcm_write_valid_o dtcm_write_ready_i"),
        "dispatch": (dut.core.score.dispatch,
                     "io_retirement_buffer_nSpace io_inst_0_valid io_inst_0_ready "
                     "io_inst_0_bits_inst io_inst_0_bits_addr io_scoreboard_regd "
                     "io_scoreboard_comb"),
        "sb": (dut.core.score.matrixScoreboard, "io_isFull " + scoreboard_signals),
        "matrix_queue": (dut.core.score.matrixIssueQueue,
                         "io_enqReady io_active " + matrix_candidate_signals +
                         " io_matmulDeq_valid io_zeroDeq_valid"),
        "matrix_queue_state": (dut.core.score.matrixIssueQueue["__SYM__queue"],
                               "count io_enq_ready"),
        "tracker": (dut.core.score.memoryIssue.tracker,
                    "io_candidate_valid conflicts"),
        "mi": (dut.core.score.memoryIssue,
               "io_matrixCandidate_valid io_matrixIssueAllowed"),
        "mi_lsu": (dut.core.score.memoryIssue,
                   "io_lsuIssue_valid io_lsuIssue_ready io_lsuIssue_bits_uop_addr "
                   "io_lsuIssue_bits_uop_rd io_lsuIssue_bits_uop_op "
                   "io_lsuIssue_bits_uop_robAge_index"),
        "mi_queue": (dut.core.score.memoryIssue["__SYM__queue"], "count"),
        "mi_queue_state": (dut.core.score.memoryIssue["__SYM__queue"],
                            "recheckPending io_candidate_valid "
                            "io_candidate_bits_request_robAge_index "
                            "io_candidate_bits_request_isStore "
                            "io_candidate_bits_request_rangeStart "
                            "io_candidate_bits_request_rangeEnd "
                            "io_candidate_bits_request_addressKnown "
                            "io_candidate_bits_tracked io_selection_bits_kind "
                            "io_lsuOrderAllowed"),
        "lsu": (dut.core.score.lsu,
                "io_issue_valid io_issue_ready io_dbus_valid io_dbus_ready io_dbus_addr"),
        "tma": (dut.tma.engine,
                "state_q ddr_to_dtcm_q dtcm_line_q ddr_base_line_q "
                "done_valid_o done_ready_i"),
    }
    if compact:
        scopes["sb"] = (scopes["sb"][0], "io_isFull")
        for prefix in ("mi_lsu", "mi_queue", "mi_queue_state", "lsu"):
            del scopes[prefix]
    handles = {prefix + "." + name: getattr(scope, name)
               for prefix, (scope, names) in scopes.items() for name in names.split()}
    if not compact:
        for name in ("read_addr_valid read_addr_ready read_addr_bits_len "
                     "read_data_valid read_data_ready read_data_bits_last").split():
            handles["axi." + name] = getattr(dut, "io_tma_axi_" + name)
    while True:
        await FallingEdge(dut.io_aclk)
        await ReadOnly()
        observe(float(get_sim_time(unit="ns")),
                {name: int(handle.value) for name, handle in handles.items()})


def profile_summary(start_ns, k):
    counts, idle_counts = Counter(), Counter()
    idle_heads = Counter()
    events, tma_intervals, gaps = [], [], []
    first_feed, last_feed, feed_count = None, None, 0
    gap_queue_sum, gap = 0, None
    previous_tma_state, active_tma = 0, None
    sample = yield
    while sample is not None:
        ns, s = sample
        sample = yield
        cycle = round((ns + 1 - start_ns) / 2)
        if cycle < 0:
            continue
        feed = s["pe.rs1_read_valid_o"]
        if feed:
            if first_feed is None:
                first_feed = cycle
            last_feed = cycle
            feed_count += 1
            if gap is not None:
                gap["matrix_queue_count_avg"] = gap_queue_sum / gap["cycles"]
                gaps.append(gap)
                gap_queue_sum, gap = 0, None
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
            "matrix_issue_queue_full": not s["matrix_queue.io_enqReady"],
            "matrix_compute_issue_blocked": any(
                s[f"matrix_queue.io_candidates_{i}_valid"] and
                not s[f"matrix_queue.io_issueAllowed_{i}"] for i in range(8)),
        }
        for name, value in conditions.items():
            counts[name] += bool(value)
            idle_counts[name] += bool(value and not feed)
        if not feed and last_feed is not None:
            queue_count = s["matrix_queue_state.count"]
            if gap is None:
                gap = dict(start=cycle, cycles=0, matrix_queue_full_cycles=0,
                           matrix_queue_count_min=queue_count, matrix_queue_count_max=queue_count,
                           blocked_compute_candidate_cycles=0)
            gap["cycles"] += 1
            gap["matrix_queue_full_cycles"] += conditions["matrix_issue_queue_full"]
            gap["matrix_queue_count_min"] = min(gap["matrix_queue_count_min"], queue_count)
            gap["matrix_queue_count_max"] = max(gap["matrix_queue_count_max"], queue_count)
            gap["blocked_compute_candidate_cycles"] += conditions["matrix_compute_issue_blocked"]
            gap_queue_sum += queue_count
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
    cycles = yield
    assert feed_count == M * N * k // 1024, feed_count
    yield dict(partition=dict(startup_cycles=first_feed, feed_cycles=feed_count,
                               internal_gap_cycles=sum(g["cycles"] for g in gaps),
                               tail_cycles=cycles - last_feed - 1),
                counts=dict(counts), feed_idle_counts=dict(idle_counts),
                tma_intervals=tma_intervals, gaps=gaps, events=events,
                idle_dispatch_heads=[dict(kind=kind, pc=hex(pc), rob_full=full, cycles=count)
                                     for (kind, pc, full), count in idle_heads.most_common()],
                note="Activation feed is a scheduling proxy; stall counters overlap.")


def make_inputs(k):
    a = np.empty((M, k), dtype=np.int8)
    b = np.empty((N, k), dtype=np.int8)
    for row in range(M):
        for index in range(k):
            group, lane = divmod(index, 32)
            magnitude_group = group % 17 if k > 2048 else group
            value = 0 if lane >= 4 else (3 + row % 29 + lane + magnitude_group)
            a[row, index] = -value if value and (row + group + lane) & 1 else value
    for row in range(N):
        for index in range(k):
            group, lane = divmod(index, 32)
            magnitude_group = group % 17 if k > 2048 else group
            value = 0 if lane >= 4 else (2 + row % 23 + 2 * lane + magnitude_group)
            b[row, index] = -value if value and (row + 2 * group + lane) & 1 else value
    a_scale = np.array([[126 + (row + group) % 3 for row in range(M)]
                        for group in range(k // 32)], dtype=np.uint8)
    b_scale = np.array([[126 + (row + 2 * group) % 3 for row in range(N)]
                        for group in range(k // 32)], dtype=np.uint8)
    return a, b, a_scale, b_scale


def expected_gemm(a, b, a_scale, b_scale):
    expected = np.zeros((M, N), dtype=np.float64)
    for group in range(a.shape[1] // 32):
        dot = (a[:, group * 32:(group + 1) * 32].astype(np.int64) @
               b[:, group * 32:(group + 1) * 32].astype(np.int64).T)
        exponent = (a_scale[group].astype(np.int64)[:, None] +
                    b_scale[group].astype(np.int64)[None, :] - 254 - 12)
        expected += np.ldexp(dot.astype(np.float64), exponent)
    return expected.astype("<f4")


class TmaDramsim3Agent:
    """AXI 512-bit backing store whose accepted beats use DRAMsim3 timing."""

    def __init__(self, dut, backing, run_name, clock_ns=2.0):
        self.dut = dut
        self.backing = backing
        output = os.environ.get("CORAL_DRAMSIM3_OUTPUT_DIR")
        if not output:
            output = str(Path(os.environ.get("TEST_UNDECLARED_OUTPUTS_DIR", ".")) /
                         "dramsim3")
        self.dram = Dramsim3(os.environ["CORAL_DRAMSIM3_LIBRARY"],
                            os.environ["CORAL_DRAMSIM3_CONFIG"],
                            Path(output) / run_name, clock_ns)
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
    elf_name = ("matrix_tma_dramsim3_gemm_itcm64_program.elf"
                if "_ITCM64KB_" in dut._name else "matrix_tma_dramsim3_gemm_program.elf")
    await run_gemm(dut, 128, elf_name)


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k256(dut):
    await run_gemm(dut, 256, "matrix_tma_dramsim3_gemm_k256_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k512(dut):
    await run_gemm(dut, 512, "matrix_tma_dramsim3_gemm_k512_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k1024(dut):
    await run_gemm(dut, 1024, "matrix_tma_dramsim3_gemm_k1024_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k1152(dut):
    await run_gemm(dut, 1152, "matrix_tma_dramsim3_gemm_k1152_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k1408(dut):
    await run_gemm(dut, 1408, "matrix_tma_dramsim3_gemm_k1408_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k1664(dut):
    await run_gemm(dut, 1664, "matrix_tma_dramsim3_gemm_k1664_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k1920(dut):
    await run_gemm(dut, 1920, "matrix_tma_dramsim3_gemm_k1920_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k2048(dut):
    await run_gemm(dut, 2048, "matrix_tma_dramsim3_gemm_k2048_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k2304(dut):
    await run_gemm(dut, 2304, "matrix_tma_dramsim3_gemm_k2304_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k2816(dut):
    await run_gemm(dut, 2816, "matrix_tma_dramsim3_gemm_k2816_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k3328(dut):
    await run_gemm(dut, 3328, "matrix_tma_dramsim3_gemm_k3328_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k3840(dut):
    await run_gemm(dut, 3840, "matrix_tma_dramsim3_gemm_k3840_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k4096(dut):
    await run_gemm(dut, 4096, "matrix_tma_dramsim3_gemm_k4096_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k4352(dut):
    await run_gemm(dut, 4352, "matrix_tma_dramsim3_gemm_k4352_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k4864(dut):
    await run_gemm(dut, 4864, "matrix_tma_dramsim3_gemm_k4864_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k5376(dut):
    await run_gemm(dut, 5376, "matrix_tma_dramsim3_gemm_k5376_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k5888(dut):
    await run_gemm(dut, 5888, "matrix_tma_dramsim3_gemm_k5888_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k6400(dut):
    await run_gemm(dut, 6400, "matrix_tma_dramsim3_gemm_k6400_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k6912(dut):
    await run_gemm(dut, 6912, "matrix_tma_dramsim3_gemm_k6912_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k7424(dut):
    await run_gemm(dut, 7424, "matrix_tma_dramsim3_gemm_k7424_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k7936(dut):
    await run_gemm(dut, 7936, "matrix_tma_dramsim3_gemm_k7936_program.elf")


@cocotb.test()
async def c_api_tma_dramsim3_gemm_k8192(dut):
    await run_gemm(dut, 8192, "matrix_tma_dramsim3_gemm_k8192_program.elf")


def expected_streamed_loads(inputs, k):
    addresses = []
    a, b, a_scale, b_scale = inputs
    bank = 0x10000
    for quadrant in (0, 1, 3, 2):
        m_half, n_half = divmod(quadrant, 2)
        col = n_half * HALF
        for row in range(m_half * HALF, (m_half + 1) * HALF, 64):
            for slice_index in range((k + HALF - 1) // HALF):
                k_offset = slice_index * HALF
                scale_row = k_offset // 32
                addresses.extend((
                    (bank, a[0] + row * a[1] + k_offset),
                    (bank + 0x20000, a_scale[0] + scale_row * a_scale[1] + row),
                    (bank + 0x10000, b[0] + col * b[1] + k_offset),
                    (bank + 0x21000, b_scale[0] + scale_row * b_scale[1] + col),
                ))
                bank = 0x50000 if bank == 0x10000 else 0x10000
    return addresses


def expected_split_k_loads(inputs, k):
    addresses = []
    block_bytes = 256 * 1024
    # Each pair is (operand index, M/N half). A is kept across N changes
    # and B is kept when traversing from the top right to the bottom right.
    for operands in (((0, 0), (1, 0)), ((1, 1),), ((0, 1),), ((1, 0),)):
        for k_block in range(k // HALF):
            if k == 1024:
                bank, slot = k_block % 2, k_block // 2
                dtcm = 0x10000 + bank * block_bytes + slot * 128 * 1024
                scale_dtcm = (0x10000 + (2 + bank) * block_bytes +
                              block_bytes - 8192 + slot * 4096)
                scale_gap = 2048
            else:
                dtcm = 0x10000 + k_block * block_bytes
                scale_dtcm = dtcm + 0x20000
                scale_gap = 4096
            for operand, half in operands:
                base, stride, _ = inputs[operand]
                scale, scale_stride, _ = inputs[operand + 2]
                addresses.extend((
                    (dtcm + operand * 0x10000, base + half * HALF * stride + k_block * HALF),
                    (scale_dtcm + operand * scale_gap,
                     scale + half * HALF + k_block * (HALF // 32) * scale_stride),
                ))
    return addresses


async def run_gemm(dut, k, elf_name):
    writeback_rows = 64
    writeback_commands = 4 * (HALF // writeback_rows)
    split_k = k >= 512
    streamed = k > 1024
    long_stream = streamed and k != 2048
    load_commands = (4 * writeback_commands * ((k + HALF - 1) // HALF) if streamed else
                     10 * (k // HALF) if split_k else 8)
    tma_commands = load_commands + writeback_commands
    a, b, a_scale, b_scale = make_inputs(k)
    expected = expected_gemm(a, b, a_scale, b_scale)
    backing = {}
    inputs = ((A_DDR, k, a), (B_DDR, k, b), (AS_DDR, M, a_scale), (BS_DDR, N, b_scale))
    c_stride = N * 4
    c_ddr = C_DDR
    if k == 256:
        inputs = ((A_DDR, 320, a), (0x20040000, 384, b),
                  (0x20080000, 576, a_scale), (0x20084000, 640, b_scale))
        c_stride += 64
    elif k == 512:
        inputs = ((A_DDR, 576, a), (0x20060000, 640, b),
                  (0x200c0000, 576, a_scale), (0x200c4000, 640, b_scale))
        c_stride += 64
    elif k == 1024:
        inputs = ((A_DDR, 1088, a), (0x20090000, 1152, b),
                  (0x20120000, 576, a_scale), (0x20128000, 640, b_scale))
        c_stride += 64
        c_ddr = 0x20200000
    elif long_stream:
        inputs = ((A_DDR, k + 64, a), (0x20500000, k + 128, b),
                  (0x20a00000, 576, a_scale), (0x20a40000, 640, b_scale))
        c_stride += 64
        c_ddr = 0x20b00000
    elif streamed:
        inputs = ((A_DDR, 2112, a), (0x20110000, 2176, b),
                  (0x20230000, 576, a_scale), (0x20240000, 640, b_scale))
        c_stride += 64
        c_ddr = 0x20300000
    for base, stride, data in inputs:
        for row, values in enumerate(data):
            raw = values.tobytes()
            for offset in range(0, len(raw), 64):
                backing[base + row * stride + offset] = raw[offset:offset + 64]
    padding = b"\x5a" * 64
    if c_stride != N * 4:
        for row in range(M):
            backing[c_ddr + row * c_stride + N * 4] = padding

    core = CoreMiniAxiInterface(dut, clock_ns=2.0)
    await core.init()
    await core.reset()
    cocotb.start_soon(core.clock.start())
    dram = TmaDramsim3Agent(dut, backing, Path(elf_name).stem, clock_ns=2.0)
    dram_task = cocotb.start_soon(dram.run())
    elf_path = runfiles.Create().Rlocation(f"coralnpu_hw/tests/cocotb/{elf_name}")
    with open(elf_path, "rb") as elf:
        entry = await core.load_elf(elf)

    start_ns = float(get_sim_time(unit="ns"))
    profile_samples = []
    summary_receiver = profile_summary(start_ns, k)
    next(summary_receiver)

    def observe(ns, signals):
        summary_receiver.send((ns, signals))
        if not long_stream:
            profile_samples.append((ns, signals))

    profile_task = cocotb.start_soon(profile_execution(dut, observe, compact=streamed))
    retirement_trace = RetirementTrace(dut)
    retirement_counts = Counter()
    rob_occupancy = array("H")
    rob_first_cycle = None

    async def monitor_retirements():
        nonlocal rob_first_cycle
        while True:
            await RisingEdge(dut.io_aclk)
            for _, record in retirement_trace.sample():
                assert not record.trap, f"Retired trap at {record.pc:#x}"
                retirement_counts["compressed_instructions"] += bool(record.compressed)
                if record.inst == 0x0000100f and retirement_counts["tma"] == tma_commands:
                    assert dram.drained(), "GEMM fence retired before DDR drained"
                    assert dram.completed_beats["write"] == M * N * 4 // 64
                    retirement_counts["gemm_fence"] += 1
                if record.inst & 0x7f == 0x0b:
                    retirement_counts["tma"] += 1
                elif record.inst & 0x7f == 0x2b and (record.inst >> 26) & 3 == 2:
                    retirement_counts["matmul"] += 1
            now_ns = float(get_sim_time(unit="ns"))
            cycle = round((now_ns + 1 - start_ns) / 2)
            if rob_first_cycle is None:
                rob_first_cycle = cycle
            rob_occupancy.append(len(retirement_trace.dispatched))

    retirement_task = cocotb.start_soon(monitor_retirements())
    await core.execute_from(entry)
    await core.wait_for_halted(timeout_cycles=max(2_000_000, 512 * k))
    halted_ns = float(get_sim_time(unit="ns"))
    assert dram.drained(), "DRAMsim3 still had transactions at GEMM program halt"
    profile_task.cancel()
    await ClockCycles(dut.io_aclk, 4)
    retirement_task.cancel()

    assert not int(dut.io_fault.value), "CPU fault during TMA/DRAMsim3 GEMM"
    assert retirement_counts["gemm_fence"] == 1, retirement_counts
    raw_output = b"".join(dram.backing[c_ddr + row * c_stride + offset]
                         for row in range(M) for offset in range(0, N * 4, 64))
    if c_stride != N * 4:
        assert all(dram.backing[c_ddr + row * c_stride + N * 4] == padding
                   for row in range(M)), "GEMM overwrote C row padding"
    actual = np.frombuffer(raw_output, dtype="<f4").reshape(M, N)
    if not np.array_equal(actual, expected):
        mismatch = np.argwhere(actual != expected)
        first = tuple(mismatch[0]) if len(mismatch) else None
        raise AssertionError(
            f"DDR GEMM mismatch count={len(mismatch)} first={first} "
            f"got={actual[first] if first else None} expected={expected[first] if first else None}")

    summary = dram.dram.summary()
    assert summary["ddr_peak_gb_per_s_shared"] == 32.0, summary
    # Split K reloads one B half when moving from bottom right to bottom left.
    input_rows = (writeback_commands * (writeback_rows + HALF) if streamed else
                  M + N + (HALF if split_k else 0))
    assert summary["completed"] == {
        "read": input_rows * (k + k // 32) // 64,
        "write": M * N * 4 // 64,
    }, summary

    cycles = round((halted_ns - start_ns) / 2.0)
    summary_receiver.send(None)
    profile = summary_receiver.send(cycles)
    for gap in profile["gaps"]:
        start = max(0, gap["start"] - rob_first_cycle)
        end = max(0, gap["start"] + gap["cycles"] - rob_first_cycle)
        occupied = rob_occupancy[start:end]
        if occupied:
            gap["rob_occupancy_min"] = min(occupied)
            gap["rob_occupancy_max"] = max(occupied)
            gap["rob_occupancy_avg"] = sum(occupied) / len(occupied)
    stores = [item for item in profile["tma_intervals"] if item["direction"] == "store"]
    if split_k:
        loads = [(item["dtcm_address"], item["ddr_address"])
                 for item in profile["tma_intervals"] if item["direction"] == "load"]
        if streamed:
            assert loads == expected_streamed_loads(inputs, k), loads
            assert sum(event["event"] == "st_start" for event in profile["events"]) == 4 * writeback_commands
        else:
            assert Counter(loads) == Counter(expected_split_k_loads(inputs, k)), loads
    expected_store_addresses = []
    quadrants = (0, 1, 3, 2) if split_k else range(4)
    for group_quadrant, quadrant in enumerate(quadrants):
        m_half, n_half = divmod(quadrant, 2)
        for slab, row in enumerate(range(0, HALF, writeback_rows)):
            group = group_quadrant * (HALF // writeback_rows) + slab
            bank, slot = (n_half, slab) if k == 256 else (group % 2, (group // 2) % 4)
            if k >= 1024:
                slot = 0
            dtcm = 0x10000 + (2 + bank) * 256 * 1024 + slot * 64 * 1024
            ddr = c_ddr + (m_half * HALF + row) * c_stride + n_half * HALF * 4
            expected_store_addresses.append((dtcm, ddr))
    assert [(item["dtcm_address"], item["ddr_address"]) for item in stores] == expected_store_addresses
    if not split_k:
        assert all(item["feed_cycles"] > 0 for item in stores[:-1]), stores
    matmuls = [(item["a"], item["b"], item["c"]) for item in profile["events"]
               if item["event"] == "matmul"]
    # Independent C registers may issue in a different order. Each C register
    # must still accumulate all K tiles in order, once for each output group.
    for c, even_b, odd_b in ((4, 1, 3), (5, 2, 0), (6, 3, 1), (7, 1, 3)):
        accumulations = [(a, b) for a, b, target in matmuls if target == c]
        assert accumulations == [(0, even_b), (2, odd_b)] * (16 * (k // 128)), (c, accumulations)
    assert retirement_counts["matmul"] == len(matmuls), retirement_counts
    assert retirement_counts["tma"] == len(profile["tma_intervals"]) == tma_commands, retirement_counts
    metrics = dict(
        verified=True, dimensions=dict(m=M, k=k, n=N),
        output_tiles="four 256x256 FP32 quadrants",
        output_tma_commands=len(stores), output_tma_bytes_per_command=writeback_rows * HALF * 4,
        store_activation_overlap_cycles=sum(item["feed_cycles"] for item in stores),
        dtcm_blocks=dict(inputs="blocks 0/1", c_ping_pong="blocks 2/3"),
        memory=summary, elapsed_cycles=cycles,
        elapsed_ns=halted_ns - start_ns,
        peak_macs_per_cycle=1024, logical_macs=M * N * k,
        logical_macs_per_cycle=(M * N * k) / cycles,
        utilization_percent=(M * N * k) / cycles / 1024 * 100,
        max_tma_read_bursts=dram.max_read_outstanding,
        max_tma_write_bursts=dram.max_write_outstanding,
        retirement_counts=dict(retirement_counts),
    )
    output = Path(os.environ.get("TEST_UNDECLARED_OUTPUTS_DIR", "."))
    output.mkdir(parents=True, exist_ok=True)
    (output / "tma_dramsim3_gemm_profile.json").write_text(
        json.dumps(profile, indent=2) + "\n")
    if not long_stream:
        with gzip.open(output / "tma_dramsim3_gemm_samples.json.gz", "wt") as stream:
            json.dump(profile_samples, stream)
    (output / "tma_dramsim3_gemm_metrics.json").write_text(
        json.dumps(metrics, indent=2) + "\n")
    dut._log.info("Verified TMA + DRAMsim3 GEMM: %s", json.dumps(metrics, sort_keys=True))
    dram_task.cancel()
    dram.dram.close()


@cocotb.test()
async def itcm64_high_address_fetch(dut):
    core = CoreMiniAxiInterface(dut, clock_ns=2.0)
    await core.init()
    await core.reset()
    cocotb.start_soon(core.clock.start())

    entry = 0xffe0
    result_addr = 0x110000
    program = np.array([
        0x001102b7,  # lui x5, 0x110
        0x02a00313,  # addi x6, x0, 42
        0x0062a023,  # sw x6, 0(x5)
        0x0ff0000f,  # fence
        0x08000073,  # mpause
        0x0000006f,  # self-loop
    ], dtype="<u4")
    low_program = np.full_like(program, 0x0000006f)
    await core.write_word(result_addr, 0)
    await core.write(entry - 0x8000, low_program)
    await core.write(entry, program)
    assert bytes(await core.read(entry, program.nbytes)) == program.tobytes()
    assert bytes(await core.read(entry - 0x8000, program.nbytes)) == low_program.tobytes()

    await core.execute_from(entry)
    await core.wait_for_halted(timeout_cycles=2000)
    assert not int(dut.io_fault.value)
    assert bytes(await core.read(result_addr, 4)) == struct.pack("<I", 42)
