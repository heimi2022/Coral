/*
* 参考 CROB 实现
* 论文假设寄存器重命名，压缩段回滚时主要恢复 RAT 映射；
* 我们当前是执行结果直接写入标量寄存器堆，如果要回滚代价巨大
* 回滚操作留到 后续 RAT 实现后 实现，则丧失了恢复能力
*
* 发现：我们实现 CROB 前 coral 似乎也是没有恢复能力的，因为它直接写架构寄存器：
* 分支错误路径有一些专门保护：分支解析后，Core 会清空取指/译码缓冲，
* 并屏蔽同周期来自更年轻流水 lane 的部分写回，这不是任意时延异常都能使用的恢复机制。
*/
package coralnpu

import chisel3._
import chisel3.util._
import common._

class RetirementBufferIO(p: Parameters) extends Bundle {
    val inst = Input(Vec(p.instructionLanes, Decoupled(new FetchInstruction(p))))
    val allocAge = Output(Vec(p.instructionLanes, new RobAge(p)))
    val targets = Input(Vec(p.instructionLanes, UInt(32.W)))
    val jalrTargets = Input(Vec(p.instructionLanes, UInt(32.W)))
    val jump = Input(Vec(p.instructionLanes, Bool()))
    val branch = Input(Vec(p.instructionLanes, Bool()))
    // 按稳定的逻辑年龄查询仍在 ROB 中的指令 PC。
    val pcQuery = Input(Valid(new RobAge(p)))
    val pcResponse = Output(Valid(UInt(32.W)))
    val storeComplete = Input(Valid(new RobAge(p)))
    val writeAddrScalar = Input(Vec(p.instructionLanes, new RegfileWriteAddrIO))
    val writeDataScalar = Input(Vec(p.instructionLanes + 2, Valid(new RegfileWriteDataIO)))
    val writeAddrFloat = Option.when(p.enableFloat)(Input(new RegfileWriteAddrIO))
    val writeDataFloat = Option.when(p.enableFloat)(Input(Vec(2, Valid(new RegfileWriteDataIO))))
    val writeAddrVector = Option.when(p.enableRvv)(Input(Vec(p.instructionLanes, new RegfileWriteAddrIO)))
    val writeDataVector = Option.when(p.enableRvv)(Input(Vec(p.instructionLanes, Valid(new VectorWriteDataIO(p)))))
    val fault = Input(Valid(new FaultManagerOutput))
    // LSU 访存异常携带逻辑年龄，避免用 PC 匹配相同动态指令。
    val memoryFaultAge = Input(Valid(new RobAge(p)))
    val nSpace = Output(UInt(log2Ceil(p.lrobInstructionCapacity + 1).W))
    val nRetired = Output(UInt(log2Ceil(p.retirementBufferSize + 1).W))
    val empty = Output(Bool())
    val trapPending = Output(Bool())
    val debug = Output(new RetirementBufferDebugIO(p))
    // matrix 
    val matrixInstr = Option.when(p.enableMatrix)(Input(Vec(p.instructionLanes, Bool())))
    val matrixComplete = Option.when(p.enableMatrix)(Input(Vec(2, Valid(new RobAge(p)))))
    val tmaInstr = Input(Vec(p.instructionLanes, Bool()))
    val tmaComplete = Input(Valid(new TmaCompletion(p)))
}

/**
 * The Retirement Buffer manages the lifecycle of instructions from dispatch to retirement.
 *
 * Instruction Lifecycle:
 * - Dispatched: The instruction is enqueued into the buffer upon dispatch.
 * - Completed: All side effects (register writes, store completions, or faults) are committed
 *   to the architectural state.
 * - Retired: The final state. Instructions are dequeued from the buffer in-order when they
 *   and all preceding instructions are completed.
 */
class RetirementBuffer(p: Parameters, mini: Boolean = false) extends Module {
    val io = IO(new RetirementBufferIO(p))
    val idxWidth = p.retirementBufferIdxWidth
    val noWriteRegIdx = ~0.U(idxWidth.W)
    val storeRegIdx = (noWriteRegIdx - 1.U)
    class Instruction extends Bundle {
        val addr = UInt(32.W) // Program counter address
        val inst = if (mini) UInt(0.W) else UInt(32.W) // Instruction bits
        val idx = UInt(idxWidth.W) // Register Index
        val trap = Bool() // Instruction causing a trap to occur.
        val isControlFlow = Bool() // True if instruction is a jump or branch.
        val isBranch = Bool()
        val isVector = Bool()
        val isMatrix = Bool()
        val isTma = Bool()
        // Preserve direction even in mini ROBs, which omit instruction bits.
        // Target storage removed in favor of linkOk check for area optimization
        val linkOk = Bool()
        val isEcall = Bool()
        val isMpause = Bool()
    }

    val storeComplete = Pipe(io.storeComplete)

    val bufferSize = p.probSize
    assert(bufferSize >= p.instructionLanes)
    assert(bufferSize >= io.writeDataScalar.length)
    val retirementWidth = math.min(p.retirementLanes, bufferSize)
    require(retirementWidth >= p.probSegmentSize,
        "Retirement width must allow an entire compressed segment to retire")
    require(p.probSize == p.probSegmentCount * p.probSegmentSize)

    // PROB 保存指令本体；逻辑队首/队尾在 256-entry 年龄窗口中推进。
    val instructionBuffer = RegInit(VecInit.fill(bufferSize)(0.U.asTypeOf(new Instruction)))
    val slotValid = RegInit(VecInit.fill(bufferSize)(false.B))
    val enqAge = RegInit(0.U.asTypeOf(new RobAge(p)))
    val deqAge = RegInit(0.U.asTypeOf(new RobAge(p)))
    val nEnqueued = RegInit(0.U(log2Ceil(p.lrobInstructionCapacity + 1).W))

    // LROB 只保留 V / C / SID，不复制 PROB 的逐条 PC、指令或结果。
    val lrobSid = RegInit(VecInit.fill(p.lrobSize)(0.U(p.probSidWidth.W)))
    val lrobValid = RegInit(VecInit.fill(p.lrobSize)(false.B))
    val lrobCompressed = RegInit(VecInit.fill(p.lrobSize)(false.B))
    val allSidsFree = ((BigInt(1) << p.probSegmentCount) - 1).U(p.probSegmentCount.W)
    val sflFree = RegInit(allSidsFree)

    def ageIsMapped(age: RobAge): Bool = {
        val logicalSegment = RobAge.lrobIndex(age, p)
        val expectedPosition = RobAge.lrobPosition(
            logicalSegment, RobAge.lrobIndex(deqAge, p), deqAge.position)
        lrobValid(logicalSegment) && age.position === expectedPosition
    }

    def ageIsUncompressed(age: RobAge): Bool =
        ageIsMapped(age) && !lrobCompressed(RobAge.lrobIndex(age, p))

    def ageToProbIndex(age: RobAge): UInt = {
        val logicalSegment = RobAge.lrobIndex(age, p)
        RobAge.probIndex(lrobSid(logicalSegment), age, p)
    }

    val queryProbIndex = ageToProbIndex(io.pcQuery.bits)
    val queryMapped = io.pcQuery.valid && ageIsUncompressed(io.pcQuery.bits) &&
        slotValid(queryProbIndex)
    io.pcResponse.valid := queryMapped
    io.pcResponse.bits := Mux(queryMapped, instructionBuffer(queryProbIndex).addr, 0.U)
    val allocAgeBase = Wire(new RobAge(p))
    allocAgeBase := enqAge
    for (i <- 0 until p.instructionLanes) {
        io.allocAge(i) := RobAge.advance(allocAgeBase, i.U, p)
    }
    io.empty := nEnqueued === 0.U
    // Check that we see no instructions fire after the first non-fire.
    val instFires = io.inst.map(_.fire)
    val seenFalseV = (instFires.scanLeft(false.B) { (acc, curr) => acc || !curr }).drop(1)
    assert(!(seenFalseV.zip(instFires).map({ case (seenFalse, fire) => seenFalse && fire }).reduce(_|_)))

    val decodeFaultValid = (io.fault.valid && io.fault.bits.decode)
    // Valid fault, no fire, also not a load/store: those faults should be handled purely in the update stage
    val noFire0Fault = (io.fault.valid && !io.inst(0).fire && (io.fault.bits.mcause =/= 7.U) && (io.fault.bits.mcause =/= 5.U))
    // 非访存异常仍使用 FaultManager 提供的 PC 做 Decode/控制流检查。
    val faultPc = io.fault.bits.mepc

    // Mini-mode optimization state: Track the expected PC of the next instruction across dispatch cycles.
    // These are used to verify control flow continuity (linkOk) for the first instruction of a dispatch group.
    // If the fetcher sends an instruction that doesn't match the expected target (e.g. due to mis-prediction
    // in the fetcher), linkOk will be false, eventually triggering a trap.
    val regLastTarget = RegInit(0.U(32.W))
    val regLastAddr = RegInit(0.U(32.W))
    val regLastIsBranch = RegInit(false.B)

    // Create Instruction wires out of io.inst + io.writeAddrScalar, and align.
    def dispatch(
        finst: FetchInstruction,
        scalarAddr: RegfileWriteAddrIO,
        floatAddr: Option[RegfileWriteAddrIO],
        vectorAddr: Option[RegfileWriteAddrIO],
        isJump: Bool,
        isBranch: Bool,
        isMatrix: Bool,
        isTma: Bool,
        linkOk: Bool,
        isFault: Bool): Instruction = {
            val floatValid = floatAddr.map(_.valid).getOrElse(false.B)
            val fAddr = floatAddr.map(_.addr).getOrElse(0.U)

            val sValid = scalarAddr.valid
            val sAddr = scalarAddr.addr

            val vectorValid = vectorAddr.map(_.valid).getOrElse(false.B)
            val vAddr = vectorAddr.map(_.addr).getOrElse(0.U)

            // Store detection per RISC-V spec section 7.3 Table 11
            // Scalar store: opcode 0x23
            val scalarStore = (finst.inst(6,0) === "b0100011".U)
            val width = finst.inst(14,12)
            // Float store: opcode 0x27 with width ∈ {001, 010, 011, 100}
            // These are 16b, 32b, 64b, 128b FP stores
            val floatStore = (finst.inst(6,0) === "b0100111".U) &&
                            (width === "b001".U || width === "b010".U ||
                            width === "b011".U || width === "b100".U)
            // Vector store: opcode 0x27 with width ∈ {000, 101, 110, 111}
            // These are 8b, 16b, 32b, 64b element vector stores
            val vectorStore = (finst.inst(6,0) === "b0100111".U) &&
                            (width === "b000".U || width === "b101".U ||
                            width === "b110".U || width === "b111".U)
            val store = scalarStore || floatStore || vectorStore

            val instr = Wire(new Instruction)
            instr.addr := finst.addr
            instr.inst := finst.inst
            instr.idx := MuxCase(noWriteRegIdx, Seq(
                floatValid -> (fAddr +& p.floatRegfileBaseAddr.U),
                (vectorValid) -> (vAddr +& p.rvvRegfileBaseAddr.U),
                (sValid && sAddr =/= 0.U) -> sAddr,
                store -> storeRegIdx,
            ))
            instr.trap := isFault
            instr.isControlFlow := isJump || isBranch
            instr.isBranch := isBranch
            instr.isVector := vectorValid || vectorStore
            instr.isMatrix := isMatrix
            instr.isTma := isTma
            instr.linkOk := linkOk
            instr.isEcall := (finst.inst === 0x73.U)
            instr.isMpause := (finst.inst === 0x08000073.U)
            instr
        }

    def fault(
        finst: FetchInstruction,
        scalarAddr: RegfileWriteAddrIO,
        floatAddr: Option[RegfileWriteAddrIO],
        vectorAddr: Option[RegfileWriteAddrIO],
        isJump: Bool,
        isBranch: Bool,
        isMatrix: Bool,
        isTma: Bool): Instruction = {
            // A faulting instruction still needs properties like isControlFlow and idx
            // to correctly handle side effects (like JAL return addresses) and debug reporting.
            val instr = dispatch(finst, scalarAddr, floatAddr, vectorAddr, isJump, isBranch, isMatrix, isTma,
                                linkOk = true.B, isFault = true.B)
            instr.addr := io.fault.bits.mepc
            // mtval only contains instruction bits for illegal instruction faults (mcause == 2).
            // For other faults (like misaligned address), it contains addresses.
            instr.inst := Mux(!mini.B && io.fault.bits.mcause === 2.U, io.fault.bits.mtval, finst.inst)
            // Re-calculate linkOk for the fault PC against the last retired instruction's target.
            instr.linkOk := (instr.addr === regLastTarget) || (regLastIsBranch && instr.addr === regLastAddr + 4.U)
            instr
        }

        val insts = (0 until p.instructionLanes).map(i => {
            val isDecodeFault = decodeFaultValid && (faultPc === io.inst(i).bits.addr)
            val isNoFireFault = (i == 0).B && noFire0Fault

            val linkOk = if (i == 0) {
                (io.inst(0).bits.addr === regLastTarget) || (regLastIsBranch && io.inst(0).bits.addr === regLastAddr + 4.U)
            } else {
                val prevIsJalr = (io.inst(i-1).bits.inst(6,0) === "b1100111".U)
                val prevTarget = Mux(prevIsJalr, io.jalrTargets(i-1), io.targets(i-1))
                val prevIsBranch = io.branch(i-1)
                (io.inst(i).bits.addr === prevTarget) || (prevIsBranch && io.inst(i).bits.addr === io.inst(i-1).bits.addr + 4.U)
            }

            val fAddr = io.writeAddrFloat.filter(_ => i == 0)
            val vAddr = io.writeAddrVector.map(_(i))
            val isMatrixInstr = io.matrixInstr.map(_(i)).getOrElse(false.B)
            Mux(isNoFireFault,
                fault(
                    io.inst(i).bits, 
                    io.writeAddrScalar(i), 
                    fAddr, 
                    vAddr, 
                    io.jump(i), 
                    io.branch(i),
                    isMatrixInstr,
                    io.tmaInstr(i)
                ),
                dispatch(
                    io.inst(i).bits, 
                    io.writeAddrScalar(i), 
                    fAddr, 
                    vAddr, 
                    io.jump(i), 
                    io.branch(i), 
                    isMatrixInstr,
                    io.tmaInstr(i),
                    linkOk, 
                    isDecodeFault
                )
            )
        })

    // Update regLast state based on the last fired instruction
    val hasFire = instFires.reduce(_|_)
    val targetsList = (0 until p.instructionLanes).map(i => {
        val isJalr = (io.inst(i).bits.inst(6,0) === "b1100111".U)
        Mux(isJalr, io.jalrTargets(i), io.targets(i))
    })
    val addrList = io.inst.map(_.bits.addr)
    val branchList = io.branch

    regLastTarget := Mux(hasFire, PriorityMux(instFires.reverse, targetsList.reverse), regLastTarget)
    regLastAddr := Mux(hasFire, PriorityMux(instFires.reverse, addrList.reverse), regLastAddr)
    regLastIsBranch := Mux(hasFire, PriorityMux(instFires.reverse, branchList.reverse), regLastIsBranch)

    val instsWithWriteFired = PopCount(io.inst.map(_.fire))
    val enqCount = instsWithWriteFired +& (decodeFaultValid || noFire0Fault)
    val tailLogicalSegment = RobAge.lrobIndex(enqAge, p)
    val tailOffset = RobAge.probOffset(enqAge, p)
    val tailAtSegmentStart = tailOffset === 0.U
    val tailSegmentMapped = lrobValid(tailLogicalSegment)
    val sidAvailable = sflFree.orR
    val segmentSlotsLeft = Mux(tailAtSegmentStart, p.probSegmentSize.U,
        p.probSegmentSize.U - tailOffset)
    val physicalSlotsLeft = bufferSize.U - PopCount(slotValid)
    val logicalSlotsLeft = p.lrobInstructionCapacity.U - nEnqueued
    val canAllocateTailSegment = Mux(tailAtSegmentStart,
        sidAvailable && !tailSegmentMapped, tailSegmentMapped && !lrobCompressed(tailLogicalSegment))
    val allocSlotsLeft = Mux(segmentSlotsLeft < physicalSlotsLeft,
        segmentSlotsLeft, physicalSlotsLeft)
    io.nSpace := Mux(canAllocateTailSegment,
        Mux(logicalSlotsLeft < allocSlotsLeft, logicalSlotsLeft, allocSlotsLeft), 0.U)
    // 只解码实际 Dispatch lane 的写位置，不再将整组宽 payload 旋转到写指针。
    val selectedSid = PriorityEncoder(sflFree)
    val tailSid = Mux(tailAtSegmentStart, selectedSid, lrobSid(tailLogicalSegment))
    val enqProbIndices = VecInit((0 until p.instructionLanes).map { lane =>
        val offset = tailOffset + lane.U
        RobAge.probIndex(tailSid, WireInit({
            val age = Wire(new RobAge(p))
            age.position := enqAge.position
            age.index := Cat(tailLogicalSegment, offset(p.probOffsetWidth - 1, 0))
            age
        }), p)
    })
    val enqHits = (0 until bufferSize).map { i =>
        VecInit((0 until p.instructionLanes).map(k =>
            k.U < enqCount && enqProbIndices(k) === i.U))
    }

    class InstructionUpdate extends Bundle {
        val result = if (mini) UInt(0.W) else UInt(dataWidth.W)
        val trap = Bool()
        val cfDone = Bool()
    }

    class VectorWrite extends Bundle {
        val data = UInt(p.rvvVlen.W)
        val idx = UInt(5.W)
    }

    // 完成状态与指令使用相同的物理槽位，更新时无需旋转或反向映射。
    val dataWidth = if (mini) 0 else (if (p.enableRvv) p.lsuDataBits else 32)
    val resultBuffer = RegInit(VecInit(Seq.fill(bufferSize)(MakeInvalid(new InstructionUpdate))))

    val storeCompleteIndex = ageToProbIndex(storeComplete.bits)
    val storeCompleteMatches = storeComplete.valid && ageIsUncompressed(storeComplete.bits) &&
        slotValid(storeCompleteIndex)
    val storeDonePhysical = UIntToOH(storeCompleteIndex, bufferSize) &
        Fill(bufferSize, storeCompleteMatches)

    val vectorWriteAccumulator = Option.when(!mini && p.enableRvv)(
        RegInit(VecInit.fill(bufferSize)(VecInit.fill(8)(0.U.asTypeOf(Valid(new VectorWrite)))))
    )

    val vectorAccumulatorNext = Option.when(!mini && p.enableRvv)(
        Wire(Vec(bufferSize, Vec(8, Valid(new VectorWrite))))
    )
    // 完成先通过逻辑年龄映射到 PROB，再按物理槽位更新。
    val resultUpdate = Wire(Vec(bufferSize, Valid(new InstructionUpdate)))
    val lane0LinkOk = (io.inst(0).bits.addr === regLastTarget) ||
        (regLastIsBranch && io.inst(0).bits.addr === regLastAddr + 4.U)
    val faultLinkOk = (io.fault.bits.mepc === regLastTarget) ||
        (regLastIsBranch && io.fault.bits.mepc === regLastAddr + 4.U)
    // 矩阵完成年龄映射到 PROB；完成前该逻辑段保持有效，因此无需 PC 搜索。
    val matrixDoneEntries = io.matrixComplete.map { completions =>
        completions.map { completion =>
            val probIndex = ageToProbIndex(completion.bits)
            val mapped = completion.valid && ageIsUncompressed(completion.bits) &&
                slotValid(probIndex)
            Mux(mapped, UIntToOH(probIndex, bufferSize),
                0.U(bufferSize.W))
        }.reduce(_ | _)
    }.getOrElse(0.U(bufferSize.W))

    val tmaCompleteAge = io.tmaComplete.bits.robAge
    val tmaCompleteIndex = ageToProbIndex(tmaCompleteAge)
    val tmaCompleteMapped = io.tmaComplete.valid && ageIsUncompressed(tmaCompleteAge) &&
        slotValid(tmaCompleteIndex)

    for (i <- 0 until bufferSize) {
        val bufferEntry = instructionBuffer(i)
        // Check which incoming (scalar,float) write port matches this entry's needed address.
        val scalarWriteIdxMap = io.writeDataScalar.map(
            x => x.valid && (x.bits.addr === bufferEntry.idx))
        val floatWriteIdxMap = io.writeDataFloat.map(y => y.map(
            x => x.valid && ((x.bits.addr +& p.floatRegfileBaseAddr.U) ===
                bufferEntry.idx))).getOrElse(Seq(false.B))
        val vectorWriteIdxMap = io.writeDataVector.map(y => y.map(
            x => x.valid && (
                (bufferEntry.isVector && (x.bits.uop_pc === bufferEntry.addr)) ||
                (!bufferEntry.isVector && ((x.bits.addr +& p.rvvRegfileBaseAddr.U) === bufferEntry.idx))
            )
        )).getOrElse(Seq(false.B))
        // Check if this entry is an operation that doesn't require a register write, but is not a store.
        val nonWritingInstr = (bufferEntry.idx === noWriteRegIdx) &&
            !bufferEntry.isMatrix && !bufferEntry.isTma
        val matrixDone = matrixDoneEntries(i)
        val tmaDone = tmaCompleteMapped && tmaCompleteIndex === i.U && bufferEntry.isTma
        val storeInstr = bufferEntry.idx === storeRegIdx
        // The entry is active if it's validly enqueued.
        val validBufferEntry = slotValid(i)
        val memoryFaultIndex = ageToProbIndex(io.memoryFaultAge.bits)
        val indexedFault = io.memoryFaultAge.valid && ageIsUncompressed(io.memoryFaultAge.bits) &&
            validBufferEntry && (memoryFaultIndex === i.U)
        val pcFault = io.fault.valid && !io.memoryFaultAge.valid &&
            (bufferEntry.addr === faultPc)
        val faultingInstr = indexedFault || pcFault

        // Find the index of the first write port that provides the needed data.
        val scalarWriteIdx = PriorityEncoder(scalarWriteIdxMap)
        val floatWriteIdx = PriorityEncoder(floatWriteIdxMap)
        val vectorWriteIdx = PriorityEncoder(vectorWriteIdxMap)

        val vectorReady = io.writeDataVector.map(y => y.zip(vectorWriteIdxMap).map({ case (port, matchBool) =>
            matchBool && port.bits.last_uop_valid
        }).reduce(_|_)).getOrElse(false.B)

        if (!mini && p.enableRvv) {
        val nextEntry = Wire(Vec(8, Valid(new VectorWrite)))

        val portMatches = Wire(Vec(p.instructionLanes, Bool()))
        val portTargets = Wire(Vec(p.instructionLanes, UInt(3.W)))

        for (j <- 0 until p.instructionLanes) {
            val port = io.writeDataVector.get(j)
            portMatches(j) := vectorWriteIdxMap(j)
            val absAddr = port.bits.addr +& p.rvvRegfileBaseAddr.U
            val offset = absAddr - bufferEntry.idx
            portTargets(j) := offset(2,0)
        }

        for (k <- 0 until 8) {
            val hits = Wire(Vec(p.instructionLanes, Bool()))
            val datas = Wire(Vec(p.instructionLanes, UInt(p.rvvVlen.W)))
            val idxs = Wire(Vec(p.instructionLanes, UInt(5.W)))

            for (j <- 0 until p.instructionLanes) {
                val port = io.writeDataVector.get(j)
                hits(j) := portMatches(j) && (portTargets(j) === k.U)
                datas(j) := port.bits.data
                idxs(j) := port.bits.addr
            }

            val anyHit = hits.asUInt.orR
            nextEntry(k).valid := Mux(anyHit, true.B, vectorWriteAccumulator.get(i)(k).valid)
            nextEntry(k).bits.data := Mux(anyHit, PriorityMux(hits, datas), vectorWriteAccumulator.get(i)(k).bits.data)
            nextEntry(k).bits.idx := Mux(anyHit, PriorityMux(hits, idxs), vectorWriteAccumulator.get(i)(k).bits.idx)
        }
        vectorAccumulatorNext.get(i) := Mux(validBufferEntry, nextEntry, vectorWriteAccumulator.get(i))
        }

        // If the entry is active and its data dependency is met (or it has no dependency)...
        // Special care here for vector, as multiple instructions are allowed to be dispatched for the same destination register.
        // This differs from how the scalar/float scoreboards restrict dispatch.
        val dataReady = (
                scalarWriteIdxMap.reduce(_|_) || 
                floatWriteIdxMap.reduce(_|_) || 
                vectorReady || 
                nonWritingInstr || 
                (storeInstr && storeDonePhysical(i)) ||
                matrixDone || tmaDone
            )
        val isControlFlow = bufferEntry.isControlFlow
        val isBranch = bufferEntry.isBranch
        // 先从物理 SID 反查逻辑段，再按逻辑年龄寻找后继；PROB 段可不连续。
        val physicalSid = (i / p.probSegmentSize).U(p.probSidWidth.W)
        val physicalOffset = (i % p.probSegmentSize).U(p.probOffsetWidth.W)
        val matchingLrob = VecInit((0 until p.lrobSize).map(j =>
            lrobValid(j) && !lrobCompressed(j) && lrobSid(j) === physicalSid))
        val hasLogicalSegment = matchingLrob.asUInt.orR
        val entryLogicalSegment = PriorityEncoder(matchingLrob)
        val successorOffset = physicalOffset + 1.U
        val successorSegment = Mux(physicalOffset === (p.probSegmentSize - 1).U,
            Mux(entryLogicalSegment === (p.lrobSize - 1).U, 0.U, entryLogicalSegment + 1.U),
            entryLogicalSegment)
        val successorLrobValid = lrobValid(successorSegment) && !lrobCompressed(successorSegment)
        val successorSid = lrobSid(successorSegment)
        val successorProbOffset = Mux(physicalOffset === (p.probSegmentSize - 1).U,
            0.U, successorOffset)
        val nextIndex = Cat(successorSid, successorProbOffset)
        val entryAge = Wire(new RobAge(p))
        entryAge.index := Cat(entryLogicalSegment, physicalOffset)
        entryAge.position := RobAge.lrobPosition(entryLogicalSegment,
            RobAge.lrobIndex(deqAge, p), deqAge.position)
        val successorAge = RobAge.advance(entryAge, 1.U, p)
        val nextValid = validBufferEntry && hasLogicalSegment && successorLrobValid &&
            ageIsUncompressed(successorAge) && slotValid(nextIndex)
        val nextAddr = instructionBuffer(nextIndex).addr
        val nextAddrValid = nextValid || noFire0Fault || (io.inst(0).valid && !enqHits(i).asUInt.orR)

        val fallthrough = bufferEntry.addr + 4.U

        val nextLinkOk = instructionBuffer(nextIndex).linkOk

        val targetMatch = MuxCase(true.B, Seq(
            nextValid -> nextLinkOk,
            noFire0Fault -> faultLinkOk,
            io.inst(0).valid -> lane0LinkOk
        ))
        val fallthroughMatch = (MuxCase(nextAddr, Seq(
                            nextValid -> nextAddr,
                            noFire0Fault -> io.fault.bits.mepc,
                            io.inst(0).valid -> io.inst(0).bits.addr
                        )) === fallthrough)

        val cfMatch = nextAddrValid && (targetMatch || (isBranch && fallthroughMatch))
        // CF instructions wait for the next instruction to be valid.
        // They are ready if matched, or if they mismatch (which leads to trap).
        val cfReady = !isControlFlow || nextAddrValid

        // Update state:
        // We update valid (Data Done) if previously done, or if new data arrives.
        // We update cfDone if previously done, or if new CF check passes.
        val prevDataDone = resultBuffer(i).valid
        val prevCfDone = resultBuffer(i).valid && resultBuffer(i).bits.cfDone

        // 只有有效物理槽位才接受新的完成与控制流状态。
        val newCfDone = validBufferEntry && !prevCfDone && cfReady
        val isMpause = bufferEntry.isMpause
        val currentTrap = resultBuffer(i).bits.trap || faultingInstr || (validBufferEntry && bufferEntry.trap) || (validBufferEntry && isControlFlow && newCfDone && (!cfMatch || noFire0Fault) && !isMpause)

        val newDataDone = validBufferEntry && !prevDataDone && (dataReady || currentTrap)

        val currentDataDone = prevDataDone || newDataDone
        val currentCfDone = prevCfDone || newCfDone

        // If updated, mark this buffer entry as complete for the next cycle.
        resultUpdate(i).valid := currentDataDone
        resultUpdate(i).bits.cfDone := currentCfDone
        resultUpdate(i).bits.result := 0.U
        resultUpdate(i).bits.trap := currentTrap
        when(matrixDone) {
            assert(resultUpdate(i).valid && resultUpdate(i).bits.cfDone)
        }

        if (!mini) {
        // Select the actual data from the winning write port.
        val writeDataScalar = io.writeDataScalar(scalarWriteIdx).bits.data
        val writeDataFloat = io.writeDataFloat.map(x => x(floatWriteIdx).bits.data).getOrElse(0.U)
        val writeDataVector = io.writeDataVector.map(x => x(vectorWriteIdx).bits.data).getOrElse(0.U)

        // Select the correct write-back data to store, if updated (FP has priority).
        val sdata = if (p.enableRvv) Cat(0.U((p.lsuDataBits - 32).W), writeDataScalar) else writeDataScalar
        val fdata = if (p.enableRvv) Cat(0.U((p.lsuDataBits - 32).W), writeDataFloat) else writeDataFloat

        // If we are trapping, we shouldn't be writing back.
        // This masks the writeback data in the trace.
        val result = Mux(newDataDone, MuxCase(0.U, Seq(
            floatWriteIdxMap.reduce(_|_) -> fdata,
            vectorWriteIdxMap.reduce(_|_) -> writeDataVector,
            scalarWriteIdxMap.reduce(_|_) -> sdata,
        )), resultBuffer(i).bits.result)

        val allowWritebackTrap = validBufferEntry && isControlFlow && newCfDone && noFire0Fault
        resultUpdate(i).bits.result := Mux(currentTrap && !allowWritebackTrap, 0.U, result)
        }
    }

    // 只有退休窗口按程序顺序读取；完成更新与向量累积不经过这些选择器。
    val retireAges = VecInit((0 until retirementWidth).map(lane =>
        RobAge.advance(deqAge, lane.U, p)))
    val retireLogicalSegments = VecInit(retireAges.map(RobAge.lrobIndex(_, p)))
    val retireProbIndices = VecInit((0 until retirementWidth).map(lane =>
        ageToProbIndex(retireAges(lane))))
    val retireCompressed = VecInit((0 until retirementWidth).map(lane =>
        ageIsMapped(retireAges(lane)) && lrobCompressed(retireLogicalSegments(lane))))
    val retireMapped = VecInit((0 until retirementWidth).map(lane =>
        ageIsMapped(retireAges(lane)) &&
            (retireCompressed(lane) || slotValid(retireProbIndices(lane)))))
    val retireSelects = (0 until retirementWidth).map { lane =>
        VecInit((0 until bufferSize).map(slot =>
            retireMapped(lane) && !retireCompressed(lane) &&
                retireProbIndices(lane) === slot.U))
    }
    val retireInstructions = VecInit(retireSelects.map(select =>
        Mux1H(select, instructionBuffer)))
    val retireResults = VecInit((0 until retirementWidth).map(lane => {
        val compressedResult = Wire(Valid(new InstructionUpdate))
        compressedResult.valid := true.B
        compressedResult.bits.result := 0.U
        compressedResult.bits.trap := false.B
        compressedResult.bits.cfDone := true.B
        Mux(retireCompressed(lane),
            compressedResult,
            Mux1H(retireSelects(lane), resultUpdate))
    }))
    val hasTrap = (0 until bufferSize).map(i =>
        slotValid(i) && resultUpdate(i).valid && resultUpdate(i).bits.trap).reduce(_ || _)
    val trapDetected = VecInit((0 until retirementWidth).map(i =>
        i.U < nEnqueued && retireResults(i).valid && retireResults(i).bits.trap))
    val firstTrapIdx = PriorityEncoder(trapDetected)
    val countValid = Cto(VecInit((0 until retirementWidth).map(i =>
        i.U < nEnqueued && retireResults(i).valid && retireResults(i).bits.cfDone)).asUInt)

    // +& 保留进位，窗口最后一项发生异常时 limit 仍能表示 retirementWidth。
    val limit = firstTrapIdx +& 1.U
    val trapReadyToRetire = trapDetected.asUInt.orR && (limit <= countValid)
    val candidateRetireCount = Mux(trapReadyToRetire, limit, countValid)
    val retireEndAge = RobAge.advance(deqAge, candidateRetireCount, p)
    // 窗口不能只覆盖压缩段的一部分：整个段必须在同一拍原子退休。
    val retireEndInsideCompressed = ageIsMapped(retireEndAge) &&
        lrobCompressed(RobAge.lrobIndex(retireEndAge, p)) &&
        RobAge.probOffset(retireEndAge, p) =/= 0.U
    val deqReady = Mux(retireEndInsideCompressed,
        candidateRetireCount - RobAge.probOffset(retireEndAge, p), candidateRetireCount)

    val trapRetired = trapReadyToRetire
    val retiringSlots = retireSelects.zipWithIndex.map { case (select, lane) =>
        select.asUInt & Fill(bufferSize, lane.U < deqReady)
    }.reduce((a: UInt, b: UInt) => a | b)

    val retiredLrobSegments = Wire(Vec(p.lrobSize, Bool()))
    for (segment <- 0 until p.lrobSize) {
        retiredLrobSegments(segment) := (0 until retirementWidth).map(lane =>
            lane.U < deqReady && RobAge.lrobIndex(retireAges(lane), p) === segment.U &&
                RobAge.probOffset(retireAges(lane), p) === (p.probSegmentSize - 1).U
        ).reduce((a: Bool, b: Bool) => a || b)
    }
    val releasedSidMask = (0 until p.lrobSize).map(segment =>
        Mux(retiredLrobSegments(segment) && lrobValid(segment) && !lrobCompressed(segment),
            UIntToOH(lrobSid(segment), p.probSegmentCount), 0.U(p.probSegmentCount.W))
    ).reduce(_ | _)
    val allocatesSegment = enqCount =/= 0.U && tailAtSegmentStart
    val allocatedSidMask = Mux(allocatesSegment,
        UIntToOH(selectedSid, p.probSegmentCount), 0.U(p.probSegmentCount.W))

    // 只有完整、全部完成且控制流已解析的逻辑段才能压缩并归还物理 SID。
    val probCompressible = VecInit((0 until p.probSegmentCount).map(sid =>
        (0 until p.probSegmentSize).map(offset => {
            val slot = sid * p.probSegmentSize + offset
            // ECALL 单独退休；压缩段退休时可直接按整段指令数更新 minstret。
            slotValid(slot) && !instructionBuffer(slot).isEcall && resultUpdate(slot).valid &&
                resultUpdate(slot).bits.cfDone && !resultUpdate(slot).bits.trap
        }).reduce(_ && _)))
    val compressSegment = Wire(Vec(p.lrobSize, Bool()))
    val compressSidMask = (0 until p.lrobSize).map { segment =>
        val sid = lrobSid(segment)
        val headIsPartialSegment = RobAge.lrobIndex(deqAge, p) === segment.U &&
            RobAge.probOffset(deqAge, p) =/= 0.U
        val retiringFromSegment = (0 until retirementWidth).map(lane =>
            lane.U < deqReady && retireLogicalSegments(lane) === segment.U).reduce(_ || _)
        compressSegment(segment) := lrobValid(segment) && !lrobCompressed(segment) &&
            probCompressible(sid) &&
            !headIsPartialSegment && !retiringFromSegment
        Mux(compressSegment(segment), UIntToOH(sid, p.probSegmentCount),
            0.U(p.probSegmentCount.W))
    }.reduce(_ | _)
    val compressPhysicalSlots = VecInit((0 until bufferSize).map { slot =>
        val slotSid = (slot / p.probSegmentSize).U(p.probSidWidth.W)
        val selectedForCompression = (0 until p.lrobSize).map(segment =>
            compressSegment(segment) && lrobSid(segment) === slotSid)
            .reduce((a: Bool, b: Bool) => a || b)
        selectedForCompression && slotValid(slot)
    })

    val nextAllocAge = RobAge.advance(enqAge, enqCount, p)
    when(trapRetired) {
        enqAge := 0.U.asTypeOf(new RobAge(p))
        deqAge := 0.U.asTypeOf(new RobAge(p))
        nEnqueued := 0.U
        sflFree := allSidsFree
        lrobValid := VecInit.fill(p.lrobSize)(false.B)
        lrobCompressed := VecInit.fill(p.lrobSize)(false.B)
    }.otherwise {
        enqAge := nextAllocAge
        deqAge := RobAge.advance(deqAge, deqReady, p)
        nEnqueued := nEnqueued + enqCount - deqReady
        sflFree := (sflFree | releasedSidMask | compressSidMask) & ~allocatedSidMask
        when(allocatesSegment) {
            lrobSid(tailLogicalSegment) := selectedSid
            lrobValid(tailLogicalSegment) := true.B
            lrobCompressed(tailLogicalSegment) := false.B
        }
        for (segment <- 0 until p.lrobSize) {
            when(compressSegment(segment)) {
                lrobCompressed(segment) := true.B
            }
            when(retiredLrobSegments(segment)) {
                lrobValid(segment) := false.B
                lrobCompressed(segment) := false.B
            }
        }
    }
    assert(enqCount <= p.instructionLanes.U)
    assert(enqCount <= io.nSpace)
    assert(deqReady <= nEnqueued)
    assert(nEnqueued <= p.lrobInstructionCapacity.U)
    assert(nEnqueued === PopCount(slotValid) +& (PopCount(lrobCompressed) << p.probOffsetWidth))
    for (sid <- 0 until p.probSegmentCount) {
        val owners = VecInit((0 until p.lrobSize).map(segment =>
            lrobValid(segment) && !lrobCompressed(segment) && lrobSid(segment) === sid.U))
        assert(PopCount(owners) <= 1.U)
        assert(sflFree(sid) === !owners.asUInt.orR)
    }

    for (x <- 0 until bufferSize) {
        val isEnqueuing = enqHits(x).asUInt.orR
        when(isEnqueuing) {
            instructionBuffer(x) := Mux1H(enqHits(x), insts)
        }

        when(trapRetired || isEnqueuing || retiringSlots(x) ||
            compressPhysicalSlots(x) || !slotValid(x)) {
            resultBuffer(x) := MakeInvalid(new InstructionUpdate)
        }.otherwise {
            resultBuffer(x) := resultUpdate(x)
        }

        when(trapRetired || retiringSlots(x) || compressPhysicalSlots(x)) {
            slotValid(x) := false.B
        }.elsewhen(isEnqueuing) {
            slotValid(x) := true.B
        }

        if (!mini && p.enableRvv) {
            // 累积数据只在 flush 或槽位重新分配时清空，避免退休控制扇出到整组向量数据。
            when(trapRetired || isEnqueuing || compressPhysicalSlots(x)) {
                vectorWriteAccumulator.get(x) := 0.U.asTypeOf(vectorWriteAccumulator.get(x))
            }.otherwise {
                vectorWriteAccumulator.get(x) := vectorAccumulatorNext.get(x)
            }
        }
    }

    val retiredEcalls = PopCount(VecInit((0 until retirementWidth).map(i =>
        i.U < deqReady && retireInstructions(i).isEcall)))
    // Register the retirement count at its producer.  The CSR performance
    // counter consumes this value in the following cycle, avoiding a long
    // retirement-control path into the CSR counter clock enable.
    io.nRetired := RegNext(deqReady - retiredEcalls, 0.U)
    io.trapPending := RegNext(hasTrap && !trapRetired, false.B)

    for (i <- 0 until p.retirementLanes) {
        if (i < retirementWidth) {
            val valid = i.U < deqReady
            val entry = retireInstructions(i)
            val result = retireResults(i)
            val allowDebug = result.bits.trap && entry.isControlFlow && noFire0Fault
            io.debug.inst(i).valid := valid
            io.debug.inst(i).bits.age := retireAges(i)
            io.debug.inst(i).bits.compressed := retireCompressed(i)
            io.debug.inst(i).bits.pc := MuxOR(valid, entry.addr)
            io.debug.inst(i).bits.inst := MuxOR(valid && !mini.B, entry.inst)
            io.debug.inst(i).bits.data := MuxOR(valid && !mini.B, result.bits.result)
            io.debug.inst(i).bits.idx := MuxOR(valid && !retireCompressed(i),
                Mux(result.bits.trap && !allowDebug, noWriteRegIdx, entry.idx))
            io.debug.inst(i).bits.trap := MuxOR(valid, result.bits.trap)
            if (!mini && p.enableRvv) {
                io.debug.inst(i).bits.vecWrites.get := Mux1H(retireSelects(i), vectorAccumulatorNext.get)
            } else if (p.enableRvv) {
                io.debug.inst(i).bits.vecWrites.get := 0.U.asTypeOf(io.debug.inst(i).bits.vecWrites.get)
            }
        } else {
            io.debug.inst(i) := 0.U.asTypeOf(io.debug.inst(i))
        }
    }
}
