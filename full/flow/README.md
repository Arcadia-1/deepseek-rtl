# 开源综合、时序与布局布线

## ICsprout55 标准单元评估

从仓库根目录运行。需要 Python 3.11 或更新、Docker、curl、Yosys/ABC 和网络。已使用 Yosys 0.65、OpenSTA 2.0.17。首次执行 `make -C full env` 建立 Python 3.12 环境。可用 `PYTHON=/absolute/path/to/python3` 选择已有解释器。

```sh
make -C full structural
make -C full ics55
# 在已生成的相同网表与报告上检查更严格的目标，当前预期退出非零
full/build/venv/bin/python full/flow/timing.py --require 500
```

1. [ics55.py](ics55.py) 下载 [ICsprout55 v2](https://github.com/openecos-projects/icsprout55-pdk/releases/tag/v2-2026.10.28) 的 SC9T BASIC SVT NLDM 包，检查归档及三个 Liberty 文件的 SHA-256。仅写入 `full/build/ics55`。PDK 不随仓库发布，使用范围以[官方说明](https://github.com/openecos-projects/icsprout55-pdk)及相关许可为准。预览版用于设计评估，商业量产前需要确认授权和签核要求。
2. [block.sh](block.sh) 将七个独立模块映射到 TT 单元。ABC 目标 1,800 ps，驱动 BUFX2、负载 5 fF。量化器的小存储器用触发器实现，SwiGLU 系数用常量逻辑实现。ABC 无法感知部分使能触发器的负载。[buffer.py](buffer.py) 为非时钟高扇出网络插入扇出上限 12 的 BUFX4 树，并以 BUFX1 驱动动态输出。该步骤逐引脚检查折叠新增缓冲后的连接一致性。它不代替 RTL 到门级的逻辑等价验证。
3. [OpenSTA](block.tcl) 对每个模块的同一份网表运行 SS 1.08 V 125 °C、TT 1.20 V 25 °C 和 FF 1.32 V −40 °C 三角分析，分别设周期 10 ns 和 2 ns。[约束](block.sdc)为理想时钟，建立和保持不确定度 0.10/0.03 ns，输入最大和最小延迟 0.30/0.10 ns，输出最大和最小延迟 0.30/−0.05 ns，输入转换时间 0.05 ns，输出负载 5 fF。没有设置假路径或多周期例外。
4. [timing.py](timing.py) 检查 42 份报告的 setup、hold 和 TNS，要求指定频率及以下全部通过。缺报告、未知警告、意外未约束端点均失败。端点检查与网表中的常量逐项比对。桥的 6 个 PROT 位、流控的 7 个地址低位和 BURST 位、DMA 的 20 个宽度/长度位为常量。量化器的 `cut[5]` 和 SwiGLU 的 `relu_q[24]` 的 D 引脚接 0。未取消这些检查。`make -C full timing-500` 可从头执行严格检查。

### 本次结果

[42 组结果](../reports/ics55/timing.csv) · [每组完整路径及功耗](../reports/ics55/) · [500 MHz 失败记录](../reports/ics55/gate500.log)

| 模块 | 100 MHz SS 建立余量 ns | FF 保持余量 ns | 500 MHz SS 建立余量 ns | 单元面积，库单位 | TT 100 MHz 估算总功耗 mW |
|---|---:|---:|---:|---:|---:|
| ds_bf_round | 4.2804 | 0.0134 | −3.7196 | 6,729.84 | 1.001 |
| ds_dot8 | 4.1280 | 0.0134 | −3.8720 | 20,823.84 | 3.679 |
| ds_quant | 5.8750 | 0.0134 | −2.1250 | 40,921.92 | 5.777 |
| ds_swiglu | 2.5838 | 0.0134 | −5.4162 | 33,031.44 | 13.853 |
| ds_stream_dma | 5.9942 | 0.0166 | −2.0058 | 15,266.88 | 1.986 |
| ds_axi_bridge | 6.1576 | 0.0166 | −1.8424 | 6,082.56 | 0.728 |
| ds_axi_stream | 4.6541 | 0.0168 | −3.3459 | 39,623.04 | 4.829 |

100 MHz 的 21 组均通过，建立 TNS 均为 0。500 MHz 仅 3 组通过，最差路径从 SwiGLU 的 `gate[3]` 到寄存器。功耗使用 OpenSTA 默认活动率，未导入 VCD/SAIF。表格行是独立模块，不能相加估计全片面积或功耗。综合初期 Yosys 在内联自动函数的临时变量上报告无驱动警告，优化后及标准单元映射后 `check -assert` 均检查为 0 个问题。

[初版突发读慢角报告](../reports/ics55/stream-before.log)显示 FIFO 写使能路径上的小驱动单元延迟达 16.5951 ns，建立余量 −15.4426 ns。加入扇出树并修正分片对齐、地址回绕和错误排空逻辑后，[最终报告](../reports/ics55/ds_axi_stream-ss-10.log)最差路径转到分片长度检查。两个版本 SDC 相同。

**这些数字只覆盖综合后模块。** 未包含全宽稠密阵列、CPU、门控前端、全片互连、时钟树和布线寄生。[存储器清单](../reports/memories.csv)由 Yosys 实例层次生成，列出 41 个同步 1R1W 存储器的 1,311,232 位及两份同步 ROM 的 182,272 位，附 ROM 的文件摘要。小寄存器阵列和供应商 CPU 寄存器堆不在此表。需要检查实际宏的读延迟、同址读写语义、编程内容、时序和版图视图。OpenROAD 全片布局布线、提取、DRC/LVS、DFT、SDF、功耗和多角签核见 [#13](https://github.com/Arcadia-1/deepseek-rtl/issues/13)。

## FPGA 布局布线对照

```sh
make -C full ecp5
python3 full/flow/ecp5.py full/build/ecp5
```

使用 Yosys `synth_ecp5`、nextpnr-ecp5 0.11.1-174-gf686b455、ECP5-85K、CABGA756、速度级 6、seed 1214、25 MHz。可用 `NEXTPNR` 指定可执行文件。[脚本](ecp5.sh)采用自动分配引脚，只有内部时钟目标，缺少板级 I/O 预算。Fmax 和余量以路由完成后的单时钟报告为准。工具未提供此运行的全端点 TNS 和可靠的板级功耗。

| 紧凑版 ds_soc_axi | 布线后 MHz | 相对 40 ns 余量 | 最长寄存器路径 |
|---|---:|---:|---|
| [修改前](../reports/ecp5/baseline.json) | 19.8910 | −10.274 ns | 行累加至输出 RAM |
| [当前版](../reports/ecp5/report.json) | 26.8204 | +2.715 ns | 门控 ROM 至专家排序寄存器 |

[路由日志](../reports/ecp5/pnr.log)的最终使用量为 31,196 个 TRELLIS_COMB、9,105 个 TRELLIS_FF、41 个 MULT18X18D、96 个 DP16KD、351 个 I/O。高速版有 667 位端口，超出该封装的 365 个 I/O。`full/flow/ecp5.sh burst` 只供资源充足的主机进行脱离引脚的研究，尚无高速版布线结论。FPGA 的 25 MHz 复现目标与 ICsprout55 的 100/500 MHz 目标分别验收。
