> **Current ASIC workflow**  Use the [project overview](../README.md), [ICsprout55 flow](flow/README.md) and [boot protocol](hardware.md) for the revised source. Historical performance results and prebuilt files below refer to e9ef265 or earlier. Run simulation and verification on the shared host. FPGA results are outside current acceptance criteria.

# DeepSeek-V4.1-Flash-1214　整模型文本推理工程

[高速 AXI 顶层](rtl/ds_soc_burst.sv) · [核心](rtl/ds_soc.sv) · [RISC-V 推理固件](fw/main.c) · [稀疏索引](fw/index.h) · [接口与内存](hardware.md) · [验证记录](reports/README.md) · [模型资料](../docs/model-research.md)

版本固定为 [deepseek-ai/DeepSeek-V4.1-Flash-1214](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/tree/1589ebaad349c28fa53ee02584ff0b48c1728522)，提交 `1589ebaad349c28fa53ee02584ff0b48c1728522`。工程提供两个独立入口。需要在服务器上实际对话时用 GPU 入口。需要观察指令、外存、专家调度以及逐周期行为时用 RTL 入口。GPU 程序使用官方推理实现，运行时不经过 Verilator。两个入口均不调用在线推理 API。

**实测边界**　本机只有 16 GiB 统一内存，没有 CUDA，磁盘容不下全量权重。已经编译全尺寸固件、映射 SoC、核对 48 个分片头、用真实 BOS 和权重执行全宽第 0 层、用缩宽数据跑 40 层闭环。全量权重的文本生成、完整 GPU 转换、长上下文质量和实际吞吐仍待目标服务器实测。缩宽测试不代表发布模型的回答。

## 1　GPU 服务器直接对话

解压后进入 `deepseek-rtl/full`。建议 Linux、可用的 CUDA PyTorch ≥2.10、匹配的驱动与 CUDA 编译环境、Python 3.12、venv、pip、curl、可访问 Hugging Face 的网络。本工程默认按官方示例使用单机 TP8。八卡是并行配置，不能单凭卡数判断显存够用。仅原始文件按 8 卡均摊约 63.8 GB/卡，还需要复制张量、反量化、KV 缓存、编译和通信空间。可优先在 8 张 141 GB 级或更大显存的兼容设备上评估，该规格未经本项目实机确认。

原始文件约 510.31 GB。官方转换另写一套权重，也会在主机内存中持有分片。建议为两套文件及临时数据预留至少 1.2 TB 可用磁盘，并为转换提供充足主机内存。下方示例把模型放到 `/data/ds1214`。首次加 `--prepare` 会自动下载、按固定清单校验、转换和运行。再次执行会复用已转换目录。

```bash
cd deepseek-rtl/full
python3 deploy/run.py doctor --root /data/ds1214
bash gpu.sh --root /data/ds1214 --prepare --prompt '用三句话解释什么是混合专家模型。' --new 128
bash gpu.sh --root /data/ds1214
```

最后一条进入交互模式。`/clear` 清理会话，`/exit` 退出。可加 `--mode thinking --temperature 0.6`。默认 chat、贪心。官方 generate.py 的非交互默认实例长度为 4,096，交互为 65,536，提示过长会报错或可用生成空间减少。这两个运行参数与模型配置的最大位置数不同。

- [gpu.sh](gpu.sh) 在工程内的 `build/gpu` 建立独立虚拟环境，继承服务器的 CUDA PyTorch 并安装[官方依赖](vendor/deepseek/inference/requirements.txt)。可设 `PYTHON` 或 `V41_GPU_ENV`。已配置好官方环境时，也可以直接运行 `python deploy/run.py gpu` 加相同参数。
- `python3 deploy/run.py gpu --plan --root /data/ds1214` 只显示启动命令。需拆开执行时，用 `fetch`、`verify`、`convert` 代替 `gpu`，均传同一个 `--root`。文件下载到 `raw/`，转换结果写到 `tp8/`。断点下载使用同目录的 .part 文件。转换成功且所有 rank 文件存在后才发布目标目录。现有损坏文件不会被直接覆盖。
- 已有原始模型时，可把完整仓库放在 `/data/ds1214/raw`。脚本核对[48 个分片及 3 个配套文件的 SHA-256](deploy/files.json)。已自行转换的权重可按[官方入口](vendor/deepseek/inference/README.md)直接运行。包装脚本只复用带匹配版本标记的转换目录。
- 官方代码中保留视觉及 DSpark 实现。需要图文测试时可在 `vendor/deepseek/inference` 下用 `torchrun --nproc-per-node 8 generate.py --ckpt-path /data/ds1214/tp8 --config config.json --input-file /path/to/case.json`。官方生成器本身使用普通自回归采样。

## 2　RTL 跑同一检查点

需要小端 64 位主机、GNU Make、C/C++ 编译器、Verilator 5、Icarus Verilog、Yosys/ABC、curl 和 uv。解压后保留父目录 `rtl/`，其中有原有的 MoE 引擎和两份 ROM。以下命令均从 `deepseek-rtl/full` 执行。

```bash
make env
make all
make probe
build/venv/bin/python deploy/run.py rtl --root /data/ds1214 --prompt '你好' --new 1
```

- `make all` 离线编译发布版 RV32IM ELF，运行缩宽的 40 层回归、原生索引测试和 XC7 综合。`make probe` 只需要元数据和少量权重，约 31 MB 下载，验证真实首层查询投影。已有 Python 环境可设置 `make PYTHON=/absolute/path/to/python ...`，依赖见 [requirements.txt](requirements.txt)。
- 最后一条使用全量原始权重，需先执行 `fetch` 或添加 `--prepare`。RTL 入口直接只读映射原始文件，不需要 TP8 副本。每次启动校验原始文件 SHA-256，需要顺序读取约 510 GB。它不会在缺文件时切换到缩宽测试。
- 模型层数 40，H=5,120，F=2,304，词表 129,280。一次处理一条纯文本序列，贪心生成，支持 EOS，提示和生成总长的地址上限为 1,048,576。分词、控制符编码、准备词表映射和 RoPE 表、加载存储器与解码在主机执行。计算和生成循环由片上 PicoRV32 执行 RV32IM 固件，配合专用投影和 MoE 电路。RTL 没有图像编码器、工具执行器或 DSpark 加速。
- **这是逐周期功能原型**。高速版稠密投影一次处理 32 个 FP8、16 个 BF16 或 8 个 FP32 权重。紧凑版为 8、4 或 2 个。仅五类必读矩阵每步共需约 12.21 GB 载荷。还需计入比例、门控、Engram、稀疏索引、标量计算和提示预填充。运行 `python3 deploy/traffic.py --mhz 100` 可复核读取下限。首个大模型回放宜用极短提示、`--new 1`。运行中标准错误显示位置与层进度。可设 `DS_VERBOSE=1` 打印每层进度，`DS_LIMIT` 设仿真周期上限，触顶视为失败。
- 单独生成外存布局可用 `build/venv/bin/python deploy/image.py --raw /data/ds1214/raw --out build/image --prompt 你好 --new 1`，随后从工程根目录执行 `full/build/obj/Vds_soc full/build/image`。若只需文件头审计，执行 `make audit`。审计模式不会生成可运行的 memory.txt。

## 3　生成芯片加载清单和 AXI 仿真

下列命令在 `full/` 目录执行。先按第 2 节准备 Python 环境，用 `make chip` 编译全尺寸固件、执行 AXI 协议测试、综合带 AXI4-Lite 主接口的顶层。无需安装 PyTorch 或 CUDA。使用 `make boot-test` 可用少量官方数据复现 AXI 首层投影和发布版缺权重停机测试。缩宽测试使用单独的固件，入口为 `make smoke`，不能作为实机镜像。

```sh
make chip burst-synth dense-wide-test burst-test burst-proof
make boot-test
build/venv/bin/python deploy/run.py image --root /data/ds1214 --prompt '你好' --new 1
build/venv/bin/python deploy/run.py burst --root /data/ds1214 --prompt '你好' --new 1
```

最后两条分别是生成部署镜像和从头运行逐周期 AXI 仿真，可按需选用。它们都要求 `/data/ds1214/raw/` 的 48 个原始分片及配套文件，均校验 SHA-256。需要下载时添加 `--prepare`。`image` 生成 `/data/ds1214/image/axi.json`、启动映射表 `map.cfg` 和 RAM 初始化数据，不会复制权重或覆盖原有镜像目录。物理加载方式见[硬件说明](hardware.md)。`burst` 运行 256 位突发读版，换成 `axi` 运行紧凑版。两者均使用临时镜像，模拟原始物理地址，环境变量 `DS_LIMIT` 可设置最大周期数。也可从仓库根目录用 `full/build/axi/Vds_soc_axi /data/ds1214/image` 运行已经生成的镜像，先用 `make -C full build/axi/Vds_soc_axi` 构建仿真器。高速版可用 `full/build/burst/Vds_soc_burst /data/ds1214/image`，先构建相应目标。两种 AXI 仿真器均读取 `axi.txt` 和 `map.cfg`，核心仿真器 `Vds_soc` 读取 `memory.txt`。

## 4　复现实权重验证

在 `full/` 下运行以下命令。需要已安装的 RTL 环境和支持 HTTP Range 的网络，之后复用经过哈希校验的本地缓存。

```sh
make layer0
make axi-moe
make burst-check
```

- `layer0` 下载约 302 MB 的选定字节以及模型元数据，编译并加载完整宽度的 `release.elf`。AXI 存储器将字节放在真实分片地址。仿真器在进度端口显示进入第 1 层时截取工作 RAM。另行编译一个带符号的 ELF，仅在装载段与发布版逐字节一致时使用它定位变量。测试对照第 0 层的 FFN 输入、输出、残差和下一组 pre 系数。完整的权重请求仍由芯片发出，未映射的读取会触发总线错误。
- `axi-moe` 使用与根目录 `make checkpoint` 一致的合成输入、真实权重和输出基准，首次需约 152 MB。诊断固件通过 MMIO 运行整个 MoE 路径，验证门控、DMA 和 7 个专家。测试缓存放在仓库根目录的 `build/`。
- `burst-check` 在高速版重跑查询投影、MoE 和第 0 层。突发读从端随机安排 30 至 80 周期的最早返回时刻，同 ID 顺序交付，额外插入停顿。紧凑版和高速版共享测试镜像，串行运行。
- 上述测试覆盖真实 BOS 的首个完整块和另一组输入的全宽 MoE。测试所需的局部权重不能用来做全量推理。详细结果见[验证记录](reports/README.md)。

## 5　实现与时序

见[开源流程](flow/README.md)。`make verify` 需要 Verible。`make ics55` 对 ICsprout55 的七个模块执行三角 STA 并检查 100 MHz，`make timing-500` 进一步要求 500 MHz。`make ecp5` 运行紧凑版 FPGA 布局布线。这些流程的验证范围分别列在报告中。

## 6　工程来源

官方代码见 [vendor/deepseek](vendor/deepseek/)，保留 [DeepSeek MIT 许可](vendor/deepseek/LICENSE)，来自上述固定提交的 inference 目录及 encoding/encoding.py。配套代码优先遵循 1214 的模型配置和推理实现。权重文件不在压缩包中。

通用指令核使用 [YosysHQ PicoRV32](https://github.com/YosysHQ/picorv32/blob/ef203c2b0a3fb793280f5114941416c425c5b461/picorv32.v)，授权声明保留在 [picorv32.v](vendor/picorv32.v) 文件首部。其余 SoC 集成、固件、权重映射、验证和部署入口在本工程中实现。
