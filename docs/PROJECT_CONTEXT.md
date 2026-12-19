# CoralNPU 项目交接

更新于 2026-12-19。仓库根目录为 `/home/wjj/2-NPU`，Bazel 工作区为 `coralnpu/`。本次核对基于 Git 提交 `3b57ff940` 及当前未提交的 RTL 和测试修改。仅检出该提交无法复现下述全部改动。

**当前目标是用最新 RTL 在服务器上复跑 28 nm、500 MHz 的整核 DC 综合。** 上一轮报告有两条 setup 路径的 slack 均为 −0.12 ns。对应 RTL 已修改，尚无新报告证明时序收敛。

| 交接时核对的对象 | 本地实际状态 | 下次综合前的操作 |
| --- | --- | --- |
| `scalar/MemoryIssueUnit.scala` | `tmaOutstanding` 为 4 位，`tmaActive` 仅由计数器产生 | 以当前工作树为准 |
| `bazel-bin` 中的同名 ZIP | `MemoryIssueUnit.sv` 仍为 3 位 | 重新构建 ZIP |
| 本地 `1-RTL/MemoryIssueUnit.sv` | 仍为 9 位，忙信号含当拍发射握手 | 从同一份新包更新 RTL 和 `flist.v` |
| 本地 `3-SYN/scripts/core.tcl` | `TOP_MODULE` 为 `pe_array` | 复现整核报告时选择下述内部顶层，确认服务器脚本的实际设置 |

## 1. 项目背景

工程基于 CoralNPU，集成标量、浮点、RVV、矩阵计算和 TMA 搬运。当前阶段关注 GEMM 正确性、脉动阵列利用率、综合面积和 500 MHz 时序。ITCM 为 64 KiB，DTCM 为 1088 KiB，按 64 KiB 标量区和四个 256 KiB 矩阵数据块使用。

```text
MatrixCoreMini_ITCM64KB_DTCM1088KBAxi          生成包对应的 AXI 顶层
├── MatrixCoreMini_ITCM64KB_DTCM1088KB        之前整核 DC 报告的顶层
│   ├── SCore                                Dispatch、CROB、访存发射、LSU
│   ├── RvvCoreShim → RvvCore                向量执行
│   └── MatrixCoreWrapper → MatrixCore       矩阵计算、矩阵 DMA、PE 阵列
└── TmaWrapper → TMA                         DDR 与 DTCM 之间的数据搬运
```

整核内部顶层包含 TMA 发射和完成接口。完整 TMA 引擎由外层 AXI 设计接入。比较不同报告时需注明顶层、工艺角、库、时钟约束和 RTL 版本。

## 2. 已完成工作与关键技术决策

### 2.1 CROB 与退休

- PROB 为 16 段 × 4 项，共 64 个物理表项。LROB 为 64 段 × 4 项，逻辑容量 256 条。逻辑年龄为 8 位索引加 1 位环绕标志。
- 执行单元持有稳定的逻辑年龄，LROB 通过 SID 映射到 PROB。满足完成、控制流和异常条件的整段可释放物理存储，由 LROB 保持逻辑顺序。
- 最大退休宽度从 16 降为 **4 条/周期**，缩小单拍选择和退休判断的组合逻辑。旧测试中首拍退休 13 条的固定预期已改为按实际退休窗口检查。退休宽度变化不改变逻辑容量。
- 已移除 RVVI 逐条追踪及 ROB 内标量、浮点写回值副本。保留 RVV 正常退休需要的 `uop_pc` 和 `last_uop_valid`。区分 `RVV_RETIRE_META` 和 `RVV_TRACE_META`，综合不依赖 `TB_SUPPORT`。

### 2.2 访存发射和忙碌状态

`MemoryIssueQueue` 和 `MemoryOrderTracker` 各有 16 个槽。LSU、MatrixDMA、TMA 共用发射队列和顺序跟踪，执行端彼此独立。地址重叠检查采用左闭右开区间 `[start, end)`。

- **延迟压缩**。当拍出队只记录 `holeValid/holeIndex`，新指令从当前 `count` 对应的位置追加。下一拍跳过空洞并压紧。例如当前有 5 条且无旧空洞，即使本拍发射一条，新指令仍从槽 5 写起。该机制适用于三类执行端。
- **MatrixDmaLoad**。从 `busy_o` 中移除当拍 `cmd_push`。发射当拍由上游队列和 Scoreboard 覆盖，之后由 FIFO、执行、读返回和完成状态接续，缩短到 Dispatch 的反馈路径。
- **TMA**。最终采用 4 位 `tmaOutstanding`，发射加一、完成减一，同时发生保持不变。发射直接使用 `io.tmaIssue.ready`，无 7 条上限、额外的 `tmaReady` 门控或 `tmaBusy` 寄存器。
- `io.tmaActive := tmaOutstanding =/= 0.U`。保留 `fire` 对计数器的更新，删除它对忙信号的直接组合影响。当前没有空队列入队直通发射，故发射当拍 `pending` 必为真，下一拍由计数器接续。若将来增加直通发射，需重新检查 `memoryActive`、Fence、WFI 和取指异常的等待条件。

### 2.3 TMA 通路和容量

- `TMA.sv` 负责命令 FIFO、描述符读取、地址转换和 Load/Store 调度。命令 FIFO 深度 8，`tma_ready_o = !cmd_fifo_full`。引擎按单命令执行，命令内允许多个 burst 在途，默认读 8、写 4。Load 数据按 64 B 对齐。完成通知保持到握手，共用 Core 时钟和复位。
- 每条 TMA 在 Tracker 同时占用两个槽，分别记录数据区间和描述符读取区间。16 个槽最多容纳 8 条 TMA，其他访存或已预留项会减少可用槽位。登记和发射是两个阶段，`tmaOutstanding` 只计已发射未完成命令。
- 4 位可以表示 0～8 的全部状态。若改变 Tracker 深度或每条命令的槽位需求，需要重新计算上限。命令 FIFO 深度、Tracker 容量和 DDR burst 并发度分别约束不同环节。

### 2.4 LSU 和 RVV 地址通路

- `LsuV2` 只有一个活动 Slot。16 个字节通道分别保存地址、有效位和数据，同一条 128 bit 数据行的访问可合并，每拍最多发出一笔总线请求。支持标量及 RVV 连续、步长、索引、分段和掩码访存。
- `baseAddr`、`segmentBaseAddr`、16 路 `addrs` 和 `elemStride` 都为 **21 位**，读返回行号为 17 位。负步长按补码低位参与运算。外部 RV32 接口保持不变。
- 接收指令时初始化字段基址。写回推进字段时加 `1.U << segmentShift`，切换寄存器组时更新组基址。地址生成阶段直接使用已寄存的 `segmentBaseAddr + offset(i)`，避免同拍串联字段乘法和完整地址加法。
- **软件负责保证每个有效字节的地址合法**。LSU 使用低 21 位，窗口为 `0x00000000～0x001FFFFF`，具体可用区域由存储映射决定。高位截断或跨界可能别名到本地存储。已撤销新增的队列越界位、步长饱和与逐字节越界保护，保留原有 ITCM 写异常和外部总线错误处理。DDR 搬运交给 TMA。

### 2.5 矩阵存储和 GEMM

- `mscte32` 对应 `ST_CT`，已实现地址范围检查和转置写出。`transpose_buffer.sv` 采用两组 SRAM，每组 16 个 64 × 32 bit 单端口 bank。普通 `ST_C` 使用浅 FIFO 流式写出，`ST_CT` 使用条带填充、乒乓缓冲和转置读出。两种模式的 `fifo_mode_i` 分别为 1 和 0。
- `ABMatrixReg.sv` 经 `AB_Reg_64_32B.sv` 拼接两个 `Matrix_Reg_64_16B` 宏，`CMatrixReg.sv` 经 `C_Reg_64_64B.sv` 拼接四个宏。`ABScaleReg.sv` 使用触发器。
- GEMM 库位于 `coralnpu/sw/lib/gemm/`，接口由调用者保证参数合法。历史测试覆盖 M=N=512、K=128～8192，使用 DRAMsim3，目标 DDR 带宽 32 GB/s。较大 K 使用 256 × 256 × 256 分块，输入在 DTCM 块 0、1 间乒乓覆盖，C 保持在矩阵寄存器中累加，最后写回 DTCM 并搬至 DDR。

## 3. 验证记录

| 验证阶段 | 已有结果 | 覆盖范围 |
| --- | --- | --- |
| LSU 取消额外越界保护后 | Scalar 62/62，RVV 访存 19/19 | 正、零、负步长，分段、索引、掩码和整寄存器访存等 |
| TMA 4 位计数且移除握手反馈 | TMA Queue 10/10，TMA Core 4/4，Memory Issue 24/24 | 反压、完成释放、地址依赖、Fence 等待及退休 |
| 临时 Verilator 满载测试 | 通过 | 8 条在途时第 9 条等待，完成一条后再发射，最后计数清零 |

上述结果来自不同阶段。TMA 曾短暂改成 3 位并限制到 7 条，随后恢复到通过 38 项回归的 4 位版本。**恢复后没有重新运行测试**。临时满载测试未加入仓库。旧的 LSU 越界异常测试不再适用于当前软件约定。

复跑 TMA 和访存发射回归可使用以下命令。

```bash
cd /home/wjj/2-NPU/coralnpu
bazel test //hdl/chisel/src/coralnpu:coralnpu_tma_queue_tests \
  //hdl/chisel/src/coralnpu:coralnpu_tma_core_tests \
  //hdl/chisel/src/coralnpu:coralnpu_memory_issue_tests \
  --jobs=3 --local_test_jobs=2 --test_output=errors --test_timeout=1800
```

## 4. 交付 RTL 和运行 DC

### 4.1 生成压缩包

```bash
cd /home/wjj/2-NPU/coralnpu
bazel build //hdl/chisel/src/coralnpu:MatrixCoreMini_ITCM64KB_DTCM1088KBAxi.zip
zip=bazel-bin/hdl/chisel/src/coralnpu/MatrixCoreMini_ITCM64KB_DTCM1088KBAxi.zip
unzip -tq "$zip"
unzip -p "$zip" MemoryIssueUnit.sv | grep -E 'reg.*tmaOutstanding;|assign io_tmaActive'
unzip -p "$zip" flist.v | head
```

检查 `tmaOutstanding` 为 `[3:0]`，`io_tmaActive` 只对计数值做归约或。生成逻辑位于 `coralnpu/hdl/chisel/src/coralnpu/Core.scala`。ZIP 默认包含分文件 RTL、头文件和 `flist.v`，无需单独构建文件清单，也不再使用 `syn.f` 或 `synth.f`。

### 4.2 部署与综合

综合工程位于 `/home/wjj/2-NPU/NPU/MatrixCoreMini_ITCM64KB_DTCM1088KBAxi/`。从同一份 ZIP 部署以下文件，保留包内相对路径。

```text
1-RTL/                     全部 RTL 和 .svh 头文件
3-SYN/flist.v              包内生成的清单
3-SYN/scripts/core.tcl     顶层、分析、综合及报告
3-SYN/scripts/constraint_core.tcl
```

从 `3-SYN/` 启动 DC。`flist.v` 定义 `SYNTHESIS`、`VLEN_128`，用相对路径引用 `../1-RTL/`。保留搜索路径，否则 `rvv_backend.svh` 内按文件名引用的 `rvv_backend_define.svh` 可能触发 `VER-41`。

以下是复现整核综合时需核对的脚本片段，保留原有库初始化和时序约束加载。

```tcl
set TOP_MODULE MatrixCoreMini_ITCM64KB_DTCM1088KB
lappend search_path [file normalize ../1-RTL]
analyze -format sverilog ./flist.v
elaborate $TOP_MODULE
current_design $TOP_MODULE
link
```

本地启用 `compile_ultra -area_high_effort_script -no_autoungroup`，未启用 `-retime`，`optimize_registers` 已注释。`set hlo_resource_allocation area` 位于该次编译之后，不能据此认定该轮已按此设置优化。服务器由项目负责人运行 DC，需以该次实际脚本和日志为准。

## 5. 未解决问题与历史报告

### 5.1 两条待复测的 setup 路径

上轮整核报告的周期为 2.00 ns，setup uncertainty 为 0.25 ns，时钟网络为 ideal。下表是修改前的报告值，单位为 ns。

| 起点 → 终点 | 到达 | 要求 | Slack | 本轮对应修改 |
| --- | ---: | ---: | ---: | --- |
| `lsu/slot_vectorLoop_segment_curr_reg_0_` → `lsu/slot_addrs_6_reg_31_` | 1.85 | 1.73 | −0.12 | 字段基址提前寄存、地址缩至 21 位 |
| `memoryIssue/queue/holeValid_reg` → `retirement_buffer/slotValid_50_reg` | 1.86 | 1.74 | −0.12 | 移除 `tmaIssue.fire` 到 `tmaActive` 的直接组合反馈 |

第二条路径经 `rangeEnd[14]`（0.73）、`tracker.issue`（0.87）、`tmaActive`（0.89）、`Dispatch.lsuActive`（0.91）、RVV 握手、`jalFault_3`（1.07）和 `mcause[0]`（1.10）进入 ROB。新版本应复查是否出现其他反馈路径。原 LSU 第 31 位终点消失也不能证明 500 MHz 达标。

### 5.2 综合环境和结果口径

- 历史整核报告的 Total cell area 为 1,112,545.892143 库面积单位，Total area 为 undefined。该记录不代表当前版本布局面积。PE 单独综合和整核报告分开归档，比较能效时同时记录频率、有效运算量、活动率来源和功耗范围。
- 本地 DC `V-2023.12-SP5` 曾在 RetirementBuffer 映射时出现 `dcfarm: detected bad exit`，当时可用 RAM 显示为 0 GB。内存压力是可能原因，尚未确认。服务器后续已产出综合报告。
- 服务器历史问题包括 `cf_math_pkg.sv` 的 `$clog2` 非常量表达式（VER-720）和 `Aligner.sv` 类型参数（VER-294）。若新包复现，核对 DC 版本、外部 common_cells 来源及服务器补丁。若改用位宽参数，需同步修改实例和 `common/Aligner.scala` 生成模板。
- 本地时钟采用 ideal network，I/O 延迟与负载设置在约束脚本中处于注释状态。检查服务器实际约束覆盖和未约束路径。DC 结果不能替代布局布线后的时序签核。

### 5.3 架构边界

当前 TMA 假设 DDR 无异常。CROB 能识别异常并清理相关状态，但架构寄存器旧值恢复和通用 RAT 回滚仍未实现。软件需遵守 LSU 本地地址约定，异常恢复与地址保护能力需单独评估。

## 6. 下一步计划

1. **固定交付版本**。保存当前工作树差异，重建并核对 4 位 ZIP。确认服务器使用同包 RTL、清单、正确顶层和 SRAM 库，检查 `link` 与 `check_design` 的未解析引用。
2. **复跑整核 DC**。保持可比的工艺角、库和 2 ns 约束，收集 `*_qor.rpt`、`*_timing_max_path.rpt`、`*_timing_min_path.rpt`、`*_constraint_all_violators.rpt` 和 `*_mapped_area.rpt`。对比 WNS、TNS、违例端点数和面积。
3. **按新报告决定优化方向**。先检查上述两条旧路径，再看 LSU 步长与行选择、Tracker 地址比较、Dispatch 反馈和 ROB 异常处理。保留 4 路退休与 4 位 TMA 基线，避免多项改动混在一次时序比较中。
4. **补齐最终版本回归**。复跑 TMA、访存、Scalar 和 RVV 测试。使用 `tests/cocotb/BUILD` 中的 `matrix_tma_dramsim3_gemm_itcm64` 套件复测 K=256 和 K=2048，分别记录正确性、总周期、稳态 PE 利用率和端到端利用率。当前没有最终版本稳态 100% 的实测结论。
