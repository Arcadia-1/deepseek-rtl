# DeepSeek-V4.1-Flash-1214 推理芯片

## 项目目标

**用可综合的 SystemVerilog RTL 设计一颗能完整运行 DeepSeek 文本推理的芯片。** 本项目以 [DeepSeek-V4.1-Flash-1214](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/tree/1589ebaad349c28fa53ee02584ff0b48c1728522) 为目标模型，计划使用官方全量权重，在芯片上完成从读入提示词的 token ID 到逐个生成回答 token 的全过程。

主机负责分词、加载固件和权重、将输出 ID 解码为文本。芯片上的专用电路和 RV32IM 处理器共同执行模型计算与生成循环，推理过程无需调用 GPU 或在线模型服务。

## 主要功能

- **读取模型权重**　通过 64 位 AXI4-Lite 接口访问外部存储器，按层读取官方 48 个权重分片中的矩阵和量化比例。
- **执行全部 40 层计算**　完成词嵌入、归一化、Engram、残差混合和注意力计算，维护滑动窗口与压缩 KV 缓存，按需检索历史位置。
- **执行混合专家推理**　每层从 384 个路由专家中选出 6 个，与 1 个共享专家共同计算。专用数据通路处理 FP4 和 FP8 权重及矩阵乘加。
- **逐步生成回答**　先处理完整提示词，再从 129,280 个词表项中选出得分最高的 token，将它作为下一步输入，直到遇到结束标记或达到生成长度上限。

## 当前进度

[芯片顶层](full/rtl/ds_soc_axi.sv)已通过 FPGA 逻辑综合，[片上固件](full/fw/main.c)已在 RTL 仿真中运行。使用官方权重和真实 BOS 输入，发布版固件已在 AXI 仿真中执行完整的第 0 层，20,480 个残差元素相对 NumPy 参考的 L2 误差为 0.0469%。缩宽模型另已跑完 40 层。**尚未用约 510 GB 的完整权重生成文本，也未完成芯片物理实现和时序签核。** 数值精度和测试范围见[验证报告](full/reports/README.md)。

[芯片接口与存储器布局](full/hardware.md) · [部署](full/README.md) · [验证数据](full/reports/README.md) · [模型资料](docs/model-research.md) · [MoE 子系统](README-moe.md)

## 从源码构建

从仓库根目录执行。工具包括 GNU Make、C/C++ 编译器、uv、Verilator 5、Icarus Verilog 和带 ABC 的 Yosys。以下命令无需完整权重。最后两条会下载官方元数据和选定权重，需 curl 和支持 HTTP Range 的网络。

```sh
make -C full env
make -C full chip
make -C full smoke index-test
make -C full boot-test
make -C full layer0
```

- `chip` 编译全宽固件，运行 lint、稠密引擎与 CPU 缓存测试、AXI 定向测试和有界形式验证，再用 [Yosys 脚本](full/axi.ys) 综合。输出在 `full/build/release.elf` 和 `full/build/soc_axi_xc7.v`。可查看[预构建文件](full/prebuilt/)。
- `smoke` 在随机反压下用独立 NumPy 计算检查 128 个词表分数和两个生成 ID。测试数据只在 [tests](full/tests/) 产生。发布入口遇到缺失或损坏的检查点会报错。
- `boot-test` 先检查真实 BOS 嵌入和第一层查询投影，再用发布固件验证缺失矩阵的错误处理。独立的全宽 MoE 验证可用 `make checkpoint PYTHON=full/build/venv/bin/python`。
- `layer0` 用约 302 MB 官方数据检查全宽第 0 层。另可用 `make -C full axi-moe` 检查全宽专家 DMA 和计算通路。详见[运行说明](full/README.md)。
- 根目录 `Makefile` 只构建独立 MoE 核心。整机的构建、运行与验证使用 `full/Makefile`。

## 接入完整权重

准备好官方原始文件后，可生成板级加载清单。权重不在本仓库中。

```sh
cd full
build/venv/bin/python deploy/run.py image --root /data/ds1214 --prompt '你好' --new 1
```

加载系统须提供外部存储器、控制器及 PHY、复位与时钟、token 接收端。当前支持单序列纯文本贪心推理，未实现片上视觉编码器和 DSpark。完整权重逐周期仿真会非常慢。[部署文档](full/README.md) 也提供独立的官方 GPU 入口。GPU 执行不经过 RTL。

第三方代码保留原有许可，见 [DeepSeek](full/vendor/deepseek/LICENSE)、[PicoRV32](full/vendor/picorv32.v) 和 [Zig](full/vendor/Zig-LICENSE)。本仓库是独立工程。
