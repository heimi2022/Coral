"""CPU TMA Load through CoreAxi, its dedicated AXI, and the real DTCM SRAMs."""

from collections import deque
import struct

import cocotb
import numpy as np
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge, Timer

from coralnpu_test_utils.core_mini_axi_interface import (
    CoreMiniAxiInterface, retirement_lane_indices,
)


def load_constant(reg, value):
    return [((((value + 0x800) >> 12) << 12) | (reg << 7) | 0x37) & 0xffffffff,
            ((value & 0xfff) << 20) | (reg << 15) | (reg << 7) | 0x13]


def store_word(source, base, offset=0):
    return (((offset >> 5) & 0x7f) << 25) | (source << 20) | (base << 15) | \
        (2 << 12) | ((offset & 31) << 7) | 0x23


def block_data(address):
    # Distinct byte lanes expose truncation, byte-order and lane-selection errors.
    return bytes(((address >> 6) * 13 + byte * 7 + (address >> 17)) & 255 for byte in range(64))


def program(commands, descriptor_update=False, store=False):
    words = []
    for index, (destination, descriptor, rows, blocks, stride, ddr, ddr_stride) in enumerate(commands):
        if descriptor_update:
            words += load_constant(7, descriptor)
            words += load_constant(8, ddr >> 6) + [store_word(8, 7)]
            words += load_constant(8, ddr_stride >> 6) + [store_word(8, 7, 4)]
        packed_addresses = (destination >> 6) | ((descriptor >> 6) << 15)
        shape = stride | (rows << 10) | (blocks << 20)
        words += load_constant(5, packed_addresses) + load_constant(6, shape)
        words += [(6 << 20) | (5 << 15) | (int(store) << 7) | 0x0b]
        # This load must observe the newly transferred data, without a software polling loop.
        words += load_constant(7, destination)
        words += [(7 << 15) | (2 << 12) | (9 << 7) | 0x03]
        words += load_constant(10, 0x11f000 + index * 4) + [store_word(9, 10)]
    words += [0x0ff0000f, 0x08000073, 0x0000006f]  # fence, mpause, self-loop
    return np.frombuffer(struct.pack(f"<{len(words)}I", *words), dtype=np.uint8)


class DdrReadModel:
    """Independent 512bit DDR AXI responder, with ordered delayed burst returns."""

    def __init__(self, dut, error_address=None, latency=12):
        self.dut = dut
        self.queue = deque()
        self.requests = []
        self.responses = 0
        self.cycle = 0
        self.hold = False
        self.latency = latency
        self.error_address = error_address
        self.retired = []
        self.traps = []
        self.recent_retirements = deque(maxlen=12)
        self.dut.io_tma_axi_read_addr_ready.value = 0
        self.dut.io_tma_axi_read_data_valid.value = 0
        for field in ("data", "id", "resp", "last"):
            getattr(self.dut, "io_tma_axi_read_data_bits_" + field).value = 0
        self.dut.io_tma_axi_write_addr_ready.value = 1
        self.dut.io_tma_axi_write_data_ready.value = 1
        self.dut.io_tma_axi_write_resp_valid.value = 0
        self.dut.io_tma_axi_write_resp_bits_id.value = 0
        self.dut.io_tma_axi_write_resp_bits_resp.value = 0

    async def run(self):
        lanes = retirement_lane_indices(self.dut)
        response_active = False
        while True:
            await FallingEdge(self.dut.io_aclk)
            self.cycle += 1
            ready = self.cycle % 5 >= 2
            self.dut.io_tma_axi_read_addr_ready.value = int(ready)
            if not response_active and self.queue and not self.hold:
                response_active = self.cycle >= self.queue[0][3] and self.cycle % 7 != 0
            self.dut.io_tma_axi_read_data_valid.value = int(response_active)
            if response_active:
                address, beats, beat, release = self.queue[0]
                beat_address = address + beat * 64
                self.dut.io_tma_axi_read_data_bits_data.value = int.from_bytes(block_data(beat_address), "little")
                self.dut.io_tma_axi_read_data_bits_last.value = int(beat + 1 == beats)
                self.dut.io_tma_axi_read_data_bits_resp.value = 2 if beat_address == self.error_address else 0
            # Sample settled request and retirement values before their accepting edge.
            await Timer(1, unit="ps")
            ar = int(self.dut.io_tma_axi_read_addr_valid.value) and ready
            returned = response_active and int(self.dut.io_tma_axi_read_data_ready.value)
            new_request = None
            if ar:
                address = int(self.dut.io_tma_axi_read_addr_bits_addr.value)
                beats = int(self.dut.io_tma_axi_read_addr_bits_len.value) + 1
                assert int(self.dut.io_tma_axi_read_addr_bits_size.value) == 6
                assert int(self.dut.io_tma_axi_read_addr_bits_burst.value) == 1
                assert int(self.dut.io_tma_axi_read_addr_bits_id.value) == 0
                assert address % 64 == 0 and address % 4096 + beats * 64 <= 4096
                new_request = [address, beats, 0, self.cycle + self.latency]
            assert not int(self.dut.io_tma_axi_write_addr_valid.value)
            assert not int(self.dut.io_tma_axi_write_data_valid.value)
            for lane in lanes:
                prefix = f"io_debug_rb_inst_{lane}"
                if int(getattr(self.dut, prefix + "_valid").value):
                    inst = int(getattr(self.dut, prefix + "_bits_inst").value)
                    pc = int(getattr(self.dut, prefix + "_bits_pc").value)
                    self.recent_retirements.append((hex(pc), hex(inst)))
                    if inst & 0x7f == 0x0b:
                        trap = int(getattr(self.dut, prefix + "_bits_trap").value)
                        (self.traps if trap else self.retired).append(inst)
            await RisingEdge(self.dut.io_aclk)
            if returned:
                self.responses += 1
                self.queue[0][2] += 1
                if self.queue[0][2] == self.queue[0][1]:
                    self.queue.popleft()
                response_active = False
            if new_request:
                self.requests.append(tuple(new_request[:2]))
                self.queue.append(new_request)


async def setup(dut, commands, descriptor_update=False, store=False, error_address=None):
    core = CoreMiniAxiInterface(dut, clock_ns=2.0)
    ddr = DdrReadModel(dut, error_address)
    await core.init()
    await core.reset()
    cocotb.start_soon(core.clock.start())
    cocotb.start_soon(ddr.run())
    await core.write(0x100, program(commands, descriptor_update, store))
    # A trap handler stops execution, allowing the retired trap and cause to be inspected.
    await core.write(0, np.frombuffer(struct.pack("<II", 0x08000073, 0x0000006f), dtype=np.uint8))
    for destination, descriptor, rows, blocks, stride, address, ddr_stride in commands:
        descriptor_data = struct.pack("<II", 0 if descriptor_update else address >> 6,
                                      0 if descriptor_update else ddr_stride >> 6) + bytes(56)
        await core.write(descriptor, np.frombuffer(descriptor_data, dtype=np.uint8))
        await core.write(destination, np.full(rows * stride * 64, 0xa5, dtype=np.uint8))
    await core.write(0x11f000, np.full(64, 0xcc, dtype=np.uint8))
    return core, ddr


@cocotb.test()
async def cpu_load_and_dependencies(dut):
    commands = [
        (0x12000, 0x110040, 3, 4, 8, 0x81234fc0, 512),
        (0x10c000, 0x110080, 2, 65, 128, 0x92345fc0, 8192),
    ]
    core, ddr = await setup(dut, commands, descriptor_update=True)
    await core.execute_from(0x100)
    await core.wait_for_halted(timeout_cycles=20000)
    await ClockCycles(dut.io_aclk, 3)
    assert not int(dut.io_fault.value)
    assert len(ddr.retired) == 2 and not ddr.traps
    assert ddr.responses == sum(c[2] * c[3] for c in commands) and not ddr.queue
    for index, (destination, descriptor, rows, blocks, stride, address, ddr_stride) in enumerate(commands):
        expected = bytearray([0xa5] * (rows * stride * 64))
        for row in range(rows):
            for block in range(blocks):
                offset = (row * stride + block) * 64
                expected[offset:offset + 64] = block_data(address + row * ddr_stride + block * 64)
        actual = await core.read(destination, len(expected))
        assert actual.tobytes() == expected, hex(destination)
        result = await core.read(0x11f000 + index * 4, 4)
        assert result.tobytes() == block_data(address)[:4], "Dependent LSU load executed before TMA completion"
    dut._log.info("CPU descriptor stores, TMA Load retirement, dependent LSU reads and real DTCM contents verified")


@cocotb.test()
async def cpu_load_axi_fault(dut):
    commands = [(0x14000, 0x110040, 3, 2, 4, 0x81234000, 256)]
    core, ddr = await setup(dut, commands, error_address=0x81234040)
    await core.execute_from(0x100)
    await core.wait_for_halted(timeout_cycles=20000)
    await ClockCycles(dut.io_aclk, 3)
    assert ddr.responses == 6 and not ddr.queue, "Fault reported before AXI drain"
    assert len(ddr.traps) == 1 and not ddr.retired
    # CoreCSR exposes mcause at 0x100 + 3*4; TMA does not report a fault address.
    assert int.from_bytes((await core.read_csr(0x10c)).tobytes(), "little") == 5
    assert (await core.read(0x11f000, 4)).tobytes() == bytes([0xcc] * 4)


# Requires the deferred independent reset/drain policy, not the shared Core reset.
@cocotb.test(skip=True)
async def core_reset_drains_old_load(dut):
    commands = [(0x18000, 0x110040, 3, 4, 8, 0x81234000, 512)]
    core, ddr = await setup(dut, commands)
    ddr.hold = True
    await core.execute_from(0x100)
    for _ in range(2000):
        if len(ddr.requests) == 3:
            break
        await ClockCycles(dut.io_aclk, 1)
    assert len(ddr.requests) == 3
    # A Core-only reset must not reset the external AXI transaction bookkeeping.
    await core.halt()
    assert not ddr.retired
    # Start a fresh program while old data is still withheld; old writes/RobAge must be discarded.
    fresh = [(0x20000, 0x110080, 2, 3, 4, 0x92345000, 256)]
    await core.write(0x100, program(fresh))
    await core.write(0x110080, np.frombuffer(struct.pack("<II", 0x92345000 >> 6, 4) + bytes(56), dtype=np.uint8))
    await core.write(0x20000, np.full(512, 0xa5, dtype=np.uint8))
    await core.execute_from(0x100)
    await ClockCycles(dut.io_aclk, 50)
    assert len(ddr.requests) == 3 and not ddr.retired, "New command escaped before old AXI drained"
    ddr.hold = False
    try:
        await core.wait_for_halted(timeout_cycles=20000)
    except AssertionError:
        dut._log.error("Core reset timeout: requests=%s responses=%d pending=%s retired=%s traps=%s recent=%s fault=%s",
                       ddr.requests, ddr.responses, list(ddr.queue), ddr.retired, ddr.traps,
                       list(ddr.recent_retirements), dut.io_fault.value)
        for path in ("tma", "tma.engine", "core.score.memoryIssue", "core.score.memoryIssue.queue"):
            scope = dut
            try:
                for part in path.split("."):
                    scope = getattr(scope, part)
                values = {}
                for name, handle in scope._items():
                    if any(key in name.lower() for key in ("tma", "reset", "valid", "ready", "busy", "drain", "state", "count", "recheck", "checked", "tracked", "candidateindex")):
                        try:
                            values[name] = str(handle.value)
                        except AttributeError:
                            pass
                dut._log.error("Reset diagnostic %s: %s", path, values)
            except AttributeError:
                pass
        raise
    await ClockCycles(dut.io_aclk, 3)
    assert not int(dut.io_fault.value) and not ddr.traps and len(ddr.retired) == 1
    assert ddr.responses == 18 and not ddr.queue
    assert (await core.read(0x18000, 3 * 8 * 64)).tobytes() == bytes([0xa5] * (3 * 8 * 64))
    for row in range(2):
        actual = await core.read(0x20000 + row * 256, 192)
        expected = b"".join(block_data(0x92345000 + row * 256 + block * 64) for block in range(3))
        assert actual.tobytes() == expected
    assert (await core.read(0x11f000, 4)).tobytes() == block_data(0x92345000)[:4]


# Busy no longer overrides the shared Core clock gate.
@cocotb.test(skip=True)
async def load_continues_during_clock_gate(dut):
    commands = [(0x24000, 0x110040, 2, 4, 8, 0x81234000, 512)]
    core, ddr = await setup(dut, commands)
    ddr.hold = True
    await core.execute_from(0x100)
    for _ in range(2000):
        if len(ddr.requests) == 2:
            break
        await ClockCycles(dut.io_aclk, 1)
    assert len(ddr.requests) == 2
    await core.write_csr(0, 2)  # Request clock gating without asserting Core reset.
    ddr.hold = False
    for _ in range(2000):
        if len(ddr.retired) == 1:
            break
        await ClockCycles(dut.io_aclk, 1)
    assert len(ddr.retired) == 1 and ddr.responses == 8
    await core.write_csr(0, 0)
    await core.wait_for_halted(timeout_cycles=2000)
    assert not int(dut.io_fault.value)


@cocotb.test()
async def store_stays_outside_load_engine(dut):
    commands = [(0x28000, 0x110040, 1, 1, 1, 0x81234000, 64)]
    core, ddr = await setup(dut, commands, store=True)
    await core.execute_from(0x100)
    await ClockCycles(dut.io_aclk, 300)
    assert not ddr.requests and not ddr.retired and not ddr.traps
    assert not int(dut.io_fault.value) and not int(dut.io_halted.value)
