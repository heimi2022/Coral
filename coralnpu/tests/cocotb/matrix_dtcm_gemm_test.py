"""CPU-issued multicreg GEMM in the 1 MiB matrix region of the real DTCM."""

from collections import Counter
import json
import math
import os
from pathlib import Path
import struct

import cocotb
import numpy as np
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge
from cocotb.utils import get_sim_time
from bazel_tools.tools.python.runfiles import runfiles
from coralnpu_test_utils.core_mini_axi_interface import (
    CoreMiniAxiInterface, retirement_lane_indices,
)


PROFILE_SIGNALS = {
    "pe": ("core.matrixCore.matrixCore.u_pe_ctrl", """
        state rs1_read_valid_o rs2_read_valid_o stream_active stream_phase_allowed
        cmd_valid_i cmd_ready_o cmd_rob_age_i rs1_i rs2_i rd_i
        done_valid_o done_ready_i done_rob_age_o
    """),
    "ld": ("core.matrixCore.matrixCore.dma.u_matrix_dma_load", """
        cmd_pop cmd_age cmd_reg cmd_scale cmd_rows dtcm_read_fire
        dtcm_read_valid_o dtcm_read_ready_i command_complete age_q
    """),
    "st": ("core.matrixCore.matrixCore.dma.u_matrix_dma_store", """
        cmd_pop cmd_age cmd_reg read_fire write_fire command_complete
        done_rob_age_o dtcm_write_valid_o dtcm_write_ready_i
    """),
    "sb": ("core.score.matrixScoreboard", "io_isFull"),
    "tracker": ("core.score.memoryIssue.tracker", "conflicts io_candidate_valid"),
}


def summarize_profile(samples, start_ns, clock_ns, cycles):
    counts = Counter()
    events, feed_cycles = [], []
    for ns, s in samples:
        # Falling-edge values describe the requests accepted at the next rising edge.
        cycle = round((ns + clock_ns / 2 - start_ns) / clock_ns)
        if not 0 <= cycle < cycles:
            continue
        if s["pe.rs1_read_valid_o"]:
            feed_cycles.append(cycle)
        for name, condition in {
            "load_read_cycles": s["ld.dtcm_read_fire"],
            "store_read_cycles": s["st.read_fire"],
            "store_write_cycles": s["st.write_fire"],
            "load_dtcm_stall": s["ld.dtcm_read_valid_o"] and not s["ld.dtcm_read_ready_i"],
            "store_dtcm_stall": s["st.dtcm_write_valid_o"] and not s["st.dtcm_write_ready_i"],
            "pe_command_stall": s["pe.cmd_valid_i"] and not s["pe.cmd_ready_o"],
            "scoreboard_full": s["sb.io_isFull"],
            "tracker_conflict": s["tracker.io_candidate_valid"] and s["tracker.conflicts"],
            "phase_wait": s["pe.stream_active"] and not s["pe.stream_phase_allowed"],
        }.items():
            counts[name] += bool(condition)
            if not s["pe.rs1_read_valid_o"]:
                counts[name + "_while_feed_idle"] += bool(condition)
        if s["ld.cmd_pop"]:
            events.append(dict(cycle=cycle, event="load_start", age=s["ld.cmd_age"],
                               reg=s["ld.cmd_reg"], scale=s["ld.cmd_scale"], rows=s["ld.cmd_rows"]))
        if s["ld.command_complete"]:
            events.append(dict(cycle=cycle, event="load_end", age=s["ld.age_q"]))
        if s["st.cmd_pop"]:
            events.append(dict(cycle=cycle, event="store_start", age=s["st.cmd_age"], reg=s["st.cmd_reg"]))
        if s["st.command_complete"]:
            events.append(dict(cycle=cycle, event="store_end", age=s["st.done_rob_age_o"]))
        if s["pe.cmd_valid_i"] and s["pe.cmd_ready_o"]:
            events.append(dict(cycle=cycle, event="matmul_accept", age=s["pe.cmd_rob_age_i"],
                               a=s["pe.rs1_i"], b=s["pe.rs2_i"], c=s["pe.rd_i"]))
        if s["pe.done_valid_o"] and s["pe.done_ready_i"]:
            events.append(dict(cycle=cycle, event="matmul_done", age=s["pe.done_rob_age_o"]))
    assert len(feed_cycles) == 2048, len(feed_cycles)
    gaps = [dict(start=left + 1, cycles=right - left - 1)
            for left, right in zip(feed_cycles, feed_cycles[1:]) if right != left + 1]
    return dict(
        partition=dict(startup_cycles=feed_cycles[0], activation_feed_cycles=len(feed_cycles),
                       internal_feed_gap_cycles=sum(gap["cycles"] for gap in gaps),
                       tail_cycles=cycles - feed_cycles[-1] - 1),
        gaps=gaps, counts=dict(counts), events=events,
        measurement="Pre-edge control samples; activation feed is not simultaneous all-PE activity; stall counters overlap",
    )


async def run_dtcm_gemm(dut, high_address=False):
    m, n, k = 128, 128, 128
    if high_address:
        a_addr, b_addr = 0x92000, 0x96000
        sa_addr, sb_addr, c_addr = 0x9e000, 0x9e800, 0x100000
    else:
        a_addr, b_addr = 0x12000, 0x16000
        sa_addr, sb_addr, c_addr = 0x1e000, 0x1e800, 0x20000
    clock_ns = 2.0
    core = CoreMiniAxiInterface(dut, clock_ns=clock_ns)
    await core.init()
    await core.reset()
    cocotb.start_soon(core.clock.start())
    firmware = "matrix_c_api_dtcm_gemm_high_program" if high_address else "matrix_c_api_dtcm_gemm_program"
    elf_path = runfiles.Create().Rlocation(f"coralnpu_hw/tests/cocotb/{firmware}.elf")
    with open(elf_path, "rb") as elf:
        entry = await core.load_elf(elf)
    dut._log.info("DTCM GEMM firmware loaded; preloading 128x128x128 inputs and output sentinel")

    # Match the former large-GEMM sparse deterministic input and scale pattern.
    def a_value(row, index):
        group, lane = divmod(index, 32)
        return (0 if lane >= 4 else
                (-1 if (row + group + lane) & 1 else 1) * (3 + row % 29 + lane + group))

    def b_value(col, index):
        group, lane = divmod(index, 32)
        return (0 if lane >= 4 else
                (-1 if (col + 2 * group + lane) & 1 else 1) * (2 + col % 23 + 2 * lane + group))

    a = np.array([[a_value(row, i) for i in range(k)] for row in range(m)], dtype=np.int8)
    b = np.array([[b_value(col, i) for i in range(k)] for col in range(n)], dtype=np.int8)
    sa = np.zeros((4, 512), dtype=np.uint8)
    sb = np.zeros((4, 512), dtype=np.uint8)
    for group in range(4):
        sa[group, :m] = [126 + (row + group) % 3 for row in range(m)]
        sb[group, :n] = [126 + (col + 2 * group) % 3 for col in range(n)]
    for address, data in ((a_addr, a), (b_addr, b), (sa_addr, sa), (sb_addr, sb)):
        await core.write(address, data.reshape(-1).view(np.uint8))
    await core.write(c_addr, np.full(m * n * 4, 0xa5, dtype=np.uint8))

    expected = np.zeros((m, n), dtype=np.float64)
    for group in range(4):
        dot = a[:, group*32:(group+1)*32].astype(np.int64) @ b[:, group*32:(group+1)*32].astype(np.int64).T
        exponent = sa[group, :m].astype(np.int64)[:, None] + sb[group, :n].astype(np.int64)[None, :] - 254 - 12
        expected += np.ldexp(dot.astype(np.float64), exponent)
    expected_bytes = expected.astype("<f4").tobytes()

    counts = Counter()
    c_registers = {kind: [] for kind in ("MZERO", "MATMUL", "STORE C")}
    matmul_ab_registers = []
    lanes = retirement_lane_indices(dut)
    running = True

    async def monitor():
        cycles = 0
        while running:
            await RisingEdge(dut.io_aclk)
            cycles += 1
            assert not int(dut.io_fault.value), "CPU fault during DTCM GEMM"
            for lane in lanes:
                prefix = f"io_debug_rb_inst_{lane}"
                if not int(getattr(dut, prefix + "_valid").value):
                    continue
                inst = int(getattr(dut, prefix + "_bits_inst").value)
                if inst & 0x7f != 0x2b:
                    continue
                uop = (inst >> 26) & 3
                if uop == 0:
                    counts["CONFIG"] += 1
                elif uop == 1:
                    counts["STORE C" if (inst >> 25) & 1 else "LOAD"] += 1
                    if (inst >> 25) & 1:
                        c_registers["STORE C"].append((inst >> 7) & 7)
                elif uop == 2:
                    counts["MATMUL"] += 1
                    c_registers["MATMUL"].append((inst >> 7) & 7)
                    matmul_ab_registers.append(((inst >> 15) & 7, (inst >> 20) & 7))
                else:
                    counts["MZERO"] += 1
                    c_registers["MZERO"].append((inst >> 7) & 7)
            if cycles % 4096 == 0:
                dut._log.info("DTCM GEMM running: cycles=%d retired=%s", cycles, dict(counts))

    monitor_task = cocotb.start_soon(monitor())
    profile_handles = {}
    for prefix, (path, names) in PROFILE_SIGNALS.items():
        scope = dut
        for part in path.split("."):
            scope = getattr(scope, part)
        profile_handles.update((prefix + "." + name, getattr(scope, name)) for name in names.split())
    profile_samples = []

    async def profile():
        while True:
            await FallingEdge(dut.io_aclk)
            await ReadOnly()
            profile_samples.append((float(get_sim_time(unit="ns")),
                                    {name: int(handle.value) for name, handle in profile_handles.items()}))

    profile_task = cocotb.start_soon(profile())
    dut._log.info("Starting measured CPU GEMM interval")
    start_ns = float(get_sim_time(unit="ns"))
    await core.execute_from(entry)
    try:
        await core.wait_for_halted(timeout_cycles=100000)
        end_ns = float(get_sim_time(unit="ns"))
    finally:
        running = False
        monitor_task.cancel()
        profile_task.cancel()
    assert not int(dut.io_fault.value)
    # This two-N-tile schedule sets M for each of the two M tiles, plus K and N.
    expected_counts = Counter(CONFIG=4, LOAD=24, MATMUL=8, MZERO=4, **{"STORE C": 4})
    assert counts == expected_counts, (counts, expected_counts)
    assert c_registers == {
        "MZERO": [4, 5, 6, 7],
        "MATMUL": [4, 5, 4, 5, 6, 7, 6, 7],
        "STORE C": [4, 5, 6, 7],
    }, c_registers
    assert matmul_ab_registers == [(0, 1), (0, 2), (3, 1), (3, 2)] * 2, matmul_ab_registers
    dut._log.info("CPU halted with expected matrix retirement counts; checking all DTCM output bytes")
    actual = (await core.read(c_addr, m * n * 4)).tobytes()
    if actual != expected_bytes:
        differences = []
        for i in range(m * n):
            if actual[i*4:i*4+4] != expected_bytes[i*4:i*4+4]:
                differences.append((i // n, i % n, struct.unpack_from("<f", actual, i*4)[0],
                                    struct.unpack_from("<f", expected_bytes, i*4)[0]))
                if len(differences) == 16:
                    break
        raise AssertionError(f"DTCM GEMM output mismatch: {differences}")

    cycles = round((end_ns - start_ns) / clock_ns)
    assert cycles > 0 and math.isclose((end_ns - start_ns) / clock_ns, cycles)
    macs = m * n * k
    metrics = dict(
        verified=True, memory={"model": "real_dtcm", "capacity_bytes": 1088 * 1024,
                               "matrix_capacity_bytes": 1024 * 1024},
        high_address=high_address,
        m=m, n=n, k=k, clock_ns=clock_ns, elapsed_cycles=cycles,
        logical_macs=macs, logical_macs_per_cycle=macs / cycles,
        peak_macs_per_cycle=1024, utilization_percent=macs / cycles / 1024 * 100,
        start_ns=start_ns, end_ns=end_ns, retired_matrix_instructions=dict(counts),
        retired_c_registers=c_registers,
        retired_matmul_ab_registers=matmul_ab_registers,
        measurement="execute_from call to CPU halted; includes launch, scalar control, DTCM loads and C stores; excludes preload and result readback",
        comparison="Different dimensions and memory backend from the former 512x128x512 AXI benchmark",
    )
    output = Path(os.environ.get("TEST_UNDECLARED_OUTPUTS_DIR", "."))
    output.mkdir(parents=True, exist_ok=True)
    breakdown = summarize_profile(profile_samples, start_ns, clock_ns, cycles)
    (output / "gemm_profile.json").write_text(json.dumps(breakdown, indent=2) + "\n")
    dut._log.info("DTCM GEMM cycle partition: %s", json.dumps(breakdown["partition"]))
    (output / "gemm_metrics.json").write_text(json.dumps(metrics, indent=2) + "\n")
    dut._log.info("Verified DTCM GEMM performance: %s", json.dumps(metrics, sort_keys=True))


@cocotb.test()
async def c_api_dtcm_gemm(dut):
    await run_dtcm_gemm(dut)


@cocotb.test()
async def c_api_dtcm_gemm_high(dut):
    # C occupies the final 64 KiB of matrix DTCM, including the last 64B row.
    await run_dtcm_gemm(dut, high_address=True)


@cocotb.test()
async def c_api_dtcm_stct(dut):
    """Execute ST_CT on CPU, then load its result through MemoryIssueUnit/LSU."""
    m, n, k = 3, 5, 32
    a_addr, b_addr = 0x40000, 0x41000
    a_scale_addr, b_scale_addr = 0x42000, 0x42100
    dst_addr, result_addr = 0x43000, 0x44000
    dst_stride = 128

    core = CoreMiniAxiInterface(dut, clock_ns=2.0)
    await core.init()
    await core.reset()
    cocotb.start_soon(core.clock.start())
    elf_path = runfiles.Create().Rlocation(
        "coralnpu_hw/tests/cocotb/matrix_c_api_dtcm_stct_program.elf")
    with open(elf_path, "rb") as elf:
        entry = await core.load_elf(elf)

    a = np.zeros((m, 64), dtype=np.uint8)
    b = np.zeros((n, 64), dtype=np.uint8)
    for row in range(m):
        a[row, 0] = row + 1
    for row in range(n):
        b[row, 0] = row + 2
    a_scale = np.zeros(64, dtype=np.uint8)
    b_scale = np.zeros(64, dtype=np.uint8)
    a_scale[:m] = 133
    b_scale[:n] = 133

    for address, data in (
        (a_addr, a.reshape(-1)),
        (b_addr, b.reshape(-1)),
        (a_scale_addr, a_scale),
        (b_scale_addr, b_scale),
    ):
        await core.write(address, data)
    sentinel = np.full(n * dst_stride, 0xA5, dtype=np.uint8)
    await core.write(dst_addr, sentinel)
    await core.write(result_addr, np.full(4, 0xCC, dtype=np.uint8))

    retired = []
    running = True

    async def monitor_retirement():
        while running:
            await RisingEdge(dut.io_aclk)
            assert not int(dut.io_fault.value), "CPU fault during ST_CT test"
            for lane in retirement_lane_indices(dut):
                prefix = f"io_debug_rb_inst_{lane}"
                if int(getattr(dut, prefix + "_valid").value):
                    retired.append((
                        int(getattr(dut, prefix + "_bits_pc").value),
                        int(getattr(dut, prefix + "_bits_inst").value),
                    ))

    monitor_task = cocotb.start_soon(monitor_retirement())
    await core.execute_from(entry)
    try:
        await core.wait_for_halted(timeout_cycles=30000)
    finally:
        running = False
        monitor_task.cancel()

    stct_indices = [i for i, (_, inst) in enumerate(retired)
                    if (inst & 0x7F) == 0x2B and ((inst >> 28) & 0xF) == 6
                    and ((inst >> 26) & 3) == 1 and ((inst >> 25) & 1) == 1]
    assert len(stct_indices) == 1, f"Expected one retired ST_CT instruction, got {stct_indices}"
    stct_index = stct_indices[0]
    assert any((inst & 0x7F) == 0x03 and ((inst >> 12) & 7) == 2
               for _, inst in retired[stct_index + 1:]), \
        "Expected the dependent scalar LW to retire after ST_CT"

    status = int.from_bytes((await core.read(result_addr, 4)).tobytes(), "little")
    assert status == 0x40000000, \
        f"Dependent LW observed stale/incorrect ST_CT output: {status:#x}"

    actual = (await core.read(dst_addr, n * dst_stride)).tobytes()
    for transposed_row in range(n):
        row_offset = transposed_row * dst_stride
        for transposed_col in range(m):
            expected = float((transposed_col + 1) * (transposed_row + 2))
            got = struct.unpack_from("<f", actual, row_offset + transposed_col * 4)[0]
            assert got == expected, (
                f"Transposed DTCM value mismatch row={transposed_row} col={transposed_col}: "
                f"got {got}, expected {expected}")
        assert actual[row_offset + 64:row_offset + dst_stride] == bytes([0xA5]) * 64, \
            f"ST_CT overwrote row padding at transposed row {transposed_row}"

    dut._log.info("PASS CPU ST_CT 3x5 transposition, dependent LSU load, and retirement ordering")
