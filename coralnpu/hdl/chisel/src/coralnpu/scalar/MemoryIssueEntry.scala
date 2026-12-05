package coralnpu

import chisel3._
import chisel3.util._
import coralnpu.matrix.{MatrixMemCmd, MatrixMemExecReq, MatrixMemOp, MatrixMemShape}

// Only RVV-specific fields occupy the format-dependent part of the entry.
class RvvMemoryMetadata(p: Parameters) extends Bundle {
    val sew = UInt(3.W)
    val vl = UInt(log2Ceil(p.rvvVlen + 1).W)
    val wholeRegister = Bool()
    val maskOperation = Bool()
    val emul_data = UInt(3.W)
    val nfields = UInt(3.W)
}

object MemoryIssueKind extends ChiselEnum {
    val LSU, MATRIX, TMA = Value
}

// Common fields have identical bit positions for LSU, matrix and TMA commands.
// With ROB=64, RVV VLEN=128 and 21-bit addresses, the packed entry is:
// [94:93] kind, [92:86] robAge, [85:65] addr, [64:33] data,
// [32:28] op, [27] store, [26:22] reg, [21:19] elemWidth, [18:0] payload.
// At RVV VLEN=128, payload[18:0] holds RVV metadata, or payload[15:8]/[7:0]
// hold matrix rows/cols. TMA uses payload[14:0] for the descriptor line.
class MemoryIssueEntry(p: Parameters) extends Bundle {
    private val rvvBits = if (p.enableRvv) (new RvvMemoryMetadata(p)).getWidth else 0
    private val matrixBits = if (p.enableMatrix) (new MatrixMemShape).getWidth else 0
    private val payloadBits = math.max(15, math.max(rvvBits, matrixBits))

    val kind = MemoryIssueKind()
    val robAge = new RobAge(p)
    val addr = UInt(MemoryOrderTracker.AddressBits.W)
    // Scalar data, RVV/matrix stride, or TMA shape (rs2[27:0]).
    val data = UInt(32.W)
    // kind selects the opcode namespace; TMA leaves op zero.
    val op = UInt(math.max(LsuOp.getWidth, MatrixMemOp.getWidth).W)
    val store = Bool()
    // Scalar/RVV rd or matrix register index, zero-extended for matrix commands.
    val reg = UInt(5.W)
    // LSU retains its RVV width encoding; matrix uses its original log2(bytes).
    val elemWidth = UInt(3.W)
    val payload = UInt(payloadBits.W)

    def isMatrix: Bool = kind === MemoryIssueKind.MATRIX
    def isTma: Bool = kind === MemoryIssueKind.TMA
    def isLsu: Bool = kind === MemoryIssueKind.LSU
}

object MemoryIssueEntry {
    def fromLsu(uop: LsuUOp, p: Parameters): MemoryIssueEntry = {
        val entry = Wire(new MemoryIssueEntry(p))
        entry.kind := MemoryIssueKind.LSU
        entry.robAge := uop.robAge
        entry.addr := uop.addr(MemoryOrderTracker.AddressBits - 1, 0)
        entry.data := uop.data
        entry.op := uop.op.asUInt
        entry.store := uop.store
        entry.reg := uop.rd
        entry.elemWidth := uop.elemWidth.getOrElse(0.U)
        if (p.enableRvv) {
            val metadata = Wire(new RvvMemoryMetadata(p))
            metadata.sew := uop.sew.get
            metadata.vl := uop.vl.get
            metadata.wholeRegister := uop.wholeRegister.get
            metadata.maskOperation := uop.maskOperation.get
            metadata.emul_data := uop.emul_data.get
            metadata.nfields := uop.nfields.get
            entry.payload := metadata.asUInt
        } else {
            entry.payload := 0.U
        }
        entry
    }

    def toLsu(entry: MemoryIssueEntry, p: Parameters): LsuUOp = {
        val uop = Wire(new LsuUOp(p))
        uop.robAge := entry.robAge
        // Execution interfaces remain RV32; the queue stores a compact local address.
        uop.addr := entry.addr
        uop.data := entry.data
        uop.store := entry.store
        uop.rd := entry.reg
        uop.op := entry.op(LsuOp.getWidth - 1, 0).asTypeOf(LsuOp())
        if (p.enableRvv) {
            val metadataBits = (new RvvMemoryMetadata(p)).getWidth
            val metadata = entry.payload(metadataBits - 1, 0).asTypeOf(new RvvMemoryMetadata(p))
            uop.elemWidth.get := entry.elemWidth
            uop.sew.get := metadata.sew
            uop.vl.get := metadata.vl
            uop.wholeRegister.get := metadata.wholeRegister
            uop.maskOperation.get := metadata.maskOperation
            uop.emul_data.get := metadata.emul_data
            uop.nfields.get := metadata.nfields
        }
        uop
    }

    def fromMatrix(cmd: MatrixMemCmd, base: UInt, stride: UInt,
                   p: Parameters): MemoryIssueEntry = {
        val entry = Wire(new MemoryIssueEntry(p))
        entry.kind := MemoryIssueKind.MATRIX
        entry.robAge := cmd.robAge
        entry.addr := base(MemoryOrderTracker.AddressBits - 1, 0)
        // Normalize WHOLE here so execution and range checking use the same stride.
        entry.data := Mux(cmd.op.isOneOf(MatrixMemOp.LD_WHOLE, MatrixMemOp.ST_WHOLE),
            64.U(16.W), stride(15, 0))
        entry.op := cmd.op.asUInt
        entry.store := cmd.op.isOneOf(MatrixMemOp.ST_A, MatrixMemOp.ST_B,
            MatrixMemOp.ST_C, MatrixMemOp.ST_WHOLE, MatrixMemOp.ST_AT,
            MatrixMemOp.ST_BT, MatrixMemOp.ST_CT)
        entry.reg := cmd.reg
        entry.elemWidth := cmd.elemWidth
        entry.payload := cmd.shape.asUInt
        entry
    }

    def toMatrix(entry: MemoryIssueEntry, p: Parameters): MatrixMemExecReq = {
        val shapeBits = (new MatrixMemShape).getWidth
        val request = Wire(new MatrixMemExecReq(p))
        request.req.robAge := entry.robAge
        request.req.op := entry.op(MatrixMemOp.getWidth - 1, 0).asTypeOf(MatrixMemOp())
        request.req.reg := entry.reg(2, 0)
        request.req.elemWidth := entry.elemWidth(1, 0)
        request.req.shape := entry.payload(shapeBits - 1, 0).asTypeOf(new MatrixMemShape)
        request.base := entry.addr
        request.stride := entry.data(15, 0)
        request
    }

    def fromTma(cmd: TmaDispatchCommand, rs1: UInt, rs2: UInt,
                p: Parameters): MemoryIssueEntry = {
        val entry = Wire(new MemoryIssueEntry(p))
        entry.kind := MemoryIssueKind.TMA
        entry.robAge := cmd.robAge
        entry.addr := Cat(rs1(14, 0), 0.U(6.W))
        entry.data := rs2(27, 0)
        entry.payload := rs1(29, 15)
        // DDR -> DTCM writes local memory, despite being named a TMA load.
        entry.store := cmd.ddrToDtcm
        entry.op := 0.U
        entry.reg := 0.U
        entry.elemWidth := 0.U
        entry
    }

    def toTma(entry: MemoryIssueEntry, p: Parameters): TmaCommand = {
        val command = Wire(new TmaCommand(p))
        command.robAge := entry.robAge
        command.ddrToDtcm := entry.store
        command.dtcmLine := entry.addr(20, 6)
        command.descriptorLine := entry.payload(14, 0)
        command.strideLines := entry.data(9, 0)
        command.rows := entry.data(19, 10)
        command.rowBlocks := entry.data(27, 20)
        command
    }
}
