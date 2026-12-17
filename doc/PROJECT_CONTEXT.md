# 项目上下文

## 项目背景

工程位于 `/home/wjj/2-NPU/coralnpu`，基于 CoralNPU 构建包含标量、向量、矩阵和 TMA 的处理器。

当前主要目标是将经过功能和 GEMM 性能验证的硬件交给 Synopsys Design Compiler 综合，评估 28 nm 工艺下的面积和 500 MHz 时序。

主要设计组成如下。

```text
MatrixCoreMini_ITCM64KB_DTCM1088KBAxi
└── MatrixCoreMini_ITCM64KB_DTCM1088KB
    ├── SCore
    │   └── 标量执行、访存发射、CROB、浮点等
    ├── RvvCoreShim → RvvCore
    │   └── 向量执行
    └── MatrixCoreWrapper → MatrixCore
        └── 矩阵执行
```

当前综合选择内部顶层 `MatrixCoreMini_ITCM64KB_DTCM1088KB`。

ITCM 已扩展到 64 KiB，DTCM 配置为 1088 KiB。其中矩阵数据区域按四个 256 KiB 块使用，另有标量专用区域。

## 已完成工作

### TMA 搬运通路

TMA Load、Store 已完成实现、系统接入及相关功能验证。

- 命令队列集中在 `TMA.sv`。
- 描述符读取和 Load、Store 执行由顶层状态机协调。
- DTCM 绝对地址到本地行号的转换集中在 `TMA.sv`。
- Load 使用 64B 对齐的数据通路，默认支持 8 个读 burst 在途。
- Store 支持最多 4 个写 burst 在途。
- 当前按单命令执行，命令内部允许多个 burst 在途。
- 完成通知通过握手保持到消费端接收。
- 按用户要求，当前 TMA 实现假设 DDR 无异常。
- TMA 与 Core 使用共同的时钟和复位。

访存顺序管理已支持 TMA。单条 TMA 在 Tracker 中同周期分配两个槽位，分别跟踪数据范围和描述符读取范围，避免给所有 Tracker 项增加第二套范围存储。

地址范围检查已调整为左闭右开语义。

### 矩阵转置存储

已实现 `mscte32` 对应的 `ST_CT` 地址范围检查和执行路径。

转置缓冲使用两组 SRAM，每组由 16 个 `64×32bit` 单端口 bank 组成。数据经过数制转换后进入缓冲。

- 普通 `ST_C` 使用浅 FIFO 控制，流式写出。
- `ST_CT` 使用条带填充、乒乓缓冲和转置读出。
- `fifo_mode_i=1` 表示普通 FIFO 模式。
- `fifo_mode_i=0` 表示转置模式。
- 控制逻辑合并在 `transpose_buffer.sv`。
- `transpose_buffer.sv` 已移至矩阵 RTL 目录。

### 矩阵寄存器存储

矩阵寄存器已逐步替换为 SRAM compiler 生成的宏。

- `ABMatrixReg.sv` 使用 `AB_Reg_64_32B.sv`，由两个 `Matrix_Reg_64_16B` 宏拼接。
- `CMatrixReg.sv` 使用 `C_Reg_64_64B.sv`，由四个相同宏拼接。
- `ABScaleReg.sv` 使用触发器实现。
- 旧矩阵 SRAM 行为模型已清理。

### CROB

当前参数如下。

| 项目 | 当前配置 |
| --- | --- |
| PROB 段数 | 16 |
| 每段物理表项 | 4 |
| PROB 总表项 | 64 |
| LROB 表项 | 64 |
| 逻辑指令容量 | 256 |
| 逻辑年龄宽度 | 9 bit |
| 最大退休宽度 | 16 |

执行单元使用稳定的逻辑年龄，通过 LROB 的 SID 映射定位 PROB。物理段复用不会改变在途指令的逻辑身份。

PROB 保存详细指令和完成状态，LROB 保留有效位、压缩位和 SID。满足完成、控制流和异常条件的完整段可以释放 PROB，并由 LROB 保持逻辑顺序。

架构寄存器状态回滚仍未实现。

### GEMM 软件和测试

已开展 `M=N=512`、`K=128～8192` 的 GEMM 功能和性能测试，使用 DRAMsim3 时序模型，目标 DDR 带宽为 32 GB/s。

软件共用部分整理到以下位置。

```text
coralnpu/sw/lib/gemm/
```

对外提供 DDR GEMM 接口，内部按尺寸选择分块策略。按用户要求，库中不增加参数合法性检查。

较大 K 使用 `M=N=256`、`K=256` 分块，输入在 DTCM 块 0、1 之间乒乓覆盖，C 保持在矩阵寄存器中累加，完成后写入 DTCM 并搬回 DDR。

历史利用率依赖具体软件调度和硬件配置，后续引用时需要同时保留测试版本与统计口径。

## 关键技术决策

### 综合文件组织

硬件生成采用分文件 RTL，综合输入由 `synth.f` 管理，压缩包按综合用途整理。

本地综合目录如下。

```text
/home/wjj/2-NPU/NPU/MatrixCoreMini_ITCM64KB_DTCM1088KBAxi/3-SYN
```

生成 RTL 所在目录如下。

```text
/home/wjj/2-NPU/NPU/MatrixCoreMini_ITCM64KB_DTCM1088KBAxi/MatrixCoreMini_ITCM64KB_DTCM1088KBAxi_rtl
```

`core.tcl` 从 `synth.f` 读入文件，已取消手工追加六个 `.svh` 的方式。

当前分析命令如下。

```tcl
if {![analyze -format sverilog -define {SYNTHESIS VLEN_128} $rtl_files]} {
    error "RTL analysis failed; stopping before elaborate."
}
elaborate $TOP_MODULE
current_design $TOP_MODULE
link
```

### 验证信息与功能信息

RVVI 逐条追踪接口已移除，`RetirementBuffer` 内部保存的标量、浮点写回值副本已删除。完成状态仍通过完成事件、目标寄存器或逻辑年龄等信息判断。

向量退休所需的 `uop_pc`、`last_uop_valid` 保留。

- 正常退休相关字段由 `RVV_RETIRE_META` 管理。
- 追踪辅助字段由 `RVV_TRACE_META` 管理。
- 综合脚本不定义 `TB_SUPPORT`。

关闭 `TB_SUPPORT` 时，正常硬件功能应完整保留。

### 综合稳定性基线

本地脚本已采用以下设置。

```tcl
set_host_options -max_cores 1
compile_ultra -area_high_effort_script -no_autoungroup
```

已去掉 `compile_ultra` 的 `-retime`。脚本后续仍保留 `optimize_registers`，需要结合后续运行结果继续评估。

用户自行运行服务器综合，助手通过用户粘贴的日志协助定位。

## 未解决问题

### 本地 DC 综合崩溃

本地 DC 版本为 `V-2023.12-SP5`。

曾通过 `analyze`、`elaborate`、`link`，随后在 `compile_ultra` 的 Pass 1 Mapping 阶段出现以下信息。

```text
Processing 'RetirementBuffer'
dcfarm: detected bad exit
dcfarm: destroying parent process due to child fatal
```

崩溃前日志显示可用 RAM 为 0 GB。机器内存约 8 GiB，设计规模约 67 万叶单元、12 万时序单元。

内存压力和优化复杂度是当前怀疑方向，具体根因尚未确认。去掉 `-retime`、限制单核后的完整综合结果仍待确认。

### ROB 的 500 MHz 时序

当前约束周期为 2 ns，setup uncertainty 为 0.25 ns，还需考虑寄存器时序开销和布线延迟。

`RetirementBuffer` 使用寄存器保存状态，同时包含较大的单周期组合网络。

- 完成事件与各物理槽位匹配。
- 从物理 SID 反查所属 LROB 段。
- 查找逻辑后继并检查控制流。
- 16 路退休窗口选择 PROB 内容。
- 计算退休数量、异常处理和段压缩释放。

部分退休判断直接使用本周期的 `resultUpdate`，完成更新与退休决策之间存在组合连接。

当前尚无完成综合和布局布线后的时序报告，500 MHz 可行性待测。流水化、减少反向扫描和调整退休宽度均处于讨论阶段。

### 服务器 `$clog2` 兼容性

服务器报告以下错误。

```text
cf_math_pkg.sv
$clog2( non-constant expression )
VER-720
```

对应代码如下。

```systemverilog
function automatic integer unsigned idx_width (
    input integer unsigned num_idx
);
    return (num_idx > 32'd1) ? unsigned'($clog2(num_idx)) : 32'd1;
endfunction
```

已提供兼容改法，使用固定 32 次循环计算 `num_idx-1` 的有效位数，保持 `max(1, ceil(log2(num_idx)))` 语义。

该改法供用户在服务器应用，服务器验证结果待确认。本地源码尚未应用这一兼容修改。生成包使用外部 `common_cells` 资源，后续持久修复需要处理实际资源来源。

### 服务器类型参数兼容性

最新服务器错误如下。

```text
Aligner.sv
Syntax error at or near token 'type'
VER-294
```

对应模块声明如下。

```systemverilog
module Aligner #(type T=logic [7:0], parameter N=8)
```

服务器脚本已明确使用 `-format sverilog`。服务器 DC 的具体版本尚未获得，类型参数支持情况待确认。

已讨论将 `Aligner` 的类型参数替换为 `DATA_W` 位宽参数，并同步修改实例化。

- `RvvFrontEnd.sv` 的 `.T(RVVCmd)` 改为 `.DATA_W($bits(RVVCmd))`。
- 生成的 `Aligner_*.sv` wrapper 改为传入实际数据位宽。
- 若修改源工程，需要同步修改 `common/Aligner.scala` 的 wrapper 生成模板。

这些改动尚未实施或验证。`MultiFifo.sv`、`RvvCore.sv` 等文件也使用类型参数，可能需要统一兼容处理。

### 异常恢复能力

当前执行结果会写入架构寄存器，缺少通用旧值恢复或 RAT 回滚机制。CROB 的异常识别和清理路径仍需与完整架构状态恢复能力区分评估。

寄存器重命名和回滚留待后续设计。

## 下一步计划

1. 获取服务器 DC 启动日志中的完整版本，确认能否与本地 `V-2023.12-SP5` 对齐。
2. 确认 `idx_width()` 替换后的实际分析结果。
3. 根据服务器工具支持情况，处理 `Aligner` 及相关类型参数实例，保持所有调用端一致。
4. 将验证通过的服务器兼容修改同步回源码、外部依赖补丁或生成流程。
5. 使用去掉 `-retime`、限制单核的脚本完成综合，确认两个 SRAM 宏均成功链接。
6. 检查综合日志、峰值内存、面积、时序和未解析引用。
7. 根据实际关键路径决定 CROB 优化方式，并重新运行功能与 GEMM 性能回归。
