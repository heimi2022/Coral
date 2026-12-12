package coralnpu

import chisel3._
import chisel3.util._
import common._
import coralnpu.rvv._
import coralnpu.matrix.{MatrixDecode, MatrixMemCmd, MatrixMemExecReq, MatrixScoreboardIssue}

// 访存入口：读取并锁存操作数，将队列和顺序检查集中管理。
// LSU/MatrixDma 只接收检查通过的命令，完成后通过 robAge 释放 Tracker 记录。
class MemoryIssueUnit(p: Parameters) extends Module {
    val io = IO(new Bundle {
        val req = Vec(p.instructionLanes, Flipped(Decoupled(new LsuCmd(p))))
        val tmaReq = Flipped(Decoupled(new TmaDispatchCommand(p)))
        val tmaIssue = Decoupled(new TmaCommand(p))
        val tmaComplete = Flipped(Valid(new RobAge(p)))
        val tmaActive = Output(Bool())
        val matrixReq = Option.when(p.enableMatrix)(Flipped(Decoupled(new MatrixMemCmd(p))))
        val matrixDispatchAllowed = Option.when(p.enableMatrix)(Input(Bool()))
        val busPort = Flipped(new RegfileBusPortIO(p))
        val busPort_flt = Option.when(p.enableFloat)(Flipped(new RegfileBusPortIO(p)))
        val rvvState = Option.when(p.enableRvv)(Input(Valid(new RvvConfigState(p))))
        // 剩余空间需要能表示完整深度；16 项队列使用 5 位表示 0..16。
        val queueCapacity = Output(UInt(p.memoryIssueQueueCountWidth.W))
        val pending = Output(Bool())
        val flush = new DFlushFenceiIO(p)

        val lsuIssue = Decoupled(new LsuIssueCommand(p))
        val complete = Flipped(Valid(new RobAge(p)))
        val matrixIssue = Option.when(p.enableMatrix)(Decoupled(new MatrixMemExecReq(p)))
        // Register dependencies are shared with the independent compute issue queue.
        val matrixCandidate = Option.when(p.enableMatrix)(Output(Valid(new MatrixScoreboardIssue(p))))
        val matrixIssueAllowed = Option.when(p.enableMatrix)(Input(Bool()))
        val matrixIssued = Option.when(p.enableMatrix)(Output(Valid(new RobAge(p))))
        val matrixComplete = Option.when(p.enableMatrix)(Flipped(Valid(new RobAge(p))))
        val matrixWake = Option.when(p.enableMatrix)(Input(Bool()))
    })

    val queue = Module(new MemoryIssueQueue(p, p.memoryIssueQueueDepth))
    private val tracker = Module(new MemoryOrderTracker(p, p.memoryOrderTrackerDepth,
        completionPorts = if (p.enableMatrix) 3 else 2))
    io.queueCapacity := queue.io.nSpace
    io.pending := queue.io.pending

    tracker.io.candidate := queue.io.candidate
    private val selected = queue.io.selection.bits
    private val selectedMatrix = if (p.enableMatrix) selected.isMatrix else false.B
    private val executionReady = Mux(selected.isTma, io.tmaIssue.ready,
        Mux(selectedMatrix, io.matrixIssue.map(_.ready).getOrElse(false.B), io.lsuIssue.ready))
    private val dependenciesReady = Mux(selected.isTma, true.B, Mux(selectedMatrix,
        io.matrixIssueAllowed.getOrElse(false.B), queue.io.lsuOrderAllowed))
    tracker.io.issueReady := executionReady && dependenciesReady
    queue.io.trackerIssue := tracker.io.issue
    queue.io.trackerReserved := tracker.io.reserved
    tracker.io.complete(0) := io.complete
    tracker.io.complete(if (p.enableMatrix) 2 else 1) := io.tmaComplete
    // A ready transition wakes reservations made while an engine was backpressured.
    private val lsuReadyRise = io.lsuIssue.ready && !RegNext(io.lsuIssue.ready, false.B)
    private val matrixReadyRise = io.matrixIssue.map(port =>
        port.ready && !RegNext(port.ready, false.B)).getOrElse(false.B)
    private val tmaReadyRise = io.tmaIssue.ready && !RegNext(io.tmaIssue.ready, false.B)
    queue.io.recheckEvent := io.complete.valid || io.tmaComplete.valid ||
        io.matrixComplete.map(_.valid).getOrElse(false.B) ||
        io.matrixWake.getOrElse(false.B) || lsuReadyRise || matrixReadyRise || tmaReadyRise

    io.tmaIssue.valid := queue.io.issue.valid && selected.isTma
    io.tmaIssue.bits := MemoryIssueEntry.toTma(selected, p)
    // Commands that have left the issue queue must still keep fences/WFI busy.
    private val tmaOutstanding = RegInit(0.U(log2Ceil(p.lrobInstructionCapacity + 1).W))
    when(io.tmaIssue.fire =/= io.tmaComplete.valid) {
        tmaOutstanding := Mux(io.tmaIssue.fire,
            tmaOutstanding + 1.U, tmaOutstanding - 1.U)
    }
    when(io.tmaComplete.valid) {
        assert(tmaOutstanding =/= 0.U || io.tmaIssue.fire)
    }
    io.tmaActive := tmaOutstanding =/= 0.U || io.tmaIssue.fire

    // 执行端 ready 仅表示 slot 空闲，不依赖本端 valid。
    // 队列获准交付时才移除命令，并分配或提升对应的 Tracker 记录。
    io.lsuIssue.valid := queue.io.issue.valid && selected.isLsu
    io.lsuIssue.bits.uop := MemoryIssueEntry.toLsu(queue.io.issue.bits, p)
    if (p.enableMatrix) {
        tracker.io.complete(1) := io.matrixComplete.get
        io.matrixIssue.get.valid := queue.io.issue.valid && selectedMatrix
        // Bits are independent of valid/ready, including MatrixCore's opcode-dependent ready.
        io.matrixIssue.get.bits := MemoryIssueEntry.toMatrix(selected, p)
        io.matrixCandidate.get.valid := queue.io.selection.valid && selectedMatrix
        io.matrixCandidate.get.bits.robAge := selected.robAge
        io.matrixCandidate.get.bits.instruction := MatrixDecode.memoryInstruction(
            io.matrixIssue.get.bits.req.op, io.matrixIssue.get.bits.req.reg)
        io.matrixIssued.get.valid := io.matrixIssue.get.fire
        io.matrixIssued.get.bits := selected.robAge
    }

    // Flush 沿用独立控制路径；Dispatch 仍在访存整体空闲时发出它。
    private val flushCmd = RegInit(MakeInvalid(new FlushCmd))
    io.flush.valid := flushCmd.valid
    io.flush.all := flushCmd.bits.all
    io.flush.clean := true.B
    io.flush.fencei := flushCmd.bits.fencei
    io.flush.pcNext := flushCmd.bits.pcNext
    flushCmd := MuxCase(flushCmd, Seq(
        (io.req(0).fire && LsuOp.isFlush(io.req(0).bits.op)) ->
            MakeValid(true.B, FlushCmd(io.req(0).bits)),
        (io.flush.valid && io.flush.ready) -> MakeInvalid(new FlushCmd),
    ))

    // 操作数在 Dispatch 握手时取快照，后续排队不再读取标量寄存器。
    private val laneValids = io.req.zipWithIndex.map { case (req, i) =>
        if (i == 0) req.valid || io.matrixReq.map(_.valid).getOrElse(false.B) ||
            io.tmaReq.valid else req.valid
    }
    private val validSum = laneValids.scan(
        0.U(log2Ceil(p.instructionLanes + 1).W))(_+_)
    for (i <- 0 until p.instructionLanes) {
        io.req(i).ready := validSum(i) < queue.io.nSpace && !flushCmd.valid
        val lsuEntry = MakeValid(
            io.req(i).fire && !LsuOp.isFlush(io.req(i).bits.op),
            MemoryIssueEntry.fromLsu(
                LsuUOp(p, i, io.req(i).bits, io.busPort, io.busPort_flt, io.rvvState), p))
        if (i == 0) {
            val nonTmaEntry = if (p.enableMatrix) {
                val matrixEntry = MakeValid(io.matrixReq.get.fire,
                    MemoryIssueEntry.fromMatrix(io.matrixReq.get.bits,
                        io.busPort.addr(0), io.busPort.data(0), p))
                Mux(io.matrixReq.get.fire, matrixEntry, lsuEntry)
            } else {
                lsuEntry
            }
            val tmaEntry = MakeValid(io.tmaReq.fire,
                MemoryIssueEntry.fromTma(io.tmaReq.bits,
                    io.busPort.addr(0), io.busPort.data(0), p))
            queue.io.enq(i) := Mux(io.tmaReq.fire, tmaEntry, nonTmaEntry)
        } else {
            queue.io.enq(i) := lsuEntry
        }
    }
    io.tmaReq.ready := queue.io.nSpace =/= 0.U && !flushCmd.valid
    assert(PopCount(Seq(io.req(0).fire, io.tmaReq.fire,
        io.matrixReq.map(_.fire).getOrElse(false.B))) <= 1.U)
    if (p.enableMatrix) {
        io.matrixReq.get.ready := queue.io.nSpace =/= 0.U && !flushCmd.valid &&
            io.matrixDispatchAllowed.get
        assert(!(io.req(0).fire && io.matrixReq.get.fire))
    }
}
