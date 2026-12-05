package coralnpu

import chisel3._
import chisel3.util._
import chisel3.simulator.scalatest.ChiselSim
import org.scalatest.freespec.AnyFreeSpec

class TmaCoreSpec extends AnyFreeSpec with ChiselSim {
  // Exercise the production SCore connections, including Decode, MIU and ROB.
  class Tester(verification: Boolean) extends Module {
    val p = new Parameters {
      override final val retirementBufferSize = 16
      override final val retirementLanes = 4
      override final val rvviTraceDepth = 4
    }
    p.enableFetchL0 = false
    p.fetchDataBits = 128
    p.lsuDataBits = 128
    p.enableVerification = verification
    val io = IO(new Bundle {
      val store = Input(Bool())
      val tma = new TmaCoreIO(p)
      val retiredTma = Output(Bool())
      val retiredFence = Output(Bool())
      val retiredTrap = Output(Bool())
      val halted = Output(Bool())
      val mepc = Output(UInt(32.W))
      val mcause = Output(UInt(32.W))
      val mtval = Output(UInt(32.W))
    })
    val core = Module(new SCore(p))
    io.tma <> core.io.tma
    core.io.csr.in.value := VecInit.fill(p.csrInCount)(0.U(32.W))
    core.io.csr.in.value(0) := 0x100.U
    core.io.irq := false.B
    core.io.dm.debug_req := false.B
    core.io.dm.resume_req := false.B
    core.io.dm.csr := 0.U.asTypeOf(core.io.dm.csr)
    core.io.dm.csr_rs1 := 0.U
    core.io.dm.scalar_rd.valid := false.B
    core.io.dm.scalar_rd.bits := 0.U.asTypeOf(core.io.dm.scalar_rd.bits)
    core.io.dm.scalar_rs.idx := 0.U
    core.io.dbus.ready := true.B
    core.io.dbus.rdata := 0.U
    core.io.ebus.dbus.ready := true.B
    core.io.ebus.dbus.rdata := 0.U
    core.io.ebus.fault := 0.U.asTypeOf(core.io.ebus.fault)
    core.io.iflush.ready := true.B
    core.io.dflush.ready := true.B

    val addresses = BigInt(0x10080 >> 6) | (BigInt(0x110040 >> 6) << 15)
    val shape = BigInt(8) | (BigInt(128) << 10) | (BigInt(4) << 20)
    def loadConstant(value: BigInt, reg: Int): Seq[BigInt] = Seq(
      (((value + 0x800) >> 12) << 12) | (reg << 7) | 0x37,
      ((value & 0xfff) << 20) | (reg << 15) | (reg << 7) | 0x13)
    val words = loadConstant(addresses, 5) ++ loadConstant(shape, 6) ++ Seq(
      BigInt((6 << 20) | (5 << 15) | 0x0b), // TMA at 0x110
      BigInt(0x00100393), // independent addi x7, x0, 1
      BigInt(0x0ff0000f), // fence at 0x118
      BigInt(0x08000073), // mpause at 0x11c
      BigInt(0x0000006f)) // stop speculative fetch with a self-jump
    val program = words.zipWithIndex.map { case (word, i) =>
      (0x100 + 4 * i).U -> (if (i == 4) (word.U(32.W) | (io.store.asUInt << 7))
        else word.U(32.W))
    } :+ (0.U -> 0x0000006f.U(32.W)) // trap handler at reset mtvec
    val fetchAddress = RegEnable(core.io.ibus.addr, core.io.ibus.valid && core.io.ibus.ready)
    core.io.ibus.ready := true.B
    core.io.ibus.fault := 0.U.asTypeOf(core.io.ibus.fault)
    core.io.ibus.rdata := Cat((0 until p.fetchInstrSlots).reverse.map { i =>
      MuxLookup(fetchAddress + (4 * i).U, 0x00000013.U(32.W))(program)
    })
    val retired = core.io.debug.rb.inst
    io.retiredTma := retired.map(x => x.valid && x.bits.pc === 0x110.U).reduce(_ || _)
    io.retiredFence := retired.map(x => x.valid && x.bits.pc === 0x118.U).reduce(_ || _)
    io.retiredTrap := retired.map(x => x.valid && x.bits.pc === 0x110.U && x.bits.trap).reduce(_ || _)
    io.halted := core.io.halted
    io.mepc := core.io.csr.out.value(1)
    io.mtval := core.io.csr.out.value(2)
    io.mcause := core.io.csr.out.value(3)
  }

  for (verification <- Seq(false, true); store <- Seq(false, true)) {
    s"Wait for TMA completion and fence with verification=$verification store=$store" in {
      simulate(new Tester(verification)) { dut =>
        dut.io.store.poke(store.B)
        dut.io.tma.command.ready.poke(false.B)
        dut.io.tma.completion.valid.poke(false.B)
        dut.io.tma.completion.bits.robAge.index.poke(0.U)
        dut.io.tma.completion.bits.robAge.position.poke(false.B)
        dut.io.tma.completion.bits.fault.poke(false.B)
        dut.clock.step(30)
        dut.io.retiredTma.expect(false.B)
        dut.io.retiredFence.expect(false.B)
        dut.io.halted.expect(false.B)
        dut.io.tma.command.ready.poke(true.B)
        var seen = false
        var index = BigInt(0)
        var position = false
        for (_ <- 0 until 30) {
          if (dut.io.tma.command.valid.peek().litToBoolean) {
            assert(!seen)
            seen = true
            index = dut.io.tma.command.bits.robAge.index.peek().litValue
            position = dut.io.tma.command.bits.robAge.position.peek().litToBoolean
            dut.io.tma.command.bits.ddrToDtcm.expect((!store).B)
            dut.io.tma.command.bits.dtcmLine.expect((0x10080 >> 6).U)
            dut.io.tma.command.bits.descriptorLine.expect((0x110040 >> 6).U)
            dut.io.tma.command.bits.rows.expect(128.U)
            dut.io.tma.command.bits.strideLines.expect(8.U)
            dut.io.tma.command.bits.rowBlocks.expect(4.U)
          }
          dut.io.retiredTma.expect(false.B)
          dut.io.retiredFence.expect(false.B)
          dut.io.halted.expect(false.B)
          dut.clock.step()
        }
        assert(seen)
        dut.io.tma.completion.bits.robAge.index.poke(index.U)
        dut.io.tma.completion.bits.robAge.position.poke(position.B)
        dut.io.tma.completion.valid.poke(true.B)
        dut.io.tma.completion.ready.expect(true.B)
        var tmaRetired = dut.io.retiredTma.peek().litToBoolean
        var fenceRetired = dut.io.retiredFence.peek().litToBoolean
        dut.clock.step()
        dut.io.tma.completion.valid.poke(false.B)
        for (_ <- 0 until 30) {
          tmaRetired ||= dut.io.retiredTma.peek().litToBoolean
          fenceRetired ||= dut.io.retiredFence.peek().litToBoolean
          dut.clock.step()
        }
        assert(tmaRetired && fenceRetired)
        dut.io.halted.expect(true.B)
      }
    }
  }

  for (store <- Seq(false, true)) {
    s"Report TMA access faults with the ROB PC and no fault address, store=$store" in {
      simulate(new Tester(verification = false)) { dut =>
        dut.io.store.poke(store.B)
        dut.io.tma.command.ready.poke(true.B)
        dut.io.tma.completion.valid.poke(false.B)
        dut.io.tma.completion.bits.fault.poke(false.B)
        dut.io.tma.completion.bits.robAge.index.poke(0.U)
        dut.io.tma.completion.bits.robAge.position.poke(false.B)
        var index = BigInt(0)
        var position = false
        var seen = false
        for (_ <- 0 until 40) {
          if (dut.io.tma.command.valid.peek().litToBoolean) {
            assert(!seen)
            seen = true
            index = dut.io.tma.command.bits.robAge.index.peek().litValue
            position = dut.io.tma.command.bits.robAge.position.peek().litToBoolean
          }
          dut.clock.step()
        }
        assert(seen)
        dut.io.tma.completion.bits.robAge.index.poke(index.U)
        dut.io.tma.completion.bits.robAge.position.poke(position.B)
        dut.io.tma.completion.bits.fault.poke(true.B)
        dut.io.tma.completion.valid.poke(true.B)
        dut.io.tma.completion.ready.expect(true.B)
        var trapRetired = dut.io.retiredTrap.peek().litToBoolean
        dut.clock.step()
        dut.io.tma.completion.valid.poke(false.B)
        for (_ <- 0 until 12) {
          trapRetired ||= dut.io.retiredTrap.peek().litToBoolean
          dut.clock.step()
        }
        assert(trapRetired)
        dut.io.mepc.expect(0x110.U)
        dut.io.mcause.expect((if (store) 7 else 5).U)
        dut.io.mtval.expect(0.U)
      }
    }
  }
}
