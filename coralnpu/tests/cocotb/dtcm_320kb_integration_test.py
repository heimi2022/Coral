"""Check the 1 MiB matrix region and scalar-only 64 KiB through CoreAxi."""

import cocotb
import numpy as np
from bazel_tools.tools.python.runfiles import runfiles
from coralnpu_test_utils.core_mini_axi_interface import CoreMiniAxiInterface


async def init_core(dut):
    core = CoreMiniAxiInterface(dut, clock_ns=2.0)
    await core.init()
    await core.reset()
    cocotb.start_soon(core.clock.start())
    return core


@cocotb.test()
async def axi_debug_320kb(dut):
    core = await init_core(dut)
    expected = np.random.default_rng(1088).integers(0, 256, 1088 * 1024, dtype=np.uint8)
    for offset in range(0, len(expected), 4096):
        await core.write(0x10000 + offset, expected[offset:offset + 4096])
    for offset in range(0, len(expected), 4096):
        actual = await core.read(0x10000 + offset, 4096)
        assert np.array_equal(actual, expected[offset:offset + 4096]), hex(0x10000 + offset)
    dut._log.info("AXI verified 1 MiB matrix plus 64 KiB scalar DTCM")

    # Abstract memory commands require the CPU to be halted in Debug Mode.
    # A self-loop keeps instruction fetch valid if halt takes an extra cycle.
    await core.write_word(0, 0x0000006f)
    await core.dm_write(0x10, 1)
    await core.dm_request_halt()
    await core.execute_from(0)
    await core.dm_wait_for_halted()
    for address in (0x10fffc, 0x110000, 0x110010, 0x110020, 0x110030, 0x11fffc):
        offset = address - 0x10000
        original = int.from_bytes(expected[offset:offset + 4].tobytes(), "little")
        assert await core.dm_read_mem(address, 4) == original, hex(address)
        for size in (1, 2, 4):
            value = (0xdeadbeef ^ address) & ((1 << (8 * size)) - 1)
            await core.dm_write_mem(address, value, size)
            expected[offset:offset + size] = np.frombuffer(value.to_bytes(size, "little"), dtype=np.uint8)
            observed = await core.dm_read_mem(address, size)
            assert observed & ((1 << (8 * size)) - 1) == value, (hex(address), size)
        actual = await core.read(address, 4)
        assert np.array_equal(actual, expected[offset:offset + 4]), hex(address)
    # A wrongly truncated fifth-unit address would corrupt unit 0.
    for address in (0x10000, 0x10010, 0x10020, 0x10030, 0x1fffc):
        offset = address - 0x10000
        assert np.array_equal(await core.read(address, 4), expected[offset:offset + 4])
    dut._log.info("Debug byte/halfword/word accesses verified across both DTCM regions")


@cocotb.test()
async def lsu_dedicated_64kb(dut):
    core = await init_core(dut)
    elf_path = runfiles.Create().Rlocation("coralnpu_hw/tests/cocotb/dtcm_320kb_lsu_program.elf")
    with open(elf_path, "rb") as elf:
        entry = await core.load_elf(elf)
    initial = np.full(64 * 1024, 0x5a, dtype=np.uint8)
    await core.write(0x110000, initial)
    # Protect a unit-0 address with the same low bits as a dedicated-unit access.
    guard = np.arange(256, dtype=np.uint8)
    await core.write(0x12000, guard)
    await core.execute_from(entry)
    await core.wait_for_halted(timeout_cycles=150000)
    assert not int(dut.io_fault.value), "LSU fault accessing the dedicated unit"
    result = int.from_bytes((await core.read(0x11f00, 4)).tobytes(), "little")
    assert result == 0x600d3200, hex(result)
    expected = initial.copy()
    for index in range(4096):
        value = 0xa53c0000 ^ (index * 0x10001)
        expected[index * 16:index * 16 + 4] = np.frombuffer(value.to_bytes(4, "little"), dtype=np.uint8)
    expected[:4] = np.frombuffer(bytes.fromhex("00125634"), dtype=np.uint8)
    expected[-4:] = np.frombuffer(bytes.fromhex("efcdab89"), dtype=np.uint8)
    actual = await core.read(0x110000, 64 * 1024)
    assert np.array_equal(actual, expected), "LSU store data or byte mask mismatch"
    assert np.array_equal(await core.read(0x12000, len(guard)), guard), "Dedicated access aliased shared SRAM"
    dut._log.info("LSU verified all 4096 lane addresses, byte masks and the final word")
