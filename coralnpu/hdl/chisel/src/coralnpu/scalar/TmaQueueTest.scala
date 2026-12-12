package coralnpu

import chisel3._
import chisel3.util._
import chisel3.util.experimental.BoringUtils
import chisel3.simulator.scalatest.ChiselSim
import org.scalatest.freespec.AnyFreeSpec

class TmaQueueSpec extends AnyFreeSpec with ChiselSim {
  private def parameters(extensions: Boolean): Parameters = {
    val p = new Parameters
    p.enableMatrix = extensions
    p.enableRvv = extensions
    p
  }

  class CodecTester(extensions: Boolean) extends Module {
    private val p = parameters(extensions)
    val io = IO(new Bundle {
      val cmd = Input(new TmaDispatchCommand(p))
      val rs1 = Input(UInt(32.W))
      val rs2 = Input(UInt(32.W))
      val entry = Output(new MemoryIssueEntry(p))
      val isTma = Output(Bool())
      val command = Output(new TmaCommand(p))
    })
    io.entry := MemoryIssueEntry.fromTma(io.cmd, io.rs1, io.rs2, p)
    io.command := MemoryIssueEntry.toTma(io.entry, p)
    io.isTma := io.entry.isTma
  }

  // Connect the actual Dispatch and Regfile, rather than fabricating bus operands.
  class IngressTester(extensions: Boolean, loadOnly: Boolean = false) extends Module {
    val p = parameters(extensions)
    val io = IO(new Bundle {
      val inst = Vec(p.instructionLanes, Flipped(Decoupled(new FetchInstruction(p))))
      val enabled = Input(Bool())
      val robSpace = Input(UInt(log2Ceil(p.retirementBufferSize + 1).W))
      val age = Input(new RobAge(p))
      val writeValid = Input(Bool())
      val writeAddr = Input(UInt(5.W))
      val writeData = Input(UInt(32.W))
      val markValid = Input(Bool())
      val markAddr = Input(UInt(5.W))
      val capacity = Output(UInt(p.memoryIssueQueueCountWidth.W))
      val enqueued = Output(Bool())
      val head = Output(new TmaCommand(p))
      val headIsTma = Output(Bool())
      val candidateValid = Output(Bool())
      val lsuValid = Output(Bool())
      val matrixValid = Output(Bool())
      val busValid = Output(Bool())
      val busBypass = Output(Bool())
      val busImmediate = Output(Bool())
      val rdMarked = Output(Bool())
      val tma = Decoupled(new TmaCommand(p))
      val tmaDone = Flipped(Valid(new RobAge(p)))
      val tmaActive = Output(Bool())
      val lsuDone = Flipped(Valid(new RobAge(p)))
      val lsuAge = Output(new RobAge(p))
    })
    val dispatch = Module(new DispatchV2(p))
    val regfile = Module(new Regfile(p))
    val unit = Module(new MemoryIssueUnit(p))
    dispatch.io.inst <> io.inst
    dispatch.io.halted := false.B
    dispatch.io.mactive := false.B
    dispatch.io.lsuActive := unit.io.pending || unit.io.tmaActive
    dispatch.io.branchTaken := false.B
    dispatch.io.interlock := false.B
    dispatch.io.scoreboard := regfile.io.scoreboard
    dispatch.io.lsuQueueCapacity := unit.io.queueCapacity
    dispatch.io.retirement_buffer_nSpace := io.robSpace
    dispatch.io.retirement_buffer_empty := true.B
    dispatch.io.retirement_buffer_trap_pending := false.B
    dispatch.io.single_step := false.B
    dispatch.io.debug_mode := false.B
    dispatch.io.robAge := 0.U.asTypeOf(dispatch.io.robAge)
    dispatch.io.robAge(0) := io.age
    dispatch.io.tma.ready := io.enabled && unit.io.tmaReq.ready
    unit.io.tmaReq.valid := io.enabled && dispatch.io.tma.valid
    unit.io.tmaReq.bits := dispatch.io.tma.bits
    unit.io.req <> dispatch.io.lsu
    unit.io.busPort := regfile.io.busPort
    unit.io.complete := io.lsuDone
    io.tma.valid := unit.io.tmaIssue.valid
    io.tma.bits := unit.io.tmaIssue.bits
    unit.io.tmaIssue.ready := io.tma.ready &&
      (if (loadOnly) unit.io.tmaIssue.bits.ddrToDtcm else true.B)
    unit.io.tmaComplete := io.tmaDone
    io.tmaActive := unit.io.tmaActive
    io.lsuAge := unit.io.lsuIssue.bits.uop.robAge
    unit.io.flush.ready := true.B
    unit.io.lsuIssue.ready := true.B
    for (i <- 0 until p.instructionLanes) {
      dispatch.io.mlu(i).ready := true.B
      dispatch.io.dvu(i).ready := true.B
      dispatch.io.jalrTarget(i).data := 0.U
      regfile.io.readAddr(2 * i) := dispatch.io.rs1Read(i)
      regfile.io.readAddr(2 * i + 1) := dispatch.io.rs2Read(i)
      regfile.io.readSet(2 * i) := dispatch.io.rs1Set(i)
      regfile.io.readSet(2 * i + 1) := dispatch.io.rs2Set(i)
      regfile.io.writeAddr(i) := dispatch.io.rdMark(i)
      regfile.io.busAddr(i) := dispatch.io.busRead(i)
    }
    when(io.markValid) {
      regfile.io.writeAddr(0).valid := true.B
      regfile.io.writeAddr(0).addr := io.markAddr
    }
    regfile.io.writeData := 0.U.asTypeOf(regfile.io.writeData)
    regfile.io.writeData(0).valid := io.writeValid
    regfile.io.writeData(0).bits.addr := io.writeAddr
    regfile.io.writeData(0).bits.data := io.writeData
    regfile.io.writeMask := 0.U.asTypeOf(regfile.io.writeMask)
    regfile.io.debugWriteValid := io.writeValid
    regfile.io.debugBusPort.idx := 0.U
    if (p.enableRvv) {
      dispatch.io.rvv.get.foreach(_.ready := true.B)
      dispatch.io.rvvState.get := 0.U.asTypeOf(dispatch.io.rvvState.get)
      dispatch.io.rvvState.get.valid := true.B
      dispatch.io.rvvIdle.get := true.B
      dispatch.io.rvvQueueCapacity.get := 8.U
      unit.io.rvvState.get := dispatch.io.rvvState.get
    }
    if (p.enableMatrix) {
      dispatch.io.matrixTile.get := 0.U.asTypeOf(dispatch.io.matrixTile.get)
      dispatch.io.matrixMul.get.ready := true.B
      dispatch.io.matrixZero.get.ready := true.B
      unit.io.matrixReq.get <> dispatch.io.matrixMem.get
      unit.io.matrixDispatchAllowed.get := true.B
      unit.io.matrixIssue.get.ready := true.B
      unit.io.matrixIssueAllowed.get := true.B
      unit.io.matrixComplete.get := 0.U.asTypeOf(unit.io.matrixComplete.get)
      unit.io.matrixWake.get := false.B
    }
    // Test-only taps: do not add debug ports to the production queue interface.
    val selected = BoringUtils.tapAndRead(unit.queue.io.selection.bits)
    io.head := MemoryIssueEntry.toTma(selected, p)
    io.headIsTma := selected.isTma
    io.candidateValid := BoringUtils.tapAndRead(unit.queue.io.candidate.valid)
    io.capacity := unit.io.queueCapacity
    io.enqueued := unit.io.tmaReq.fire
    io.lsuValid := unit.io.lsuIssue.valid
    io.matrixValid := unit.io.matrixIssue.map(_.valid).getOrElse(false.B)
    io.busValid := dispatch.io.busRead(0).valid
    io.busBypass := dispatch.io.busRead(0).bypass
    io.busImmediate := dispatch.io.busRead(0).immen
    io.rdMarked := dispatch.io.rdMark.map(_.valid).reduce(_ || _)
  }

  private def age(port: RobAge, value: Int): Unit = {
    port.index.poke((value & 63).U)
    port.position.poke((value >= 64).B)
  }

  private def rs1(address: Int, descriptor: Int): BigInt =
    BigInt(address >> 6) | (BigInt(descriptor >> 6) << 15)

  private def rs2(stride: Int, rows: Int, blocks: Int): BigInt =
    BigInt(stride) | (BigInt(rows) << 10) | (BigInt(blocks) << 20)

  private def instruction(direction: Int = 0, r1: Int = 5, r2: Int = 6): BigInt =
    BigInt(0x0b) | (BigInt(direction) << 7) | (BigInt(r1) << 15) | (BigInt(r2) << 20)

  private def initialize(dut: IngressTester): Unit = {
    dut.io.enabled.poke(true.B)
    dut.io.robSpace.poke(4.U)
    age(dut.io.age, 0)
    dut.io.writeValid.poke(false.B)
    dut.io.writeAddr.poke(0.U)
    dut.io.writeData.poke(0.U)
    dut.io.markValid.poke(false.B)
    dut.io.markAddr.poke(0.U)
    dut.io.tma.ready.poke(false.B)
    dut.io.tmaDone.valid.poke(false.B)
    age(dut.io.tmaDone.bits, 0)
    dut.io.lsuDone.valid.poke(false.B)
    age(dut.io.lsuDone.bits, 0)
    for (port <- dut.io.inst) {
      port.valid.poke(false.B)
      port.bits.inst.poke(0x13.U)
      port.bits.addr.poke(0.U)
      port.bits.brchFwd.poke(false.B)
    }
    dut.clock.step(2)
  }

  private def write(dut: IngressTester, address: Int, data: BigInt): Unit = {
    dut.io.writeValid.poke(true.B)
    dut.io.writeAddr.poke(address.U)
    dut.io.writeData.poke(data.U)
    dut.clock.step()
    dut.io.writeValid.poke(false.B)
  }

  for (extensions <- Seq(false, true)) {
    s"Wake a reserved Load-only TMA after engine backpressure without a completion, extensions=$extensions" in {
      simulate(new IngressTester(extensions, loadOnly = true)) { dut =>
        initialize(dut)
        write(dut, 5, rs1(0x10080, 0x110040))
        write(dut, 6, rs2(8, 2, 4))
        write(dut, 7, 0x10080)
        age(dut.io.age, 7)
        dut.io.inst(0).bits.inst.poke(instruction().U)
        dut.io.inst(0).valid.poke(true.B)
        dut.io.enqueued.expect(true.B)
        dut.clock.step()
        // Fill the visible window with dependent LSU loads. Their store bits
        // are false, so selecting one would hide the Load-only engine's ready.
        for ((register, instructionAge) <- Seq((9, 8), (10, 9))) {
          age(dut.io.age, instructionAge)
          dut.io.inst(0).bits.inst.poke(((7 << 15) | (2 << 12) | (register << 7) | 3).U)
          dut.io.inst(0).ready.expect(true.B)
          dut.clock.step()
        }
        dut.io.inst(0).valid.poke(false.B)
        dut.clock.step(8)
        dut.io.capacity.expect((dut.p.memoryIssueQueueDepth - 3).U)
        dut.io.candidateValid.expect(false.B)
        dut.io.tma.ready.poke(true.B)
        var issued = 0
        for (_ <- 0 until 8) {
          if (dut.io.tma.valid.peek().litToBoolean) {
            dut.io.tma.bits.ddrToDtcm.expect(true.B)
            dut.io.tma.bits.robAge.index.expect(7.U)
            issued += 1
          }
          dut.io.lsuValid.expect(false.B)
          dut.clock.step()
        }
        assert(issued == 1, "TMA did not wake when the Load-only engine became ready")
        dut.io.tmaDone.valid.poke(true.B)
        age(dut.io.tmaDone.bits, 7)
        dut.clock.step()
        dut.io.tmaDone.valid.poke(false.B)
        val released = scala.collection.mutable.ArrayBuffer.empty[Int]
        for (_ <- 0 until 8) {
          if (dut.io.lsuValid.peek().litToBoolean) {
            released += dut.io.lsuAge.index.peek().litValue.toInt
          }
          dut.clock.step()
        }
        assert(released.toSeq == Seq(8, 9))
        dut.io.capacity.expect(dut.p.memoryIssueQueueDepth.U)
      }
    }

    s"Issue TMA snapshots after backpressure and release both ranges on completion, extensions=$extensions" in {
      simulate(new IngressTester(extensions)) { dut =>
        initialize(dut)
        write(dut, 5, rs1(0x10080, 0x110040))
        write(dut, 6, rs2(8, 128, 4))
        age(dut.io.age, 7)
        dut.io.inst(0).bits.inst.poke(instruction().U)
        dut.io.inst(0).valid.poke(true.B)
        dut.io.enqueued.expect(true.B)
        dut.clock.step()
        dut.io.inst(0).valid.poke(false.B)
        // Register writes during execution backpressure must not change snapshots.
        write(dut, 5, rs1(0x80000, 0x11ffc0))
        write(dut, 6, rs2(16, 64, 8))
        dut.io.tma.valid.expect(false.B)
        dut.io.tma.ready.poke(true.B)
        var seen = false
        for (_ <- 0 until 6) {
          if (dut.io.tma.valid.peek().litToBoolean) {
            assert(!seen)
            dut.io.tma.bits.dtcmLine.expect((0x10080 >> 6).U)
            dut.io.tma.bits.descriptorLine.expect((0x110040 >> 6).U)
            dut.io.tma.bits.rows.expect(128.U)
            dut.io.tma.bits.strideLines.expect(8.U)
            dut.io.tma.bits.rowBlocks.expect(4.U)
            dut.io.tma.bits.ddrToDtcm.expect(true.B)
            dut.io.tma.bits.robAge.index.expect(7.U)
            seen = true
          }
          dut.clock.step()
        }
        assert(seen)
        dut.io.capacity.expect(dut.p.memoryIssueQueueDepth.U)
        dut.io.tmaActive.expect(true.B)

        // A load overlaps the data slot; a store overlaps the descriptor slot.
        write(dut, 7, 0x10084)
        age(dut.io.age, 8)
        dut.io.inst(0).bits.inst.poke(0x0003a503.U) // lw a0, 0(x7)
        dut.io.inst(0).valid.poke(true.B)
        dut.io.inst(0).ready.expect(true.B)
        dut.clock.step()
        dut.io.inst(0).valid.poke(false.B)
        write(dut, 9, 0x110050)
        age(dut.io.age, 9)
        dut.io.inst(0).bits.inst.poke(((9L << 15) | 0x2023L).U) // sw x0, 0(x9)
        dut.io.inst(0).valid.poke(true.B)
        dut.io.inst(0).ready.expect(true.B)
        dut.clock.step()
        dut.io.inst(0).valid.poke(false.B)
        for (_ <- 0 until 5) {
          dut.io.lsuValid.expect(false.B)
          dut.clock.step()
        }
        dut.io.tmaDone.valid.poke(true.B)
        age(dut.io.tmaDone.bits, 7)
        dut.clock.step()
        dut.io.tmaDone.valid.poke(false.B)
        dut.io.tmaActive.expect(false.B)
        val released = scala.collection.mutable.ArrayBuffer.empty[Int]
        for (_ <- 0 until 8) {
          if (dut.io.lsuValid.peek().litToBoolean) {
            released += dut.io.lsuAge.index.peek().litValue.toInt
          }
          dut.clock.step()
        }
        assert(released.toSeq == Seq(8, 9))
        dut.io.capacity.expect(dut.p.memoryIssueQueueDepth.U)
      }
    }

    s"Pack absolute TMA addresses and shape without field loss, extensions=$extensions" in {
      simulate(new CodecTester(extensions)) { dut =>
        val samples = Seq(
          (0x10080, 0x110000, 4, 128, 4),
          (0x1fffc0, 0x1fffc0, 1023, 1023, 255),
          (0, 0, 1, 1, 1),
          (0x100000, 0x11ffc0, 512, 512, 128))
        for ((address, descriptor, stride, rows, blocks) <- samples;
             direction <- Seq(false, true)) {
          age(dut.io.cmd.robAge, 83)
          dut.io.cmd.ddrToDtcm.poke(direction.B)
          dut.io.rs1.poke(rs1(address, descriptor).U)
          dut.io.rs2.poke(rs2(stride, rows, blocks).U)
          dut.io.isTma.expect(true.B)
          dut.io.entry.store.expect(direction.B)
          dut.io.entry.op.expect(0.U)
          dut.io.entry.reg.expect(0.U)
          dut.io.entry.elemWidth.expect(0.U)
          dut.io.command.dtcmLine.expect((address >> 6).U)
          dut.io.command.descriptorLine.expect((descriptor >> 6).U)
          dut.io.command.strideLines.expect(stride.U)
          dut.io.command.rows.expect(rows.U)
          dut.io.command.rowBlocks.expect(blocks.U)
          dut.io.command.ddrToDtcm.expect(direction.B)
          dut.io.command.robAge.index.expect(19.U)
          dut.io.command.robAge.position.expect(true.B)
          dut.clock.step()
        }

        val p = parameters(extensions)
        val layout = CoralMemoryMap(p.itcmSizeKBytes, p.dtcmSizeKBytes)
        val end = layout.dtcmBase + layout.dtcmBytes
        dut.io.rs1.poke(rs1(end - 64, end - 64).U)
        dut.io.rs2.poke(rs2(1, 1, 1).U)
        dut.io.entry.localDtcm.expect(true.B)
        dut.io.rs2.poke(rs2(2, 1, 1).U)
        dut.io.entry.localDtcm.expect(false.B)
      }
    }

    s"Snapshot real operands, enforce RAW/ROB/lane guards and queue backpressure, extensions=$extensions" in {
      simulate(new IngressTester(extensions)) { dut =>
        initialize(dut)
        val addresses = rs1(0x10080, 0x110040)
        val shape = rs2(8, 128, 4)
        write(dut, 5, addresses)
        write(dut, 6, shape)
        dut.io.inst(0).bits.inst.poke(instruction().U)
        dut.io.inst(0).valid.poke(true.B)
        // Model an upstream enable gate independently of queue capacity.
        dut.io.enabled.poke(false.B)
        dut.io.inst(0).ready.expect(false.B)
        dut.io.enqueued.expect(false.B)
        dut.clock.step()
        dut.io.enabled.poke(true.B)
        dut.io.robSpace.poke(0.U)
        dut.io.inst(0).ready.expect(false.B)
        dut.io.enqueued.expect(false.B)
        dut.clock.step()
        dut.io.robSpace.poke(4.U)
        // Both sources must wait for their registered data, including writeback cycle.
        for ((register, value) <- Seq((5, addresses), (6, shape))) {
          dut.io.enabled.poke(false.B)
          dut.io.markValid.poke(true.B)
          dut.io.markAddr.poke(register.U)
          dut.clock.step()
          dut.io.markValid.poke(false.B)
          dut.io.enabled.poke(true.B)
          dut.io.inst(0).ready.expect(false.B)
          dut.io.enqueued.expect(false.B)
          dut.io.writeValid.poke(true.B)
          dut.io.writeAddr.poke(register.U)
          dut.io.writeData.poke(value.U)
          dut.io.inst(0).ready.expect(false.B)
          dut.clock.step()
          dut.io.writeValid.poke(false.B)
        }
        age(dut.io.age, 83)
        dut.io.inst(1).valid.poke(true.B)
        dut.io.inst(1).bits.inst.poke(0x00100513.U) // younger addi must not coissue
        dut.io.inst(1).ready.expect(false.B)
        dut.io.inst(0).ready.expect(true.B)
        dut.io.enqueued.expect(true.B)
        dut.io.busValid.expect(true.B)
        dut.io.busBypass.expect(false.B)
        dut.io.busImmediate.expect(false.B)
        dut.io.rdMarked.expect(false.B)
        dut.clock.step()
        dut.io.inst(0).valid.poke(false.B)
        dut.io.inst(1).valid.poke(false.B)
        dut.io.capacity.expect((dut.p.memoryIssueQueueDepth - 1).U)
        dut.io.headIsTma.expect(true.B)
        dut.io.head.dtcmLine.expect((0x10080 >> 6).U)
        dut.io.head.descriptorLine.expect((0x110040 >> 6).U)
        dut.io.head.strideLines.expect(8.U)
        dut.io.head.rows.expect(128.U)
        dut.io.head.rowBlocks.expect(4.U)
        dut.io.head.ddrToDtcm.expect(true.B)
        dut.io.head.robAge.index.expect(19.U)
        dut.io.head.robAge.position.expect(true.B)
        // Selection bits are only meaningful while selection.valid is asserted.
        write(dut, 5, rs1(0x80000, 0x11ffc0))
        write(dut, 6, rs2(16, 64, 8))
        // Fill all remaining slots, alternating directions; TMA must not issue yet.
        dut.io.inst(0).valid.poke(true.B)
        for (i <- 1 until dut.p.memoryIssueQueueDepth) {
          age(dut.io.age, 83 + i)
          dut.io.inst(0).bits.inst.poke(instruction(i & 1).U)
          dut.io.inst(0).ready.expect(true.B)
          dut.io.enqueued.expect(true.B)
          dut.io.lsuValid.expect(false.B)
          dut.io.matrixValid.expect(false.B)
          dut.clock.step()
          dut.io.capacity.expect((dut.p.memoryIssueQueueDepth - 1 - i).U)
        }
        dut.io.inst(0).ready.expect(false.B)
        dut.io.enqueued.expect(false.B)
        dut.clock.step(3)
        dut.io.capacity.expect(0.U)
        dut.io.inst(0).valid.poke(false.B)
        // The visible entries are reserved; later entries wait outside the
        // queue's eight-entry Tracker lookahead window.
        dut.io.candidateValid.expect(false.B)
        dut.io.lsuValid.expect(false.B)
        dut.io.matrixValid.expect(false.B)
      }
    }

    s"Keep external loads behind a queued DTCM-to-DDR TMA, extensions=$extensions" in {
      simulate(new IngressTester(extensions)) { dut =>
        initialize(dut)
        write(dut, 5, rs1(0x80000, 0x11ffc0))
        write(dut, 6, rs2(16, 64, 8))
        age(dut.io.age, 7)
        dut.io.inst(0).bits.inst.poke(instruction(1).U)
        dut.io.inst(0).valid.poke(true.B)
        dut.io.enqueued.expect(true.B)
        dut.io.rdMarked.expect(false.B) // bit 7 is direction, not rd=x1
        dut.clock.step()
        dut.io.inst(0).valid.poke(false.B)
        dut.io.head.ddrToDtcm.expect(false.B)
        dut.io.head.dtcmLine.expect((0x80000 >> 6).U)
        dut.io.head.descriptorLine.expect((0x11ffc0 >> 6).U)
        dut.io.head.strideLines.expect(16.U)
        dut.io.head.rows.expect(64.U)
        dut.io.head.rowBlocks.expect(8.U)
        // The Tracker does not know the TMA's descriptor-backed DDR range.
        // Keep an external scalar load ordered until that TMA completes.
        write(dut, 7, 0x20000000)
        age(dut.io.age, 8)
        dut.io.inst(0).bits.inst.poke(0x0003a503.U) // lw a0, 0(x7)
        dut.io.inst(0).valid.poke(true.B)
        dut.io.inst(0).ready.expect(true.B)
        dut.io.enqueued.expect(false.B)
        dut.clock.step()
        dut.io.inst(0).valid.poke(false.B)
        dut.io.capacity.expect((dut.p.memoryIssueQueueDepth - 2).U)
        dut.io.candidateValid.expect(true.B)
        dut.io.lsuValid.expect(false.B)
        dut.io.matrixValid.expect(false.B)
        dut.clock.step()
        for (_ <- 0 until 4) {
          dut.io.candidateValid.expect(false.B)
          dut.io.lsuValid.expect(false.B)
          dut.io.matrixValid.expect(false.B)
          dut.clock.step()
        }
        dut.io.capacity.expect((dut.p.memoryIssueQueueDepth - 2).U)
      }
    }
  }
}
