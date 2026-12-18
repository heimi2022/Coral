package coralnpu

import chisel3._
import chisel3.util._
import common._
import coralnpu.matrix.{MatrixMemOp, MatrixMemShape}

// 标量访存范围：按操作码确定 1/2/4B，统一使用左闭右开区间。
object ScalarMemoryOrderRange {
    def apply(uop: LsuUOp, p: Parameters): MemoryOrderRequest = {
        val request = Wire(new MemoryOrderRequest(p))
        val addressBits = MemoryOrderTracker.AddressBits
        val scalarBytes = MuxCase(1.U(3.W), Seq(
            uop.op.isOneOf(LsuOp.LH, LsuOp.LHU, LsuOp.SH) -> 2.U,
            uop.op.isOneOf(LsuOp.LW, LsuOp.SW, LsuOp.FLOAT) -> 4.U,
        ))
        // 软件约束保证有效访存包络不跨越 Tracker 的本地地址空间。
        val scalarStart = uop.addr(addressBits - 1, 0)
        val scalarEnd = scalarStart +& scalarBytes

        request.robAge := uop.robAge
        request.isStore := uop.store
        request.isMatrixCStore := false.B
        request.hasAccess := true.B
        request.addressKnown := scalarEnd <= (BigInt(1) << addressBits).U
        request.rangeStart := scalarStart
        request.rangeEnd := scalarEnd
        request.secondaryValid := false.B
        request.secondaryLine := 0.U
        request
    }
}

// RVV 整条指令的地址包络；Indexed 等无法提前确定地址的操作保守标为未知。
object VectorMemoryOrderRange {
    def apply(uop: LsuUOp, p: Parameters): MemoryOrderRequest = {
        val request = Wire(new MemoryOrderRequest(p))
        val addressBits = MemoryOrderTracker.AddressBits
        val isIndexed = LsuOp.isIndexedVector(uop.op)
        val isStrided = uop.op.isOneOf(LsuOp.VLOAD_STRIDED, LsuOp.VSTORE_STRIDED)
        val vl = uop.vl.getOrElse(0.U)
        // Indexed 的 sew 描述索引宽度；其它向量访存由 elemWidth 描述数据宽度。
        val widthCode = Mux(isIndexed, uop.sew.getOrElse(0.U),
                            uop.elemWidth.getOrElse(0.U))
        // 元素字节数仅为 1/2/4，用左移 0/1/2 位替代乘法。
        val elemShift = MuxLookup(widthCode, 0.U(2.W))(Seq(
            "b000".U -> 0.U(2.W),
            "b001".U -> 1.U(2.W),
            "b010".U -> 2.U(2.W),
            "b101".U -> 1.U(2.W),
            "b110".U -> 2.U(2.W),
        ))
        // nfields 按“字段数减一”编码，因此实际字段数需要加一。
        val fields = uop.nfields.getOrElse(0.U) +& 1.U  // 4
        val maskBytes = (vl +& 7.U) >> 3                // 6
        val unitSpanBytes = (vl << elemShift) * fields  // 15
        
        val stride = uop.data(12, 0)
        val fieldSpanBytes = fields << elemShift
        // 跨步终点扩大到下一组起点，省去乘法前的 vl-1 和乘法后的字段跨度加法。
        // 仅当非负 stride 可用 13 位表示且不小于字段组大小时，该包络才可信。
        val stridedRangeKnown = !uop.data(31, 13).orR && stride >= fieldSpanBytes
        val stridedSpanBytes = vl * stride
        val contiguousSpanBytes = Mux(uop.maskOperation.getOrElse(false.B), maskBytes,
            unitSpanBytes)
        val rangeOffset = Mux(isStrided, stridedSpanBytes.pad(addressBits),
            contiguousSpanBytes.pad(addressBits))
        val vectorStart = uop.addr(addressBits - 1, 0)
        // 保留进位检测本地地址空间溢出，不能把回绕后的终点作为可信范围。
        val vectorEndWithCarry = vectorStart +& rangeOffset

        val hasSemanticAccess = uop.wholeRegister.getOrElse(false.B) || vl =/= 0.U
        // Indexed、whole-register 及不满足跨步约束的操作按未知地址检查。
        val vectorRangeKnown = !isIndexed &&
            !uop.wholeRegister.getOrElse(false.B) &&
            (!isStrided || stridedRangeKnown) &&
            vectorEndWithCarry <= (BigInt(1) << addressBits).U

        request.robAge := uop.robAge
        request.isStore := uop.store
        request.isMatrixCStore := false.B
        request.hasAccess := hasSemanticAccess
        request.addressKnown := !hasSemanticAccess || vectorRangeKnown
        // 终点本身不属于访问范围；恰好到达地址空间上界时也不截断进位。
        request.rangeStart := vectorStart
        request.rangeEnd := Mux(hasSemanticAccess, vectorEndWithCarry, vectorStart)
        request.secondaryValid := false.B
        request.secondaryLine := 0.U
        request
    }
}

// Matrix ranges stop before the next row's start, retaining a conservative envelope.
object MatrixMemoryOrderRange {
    def apply(entry: MemoryIssueEntry, p: Parameters): MemoryOrderRequest = {
        val request = Wire(new MemoryOrderRequest(p))
        val addressBits = MemoryOrderTracker.AddressBits
        val shapeBits = (new MatrixMemShape).getWidth
        val shape = entry.payload(shapeBits - 1, 0).asTypeOf(new MatrixMemShape)
        // MatrixMemOp values fit in four bits; the shared op field is sized for LSU opcodes.
        val matrixOp = entry.op(3, 0).asTypeOf(MatrixMemOp())
        // The entry shape describes the C register as MxN. ST_CT writes the
        // transposed memory layout, so its memory row count is N.
        val rows = Mux(matrixOp === MatrixMemOp.ST_CT, shape.cols, shape.rows)
        val stride = entry.data(15, 0)            // 16 bits, unsigned
        val spanProduct = rows * stride          // 24 bits
        val span = spanProduct(MemoryOrderTracker.EndBits - 1, 0)
        // 保留进位；软件仍需保证 stride >= rowBytes。超界包络按未知范围检查。
        val rangeEndWithCarry = entry.addr +& span
        val rangeKnown = !spanProduct(spanProduct.getWidth - 1,
            MemoryOrderTracker.EndBits).orR && span =/= 0.U &&
            rangeEndWithCarry <= (BigInt(1) << addressBits).U

        request.robAge := entry.robAge
        request.isStore := entry.store
        request.isMatrixCStore := matrixOp.isOneOf(MatrixMemOp.ST_C, MatrixMemOp.ST_CT)
        request.hasAccess := true.B
        request.addressKnown := rangeKnown
        request.rangeStart := entry.addr
        request.rangeEnd := rangeEndWithCarry(MemoryOrderTracker.EndBits - 1, 0)
        request.secondaryValid := false.B
        request.secondaryLine := 0.U
        request
    }
}

// TMA touches a strided matrix-data envelope and one descriptor cache line.
object TmaMemoryOrderRange {
    def apply(entry: MemoryIssueEntry, p: Parameters): MemoryOrderRequest = {
        val request = Wire(new MemoryOrderRequest(p))
        val addressBits = MemoryOrderTracker.AddressBits

        val strideLines = entry.data(9, 0)
        val rows = entry.data(19, 10)
        val spanLines = rows * strideLines
        val spanBytes = Cat(spanLines, 0.U(6.W))
        // 保留完整加法结果检查溢出，已知范围的右开终点可等于地址空间大小。
        val dataEndWide = entry.addr +& spanBytes
        val dataEnd = dataEndWide(MemoryOrderTracker.EndBits - 1, 0)

        val descriptorLine = entry.payload(14, 0)

        request.robAge := entry.robAge
        request.isStore := entry.store
        request.isMatrixCStore := false.B
        request.hasAccess := true.B
        request.addressKnown := spanLines =/= 0.U &&
            dataEndWide <= (BigInt(1) << addressBits).U
        request.rangeStart := entry.addr
        request.rangeEnd := dataEnd
        request.secondaryValid := true.B
        request.secondaryLine := descriptorLine

        request
    }
}

/*
负责：
1. 暂存已经读取好操作数的标量/RVV/矩阵访存指令。
2. 保持指令进入队列时的年龄顺序。
3. 每周期从队首最多 8 条中选择一个候选项检查。
4. 在发射前询问 MemoryOrderTracker 是否存在更老的地址冲突。
5. 冲突时把指令暂时登记为 QUEUED。
6. 地址和寄存器依赖均通过、对应执行端能接收时，移除并交付命令。
*/
class MemoryIssueQueue(p: Parameters, depth: Int) extends Module {
    require(p.instructionLanes > 0 && p.instructionLanes <= depth)

    private val visibleDepth = math.min(8, depth)
    private val countBits = log2Ceil(depth + 1)
    private val entryIndexBits = math.max(1, log2Ceil(depth))

    val io = IO(new Bundle {
        // valid 只标记上游已经接受的命令；上游须根据 nSpace 限制入队数量。
        val enq = Input(Vec(p.instructionLanes, Valid(new MemoryIssueEntry(p))))
        val nSpace = Output(UInt(countBits.W))
        val pending = Output(Bool())
        val issue = Output(Valid(new MemoryIssueEntry(p)))
        // Uncommitted selection for register-dependency and execution readiness checks.
        val selection = Output(Valid(new MemoryIssueEntry(p)))
        val lsuOrderAllowed = Output(Bool())

        val candidate = Output(Valid(new MemoryOrderCandidate(p)))
        val trackerIssue = Input(Bool())
        val trackerReserved = Input(Bool())
        val recheckEvent = Input(Bool())
    })

    // 保留原 lane 顺序，将可能有空洞的有效命令压紧后写入 FIFO。
    private val alignedOps = Aligner(io.enq)
    private val enqCount = PopCount(alignedOps.map(_.valid))
    private val count = RegInit(0.U(countBits.W))
    // count 只统计有效项。每拍压紧上拍的空洞，本拍至多产生一个新空洞。
    private val holeValid = RegInit(false.B)
    private val holeIndex = RegInit(0.U(entryIndexBits.W))
    private val entries = Reg(Vec(depth, new MemoryIssueEntry(p)))
    // QUEUED 元数据覆盖整个可见窗口；跳过空洞后，登记项形成连续前缀。
    private val tracked = RegInit(VecInit.fill(visibleDepth)(false.B))
    // checked 表示对应 QUEUED 项在当前一轮重查中已经检查过。
    private val checked = RegInit(VecInit.fill(visibleDepth)(false.B))

    io.nSpace := depth.U - count
    io.pending := count =/= 0.U

    // 完成或执行端恢复接收时，逐项重查已登记但仍在队列中的命令。
    private val recheckPending = RegInit(false.B)

    private val span = count + holeValid.asUInt
    private val visibleValid = VecInit((0 until visibleDepth).map(i =>
        i.U < span && !(holeValid && holeIndex === i.U)))
    private val queuedUnchecked = VecInit((0 until visibleDepth).map(i =>
        visibleValid(i) && tracked(i) && !checked(i)))
    private val untrackedVisible = VecInit((0 until visibleDepth).map(i =>
        visibleValid(i) && !tracked(i)))
    private val hasQueuedUnchecked = queuedUnchecked.asUInt.orR
    private val hasUntrackedVisible = untrackedVisible.asUInt.orR
    // 有待重查 QUEUED 项时优先重查；否则检查最老的未登记可见项。
    private val chooseQueued = recheckPending && hasQueuedUnchecked
    private val candidateValid = chooseQueued || hasUntrackedVisible
    // 无待检查项时仍展示队首，供依赖方向/opcode 的执行端生成 ready。
    // 空优先编码器的默认索引可能指向无效项，导致错过 ready 上升后的重查。
    private val headIndex = if (visibleDepth > 1) {
        (holeValid && holeIndex === 0.U).asUInt
    } else 0.U
    private val candidateIndex = Mux(chooseQueued,
        PriorityEncoder(queuedUnchecked.asUInt),
        Mux(hasUntrackedVisible, PriorityEncoder(untrackedVisible.asUInt), headIndex))
    // 候选索引按可见窗口编码；访问完整队列时补足索引位宽。
    private val candidateEntryIndex = candidateIndex.pad(entryIndexBits)
    private val candidate = entries(candidateEntryIndex)
    private val candidateTracked = tracked(candidateIndex)
    private val candidateUop = MemoryIssueEntry.toLsu(candidate, p)
    private val scalarRequest = ScalarMemoryOrderRange(candidateUop, p)
    private val lsuRequest = if (p.enableRvv) {
        Mux(LsuOp.isVector(candidateUop.op),
            VectorMemoryOrderRange(candidateUop, p), scalarRequest)
    } else {
        scalarRequest
    }
    private val candidateRequest = if (p.enableMatrix) {
        val nonTmaRequest = Mux(candidate.isMatrix,
            MatrixMemoryOrderRange(candidate, p), lsuRequest)
        Mux(candidate.isTma, TmaMemoryOrderRange(candidate, p), nonTmaRequest)
    } else {
        Mux(candidate.isTma, TmaMemoryOrderRange(candidate, p), lsuRequest)
    }

    io.candidate.valid := candidateValid && !io.recheckEvent
    io.candidate.bits.request := candidateRequest
    io.candidate.bits.tracked := candidateTracked
    io.selection.valid := io.candidate.valid
    io.selection.bits := candidate
    // Older entries already reserved in Tracker can be bypassed when Tracker
    // can see both sides of the dependency. Untracked entries must stay ordered.
    // TMA's DDR range is descriptor-backed and not in Tracker: only a local
    // LSU may cross a TMA, and a TMA may cross only local LSU accesses.
    private val olderUntrackedMemory = (0 until visibleDepth).map(i =>
        visibleValid(i) && i.U < candidateIndex && !entries(i).isMatrix &&
            !tracked(i))
    private val olderTmaRangeNotTracked = (0 until visibleDepth).map(i =>
        visibleValid(i) && i.U < candidateIndex && entries(i).isTma &&
            !(candidate.isLsu && candidate.localDtcm))
    private val candidateTmaRangeNotTracked = (0 until visibleDepth).map(i =>
        visibleValid(i) && i.U < candidateIndex && candidate.isTma &&
            !entries(i).localDtcm)
    io.lsuOrderAllowed := !(olderUntrackedMemory ++ olderTmaRangeNotTracked ++
        candidateTmaRangeNotTracked).reduce(_ || _)

    private val anyQueuedUnchecked = queuedUnchecked.asUInt.orR
    private val noOtherQueuedUnchecked = PopCount(VecInit((0 until visibleDepth).map(i =>
        queuedUnchecked(i) && (i.U =/= candidateIndex)))) === 0.U
    // 重查事件优先开启新一轮；无待查项或最后一项仍不可发射时结束本轮。
    when(io.recheckEvent) {
        recheckPending := true.B
    }.elsewhen(recheckPending && ( !anyQueuedUnchecked ||
        (chooseQueued && io.candidate.valid && !io.trackerIssue && noOtherQueuedUnchecked)
    )) {
        recheckPending := false.B
    }

    private val queuedCount = PopCount(VecInit((0 until visibleDepth).map(i =>
        visibleValid(i) && tracked(i))))
    // Tracker 完成冲突检查和登记；只有实际交付执行端时才移除候选项。
    io.issue.valid := io.trackerIssue
    io.issue.bits := candidate

    // 被依赖或执行端反压阻塞的未登记项先占一个 QUEUED 槽。
    private val reserveFire = io.trackerReserved
    private val remove = io.issue.valid
    private val removeIndex = candidateIndex

    // 只用已寄存的空洞决定宽数据搬移。新项写入压紧后的队尾。
    private val appendBase = count
    private def shiftAt(i: Int): Bool = holeValid && holeIndex <= i.U

    holeValid := remove
    when(remove) {
        // 本拍候选也可能随上拍空洞左移，记录其移动后的槽号。
        val movesLeft = holeValid && holeIndex < removeIndex
        holeIndex := candidateEntryIndex - movesLeft.asUInt
    }
    when(enqCount =/= 0.U || remove) {
        count := count + enqCount - remove.asUInt
    }

    for (i <- 0 until depth) {
        val shiftedEntry = if (i < depth - 1) {
            Mux(shiftAt(i), entries(i + 1), entries(i))
        } else {
            entries(i)
        }
        val appendHit = (0 until p.instructionLanes).map(j =>
            alignedOps(j).valid && appendBase + j.U === i.U).reduce(_ || _)
        val appendData = Mux1H((0 until p.instructionLanes).map(j =>
            (alignedOps(j).valid && appendBase + j.U === i.U) -> alignedOps(j).bits))

        when(appendHit) {
            entries(i) := appendData
        }.otherwise {
            entries(i) := shiftedEntry
        }
    }

    // 先按原槽号更新登记和重查结果，再和指令一起压紧。
    // 窗口外移入的指令和新入队项均未登记，尾端补零。
    private val nextTracked = Wire(Vec(visibleDepth, Bool()))
    private val nextChecked = Wire(Vec(visibleDepth, Bool()))
    for (i <- 0 until visibleDepth) {
        val selected = candidateIndex === i.U
        val retained = visibleValid(i) && !(remove && selected)
        val reserved = reserveFire && selected
        val rechecked = chooseQueued && io.candidate.valid && selected
        nextTracked(i) := retained && (tracked(i) || reserved)
        nextChecked(i) := retained && !io.recheckEvent &&
            (checked(i) || reserved || rechecked)
    }
    for (i <- 0 until visibleDepth) {
        val fromNextTracked = if (i + 1 < visibleDepth) nextTracked(i + 1) else false.B
        val fromNextChecked = if (i + 1 < visibleDepth) nextChecked(i + 1) else false.B
        tracked(i) := Mux(shiftAt(i), fromNextTracked, nextTracked(i))
        checked(i) := Mux(shiftAt(i), fromNextChecked, nextChecked(i))
    }

    assert(count <= depth.U)
    assert(!holeValid || (count < depth.U && holeIndex <= count))
    assert(!remove || (io.candidate.valid && visibleValid(candidateIndex)))
    assert(enqCount <= io.nSpace)
    assert(queuedCount <= visibleDepth.U)
    for (i <- 0 until visibleDepth) {
        assert(!tracked(i) || visibleValid(i))
        assert(!checked(i) || tracked(i))
        if (i > 0) {
            assert(!tracked(i) || !untrackedVisible.take(i).reduce(_ || _))
        }
    }
    when(reserveFire) {
        assert(candidateIndex < visibleDepth.U)
    }
}
