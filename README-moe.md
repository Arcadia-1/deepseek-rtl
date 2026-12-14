# DeepSeek-V4.1-Flash-1214 单 token MoE 推理芯片

[模型资料与一手来源](docs/model-research.md) · [架构与精度](docs/design.md) · [端口与时序](docs/interface.md) · [逐行验证报告](reports/verification.html) · [5,120 行数据](reports/comparison.csv)

本工程实现了一个可综合的 SystemVerilog 推理加速器。针对 2026 年 12 月 14 日[官方发布](https://api-docs.deepseek.com/zh-cn/updates/)的 DeepSeek-V4.1-Flash-1214，完整执行一次主干 MoE 子层前馈。默认从一个 BF16 隐藏向量开始，输出一个 BF16 向量。芯片可通过分时加载权重服务主干不同层。实际权重测试覆盖第 0 层。

**系统边界**　[ds_chip](rtl/ds_chip.sv) 片上执行门控投影、sqrt(softplus)、加偏置选 6、无偏归一化乘 1.5、6 个路由专家与 1 个共享专家的 W1/W3、限幅 SwiGLU、动态量化、W2 和最终相加。外部需要按请求提供权重，并将所选偏置转为 Q16.16。注意力、Engram、超连接、归一化、视觉路径、采样、分布式通信和外存控制器未包含。该芯片不能独立从提示词生成回答。

## 快速复现

从本目录执行。ROM 文件已随源代码提交，运行时以工程根目录为相对路径解析。测试环境为 macOS ARM64 小端，Python 3.14.3、NumPy 2.4.3、Icarus Verilog 13.0、Verilator 5.048、Yosys 0.65（含 ABC）、GNU Make 3.81、C++ 编译器和 curl。建议 Python ≥3.10 的小端系统。仅 NumPy 为额外 Python 依赖。

```sh
python3 -m pip install -r requirements.txt   # 当前环境缺 NumPy 时
make test          # 离线，严格 lint、手算用例、随机反压及异常回归
make all           # 离线，另跑 Yosys SAT、XC7 综合、通用网表回仿
make checkpoint    # 固定版本第 0 层权重，生成向量并运行完整尺寸 Verilator 仿真
make verify        # all + checkpoint
make report        # verify + 生成 build/verification.html
```

每条 make 命令可独立运行。执行 `make -B verify` 可强制重建仿真器和网表。构建文件写入 `build/`。本次实测结果的快照保存在 `reports/`，普通测试不会覆盖。另有 `make rom` 可由公式重新生成两份 ROM。

[权重读取器](tests/checkpoint.py) 使用官方 [HF 仓库](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/tree/1589ebaad349c28fa53ee02584ff0b48c1728522) 的第 3 个分片，仅按范围读取头部和所需 44 个张量，首次约 152 MB。校验 HTTP 206、尺寸、数据类型以及[逐张量 SHA-256](reports/checkpoint-sha256.json)。哈希对应固定输入与选中专家。首次回放需能访问 Hugging Face 且代理支持 Range，之后复用 `build/1589ebaad349c28fa53ee02584ff0b48c1728522/` 缓存。权重、约 296 MB 的仿真输入流和构建产物不随源码压缩包分发。

## 验证结果

| 验证 | 结果 | 证据 |
|---|---|---|
| Verilator 严格静态检查 | `-Wall` 通过 | [日志](reports/lint.log) |
| Icarus RTL 手算用例 | 全 1 输入、零门控矩阵、特殊偏置、单位投影。32 个结果均为 1.875 | [RTL 日志](reports/smoke.log) |
| Verilator 接口回归 | 11 组、5,952 行输出，0 不一致。另有 4 个非法维度、一次中途复位、7 个异常注入 | [日志](reports/regression.log) |
| Yosys SAT | BF16 舍入误差界和编码一致性、复位后一个零激活块的结果和有效时刻均通过 | [证明日志](reports/prove.log) |
| Yosys 通用网表 | 保留存储器、逻辑映射到通用门。Icarus 回放手算用例，输出与 17,116 周期均一致 | [网表仿真](reports/post.log) · [单元统计](reports/generic-stat.txt) |
| Yosys XC7 | `check -assert` 通过，估计 6,076 LC、11 DSP48E1、23 RAMB36E1 | [映射统计](reports/stat.txt) · [完整综合日志](reports/synth.log) |
| 官方权重全尺寸回放 | 384×5,120 门控，7 组 5,120→2,304→5,120 专家，5,120 个 Q24 累加值和 BF16 编码全部匹配定点模型 | [仿真日志](reports/full.log) · [误差统计](reports/metrics.json) |

门级回仿针对保留存储器的通用门网表，无时延标注。XC7 映射独立运行，综合警告涉及小数组寄存器展开和存储器原语端口宽度调整。此独立核未做单独器件布局布线或板测，集成版 FPGA 布线和 ICsprout55 模块评估见[实现报告](full/flow/README.md)。形式验证仅针对上述局部性质。

### 如何解释精度

输入为 `numpy.random.default_rng(1214).standard_normal(5120)` 转 BF16。门控权重、文本偏置和 7 个专家的投影权重、比例来自发布检查点。RTL 依次请求 **99、246、366、137、14、311** 和共享专家 384，前六项与浮点参考排序一致。仿真在零外部等待下完成 32,936,960 次输入握手，耗时 32,986,051 个周期。计数从命令握手后开始。

[NumPy 参考](tests/vectors.py) 走两条数值路径。第一条按规格对每个 32 元素块独立计算、舍入和累加，逐位检查 RTL 的请求 ID、系数、Q24 结果和 BF16 编码。第二条以浮点数学函数计算路由和激活，按 FP8/FP4 码本解码，使用高精度分块求和和 BF16 投影边界。第二条没有运行官方 GPU 内核。

在这一次回放中，RTL 最终 BF16 输出与浮点参考有 4,884 / 5,120 项完全相同，相对 L2 误差 **0.0664%**，余弦相似度 **0.99999978**，最大绝对误差 **0.015625**。高精度参考和定点规格的作用不同。这里的结果只适用于该层、该向量，不能衡量整模型精度。使用浏览器打开 [verification.html](reports/verification.html) 可按块检查每个输出。

## 集成入口

- 主路径接 [rtl/ds_chip.sv](rtl/ds_chip.sv)，令 `host_gate=0`、`hidden_blocks=160`、`ffn_blocks=72`。握手和数据打包见 [接口说明](docs/interface.md)。若主机已计算原始分数并准备好量化输入，可配置 `host_gate=1`。
- [tests/stream.cpp](tests/stream.cpp) 演示输入保持、专家请求、反压和完成握手。[tests/smoke.sv](tests/smoke.sv) 可直接作为小尺寸驱动模板。
- Yosys 生成 `build/ds_chip_xc7.v` 和 `build/generic.v`。实体吞吐量仍依赖时钟、存储系统和供数能力。[设计文档](docs/design.md) 给出周期分解、数值范围与片外数据量。
