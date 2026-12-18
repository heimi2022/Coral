package coralnpu

import chisel3._
import chisel3.util._
import chisel3.simulator.scalatest.ChiselSim
import org.scalatest.freespec.AnyFreeSpec

class RetirementBufferSpec extends AnyFreeSpec with ChiselSim {
  class Tester extends Module {
    val p = new Parameters
    p.enableMatrix = true

    val io = IO(new Bundle {
      val enqueueCount = Input(UInt(log2Ceil(p.instructionLanes + 1).W))
      val pcs = Input(Vec(p.instructionLanes, UInt(32.W)))
      val stores = Input(Bool())
      val jumpFirst = Input(Bool())
      val jumpTarget = Input(UInt(32.W))
      val pcQuery = Input(Valid(UInt((p.robAgeIndexWidth + 1).W)))
      val pcResponse = Output(Valid(UInt(32.W)))
      val fault = Input(Valid(new FaultManagerOutput))
      val memoryFaultAge = Input(Valid(UInt((p.robAgeIndexWidth + 1).W)))
      val storeComplete = Input(Valid(UInt((p.robAgeIndexWidth + 1).W)))
      val done = Input(Vec(2, Valid(UInt((p.robAgeIndexWidth + 1).W))))
      val retired = Output(Vec(p.retirementLanes, Valid(UInt(32.W))))
      val retiredTraps = Output(Vec(p.retirementLanes, Bool()))
      val retiredCount = Output(UInt(log2Ceil(p.retirementBufferSize + 1).W))
      val empty = Output(Bool())
      val allocAge = Output(Vec(p.instructionLanes, new RobAge(p)))
      val nSpace = Output(UInt(log2Ceil(p.lrobInstructionCapacity + 1).W))
      val compressed = Output(Vec(p.retirementLanes, Bool()))
      val nRetired = Output(UInt(log2Ceil(p.retirementBufferSize + 1).W))
    })

    val rob = Module(new RetirementBuffer(p))
    rob.io.tmaInstr := VecInit.fill(p.instructionLanes)(false.B)
    rob.io.tmaComplete := 0.U.asTypeOf(rob.io.tmaComplete)
    rob.io.pcQuery.valid := io.pcQuery.valid
    rob.io.pcQuery.bits := io.pcQuery.bits.asTypeOf(new RobAge(p))
    io.pcResponse := rob.io.pcResponse
    rob.io.storeComplete.valid := io.storeComplete.valid
    rob.io.storeComplete.bits := io.storeComplete.bits.asTypeOf(new RobAge(p))
    io.allocAge := rob.io.allocAge
    rob.io.fault := io.fault
    rob.io.memoryFaultAge.valid := io.memoryFaultAge.valid
    rob.io.memoryFaultAge.bits := io.memoryFaultAge.bits.asTypeOf(new RobAge(p))
    for (port <- 0 until 2) {
      rob.io.matrixComplete.get(port).valid := io.done(port).valid
      rob.io.matrixComplete.get(port).bits := io.done(port).bits.asTypeOf(new RobAge(p))
    }
    for (port <- rob.io.writeDataScalar) {
      port := 0.U.asTypeOf(port)
    }
    for (i <- 0 until p.instructionLanes) {
      val isJump = if (i == 0) io.jumpFirst else false.B
      rob.io.inst(i).valid := i.U < io.enqueueCount
      rob.io.inst(i).ready := true.B
      rob.io.inst(i).bits := 0.U.asTypeOf(rob.io.inst(i).bits)
      rob.io.inst(i).bits.addr := io.pcs(i)
      rob.io.inst(i).bits.inst := Mux(isJump, "h0000006f".U,
          Mux(io.stores, "h00002023".U, "h0000002b".U))
      rob.io.targets(i) := Mux(isJump, io.jumpTarget, io.pcs(i) + 4.U)
      rob.io.jalrTargets(i) := 0.U
      rob.io.jump(i) := isJump
      rob.io.branch(i) := false.B
      rob.io.matrixInstr.get(i) := !io.stores && !isJump
      rob.io.writeAddrScalar(i) := 0.U.asTypeOf(rob.io.writeAddrScalar(i))
    }
    // 验证端保存派发 PC，硬件 LROB 不为逐条退休追踪保留影子副本。
    val dispatchPcs = Reg(Vec(p.lrobInstructionCapacity, UInt(32.W)))
    for (lane <- 0 until p.instructionLanes) {
      when(rob.io.inst(lane).fire) {
        dispatchPcs(rob.io.allocAge(lane).index) := io.pcs(lane)
      }
    }
    for (i <- 0 until p.retirementLanes) {
      io.retired(i).valid := rob.io.debug.inst(i).valid
      io.retired(i).bits := Mux(rob.io.debug.inst(i).bits.compressed,
        dispatchPcs(rob.io.debug.inst(i).bits.age.index), rob.io.debug.inst(i).bits.pc)
      io.retiredTraps(i) := rob.io.debug.inst(i).bits.trap
      io.compressed(i) := rob.io.debug.inst(i).valid && rob.io.debug.inst(i).bits.compressed
    }
    io.retiredCount := PopCount(rob.io.debug.inst.map(_.valid))
    io.empty := rob.io.empty
    io.nSpace := rob.io.nSpace
    io.nRetired := rob.io.nRetired
  }

  private def enqueue(dut: Tester, pcs: Seq[Int], stores: Boolean = false,
                      jumpTarget: Option[Int] = None): Unit = {
    dut.io.stores.poke(stores.B)
    dut.io.jumpTarget.poke(jumpTarget.getOrElse(0).U)
    dut.io.fault.valid.poke(false.B)
    dut.io.fault.bits.mepc.poke(0.U)
    dut.io.fault.bits.mtval.poke(0.U)
    dut.io.fault.bits.mcause.poke(0.U)
    dut.io.fault.bits.decode.poke(false.B)
    dut.io.memoryFaultAge.valid.poke(false.B)
    dut.io.memoryFaultAge.bits.poke(0.U)
    dut.io.storeComplete.valid.poke(false.B)
    dut.io.storeComplete.bits.poke(0.U)
    dut.io.pcQuery.valid.poke(false.B)
    dut.io.pcQuery.bits.poke(0.U)
    for (port <- dut.io.done) {
      port.valid.poke(false.B)
      port.bits.poke(0.U)
    }
    var offset = 0
    while (offset < pcs.size) {
      val ageOffset = dut.io.allocAge(0).index.peek().litValue.toInt % dut.p.probSegmentSize
      val count = math.min(pcs.size - offset,
        math.min(dut.p.instructionLanes, dut.p.probSegmentSize - ageOffset))
      dut.io.jumpFirst.poke((offset == 0 && jumpTarget.isDefined).B)
      dut.io.enqueueCount.poke(count.U)
      for (i <- 0 until dut.p.instructionLanes) {
        dut.io.pcs(i).poke(pcs.lift(offset + i).getOrElse(0).U)
      }
      dut.clock.step()
      offset += count
    }
    dut.io.enqueueCount.poke(0.U)
  }

  private def expectRetired(dut: Tester, pcs: Seq[Int]): Unit = {
    dut.io.retiredCount.expect(pcs.size.U)
    for (i <- 0 until dut.p.retirementLanes) {
      dut.io.retired(i).valid.expect((i < pcs.size).B)
      if (i < pcs.size) {
        dut.io.retired(i).bits.expect(pcs(i).U)
      }
    }
  }

  private def packAge(absoluteAge: Int, p: Parameters): BigInt = {
    val phase = (absoluteAge / p.lrobInstructionCapacity) % 2
    val index = absoluteAge % p.lrobInstructionCapacity
    (BigInt(phase) << p.robAgeIndexWidth) | BigInt(index)
  }

  "retire a full physical ROB in configured retirement windows" in {
      simulate(new Tester) { dut =>
        val pcs = (0 until dut.p.retirementBufferSize).map(i => 0x100 + 4 * i)
        // 未完成的队首 Store 挡住年轻项，使整个物理 ROB 填满并完成写指针回绕。
        enqueue(dut, pcs.take(1), stores = true)
        for (batch <- pcs.drop(1).grouped(dut.p.instructionLanes)) {
          enqueue(dut, batch)
        }
        for (batch <- pcs.drop(1).grouped(2)) {
          for (port <- 0 until 2) {
            dut.io.done(port).valid.poke((port < batch.size).B)
            dut.io.done(port).bits.poke(batch.lift(port).map(pc => (pc - 0x100) / 4).getOrElse(0).U)
          }
          expectRetired(dut, Seq.empty)
          dut.clock.step()
        }
        for (port <- dut.io.done) port.valid.poke(false.B)
        dut.io.storeComplete.valid.poke(true.B)
        dut.io.storeComplete.bits.poke(0.U)
        dut.clock.step()
        dut.io.storeComplete.valid.poke(false.B)

        for (batch <- pcs.grouped(dut.p.retirementLanes)) {
          expectRetired(dut, batch)
          dut.clock.step()
        }
        dut.io.empty.expect(true.B)
      }
  }

  "compress completed segments to fill LROB while an older store blocks retirement" in {
    simulate(new Tester) { dut =>
      val capacity = dut.p.lrobInstructionCapacity
      val segmentSize = dut.p.probSegmentSize
      for (round <- 0 until 2) {
        val ageBase = round * capacity
        val pcBase = 0x1000 + round * 0x1000
        val pcs = (0 until capacity).map(i => pcBase + i * 4)
        enqueue(dut, pcs.take(1), stores = true)
        enqueue(dut, pcs.slice(1, segmentSize))

        def complete(indices: Seq[Int]): Unit = {
          for (batch <- indices.grouped(2)) {
            for (port <- 0 until 2) {
              dut.io.done(port).valid.poke((port < batch.size).B)
              dut.io.done(port).bits.poke(
                packAge(ageBase + batch.lift(port).getOrElse(0), dut.p).U)
            }
            expectRetired(dut, Seq.empty)
            dut.clock.step()
          }
          for (port <- dut.io.done) port.valid.poke(false.B)
        }

        complete(1 until segmentSize)
        for (start <- segmentSize until capacity by segmentSize) {
          dut.io.nSpace.expect(segmentSize.U)
          enqueue(dut, pcs.slice(start, start + segmentSize))
          complete(start until start + segmentSize)
          dut.clock.step()
          // 已压缩项不能再通过过时 SID 查询到后来复用该物理段的指令。
          dut.io.pcQuery.valid.poke(true.B)
          dut.io.pcQuery.bits.poke(packAge(ageBase + start, dut.p).U)
          dut.io.pcResponse.valid.expect(false.B)
          dut.io.pcQuery.valid.poke(false.B)
        }
        dut.io.nSpace.expect(0.U)
        dut.io.empty.expect(false.B)
        // 对已压缩段的重复完成通知不得命中新占用该 SID 的队首段。
        dut.io.done(0).valid.poke(true.B)
        dut.io.done(0).bits.poke(packAge(ageBase + segmentSize, dut.p).U)
        expectRetired(dut, Seq.empty)
        dut.clock.step()
        dut.io.done(0).valid.poke(false.B)
        dut.io.storeComplete.valid.poke(true.B)
        dut.io.storeComplete.bits.poke(packAge(ageBase, dut.p).U)
        dut.clock.step()
        dut.io.storeComplete.valid.poke(false.B)
        for ((batch, batchIndex) <- pcs.grouped(dut.p.retirementLanes).zipWithIndex) {
          expectRetired(dut, batch)
          for (lane <- batch.indices) {
            dut.io.compressed(lane).expect((batchIndex != 0 || lane >= segmentSize).B)
          }
          dut.clock.step()
          dut.io.nRetired.expect(batch.size.U)
        }
        dut.io.empty.expect(true.B)
        dut.io.allocAge(0).index.expect(0.U)
        dut.io.allocAge(0).position.expect((round == 0).B)
      }
    }
  }

  "complete repeated PCs by physical ROB index across wrap while enqueueing and retiring together" in {
    simulate(new Tester) { dut =>
      val firstAge = dut.p.retirementBufferSize - 1
      for (age <- 0 until dut.p.retirementBufferSize - 1) {
        enqueue(dut, Seq(0x80))
        dut.io.done(0).valid.poke(true.B)
        dut.io.done(0).bits.poke(age.U)
        dut.clock.step()
      }
      // 相同 PC 的动态指令以逻辑年龄区分，年龄不再等同于 PROB 物理下标。
      enqueue(dut, Seq(0x100, 0x100, 0x104))
      dut.io.done(0).valid.poke(true.B)
      dut.io.done(0).bits.poke(firstAge.U)
      dut.io.done(1).valid.poke(true.B)
      dut.io.done(1).bits.poke((firstAge + 2).U)
      dut.io.enqueueCount.poke(1.U)
      dut.io.pcs(0).poke(0x108.U)
      expectRetired(dut, Seq(0x100))
      dut.clock.step()
      dut.io.enqueueCount.poke(0.U)
      for (port <- dut.io.done) port.valid.poke(false.B)
      expectRetired(dut, Seq.empty)

      dut.io.done(0).valid.poke(true.B)
      dut.io.done(0).bits.poke((firstAge + 1).U)
      dut.io.done(1).valid.poke(true.B)
      dut.io.done(1).bits.poke((firstAge + 3).U)
      expectRetired(dut, Seq(0x100, 0x104, 0x108))
      dut.clock.step()
      dut.io.empty.expect(true.B)
    }
  }

  "retire compressed segments atomically when the retirement window begins mid-segment" in {
    simulate(new Tester) { dut =>
      val segmentSize = dut.p.probSegmentSize
      val headAge = segmentSize - 1
      val pcs = (0 until 6 * segmentSize).map(i => 0x2000 + i * 4)
      for (age <- 0 until headAge) {
        enqueue(dut, Seq(pcs(age)))
        dut.io.done(0).valid.poke(true.B)
        dut.io.done(0).bits.poke(age.U)
        dut.clock.step()
      }
      enqueue(dut, Seq(pcs(headAge)), stores = true)
      enqueue(dut, pcs.drop(segmentSize))
      for (batch <- (segmentSize until pcs.size).grouped(2)) {
        for (port <- 0 until 2) {
          dut.io.done(port).valid.poke(true.B)
          dut.io.done(port).bits.poke(batch(port).U)
        }
        dut.clock.step()
      }
      for (port <- dut.io.done) port.valid.poke(false.B)
      dut.clock.step()
      dut.io.storeComplete.valid.poke(true.B)
      dut.io.storeComplete.bits.poke(headAge.U)
      dut.clock.step()
      dut.io.storeComplete.valid.poke(false.B)
      // 首拍先退休队首 Store，余下窗口只能容纳完整的压缩段。
      val firstWindowEnd = segmentSize + (dut.p.retirementWidth - 1) / segmentSize * segmentSize
      val alignedWindowSize = dut.p.retirementWidth / segmentSize * segmentSize
      val batches = Iterator.single(pcs.slice(headAge, firstWindowEnd)) ++
        pcs.drop(firstWindowEnd).grouped(alignedWindowSize)
      for ((batch, cycle) <- batches.zipWithIndex) {
        expectRetired(dut, batch)
        for (lane <- batch.indices) {
          dut.io.compressed(lane).expect((cycle != 0 || lane != 0).B)
          dut.io.retiredTraps(lane).expect(false.B)
        }
        dut.clock.step()
        dut.io.nRetired.expect(batch.size.U)
      }
      dut.io.empty.expect(true.B)
    }
  }

  "flush compressed younger segments on an older indexed memory fault" in {
    simulate(new Tester) { dut =>
      val pcs = (0 until 24).map(i => 0x3000 + i * 4)
      enqueue(dut, pcs.take(1), stores = true)
      enqueue(dut, pcs.drop(1))
      for (batch <- (1 until 24).grouped(2)) {
        for (port <- 0 until 2) {
          dut.io.done(port).valid.poke((port < batch.size).B)
          dut.io.done(port).bits.poke(batch.lift(port).getOrElse(0).U)
        }
        dut.clock.step()
      }
      for (port <- dut.io.done) port.valid.poke(false.B)
      dut.clock.step()
      dut.io.pcQuery.valid.poke(true.B)
      dut.io.pcQuery.bits.poke(8.U)
      dut.io.pcResponse.valid.expect(false.B)
      dut.io.pcQuery.bits.poke(0.U)
      dut.io.pcResponse.valid.expect(true.B)
      dut.io.pcResponse.bits.expect(pcs.head.U)
      dut.io.fault.valid.poke(true.B)
      dut.io.fault.bits.mepc.poke(pcs.head.U)
      dut.io.fault.bits.mcause.poke(7.U)
      dut.io.memoryFaultAge.valid.poke(true.B)
      dut.io.memoryFaultAge.bits.poke(0.U)
      expectRetired(dut, pcs.take(1))
      dut.io.retiredTraps(0).expect(true.B)
      dut.clock.step()
      dut.io.empty.expect(true.B)
      dut.io.nSpace.expect(dut.p.probSegmentSize.U)
      enqueue(dut, Seq(0x4000))
      dut.io.done(0).valid.poke(true.B)
      dut.io.done(0).bits.poke(0.U)
      expectRetired(dut, Seq(0x4000))
      dut.clock.step()
      dut.io.empty.expect(true.B)
    }
  }

  "retire a control-flow instruction when its next-segment successor dispatches" in {
    simulate(new Tester) { dut =>
      for (age <- 0 until dut.p.retirementBufferSize - 1) {
        enqueue(dut, Seq(0x80))
        dut.io.done(0).valid.poke(true.B)
        dut.io.done(0).bits.poke(age.U)
        dut.clock.step()
        dut.io.empty.expect(true.B)
      }
      enqueue(dut, Seq(0x100), jumpTarget = Some(0x200))
      val targetAge = dut.io.allocAge(0).index.peek().litValue
      // Segment-boundary backpressure dispatches the successor in the next cycle.
      // The jump can retire as soon as that successor is presented and validated.
      dut.io.enqueueCount.poke(1.U)
      dut.io.pcs(0).poke(0x200.U)
      dut.io.jumpFirst.poke(false.B)
      dut.io.pcQuery.valid.poke(true.B)
      dut.io.pcQuery.bits.poke(targetAge.U)
      dut.io.pcResponse.valid.expect(false.B)
      expectRetired(dut, Seq(0x100))
      dut.io.retiredTraps(0).expect(false.B)
      dut.clock.step()
      dut.io.enqueueCount.poke(0.U)
      dut.io.pcQuery.valid.poke(true.B)
      dut.io.pcQuery.bits.poke(targetAge.U)
      dut.io.pcResponse.valid.expect(true.B)
      dut.io.pcResponse.bits.expect(0x200.U)
      dut.io.pcQuery.valid.poke(false.B)
      dut.io.done(0).valid.poke(true.B)
      dut.io.done(0).bits.poke(targetAge.U)
      expectRetired(dut, Seq(0x200))
      dut.io.retiredTraps(0).expect(false.B)
      dut.clock.step()
      dut.io.empty.expect(true.B)
    }
  }

  "wait for a real successor when a full ROB ends in a jump" in {
    simulate(new Tester) { dut =>
      val pcs = (0 until dut.p.retirementBufferSize).map(i => 0x100 + 4 * i)
      enqueue(dut, pcs.take(1), stores = true)
      for (batch <- pcs.slice(1, pcs.size - 1).grouped(dut.p.instructionLanes)) {
        enqueue(dut, batch)
      }
      enqueue(dut, pcs.takeRight(1), jumpTarget = Some(0x500))
      for (batch <- pcs.slice(1, pcs.size - 1).grouped(2)) {
        for (port <- 0 until 2) {
          dut.io.done(port).valid.poke((port < batch.size).B)
          dut.io.done(port).bits.poke(batch.lift(port).map(pc => (pc - 0x100) / 4).getOrElse(0).U)
        }
        dut.clock.step()
      }
      for (port <- dut.io.done) port.valid.poke(false.B)
      dut.io.storeComplete.valid.poke(true.B)
      dut.io.storeComplete.bits.poke(0.U)
      dut.clock.step()
      dut.io.storeComplete.valid.poke(false.B)

      // 满队列的队尾不能把逻辑队首当成自己的后继。
      for (batch <- pcs.dropRight(1).grouped(dut.p.retirementLanes)) {
        expectRetired(dut, batch)
        dut.clock.step()
      }
      dut.io.empty.expect(false.B)
      expectRetired(dut, Seq.empty)

      dut.io.jumpFirst.poke(false.B)
      dut.io.enqueueCount.poke(1.U)
      dut.io.pcs(0).poke(0x500.U)
      expectRetired(dut, pcs.takeRight(1))
      dut.io.retiredTraps(0).expect(false.B)
      dut.clock.step()
      dut.io.enqueueCount.poke(0.U)
      dut.io.done(0).valid.poke(true.B)
      dut.io.done(0).bits.poke(dut.p.retirementBufferSize.U)
      expectRetired(dut, Seq(0x500))
      dut.clock.step()
      dut.io.empty.expect(true.B)
    }
  }

  "flush when the last retirement lane contains a fault" in {
    simulate(new Tester) { dut =>
      val pcs = (0 to dut.p.retirementLanes).map(i => 0x100 + 4 * i)
      enqueue(dut, pcs.take(1), stores = true)
      for (batch <- pcs.slice(1, dut.p.retirementLanes - 1).grouped(dut.p.instructionLanes)) {
        enqueue(dut, batch)
      }
      enqueue(dut, Seq(pcs(dut.p.retirementLanes - 1)), stores = true)
      enqueue(dut, pcs.drop(dut.p.retirementLanes))
      for (batch <- pcs.slice(1, dut.p.retirementLanes - 1).grouped(2)) {
        for (port <- 0 until 2) {
          dut.io.done(port).valid.poke((port < batch.size).B)
          dut.io.done(port).bits.poke(batch.lift(port).map(pc => (pc - 0x100) / 4).getOrElse(0).U)
        }
        dut.clock.step()
      }
      for (port <- dut.io.done) port.valid.poke(false.B)
      dut.io.fault.valid.poke(true.B)
      dut.io.fault.bits.mepc.poke(pcs(dut.p.retirementLanes - 1).U)
      dut.io.fault.bits.mcause.poke(7.U)
      dut.clock.step()
      dut.io.fault.valid.poke(false.B)
      dut.io.storeComplete.valid.poke(true.B)
      dut.io.storeComplete.bits.poke(0.U)
      dut.clock.step()
      dut.io.storeComplete.valid.poke(false.B)
      expectRetired(dut, pcs.take(dut.p.retirementLanes))
      dut.io.retiredTraps(dut.p.retirementLanes - 1).expect(true.B)
      dut.clock.step()
      // 更年轻的命令被 flush，逻辑年龄分配重新从初始值开始。
      dut.io.empty.expect(true.B)
      dut.io.allocAge(0).index.expect(0.U)
      dut.io.allocAge(0).position.expect(false.B)
      enqueue(dut, Seq(0x400))
      dut.io.done(0).valid.poke(true.B)
      dut.io.done(0).bits.poke(0.U)
      expectRetired(dut, Seq(0x400))
    }
  }

  "complete only the store identified by ROB index when PCs repeat" in {
    simulate(new Tester) { dut =>
      enqueue(dut, Seq(0x100, 0x100), stores = true)
      dut.io.storeComplete.valid.poke(true.B)
      dut.io.storeComplete.bits.poke(1.U)
      // Store 完成通知保留一级流水，年轻项完成后也不能越过未完成的队首。
      expectRetired(dut, Seq.empty)
      dut.clock.step()
      dut.io.storeComplete.valid.poke(false.B)
      expectRetired(dut, Seq.empty)
      dut.clock.step()
      expectRetired(dut, Seq.empty)

      dut.io.storeComplete.valid.poke(true.B)
      dut.io.storeComplete.bits.poke(0.U)
      dut.clock.step()
      dut.io.storeComplete.valid.poke(false.B)
      expectRetired(dut, Seq(0x100, 0x100))
      dut.clock.step()
      dut.io.empty.expect(true.B)
    }
  }

  "mark only the indexed memory fault when PCs repeat" in {
    simulate(new Tester) { dut =>
      enqueue(dut, Seq(0x100, 0x100), stores = true)

      // 两条动态访存指令 PC 相同，异常逻辑年龄指向第二条指令。
      dut.io.fault.valid.poke(true.B)
      dut.io.fault.bits.mepc.poke(0x100.U)
      dut.io.fault.bits.mcause.poke(7.U)
      dut.io.memoryFaultAge.valid.poke(true.B)
      dut.io.memoryFaultAge.bits.poke(1.U)
      expectRetired(dut, Seq.empty)
      dut.clock.step()

      dut.io.fault.valid.poke(false.B)
      dut.io.memoryFaultAge.valid.poke(false.B)
      dut.io.storeComplete.valid.poke(true.B)
      dut.io.storeComplete.bits.poke(0.U)
      dut.clock.step()

      dut.io.storeComplete.valid.poke(false.B)
      expectRetired(dut, Seq(0x100, 0x100))
      dut.io.retiredTraps(0).expect(false.B)
      dut.io.retiredTraps(1).expect(true.B)
      dut.clock.step()
      dut.io.empty.expect(true.B)
    }
  }

  "allocation ages follow the ROB pointer across wrap" in {
    simulate(new Tester) { dut =>
      for (age <- 0 until dut.p.lrobInstructionCapacity - 2) {
        enqueue(dut, Seq(0x100))
        dut.io.done(0).valid.poke(true.B)
        dut.io.done(0).bits.poke(age.U)
        dut.clock.step()
        dut.io.done(0).valid.poke(false.B)
      }
      for (i <- 0 until dut.p.instructionLanes) {
        val sum = dut.p.lrobInstructionCapacity - 2 + i
        dut.io.allocAge(i).index.expect((sum % dut.p.lrobInstructionCapacity).U)
        dut.io.allocAge(i).position.expect((sum >= dut.p.lrobInstructionCapacity).B)
      }
    }
  }

  "lookup the PC by logical age when PCs repeat" in {
    simulate(new Tester) { dut =>
      // 两条不同年龄的指令可以拥有相同 PC，查询必须分别映射到对应 PROB 项。
      enqueue(dut, Seq(0x100, 0x100))
      dut.io.pcQuery.valid.poke(true.B)
      dut.io.pcQuery.bits.poke(0.U)
      dut.io.pcResponse.valid.expect(true.B)
      dut.io.pcResponse.bits.expect(0x100.U)
      dut.io.pcQuery.bits.poke(1.U)
      dut.io.pcResponse.valid.expect(true.B)
      dut.io.pcResponse.bits.expect(0x100.U)

      // 未映射的逻辑年龄不应伪命中一个物理项。
      dut.io.pcQuery.bits.poke(2.U)
      dut.io.pcResponse.valid.expect(false.B)
    }
  }

  "lookup a reused physical slot by index" in {
    simulate(new Tester) { dut =>
      // 逐项完成并退休，使物理槽位发生回绕和复用。
      for (i <- 0 until dut.p.retirementBufferSize) {
        enqueue(dut, Seq(0x200 + i * 4), stores = true)
        dut.io.pcQuery.valid.poke(true.B)
        dut.io.pcQuery.bits.poke(i.U)
        dut.io.pcResponse.valid.expect(true.B)
        dut.io.pcResponse.bits.expect((0x200 + i * 4).U)
        dut.io.pcQuery.valid.poke(false.B)

        dut.io.storeComplete.valid.poke(true.B)
        dut.io.storeComplete.bits.poke((i % dut.p.retirementBufferSize).U)
        dut.clock.step()
        dut.io.storeComplete.valid.poke(false.B)
        dut.clock.step()
      }

      enqueue(dut, Seq(0x400), stores = true)
      // 新指令复用已释放的 PROB 段，查询仍使用新的逻辑年龄。
      dut.io.pcQuery.valid.poke(true.B)
      dut.io.pcQuery.bits.poke(dut.p.retirementBufferSize.U)
      dut.io.pcResponse.valid.expect(true.B)
      dut.io.pcResponse.bits.expect(0x400.U)
    }
  }

  for (reversePorts <- Seq(false, true)) {
    s"retain simultaneous completions with reversePorts=$reversePorts" in {
      simulate(new Tester) { dut =>
        enqueue(dut, Seq(0x100, 0x104))
        for (port <- 0 until 2) {
          dut.io.done(port).valid.poke(true.B)
          val entry = if (reversePorts) 1 - port else port
          dut.io.done(port).bits.poke(entry.U)
        }
        expectRetired(dut, Seq(0x100, 0x104))
        dut.clock.step()
        dut.io.empty.expect(true.B)
      }
    }
  }

  "complete only the specified index when matrix PCs repeat" in {
    simulate(new Tester) { dut =>
      enqueue(dut, Seq(0x100, 0x100, 0x104))
      dut.io.done(0).valid.poke(true.B)
      dut.io.done(0).bits.poke(0.U)
      dut.io.done(1).valid.poke(true.B)
      dut.io.done(1).bits.poke(2.U)
      expectRetired(dut, Seq(0x100))
      dut.clock.step()
      for (port <- dut.io.done) { port.valid.poke(false.B) }
      expectRetired(dut, Seq.empty)
      dut.clock.step()
      dut.io.empty.expect(false.B)
      dut.io.done(0).valid.poke(true.B)
      dut.io.done(0).bits.poke(1.U)
      expectRetired(dut, Seq(0x100, 0x104))
      dut.clock.step()
      dut.io.empty.expect(true.B)
    }
  }

  "remember a younger completion without retiring past an unfinished entry" in {
    simulate(new Tester) { dut =>
      enqueue(dut, Seq(0x100, 0x104))
      dut.io.done(1).valid.poke(true.B)
      dut.io.done(1).bits.poke(1.U)
      expectRetired(dut, Seq.empty)
      dut.clock.step()
      dut.io.done(1).valid.poke(false.B)
      dut.io.done(0).valid.poke(true.B)
      dut.io.done(0).bits.poke(0.U)
      expectRetired(dut, Seq(0x100, 0x104))
      dut.clock.step()
      dut.io.empty.expect(true.B)
    }
  }
}
