# Bandwidth and multi-token execution

The integrated ICsprout55 v2 burst subsystem has one 256-bit read channel, one active decode position per sequence and a 250 MHz timing target. The 100 MHz baseline and 500 MHz stretch target are evaluated separately. No frequency, memory efficiency or token rate in this note is a silicon measurement.

## Single-stream decode

Five mandatory matrix categories in [traffic.py](../full/deploy/traffic.py) consume 12,208,046,080 bytes for a step that produces logits. This excludes scales, gate, Engram, index, KV traffic, cache misses, host work and other overhead. With C independent 256-bit channels at frequency f and useful fraction u, payload bandwidth is 32 C f u bytes/s. Divide that by the mandatory bytes per step for an optimistic bandwidth ceiling. A single 300 MHz channel supplies at most 9.6 GB/s or about 0.786 tokens/s.

| Scenario | Useful bandwidth | Single-stream ceiling for this subset |
|---|---:|---:|
| 1 × 256 bits, 250 MHz, 100% | 8 GB/s | 0.655 tokens/s |
| 4 × 256 bits, 250 MHz, 80% | 25.6 GB/s | 2.10 tokens/s |
| 8 × 256 bits, 500 MHz, 80% | 102.4 GB/s | 8.39 tokens/s |

A 10 tokens/s single-stream goal requires at least 122.08 GB/s sustained weight payload. At 30 tokens/s it requires at least 366.24 GB/s. Even eight channels in the last scenario fall short of the first target. Evaluate a wider high-bandwidth memory controller interface and the corresponding replicated compute before selecting the memory system. There is no HBM PHY or selected package in this repository.

## Prefill and independent sequences

[The firmware](../full/fw/main.c) skips the vocabulary head until the final prompt position. With no reuse, P prompt tokens therefore consume P × 10,884,218,880 + 1,323,827,200 bytes for this subset. At P = 1,000 this is about 10.89 TB. A group of T activation rows can share dense and shared-expert weights once. For routed experts use the **union of selected IDs** per layer. Identical choices load 6 experts. Disjoint choices load up to min(6 T, 384). Independent uniform six-of-384 selections give an expected 384 × (1 − (1 − 6/384)^T) unique experts. Report all three scenarios until real router traces are available.

The proposed prefill target is at least fourfold fewer weight packets on shared rows at T=4 and eightfold at T=8. At 250 MHz, one 80%-efficient channel and perfect T=8 reuse of all non-head matrices, the long-prompt bandwidth ceiling approaches 4.70 prompt tokens/s. Expert divergence lowers that number. Concurrent decoding batches independent sequences only. Future tokens of one sequence depend on the preceding logits.

```sh
python3 full/deploy/traffic.py --mhz 250 --efficiency 0.8 --target-tps 10
python3 full/deploy/traffic.py --mhz 250 --efficiency 0.8 --prefill --tokens 1000 --tile 8 --routes uniform
python3 full/deploy/traffic.py --mhz 500 --channels 8 --tokens 8 --tile 8 --routes disjoint
```

## Four-position causal schedule

The [burst top](../full/rtl/ds_soc_burst.sv) with `Prefill=1` pairs the [projection DMA](../full/rtl/ds_projection_dma.sv) with the [layer scheduler](../full/fw/prefill.h). Execute up to four already known prompt positions through each layer before advancing. Each position owns its residual streams, mixing coefficients, retrieval mask and selected vectors. Consume compression pairs in sequence order, limit every search to the current position's prefix, and publish local KV in order just before the corresponding query. A later position must never overwrite an older ring entry still needed by an earlier query. Each expert selection, dispatch and accumulation stays per position. Only the last prompt position produces logits. Decode always waits for the preceding token.

The five FP8 attention projections (Q-A, Q-B, KV, grouped O-A and O-B) account for 5,064,622,080 weight bytes per position over all 40 layers. A tile fetches that subset once. With P prompt positions the five-category payload falls by (P − ceil(P / 4)) × 5,064,622,080 bytes. For 1,000 prompt positions it falls from 10.88554 TB to 7.08708 TB, about 34.9%. The single-stream decode bound is unchanged. At 80% useful bandwidth on one channel it is 0.524 tokens/s at 250 MHz and 1.05 tokens/s at 500 MHz, before overhead.

```sh
python3 full/deploy/traffic.py --mhz 250 --efficiency 0.8 --prefill --tokens 1000 --projection-dma
make -C full prefill-structural prefill-test prefill-synth
make -C full projection-real
```

The [projection test](../full/tests/projection_dma.sv) sums the fixture in exact eighths and rounds to BF16 with ties to even. K need only be a multiple of 32. For the first slot and row at K = 1,280 the expected value is 1,280 (`0x44a00000`). Checks include packed and single-byte scale fetches, row 32, both midpoint parities and slot 3 overlapping slot 2 by one word in either direction.

### Running prefill cases under a worker time limit

Use this split procedure on simhost when the combined `prefill-test` or `prefill-window` would exceed one allocation. Start from `full/` in a clean checkout with the usual worker dependencies. Run each capture as a separate job against the same unchanged build. A timeout leaves progress in the case's `axi.log`. Rerun only that capture with a larger time budget. If a single schedule already exceeds one allocation, use the resumable procedure below from the start.

```sh
make prefill-build
py=build/venv/bin/python
"$py" tests/prefill.py --case short --schedule serial
"$py" tests/prefill.py --case short --schedule tile
"$py" tests/prefill.py --case tail --schedule serial
"$py" tests/prefill.py --case tail --schedule tile
"$py" tests/prefill.py --collect

make prefill-window-build
"$py" tests/prefill.py --case window --schedule serial
"$py" tests/prefill.py --case window --schedule tile
"$py" tests/prefill.py --case window --collect
```

A completed capture is one schedule only. The first collection requires both schedules for the two- and seven-position prompts and checks common-prefix invariance. The window collection checks the separate 130-position diagnostic. Each collection requires the same Git commit, executable and firmware digests, unchanged artifact hashes and matching fixture data. Keep the corresponding `build/prefill-cases` directories private. A missing or altered completion cannot qualify a pair.

### Resuming the 130-position regression

[Simhost at d405997](https://github.com/Arcadia-1/deepseek-rtl/issues/22#issuecomment-7723285510) completed the 2- and 7-position paired tests. The reduced 7-position case took 845,522,446 cycles to the first token with serial firmware and 585,854,373 with tiled firmware. Both predictions matched at all 40 observed layers, logits and compressed KV. The longer window run exceeded the 7,200-second allocation. Short cases do not exercise the 128-position wrap.

Use one fresh, persistent Linux checkout on simhost. Start in `full/` after `make env` and `make toolchain`. The [driver](../full/tests/slices.py) uses a separate `--savable` simulator, with both firmware schedules and all numerical checks unchanged. First qualify the mechanism on the short case.

```sh
make prefill-slice-build slice-test
py=build/venv/bin/python
"$py" tests/prefill.py --case short --schedule serial
"$py" tests/prefill.py --case short --schedule tile
```

For each of the following two commands, **repeat that command on exit 75 until it returns 0**. Run one slice per allocation if needed. A Python driver exit of 75 means it published a new checkpoint. Any other nonzero code is a failure. A worker timeout can be retried from the last published checkpoint. A capture with no saved checkpoint begins again at cycle zero.

```sh
"$py" tests/prefill.py --case short --schedule serial --slice-cycles 100000003
"$py" tests/prefill.py --case short --schedule tile --slice-cycles 100000003
```

After both complete, require `"$py" tests/prefill.py --case short --collect --sliced --against-continuous`. For each schedule at least one actual process restart is required. AXI logs and counters, token logs, logits, all residual bytes and the compressed prefix must match the uninterrupted control exactly. Serial and tiled results also undergo the usual paired checks.

Then schedule the following jobs independently, repeating on exit 75 as above. Adjust the slice length to fit the worker. The total cycle ceiling stays fixed at 60 billion per window schedule by default.

```sh
"$py" tests/prefill.py --case window --schedule serial --slice-cycles 1000000000
"$py" tests/prefill.py --case window --schedule tile --slice-cycles 1000000000
```

After both return 0 run `"$py" tests/prefill.py --case window --collect --sliced`. Require the complete query order, sparse replay after ring wrap, prefix bounds, output equality and exact burst savings. A pause or a single completed schedule cannot qualify the window.

[The simulator](../full/sim/axi.cpp) stops before observing the next cycle with the clock low. It serializes the Verilated model, sparse RAM, pending responses, split writes, held transfers, random state, counters and trace masks. Weights remain read-only mappings. Two private slots under `build/prefill-slices` alternate so an interrupted save leaves the last published slot intact. Resume verifies the Git ID, executable, firmware and symbol ELF hashes, input files, layout, budget and saved payloads. It restores the corresponding output files before appending. Keep the same checkout path, binaries, private storage and environment. Use only trusted worker state. This is simulation process recovery for reduced fixtures. It adds no chip restart feature and cannot consume earlier unsliced captures or full-checkpoint images.

### Quantization during projection

The DMA quantizes each source vector as it loads. This removes software quantization passes over 5,120 normalized input elements shared by Q-A and KV, 1,280 query-rank elements, 32,768 attention-head elements and 8,192 reduced elements per position per layer. The 47,360 elements count source-level rewrites. Actual traffic depends on the cache, queue and RAM interface. Q-A and KV still read the same source twice. Engram and sparse query projections use one DMA slot at a time. RV32 still handles the post-rotation KV quantization, normalization, attention reductions, index scoring and scheduling.

The three companion engines add 399,360 logical SRAM bits in 15 banks, 96 FP8 lanes, private reduction trees and control. The shared activation quantizer adds 1,024 register-file bits. One RAM port serializes activation fetch and writeback. The CPU stalls during each projection, and the shared weight bus, scale arbitration, SRAM latency and high-fanout control all affect throughput. Compare identical prompts, clock constraints, memory latencies and output lengths. Report cycles and elapsed time to first token, inter-token intervals, accepted burst bytes, Lite reads/writes, routed area, slow-corner slack and activity-based energy per token. Reject a promotion on any numerical mismatch. Require a demonstrated end-to-end prefill benefit within the area and power budget and review decode regressions separately. A reduction in bytes alone is insufficient.

[The differential test](../full/tests/prefill.py) compares all generated logits and compressed prefix records byte for byte on reduced 40-layer models. It checks an independent numerical reference on the short case, suffix invariance, ring wrap, sparse selection, tail masks, progress, and exact aligned burst savings. The [quantizer test](../full/tests/fp8_block.cpp) searches the E4M3FN codebook independently and checks both signs, scale boundaries, ties, continuous groups, gaps, reset and invalid inputs.

The [full-width Q-A test](../full/tests/projection_real.py) uses the real BOS embedding and three synthetic cyclic rotations with official first-layer weights. It compares all four 1,280-element outputs bitwise and checks the first against the rounded BOS probe. Between two fenced markers, require the aligned matrix beats, bytes, bursts and scale reads for four serial streams and one shared stream. Require fewer cycles and Lite writes. This measures a single projection on a fixed workload. Whole-prompt latency and full-checkpoint accuracy require separate runs.

After the shorter tests, use `make -C full prefill-window` on a large simulation worker. Each run permits up to 60 billion cycles by default. The reduced 40-layer fixture uses a 130-position prompt, a 128-position local ring, eight retrieved entries and two retained blocks of eight. Compare 32 full tiles and a two-position tail against serial execution. Check individual byte strobes, record completeness, each externally visible compressed read against its query prefix, and sparse index reads after wrap. Cache hits are invisible on the external bus. The query markers add overhead and these measurements apply only to the diagnostic images.

## Residual offload and the measured bottleneck

At [ddda51c](https://github.com/Arcadia-1/deepseek-rtl/issues/22#issuecomment-7717513243), the diagnostic BOS block 0 run attributed 93,681,363 cycles and 788,550 Lite writes to expansion. Its 37.75% share leads attention heads (18.85%) and activation quantization (16.99%). The uninstrumented run took 255,128,382 cycles. Do not subtract phase counts across different images. The same report measured 229,328,011 cycles for the 4-byte RV32IM control, 234,508,565 for 8-byte RV32IM and 255,128,382 for 8-byte RV32IMC. Code size alone is a poor guide to system throughput.

The [cache experiment](../full/README.md#store-ordering-and-cpu-performance) isolates whether discarding a neighboring word on stores explains the additional Lite reads. Compare instruction fetch, stack, work and KV traffic at fixed ISA and compare the best control with the release configuration. A store probe adds an SRAM read and a path back to the write port. Include clock period and switching energy in the decision. A faster block 0 alone cannot establish a gain in prefill or decode throughput.

[Simhost at b083053](https://github.com/Arcadia-1/deepseek-rtl/issues/22#issuecomment-7720856808) measured 30,724 identical FP32 words across six unmodified full-width BOS block 0 controls. With RV32IMC and 8-byte lines, merging stores reduced Lite reads from 1,666,372 to 279,182 and cycles from 255,025,609 to 248,975,997. Writes stayed at 2,848,489. The RV32IM merge control took 228,467,171 cycles despite 372,139 Lite reads. Track elapsed time and write pressure alongside read traffic before selecting an ISA. The worker needed temporary edits for the prefill and residual experiments on that revision. Those measurements cannot qualify a repository build.

The [residual controller](../full/rtl/ds_residual_dma.sv) uses one arithmetic pipeline for both operations. Each full-width expansion reads five and writes four 32-bit elements per column. Collapse reads four and writes one. Two of each operation per block therefore request 92,160 RAM reads and 51,200 writes at H = 5,120. These counts exclude the CPU and the vocabulary head. A RAM read fetches a 64-bit line even when just one word is used. Additional bandwidth improvements remain possible.

On simhost, run `make -C full residual-test`, then `make -C full residual-real` and `make -C full residual-profile` serially. [The paired runs](../full/tests/residual_real.py) use a common burst executable, the same RV32IMC target, a serial schedule and official layer 0 tensor ranges. Only the second image uses the residual DMA. Require the same pre coefficients, FFN input and output, four residual streams and accepted weight counts. The uninstrumented comparison requires both cycles and writes to drop. Report the absolute 30M-cycle and 313,641-write goals separately. Instrumented runs export both phase tables. Also compare reduced 40-layer results and complete official prompts before changing production defaults.

[The clean d405997 comparison](https://github.com/Arcadia-1/deepseek-rtl/issues/22#issuecomment-7723285510) measured 248,975,997 cycles and 2,848,489 writes for the CPU control versus 134,033,953 cycles and 1,936,911 writes for the residual DMA. All 30,724 observed words and weight transfers matched. Lite reads increased from 279,182 to 299,306. Stack traffic still accounts for 1,645,681 DMA-mode writes. Both absolute performance goals remain open. This comparison covers one full-width BOS block.

## Expert and channel scaling still required

[ds_token_tile](../rtl/ds_token_tile.sv) broadcasts one weight packet to T activation rows. Each row has its own activation scales, exact reductions and Q24 accumulator. Present all rows on the same take edge with one shared row_end. The wide MoE engine uses T=1. The [tile regression](../full/tests/token_tile.sv) holds total work fixed at eight rows and expects 104, 26 and 13 accepted packets for T=1, 4 and 8 in each format. This measures packet demand at the arithmetic input. The current external DMA still handles one sequence.

For system integration, group rows by layer and expert, gather T activation rows in independently addressed banks and retain a token-to-slot map. Mask inactive slots at writeback. Keep separate routing coefficients, quantizer state and causal KV positions per sequence. Dispatch output tiles of 32 rows round-robin across 1, 2, 4 or 8 replicas, each with a private burst reader, response credits, scale store and token tile. Keep all K contributions for an output row on one replica to preserve reduction order. Merge results by sequence, layer, expert and row before the next dependent stage. Drain all replicas on faults. A shared bus behind these readers limits aggregate throughput to its own measured bandwidth.

Cross-sequence scheduling, shared expert execution, channel replicas and reorder logic remain open. Require end-to-end comparison with serial execution, including expert divergence and short tail tiles, before reporting system speedup.

### Ordered reductions in the integrated schedule

The serial residual experiment above excludes projection DMA and its activation quantizer. To isolate reduction costs on the actual tiled path, run these targets on simhost in order, with the same checkout and build directory.

```sh
make -C full prefill-build
make -C full integrated-real
make -C full integrated-profile
```

The [comparison driver](../full/tests/residual_real.py) uses the same `Prefill=1` top, RV32IMC ISA, one BOS token and verified official weight ranges for each image. Capture at entry to layer 1 before the next block uses any unprovided weights. This is one active slot at full width. It measures neither multi-position reuse nor long-context throughput.

| Capture | Projection inputs | Residual transform | Ordered dot products |
|---|---|---|---|
| serial | CPU quantization and scalar MMIO | DMA | CPU |
| control | Tiled projection DMA | DMA | CPU |
| dot | Tiled projection DMA | DMA | Shared residual MAC |

Require identical 30,724 binary32 words for the four pre coefficients, FFN input and output and residual streams. Require identical matrix burst and beat counts. Each run must also pass the independent numerical thresholds and the 5,120-word FFN check. Compare the two uninstrumented tiled images for reductions in both cycles and Lite writes. Record Lite reads, the 30,000,000-cycle goal and the 313,641-write goal separately. More reads or a slower clock can offset the benefit of fewer CPU instructions.

At BOS the six sums of squares cover 52,992 elements and the 64 query-key dots cover another 32,768. With line-aligned vectors these reductions alone request 59,264 Lite reads and zero writes. Each operand starting halfway into a line adds one read, with equal pointers counted once. These are design counts. They exclude CPU loads, stores, activation transfers and all matrix traffic.

Keep the per-image logs and snapshots in `full/build/layer0` private. Diagnostic images add `-profile` to the file prefix. Each of the three phase CSVs must reconcile all 15 phases and traffic categories with AXI totals. Hardware activation quantization is charged to each projection. The separate quant8 phase in tiled mode covers the local KV vector. Instrumentation changes code layout and adds MMIO fences. Use uninstrumented totals for performance claims and rerun the reduced prompt, long-window and official checkpoint gates separately.

### Overlapping ordered dots

The [measured RMS-scale baseline](https://github.com/Arcadia-1/deepseek-rtl/issues/22#issuecomment-7747405575) at `5d8b089` spent 6,585,514 of 23,880,790 instrumented block-0 cycles in attention. This includes rotation, scoring, softmax and value handling. Only the ordered reductions use the new schedule. The [ordered dot command](../full/hardware.md#ordered-dot-product) overlaps work RAM reads and multiplication with the preceding sum. Its feedback path preserves the sequential binary32 fold.

With immediate RAM acknowledgments, count from descriptor check through final retirement. Let R be the total operand line reads and S the number of distinct starting pointers. The serialized controller cost was `1 + 11N + R` clocks. The overlapped design requires `1 + S + 1 + 7(N - 1) + 10` clocks. The terms cover the check, initial reads, first launch, launch intervals and final drain. These are **controller predictions**. The AXI bridge adds request and response cycles and the CPU still runs the surrounding code.

| Aligned 512-element operation | Line reads | Serialized clocks | Overlapped clocks |
|---|---:|---:|---:|
| Sum of squares | 256 | 5,889 | 3,590 |
| Two vectors | 512 | 6,145 | 3,591 |

On simhost run `make -C full stack-build dot-soc-test rms-soc-test values-soc-test`. The controller tests check exact no-stall cycles and compare each read under random stalls. The [RV32 test](../full/tests/dot_soc.py) measures 72 commands on the two tiled tops with one or two streams, either word lane, and sizes from 32 to 20,480. Require one exact result, the predicted work reads, only instruction fetches beyond those reads, and zero writes or bursts. At N ≥ 1,280 the entire pin-level program must beat the old controller's no-stall floor under the supplied bus model. The halt suite delays a read beyond an overflowing product and checks both OKAY and DECERR followed by soft recovery.

Use the RMS commands below with the same firmware and private stack as `5d8b089`. Compare the uninstrumented `stack` capture with its 23,891,041-cycle baseline. Require lower total cycles and identical 30,724-word state, 264,051 Lite reads, 179,030 writes, 556,430 matrix bursts and 8,838,807 beats. Compare both reduced serial/tiled pairs and report any drift. Measure the feedback and fault paths at the achieved integrated clock before claiming elapsed-time savings.

### Attention value sum

[The real-weight BOS measurement](https://github.com/Arcadia-1/deepseek-rtl/issues/22#issuecomment-7738967746) on 125cb19 reduced uninstrumented block-0 cycles from 52,316,332 to 39,358,024 by moving the weighted sum to the residual MAC. The [matched run on 075566c](https://github.com/Arcadia-1/deepseek-rtl/issues/22#issuecomment-7743893353) moved the final 64 × 512 normalizations per full-width block into the same [value controller](../full/hardware.md#attention-value-sum). Cycles fell to 30,243,948 and external writes from 211,798 to 179,030. All 30,724 state words matched. The 30 million cycle goal remained open by 243,948 cycles. These measurements predate hardware RMS scaling.

For S slots and D elements the controller reads S descriptors, S × D/2 aligned source lines and one additional line per half-line offset source. It writes D output words once per head. The 2 KiB SRAM receives S × D writes and S × D reads in raw mode including final readout. Normalization adds D local reads and D local writes and at most 13D active controller clocks per head. The CPU supplies one denominator per head and skips the normalization pass over the output. Count descriptor stores, cache invalidation and subsequent inverse rotation in the traffic measurement.

Run these comparisons serially on simhost in a fresh checkout with the pinned weight ranges. Keep the uninstrumented and profile captures separate.

```sh
make -C full stack-build values-soc-test
make -C full normalize-real normalize-profile
for mode in stack-raw stack
do
  cmp "full/build/layer0/$mode-state.u32" "full/build/layer0/$mode-profile-state.u32"
done
```

The [arithmetic test](../full/tests/value_normalize.cpp) compares against native FP32 division and BF16 rounding. It requires examples where direct BF16 division would differ in both directions. The [pin-level test](../full/tests/value_soc.py) drives a 512-element head with 1, 3, 129 and 640 synthetic slots through both stack configurations, in raw and normalized modes. Require all output words, both unaligned neighbours and prelaunch poison reads to match, with identical work reads across modes, exactly 512 external writes and no weight bursts. These cases reuse three vectors and exclude scoring.

Both BOS captures use the same private-stack top, tiled schedule, ordered dots, RMS scaling and DMA sums. The `stack-raw` control uses `prefill-raw.elf` with CPU attention normalization. The `stack` candidate uses `prefill.elf` with normalized writeback. Require all 30,724 BOS words and matrix counters to agree. Uninstrumented cycles and writes must fall with no external stack access. Report reads, both phase tables and the 30 million cycle and 313,641 write goals separately. The optional `values-real` and `values-profile` targets compare the entire value path in `stack-cpu-rms` against `stack-dot` with CPU sums and normalization. Both of those images keep RMS scaling on the CPU.

Compare elapsed time using each design's measured clock before drawing a speed conclusion. BOS has only one visible slot. Require the reduced multi-position comparisons below, the 130-position window and separate checkpoint evidence before extrapolating to long prompts.

### RMS scale

The [RMS scale command](../full/hardware.md#rms-scale) handles the two products per element after the factor is known. In the [matched run on 5d8b089](https://github.com/Arcadia-1/deepseek-rtl/issues/22#issuecomment-7747405575), the instrumented norm phase fell from 6,544,257 to 321,585 cycles. Uninstrumented private-stack BOS block 0 fell from 30,243,948 to 23,891,041 cycles, with 9,024 fewer Lite weight reads and unchanged writes. These results predate the ordered dot overlap.

Block 0 at BOS scales 5,120 + 1,280 + 512 + 5,120 elements in 24 commands. This requires 3,008 logical reads of four gains each. Depending on alignment those become 3,008 to 6,016 Lite reads in place of 12,032 scalar weight loads. The vector path adds 6,016 aligned input line reads plus one per half-line offset chunk and writes 12,032 words. Count CPU cache misses separately in the complete run. The shared SRAM performs two reads and two writes per element. Matrix burst counts must remain unchanged.

Run serially on simhost after environment setup, using a clean checkout.

```sh
make -C full stack-build rms-soc-test
make -C full rms-real rms-profile
for mode in stack-cpu-rms stack
do
  cmp "full/build/layer0/$mode-state.u32" "full/build/layer0/$mode-profile-state.u32"
done
```

The [RV32 test](../full/tests/rms_soc.py) covers both tiled tops, five vector lengths and four gain alignments. Each run crosses a 4 GiB offset boundary, reads warm cache lines before and after the command, checks neighbours and counts split Lite transactions. This isolates scaling with a supplied factor. The BOS experiment includes the full reduction. Use the same stack simulator and normalized attention in both arms. Compare `stack-cpu-rms` with `stack` for exact state, equal writes, zero external stack access, unchanged matrix traffic and lower uninstrumented cycles and reads. Record the absolute cycle and write goals separately. Reconcile both phase tables. Repeat the reduced serial and tiled comparisons below and measure physical timing before drawing conclusions about throughput.

### Private stack experiment

The clean serial residual run at [d405997](https://github.com/Arcadia-1/deepseek-rtl/issues/22#issuecomment-7723285510) attributed 1,645,681 of 1,936,911 Lite writes to the CPU stack. That count predates the ordered dot path. Measure the effect again on identical tiled firmware before enabling this option by default. The upper 8 KiB covers the two 640-element arrays of pointers and floats used during full-width attention plus 3 KiB of other stack space. The actual frame depth depends on the compiler. Deeper frames remain in external memory.

On simhost, after `make -C full env` and `make -C full toolchain`, run from the repository root. Keep the BOS jobs serial within a checkout.

```sh
make -C full stack-build stack-structural stack-synth
make -C full stack-real
make -C full stack-profile
cd full
for mode in values stack
do
  cmp "build/layer0/$mode-state.u32" "build/layer0/$mode-profile-state.u32"
done
py=build/venv/bin/python
for name in short tail
do
  "$py" tests/prefill.py --stack --case "$name" --schedule serial
  "$py" tests/prefill.py --stack --case "$name" --schedule tile
done
"$py" tests/prefill.py --stack --collect
```

The direct tests check masks, sweep coverage, stale probes and restart. The 16-step SAT job uses four rows and a symbolic watched word, with a separate witness for a masked store, reset and read. The SoC runs a small RV32 program against both tops to check the stack edges, a bank-zero alias and bank 16. The private build rejects any Lite address offer in the private range. Two consecutive boots additionally check soft-reset clearing without a host write.

The paired BOS runs compare `build/prefill` and `build/stack` on the same inputs and ELF. Require 30,724 identical words, unchanged matrix beats and bursts, equal external writes outside the stack, lower uninstrumented cycles and fewer external stack writes. Retain the absolute targets and the two diagnostic phase tables separately. A zero count of external stack writes is not required. Charge the local SRAM reads, writes and reset sweep in the area and activity analysis. Compare elapsed time at the measured clock on each top.

Reduced captures use `build/stack-cases` and the unsliced executable. They check the serial and tiled schedules on the private-stack hardware. The short independent comparison also checks residual values at every layer. These runs do not qualify the 130-position window or full checkpoint. The [ICsprout55 flow](../full/flow/README.md#memory-integration) separates memory-cut timing from checks with a real byte-masked stack macro.
