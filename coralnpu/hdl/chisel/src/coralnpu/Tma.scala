package coralnpu

import chisel3._
import chisel3.util.HasBlackBoxResource
import bus.AxiMasterIO

class TmaBlackBox(p: Parameters, dtcmBase: BigInt) extends BlackBox(Map(
    "ROB_AGE_W" -> (new RobAge(p)).getWidth,
    "DTCM_BASE" -> dtcmBase)) with HasBlackBoxResource {
  override def desiredName: String = "TMA"
  private val robAgeBits = (new RobAge(p)).getWidth
  val io = IO(new Bundle {
    val clk = Input(Clock())
    val rst_n = Input(Bool())
    val tma_valid_i = Input(Bool())
    val tma_ready_o = Output(Bool())
    val tma_rob_age_i = Input(UInt(robAgeBits.W))
    val tma_ddr_to_dtcm_i = Input(Bool())
    val tma_dtcm_line_i = Input(UInt(15.W))
    val tma_descriptor_line_i = Input(UInt(15.W))
    val tma_stride_lines_i = Input(UInt(10.W))
    val tma_rows_i = Input(UInt(10.W))
    val tma_row_blocks_i = Input(UInt(8.W))
    val dtcm_valid_o = Output(Bool())
    val dtcm_ready_i = Input(Bool())
    val dtcm_write_o = Output(Bool())
    val dtcm_addr_o = Output(UInt(15.W))
    val dtcm_wdata_o = Output(UInt(512.W))
    val dtcm_rvalid_i = Input(Bool())
    val dtcm_rdata_i = Input(UInt(512.W))
    val busy_o = Output(Bool())
    val done_valid_o = Output(Bool())
    val done_ready_i = Input(Bool())
    val done_illegal_o = Output(Bool())
    val done_fault_o = Output(Bool())
    val done_rob_age_o = Output(UInt(robAgeBits.W))
    val done_fault_addr_o = Output(UInt(32.W))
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
    val m_axi_rdata_i = Input(UInt(512.W))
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
    val m_axi_wdata_o = Output(UInt(512.W))
    val m_axi_wstrb_o = Output(UInt(64.W))
    val m_axi_wlast_o = Output(Bool())
    val m_axi_bvalid_i = Input(Bool())
    val m_axi_bready_o = Output(Bool())
    val m_axi_bid_i = Input(UInt(1.W))
    val m_axi_bresp_i = Input(UInt(2.W))
  })

  Seq("TMA.sv", "TMALoad.sv", "AxiReadBurstCtrl.sv").foreach { name =>
    addResource(s"hdl/verilog/utils/$name")
  }
  addResource("hdl/verilog/matrix/fifo.sv")
}

// 时钟和复位由 CoreAxi 提供，与 Core 共用；暂不处理搬运中复位或关钟。
class TmaWrapper(p: Parameters, dtcmBase: BigInt) extends Module {
  val io = IO(new Bundle {
    val core = Flipped(new TmaCoreIO(p))
    val dtcm = Flipped(new DtcmTmaIO)
    val axi = new AxiMasterIO(32, 512, 1)
  })
  val engine = Module(new TmaBlackBox(p, dtcmBase))
  engine.io.clk := clock
  engine.io.rst_n := !reset.asBool

  val loadCommand = io.core.command.bits.ddrToDtcm
  engine.io.tma_valid_i := io.core.command.valid && loadCommand
  io.core.command.ready := engine.io.tma_ready_o && loadCommand
  engine.io.tma_rob_age_i := io.core.command.bits.robAge.asUInt
  engine.io.tma_ddr_to_dtcm_i := loadCommand
  engine.io.tma_dtcm_line_i := io.core.command.bits.dtcmLine
  engine.io.tma_descriptor_line_i := io.core.command.bits.descriptorLine
  engine.io.tma_stride_lines_i := io.core.command.bits.strideLines
  engine.io.tma_rows_i := io.core.command.bits.rows
  engine.io.tma_row_blocks_i := io.core.command.bits.rowBlocks

  io.core.completion.valid := engine.io.done_valid_o
  io.core.completion.bits.robAge := engine.io.done_rob_age_o.asTypeOf(new RobAge(p))
  io.core.completion.bits.fault := engine.io.done_fault_o
  engine.io.done_ready_i := io.core.completion.ready

  io.dtcm.request.valid := engine.io.dtcm_valid_o
  io.dtcm.request.bits.write := engine.io.dtcm_write_o
  io.dtcm.request.bits.addr := engine.io.dtcm_addr_o
  io.dtcm.request.bits.data := engine.io.dtcm_wdata_o
  engine.io.dtcm_ready_i := io.dtcm.request.ready
  engine.io.dtcm_rvalid_i := io.dtcm.response.valid
  engine.io.dtcm_rdata_i := io.dtcm.response.bits

  io.axi.read.addr.valid := engine.io.m_axi_arvalid_o
  io.axi.read.addr.bits.defaults()
  io.axi.read.addr.bits.addr := engine.io.m_axi_araddr_o
  io.axi.read.addr.bits.prot := 0.U
  io.axi.read.addr.bits.cache := 2.U
  io.axi.read.addr.bits.id := engine.io.m_axi_arid_o
  io.axi.read.addr.bits.len := engine.io.m_axi_arlen_o
  io.axi.read.addr.bits.size := engine.io.m_axi_arsize_o
  io.axi.read.addr.bits.burst := engine.io.m_axi_arburst_o
  engine.io.m_axi_arready_i := io.axi.read.addr.ready
  engine.io.m_axi_rvalid_i := io.axi.read.data.valid
  engine.io.m_axi_rid_i := io.axi.read.data.bits.id
  engine.io.m_axi_rdata_i := io.axi.read.data.bits.data
  engine.io.m_axi_rresp_i := io.axi.read.data.bits.resp
  engine.io.m_axi_rlast_i := io.axi.read.data.bits.last
  io.axi.read.data.ready := engine.io.m_axi_rready_o

  io.axi.write.addr.valid := engine.io.m_axi_awvalid_o
  io.axi.write.addr.bits.defaults()
  io.axi.write.addr.bits.addr := engine.io.m_axi_awaddr_o
  io.axi.write.addr.bits.prot := 0.U
  io.axi.write.addr.bits.id := engine.io.m_axi_awid_o
  io.axi.write.addr.bits.len := engine.io.m_axi_awlen_o
  io.axi.write.addr.bits.size := engine.io.m_axi_awsize_o
  io.axi.write.addr.bits.burst := engine.io.m_axi_awburst_o
  engine.io.m_axi_awready_i := io.axi.write.addr.ready
  io.axi.write.data.valid := engine.io.m_axi_wvalid_o
  io.axi.write.data.bits.data := engine.io.m_axi_wdata_o
  io.axi.write.data.bits.strb := engine.io.m_axi_wstrb_o
  io.axi.write.data.bits.last := engine.io.m_axi_wlast_o
  engine.io.m_axi_wready_i := io.axi.write.data.ready
  engine.io.m_axi_bvalid_i := io.axi.write.resp.valid
  engine.io.m_axi_bid_i := io.axi.write.resp.bits.id
  engine.io.m_axi_bresp_i := io.axi.write.resp.bits.resp
  io.axi.write.resp.ready := engine.io.m_axi_bready_o
}
