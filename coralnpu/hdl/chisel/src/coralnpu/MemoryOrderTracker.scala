package coralnpu

import chisel3._
import chisel3.util._

object MemoryOrderTracker {
  // 地址范围使用本地内存映射的地址位宽，避免使用完整 32 位地址比较器。
  val AddressBits = CoralMemoryMap.AddressBits
  // 右开终点允许等于地址空间大小，需比起点多保留一位。
  val EndBits = AddressBits + 1
}

/**
  * 一条提交给访存顺序检查器的操作摘要。
  *
  * Tracker 不保存完整 LSU 指令，只保存判断内存依赖所需的最小信息。
  */
class MemoryOrderRequest(p: Parameters) extends Bundle {
  // ROB 年龄用于判断当前记录是否比候选项更老。
  val robAge = new RobAge(p)
  // Store 会影响后续 Load；Load-Load 不需要顺序阻塞。
  val isStore = Bool()
  // ST_C/ST_CT stores are serialized by MatrixDmaStore after command acceptance.
  val isMatrixCStore = Bool()
  // false 表示本条指令没有实际的内存访问，例如 vl=0。
  val hasAccess = Bool()
  // Indexed 指令在整个执行期间保持未知地址，直到 complete 释放记录。
  val addressKnown = Bool()
  // 左闭右开字节范围 [rangeStart, rangeEnd)。
  val rangeStart = UInt(MemoryOrderTracker.AddressBits.W)
  val rangeEnd = UInt(MemoryOrderTracker.EndBits.W)
  // 可选的只读描述符 64B 行号，避免再保存字节范围起止地址。
  val secondaryValid = Bool()
  val secondaryLine = UInt((MemoryOrderTracker.AddressBits - 6).W)
}

// 队列提交候选项时说明它是否已经登记为 QUEUED。
class MemoryOrderCandidate(p: Parameters) extends Bundle {
  val request = new MemoryOrderRequest(p)
  val tracked = Bool()
}

/** Tracks scalar/vector/matrix memory operations and blocks conflicting younger ops. */
class MemoryOrderTrackerIO(p: Parameters, depth: Int, completionPorts: Int) extends Bundle {
  // 每周期最多处理一个候选项；issueReady 汇总寄存器依赖和执行端接收条件。
  val candidate = Input(Valid(new MemoryOrderCandidate(p)))
  val issueReady = Input(Bool())
  // 查询结果与登记结果均在当前周期返回。
  val conflict = Output(Bool())
  val issue = Output(Bool())
  val reserved = Output(Bool())
  // 访存执行完成，释放对应 Tracker 记录。
  val complete = Flipped(Vec(completionPorts, Valid(new RobAge(p))))
}

/**
  * Tracks queued reservations and issued memory operations until completion.
  * Ranges are half-open byte intervals in the compact local memory map.
  */
class MemoryOrderTracker(p: Parameters, depth: Int,
                         completionPorts: Int = 1) extends Module {
    require(depth > 0 && completionPorts > 0)

    val io = IO(new MemoryOrderTrackerIO(p, depth, completionPorts))

    // Tracker 是可关联查找表，不要求记录按照程序顺序存放。
    private val valid = RegInit(VecInit.fill(depth)(false.B))
    // 每个槽位的完整 ROB 年龄，支持回绕后的精确匹配。
    private val ages = Reg(Vec(depth, new RobAge(p)))
    // 已登记操作是否为 Store，登记后保持到完成。
    private val stores = Reg(Vec(depth, Bool()))
    // Marks C-store records already accepted by the serial MatrixDmaStore path.
    private val matrixCStores = Reg(Vec(depth, Bool()))
    // 以下字段组成内存依赖检查所需的地址摘要。
    private val hasAccess = Reg(Vec(depth, Bool()))
    private val addressKnown = Reg(Vec(depth, Bool()))
    private val rangeStarts = Reg(Vec(depth, UInt(MemoryOrderTracker.AddressBits.W)))
    private val rangeEnds = Reg(Vec(depth, UInt(MemoryOrderTracker.EndBits.W)))
    // true 表示操作已登记，但还没有真正送入 LSU 或 MatrixDma。
    private val queued = RegInit(VecInit.fill(depth)(false.B))

    private val completeMatches = VecInit((0 until depth).map { i =>
        valid(i) && io.complete.map(c =>
            c.valid && c.bits.asUInt === ages(i).asUInt).reduce(_ || _)
    })

    // Do not recycle a completing entry in the same cycle; this keeps completion
    // and allocation writes independent and gives the allocator a one-cycle boundary.
    // 完成当拍不复用槽位，避免同周期完成和分配之间产生写入优先级歧义。
    private val freeSlots = VecInit((0 until depth).map(i => !valid(i)))
    private val freeCount = PopCount(freeSlots)
    private val requiredSlots = Mux(io.candidate.bits.request.secondaryValid, 2.U, 1.U)
    private val hasEnoughSlots = freeCount >= requiredSlots
    private val allocIndex = PriorityEncoder(freeSlots.asUInt)
    private val secondFreeSlots = VecInit((0 until depth).map(i =>
      freeSlots(i) && i.U =/= allocIndex))
    private val secondAllocIndex = PriorityEncoder(secondFreeSlots.asUInt)

    private val descriptorStart = Cat(io.candidate.bits.request.secondaryLine, 0.U(6.W))
    private val descriptorEnd = descriptorStart +& 64.U

    private val conflicts = (0 until depth).map { i =>
        // 严格的年龄比较会自然排除重查项自身，无需额外的槽位标识。
        val older = valid(i) && !completeMatches(i) &&
        RobAge.olderThan(ages(i), io.candidate.bits.request.robAge)
        val candidate = io.candidate.bits.request
        val primaryOverlap = candidate.hasAccess && hasAccess(i) &&
            (!candidate.addressKnown || !addressKnown(i) ||
                (rangeStarts(i) < candidate.rangeEnd &&
                    candidate.rangeStart < rangeEnds(i)))
        val candidateSecondaryOverlap = candidate.secondaryValid && hasAccess(i) &&
            (!addressKnown(i) ||
                (rangeStarts(i) < descriptorEnd && descriptorStart < rangeEnds(i)))
        // Once an older C store is accepted by MatrixDmaStore, its FIFO keeps
        // it ahead of younger C stores and the engine executes them serially.
        // Do not let its conservative strided envelope serialize that pair.
        // Stored descriptors already occupy ordinary range slots. Compare each
        // slot against the candidate's data range and optional read-only line.
        val dataDataConflict = primaryOverlap &&
            (stores(i) || candidate.isStore) &&
            !(candidate.isMatrixCStore && matrixCStores(i) && !queued(i))
        val olderDataCandidateSecondaryConflict = candidateSecondaryOverlap && stores(i)
        older && (dataDataConflict || olderDataCandidateSecondaryConflict)
    }.reduce(_ || _)

    io.conflict := conflicts
    private val issue = io.candidate.valid && !conflicts && io.issueReady &&
        (io.candidate.bits.tracked || hasEnoughSlots)
    private val reserve = io.candidate.valid && !io.candidate.bits.tracked && hasEnoughSlots &&
        (conflicts || !io.issueReady)
    private val allocate = (issue && !io.candidate.bits.tracked) || reserve
    private val promote = issue && io.candidate.bits.tracked
    io.issue := issue
    io.reserved := reserve

    private val promoteMatches = VecInit((0 until depth).map { i =>
        valid(i) && promote &&
        (io.candidate.bits.request.robAge.asUInt === ages(i).asUInt)
    })

  for (i <- 0 until depth) {
    // TMA 的两个范围在同一个时钟沿写入两个不同的空槽。
    val allocPrimary = allocate && allocIndex === i.U
    val allocSecondary = allocate && io.candidate.bits.request.secondaryValid &&
      secondAllocIndex === i.U
    val allocMatches = allocPrimary || allocSecondary
    when(allocMatches) {
      valid(i) := true.B
      ages(i) := io.candidate.bits.request.robAge
      stores(i) := Mux(allocPrimary, io.candidate.bits.request.isStore, false.B)
      matrixCStores(i) := allocPrimary && io.candidate.bits.request.isMatrixCStore
    }.elsewhen(completeMatches(i)) {
      // 完成记录只清除 valid；槽位的旧数据无需额外清零。
      valid(i) := false.B
    }

    when(allocMatches) {
      addressKnown(i) := Mux(allocPrimary,
        io.candidate.bits.request.addressKnown, true.B)
      hasAccess(i) := Mux(allocPrimary,
        io.candidate.bits.request.hasAccess, true.B)
      rangeStarts(i) := Mux(allocPrimary,
        io.candidate.bits.request.rangeStart, descriptorStart)
      rangeEnds(i) := Mux(allocPrimary,
        io.candidate.bits.request.rangeEnd, descriptorEnd)
    }

    when(allocMatches) {
      queued(i) := reserve
    }.elsewhen(completeMatches(i) || promoteMatches(i)) {
      // 发射或完成后，记录不再属于 QUEUED 状态。
      queued(i) := false.B
    }

    when(promoteMatches(i) && !completeMatches(i)) {
      assert(queued(i))
    }
  }

  when(allocate) {
    assert(hasEnoughSlots)
    when(io.candidate.bits.request.hasAccess && io.candidate.bits.request.addressKnown) {
      assert(io.candidate.bits.request.rangeStart < io.candidate.bits.request.rangeEnd)
      assert(io.candidate.bits.request.rangeEnd <=
        (BigInt(1) << MemoryOrderTracker.AddressBits).U)
    }
  }

  when(promote) {
    // Each range slot for the queued command must be promoted together.
    assert(PopCount(promoteMatches) === requiredSlots)
    assert((0 until depth).map(i => !promoteMatches(i) || queued(i)).reduce(_ && _))
  }

}
