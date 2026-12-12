package coralnpu

import chisel3._
import chisel3.simulator.scalatest.ChiselSim
import coralnpu.matrix.MatrixMemOp
import org.scalatest.freespec.AnyFreeSpec

class MatrixMemoryOrderRangeSpec extends AnyFreeSpec with ChiselSim {
  class Tester extends Module {
    private val p = new Parameters
    p.enableMatrix = true
    val io = IO(new Bundle {
      val entry = Input(new MemoryIssueEntry(p))
      val request = Output(new MemoryOrderRequest(p))
    })
    io.request := MatrixMemoryOrderRange(io.entry, p)
  }

  "Use the transposed memory row count for ST_CT" in {
    simulate(new Tester) { dut =>
      dut.io.entry.kind.poke(MemoryIssueKind.MATRIX)
      dut.io.entry.robAge.index.poke(0.U)
      dut.io.entry.robAge.position.poke(false.B)
      dut.io.entry.addr.poke(0x20000.U)
      dut.io.entry.data.poke(256.U) // 64B-aligned stride
      dut.io.entry.payload.poke(((32 << 8) | 64).U) // C register shape M=32, N=64
      dut.io.entry.store.poke(true.B)
      dut.io.entry.reg.poke(4.U)
      dut.io.entry.elemWidth.poke(2.U)
      dut.io.entry.op.poke(MatrixMemOp.ST_C.asUInt)

      dut.io.request.rangeStart.expect(0x20000.U)
      dut.io.request.rangeEnd.expect((0x20000 + 32 * 256).U)
      dut.io.request.isMatrixCStore.expect(true.B)

      dut.io.entry.op.poke(MatrixMemOp.ST_CT.asUInt)
      dut.io.request.rangeStart.expect(0x20000.U)
      dut.io.request.rangeEnd.expect((0x20000 + 64 * 256).U)
      dut.io.request.isMatrixCStore.expect(true.B)

      val limit = 1 << MemoryOrderTracker.AddressBits
      dut.io.entry.addr.poke((limit - 64 * 256).U)
      dut.io.request.addressKnown.expect(true.B)
      dut.io.request.rangeEnd.expect(limit.U)
      dut.io.entry.addr.poke((limit - 64 * 256 + 64).U)
      dut.io.request.addressKnown.expect(false.B)
      dut.io.entry.data.poke(65535.U)
      dut.io.request.addressKnown.expect(false.B)
      dut.io.entry.addr.poke(0.U)
      dut.io.entry.data.poke(32768.U)
      dut.io.request.addressKnown.expect(true.B)
      dut.io.request.rangeEnd.expect(limit.U)
    }
  }
}
