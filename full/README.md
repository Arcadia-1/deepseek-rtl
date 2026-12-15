# DeepSeek-V4.1-Flash-1214 text inference

[Chip interface](hardware.md) · [Burst RTL](rtl/ds_soc_burst.sv) · [Firmware](fw/main.c) · [ASIC flow](flow/README.md) · [Historical reports](https://github.com/Arcadia-1/deepseek-rtl/tree/8bd8193f26f3e21f31e2cdb7b509890cf6ed1662/full/reports)

The goal is to execute all 40 decoder layers and greedy text generation on an ICsprout55 v2 subsystem. The [official checkpoint](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/tree/1589ebaad349c28fa53ee02584ff0b48c1728522) is pinned to `1589ebaad349c28fa53ee02584ff0b48c1728522`. The host tokenizes the prompt, prepares the token lookup and RoPE tables, loads the firmware and weights and decodes output IDs. PicoRV32 firmware runs the model with dense and MoE hardware. There is no online inference dependency.

**Qualification is pending.** The full-width block 0 replay and the reduced-width 40-layer fixture in the reports predate the current RTL. Full-checkpoint generation, long-context accuracy, chip frequency and throughput remain unverified. Rebuild from source. Keep credentials, checkpoints, private traces and licensed process files off GitHub.

## Shared-host regression

Run all simulation, builds and EDA work on the assigned Linux worker. The following commands start in `full/` with the parent `rtl/` directory and both ROM files present. Use a little-endian 64-bit worker, GNU Make, C/C++, uv, curl, Python 3.12 and the [pinned toolchain](flow/README.md). Keep tests serial within each checkout because they share memory images.

```sh
make env
make toolchain
make verify
make verify-real
```

- `make chip` covers lint, the release RV32IMC ELF, cache, compact dense, bridge simulation and bounded cache and bridge assertions. `make verify` also runs both halt suites, gate and expert DMA, wide dense, burst simulation and proofs, structural and style checks, native tests, the reduced 40-layer fixture, ablation and standalone MoE including generic gate replay.
- `make verify-real` needs HTTP Range access to selected official weights. It builds the standalone oracle first and runs the compact and burst replays in sequence. The compact and burst simulation models use randomized initialization. Simulation builds check enabled addresses on SRAMs with non-power-of-two depths.
- To use an existing [Python environment](requirements.txt), set `PYTHON=/absolute/path/to/python` on the make command line. Run the release image on a host with the complete raw files. The reduced firmware is only for regression.

### Store ordering and CPU performance

`make cache-proof` checks a symbolic physical word for 14 steps with two cache rows, arbitrary aliases, byte enables, probes and RAM stalls. The issuer must hold a pending request. DMA invalidates only while the CPU is idle. The RAM model updates at cache acceptance, so this check assumes ordered stores and coherent refills. Require one successful proof and a separate reachable fill, neighboring store and hit in `build/cache-proof.log`. Queue ordering, liveness and full-depth behavior need separate coverage.

`make cache-soc-test` boots a self-contained program on the compact and burst tops. It writes adjacent words, changes one byte, exports both values, evicts the row with a 16 KiB alias and reads both values back. Expect three external stores. The two merging configurations need two data refills each, the 8-byte discard control needs three and the 4-byte control needs five. This test needs no weights.

Run `make cpu-compare` after `make verify-real` on the shared host. It includes the pin-level test and six uninstrumented BOS block 0 runs. Cross RV32IM and RV32IMC with `DS_CACHE_MODE=word` (4 bytes), `discard` (8 bytes without store probes) and `merge` (8 bytes with probes). Each uses 16 KiB of data, the posted queue and wide MoE. Require identical 30,724 words of pre, x, y and residual state across all runs. Within each ISA require identical Lite write counts by class, Lite weight reads, bursts and beats. Merge must reduce both cycles and Lite reads relative to discard. Report the 4-byte comparison separately before selecting a default. Keep `build/cpu-compare.csv`, `build/cache-*.log` and private `build/cache-*-state.u32` snapshots. Layout and stalls can affect the totals.

### Burst fault recovery and throughput

On simhost, run `make burst-test` and `make burst-proof` from `full/`. Both are part of `make verify`. Run `make burst-stress` for just the seeded traffic test.

- [The pin-level slave](tests/stream_stress.cpp) stalls the first address, fills all 16 read credits before returning data and assigns each burst a 30–80 cycle minimum delay. Ordered responses may wait longer behind prior bursts. Three fixed seeds exercise AR stalls, response gaps, consumer pauses, 4 KiB crossings and repeated FIFO wraps. Each accepted local byte is checked against its logical offset. Unused narrow lanes contain deliberately incorrect bytes.
- Stop with the 32-word FIFO full, repeat with a late DECERR, and abort with the sixteenth address stalled. Early clear must leave every outstanding transfer intact. Require clean drain for a normal stop and a sticky fault for both error cases. Each recovery reads the same offsets with new data without a hardware reset.
- The continuous 128 KiB aligned case requires at least 80% payload utilization from the first address offer through the final local transfer. Divide payload bytes by 32 times the reported cycle count. This isolates the reader and excludes real memory-controller contention, compute stalls, scale traffic and chip timing.
- [The formal harness](tests/stream_contract.sv) leaves clear, abort, stop, mapping and response inputs unconstrained for safety checks. [The Yosys script](tests/stream_contract.ys) requires three bounded proofs, one temporal induction result and two reachable witnesses in `build/stream-proof.log`. The bounded runs check 12 steps at four and sixteen credits and seven steps for the independent first-address oracle. Induction at sixteen credits covers control, FIFO accounting, response faults and address stability. It excludes payload values, address bounds and eventual progress. The separate witnesses require credit saturation and delivery following a stalled address, abort, drain and clear.

### Partial-checkpoint tests

| Target | Coverage |
|---|---|
| `make audit` | Check 48 shard headers, descriptor types, shapes and ranges. The audit emits no runnable memory plan. |
| `make probe` | BOS, normalization, quantization and the first query projection using about 31 MB of selected data. |
| `make boot-test` | AXI-Lite query projection, restart and release firmware handling of missing weights. |
| `make axi-moe` | Full-width MMIO gate, DMA, six routed experts and the shared expert against the standalone reference. Run the repository root checkpoint target first. |
| `make layer0` | About 302 MB of selected ranges and metadata. Stop at layer 1 and compare FFN input, output, residual and next pre coefficients. Require matching load segments before using symbols to locate the data. |
| `make burst-check` | Replay the query projection, MoE and block 0 over the 256-bit interface with 30–80 clocks of randomized first-response latency and additional stalls. |

The [regression work order](https://github.com/Arcadia-1/deepseek-rtl/issues/22) lists the evidence required for acceptance.

### Block 0 profiling

After `make verify-real`, run the following from `full/` on the shared worker.

```sh
DS_PROFILE=1 DS_BURST=1 build/venv/bin/python tests/layer0.py
```

This replay builds a separate unstripped `profile.elf` with phase markers in progress bits 31–28. The release firmware has no markers. The simulator records cycles, percentage, Lite transactions, bursts, beats and the overlap of each phase with the global burst window in `build/layer0-burst-profile/phases.csv`. The simulator counts Lite reads at address acceptance and writes once both address and data have arrived. The `LITE` line and CSV split `rd_` and `wr_` by instruction fetch, stack, work data including constants, packed KV, weights and other addresses. These counts include DMA traffic and exclude cache hits. The test requires all 15 phase categories and reconciles each class with the run totals. Use the uninstrumented run for performance acceptance. The diagnostic counts include marker instructions and MMIO stalls. To profile the compact port, unset `DS_BURST`. The compact profile writes `build/layer0-axi-profile/phases.csv`. Probe and MoE images also have separate compact and burst directories. Controlled CPU and residual comparisons (`DS_CACHE_MODE` / `DS_MIX_MODE`) share `build/layer0`. The raw range cache, audit images and standalone reference remain shared.

## Full checkpoint on a large worker

The 48 raw shards and three support files require about 510.31 GB. Leave space for images, traces and temporary files. The [deployment utility](deploy/run.py) checks [file sizes and SHA-256 digests](deploy/files.json). A complete check reads the entire checkpoint. Existing files that fail validation are preserved for inspection. Downloads resume from adjacent `.part` files.

```sh
py=build/venv/bin/python
"$py" deploy/run.py doctor --root /data/ds1214
"$py" deploy/run.py fetch --root /data/ds1214
"$py" deploy/run.py image --root /data/ds1214 --prompt 'Explain sparse attention.' --new 2
make build/burst/Vds_soc_burst
(cd .. && DS_PROFILE=1 DS_LOGITS=129280 full/build/burst/Vds_soc_burst /data/ds1214/image)
```

If the validated raw files already exist in `/data/ds1214/raw`, omit the fetch step. The image command requires a fresh destination and emits RAM segments, `axi.json`, `map.cfg`, `axi.txt` and `memory.txt`. It references the original shard paths. The full simulation builds bind the repository root when compiling the coefficient ROMs. Rebuild if the checkout moves. Use `DS_LIMIT` for a cycle budget. A timeout is a failure. `DS_PROFILE` logs cumulative traffic and cycle counters on progress changes. `DS_LOGITS=129280` exports release logits on each accepted token to `image/logits.f32`.

For a one-shot run from `full/`, the following wrapper builds the simulator and creates a temporary image. Use a persistent image for trace collection.

```sh
build/venv/bin/python deploy/run.py burst --root /data/ds1214 --prompt 'Explain sparse attention.' --new 1
```

Use `axi` for the compact AXI-Lite port or `rtl` for the logical core memory interface. Both AXI simulators read `axi.txt` and `map.cfg`. The core simulator reads `memory.txt`. Add `--prepare` to download missing raw files. The RTL accepts one text sequence, H = 5,120, F = 2,304, vocabulary 129,280, greedy decoding and EOS ID 1. Prompt plus generation must fit 1,048,576 positions. Vision, tool execution and DSpark are outside the RTL.

For the experimental [private stack](hardware.md#private-cpu-stack), use `deploy/run.py burst --prefill --stack` with the same root, prompt and generation settings on the large worker. This selects `build/stack/Vds_soc_burst` and the unmodified tiled ELF. Existing external-stack invocations are unchanged. Run the [paired BOS and reduced tests](../docs/throughput.md#private-stack-experiment) before full-checkpoint deployment.

The five matrix categories in [traffic.py](deploy/traffic.py) require about 12.21 GB of payload per step before scales, gate reads, Engram, sparse indexing, scalar work and prefill. The burst dense path takes up to 32 FP8, 16 BF16 or 8 FP32 weights per clock. The burst MoE engine accepts 64 routed or 32 shared elements per clock at the official widths. The compact control keeps eight lanes. See [bandwidth limits and scaling](../docs/throughput.md). Peak interface capacity does not establish sustained performance. See [full-checkpoint validation](https://github.com/Arcadia-1/deepseek-rtl/issues/12).

## Official GPU reference

Use a separate CUDA worker with compatible PyTorch ≥ 2.10, drivers, build tools, Python 3.12, pip and curl. The default is single-node TP8. Dividing raw file size by eight gives about 63.8 GB per rank before replicated tensors, dequantization, cache and runtime allocations. Budget at least 1.2 TB of disk for raw and converted files plus temporary data and sufficient host RAM for conversion. Device fit needs measurement.

```sh
python3 deploy/run.py gpu --plan --root /data/ds1214
bash gpu.sh --root /data/ds1214 --prepare --prompt 'Explain sparse attention.' --new 2
bash gpu.sh --root /data/ds1214
```

[gpu.sh](gpu.sh) sets up `build/gpu` with access to the installed CUDA PyTorch and the [official dependencies](vendor/deepseek/inference/requirements.txt). Override `PYTHON` or `V41_GPU_ENV` as needed. The wrapper reuses converted ranks under `tp8/` when their revision marker matches. Use the separate `fetch`, `verify` and `convert` actions for staged preparation. Interactive mode accepts `/clear` and `/exit`. The official generator defaults to a 4,096-position instance for batch input and 65,536 for interactive use. Use the [official entry point](vendor/deepseek/inference/README.md) for optional multimodal runs.

## Aligned layer and logit traces

Run these commands from `full/` in a clean checkout on the assigned workers. Record `git rev-parse HEAD`, tool versions and each return code. Use a fresh private directory for each prompt. After the [frontend gates](https://github.com/Arcadia-1/deepseek-rtl/issues/22), run on the large RTL host with the pinned raw files.

```sh
set -eu
make env
make toolchain trace-build
py=build/venv/bin/python
root=/data/ds1214
work=$(mktemp -d "$root/trace.XXXXXXXX")
echo "$work"
"$py" deploy/run.py verify --root "$root"
for mode in serial tiled
do
  set -- --raw "$root/raw" --out "$work/$mode" --prompt 'Explain sparse attention.' --new 2
  if [ "$mode" = tiled ]; then set -- "$@" --prefill; fi
  "$py" deploy/image.py "$@"
done
"$py" deploy/capture.py "$work/serial"
"$py" deploy/capture.py "$work/tiled" --prefill
"$py" tests/compare_traces.py --exact "$work/serial" "$work/tiled" >"$work/rtl.jsonl"
```

Both schedules use the same `Prefill=1` burst simulator. [capture.py](deploy/capture.py) requires the symbol ELF and the loaded firmware segments to agree byte for byte. The [AXI slave](sim/layer_trace.hpp) observes committed RAM at the next layer's progress write and at the token handshake for layer 39. Posted writes must drain before both events. The monitor requires a write strobe for every residual byte between captures. Each retained position is the final prompt token or the next decode input. For a partial final tile the trace selects its last active context. Earlier prompt positions are outside this capture. The reduced `make prefill-test` and `make prefill-window` exercises also compare the per-layer streams between schedules.

The [write monitors](sim/trace_writes.hpp) require all four bytes of each logit to be written again before every token. This applies to both the logical RAM and AXI harnesses when `DS_LOGITS` selects the entire vocabulary (64 or 129,280). Aligned AXI traces additionally require writes in the final observed layer and a complete compressed KV prefix through each decode input. On simhost run `make -C full trace-soc-test` from the repository root to exercise both buses with two predictions, deliberately stale output words, partial stores and an incomplete KV record. `make -C full quality-test` checks the capture format separately.

Keep `prefix.bin` with each RTL trace. The first prediction exports all completed 512-byte KV slots in source order, then increasing index order. Subsequent predictions append only new slots in the same order. With P prompt positions and N predictions, the final input count is L = P + N − 1. Budget an additional 512 × (3 × floor(L/2) + L) bytes per RTL trace. The observed writes cover 356 payload bytes per full-width slot, or 40 for reduced fixtures. Padding is included in the file comparison. Each RTL `KV_CHECK` line identifies the zero-based prediction, cumulative input count and vocabulary width. The trace manifest covers the KV digest. Earlier captures and saved simulator states require a fresh run for this gate.

Use an authorized GPU worker with the same checkout, a converted TP8 checkpoint from the verified raw files and the environment described above. Set `work` to the private path printed by the RTL commands. Only the exact `serial/prompt.bin` is needed as model input. Keep logs and traces in private storage shared with the comparison job.

```sh
build/gpu/bin/python -m torch.distributed.run --standalone --nproc-per-node 8 \
  deploy/gpu_trace.py --tp /data/ds1214/tp8 \
  --prompt-file "$work/serial/prompt.bin" --out "$work/gpu"
build/venv/bin/python tests/compare_traces.py "$work/gpu" "$work/serial" >"$work/gpu-rtl.jsonl"
```

[gpu_trace.py](deploy/gpu_trace.py) uses the unmodified official text backbone at temperature zero. Rank zero records the four post-FFN streams returned by each decoder block and the gathered logits. It retains a real EOS if predicted. The trace contains no synthetic terminal token. Tensor-parallel checkpoint provenance still depends on conversion from verified shards. The revision marker and tokenizer checks cannot validate the converted tensor data.

Each prediction contributes 40 × 4 × 5,120 residual values in layer, stream and channel order plus 129,280 logits. Both files use little-endian FP32, totaling 3,793,920 bytes per prediction per run. Keep `trace.json`, `prompt.bin`, `tokens.log`, `residuals.f32`, `logits.f32` and the RTL `axi.log` together. The manifest records the checkout commit and payload digests. A checkout ID alone cannot identify stale build products.

[compare_traces.py](tests/compare_traces.py) checks matching Git commits, file digests, prompt IDs, budgets, row counts, finiteness, greedy IDs, EOS and clean AXI completion. The exact gate requires matching serial and tiled residual and logit bits and identical compressed KV digests. GPU comparisons report relative L2 per layer and logit row, KL in nats, the first different residual coordinate and logit index, and both predictions. The GPU trace has no RTL cache payload. The first token disagreement produces one final aligned row and a failing exit. Later prefixes differ. Matching greedy IDs alone cannot establish a numerical error bound. Use [quality.py](tests/quality.py) separately for teacher-forced labels. Do not use the GPU capture to benchmark latency.

## ASIC implementation and sources

Use the [ICsprout55 guide](flow/README.md) on the backend worker. `make ics55` maps eleven isolated blocks plus AXI stream and dense when their authorized SRAM bundles are supplied. It evaluates 100, 250 and 500 MHz across SS, TT and FF. The default gate is 100 MHz. Report integrated physical design and signoff separately in [the backend work order](https://github.com/Arcadia-1/deepseek-rtl/issues/13).

The [DeepSeek reference](vendor/deepseek/) retains its [MIT license](vendor/deepseek/LICENSE) and the pinned inference and encoding code. The [PicoRV32 source](vendor/picorv32.v) retains the license from [ef203c2](https://github.com/YosysHQ/picorv32/blob/ef203c2b0a3fb793280f5114941416c425c5b461/picorv32.v).
