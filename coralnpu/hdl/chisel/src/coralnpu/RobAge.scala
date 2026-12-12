package coralnpu

import chisel3._
import chisel3.util._

// 年龄是循环的逻辑指令编号，position 在编号回绕时翻转。
// 旧 ROB 的逻辑位置等于物理槽位；CROB 需通过 LROB 的 SID 映射到 PROB。
class RobAge(p: Parameters) extends Bundle {
  require(p.lrobInstructionCapacity > 0)
  val position = Bool()
  val index = UInt(p.robAgeIndexWidth.W)
}

object RobAge {
  // offset 最多为一个逻辑窗口；一次推进最多回绕一圈。
  def advance(age: RobAge, offset: UInt, p: Parameters): RobAge = {
    val capacity = p.lrobInstructionCapacity
    val result = Wire(new RobAge(p))
    val sum = age.index +& offset
    val indexWidth = p.robAgeIndexWidth
    val wrapped = sum >= capacity.U
    if (isPow2(capacity)) {
      result.index := sum(indexWidth - 1, 0)
    } else {
      result.index := Mux(wrapped, sum - capacity.U, sum)(indexWidth - 1, 0)
    }
    result.position := age.position ^ wrapped
    result
  }

  def olderThan(a: RobAge, b: RobAge): Bool =
    Mux(a.position === b.position, a.index < b.index, a.index > b.index)

  private def requireCrobLayout(p: Parameters): Unit = {
    require(p.probSegmentCount > 1 && isPow2(p.probSegmentCount))
    require(p.probSegmentSize > 1 && isPow2(p.probSegmentSize))
    require(p.lrobSize > p.probSegmentCount)
  }

  // LROB index 是逻辑年龄除以每段指令数；LROB 深度可以不是 2 的幂。
  def lrobIndex(age: RobAge, p: Parameters): UInt = {
    requireCrobLayout(p)
    age.index(p.robAgeIndexWidth - 1, p.probOffsetWidth)
  }

  def probOffset(age: RobAge, p: Parameters): UInt = {
    requireCrobLayout(p)
    age.index(p.probOffsetWidth - 1, 0)
  }

  // SID 来自 LROB 映射；物理段复用不会改变传给执行单元的逻辑年龄。
  def probIndex(sid: UInt, age: RobAge, p: Parameters): UInt = {
    requireCrobLayout(p)
    require(sid.getWidth == p.probSidWidth)
    Cat(sid, probOffset(age, p))
  }

  // 仅对有效 LROB 项使用；跨越编号 0 的项属于下一轮，无需逐项保存 position。
  def lrobPosition(lrobIndex: UInt, lrobHead: UInt, lrobHeadPosition: Bool): Bool =
    lrobHeadPosition ^ (lrobIndex < lrobHead)
}
