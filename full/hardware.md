# DeepSeek-V4.1-Flash-1214 compute subsystem

[ds_soc](rtl/ds_soc.sv) integrates a PicoRV32 RV32IM core, [dense projection](rtl/ds_dense.sv), [expert DMA](rtl/ds_stream_dma.sv) and the [MoE engine](../rtl/ds_chip.sv) in a single clock domain. The host provides tokenization, image loading and ID decoding. System integration provides external memory, clocks, reset, controllers and PHYs. The 667-bit burst boundary connects to on-chip interconnect. See the [ASIC implementation guide](flow/README.md).

| Top | Matrix access | System access |
|---|---|---|
| [ds_soc_burst](rtl/ds_soc_burst.sv) | Independent 256-bit read-only AXI4 INCR, 16 outstanding by default | 64-bit AXI4-Lite for CPU, RAM, KV, scales and scalar weights |
| [ds_soc_axi](rtl/ds_soc_axi.sv) | Shared 64-bit AXI4-Lite, one transaction at a time | Fair arbitration with the CPU |
| [ds_soc](rtl/ds_soc.sv) | Logical shard and offset, 64-bit default | Local RAM pins for core verification |

## Boot and fault recovery

Both AXI tops use 40-bit physical byte addresses, little-endian payloads and rising-edge handshakes. System RAM occupies the low 32 GiB. The default checkpoint starts at 0x0800000000 on 4 KiB boundaries and ends at exclusive address 0x7ed00f6df0.

1. Reset the AXI targets and discard stale transactions. Hold synchronous rst_n low for at least two rising edges. Clear the ranges in axi.json clear_before_load. Load the specified bytes of each segment from file offset zero to its addr, retaining safetensors headers. Complete writes and cache synchronization before release.
2. Release reset. The CPU stays in reset during configuration. Stream map.cfg in file order, one byte on each cfg_valid && cfg_ready edge. Each big-endian record has a one-byte slot, five-byte base and five-byte length. The default map has 48 records and 528 bytes. The [map](rtl/ds_weight_map.sv) accepts unique slots 1–63, 32-byte-aligned bases above RAM, positive lengths divisible by eight, and exclusive ends up to 2⁴⁰. Duplicate slots cause a configuration fault until clear or reset. The [loader](deploy/physical.py) additionally rejects overlapping ranges.
3. Deassert cfg_valid after the final byte. Pulse cfg_run for one clock while cfg_ready is high. The table locks for execution. A partial or empty table or simultaneous write and run causes a configuration error.
4. Consume 32-bit token_id on token_valid && token_ready. Tokens remain stable under backpressure, including EOS ID 1. Diagnostic firmware also uses this port for raw values. Observe progress, trap, halted, status and fault_irq. Discard output from failed runs.
5. A dense or MoE command rejection or a software stop blocks new RAM, weight and token requests, CPU acknowledgements and MMIO side effects. Preserve already presented AXI transfers and drain their responses. Hold fault_clear until cfg_ready returns. Restore working memory and reload the map. Clearing does not undo committed writes. Missing responses or RLAST require system-level timeout and coordinated reset.

Progress is (position << 8) | layer with zero-based layers. A CPU exception raises trap. Status is zero on clean halt. Codes 1 and 2 indicate invalid prompt/configuration and vocabulary range. MoE uses 0x100 OR its error mask. Dense range or shape faults use 0x120, expert order uses 0x181 and index count uses 0x201. Codes 0x301–0x307 indicate invalid shard/range/width, unaligned RAM, read error, write error, illegal bridge state, invalid configuration and burst failure, respectively.

## Memory and register map

[image.py](deploy/image.py) loads ELF PT_LOAD segments and writes 47,363 weight/scale pointer pairs according to [model.h](fw/model.h). Unused pointers are zero. It checks the names, types, shapes, sizes and ranges of 93,378 tensors against the shard headers. [run.py](deploy/run.py) checks the pinned file digests before deployment. In memory.txt, R specifies RAM address and local file, W specifies logical slot and read-only path. Regenerate images after moving the raw files.

| CPU address | Purpose |
|---|---|
| 0x00010000 | ELF entry. Stack top 0x03FFFFF0. Static data must fit below 0x03E00000. |
| 0x04000000 | Weight descriptors |
| 0x05100000 | 129,280 compressed token lookup entries |
| 0x05200000 | Engram multipliers followed by 48 primes |
| 0x05400000 | FP32 logits overwritten on the next generation step |
| 0x05800000 | Prompt length, generation budget, hidden width and token IDs |
| 0x10000000–0x1FFFFFFF | 256 MiB banked KV aperture |
| 0x20000000–0x3FFFFFFF | RoPE and compressed YaRN tables for the requested positions |
| 0x40000000 | MMIO base, register numbers multiplied by four |
| 0x80000000–0xFFFFFFFF | Scalar weights with high 17 bits selected by register 0 |

Registers 1–3 write token, halt code and progress. Registers 4–8 push dense activations, start, set K, set rows/format and read the blocking FP32 result. Registers 9–15 issue MoE commands, push activation, start a gate row, read expert ID/alpha, start three-matrix DMA, read BF16 and read errors. Registers 16–27 specify six 48-bit base addresses as low 32 and high 16 bits. Registers 28 and 29 hold the alternate gate high word and scale. Register 30 selects the KV aperture bank.

Register 9 encodes H/32 in bits 7–0, F/32 in bits 15–8 and host gate bypass in bit 16. Use 1–160 hidden blocks and 1–72 FFN blocks. Invalid dimensions or writing 10, 11 or 13 while the MoE engine is idle halt the SoC with 0x101. The standalone engine still reports a rejected command through done and error bit 0. Firmware must order pushes, gate rows and expert dispatches correctly within a valid command.

A full-width **512-byte slot** contains 256 bytes of packed KV E2M1 values, 32 bytes of E4M3 scales, 64 bytes of packed index keys and four UE8M0 scale bytes. Even elements occupy the low nibble. Each scale covers 16 KV or 32 index elements. Only 356 bytes are written. Each of four sources has 2²⁰ slots across two 256 MiB banks. Register 30 selects `16 + 2*source + (index >> 19)`. The window offset is `(index & 0x7ffff) << 9`. Rebuild firmware and initialize a fresh work area when changing layouts.

## Interfaces and buffering

Local RAM uses a 35-bit, four-byte-aligned address and four byte strobes. Zero strobes mean read. Logical weight addresses concatenate an eight-bit one-based slot with a 40-bit byte offset including the header. Return the requested 1, 2, 4, 8 or 32 bytes in the low lanes. weight_span is the remaining matrix payload including this beat, or zero for scale and scalar reads. Ready completes the local request with data on the same edge.

The [Lite bridge](rtl/ds_axi_bridge.sv) handshakes AW and W independently. Aligned weight reads use IDLE, XLATE, AR, RX and ACK. Unaligned reads crossing an eight-byte boundary require two transactions. The bridge checks the entire requested range. RAM address bit 2 selects the half-word lane on the 64-bit bus.

A stop cancels the local completion even if the external address or response is stalled. Presented channels drain, errors remain visible and a split read never acknowledges a partial word. The burst top keeps separate synchronous shard lookups for Lite and stream. Each holds its previous slot while the other is selected. The core still presents one logical weight request per cycle. Independent lookup ports alone cannot overlap two new core requests.

The [burst engine](rtl/ds_axi_stream.sv) uses one ordered ID. The fabric must support narrow transfers. Each burst ends within a 512-byte boundary and therefore within 4 KiB. A partial final word uses one to three eight-byte beats. The 32-beat FIFO includes two front words for unaligned assembly. Translation and bounds checking use separate cycles. Response errors, unexpected RLAST, noncontiguous requests and range violations cause faults. Outstanding sets read concurrency. CacheBits sets cache index width. DenseLanes supports 8 or 32 with corresponding 64- or 256-bit weight ports. There is no burst write path, independent KV DMA, asynchronous bridge or PHY.

The [CPU cache](rtl/ds_cpu_cache.sv) holds 4,096 direct-mapped four-byte lines, each with a 21-bit physical tag and valid bit. Lookahead probes a synchronous single-port array. Clear and commit take priority. A hit requires the real request and matching physical tag and index. Read misses fill the cache, full stores write through and allocate after acknowledgement, and partial stores invalidate. Startup clears one line per clock. MMIO and weights bypass the cache. No other bus agent may modify work RAM during execution.

## Arithmetic and schedule

1. Load 5,120 BF16 embedding values into four residual streams with initial pre weights [1,0,0,0]. Layers 1 and 14 hash 2/3/4-grams, retrieve 24 Engram vectors and add their gated contributions.
2. Each attention or FFN sublayer collapses residuals with the preceding pre weights and computes the next pre, current post and 4×4 mixing matrix with 20 Sinkhorn iterations. Normalize, run the operator and remix the residual columns.
3. Attention uses rank 1,280 queries, 64 heads of dimension 512, 64 rotary dimensions and a 128-position window. Layers 2, 8 and 14 compress pairs. Layer 20 compresses single positions. Other compressed layers reuse their source. Project index keys from the latent before rotating KV.
4. Layers 2, 8, 14, 20, 24, 28, 32 and 36 update retrieval. Keep all entries up to 512. Above that, use 32 index heads of dimension 128 and weighted ReLU scores, preferring lower positions on ties. Layer 20 also retains 2,048 eight-entry candidate blocks including the latest. Later retrieval uses that mask. Combine ordered entries, local window and attention sink in stable softmax. Undo rotation and project in eight groups.
5. The [MoE frontend](../docs/design.md) selects six of 384 routed experts plus a shared expert. Inputs with magnitude at least 32 or gate frontend overflow use a dense projection fallback. The final collapse, RMSNorm and 129,280-row head execute only when logits are needed. Greedy generation feeds back the selected ID until EOS or the length limit.

Dense stores eight BF16 activations per masked 128-bit SRAM word. Compact uses one 4096 × 128 bank, burst uses four 1024 × 128 banks. They accept up to 8/4/2 or 32/16/8 FP8/BF16/FP32 weights per beat. Only the lower quarter requires full FP32 multiplication. The 1024 × 8 scale bank fills on the first row of each 32-row tile. Each 32×32 tile uses a UE8M0 scale for E4M3FN. Column counters advance on acceptance. Multiply, align, reduce and accumulate into Q40.56 before FP32 rounding. The pipeline drains in five or seven stages followed by absolute value, normalization and encoding. Format codes 0/1/2 are FP32/BF16/FP8. Require positive rows, K divisible by 32 in [32,32768] and exactly K pushes. Invalid shapes issue no weight request.

Dense counts a maximum of 32,768 writes and retains an overflow indication until start. Extra pushes cannot overwrite early values. A simultaneous push and start rejects the command. The dense sign operations split 96-bit negation into three 32-bit slices. SwiGLU computes the signed floor and rounding decision first, then adds a one-bit increment in a separate stage. Exact half ties round away from zero. The extra pipeline clock is absorbed by the MoE phase drain.

[Expert DMA](rtl/ds_stream_dma.sv) sends four gate BF16 values per read, 16 packed FP4 routed weights or eight shared FP8 weights. A two-slot queue preserves payload and scale under backpressure. During a gate row, the next word can arrive while the frontend takes one BF16 value per cycle from the current word. The head advances only after acceptance of lane 3. Each FP4 word takes two dot-product clocks. W1 and W3 alternate by row. W2 streams across rows with pauses for scale reads. K divisible by 256 permits eight scales per fetch. Other widths fetch one scale at a time.

At full width the gate consumes at least 384 × 5,120 cycles. The seven experts require 7 × 3 × 5,120 × 2,304 MACs. At eight MACs per clock the two sequential phases need at least **32,931,840 clocks** before overhead. Achieving [the 12M target](https://github.com/Arcadia-1/deepseek-rtl/issues/16) requires more parallel compute and corresponding weight delivery. Burst replay reports both normalized useful payload bytes and accepted beats per clock over the first AR presentation through the last accepted response.

RV32IM uses software floating point for normalization, exponentials, Sinkhorn, rotation, index scoring and attention reductions. Fixed-point underflow, table approximations, rounding, limited scale ranges and differences from TileLang reduction order can change routing and token choices. Full-weight error and generation quality are still unmeasured.
