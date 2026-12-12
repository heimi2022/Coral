package coralnpu

import chisel3._
import chisel3.simulator.scalatest.ChiselSim
import org.scalatest.freespec.AnyFreeSpec

class VectorMemoryOrderRangeSpec extends AnyFreeSpec with ChiselSim {
  class Tester extends Module {
    private val p = new Parameters
    p.enableRvv = true
    val io = IO(new Bundle {
      val op = Input(LsuOp())
      val base = Input(UInt(21.W))
      val stride = Input(UInt(32.W))
      val vl = Input(UInt(8.W))
      val elemWidth = Input(UInt(3.W))
      val nfields = Input(UInt(3.W))
      val whole = Input(Bool())
      val mask = Input(Bool())
      val request = Output(new MemoryOrderRequest(p))
      val scalarRequest = Output(new MemoryOrderRequest(p))
      val localDtcm = Output(Bool())
    })
    val uop = Wire(new LsuUOp(p))
    uop := 0.U.asTypeOf(new LsuUOp(p))
    uop.op := io.op
    uop.addr := io.base
    uop.data := io.stride
    uop.vl.get := io.vl
    uop.elemWidth.get := io.elemWidth
    uop.nfields.get := io.nfields
    uop.wholeRegister.get := io.whole
    uop.maskOperation.get := io.mask
    io.request := VectorMemoryOrderRange(uop, p)
    io.scalarRequest := ScalarMemoryOrderRange(uop, p)
    io.localDtcm := MemoryIssueEntry.fromLsu(uop, p).localDtcm
  }

  "Cover every strided element with the expanded endpoint or mark its range unknown" in {
    simulate(new Tester) { dut =>
      val limit = 1 << MemoryOrderTracker.AddressBits
      dut.io.op.poke(LsuOp.VLOAD_STRIDED)
      dut.io.whole.poke(false.B)
      dut.io.mask.poke(false.B)
      // Include width encodings, segmented accesses, the 13-bit stride boundary,
      // zero/small/negative strides and endpoints around the address limit.
      for ((width, bytes) <- Seq(0 -> 1, 1 -> 2, 2 -> 4, 5 -> 2, 6 -> 4);
           fields <- Seq(1, 3, 8);
           vl <- Seq(0, 1, 16, 128);
           stride <- Seq(BigInt(0), BigInt(fields * bytes - 1), BigInt(fields * bytes),
                         BigInt(64), BigInt(4095), BigInt(4096), BigInt(8191),
                         BigInt(8192), BigInt("fffffffc", 16));
           base <- Seq(0, 0x110000, limit - 64)) {
        dut.io.base.poke(base.U)
        dut.io.stride.poke(stride.U)
        dut.io.vl.poke(vl.U)
        dut.io.elemWidth.poke(width.U)
        dut.io.nfields.poke((fields - 1).U)
        val conservativeEnd = BigInt(base) + vl * stride
        val known = vl == 0 || (stride >= fields * bytes && stride <= 8191 &&
                                conservativeEnd <= limit)
        dut.io.request.hasAccess.expect((vl != 0).B)
        dut.io.request.addressKnown.expect(known.B)
        dut.io.request.rangeStart.expect(base.U)
        dut.io.request.secondaryValid.expect(false.B)
        if (vl == 0) {
          dut.io.request.rangeEnd.expect(base.U)
        } else if (known) {
          dut.io.request.rangeEnd.expect(conservativeEnd.U)
          for (element <- 0 until vl) {
            val lastByte = BigInt(base) + element * stride + fields * bytes - 1
            assert(lastByte < conservativeEnd)
          }
        }
        dut.clock.step()
      }

      dut.io.base.poke(0x110000.U)
      dut.io.stride.poke(64.U)
      dut.io.vl.poke(16.U)
      dut.io.elemWidth.poke(2.U)
      dut.io.nfields.poke(2.U)
      dut.io.op.poke(LsuOp.VLOAD_UNIT)
      dut.io.request.addressKnown.expect(true.B)
      dut.io.request.rangeEnd.expect((0x110000 + 16 * 4 * 3).U)
      dut.io.request.secondaryValid.expect(false.B)
      dut.io.mask.poke(true.B)
      dut.io.vl.poke(17.U)
      dut.io.request.rangeEnd.expect((0x110000 + 3).U)
      dut.io.mask.poke(false.B)
      dut.io.op.poke(LsuOp.VLOAD_UINDEXED)
      dut.io.request.addressKnown.expect(false.B)
      dut.io.op.poke(LsuOp.VLOAD_UNIT)
      dut.io.whole.poke(true.B)
      dut.io.vl.poke(0.U)
      dut.io.request.hasAccess.expect(true.B)
      dut.io.request.addressKnown.expect(false.B)
      dut.io.whole.poke(false.B)
      dut.io.vl.poke(128.U)
      dut.io.base.poke((limit - 64).U)
      dut.io.request.addressKnown.expect(false.B)
      dut.io.mask.poke(true.B)
      dut.io.vl.poke(128.U)
      dut.io.base.poke((limit - 16).U)
      dut.io.request.addressKnown.expect(true.B)
      dut.io.request.rangeEnd.expect(limit.U)
    }
  }

  "Keep scalar exclusive endpoints and classify the final DTCM bytes as local" in {
    simulate(new Tester) { dut =>
      val limit = 1 << MemoryOrderTracker.AddressBits
      val p = new Parameters
      val layout = CoralMemoryMap(p.itcmSizeKBytes, p.dtcmSizeKBytes)
      val dtcmEnd = layout.dtcmBase + layout.dtcmBytes
      dut.io.stride.poke(0.U)
      dut.io.vl.poke(0.U)
      dut.io.elemWidth.poke(0.U)
      dut.io.nfields.poke(0.U)
      dut.io.whole.poke(false.B)
      dut.io.mask.poke(false.B)
      for ((op, bytes) <- Seq(LsuOp.LB -> 1, LsuOp.SB -> 1,
                              LsuOp.LH -> 2, LsuOp.SH -> 2,
                              LsuOp.LW -> 4, LsuOp.SW -> 4)) {
        dut.io.op.poke(op)
        for (end <- Seq(dtcmEnd, limit)) {
          dut.io.base.poke((end - bytes).U)
          dut.io.scalarRequest.addressKnown.expect(true.B)
          dut.io.scalarRequest.rangeStart.expect((end - bytes).U)
          dut.io.scalarRequest.rangeEnd.expect(end.U)
          dut.io.localDtcm.expect((end == dtcmEnd).B)
        }
      }
      dut.io.base.poke((limit - 1).U)
      dut.io.op.poke(LsuOp.LW)
      dut.io.scalarRequest.addressKnown.expect(false.B)
      dut.io.localDtcm.expect(false.B)
    }
  }
}
