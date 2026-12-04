package coralnpu

import chisel3._
import chisel3.util._
import chisel3.util.HasBlackBoxResource

class DtcmTmaRequest extends Bundle {
  val write = Bool()
  // Local 64-byte row index across both matrix and scalar DTCM regions.
  val addr = UInt(15.W)
  val data = UInt(512.W)
  val mask = UInt(64.W)
}

class DtcmTmaIO extends Bundle {
  val request = Flipped(Decoupled(new DtcmTmaRequest))
  // Read data returns one cycle after an accepted read; writes have no response.
  val response = Valid(UInt(512.W))
}

// Ports are named and sized to match DTCM_1MB.sv.
class Dtcm1MBBlackBox extends BlackBox with HasBlackBoxResource {
  override def desiredName: String = "DTCM_1MB"

  val io = IO(new Bundle {
    val clock = Input(Clock())
    val reset = Input(Bool())
    val bank_enable0 = Input(UInt(4.W))
    val write0 = Input(Bool())
    val addr0 = Input(UInt(15.W))
    val wdata0 = Input(UInt(512.W))
    val wmask0 = Input(UInt(64.W))
    val ready0 = Output(Bool())
    val rvalid0 = Output(Bool())
    val rdata0 = Output(UInt(512.W))
    val valid1 = Input(Bool())
    val addr1 = Input(UInt(14.W))
    val ready1 = Output(Bool())
    val rvalid1 = Output(Bool())
    val rdata1 = Output(UInt(512.W))
    val valid2 = Input(Bool())
    val addr2 = Input(UInt(14.W))
    val wdata2 = Input(UInt(512.W))
    val wmask2 = Input(UInt(64.W))
    val ready2 = Output(Bool())
    val valid3 = Input(Bool())
    val write3 = Input(Bool())
    val addr3 = Input(UInt(15.W))
    val wdata3 = Input(UInt(512.W))
    val wmask3 = Input(UInt(64.W))
    val ready3 = Output(Bool())
    val rvalid3 = Output(Bool())
    val rdata3 = Output(UInt(512.W))
  })

  // Keep the compiler macro and both assembly levels with the emitted RTL.
  // The SV defaults select EMA=3, EMAW=1 and EMAS=0.
  addResource("hdl/verilog/sram/DTCM/DTCM_1024_16B.v")
  addResource("hdl/verilog/sram/DTCM/DTCM_1024_16B_sim.sv")
  addResource("hdl/verilog/sram/DTCM/DTCM_1024_64B.sv")
  addResource("hdl/verilog/sram/DTCM/DTCM_256KB.sv")
  addResource("hdl/verilog/sram/DTCM/DTCM_4096_64B.sv")
  addResource("hdl/verilog/sram/DTCM/sram_4096_16B.v")
  addResource("hdl/verilog/sram/DTCM/sram_4096_16B_sim.sv")
  addResource("hdl/verilog/sram/DTCM/DTCM_1MB.sv")
}

// 1 MiB matrix region plus one scalar-only 64 KiB unit.
// Port 0 uses local byte offset [20:6]; matrix ports use [19:6].
class Dtcm1MB extends Module {
  val io = IO(new Bundle {
    val write0 = Input(Bool())
    // Selects 16-byte slices; zero disables port 0.
    val bankEnable0 = Input(UInt(4.W))
    val addr0 = Input(UInt(15.W))
    val wdata0 = Input(UInt(512.W))
    val wmask0 = Input(UInt(64.W))
    val ready0 = Output(Bool())
    val rvalid0 = Output(Bool())
    val rdata0 = Output(UInt(512.W))
    // Matrix read port: always enables all four banks.
    val valid1 = Input(Bool())
    val addr1 = Input(UInt(14.W))
    val ready1 = Output(Bool())
    val rvalid1 = Output(Bool())
    val rdata1 = Output(UInt(512.W))
    // Matrix write port: all banks enabled, with per-byte write masks.
    val valid2 = Input(Bool())
    val addr2 = Input(UInt(14.W))
    val wdata2 = Input(UInt(512.W))
    val wmask2 = Input(UInt(64.W))
    val ready2 = Output(Bool())
    // One 64-byte read/write port for TMA, including the scalar-only region.
    val tma = new DtcmTmaIO
  })

  private val sram = Module(new Dtcm1MBBlackBox)
  sram.io.clock := clock
  sram.io.reset := reset.asBool
  sram.io.bank_enable0 := io.bankEnable0
  sram.io.write0 := io.write0
  sram.io.addr0 := io.addr0
  sram.io.wdata0 := io.wdata0
  sram.io.wmask0 := io.wmask0
  io.ready0 := sram.io.ready0
  io.rvalid0 := sram.io.rvalid0
  io.rdata0 := sram.io.rdata0
  sram.io.valid1 := io.valid1
  sram.io.addr1 := io.addr1
  io.ready1 := sram.io.ready1
  io.rvalid1 := sram.io.rvalid1
  io.rdata1 := sram.io.rdata1
  sram.io.valid2 := io.valid2
  sram.io.addr2 := io.addr2
  sram.io.wdata2 := io.wdata2
  sram.io.wmask2 := io.wmask2
  io.ready2 := sram.io.ready2
  sram.io.valid3 := io.tma.request.valid
  sram.io.write3 := io.tma.request.bits.write
  sram.io.addr3 := io.tma.request.bits.addr
  sram.io.wdata3 := io.tma.request.bits.data
  sram.io.wmask3 := io.tma.request.bits.mask
  io.tma.request.ready := sram.io.ready3
  io.tma.response.valid := sram.io.rvalid3
  io.tma.response.bits := sram.io.rdata3
}
