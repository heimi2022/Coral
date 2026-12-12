package coralnpu

import chisel3._
import chisel3.simulator.scalatest.ChiselSim
import org.scalatest.freespec.AnyFreeSpec

class TmaMemoryOrderRangeSpec extends AnyFreeSpec with ChiselSim {
  class Tester extends Module {
    private val p = new Parameters
    val io = IO(new Bundle {
      val entry = Input(new MemoryIssueEntry(p))
      val request = Output(new MemoryOrderRequest(p))
    })
    io.request := TmaMemoryOrderRange(io.entry, p)
  }

  private def age(port: RobAge, value: Int): Unit = {
    port.index.poke((value & 63).U)
    port.position.poke((value >= 64).B)
  }

  "Compute aligned absolute DTCM and descriptor envelopes" in {
    simulate(new Tester) { dut =>
      dut.io.entry.kind.poke(MemoryIssueKind.TMA)
      age(dut.io.entry.robAge, 83)
      dut.io.entry.addr.poke(0x10080.U)
      dut.io.entry.data.poke((8 | (128 << 10) | (4 << 20)).U)
      dut.io.entry.payload.poke((0x110040 >> 6).U)
      dut.io.entry.store.poke(true.B)
      dut.io.entry.op.poke(0.U)
      dut.io.entry.reg.poke(0.U)
      dut.io.entry.elemWidth.poke(0.U)

      val request = dut.io.request
      request.robAge.index.expect(19.U)
      request.robAge.position.expect(true.B)
      request.isStore.expect(true.B)
      request.hasAccess.expect(true.B)
      request.addressKnown.expect(true.B)
      request.rangeStart.expect(0x10080.U)
      request.rangeEnd.expect(0x20080.U)
      request.secondaryValid.expect(true.B)
      request.secondaryLine.expect((0x110040 >> 6).U)

      val limit = 1 << MemoryOrderTracker.AddressBits
      dut.io.entry.addr.poke((limit - 0x10000).U)
      request.addressKnown.expect(true.B)
      request.rangeEnd.expect(limit.U)
      dut.io.entry.addr.poke((limit - 0x10000 + 64).U)
      request.addressKnown.expect(false.B)
      dut.io.entry.data.poke((1023 | (1023 << 10) | (4 << 20)).U)
      request.addressKnown.expect(false.B)

      // DTCM -> DDR reads matrix memory but still reads the descriptor.
      dut.io.entry.store.poke(false.B)
      request.isStore.expect(false.B)
      request.secondaryValid.expect(true.B)
      request.secondaryLine.expect((0x110040 >> 6).U)
    }
  }
}
