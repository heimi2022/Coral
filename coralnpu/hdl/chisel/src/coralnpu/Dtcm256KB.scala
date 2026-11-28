package coralnpu

import chisel3._
import chisel3.util.HasBlackBoxResource

// Ports are named and sized to match DTCM_256KB.sv.
class Dtcm256KBBlackBox extends BlackBox with HasBlackBoxResource {
  override def desiredName: String = "DTCM_256KB"

  val io = IO(new Bundle {
    val clock = Input(Clock())
    val reset = Input(Bool())
    val bank_enable0 = Input(UInt(4.W))
    val write0 = Input(Bool())
    val addr0 = Input(UInt(12.W))
    val wdata0 = Input(UInt(512.W))
    val wmask0 = Input(UInt(64.W))
    val ready0 = Output(Bool())
    val rvalid0 = Output(Bool())
    val rdata0 = Output(UInt(512.W))
    val valid1 = Input(Bool())
    val addr1 = Input(UInt(12.W))
    val ready1 = Output(Bool())
    val rvalid1 = Output(Bool())
    val rdata1 = Output(UInt(512.W))
    val valid2 = Input(Bool())
    val addr2 = Input(UInt(12.W))
    val wdata2 = Input(UInt(512.W))
    val wmask2 = Input(UInt(64.W))
    val ready2 = Output(Bool())
  })

  // Keep the compiler macro and both assembly levels with the emitted RTL.
  // The SV defaults select EMA=3, EMAW=1 and EMAS=0.
  addResource("hdl/verilog/sram/DTCM/DTCM_1024_16B.v")
  addResource("hdl/verilog/sram/DTCM/DTCM_1024_16B_sim.sv")
  addResource("hdl/verilog/sram/DTCM/DTCM_1024_64B.sv")
  addResource("hdl/verilog/sram/DTCM/DTCM_256KB.sv")
}

// Fixed 256 KiB memory with three logical ports and four single-port 64 KiB units.
// Addresses are 64-byte row indices, corresponding to local byte offset [17:6].
class Dtcm256KB extends Module {
  val io = IO(new Bundle {
    val write0 = Input(Bool())
    // Selects 16-byte slices; zero disables port 0.
    val bankEnable0 = Input(UInt(4.W))
    val addr0 = Input(UInt(12.W))
    val wdata0 = Input(UInt(512.W))
    val wmask0 = Input(UInt(64.W))
    val ready0 = Output(Bool())
    val rvalid0 = Output(Bool())
    val rdata0 = Output(UInt(512.W))
    // Matrix read port: always enables all four banks.
    val valid1 = Input(Bool())
    val addr1 = Input(UInt(12.W))
    val ready1 = Output(Bool())
    val rvalid1 = Output(Bool())
    val rdata1 = Output(UInt(512.W))
    // Matrix write port: all banks enabled, with per-byte write masks.
    val valid2 = Input(Bool())
    val addr2 = Input(UInt(12.W))
    val wdata2 = Input(UInt(512.W))
    val wmask2 = Input(UInt(64.W))
    val ready2 = Output(Bool())
  })

  private val sram = Module(new Dtcm256KBBlackBox)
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
}
