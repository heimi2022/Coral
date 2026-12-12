// Copyright 2024 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

package coralnpu

import common.Fp32
import chisel3._
import chisel3.util._

class CsrInIO(p: Parameters) extends Bundle {
  val value = Input(Vec(p.csrInCount, UInt(32.W)))
}

class CsrOutIO(p: Parameters) extends Bundle {
  val value = Output(Vec(p.csrOutCount, UInt(32.W)))
}

class CsrInOutIO(p: Parameters) extends Bundle {
  val in = new CsrInIO(p)
  val out = new CsrOutIO(p)
}

class BranchTakenIO(p: Parameters) extends Bundle {
  val valid = Output(Bool())
  val value = Output(UInt(p.programCounterBits.W))
}

class RegfileLinkPortIO extends Bundle {
  val valid = Output(Bool())
  val value = Output(UInt(32.W))
}

class RegfileBusPortIO(p: Parameters) extends Bundle {
  val addr = Vec(p.instructionLanes, UInt(32.W))
  val data = Vec(p.instructionLanes, UInt(32.W))
}

// When `valid` as asserted, `addr` must remain constant
// until `ready` is fired.
class IBusIO(p: Parameters) extends Bundle {
  // Control Phase.
  val valid = Output(Bool())
  val ready = Input(Bool())
  val addr = Output(UInt(p.fetchAddrBits.W))
  // Read Phase.
  val rdata = Input(UInt(p.fetchDataBits.W))
  // Fault information.
  val fault = Input(Valid(new FaultInfo(p)))
}

class FetchInstruction(p: Parameters) extends Bundle {
  val addr = UInt(p.programCounterBits.W)
  val inst = UInt(p.instructionBits.W)
  val brchFwd = Bool()
}

class FetchIO(p: Parameters) extends Bundle {
  val lanes = Vec(p.instructionLanes, Decoupled(new FetchInstruction(p)))
}

abstract class FetchUnit(p: Parameters) extends Module {
  val io = IO(new Bundle {
    val csr = new CsrInIO(p)
    val debug_pc = Flipped(Valid(UInt(p.fetchAddrBits.W)))
    val ibus = new IBusIO(p)
    val inst = new FetchIO(p)
    val branch = Flipped(Vec(p.instructionLanes, new BranchTakenIO(p)))
    val linkPort = Flipped(new RegfileLinkPortIO)
    val iflush = Flipped(new IFlushIO(p))
    val pc = UInt(p.fetchAddrBits.W)
    val fault = Output(Valid(UInt(32.W)))
  })
}

abstract class SRAM128(addrWidth: Int) extends BlackBox {
  val io = IO(new Bundle {
    val clock = Input(Clock())
    val enable = Input(Bool())
    val write = Input(Bool())
    val addr = Input(UInt(addrWidth.W))
    val wdata = Input(UInt(128.W))
    val wmask = Input(UInt(16.W))
    val rdata = Output(UInt(128.W))
  })
}

class FaultInfo(p: Parameters) extends Bundle {
  val write = Bool()
  val addr = UInt(p.programCounterBits.W)
  val epc = UInt(p.programCounterBits.W)
}

// LSU/外部数据总线只报告访存类型和地址；异常 PC 由 ROB 按槽位查询得到。
class MemoryFaultInfo(p: Parameters) extends Bundle {
  val write = Bool()
  val addr = UInt(p.programCounterBits.W)
}

class DBusIO(p: Parameters, bank: Boolean = false) extends Bundle {
  // Control Phase.
  val valid = Output(Bool())
  val ready = Input(Bool())
  val write = Output(Bool())
  val addr = Output(UInt((p.lsuAddrBits - (if (bank) 1 else 0)).W))
  val adrx = Output(UInt((p.lsuAddrBits - (if (bank) 1 else 0)).W))
  val size = Output(UInt(p.dbusSize.W))
  val wdata = Output(UInt(p.lsuDataBits.W))
  val wmask = Output(UInt((p.lsuDataBits / 8).W))
  // Read Phase.
  val rdata = Input(UInt(p.lsuDataBits.W))
}

class EBusIO(p: Parameters) extends Bundle {
  val dbus = new DBusIO(p)
  val internal = Output(Bool())
  val fault = Flipped(Valid(new MemoryFaultInfo(p)))
}

class IFlushIO(p: Parameters) extends Bundle {
  val valid = Output(Bool())
  val pcNext = Output(UInt(32.W))
  val ready = Input(Bool())
}

class DFlushIO(p: Parameters) extends Bundle {
  val valid = Output(Bool())
  val ready = Input(Bool())
  val all = Output(Bool()) // all=0, see io.dbus.addr for line address.
  val clean = Output(Bool()) // clean and flush
}

class RetirementBufferDebugIO(p: Parameters) extends Bundle {
  val inst = Vec(
    p.retirementLanes,
    Valid(new Bundle {
      // 压缩退休仅报告逻辑年龄；逐条 PC/指令由验证端的派发记录还原。
      val age = new RobAge(p)
      val compressed = Bool()
      val pc = UInt(32.W)
      val inst = UInt(32.W)
      val idx = UInt(p.retirementBufferIdxWidth.W)
      val data = if (p.enableRvv) UInt(p.rvvVlen.W) else UInt(32.W)
      val vecWrites = Option.when(p.enableRvv)(
        Vec(
          8,
          Valid(new Bundle {
            val data = UInt(p.rvvVlen.W)
            val idx = UInt(5.W)
          })
        )
      )
      val trap = Bool()
    })
  )
}

// Debug signals for HDL development.
class DebugIO(p: Parameters) extends Bundle {
  val en = Output(UInt(4.W))
  val addr = Vec(p.instructionLanes, UInt(32.W))
  val inst = Vec(p.instructionLanes, UInt(32.W))
  val cycles = Output(UInt(32.W))

  val dbus = Valid(new Bundle {
    val addr = UInt(32.W)
    val wdata = UInt(p.axi2DataBits.W)
    val write = Bool()
  })

  val dispatch = Vec(
    p.instructionLanes,
    new Bundle {
      val instFire = Bool()
      val robAge = new RobAge(p)
      val instAddr = UInt(32.W)
      val instInst = UInt(32.W)
    }
  )

  val regfile = new Bundle {
    // At decode time, what registers the instructions will write to.
    val writeAddr = Vec(p.instructionLanes, Valid(UInt(5.W)))
    // Writeback to the register file.
    val writeData = Vec(
      p.instructionLanes + 2,
      Valid(new Bundle {
        val addr = UInt(5.W)
        val data = UInt(32.W)
      })
    )
  }

  val float = Option.when(p.enableFloat)(new Bundle {
    // Decode
    val writeAddr = Valid(UInt(5.W))
    // Execute
    val writeData = Vec(
      2,
      Valid(new Bundle {
        val addr = UInt(32.W)
        val data = UInt(32.W)
      })
    )
  })

  val rb = Output(new RetirementBufferDebugIO(p))
}

class RegfileReadDataIO extends Bundle {
  val valid = Output(Bool())
  val data = Output(UInt(32.W))
}

class RegfileWriteAddrIO extends Bundle {
  val valid = Input(Bool())
  val addr = Input(UInt(5.W))
}

class RegfileWriteDataIO extends Bundle {
  val addr = Input(UInt(5.W))
  val data = Input(UInt(32.W))
}

class VectorWriteDataIO(p: Parameters) extends Bundle {
  val addr = Input(UInt(5.W))
  val data = Input(UInt(p.lsuDataBits.W))
  val uop_pc = Input(UInt(32.W))
  val last_uop_valid = Input(Bool())
}

class FabricIO(p: Parameters) extends Bundle {
  val readDataAddr = Output(Valid(UInt(p.axi2AddrBits.W)))
  val readData = Input(Valid(UInt(p.axi2DataBits.W)))
  val writeDataAddr = Output(Valid(UInt(p.axi2AddrBits.W)))
  val writeDataBits = Output(UInt(p.axi2DataBits.W))
  val writeDataStrb = Output(UInt((p.axi2DataBits / 8).W))
  val writeResp = Input(Bool())
}

// Dispatch metadata; MemoryIssueUnit captures the scalar register operands.
class TmaDispatchCommand(p: Parameters) extends Bundle {
  val robAge = new RobAge(p)
  val ddrToDtcm = Bool()
}

class TmaCommand(p: Parameters) extends Bundle {
  val robAge = new RobAge(p)
  val ddrToDtcm = Bool()
  // Absolute byte address >> 6; restore the aligned address by appending six zeros.
  val dtcmLine = UInt(15.W)
  // Absolute byte address >> 6; no scalar-region base is added.
  val descriptorLine = UInt(15.W)
  val strideLines = UInt(10.W)
  val rows = UInt(10.W)
  val rowBlocks = UInt(8.W)
}

// TMA 假定 DDR 无错误，只返回完成命令的 ROB 年龄。
class TmaCompletion(p: Parameters) extends Bundle {
  val robAge = new RobAge(p)
}

// Viewed from Core: submit commands and receive completion notifications.
class TmaCoreIO(p: Parameters) extends Bundle {
  val command = Decoupled(new TmaCommand(p))
  val completion = Flipped(Decoupled(new TmaCompletion(p)))
}

object CsrOp extends ChiselEnum {
  val CSRRW = Value
  val CSRRS = Value
  val CSRRC = Value
}

class CsrCmd extends Bundle {
  val addr = UInt(5.W)
  val index = UInt(12.W)
  val rs1 = UInt(5.W)
  val op = CsrOp()
}

class FRegfileRead extends Bundle {
  val valid = Input(Bool())
  val addr = Input(UInt(5.W))
  val data = Output(new Fp32)
}

class FRegfileWrite extends Bundle {
  val valid = Input(Bool())
  val addr = Input(UInt(5.W))
  val data = Input(new Fp32)
}

class CoreDMIO(p: Parameters) extends Bundle {
  val debug_req = Input(Bool())
  val resume_req = Input(Bool())
  val csr = Input(Valid(new CsrCmd))
  val csr_rs1 = Input(UInt(32.W))
  val csr_rd = Output(Valid(UInt(32.W)))
  val scalar_rd = Flipped(Decoupled(new RegfileWriteDataIO))
  val scalar_rs = new Bundle {
    val idx = Input(UInt(5.W))
    val data = Output(UInt(32.W))
  }
  val float_rd = Option.when(p.enableFloat)(new FRegfileWrite)
  val float_rs = Option.when(p.enableFloat)(new FRegfileRead)
  val debug_mode = Output(Bool())
}

class CsrTraceIO(p: Parameters) extends Bundle {
  val valid = Bool()
  val addr = UInt(12.W)
  val data = UInt(32.W)
}

class FaultManagerOutput extends Bundle {
  val mepc = UInt(32.W)
  val mtval = UInt(32.W)
  val mcause = UInt(32.W)
  val decode = Bool()
}


object MatrixCfgOp extends ChiselEnum {
    val SET_M = Value
    val SET_K = Value
    val SET_N = Value
}

class MatrixCfgCmd(p: Parameters) extends Bundle {
    val robAge = new RobAge(p)
    val op = MatrixCfgOp()
    val value = UInt(8.W)
}

class CsrMatrixIO(p: Parameters) extends Bundle {
    // To Csr from MatrixCore
    val xmsat_set = Input(Valid(Bool()))
    val xmfflags_set = Input(Valid(UInt(5.W)))

    // From Csr to MatrixCore
    val mtilem = Output(UInt(8.W))
    val mtilen = Output(UInt(8.W))
    val mtilek = Output(UInt(8.W))
    val xmxrm = Output(UInt(2.W))
    val xmfrm = Output(UInt(3.W))
    val xmsaten = Output(Bool())
}

