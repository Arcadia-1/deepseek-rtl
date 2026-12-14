# DeepSeek-V4.1-Flash-1214 Inference ASIC (`deepseek-rtl`)

Synthesizable SystemVerilog compute subsystem and RV32IM firmware for single-sequence text inference of the pinned [DeepSeek-V4.1-Flash-1214 checkpoint](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/tree/1589ebaad349c28fa53ee02584ff0b48c1728522) (`H = 5,120`, `F = 2,304`, 40 decoder layers, 6-of-384 routed experts + 1 shared expert, 129,280 vocab, greedy decode).

- **Target process:** ICsprout55 v2 (55 nm ASIC) — 100 MHz baseline, 250 MHz slow-corner milestone, 500 MHz stretch test.
- **Boundary:** Compute subsystem only; host handles tokenization and weight/firmware loading. Physical SRAM macros, memory controller/PHY, clock/reset integration, IO, and physical signoff are external. Vision and DSpark are out of scope.

## Architecture & Repository Layout

| Path | Role |
|---|---|
| `rtl/` | Standalone MoE expert engine (`ds_chip`, `ds_moe`, `ds_dot8`, `ds_swiglu`, `ds_quant`, `ds_bf_round`) and shared SRAM/RF/ROM wrappers |
| `full/rtl/` | Full SoC tops (`ds_soc_burst` with 256-bit AXI4 read + 64-bit AXI4-Lite; compact `ds_soc_axi`), `ds_dense`, `ds_axi_stream`, `ds_axi_bridge`, `ds_cpu_cache`, `ds_weight_map` |
| `full/fw/` | Freestanding RV32IM firmware (`main.c`, `model.h`, `index.h`, `link.ld`) scheduling 40 layers, packed FP4 KV cache, attention, and greedy generation |
| `full/sim/` | Verilator C++ SoC harnesses (`axi.cpp`, `ram.cpp`) |
| `full/flow/` | ICsprout55 synthesis/STA scripts (`block.sh`, `block.tcl`, `block.sdc`), structural checks, memory inventory, and toolchain version gate |
| `full/deploy/` | Checkpoint verification, memory image packer, and official GPU reference wrapper |
| `tests/`, `full/tests/` | Unit tests, formal SAT contracts, halt/DMA/dense/burst regressions, and partial-checkpoint replays |

## Current Status

- **Offline / zero-checkpoint checks** (lint, Verible style, C11/RV32 firmware builds, unit sims, SAT proofs, structural checks, generic synthesis) are gated automatically by GitHub Actions (`.github/workflows/ci.yml`).
- **Full-checkpoint (~510 GB) generation, multi-token accuracy, and closed ASIC signoff are pending.** Rebuild from source rather than relying on historical logs in `reports/` or `full/reports/`.
- Active trackers: [shared-host regression (#22)](https://github.com/Arcadia-1/deepseek-rtl/issues/22) · [full-model validation (#12)](https://github.com/Arcadia-1/deepseek-rtl/issues/12) · [ICsprout55 ASIC integration (#13)](https://github.com/Arcadia-1/deepseek-rtl/issues/13)

## Verification & ASIC Workflow (Linux Worker)

Run EDA jobs serially inside a fresh checkout on a provisioned Linux worker (GNU Make, C/C++, `uv`, `curl`, Verilator >= 5.054, Icarus Verilog >= 13, Verible, Yosys >= 0.71 with ABC; Docker + ICsprout55 libraries for timing):

```sh
make -C full env          # Python 3.12 virtualenv + ziglang RV32 toolchain
make -C full toolchain    # Verify minimum EDA frontend versions
make -C full verify       # Lint, proofs, unit/halt/burst tests, reduced 40-layer smoke, MoE replay
make -C full verify-real  # Selected official checkpoint ranges (compact + burst MoE & block 0)
make -C full ics55        # ICsprout55 isolated block synthesis and STA
```

With the complete raw checkpoint under `/data/ds1214/raw`, run a one-shot burst simulation from `full/`:

```sh
DS_PROFILE=1 build/venv/bin/python deploy/run.py burst --root /data/ds1214 --prompt 'Explain sparse attention.' --new 2
```

## Documentation

- [Hardware interface & boot protocol](full/hardware.md)
- [Full-checkpoint deployment, profiling & GPU reference](full/README.md)
- [ICsprout55 ASIC flow & SRAM handoff](full/flow/README.md)
- [Model research](docs/model-research.md) · [MoE design](docs/design.md) · [MoE interface](docs/interface.md) · [Agent operating rules](AGENTS.md)

## Licenses

This independent project retains the licenses of [DeepSeek](full/vendor/deepseek/LICENSE), [PicoRV32](full/vendor/picorv32.v), and [Zig](full/vendor/Zig-LICENSE).
