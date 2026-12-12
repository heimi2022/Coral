# 899.703 MAC/cycle 波形分析

> 本文保留旧矩阵 AXI 路径的分析记录。文中的 `run_matrix_gemm_wave.sh`
> 已删除；当前 DDR GEMM 使用 `tests/cocotb/run_tma_dramsim3_gemm.sh`。

分析日期：2026-10-18。输入产物目录为
`/tmp/coral_matrix_gemm_512_after_899/`。
本次只增加分析脚本和记录，没有改 GEMM 的发射顺序或 RTL。

## 结论

当前主要损失在 N/M 分组边界。每个完整 N group 内的 8 条 MATMUL
已经连续输入激活，组内的 K tile 切换没有断流。

512x128x512 的运算包含 16 个 N group，每组复用一块 M tile，计算
四块 N tile，沿 K 执行两轮。每组有 32 个内部 32x32 block，连续输入
2048 拍激活。全部 512 个 block 共输入 32768 拍。

| 指标 | 本次观测 |
|---|---:|
| 从 execute_from 到 halted | 37295 周期 |
| 逻辑 MAC 数 | 33554432 |
| Logical MACs/cycle | 899.7032309961121 |
| 相对 32x32 阵列 1024 MAC/cycle 的端到端比值 | 87.86% |
| MatrixCore 接收 / 完成 MATMUL | 128 / 128 |
| MatrixCore 接收未完成峰值 | 3 |
| 激活读取 / 返回有效拍 | 32768 / 32768 |
| PE 权重读取有效拍 | 16384 |
| AXI 读 / 写 beat | 10560 / 16384 |
| MATMUL valid=1、ready=0 的拍数 | 0 |
| MatrixCore 访存 valid=1、ready=0 的拍数 | 15 |

激活输入有效拍不是全阵列所有 PE 的忙闲信号。停止输入后的数据仍会
经过阵列和累加器。这里用输入空档定位调度边界，不把每一拍输入空档
都解释成整片 PE 空闲，也不把 CPU 停顿拍数直接当成可节省周期。

## 时间分解

| 区间 | 次数 | 每次周期 | 合计周期 |
|---|---:|---:|---:|
| 首次激活前的启动、首批加载和 PE 装权 | 1 | 446 | 446 |
| 有效激活输入 | 16 | 2048 | 32768 |
| 同一 M tile 内切换 N group | 7 | 124 | 868 |
| 最后一次同一 M tile 内切换 N group | 1 | 128 | 128 |
| 切换 M tile | 7 | 394 | 2758 |
| 最后一次激活输入结束到 CPU halted | 1 | 327 | 327 |
| 总计 | | | 37295 |

除启动和收尾外，输入空档集中在 15 个分组边界。组内的 496 对相邻
block 起点间隔全部恰好为 64 拍，说明组内没有输入气泡。

各组恢复计算前都重新装入第一块 PE 权重，32 拍乘 16 组共 512 拍；
其它 PE 权重加载都与激活输入重叠。输入空档中控制器处于 Idle 的
总计 4000 拍。另外启动阶段有 10 个周期尚无 pe_ctrl 时钟上升沿，
5 个时钟采样点复位未释放。因此总时间也可核对为：

```text
32768 激活输入 + 512 单独装权 + 4000 控制器 Idle + 15 启动 = 37295
```

## M tile 边界的具体等待

以 M=0..63 切换到 M=64..127 为例，时间单位为 ns，仿真时钟周期
为 1.25 ns。这些时间用于波形定位，不表示综合后的工作频率。

| 时间 ns | 事件 |
|---|---|
| 5527.50 | 当前组最后一条 MATMUL C3 发射 |
| 5553.75 | 下一 M tile 的 A0 scale load 已被 DMA 接收 |
| 5667.50 | 下一 M tile 的 A0 payload 和 scale 均已完成 |
| 5728.75 | 下一组 B1 scale load 已被 DMA 接收 |
| 5843.75 | 下一组 B1 payload 和 scale 均已完成 |
| 5995.00 | 当前组最后一拍激活输入结束，进入输入空档 |
| 6041.25 | 当前 MATMUL C3 完成，同拍发射 STORE C3，PC=0x404 |
| 6043.75 | DMA 接收 STORE C3 |
| 6128.75 | CPU 到达 PC=0x568，ROB 剩余空间为 0 |
| 6387.50 | STORE C3 完成 |
| 6388.75 | PC=0x568 的 ROB 满等待结束 |
| 6442.50 | 下一组 MATMUL C0 才发射，PC=0x210 |
| 6487.50 | 下一组开始输入激活 |

下一组 A/B 在 5843.75 ns 已经就绪，比旧组激活输入结束还早。
因此这处空档不能归因于 A/B 没有预取。

程序仍先通过旧组 STORE C3，再走 N/M 循环收尾和下一 M tile 的
地址初始化。反汇编显示 0x518..0x5ec 存在大量地址重建、常量装入
以及栈读写。ROB 满时停在 0x568 的 `lui`；这一指令本身不依赖 C。
波形在 7 次 M tile 切换中，都观察到此处连续 208 拍 ROB 满。
该区间 DMA load 不忙，store 忙；STORE C3 完成后下一拍 ROB 恢复空间。

394 拍可以按事件间隔分为：

```text
37 拍：旧组停止输入后，等待 C3 MATMUL 完成并发射 STORE C3
321 拍：STORE C3 发射到下一组 MATMUL C0 发射
        其中包括 208 拍 ROB 满等待及标量准备
36 拍：下一组 MATMUL 接收到第一拍激活输入，含 32 拍 PE 装权
```

同一 M tile 内换 N group 时，中间这段通常只有 51 拍，故为
37+51+36=124 拍。它仍在等旧组 STORE C3 能够发射，但不需要等
该 STORE 完成：第一次 N 边界的下一条 MATMUL 在 3390.00 ns 已发射，
此时 STORE C3 仍在运行。这与 M 边界的 ROB 容量间接阻塞需要区分。

## 951 基线之前的软件优化方向

保留已经验证的组内 A0/A2、B1/B2/B3/B1 和 B3/B0/B1/B3 顺序。
优先减少 M 边界重复的地址初始化和栈读写，把完整形状的分组循环
组织得更紧凑，减少 STORE C3 后、下一条 MATMUL 前的标量指令。

另一项候选优化是让下一组首条 MATMUL C0 在旧组 STORE C3 阻塞
发射前进入命令队列。需要保持旧 C0 的 STORE 已被正确排序，且不得
为此提前覆盖当前 C2/C3 仍使用的 A/B；M/N/K 形状变化的尾块也不能
越过仍使用旧维度的 STORE。该方案已实现，大矩阵验证结果见后文
975.817 一节。

当前没有证据要求扩大 MatrixCore FIFO。ROB 满只在特定软件顺序下
形成跨 M 边界的损失，也不能直接把所有 ROB 满计数当成扩容收益。

## ROB 64 项对比结果

2026-10-18，`/tmp/coral_matrix_gemm_512_rob64_wave/` 的同一 GEMM
功能校验通过，命令接收与完成检查也通过。软件调度未改变。

| 指标 | ROB 48 | ROB 64 |
|---|---:|---:|
| 总周期 | 37295 | 37212 |
| Logical MACs/cycle | 899.703 | 901.710 |
| MatrixCore 接收未完成 MATMUL 峰值 | 3 | 3 |
| 同一 M tile 换 N group 空档 | 124（最后一次 128） | 124（最后一次 128） |
| 换 M tile 空档 | 394 | 384 |
| 每次换 M tile 的 ROB 满等待 | 208 | 198 |
| ROB 满时的 PC | 0x568 | 0x5a8 |
| 最后激活结束到 halted | 327 | 314 |

总计节省 `7*10+13=83` 周期，吞吐提升约 0.223%。有效激活仍为
32768 拍，组内仍无断流；AXI 读写量和命令数量不变。全程 CPU
队头 ROB 满计数从 2574 降到 1386 拍，但减少的等待大多原本与
有效计算重叠，不能将其直接解释成端到端收益。

第一次 M 边界，STORE C3 仍于 6041.25 ns 发射、6387.50 ns 完成。
ROB 64 配置在 6141.25 ns 到达 PC=0x5a8，随后仍满等 198 拍。
下一组 MATMUL C0 接收由 6442.50 ns 提前到 6430.00 ns，激活恢复
由 6487.50 ns 提前到 6475.00 ns。新增槽位让更多标量准备先执行，
但没有覆盖到下一条 MATMUL，因而仍被旧 STORE 的顺序退休挡住。

当前优先方向仍是压缩 M 边界的软件地址准备和栈读写，或讨论跨组
首条计算与旧 STORE C3 的发射排序。此结果不支持继续盲目扩大 ROB，
也不意味着完整 Scala/标量/RVV 回归和综合时序已经验证。

64 项波形已生成 `gemm_performance_profile.json` 和
`gemm_performance_samples.csv.gz`，存放在本节对应的产物目录下。

## 软件循环优化后的 951.035 结果

2026-10-18，保持 ROB 64 项，将 M/N 两层软件遍历合并为分组循环，
并在循环外判断完整分块形状。GEMM 矩阵指令顺序不变，RTL 不变。
产物目录 `/tmp/coral_matrix_gemm_512_flat_group_wave/` 的功能、命令
握手和分析计数均校验通过；未据此推定其它尺寸已完成本轮 RTL 回归。

| 指标 | 优化前 ROB 64 | 软件优化后 ROB 64 |
|---|---:|---:|
| 总周期 | 37212 | 35282 |
| Logical MACs/cycle | 901.710 | 951.035 |
| 端到端 MAC/cycle / 1024 | 88.06% | 92.87% |
| 同 M 换 N group（通常） | 124 | 117 |
| 最后一次同 M 换 N group | 128 | 109 |
| 换 M tile | 384 | 125 |
| 启动到首次激活 | 446 | 398 |
| 最后激活到 halted | 314 | 313 |
| CPU 队头 ROB 满计数（含与计算重叠） | 1386 | 0 |
| 接收未完成 MATMUL 峰值 | 3 | 3 |

总共节省 1930 周期，吞吐提升 5.47%。时间严格分解为：

```text
398 启动 + 32768 激活输入 + 7*117 同 M 边界
         + 7*125 换 M 边界 + 109 最后同 M 边界 + 313 收尾 = 35282
```

全部 16 组仍各连续输入 2048 拍激活，512 个内部 block 和 128 条
MATMUL 均完整完成。AXI 读 10560 beat、写 16384 beat；激活输入
32768 拍、PE 权重读取 16384 拍均不变。本轮 MATMUL 命令入口和
MatrixCore DMA 命令入口的 valid&&!ready 计数均为 0。

剩余常规输入空档由三个事件间隔构成：

```text
37 拍：旧组停止输入到 C3 MATMUL 完成，同拍发射 STORE C3
44 拍：STORE C3 发射到下一组 MATMUL 接收（换 M 时为 52 拍）
36 拍：下一组 MATMUL 接收到首次激活，含 32 拍 PE 装权
```

第一次 M 边界在 5917.50 ns 开始输入空档，5963.75 ns 旧 C3
完成并发射 STORE C3，6028.75 ns 下一组 MATMUL C0 接收，
6073.75 ns 恢复激活输入。该段没有 ROB 满等待，也没有等待旧
STORE C3 完成才发射下一 MATMUL。

这一基线之后的组间发射优化已单独记录在下一节；本节的 951.035
数据仍保持为优化前基线，不能与下一节的实验结果混用。

新目录中已有 `gemm_performance_profile.json` 和独立的
`gemm_performance_samples.csv.gz`，无需重跑仿真即可重复分析。

## 下一组 C0 提前发射后的 975.817 结果

在 951.035 MAC/cycle 版本上，仅调整 GEMM 软件调度，不修改 RTL。
当当前组和下一组都是完整四块 N tile、K 是 64 的整数倍，且两组
属于同一 M tile 时，发射顺序改为：

```text
当前组最终 K tile：
MMACC C0
MMACC C1 -> STORE C0
MMACC C2 -> STORE C1
MMACC C3
LOAD 下一组 A0 / scale
LOAD 下一组 B1 / scale
MZERO C0 -> MMACC 下一组 C0 的第一个 K tile
STORE 当前组 C2
STORE 当前组 C3
下一组从 C1 继续第一个 K tile，跳过已经发射的 C0
```

旧 C0 的 STORE 已先于下一组 MZERO C0 发射，同寄存器的依赖交由
scoreboard 排序。提前发射不是跳过 C0 的写回，也不改变总 MMACC、
清零或 STORE 数量。即使 K 只有一块，下一组 C0 也只计算一次。

本节的 975.817 实测只覆盖同一 M tile 内的组间提前发射。随后软件
调度又扩展为：跨 M tile 时，只要当前和下一组的 `tile_m` 相同，也
允许提前下一组 C0；只有遇到较短的 M 尾块，才恢复先发射旧 C2/C3
STORE、再改变 M 维度的顺序。N 尾组和 K 尾块继续使用原有通用路径。

主机调度模型通过 347 种尺寸，检查输出、padding、指令数量以及
下一组 C0 是否实际出现在旧 C2/C3 STORE 之前。此模型同步执行
矩阵操作，不验证 RTL 时序、反压或硬件累加舍入。

2026-10-18，以下目录中的 512x128x512 波形和 metrics 已完成输出
校验，profile 的周期、激活拍数和 AXI beat 核对通过。此结果只代表
这个大矩阵用例，不替代尾块及反压用例的独立 RTL 验证。

| 指标 | 951.035 基线 | 下一组 C0 提前发射 |
|---|---:|---:|
| 总周期 | 35282 | 34386 |
| Logical MACs/cycle | 951.035 | 975.817 |
| 端到端 MAC/cycle / 1024 | 92.87% | 95.29% |
| 同 M 换 N group 输入空档 | 通常 117 | 0 |
| 换 M tile 输入空档 | 125 | 129 |
| 启动到首次激活 | 398 | 402 |
| 最后激活到 halted | 313 | 313 |
| 接收未完成 MATMUL 峰值 | 3 | 3 |

减少 896 周期，吞吐提升 2.61%。16 个 N group 现在连成 8 段，
每个 M tile 的两组连续输入 4096 拍激活。512 个内部 block 的
相邻起点间距为 504 次 64 拍和 7 次 193 拍，即仅跨 M 边界存在
129 拍空档。时间分解为：

```text
402 启动 + 32768 激活输入 + 7*129 跨 M 边界 + 313 收尾 = 34386
```

每次跨 M 边界的 129 拍可按事件分成：37 拍等待旧 C3 MMACC
完成并发射 STORE C3，56 拍到下一组 C0 MATMUL 接收，以及
36 拍到激活恢复（包含 32 拍 PE 装权）。第一次边界对应的时间为
5785.00、5831.25、5901.25、5946.25 ns。下一组 C0 已在旧
STORE C3 进行时发射，并未等待该 STORE 完成。

AXI 读 10560 beat、写 16384 beat，128 条 MATMUL、64 条清零和
64 条 STORE 数量不变。MatrixCore 的 MATMUL 和访存命令入口
均未观测到 valid&&!ready；CPU 仍有与计算重叠的 ROB 满等待，
不能将该计数直接当成端到端损失。

随后实施的等行数跨 M 扩展已完成本大矩阵用例的 RTL 仿真验证，
实测见下一节。主机模型同时覆盖同 M 和等行数跨 M 两种情况；
较短 M 尾块仍在旧 STORE 发射后改变硬件行数配置。

复现命令：

```bash
bash tests/cocotb/run_matrix_gemm_wave.sh \
  /tmp/coral_matrix_gemm_512_next_c0_overlap_wave
```

## 等行数跨 M 提前 C0 后的 1002.223 结果

2026-10-18，`/tmp/coral_matrix_gemm_512_cross_m_c0_overlap_wave/`
中的 512x128x512 用例通过输出校验、矩阵命令握手校验和波形 profile
核对。仅扩展软件调度：当前组和下一组 `tile_m` 相同时，允许跨 M
边界在旧 C2/C3 STORE 之前发射下一组 C0。不修改 RTL，行数变化的
M 尾块仍走保守路径。主机调度模型的 347 个尺寸检查已通过；本节
硬件数据仅对应此大矩阵用例，不替代尾块及反压的独立 RTL 验证。

| 指标 | 同 M 提前 C0 | 等行数跨 M 也提前 C0 |
|---|---:|---:|
| 总周期 | 34386 | 33480 |
| Logical MACs/cycle | 975.817 | 1002.223 |
| 端到端 MAC/cycle / 1024 | 95.29% | 97.87% |
| 同 M 换 N group 输入空档 | 0 | 0 |
| 换 M tile 输入空档 | 129 | 0 |
| 启动到首次激活 | 402 | 399 |
| 最后激活到 halted | 313 | 313 |
| 接收未完成 MATMUL 峰值 | 3 | 3 |

节省 906 周期，吞吐提高 2.71%。512 个内部 block 的相邻起点
全部间隔 64 拍，共 511 次；所有 N group 和 M tile 连成一段
32768 拍的激活输入，中间没有断流。完整测量窗口分解为：

```text
399 启动 + 32768 连续激活输入 + 313 收尾 = 33480
```

399 拍启动包含 execute_from 到采样时钟窗口的 10 拍、5 拍
reset/launch 和首次激活前的 384 拍；不能只将 profile 中的
384 拍作为整个启动开销。313 拍收尾包含阵列/累加流水线排空、
最后 C 的写回和软件退出等待，不能全部归为软件空转。

128 条 MATMUL、64 条 MZERO、64 条 STORE、320 条 LOAD 和
3 条 CONFIG 数量不变，AXI 读 10560 beat、写 16384 beat。
全部 128 条 MATMUL 接收并完成，在途峰值仍为 3。MatrixCore
命令及访存入口均未观测到 valid&&!ready。CPU 的寄存器依赖和
ROB 满停顿与连续计算重叠，不能再相加为端到端损失。

97.87% 是端到端吞吐相对 1024 MAC/cycle 的比值，激活连续输入
也不是所有 PE 占用率的直接测量。当前用例的稳态输入已连续，
下一步应先保留此版本作为基线，关注尾块/反压正确性及不同尺寸
表现；若继续优化本用例，应分析 399 拍启动和 313 拍收尾。

复现命令：

```bash
bash tests/cocotb/run_matrix_gemm_wave.sh \
  /tmp/coral_matrix_gemm_512_cross_m_c0_overlap_wave
```

目录内已生成 `gemm_performance_profile.json` 和独立的
`gemm_performance_samples.csv.gz`，后续分析无需重新仿真。

## 复现分析

不需要重新运行仿真：

```bash
cd /home/wjj/2-NPU/coralnpu
python3 tests/cocotb/profile_matrix_gemm_wave.py \
  /tmp/coral_matrix_gemm_512_after_899/gemm_m512_n512_k128.vcd \
  --metrics /tmp/coral_matrix_gemm_512_after_899/gemm_metrics.json \
  --output /tmp/coral_matrix_gemm_512_after_899/gemm_performance_profile.json
```

结果包含每个激活 block 的起点、每段输入空档、矩阵发射与 DMA 接收
事件，以及 CPU 队头停顿的连续区间及 scoreboard 依赖对象。采样使用
上升沿之前的稳定值，避免同一时间戳内 VCD 信号更新顺序影响握手判定。

可选 `--samples /tmp/唯一文件名.csv.gz` 保存选中信号，后续用同一路径
读取缓存以加快分析。缓存仅用于同一份 VCD，不随原波形更新而失效；
更换波形时需使用新缓存路径或删除旧缓存。

脚本核对采样窗口、激活行数、block 数和 AXI beat 数与测试 metrics
一致后才设置 `verified=true`。CPU 停顿计数与有效计算有大量重叠，
不可与表中的输入空档再相加。单元测试命令：

```bash
cd /home/wjj/2-NPU/coralnpu/tests/cocotb
python3 -m unittest matrix_gemm_wave_analysis_test.py
```
