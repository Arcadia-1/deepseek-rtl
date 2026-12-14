# 构建产物

从仓库根目录运行 `make -C full env`，再运行 `make -C full chip synth burst-synth`。输出在 `full/build/` 下。这里保留一次构建的快照。

| 文件 | 用途 |
|---|---|
| [release.elf](release.elf) | RV32IM 全宽推理固件，入口 0x10000，已移除调试信息。按 ELF 的 PT_LOAD 装载并将 BSS 清零，见[镜像脚本](../deploy/image.py) |
| [soc_burst_xc7.v](soc_burst_xc7.v) | [ds_soc_burst](../rtl/ds_soc_burst.sv) 的 XC7 映射网表，含 256 位突发读和 64 位系统端口 |
| [soc_axi_xc7.v](soc_axi_xc7.v) | [ds_soc_axi](../rtl/ds_soc_axi.sv) 的 XC7 映射网表，含单个 AXI4-Lite 主接口 |
| [soc_xc7.v](soc_xc7.v) | [ds_soc](../rtl/ds_soc.sv) 的 XC7 映射网表，提供独立 RAM 和只读权重端口 |

网表使用 Xilinx 7 系列原语，未包含 I/O pad、板级约束、时钟树、布局布线或 bitstream。使用其他工艺应从 RTL 重新综合。固件及网表分开装载，固件不会嵌入 FPGA 网表。验证记录见 [reports](../reports/README.md)。
