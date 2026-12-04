package coralnpu

import chisel3._
import chisel3.simulator.scalatest.ChiselSim
import org.scalatest.freespec.AnyFreeSpec

class TmaDecodeSpec extends AnyFreeSpec with ChiselSim {
  class Tester(matrixEnabled: Boolean) extends Module {
    private val p = new Parameters
    p.enableMatrix = matrixEnabled

    val io = IO(new Bundle {
      val inst = Input(UInt(32.W))
      val tma = Output(Vec(p.instructionLanes, Bool()))
      val tmaDdrToDtcm = Output(Vec(p.instructionLanes, Bool()))
      val illegal = Output(Vec(p.instructionLanes, Bool()))
      val readsRs1 = Output(Vec(p.instructionLanes, Bool()))
      val readsRs2 = Output(Vec(p.instructionLanes, Bool()))
      val slot0Only = Output(Vec(p.instructionLanes, Bool()))
      val matrix = Output(Vec(p.instructionLanes, Bool()))
      val lsu = Output(Vec(p.instructionLanes, Bool()))
      val alu = Output(Vec(p.instructionLanes, Bool()))
      val rs1Set = Output(Vec(p.instructionLanes, Bool()))
      val rs2Set = Output(Vec(p.instructionLanes, Bool()))
    })

    for (lane <- 0 until p.instructionLanes) {
      val decoded = DecodeInstruction(p, lane, 0.U(32.W), io.inst, 0.U(3.W))
      io.tma(lane) := decoded.tma
      io.tmaDdrToDtcm(lane) := decoded.tmaDdrToDtcm
      io.illegal(lane) := decoded.undef
      io.readsRs1(lane) := decoded.readsRs1()
      io.readsRs2(lane) := decoded.readsRs2()
      io.slot0Only(lane) := decoded.forceSlot0Only()
      io.matrix(lane) := decoded.isMatrixInstruction()
      io.lsu(lane) := decoded.isLsu()
      io.alu(lane) := decoded.isAlu()
      io.rs1Set(lane) := decoded.rs1Set()
      io.rs2Set(lane) := decoded.rs2Set()
    }
  }

  for (matrixEnabled <- Seq(false, true)) {
    s"Decode TMA S-type operands, direction, and slot restriction with matrix enabled=$matrixEnabled" in {
      simulate(new Tester(matrixEnabled)) { dut =>
        // Exercise every rs1/rs2 index and both direction values. Multiplication
        // by an odd number permutes the five-bit rs2 index space.
        for (rs1 <- 0 until 32) {
          val rs2 = (rs1 * 13 + 7) & 31
          val direction = rs1 & 1
          val inst = (rs2.toLong << 20) | (rs1.toLong << 15) |
            (direction.toLong << 7) | 0x0bL
          dut.io.inst.poke(inst.U)
          for (lane <- 0 until 4) {
            dut.io.tma(lane).expect(true.B)
            dut.io.tmaDdrToDtcm(lane).expect((direction == 0).B)
            dut.io.illegal(lane).expect(false.B)
            dut.io.readsRs1(lane).expect(true.B)
            dut.io.readsRs2(lane).expect(true.B)
            dut.io.slot0Only(lane).expect(true.B)
            dut.io.matrix(lane).expect(false.B)
            dut.io.lsu(lane).expect(false.B)
            dut.io.alu(lane).expect(false.B)
            dut.io.rs1Set(lane).expect(false.B)
            dut.io.rs2Set(lane).expect(false.B)
          }
          dut.clock.step()
        }

        // Explicitly check both directions with the same nontrivial operands.
        for (direction <- 0 until 2) {
          val inst = (29L << 20) | (17L << 15) | (direction.toLong << 7) | 0x0bL
          dut.io.inst.poke(inst.U)
          dut.io.tma(0).expect(true.B)
          dut.io.tmaDdrToDtcm(0).expect((direction == 0).B)
          dut.io.readsRs1(0).expect(true.B)
          dut.io.readsRs2(0).expect(true.B)
          dut.clock.step()
        }

        // Every nonzero value of each reserved field must remain illegal.
        for ((shift, width) <- Seq((25, 7), (12, 3), (8, 4));
             value <- 1 until (1 << width)) {
          val inst = (23L << 20) | (17L << 15) | (value.toLong << shift) | 0x0bL
          dut.io.inst.poke(inst.U)
          for (lane <- 0 until 4) {
            dut.io.tma(lane).expect(false.B)
            dut.io.illegal(lane).expect(true.B)
          }
          // Drain ChiselSim's queued checks before filling the command pipes.
          dut.clock.step()
        }

        // Neighboring custom opcode spaces must not select TMA.
        for (opcode <- Seq(0x2b, 0x5b, 0x7b)) {
          dut.io.inst.poke(((23L << 20) | (10L << 15) | opcode.toLong).U)
          dut.io.tma(0).expect(false.B)
          dut.io.illegal(0).expect(true.B)
        }

        dut.io.inst.poke(0x00150513L.U) // addi a0, a0, 1
        dut.io.tma(0).expect(false.B)
        dut.io.tmaDdrToDtcm(0).expect(false.B)
        dut.io.illegal(0).expect(false.B)
        dut.io.alu(0).expect(true.B)
        dut.io.slot0Only(0).expect(false.B)

        dut.io.inst.poke(0x00052503L.U) // lw a0, 0(a0)
        dut.io.tma(0).expect(false.B)
        dut.io.tmaDdrToDtcm(0).expect(false.B)
        dut.io.illegal(0).expect(false.B)
        dut.io.lsu(0).expect(true.B)

        if (matrixEnabled) {
          dut.io.inst.poke(0x1000002bL.U) // msettileki 0
          dut.io.tma(0).expect(false.B)
          dut.io.tmaDdrToDtcm(0).expect(false.B)
          dut.io.illegal(0).expect(false.B)
          dut.io.matrix(0).expect(true.B)
          dut.io.slot0Only(0).expect(true.B)
        }
      }
    }
  }
}
