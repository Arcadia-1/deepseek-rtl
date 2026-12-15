# DeepSeek-V4.1-Flash-1214 inference ASIC

## Goal

Build a synthesizable SystemVerilog compute subsystem that can run complete, single-sequence text inference with the official [DeepSeek-V4.1-Flash-1214 checkpoint](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/tree/1589ebaad349c28fa53ee02584ff0b48c1728522). The host tokenizes the prompt, loads firmware and weights and decodes output IDs. The hardware and its RV32IMC firmware perform the model computation and greedy generation loop.

**The target process is ICsprout55 v2, 55 nm.** The project has no verified full-chip frequency or full-checkpoint generation result yet. The next timing milestone is 250 MHz at the slow corner, with a 100 MHz baseline and a separate 500 MHz stretch test.

## What runs on the chip

- The [burst top](full/rtl/ds_soc_burst.sv) fetches matrix data over a 256-bit AXI4 read port. A separate 64-bit AXI4-Lite port handles CPU traffic, activation memory, KV records, dense scales, short scale tails and scalar reads. The burst core posts up to eight RAM stores. Both AXI tops fill both words of each 8-byte CPU cache line. The [compact top](full/rtl/ds_soc_axi.sv) shares a single AXI4-Lite port.
- The [firmware](full/fw/main.c) schedules 40 decoder layers, embeddings, residual mixing, Engram, normalization, attention and sparse retrieval. The [KV cache](full/fw/index.h) stores FP4 values and scale bytes. The serial control uses software floating point for attention. The experimental tiled path keeps exponentials and final normalization on the CPU and runs the [weighted value sum](full/hardware.md#attention-value-sum) on the shared multiply-add pipeline.
- [Dense projection](full/rtl/ds_dense.sv) supports FP32, BF16 and FP8 weights. The [expert engine](rtl/ds_chip.sv) selects six of 384 routed experts and includes a shared expert. The [burst DMA](full/rtl/ds_wide_dma.sv) prefetches scales for 32 rows at a time. The burst datapath accepts 64 routed FP4 or 32 shared FP8 weights per cycle at full width. The compact reference processes eight.
- The experimental [prefill scheduler](full/fw/prefill.h) shares five FP8 attention projections across up to four known prompt positions. The [DMA](full/rtl/ds_projection_dma.sv) uses a [streaming activation quantizer](full/rtl/ds_fp8_block.sv) while loading each vector. KV visibility follows the current query position. Generated tokens still depend on the previous logits. A [residual DMA](full/rtl/ds_residual_dma.sv) on this configuration collapses and expands the four residual streams using separate FP32 multiply and add rounding. The same pipeline also computes ordered dot products for sums of squares, attention scores and sparse retrieval.
- Generation scores 129,280 vocabulary entries and feeds back the highest-scoring token until EOS or the requested length. Vision and DSpark are outside this RTL implementation.

The 667-bit burst interface connects to on-chip interconnect and memory controllers. A complete chip still needs physical memories, a memory controller and PHY, clock and reset integration, IO, physical implementation and signoff.

## Evidence and limits

The [shared-host comparison at a211b7f](https://github.com/Arcadia-1/deepseek-rtl/issues/22#issuecomment-7728424842) used official weight ranges for the first decoder block on the beginning-of-sequence token. With tiled firmware and hardware dot products, moving the CPU stack on chip cut AXI4-Lite writes from 583,487 to 244,438. Cycles fell only 0.65%, from 52,658,218 to 52,316,332. The 30 million cycle goal remains open. Attention heads consumed 54.87% of the instrumented private-stack run.

At the same revision, serial and tiled schedules agreed on both predictions across 40 layers in two reduced-width fixtures. Generation with the full checkpoint and physical signoff remain open. Use the exact commit and configuration when comparing results. The [archived reports](https://github.com/Arcadia-1/deepseek-rtl/tree/8bd8193f26f3e21f31e2cdb7b509890cf6ed1662/full/reports) and [standalone MoE results](https://github.com/Arcadia-1/deepseek-rtl/tree/8bd8193f26f3e21f31e2cdb7b509890cf6ed1662/reports) are historical. Build from source for the current design. Track [full-model validation](https://github.com/Arcadia-1/deepseek-rtl/issues/12) and [ASIC integration](https://github.com/Arcadia-1/deepseek-rtl/issues/13) separately.

## Shared-host workflow

[GitHub Actions](.github/workflows/ci.yml) checks source integrity, ROM coefficients, offline Python tools, native C11 kernels and firmware builds. The run summary identifies the checkout and the proposed PR head separately. Forks use the read-only summary. On writable same-repository PRs the bot also updates its own comment. The sanitizer gate exercises compiler failure, nonzero exit and signed overflow before running the real kernels.

Follow [AGENTS.md](AGENTS.md) for every EDA run, including lint, simulation, formal checks and synthesis. Use a pinned `simhost` work order for [RTL regressions](https://github.com/Arcadia-1/deepseek-rtl/issues/22), [full-model validation](https://github.com/Arcadia-1/deepseek-rtl/issues/12) or [ASIC integration](https://github.com/Arcadia-1/deepseek-rtl/issues/13). A green software check provides no RTL or timing evidence.

Run these jobs on a provisioned Linux worker from the repository root. Use a fresh checkout for each job. The project needs GNU Make, C/C++, uv, curl, Verilator ≥ 5.054, Icarus Verilog ≥ 13, Verible and Yosys ≥ 0.71 with ABC. Timing also needs Docker and the ICsprout55 libraries. Keep the jobs serial within a checkout because some targets share images.

```sh
make -C full env
make -C full toolchain
make -C full verify
make -C full verify-real
make -C full ics55
make -C full ics55-logic
```

- `verify` runs lint, structural and formal checks, native tests, both halt regressions, burst and DMA tests, reduced-width inference and standalone MoE regressions including generic gate-level replay.
- `verify-real` downloads metadata and selected checkpoint ranges and runs the compact and burst comparisons. Both compare all 5,120 MoE outputs with a freshly generated standalone replay checked against the independent bit model. The [tensor hashes](tests/fixtures/checkpoint-sha256.json) are mandatory. The burst test reports useful bandwidth and cycle targets separately. The [burst schedule](full/hardware.md#arithmetic-and-schedule) has a theoretical compute floor of 4,915,200 clocks per native MoE layer. This excludes data delivery, scale fills and control overhead.
- [Bandwidth and batching](docs/throughput.md) covers single-stream decode, prompt processing, and proposed channel scaling. The [token tile](rtl/ds_token_tile.sv) shares weights across activation rows.
- `make -C full prefill-structural prefill-test prefill-synth` checks the optional four-position design against the serial schedule on reduced 40-layer fixtures and produces a separate generic netlist.
- `make -C full projection-real` compares 5,120 BF16 results from four full-width Q-A projections using the pinned BOS embedding, three cyclic variants and official layer 0 weights. It checks traffic and cycle counts within the projection only.
- `make -C full residual-test residual-real residual-profile` checks the new arithmetic and compares CPU and DMA residual transforms on the same hardware using official BOS block 0 ranges. The two firmware images use the serial schedule to isolate this change.
- `make -C full integrated-real integrated-profile` compares serial residual DMA, tiled firmware with CPU dots and tiled firmware with hardware dots. Use [the full-width BOS protocol](docs/throughput.md#ordered-reductions-in-the-integrated-schedule) to separate projection and reduction costs.
- `make -C full values-real values-profile` compares CPU and DMA value sums on identical private-stack hardware. The new path uses a 2 KiB accumulator SRAM. [End-to-end performance and timing](docs/throughput.md#attention-value-sum) are pending.
- `make -C full stack-build stack-real stack-profile` compares the [optional 8 KiB private CPU stack](full/hardware.md#private-cpu-stack) with the external stack on identical tiled firmware. The [worker procedure](docs/throughput.md#private-stack-experiment) includes reset, alias, traffic and physical checks. The option defaults off pending measurements.
- On a large worker, `make -C full prefill-window` compares a 130-position prompt at reduced width with the production 128-position ring and reduced sparse capacity. See [traffic estimates and test limits](docs/throughput.md).
- [The ICsprout55 flow](full/flow/README.md) defines timing corners, SRAM requirements and the OpenROAD handoff. Benchmark results require the exact commit and raw logs.

## Full-checkpoint deployment

With the pinned raw checkpoint installed under `/data/ds1214/raw`, use the large host to prepare an image and run the cycle model. The image command requires a fresh destination.

```sh
cd full
build/venv/bin/python deploy/run.py verify --root /data/ds1214
build/venv/bin/python deploy/run.py image --root /data/ds1214 --prompt 'Explain sparse attention.' --new 2
make build/burst/Vds_soc_burst
(cd .. && DS_PROFILE=1 full/build/burst/Vds_soc_burst /data/ds1214/image)
```

Simulation builds bind the ROM source root at compile time. Rebuild after moving the checkout. For a direct command from inside `full`, use the wrapper below, which builds the executable, creates a temporary image and sets its working directory.

```sh
DS_PROFILE=1 build/venv/bin/python deploy/run.py burst --root /data/ds1214 --prompt 'Explain sparse attention.' --new 2
```

Use `burst --prefill` or `image --prefill` to select the four-position firmware. An exported prefill image requires `ds_soc_burst` with `Prefill=1` and `Line64=1`. This configuration still needs functional, area, timing and full-checkpoint evidence.

For [layer-by-layer comparison](full/README.md#aligned-layer-and-logit-traces), capture the four residual streams at all 40 decoder boundaries and the full logit row for each prediction. The comparison stops after the first differing greedy token. Keep traces on the shared workers.

[Hardware and boot protocol](full/hardware.md) · [Deployment and official GPU reference](full/README.md) · [Model sources](docs/model-research.md) · [MoE design](docs/design.md)

This independent project retains the licenses of [DeepSeek](full/vendor/deepseek/LICENSE), [PicoRV32](full/vendor/picorv32.v) and [Zig](full/vendor/Zig-LICENSE).
