package coralnpu

import chisel3._
import chisel3.util._
import chisel3.simulator.scalatest.ChiselSim
import org.scalatest.freespec.AnyFreeSpec

class RobAgeSpec extends AnyFreeSpec with ChiselSim {
  class AgeTester(val p: Parameters) extends Module {
    val io = IO(new Bundle {
      val age = Input(new RobAge(p))
      val other = Input(new RobAge(p))
      val offset = Input(UInt(log2Ceil(p.lrobInstructionCapacity + 1).W))
      val advanced = Output(new RobAge(p))
      val older = Output(Bool())
      val otherOlder = Output(Bool())
    })
    io.advanced := RobAge.advance(io.age, io.offset, p)
    io.older := RobAge.olderThan(io.age, io.other)
    io.otherOlder := RobAge.olderThan(io.other, io.age)
  }

  class CrobTester extends Module {
    val p = new Parameters
    val io = IO(new Bundle {
      val age = Input(new RobAge(p))
      val sid = Input(UInt(p.probSidWidth.W))
      val lrobHead = Input(UInt(p.lrobIndexWidth.W))
      val lrobHeadPosition = Input(Bool())
      val lrobIndex = Output(UInt(p.lrobIndexWidth.W))
      val probOffset = Output(UInt(p.probOffsetWidth.W))
      val probIndex = Output(UInt(p.probIndexWidth.W))
      val lrobPosition = Output(Bool())
      val packedAge = Output(UInt((p.robAgeIndexWidth + 1).W))
    })
    io.lrobIndex := RobAge.lrobIndex(io.age, p)
    io.probOffset := RobAge.probOffset(io.age, p)
    io.probIndex := RobAge.probIndex(io.sid, io.age, p)
    io.lrobPosition := RobAge.lrobPosition(
      io.lrobIndex, io.lrobHead, io.lrobHeadPosition)
    io.packedAge := io.age.asUInt
  }

  private def pokeAge(port: RobAge, value: Int, capacity: Int): Unit = {
    port.index.poke((value % capacity).U)
    port.position.poke(((value / capacity) % 2 != 0).B)
  }

  "use separate PROB storage and LROB age capacities" in {
    val p = new Parameters
    assert(p.retirementBufferSize == 64)
    assert(p.lrobInstructionCapacity == 192 && p.robAgeIndexWidth == 8)
    assert(p.probSegmentCount == 16 && p.probSegmentSize == 4)
    assert(p.probSize == 64 && p.lrobSize == 48)
    assert(p.probSidWidth == 4 && p.probOffsetWidth == 2)
    assert(p.probIndexWidth == 6 && p.lrobIndexWidth == 6)
  }

  for (logicalSegments <- Seq(48, 64)) {
    val capacity = logicalSegments * 4
    s"advance ages and compare live instructions across wrap with capacity=$capacity" in {
      val p = new Parameters {
        override val lrobSize: Int = logicalSegments
      }
      simulate(new AgeTester(p)) { dut =>
        assert(dut.io.age.getWidth == p.robAgeIndexWidth + 1)
        dut.io.offset.poke(0.U)
        for (age <- 0 until 2 * capacity) {
          pokeAge(dut.io.age, age, capacity)
          // 距离小于一个窗口，两个年龄可同时有效；也覆盖同一年龄不比自己更老。
          for (distance <- Seq(0, 1, capacity / 2, capacity - 1).distinct) {
            pokeAge(dut.io.other, age + distance, capacity)
            dut.io.older.expect((distance != 0).B)
            dut.io.otherOlder.expect(false.B)
          }
          for (offset <- Seq(0, 1, 3, 4, 8, capacity).filter(_ <= capacity).distinct) {
            dut.io.offset.poke(offset.U)
            dut.io.advanced.index.expect(((age + offset) % capacity).U)
            dut.io.advanced.position.expect((((age + offset) / capacity) % 2 != 0).B)
          }
          if (age % 8 == 0) dut.clock.step()
        }
      }
    }
  }

  "map logical ages through SID and infer LROB positions without per-entry phase bits" in {
    simulate(new CrobTester) { dut =>
      val p = dut.p
      assert(dut.io.age.getWidth == 9)
      dut.io.lrobHead.poke(0.U)
      dut.io.lrobHeadPosition.poke(false.B)
      dut.io.sid.poke(0.U)
      for (age <- 0 until 2 * p.lrobInstructionCapacity) {
        pokeAge(dut.io.age, age, p.lrobInstructionCapacity)
        val packedAge = (((age / p.lrobInstructionCapacity) % 2) << p.robAgeIndexWidth) |
          (age % p.lrobInstructionCapacity)
        dut.io.packedAge.expect(packedAge.U)
        val logicalSegment = (age / p.probSegmentSize) % p.lrobSize
        val offset = age % p.probSegmentSize
        dut.io.lrobIndex.expect(logicalSegment.U)
        dut.io.probOffset.expect(offset.U)
        for (sid <- 0 until p.probSegmentCount) {
          dut.io.sid.poke(sid.U)
          dut.io.probIndex.expect((sid * p.probSegmentSize + offset).U)
          dut.io.lrobIndex.expect(logicalSegment.U)
        }
        // 定期推进仿真，避免长时间只做组合端口交互而积压驱动通信。
        if (age % 8 == 0) dut.clock.step()
      }
      // 假设窗口内各段有效，遍历队首位置及回绕轮次，包括满 LROB 的情况。
      for (head <- 0 until 2 * p.lrobSize) {
        dut.io.lrobHead.poke((head % p.lrobSize).U)
        dut.io.lrobHeadPosition.poke((head >= p.lrobSize).B)
        for (distance <- 0 until p.lrobSize) {
          val segment = head + distance
          pokeAge(dut.io.age, segment * p.probSegmentSize, p.lrobInstructionCapacity)
          dut.io.lrobPosition.expect(((segment / p.lrobSize) % 2 != 0).B)
          dut.io.age.position.expect(((segment / p.lrobSize) % 2 != 0).B)
        }
        dut.clock.step()
      }
    }
  }
}
