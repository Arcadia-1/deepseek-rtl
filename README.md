# DeepSeek-V4.1-Flash-1214 推理芯片

## 项目目标

**用可综合的 SystemVerilog RTL 设计一颗能完整运行 DeepSeek 文本推理的芯片。** 本项目以 [DeepSeek-V4.1-Flash-1214](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/tree/1589ebaad349c28fa53ee02584ff0b48c1728522) 为目标模型，计划使用官方全量权重，在芯片上完成从读入提示词的 token ID 到逐个生成回答 token 的全过程。

主机负责分词、加载固件和权重、将输出 ID 解码为文本。芯片上的专用电路和 RV32IM 处理器共同执行模型计算与生成循环，推理过程无需调用 GPU 或在线模型服务。

## 主要功能

- **读取模型权重**　主机配置分片地址。高速版通过 256 位 AXI4 突发读端口取矩阵，另用 64 位 AXI4-Lite 端口访问程序、工作 RAM、标量和量化比例。
- **执行全部 40 层计算**　完成词嵌入、归一化、Engram、残差混合和注意力计算，维护滑动窗口与压缩 KV 缓存，按需检索历史位置。
- **执行混合专家推理**　每层从 384 个路由专家中选出 6 个，与 1 个共享专家共同计算。专用数据通路处理 FP4 和 FP8 权重及矩阵乘加。
- **逐步生成回答**　先处理完整提示词，再从 129,280 个词表项中选出得分最高的 token，将它作为下一步输入，直到遇到结束标记或达到生成长度上限。

## 当前进度

推荐从[高速版顶层](full/rtl/ds_soc_burst.sv)和[推理固件](full/fw/main.c)开始。高速版和[紧凑版](full/rtl/ds_soc_axi.sv)均通过了 Yosys XC7 逻辑综合。用官方权重和真实 BOS 运行第 0 层，高速版 RTL 仿真消耗 311,407,952 个周期，比本版紧凑实现减少 33.8%。20,480 项残差对独立浮点参考的相对 L2 误差为 0.04689%。缩宽随机模型另跑通了 40 层、三个位置。

**完整模型生成和整片频率尚未验证。** 全量权重约 510 GB。现有 8 路专家阵列和 RV32IM 软件浮点仍限制吞吐。[ICsprout55](full/flow/README.md) 采用 100 MHz 作为首档目标、500 MHz 作为挑战目标，已测的是标准单元模块综合后时序。全片还需要 SRAM/ROM 宏、物理实现和签核。

[验证结果与限制](full/reports/README.md) · [内存与启动](full/hardware.md) · [部署](full/README.md) · [模型资料](docs/model-research.md) · [MoE 子系统](README-moe.md)

## 从源码构建

从仓库根目录执行。需要 GNU Make、C/C++ 编译器、uv、Verilator 5、Icarus Verilog 和带 ABC 的 Yosys。

```sh
make -C full env
make -C full chip dense-wide-test burst-test burst-proof structural
make -C full smoke index-test burst-synth
```

- `chip` 构建全宽固件和紧凑版网表。`burst-synth` 生成高速版 XC7 网表。可直接检查[预构建文件](full/prebuilt/)。
- `smoke` 用独立 NumPy 计算核对缩宽模型的 128 个词表分数及两个生成 ID。发布入口遇到缺失或损坏的权重会失败。
- 安装 Verible 后可运行 `make -C full verify` 完成离线设计回归、数值对照、逻辑综合、局部 SAT 和独立 MoE 通用网表回仿。
- `make -C full verify-real` 用 curl 范围下载并校验官方元数据及选定权重，逐项运行两版 AXI 验证。只测高速版用 `make -C full burst-check`。
- `make -C full ics55` 需要 Docker 和网络，生成三角时序、面积和估算功耗表。`make -C full ecp5` 另需 nextpnr-ecp5。约束、未通过项和复现方法见[实现流程](full/flow/README.md)。
- 根目录的 Makefile 仅面向独立 MoE 核。

## 接入完整权重

准备好官方原始文件后，可生成板级加载清单。权重不在本仓库中。

```sh
cd full
build/venv/bin/python deploy/run.py image --root /data/ds1214 --prompt '你好' --new 1
# 在大容量主机上逐周期运行高速版
build/venv/bin/python deploy/run.py burst --root /data/ds1214 --prompt '你好' --new 1
```

加载系统须提供外部存储器、控制器及 PHY、复位与时钟、token 接收端。当前支持单序列纯文本贪心推理，未实现片上视觉编码器和 DSpark。完整权重逐周期仿真会非常慢。[部署文档](full/README.md) 也提供独立的官方 GPU 入口。GPU 执行不经过 RTL。

第三方代码保留原有许可，见 [DeepSeek](full/vendor/deepseek/LICENSE)、[PicoRV32](full/vendor/picorv32.v) 和 [Zig](full/vendor/Zig-LICENSE)。本仓库是独立工程。
