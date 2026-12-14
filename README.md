# DeepSeek-V4.1-Flash-1214 文本推理 SoC

[芯片接口与存储器布局](full/hardware.md) · [部署](full/README.md) · [验证数据](full/reports/README.md) · [模型资料](docs/model-research.md) · [MoE 子系统](README-moe.md)

本工程针对 [DeepSeek-V4.1-Flash-1214](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/tree/1589ebaad349c28fa53ee02584ff0b48c1728522) 的 40 层文本主干。芯片顶层为 [ds_soc_axi](full/rtl/ds_soc_axi.sv)，包含 RV32IM 处理器、稠密矩阵引擎、专家权重 DMA、384 选 6 的 MoE 和 64 位 AXI4-Lite 主接口。发布版 [裸机固件](full/fw/main.c) 在片上执行注意力、Engram、残差混合、稀疏索引和贪心生成。主机负责分词、预装程序与权重、接收和解码 token。

**当前验证到 RTL 仿真与 FPGA 逻辑综合。** 已用随机权重跑过缩宽 40 层回归，用真实权重验证首层查询投影及独立 MoE 引擎。尚未用约 510 GB 的完整检查点生成文本，也未完成物理实现或时序签核。不同精度会造成数值差异，详见[两种参考计算的对比](full/reports/README.md)。

## 从源码构建

从仓库根目录执行。工具包括 GNU Make、C/C++ 编译器、uv、Verilator 5、Icarus Verilog 和带 ABC 的 Yosys。下面四条命令无需完整权重。最后一条会下载官方元数据和少量张量，需 curl 和支持 HTTP Range 的网络。

```sh
make -C full env
make -C full chip
make -C full smoke index-test
make -C full boot-test
```

- `chip` 编译全宽固件，运行 lint、AXI 定向测试和有界形式验证，再用 [Yosys 脚本](full/axi.ys) 综合。输出在 `full/build/release.elf` 和 `full/build/soc_axi_xc7.v`。可查看[预构建文件](full/prebuilt/)。
- `smoke` 在随机反压下用独立 NumPy 计算检查 128 个词表分数和两个生成 ID。测试数据只在 [tests](full/tests/) 产生。发布入口遇到缺失或损坏的检查点会报错。
- `boot-test` 先检查真实 BOS 嵌入和第一层查询投影，再用发布固件验证缺失矩阵的错误处理。独立的全宽 MoE 验证可用 `make checkpoint PYTHON=full/build/venv/bin/python`。
- 根目录 `Makefile` 只构建独立 MoE 核心。整机的构建、运行与验证使用 `full/Makefile`。

## 接入完整权重

准备好官方原始文件后，可生成板级加载清单。权重不在本仓库中。

```sh
cd full
build/venv/bin/python deploy/run.py image --root /data/ds1214 --prompt '你好' --new 1
```

加载系统须提供外部存储器、控制器及 PHY、复位与时钟、token 接收端。当前支持单序列纯文本贪心推理，未实现片上视觉编码器和 DSpark。完整权重逐周期仿真会非常慢。[部署文档](full/README.md) 也提供独立的官方 GPU 入口。GPU 执行不经过 RTL。

第三方代码保留原有许可，见 [DeepSeek](full/vendor/deepseek/LICENSE)、[PicoRV32](full/vendor/picorv32.v) 和 [Zig](full/vendor/Zig-LICENSE)。本仓库是独立工程。
