package coralnpu.matrix

import chisel3._
import chisel3.util.HasBlackBoxResource
import coralnpu.{CoralMemoryMap, Parameters, RobAge}
import bus.AxiMasterIO
class MatrixCoreBlackBox(p: Parameters) extends BlackBox(Map(
    "ROB_AGE_W" -> (new RobAge(p)).getWidth,
    "DTCM_BASE" -> CoralMemoryMap(p.itcmSizeKBytes, p.dtcmSizeKBytes).dtcmBase))
    with HasBlackBoxResource {
  override def desiredName: String = "MatrixCore"
  private val robAgeBits = (new RobAge(p)).getWidth

  val io = IO(new Bundle {
    val clk = Input(Clock())
    val rst_n = Input(Bool())

    val matmul_valid_i = Input(Bool())
    val matmul_ready_o = Output(Bool())
    val matmul_rob_age_i = Input(UInt(robAgeBits.W))
    val matmul_op_i = Input(UInt(2.W))
    val matmul_ms1_i = Input(UInt(3.W))
    val matmul_ms2_i = Input(UInt(3.W))
    val matmul_md_i = Input(UInt(3.W))

    val zero_valid_i = Input(Bool())
    val zero_ready_o = Output(Bool())
    val zero_rob_age_i = Input(UInt(robAgeBits.W))
    val zero_md_i = Input(UInt(3.W))
    val zero_reg_count_i = Input(UInt(3.W))

    val mem_valid_i = Input(Bool())
    val mem_ready_o = Output(Bool())
    val mem_rob_age_i = Input(UInt(robAgeBits.W))
    val mem_op_i = Input(UInt(4.W))
    val mem_reg_i = Input(UInt(3.W))
    val mem_elem_width_i = Input(UInt(2.W))
    val mem_base_i = Input(UInt(32.W))
    val mem_stride_i = Input(UInt(32.W))
    val mem_rows_i = Input(UInt(8.W))
    val mem_cols_i = Input(UInt(8.W))

    val cfg_m_i = Input(UInt(32.W))
    val cfg_k_i = Input(UInt(32.W))
    val cfg_n_i = Input(UInt(32.W))
    val cfg_xmsaten_i = Input(Bool())

    val busy_o = Output(Bool())
    val done_valid_o = Output(Bool())
    val done_is_mem_o = Output(Bool())
    val done_illegal_o = Output(Bool())
    val done_rob_age_o = Output(UInt(robAgeBits.W))

    val xmsat_set_valid_o = Output(Bool())
    val xmsat_set_bits_o = Output(Bool())

    val dtcm_read_valid_o = Output(Bool())
    val dtcm_read_ready_i = Input(Bool())
    val dtcm_read_addr_o = Output(UInt(12.W))
    val dtcm_rvalid_i = Input(Bool())
    val dtcm_rdata_i = Input(UInt(512.W))
    val dtcm_write_valid_o = Output(Bool())
    val dtcm_write_ready_i = Input(Bool())
    val dtcm_write_addr_o = Output(UInt(12.W))
    val dtcm_write_data_o = Output(UInt(512.W))
    val dtcm_write_mask_o = Output(UInt(64.W))

    // STORE 暂时保留 512-bit AXI；LOAD 已改用 DTCM，AXI 读口不再发请求。
    val m_axi_arvalid_o = Output(Bool())
    val m_axi_arready_i = Input(Bool())
    val m_axi_arid_o = Output(UInt(1.W))
    val m_axi_araddr_o = Output(UInt(32.W))
    val m_axi_arlen_o = Output(UInt(8.W))
    val m_axi_arsize_o = Output(UInt(3.W))
    val m_axi_arburst_o = Output(UInt(2.W))
    val m_axi_rvalid_i = Input(Bool())
    val m_axi_rready_o = Output(Bool())
    val m_axi_rid_i = Input(UInt(1.W))
    val m_axi_rdata_i = Input(UInt(p.matrixAxiDataBits.W))
    val m_axi_rresp_i = Input(UInt(2.W))
    val m_axi_rlast_i = Input(Bool())
    val m_axi_awvalid_o = Output(Bool())
    val m_axi_awready_i = Input(Bool())
    val m_axi_awid_o = Output(UInt(1.W))
    val m_axi_awaddr_o = Output(UInt(32.W))
    val m_axi_awlen_o = Output(UInt(8.W))
    val m_axi_awsize_o = Output(UInt(3.W))
    val m_axi_awburst_o = Output(UInt(2.W))
    val m_axi_wvalid_o = Output(Bool())
    val m_axi_wready_i = Input(Bool())
    val m_axi_wdata_o = Output(UInt(p.matrixAxiDataBits.W))
    val m_axi_wstrb_o = Output(UInt((p.matrixAxiDataBits / 8).W))
    val m_axi_wlast_o = Output(Bool())
    val m_axi_bvalid_i = Input(Bool())
    val m_axi_bready_o = Output(Bool())
    val m_axi_bid_i = Input(UInt(1.W))
    val m_axi_bresp_i = Input(UInt(2.W))

  })

  addResource("hdl/verilog/matrix/sram_sp.sv")
  addResource("hdl/verilog/matrix/sram_sp_1x2048B.sv")
  addResource("hdl/verilog/matrix/sram_sp_1x4096B.sv")
  addResource("hdl/verilog/matrix/sram_sp_1x128B.sv")
  addResource("hdl/verilog/matrix/sram_sp_1x64B.sv")
  addResource("hdl/verilog/matrix/sram_sp_4x32B.sv")
  addResource("hdl/verilog/matrix/MatrixDma.sv")
  addResource("hdl/verilog/matrix/MatrixDmaStore.sv")
  addResource("hdl/verilog/matrix/MatrixReadDataProcess.sv")
  addResource("hdl/verilog/matrix/MatrixCore.sv")
  Seq(
    "MatrixDmaLoad.sv", "fifo.sv",
    "ABMatrixReg.sv", "ABScaleReg.sv", "CMatrixReg.sv",
    "pe_ctrl.sv", "matmul_tiling.sv", "pe_array.sv", "pe_ws.sv",
    "FPPA.sv", "accumulaters.sv", "fp32_add.sv", "DW01_add.sv",
    "sram_sp_2x32B.sv", "sram_sp_32x32B.sv", "sram_sp_64x1B.sv"
  ).foreach(name => addResource(s"hdl/verilog/matrix/$name"))
}

class MatrixCoreWrapper(p: Parameters) extends Module {
  val io = IO(new Bundle {
    val core = new MatrixCoreIO(p)
    val dtcm = new MatrixDtcmIO
    val axi = new AxiMasterIO(32, p.matrixAxiDataBits, 1)
  })

  val matrixCore = Module(new MatrixCoreBlackBox(p))

  matrixCore.io.clk := clock
  matrixCore.io.rst_n := !reset.asBool

  matrixCore.io.matmul_valid_i := io.core.cmd.valid
  matrixCore.io.matmul_rob_age_i := io.core.cmd.bits.robAge.asUInt
  matrixCore.io.matmul_op_i := io.core.cmd.bits.op.asUInt
  matrixCore.io.matmul_ms1_i := io.core.cmd.bits.ms1
  matrixCore.io.matmul_ms2_i := io.core.cmd.bits.ms2
  matrixCore.io.matmul_md_i := io.core.cmd.bits.md
  io.core.cmd.ready := matrixCore.io.matmul_ready_o

  matrixCore.io.zero_valid_i := io.core.zero.valid
  matrixCore.io.zero_rob_age_i := io.core.zero.bits.robAge.asUInt
  matrixCore.io.zero_md_i := io.core.zero.bits.md
  matrixCore.io.zero_reg_count_i := io.core.zero.bits.regCount
  io.core.zero.ready := matrixCore.io.zero_ready_o

  matrixCore.io.mem_valid_i := io.core.mem.valid
  matrixCore.io.mem_rob_age_i := io.core.mem.bits.req.robAge.asUInt
  matrixCore.io.mem_op_i := io.core.mem.bits.req.op.asUInt
  matrixCore.io.mem_reg_i := io.core.mem.bits.req.reg
  matrixCore.io.mem_elem_width_i := io.core.mem.bits.req.elemWidth
  matrixCore.io.mem_base_i := io.core.mem.bits.base
  matrixCore.io.mem_stride_i := io.core.mem.bits.stride
  matrixCore.io.mem_rows_i := io.core.mem.bits.req.shape.rows
  matrixCore.io.mem_cols_i := io.core.mem.bits.req.shape.cols
  io.core.mem.ready := matrixCore.io.mem_ready_o

  matrixCore.io.cfg_m_i := io.core.cmd.bits.tile.m
  matrixCore.io.cfg_k_i := io.core.cmd.bits.tile.k
  matrixCore.io.cfg_n_i := io.core.cmd.bits.tile.n
  matrixCore.io.cfg_xmsaten_i := io.core.csr.xmsaten

  io.core.status.busy := matrixCore.io.busy_o
  io.core.status.done := matrixCore.io.done_valid_o
  io.core.status.doneIsMemory := matrixCore.io.done_is_mem_o
  io.core.status.illegal := matrixCore.io.done_illegal_o
  io.core.status.doneRobAge := matrixCore.io.done_rob_age_o.asTypeOf(new RobAge(p))

  io.core.csr.xmsat_set.valid := matrixCore.io.xmsat_set_valid_o
  io.core.csr.xmsat_set.bits := matrixCore.io.xmsat_set_bits_o
  io.core.csr.xmfflags_set.valid := false.B
  io.core.csr.xmfflags_set.bits := 0.U(5.W)

  io.dtcm.read.valid := matrixCore.io.dtcm_read_valid_o
  io.dtcm.read.bits := matrixCore.io.dtcm_read_addr_o
  matrixCore.io.dtcm_read_ready_i := io.dtcm.read.ready
  matrixCore.io.dtcm_rvalid_i := io.dtcm.response.valid
  matrixCore.io.dtcm_rdata_i := io.dtcm.response.bits
  io.dtcm.write.valid := matrixCore.io.dtcm_write_valid_o
  io.dtcm.write.bits.addr := matrixCore.io.dtcm_write_addr_o
  io.dtcm.write.bits.data := matrixCore.io.dtcm_write_data_o
  io.dtcm.write.bits.mask := matrixCore.io.dtcm_write_mask_o
  matrixCore.io.dtcm_write_ready_i := io.dtcm.write.ready

  // STORE retains its separate AXI master until the write-path migration.
  io.axi.write.addr.valid := matrixCore.io.m_axi_awvalid_o
  io.axi.write.addr.bits.addr := matrixCore.io.m_axi_awaddr_o
  io.axi.write.addr.bits.prot := 0.U
  io.axi.write.addr.bits.id := matrixCore.io.m_axi_awid_o
  io.axi.write.addr.bits.len := matrixCore.io.m_axi_awlen_o
  io.axi.write.addr.bits.size := matrixCore.io.m_axi_awsize_o
  io.axi.write.addr.bits.burst := matrixCore.io.m_axi_awburst_o
  io.axi.write.addr.bits.lock := 0.U
  io.axi.write.addr.bits.cache := 0.U
  io.axi.write.addr.bits.qos := 0.U
  io.axi.write.addr.bits.region := 0.U
  matrixCore.io.m_axi_awready_i := io.axi.write.addr.ready

  io.axi.write.data.valid := matrixCore.io.m_axi_wvalid_o
  io.axi.write.data.bits.data := matrixCore.io.m_axi_wdata_o
  io.axi.write.data.bits.strb := matrixCore.io.m_axi_wstrb_o
  io.axi.write.data.bits.last := matrixCore.io.m_axi_wlast_o
  matrixCore.io.m_axi_wready_i := io.axi.write.data.ready

  matrixCore.io.m_axi_bvalid_i := io.axi.write.resp.valid
  matrixCore.io.m_axi_bid_i := io.axi.write.resp.bits.id
  matrixCore.io.m_axi_bresp_i := io.axi.write.resp.bits.resp
  io.axi.write.resp.ready := matrixCore.io.m_axi_bready_o

  io.axi.read.addr.valid := matrixCore.io.m_axi_arvalid_o
  io.axi.read.addr.bits.addr := matrixCore.io.m_axi_araddr_o
  io.axi.read.addr.bits.prot := 0.U
  io.axi.read.addr.bits.id := matrixCore.io.m_axi_arid_o
  io.axi.read.addr.bits.len := matrixCore.io.m_axi_arlen_o
  io.axi.read.addr.bits.size := matrixCore.io.m_axi_arsize_o
  io.axi.read.addr.bits.burst := matrixCore.io.m_axi_arburst_o
  io.axi.read.addr.bits.lock := 0.U
  io.axi.read.addr.bits.cache := 0.U
  io.axi.read.addr.bits.qos := 0.U
  io.axi.read.addr.bits.region := 0.U
  matrixCore.io.m_axi_arready_i := io.axi.read.addr.ready

  matrixCore.io.m_axi_rvalid_i := io.axi.read.data.valid
  matrixCore.io.m_axi_rdata_i := io.axi.read.data.bits.data
  matrixCore.io.m_axi_rid_i := io.axi.read.data.bits.id
  matrixCore.io.m_axi_rresp_i := io.axi.read.data.bits.resp
  matrixCore.io.m_axi_rlast_i := io.axi.read.data.bits.last
  io.axi.read.data.ready := matrixCore.io.m_axi_rready_o
}
