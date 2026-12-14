## Shared-host evidence for 1f2b421 and 275e83f

The [worker's report](https://github.com/Arcadia-1/deepseek-rtl/issues/22#issuecomment-7715245115) records 20 of 21 checks passing at 1f2b421 and successful generic gate replay after the Yosys compatibility fix at 275e83f. The worker used Yosys 0.71, Verilator 5.054, Icarus 14.0 development, Verible v0.0-4318-g18044dc8 and Zig 0.14.1. The subsequent RTL and backend changes require a fresh run.

| Burst benchmark at 1f2b421 | Reported result |
|---|---|
| Query projection | 1,280 exact FP32 outputs and 91.782% useful payload utilization |
| Full-width MoE with selected official weights | 5,120 exact BF16 outputs in 40,523,003 clocks. 4,579,207 beats over 39,344,106 clocks. |
| Full-width BOS block 0 | 303,904,560 clocks, 3,136,413 Lite writes and 0.046892% relative L2 residual error |

The reduced-width 40-layer run generated IDs 38 and 42. Its first expert-set change against the continuous reference was at position 1, layer 39. These results leave full-checkpoint generation, performance targets and ICsprout55 timing open.

> **Historical measurements through e9ef265**  The archived logs and tables below use Yosys 0.65, Verilator 5.048 and OpenSTA 2.0.17. Keep them separate from the newer worker report.

# 验证范围及实测记录

2026 年 12 月 14 日。Verilator 5.048、Icarus Verilog 13、Yosys 0.65 与 ABC、Zig 0.14.1、Verible v0.0-4318-g18044dc8、nextpnr-ecp5 0.11.1-174-gf686b455、OpenSTA 2.0.17。模型和固件版本见[部署说明](../README.md)。本次实测覆盖局部真实权重和缩宽模型，尚无完整权重下的生成结果。

## 首层和吞吐

[高速版日志](burst.log) · [紧凑版日志](axi-checks.log) · [第 0 层验证代码](../tests/layer0.py) · [范围与校验和](../tests/layer0-ranges.json)

| 测试，单位为仿真周期 | [上一版 4cc66c6](https://github.com/Arcadia-1/deepseek-rtl/blob/4cc66c6/full/reports/README.md) | 当前紧凑版 | 当前高速版 |
|---|---:|---:|---:|
| BOS 查询投影诊断 | 15,586,908 | 16,617,428 | 12,424,318 |
| 合成 BF16 输入、真实权重的全宽 MoE 诊断 | 99,204,732 | 124,281,524 | 49,535,093 |
| BOS、发布固件、真实全宽第 0 层 | 425,031,963 | 470,348,538 | 311,407,952 |

周期计数由配置结束后的仿真循环给出，包含缓存清零、CPU 指令、工作 RAM、DMA、算子和输出等待。不含下载和主机预装镜像。紧凑版增加了同步查表、寄存阶段和 DMA 交付开销，三项周期均比上一版高。高速版第 0 层相对本版紧凑版减少 33.8%，相对上一版减少 26.7%。两条总线采用不同延迟模型，实际芯片频率和内存控制器仍未知。

高速版总线端用 seed 1214 为每笔读分配 30…80 拍的初始等待，按序返回并插入随机反压。多笔排队可延长实际延迟。Q-A 矩阵供数窗口从首次 ARVALID 至最后一个 R 握手，6,553,600 个有效字节、228,122 拍、28.728 B/拍，达到 256 位峰值的 **89.777%**，16 笔在途。这个窗口只覆盖查询矩阵。MoE 耗时还受 8 路点积、比例读取和每行 DMA 调度限制。供数窗口利用率不能推广到整层。稀疏测试镜像缺少相邻张量的部分字节，在无效通道填入毒值，完全未映射的拍返回 DECERR。完整部署校验整个分片。

[带宽与计算预算](traffic.log)由[脚本](../deploy/traffic.py)从模型配置推导。单序列解码的五类矩阵每步需要 12,208,046,080 个权重字节和 15,674,900,480 次乘加。在 100 MHz、256 位满带宽假设下，峰值为 3.2 GB/s。以每秒 1 个解码位置为示例，至少需要持续 12.21 GB/s、157 MAC/拍，CPU 占 5% 时可用 500 万周期。现有阵列把逐矩阵的计算、DMA 和传输下限取最大再求和，至少 1,620,131,840 周期，折合 100 MHz 下 16.201 秒、500 MHz 下 3.240 秒。这个乐观下限还未计入比例、门控、Engram、索引、压缩、KV、软件浮点和提示预填充。当前没有全量 CPU 占比或 tokens/s 实测。

## 全宽第 0 层数值

加载 301,669,848 字节的真实 BOS 和选定权重，包含一名候补专家。运行到第 1 层入口后读取外部工作 RAM。日志中的 `halted=0` 和 `tokens=0` 对应此主动停止点。两种 AXI 实现得到相同的以下统计。

| 观察点 | 相对独立 NumPy 浮点参考的 L2 误差 | 本次验收上限 |
|---|---:|---:|
| FFN 输入 | 0.01466% | 0.5% |
| FFN 输出 | 0.04080% | 0.5% |
| 下一组 pre 系数 | 0.000904% | 0.1% |
| 4 × 5,120 项残差 | 0.04689% | 0.5% |

浮点参考从 BOS 嵌入独立计算，保留模型量化步骤。另取 RTL 的 FFN 实际输入，按定点规格独立计算，5,120 项输出逐项一致。两种计算选择相同专家集合，71 和 215 排序互换。位置 0 的 RoPE 为恒等变换，窗口只有当前项，尚未覆盖真实的 Engram、压缩 KV、历史检索和词表输出。

## 缩宽 40 层和数值误差

[缩宽数据](../tests/fixture.py)使用种子 1214，H/F 为 32，1 个 32 维头，384 选 6 加共享，窗口为 2。随机 RAM、权重和 token 反压下，[核心仿真](small.log)完成 120 次层执行，339,888,209 周期，status 和 trap 均为 0。上一版为 335,594,001 周期。两种参考和 RTL 的[贪心 ID](tokens.log)均为 38、42。

| 128 个 logits 的[对照](numerical.log) | 生成位置 1 | 生成位置 2 |
|---|---:|---:|
| RTL 对硬件规格参考的相对 L2 | 2.75×10⁻⁸ | 2.77×10⁻⁸ |
| RTL 对连续数学参考的相对 L2 | 0.2833% | **5.8619%** |
| 浮点参考到 RTL 的 [KL 散度](quality.json)，nats | 8.27×10⁻⁷ | 3.49×10⁻⁴ |

[消融实验](ablation.log)固定输入前缀和 MoE 外部运算。单独启用路由定点化时，这两个位置的 logits 与数学参考相同。只改变激活路径中的 SiLU 查表、定点乘法与舍入即可复现两个误差。第一个位置的第 0 层已出现相同输入、不同 MoE 输出。按从 0 开始的输入位置编号，位置 1 第 39 层首次更换专家，位置 2 有 13 层专家集合发生变化。该观察仅针对这个缩宽样本。[逐层数据](ablation.csv)比较两种软件参考，未声称抓取了每层 RTL 内部信号。

数值预算分为三项。相同 FFN 输入的硬件定点输出应逐项相同。每层与数学参考比较时沿用第 0 层表中的上限，记录第一个超过预算的层及专家集合变化。最终 logits 对硬件规格参考的相对 L2 低于 10⁻⁶，两个位置都要匹配贪心 ID。[自动检查](../tests/check.py)实施后者。数学参考目标为每个位置相对 L2 低于 5%，**第二个位置未达到**。逐层上限在真实权重上只检查了第 0 层，后续需在固定前缀下验证。

[质量工具](../tests/quality.py)支持匹配位置的 FP32 logits、Top-1、KL 和带真实标签的困惑度。`make -C full smoke` 会运行已知分布的单元测试。大机使用下列命令，参考文件由相同模型、相同 token 前缀的官方实现导出为小端 FP32，形状为位置数 × 129,280。遇到生成分歧后应拆成单个固定前缀重新比较。只有逐个真实前缀计算出相应下一词标签的 logits 后才能传 `--labels targets.json`。本次未报告真实语料 PPL。

```sh
make -C full build/obj/Vds_soc
DS_LOGITS=129280 full/build/obj/Vds_soc /data/ds1214/image
full/build/venv/bin/python full/tests/quality.py reference.f32 /data/ds1214/image/logits.f32
```

## 逻辑与接口回归

- [静态检查和单元测试](units.log)涵盖 Verible 基础规则、Verilator、8/32 路稠密引擎的 FP32/BF16/FP8、K=32…32,768、32 行比例复用、非有限数、拒绝后重启、CPU 缓存别名和部分写。SoC 仿真采用随机初始状态及 Verilator `--x-initial unique --x-assign unique`，不等同于四态 X 传播证明。
- [AXI4-Lite](../tests/axi_bridge.sv)覆盖 8 种偏移、跨页、末尾、仲裁、30 组字节写使能、AW/W 独立反压、错误响应、重定位、RAM 别名和越界。[加载器测试](lint.log)检查配置编码、上限和非法布局。[突发读](../tests/stream.sv)覆盖 8/16/24 字节尾部、FIFO 满、RLAST、RRESP、撤销、排空与软恢复。两版顶层先注入配置截断、检查 0x306 和 IRQ，再清错并运行真实查询。发布固件缺少第一个 HC 矩阵时按预期以 0x303 停机。
- Yosys 对 [Lite 桥](axi-proof.log)和[突发读引擎](stream-proof.log)分别验证 16 和 12 步的安全性质。另用 [6 步边界检查](../tests/stream_bounds.sv)对任意 40 位基址、长度、偏移与 35 位流长度组合，独立按 42 位算术核对首个突发请求是否合法，防止高地址加法回绕。没有证明无限时长活性。[结构检查](structural.log)检验高速顶层无组合环、无锁存，DMA 无乘法器和组合地址输出，顶层 AXI、配置及 token 握手输入到输出无组合直通。CPU 私有命中应答仍使用组合比较。
- [元数据审计](clean-audit.log)核对 48 个分片头中 93,378 个文本张量，生成 47,363 个描述符。[索引](index-test.log)通过两种规模各 3 项对照。没有执行百万 token 的模型。独立 MoE 的[真实权重回放](../../reports/full.log)、随机回归、局部 SAT、通用网表回仿见[子系统说明](../../README-moe.md)。

## 实现与未完成项

| Yosys XC7 映射 | LC 估算 | DSP48E1 | RAMB36E1 | RAMB18E1 |
|---|---:|---:|---:|---:|
| [ds_soc](stat.txt) | 13,867 | 24 | 45 | 1 |
| [ds_soc_axi](axi-stat.txt) | 14,518 | 23 | 45 | 1 |
| [ds_soc_burst](burst-stat.txt) | 34,418 | 48 | 29 | 33 |

[ICsprout55 和 ECP5 实现记录](../flow/README.md)列出三角建立与保持时间、功耗估算和 FPGA 布线结果。100 MHz 在七个独立模块的 21 个角组合上通过。500 MHz 有 18 个失败。整片 ASIC 频率、真实功耗、全量模型质量和吞吐量仍未验证。交接见 [#12](https://github.com/Arcadia-1/deepseek-rtl/issues/12) 和 [#13](https://github.com/Arcadia-1/deepseek-rtl/issues/13)。
