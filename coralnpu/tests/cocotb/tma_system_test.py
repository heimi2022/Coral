"""CPU TMA Load/Store through CoreAxi, dedicated AXI and real DTCM SRAMs."""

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


def program(commands, descriptor_update=False, store=False, source_updates=False):
    words = []
    for index, (destination, descriptor, rows, blocks, stride, ddr, ddr_stride) in enumerate(commands):
        is_store = store[index] if isinstance(store, (list, tuple)) else store
        if descriptor_update:
            words += load_constant(7, descriptor)
            words += load_constant(8, ddr >> 6) + [store_word(8, 7)]
            words += load_constant(8, ddr_stride >> 6) + [store_word(8, 7, 4)]
        packed_addresses = (destination >> 6) | ((descriptor >> 6) << 15)
        shape = stride | (rows << 10) | (blocks << 20)
        words += load_constant(5, packed_addresses) + load_constant(6, shape)
        if is_store and source_updates:
            words += load_constant(7, destination)
            words += load_constant(8, 0xa0123400 + index) + [store_word(8, 7)]
        words += [(6 << 20) | (5 << 15) | (int(is_store) << 7) | 0x0b]
        if is_store and source_updates:
            # This conflicting LSU write must wait until TMA has read the old contents.
            words += load_constant(7, destination)
            words += load_constant(8, 0xb0567800 + index) + [store_word(8, 7)]
        # Dependent Load results are checked without a software polling loop.
        words += load_constant(7, destination)
        words += [(7 << 15) | (2 << 12) | (9 << 7) | 0x03]
        words += load_constant(10, 0x11f000 + index * 4) + [store_word(9, 10)]
    words += [0x0ff0000f, 0x08000073, 0x0000006f]  # fence, mpause, self-loop
    return np.frombuffer(struct.pack(f"<{len(words)}I", *words), dtype=np.uint8)


class DdrModel:
    """512bit AXI DDR model with independent delayed AR/R, AW/W and B channels."""

    def __init__(self, dut, error_address=None, latency=12, write_error_burst=None):
        self.dut = dut
        self.queue = deque()
        self.requests = []
        self.responses = 0
        self.cycle = 0
        self.hold = False
        self.latency = latency
        self.error_address = error_address
        self.write_error_burst = write_error_burst
        self.memory = {}
        self.write_queue = deque()
        self.b_queue = deque()
        self.write_requests = []
        self.write_beats = 0
        self.write_responses = 0
        self.max_write_outstanding = 0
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

    def read_block(self, address):
        return self.memory.get(address, block_data(address))

    async def run(self):
        lanes = retirement_lane_indices(self.dut)
        response_active = False
        b_active = False
        aw_stalled = None
        w_stalled = None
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
                self.dut.io_tma_axi_read_data_bits_data.value = int.from_bytes(self.read_block(beat_address), "little")
                self.dut.io_tma_axi_read_data_bits_last.value = int(beat + 1 == beats)
                self.dut.io_tma_axi_read_data_bits_resp.value = 2 if beat_address == self.error_address else 0
            aw_ready = self.cycle % 7 >= 3
            # Long write stalls exercise source-read credits and data retention.
            w_ready = self.cycle % 113 >= 80
            self.dut.io_tma_axi_write_addr_ready.value = int(aw_ready)
            self.dut.io_tma_axi_write_data_ready.value = int(w_ready)
            if not b_active and self.b_queue:
                b_active = self.cycle >= self.b_queue[0][1] and self.cycle % 11 >= 4
            self.dut.io_tma_axi_write_resp_valid.value = int(b_active)
            if b_active:
                self.dut.io_tma_axi_write_resp_bits_resp.value = self.b_queue[0][0]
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
            aw_valid = int(self.dut.io_tma_axi_write_addr_valid.value)
            w_valid = int(self.dut.io_tma_axi_write_data_valid.value)
            aw_payload = tuple(int(getattr(self.dut, "io_tma_axi_write_addr_bits_" + field).value)
                               for field in ("addr", "len", "size", "burst", "id"))
            w_payload = tuple(int(getattr(self.dut, "io_tma_axi_write_data_bits_" + field).value)
                              for field in ("data", "strb", "last"))
            if aw_stalled is not None:
                assert aw_valid and aw_payload == aw_stalled, "AW changed under backpressure"
            if w_stalled is not None:
                assert w_valid and w_payload == w_stalled, "W changed under backpressure"
            aw_stalled = aw_payload if aw_valid and not aw_ready else None
            w_stalled = w_payload if w_valid and not w_ready else None
            aw = aw_valid and aw_ready
            w = w_valid and w_ready
            b = b_active and int(self.dut.io_tma_axi_write_resp_ready.value)
            new_write = None
            if aw:
                address, length, size, burst, axi_id = aw_payload
                beats = length + 1
                assert size == 6 and burst == 1 and axi_id == 0
                assert address % 64 == 0 and address % 4096 + beats * 64 <= 4096
                new_write = [address, beats, 0, len(self.write_requests)]
            if w:
                assert self.write_queue, "W data without an accepted AW"
                address, beats, beat, burst_index = self.write_queue[0]
                data, strobe, last = w_payload
                assert strobe == (1 << 64) - 1
                assert last == int(beat + 1 == beats), "Incorrect WLAST"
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
            if b:
                self.write_responses += 1
                self.b_queue.popleft()
                b_active = False
            if w:
                self.memory[address + beat * 64] = data.to_bytes(64, "little")
                self.write_beats += 1
                self.write_queue[0][2] += 1
                if last:
                    self.write_queue.popleft()
                    response = 2 if burst_index == self.write_error_burst else 0
                    self.b_queue.append((response, self.cycle + self.latency))
            if new_write:
                self.write_requests.append(tuple(new_write[:2]))
                self.write_queue.append(new_write)
            outstanding = len(self.write_requests) - self.write_responses
            assert 0 <= outstanding <= 4
            self.max_write_outstanding = max(self.max_write_outstanding, outstanding)


async def setup(dut, commands, descriptor_update=False, store=False, error_address=None,
                source_updates=False, write_error_burst=None):
    core = CoreMiniAxiInterface(dut, clock_ns=2.0)
    ddr = DdrModel(dut, error_address, write_error_burst=write_error_burst)
    await core.init()
    await core.reset()
    cocotb.start_soon(core.clock.start())
    cocotb.start_soon(ddr.run())
    await core.write(0x100, program(commands, descriptor_update, store, source_updates))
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
    assert not ddr.write_requests and not ddr.memory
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
async def cpu_load_ignores_rresp(dut):
    commands = [(0x14000, 0x110040, 3, 2, 4, 0x81234000, 256)]
    core, ddr = await setup(dut, commands, error_address=0x81234040)
    await core.execute_from(0x100)
    await core.wait_for_halted(timeout_cycles=20000)
    await ClockCycles(dut.io_aclk, 3)
    assert ddr.responses == 6 and not ddr.queue, "Completion before AXI drain"
    assert not int(dut.io_fault.value) and not ddr.traps and len(ddr.retired) == 1
    assert not ddr.write_requests and not ddr.memory
    for row in range(3):
        actual = await core.read(0x14000 + row * 256, 128)
        expected = b"".join(block_data(0x81234000 + row * 256 + block * 64) for block in range(2))
        assert actual.tobytes() == expected
    assert (await core.read(0x11f000, 4)).tobytes() == block_data(0x81234000)[:4]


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
async def cpu_store_and_dependencies(dut):
    commands = [
        (0x28000, 0x110040, 3, 4, 8, 0x81234fc0, 512),
        (0x10c000, 0x110080, 2, 65, 128, 0x92345fc0, 12288),
    ]
    core, ddr = await setup(dut, commands, descriptor_update=True, store=True, source_updates=True)
    expected_sources = []
    for index, (source, _, rows, blocks, stride, _, _) in enumerate(commands):
        contents = bytearray(b"".join(block_data(source + block * 64)
                                     for block in range(rows * stride)))
        contents[:4] = struct.pack("<I", 0xa0123400 + index)
        expected_sources.append(contents)
        initial = bytearray(contents)
        initial[:4] = bytes([0xa5] * 4)
        await core.write(source, np.frombuffer(initial, dtype=np.uint8))
    await core.execute_from(0x100)
    await core.wait_for_halted(timeout_cycles=30000)
    await ClockCycles(dut.io_aclk, 3)
    assert not int(dut.io_fault.value) and not ddr.traps and len(ddr.retired) == 2
    assert not ddr.requests and not ddr.queue
    assert ddr.write_beats == sum(c[2] * c[3] for c in commands)
    assert ddr.max_write_outstanding == 4
    assert ddr.write_responses == len(ddr.write_requests) and not ddr.write_queue and not ddr.b_queue
    expected_addresses = set()
    for index, (source, _, rows, blocks, stride, address, ddr_stride) in enumerate(commands):
        for row in range(rows):
            for block in range(blocks):
                target = address + row * ddr_stride + block * 64
                offset = (row * stride + block) * 64
                assert ddr.memory[target] == expected_sources[index][offset:offset + 64], hex(target)
                expected_addresses.add(target)
        expected_sources[index][:4] = struct.pack("<I", 0xb0567800 + index)
        assert (await core.read(source, rows * stride * 64)).tobytes() == expected_sources[index]
        assert (await core.read(0x11f000 + index * 4, 4)).tobytes() == struct.pack("<I", 0xb0567800 + index)
    assert set(ddr.memory) == expected_addresses, "Store overwrote stride gaps"


@cocotb.test()
async def cpu_store_ignores_bresp(dut):
    commands = [(0x28000, 0x110040, 2, 65, 128, 0x81234fc0, 8192)]
    core, ddr = await setup(dut, commands, store=True, write_error_burst=1)
    await core.execute_from(0x100)
    await core.wait_for_halted(timeout_cycles=30000)
    await ClockCycles(dut.io_aclk, 3)
    assert not ddr.requests and ddr.write_beats == 130
    assert len(ddr.write_requests) == ddr.write_responses == 4
    assert not ddr.write_queue and not ddr.b_queue, "Store completion before B drain"
    assert not int(dut.io_fault.value) and not ddr.traps and len(ddr.retired) == 1
    assert len(ddr.memory) == 130
    assert all(data == bytes([0xa5] * 64) for data in ddr.memory.values())
    assert (await core.read(0x11f000, 4)).tobytes() == bytes([0xa5] * 4)


@cocotb.test()
async def cpu_load_store_round_trip(dut):
    commands = [
        (0x30000, 0x110040, 2, 65, 128, 0x81234fc0, 8192),
        (0x30000, 0x110080, 2, 65, 128, 0x92345fc0, 12288),
        (0x10a000, 0x1100c0, 2, 65, 128, 0x92345fc0, 12288),
    ]
    core, ddr = await setup(dut, commands, descriptor_update=True, store=[False, True, False])
    await core.execute_from(0x100)
    await core.wait_for_halted(timeout_cycles=40000)
    await ClockCycles(dut.io_aclk, 3)
    assert not int(dut.io_fault.value) and not ddr.traps and len(ddr.retired) == 3
    assert ddr.responses == 260 and ddr.write_beats == 130
    assert len(ddr.write_requests) == ddr.write_responses == 4
    assert not ddr.queue and not ddr.write_queue and not ddr.b_queue
    expected = bytearray([0xa5] * (2 * 128 * 64))
    for row in range(2):
        for block in range(65):
            data = block_data(0x81234fc0 + row * 8192 + block * 64)
            offset = (row * 128 + block) * 64
            expected[offset:offset + 64] = data
            assert ddr.memory[0x92345fc0 + row * 12288 + block * 64] == data
    for source in (0x30000, 0x10a000):
        assert (await core.read(source, len(expected))).tobytes() == expected
    for index in range(3):
        assert (await core.read(0x11f000 + index * 4, 4)).tobytes() == block_data(0x81234fc0)[:4]
