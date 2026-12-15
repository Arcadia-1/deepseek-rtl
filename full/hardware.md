# DeepSeek-V4.1-Flash-1214 compute subsystem

[ds_soc](rtl/ds_soc.sv) integrates a PicoRV32 RV32IMC core, [dense projection](rtl/ds_dense.sv), [burst expert DMA](rtl/ds_wide_dma.sv) and the [MoE engine](../rtl/ds_chip.sv) in a single clock domain. The host provides tokenization, image loading and ID decoding. System integration provides external memory, clocks, reset, controllers and PHYs. The 667-bit burst boundary connects to on-chip interconnect. See the [ASIC implementation guide](flow/README.md).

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

Progress is (position << 8) | layer with zero-based layers. A bus fault preserves the last progress value through the core reset. A stalled token stays valid until accepted even on a fault. Drain it and discard the failed invocation before requesting a restart. A read of the token register returns zero once the weight bus is free. A CPU exception raises trap. Status is zero on clean halt. Codes 1 and 2 indicate invalid prompt/configuration and vocabulary range. MoE uses 0x100 OR its error mask. Dense range or shape faults use 0x120, expert order uses 0x181 and index count uses 0x201. Codes 0x301–0x307 indicate invalid shard/range/width, unaligned RAM, read error, write error, illegal bridge state, invalid configuration and burst failure, respectively.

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
| 0x80000000–0xFFFFFFFF | Read-only scalar weight data with high 17 bits selected by register 0 |

### CPU access checks

Only the first 256 bytes at 0x40000000 decode as control space. The rest of the MMIO quadrant has no aliases. Every MMIO store requires all four byte strobes. PicoRV32 presents a word address for a load, so a subword load from a result register still consumes the whole result. Use word loads for results.

| Register numbers | Read | Write |
|---|---|---|
| 0, 2–7, 9–11, 13, 16–30 | Forbidden | Control or data |
| 1 | Zero | Token |
| 8, 12, 14 | Blocking result from an active engine | Forbidden |
| 15 | Engine status | Forbidden |
| 31 | Gate-table support | Bias during an active wide MoE command |
| 32–39, 42–44 | Forbidden | Prefill only |
| 40, 41 | Capacity or zero | Prefill only |
| 45 | Ordered dot result on prefill only | Prefill only |
| 46 | Dot capacity or zero | Forbidden |
| 47–63 | Forbidden | Forbidden |

Status **0x126** halts the CPU on a reserved or mirrored address, forbidden direction, instruction fetch from MMIO or the scalar weight aperture, partial MMIO store, scalar weight store, idle result read, idle bias write or second start of an active MoE command. Partial writes to implemented prefill ports keep their specific codes 0x121 (32–40) and 0x123 (41–45). An invalid access cannot publish a token, consume a result, change configuration or launch a transfer. Older posted RAM stores drain before the access. An earlier command may already have issued external traffic. Follow the normal fault recovery procedure above.

While a dense result is outstanding, only reads of register 8 and independently produced MoE results at 12 and 14 can proceed in control space. Waiting for the weight bus to become free would block the only CPU capable of retiring the dense row. Other MMIO and scalar weight accesses at this point halt with 0x126. Ordinary RAM accesses remain legal.

On the shared host, `make -C full mmio-test` exercises the compact and burst interfaces through CPU programs. It checks forbidden directions, partial stores, address aliases, idle reads, capability probes, reset, an outstanding dense row under AXI stalls and a complete seven-expert bypass command with synthetic weights. `prefill-build` and `stack-build` repeat the halt suite with the optional ports enabled.

### Register protocol

Registers 1–3 write token, halt code and progress. Registers 4–8 push dense activations, start, set K, set rows/format and read the blocking FP32 result. Registers 9–15 issue MoE commands, push activation, start a gate row, read expert ID/alpha, start three-matrix DMA, read BF16 and read errors. Registers 16–27 specify six 48-bit base addresses as low 32 and high 16 bits. Registers 28 and 29 hold the alternate gate high word and scale. Register 30 selects the KV aperture bank. Read bit 0 of register 31 for gate-table support. After register 9 and all X pushes, write 384 signed Q16 biases to register 31 in expert ID order, set weight base zero to the matrix start and write register 11 once. The full table arms one contiguous 384-row span. Register 9 clears any previous table. Without a table, register 11 supplies the bias for a single row.

Register 9 encodes H/32 in bits 7–0, F/32 in bits 15–8 and host gate bypass in bit 16. Use 1–160 hidden blocks and 1–72 FFN blocks. With reserved bits clear, invalid dimensions or writing 10, 11 or 13 while the MoE engine is idle halt the SoC with 0x101. The standalone engine still reports a rejected command through done and error bit 0.

### MMIO field widths

Write zeros outside the listed fields. A nonzero reserved bit halts the SoC with **0x126** on that store. The [controller](rtl/ds_moe_mmio.sv) checks the entire CPU word before acknowledging it, marking a descriptor fresh, updating the selected page or bank, pushing an operand or starting an engine. Earlier posted stores drain before the check. For example, bank 128 would otherwise alias bank zero. Rebuild the firmware with the RTL and reinitialize work RAM after a failed invocation.

| Register | Bits supplied by the driver |
|---|---|
| 0 | 16–0 hold logical weight address bits 47–31 |
| 4, 6 | 15–0 hold BF16 activation or K respectively |
| 7 | 25–24 hold format and 17–0 hold row count |
| 9 | 16–0 hold bypass and the two block counts |
| 10 | Native BF16 activation uses 15–0. A bypass score or packed activation uses all 32 bits. |
| 16–27 | Each even register takes a full low word. Each odd register takes bits 15–0 of the high word. |
| 29 | 7–0 hold the activation scale |
| 30 | 6–0 select the physical bank |

### Scalar weight streams

The [RV32 reader](fw/model.h) takes a descriptor base, byte displacement, positive element count and width of 1, 2 or 4 bytes. The base and displacement must be naturally aligned. Before adding the displacement, firmware checks the original slot (1–63) and subtracts the original 40-bit offset from the slot capacity. Both the displacement and all requested elements must fit in the remaining bytes. This catches a bad embedding base even when adding a token's row displacement would land at byte zero of a valid adjacent shard. It also covers the large Engram table and scale offsets.

Each stream retains one 32-bit word. A leading partial word is fetched once. The reader then fetches each following word once and extracts only the selected little-endian bytes, BF16 halves or FP32 words. Each refill programs register 0 again, including when two streams alternate or a row crosses a 2 GiB page or 4 GiB low-word boundary. Address bit 63 still folds into a reserved page bit to prevent truncation on an RV32 store. The hardware treats this aperture as data only. A jump to a mapped weight page must fault before a scalar weight request.

Firmware stops with 0x126 for a malformed span or an attempt to consume an exhausted stream. A structurally valid span still goes through the hardware map on each refill. An absent mapping or a read outside its configured length produces 0x301. A read response error produces 0x303. A late failure may follow earlier successful accesses. Discard output and restore work RAM before restarting. These checks cannot detect a different legal tensor or corrupted in-range contents. Verify the checkpoint and generated descriptors before loading them.

### Matrix setup and reuse

The dense, projection and MoE engines share the physical pointer registers. Before **each** dense or projection launch, write K (6), rows and format (7), and both halves of the weight address (16 and 17). FP8 and all tiled projections also require both halves of the scale address (18 and 19). A zero half must be written explicitly. Reads of capacity registers leave setup intact. Only accepted writes count. The [firmware](fw/main.c) and [tile driver](fw/projection.h) already program these fields for each command.

Both launch types consume the entire setup. Reset, MoE start, the last MoE input, a gate launch, an expert ID read and an expert launch also discard pending matrix fields. Finish any CPU-pushed vector with a dense launch before using projection DMA. The shared vector bank must be empty when the projection starts.

An incomplete dense launch halts with 0x120. An incomplete projection or a projection mixed with CPU pushes halts with 0x121 before reading its first activation. A second launch while a dense row is outstanding still reports 0x126. Follow the fault recovery procedure before retry. The guard checks that fields were supplied. Software remains responsible for the tensor identity, address contents and correspondence between the requested shape and the weights.

On simhost, `make -C full mmio-test` includes a [16-step bounded check](tests/matrix_contract.sv) of the field masks and matrix programming with the MoE engine idle. Require one proof and two witnesses. The first reaches a dense launch, projection launch and rejected stale retry in order. The second checks a malformed high half with all other required fields present. It probes the controller after rejection. The real CPU halts at the bad store. Directed tests cover active native and bypass phases, soft clear and restart.

The [RV32 tests](tests/matrix_soc.py) omit each field at boot and after a valid command, compare exact FP32 results and count transactions on both AXI channels. A bank overflow or jump into weights must allow exactly the earlier work store. Production firmware reads synthetic embedding descriptors with distinct 0x126, 0x301 and 0x303 outcomes. The [stream test](tests/scalar_soc.py) checks independent slot selection, retained lanes, boundary crossings and exhaustion. Run `make -C full mmio-test` and `make -C full stack-build` on simhost to cover all four AXI configurations.

### MoE transfer order

The [MMIO controller](rtl/ds_moe_mmio.sv) advances on accepted CPU transactions. It permits backpressure while a transfer can complete without another CPU command. A request that requires the blocked CPU to supply missing data first halts with 0x126.

1. For native routing, write H activations to register 10. Then supply either 384 individual rows or the wide bias table. Write both halves of base zero after the last activation and again for every row launch. In table mode provide exactly 384 biases followed by a single launch. Reading the capability does not advance the table. Do not mix the two modes.
2. For bypass routing, send 384 scores followed by H/8 packed activation words. Each write to register 10 must have its own upper half from register 28. Supply register 29 once at the start of each four-word activation group. No gate DMA runs in bypass mode.
3. Read register 12 exactly once for each expert. After that read, write all 12 halves of the six pointers to registers 16–27 in any order. Start the expert with register 13. A previous expert's addresses cannot authorize a new transfer. Dense and projection launches also consume pointer validity. Address freshness does not establish tensor identity or shape.
4. After each routed launch, the next expert-ID read can wait for the previous DMA to drain. Only the shared expert launch enables result reads. Consume H words from register 14 before emitting a token, starting another MoE command or stopping successfully. A nonzero software error can still terminate an interrupted operation. Missing external responses require the system timeout described above.

### Compressed cache

A full-width **512-byte slot** contains 256 bytes of packed KV E2M1 values, 32 bytes of E4M3 scales, 64 bytes of packed index keys and four UE8M0 scale bytes. Even elements occupy the low nibble. Each scale covers 16 KV or 32 index elements. Only 356 bytes are written. Each of four sources has 2²⁰ slots across two 256 MiB banks. Register 30 selects `16 + 2*source + (index >> 19)`. The window offset is `(index & 0x7ffff) << 9`. Rebuild firmware and initialize a fresh work area when changing layouts.

## Interfaces and buffering

Local RAM uses a 35-bit, four-byte-aligned address and four byte strobes. Zero strobes mean read. Logical weight addresses concatenate an eight-bit one-based slot with a 40-bit byte offset including the header. Return the requested 1, 2, 4, 8 or 32 bytes in the low lanes. weight_span is the remaining contiguous burst span, including this beat. It covers gate weights, expert tiles, aligned-length expert scale prefixes and dense payloads. Scalar reads, dense scales and short expert scale tails use zero. Ready completes the local request with data on the same edge.

The [Lite bridge](rtl/ds_axi_bridge.sv) handshakes AW and W independently. Aligned weight reads use IDLE, XLATE, AR, RX and ACK. Unaligned reads crossing an eight-byte boundary require two transactions. The bridge checks the entire requested range. RAM address bit 2 selects the 32-bit write lane. Reads return the full aligned 64-bit line to the cache. The bridge registers `ARPROT[2]` with the selected read address and holds both through backpressure. CPU instruction refills set this bit. Data, DMA and weight reads clear it. The other protection bits and `AWPROT` stay zero.

A stop cancels the local completion even if the external address or response is stalled. Presented channels drain, errors remain visible and a split read never acknowledges a partial word. The burst top keeps separate synchronous shard lookups for Lite and stream. Each holds its previous slot while the other is selected. The core still presents one logical weight request per cycle. Independent lookup ports alone cannot overlap two new core requests.

The [burst engine](rtl/ds_axi_stream.sv) uses one ordered ID. The fabric must support narrow transfers. Each burst ends within a 512-byte boundary and therefore within 4 KiB. A partial final word uses one to three eight-byte beats. The 32-beat FIFO includes two front words for unaligned assembly. Translation and bounds checking use separate cycles. Response errors, unexpected RLAST, noncontiguous requests and range violations cause faults. Response checks continue during cancellation and draining. The actual RLAST retires a credit even when its position is wrong. Outstanding sets read concurrency. CacheBits sets cache index width. DenseLanes supports 8 or 32 with corresponding 64- or 256-bit weight ports. There is no burst write path, independent KV DMA, asynchronous bridge or PHY.

Both AXI tops enable the [8-byte cache line](rtl/ds_cpu_cache.sv) and compressed instructions. The 16 KiB data capacity uses 2,048 direct-mapped lines, each with a 21-bit physical tag, two valid bits and two words. A read miss fills both words. Reset sweeps all rows. The bare local top retains a four-byte RAM interface.

PicoRV32 look-ahead can read the existing single-port array one cycle before a CPU RAM store. The cache holds that result through backpressure. At store acceptance it compares the probed row and physical tag against the actual request, including the selected KV bank. A matching store probe preserves a valid neighbor. A byte or halfword update merges only the strobed bytes and retains the target's previous validity. A full word always becomes valid. With no matching store probe, only a fully written word can remain valid. A speculative read cannot authorize a merge. Invalidation, reset and any array write cancel previous probes. DMA writeback invalidates the entire indexed row.

The burst top exposes `ProbeStores=0` as an experimental control for measuring the cost of discarding the neighbor. It leaves the line width, read fill, posting and firmware unchanged. The single-word configuration skips store probes.

The burst [eight-entry write queue](rtl/ds_store_queue.sv) captures translated addresses and byte masks. Cache hits can complete while older writes drain. A cache miss waits for all queued stores, including any partial update, to complete. MMIO, bank changes, scalar weights, DMA launches, token transfer, progress and clean halt are fences. A bus error stops the core. Posted writes have imprecise error attribution. A stopped core issues no new requests, the AXI bridge drains presented channels, and reset drops unissued entries. Reinitialize RAM after a fault. The CPU owns work RAM except during an optional projection or residual DMA transfer.

## Private CPU stack

`StackRam=1` on [ds_soc_burst](rtl/ds_soc_burst.sv) uses a [2,048-word stack SRAM](rtl/ds_stack_ram.sv) in the top 8 KiB of the existing linker reservation. The default is zero. Both configurations use the same stack pointer and firmware. The upper limit of each range below is exclusive.

| Physical range | Owner and access |
|---|---|
| [0x00010000, 0x03E00000) | Code and static data. Projection, residual and dot commands must keep every byte inside this range. Firmware must protect code and constants. |
| [0x03E00000, 0x03FFE000) | CPU stack space for deeper frames, with ordinary cache and posted writes |
| [0x03FFE000, 0x04000000) | CPU stack SRAM when enabled. Bypass both cache and write queue. No external read or write. |

Decode the physical address after the bank translation. Bank zero can access the same local words via the aperture. A nonzero bank with the same low bits reaches a separate physical address. Local stores use four byte enables and take priority over speculative reads. A matching look-ahead allows the CPU to consume a load on its request cycle. Missing or incorrect hints require a synchronous read. Older external stores can drain concurrently. MMIO, DMA launches and completion still require a drained external queue.

Hard and soft reset invalidate probes and restart a 2,048-cycle zero sweep in parallel with the cache sweep. Block local access until every word is initialized. The loader must never place data in private stack RAM. External RAM dumps omit this range when enabled. DMA bounds enforce the entire 2 MiB stack reservation in both configurations, including the external portion. A descriptor ending exactly at 0x03E00000 is valid if all other constraints hold.

## Causal projection DMA

Enable `Prefill=1` on the burst top with 64-bit cache lines. Register 40 reads the capacity (four, or zero if absent). Firmware checks this before starting. Program weight and scale bases 0 and 1, K in register 6, FP8 and rows in register 7, then write per-position source pointers to registers 32–35 and destination pointers to 36–39. Write the number of active positions minus one to register 40. Descriptors are consumed once. Use only full-word stores, K in 32..8192 divisible by 32, nonzero rows, and four-byte aligned buffers wholly within [0x10000, 0x03E00000). Active destinations must be disjoint. Firmware owns these buffers and keeps code and stack out of the destination ranges. All sources are captured before any writeback. Each input is a finite, unquantized BF16 value in the upper half of a 32-bit word with zero low bits. Ignore an unused adjacent word when the buffer starts or ends halfway through a line. Each result is rounded from FP32 to BF16 with ties to even and stored in the upper half of a zero-padded word.

The [activation quantizer](rtl/ds_fp8_block.sv) alternates between two groups of 32 entries in one 64 × 16 synchronous register file. For each group set `s = 2^ceil(log2(max(1e-4, max(abs(x))) / 448))`. Round `x/s` to E4M3FN with ties to even, including subnormal codes, and reconstruct the BF16 product with `s`. Canonicalize both signs of zero to positive zero. The exponent and fraction comparisons implement the scale without division or a logarithm unit. A slot holds ownership of its vector bank until its last reconstructed value has been written.

The CPU drains posted stores before launch. During the command only the projection controller owns RAM. The ordinary dense engine supplies a single matrix and scale request stream to all active engines. Each output group is retained until all writes complete. Every committed write invalidates the corresponding CPU cache row. Release the CPU after the final response. Invalid descriptors, nonzero input padding, nonfinite operands, reconstruction overflow and lockstep failures halt the projection controller with 0x121. Unsupported firmware stops with 0x122. Reset and restore RAM before retrying a failed command. In tiled mode progress identifies the first position in the group and the current layer. Only the reduced `DS_LONG_WINDOW` diagnostic firmware also reports the individual query position during sparse retrieval. Progress bits 31–30 mark entry (2) and exit (1). Bits 27–8 carry the position and bits 7–0 the layer.

## Residual transform

The `Prefill=1` burst configuration shares its RAM ownership and cache invalidation path between the projection and [residual controllers](rtl/ds_residual_dma.sv). Firmware uses a single doorbell per transform. Read register 41 to check for capacity 20 before any launch. Firmware stops with 0x124 if unavailable. All register writes must be full words.

| Register | Write operation |
|---|---|
| 41 | Append one finite FP32 coefficient. Supply four pre coefficients for collapse or four post coefficients followed by the 4 × 4 mixing matrix in input-major order for expansion. |
| 42 | Base address of the four consecutive H-element residual streams |
| 43 | Base address of H elements for the collapse output or expansion input |
| 44 | Launch with H in bits 15–0, expansion in bit 16 and all other bits zero |

Use disjoint word-aligned buffers wholly within [0x10000, 0x03E00000). Each element holds BF16 in its high half with the low half clear. H must be a multiple of 32 from 32 through 5,120. The CPU drains older stores before launch, waits for the last write response and invalidates each written cache row. A successful command consumes the two pointers and the coefficient list.

For each column, collapse starts from positive zero and adds the four weighted residuals in stream order. Expansion seeds four accumulators with the corresponding post coefficient times the sublayer output. Each old residual then contributes to all four outputs before the first in-place write. The [pipeline](rtl/ds_mix_mac.sv) uses a 24 × 8 significand multiply, separate binary32 rounding of product and sum, gradual underflow, and ties to even. Round each final sum to BF16 once. Nonfinite data, nonzero padding, arithmetic overflow, malformed commands and out-of-range spans stop the core with 0x123. Restore working RAM before retrying because earlier columns can already have committed.

## Ordered dot product

The same controller supports a read-only command on `Prefill=1`. The tiled firmware checks register 46 for a capacity of 20,480 elements and stops with 0x125 if unavailable. The hardware returns zero capacity when absent.

1. Write two word-aligned byte addresses to registers 42 and 43. Do not submit coefficients. Both spans must fit in [0x10000, 0x03E00000). They may overlap.
2. Write the element count to register 45, a full word between 32 and 20,480 inclusive and divisible by 32. The doorbell drains older stores and consumes both pointers. The CPU waits while the DMA owns RAM.
3. Read the binary32 result from register 45. The result is valid after completion and resets to zero on reset. A failed transaction halts the SoC. Reset before retrying.

The controller uses one aligned 64-bit RAM read per touched line per operand. Identical pointers fetch one stream for a sum of squares. Each input is a finite BF16 value in bits 31–16 with bits 15–0 clear. Unused neighbors outside the span are ignored. Starting at +0, process indices in ascending order. Round each product and each sum separately to binary32 with ties to even. The next term waits for the preceding rounded sum. There is no final BF16 rounding, RAM write or cache invalidation. A bad command, operand or overflow raises 0x123. An AXI read response error raises 0x303 through the bridge.

The firmware uses this command for the sum in RMS normalization, attention query-key products and sparse index scores. The inverse square root, normalization scaling, rotary embeddings, softmax and weighted sum of values still execute in firmware. The serial firmware remains an independent software reduction control.

## Arithmetic and schedule

1. Load 5,120 BF16 embedding values into four residual streams with initial pre weights [1,0,0,0]. Layers 1 and 14 hash 2/3/4-grams, retrieve 24 Engram vectors and add their gated contributions.
2. Each attention or FFN sublayer collapses residuals with the preceding pre weights and computes the next pre, current post and 4×4 mixing matrix with 20 Sinkhorn iterations. Normalize, run the operator and remix the residual columns.
3. Attention uses rank 1,280 queries, 64 heads of dimension 512, 64 rotary dimensions and a 128-position window. Layers 2, 8 and 14 compress pairs. Layer 20 compresses single positions. Other compressed layers reuse their source. Project index keys from the latent before rotating KV.
4. Layers 2, 8, 14, 20, 24, 28, 32 and 36 update retrieval. Keep all entries up to 512. Above that, use 32 index heads of dimension 128 and weighted ReLU scores, preferring lower positions on ties. Layer 20 also retains 2,048 eight-entry candidate blocks including the latest. Later retrieval uses that mask. Combine ordered entries, local window and attention sink in stable softmax. Undo rotation and project in eight groups.
5. The [MoE frontend](../docs/design.md) selects six of 384 routed experts plus a shared expert. Inputs with magnitude at least 32 or gate frontend overflow use a dense projection fallback. The final collapse, RMSNorm and 129,280-row head execute only when logits are needed. Greedy generation feeds back the selected ID until EOS or the length limit.

Dense stores eight BF16 activations per masked 128-bit SRAM word. Compact uses one 4096 × 128 bank, burst uses four 1024 × 128 banks. They accept up to 8/4/2 or 32/16/8 FP8/BF16/FP32 weights per beat. Only the lower quarter requires full FP32 multiplication. The 1024 × 8 scale bank fills on the first row of each 32-row tile. Each 32×32 tile uses a UE8M0 scale for E4M3FN. Column counters advance on acceptance. Multiply, align, reduce and accumulate into Q40.56 before FP32 rounding. The pipeline drains in five or seven stages followed by absolute value, normalization and encoding. Format codes 0/1/2 are FP32/BF16/FP8. Require positive rows, K divisible by 32 in [32,32768] and exactly K pushes. Invalid shapes issue no weight request.

Dense uses effective exponent one and a zero hidden bit for finite subnormal BF16 and FP32 operands. Products below the Q40.56 resolution still truncate. Invalid inputs, invalid scales and accumulator overflow cancel the row and remaining command. The bridges drain transactions already offered. The firmware emits one-byte E4M3FN NaN code 0x7F and clamps infinities to signed maximum finite codes. The Q10.24 quantizer retains the full unsigned magnitude including a BF16 carry to 512. If Q40.24 rounding would produce positive 2^39, both fixed and BF16 outputs saturate together at BF16 0x52FF.

Dense counts a maximum of 32,768 writes and retains an overflow indication until start. Extra pushes cannot overwrite early values. A simultaneous push and start rejects the command. The dense sign operations split 96-bit negation into three 32-bit slices. SwiGLU computes the signed floor and rounding decision first, then adds a one-bit increment in a separate stage. Exact half ties round away from zero. The extra pipeline clock is absorbed by the MoE phase drain.

The [compact DMA](rtl/ds_stream_dma.sv) alternates individual W1 and W3 rows. Its 64-bit word carries 16 FP4 weights over two compute clocks or eight FP8 weights over one. The [burst DMA](rtl/ds_wide_dma.sv) instead reads 32 consecutive W1 rows followed by the matching W3 tile. After quantization, W2 consumes the hidden vector in ascending row order. Each tile preloads K routed scale bytes or K/32 shared scale bytes into a single-port 160 × 256 store. A short shared tail uses single-byte reads. Scale and payload spans serialize. Two output slots retain weights and scales across stalls.

In standalone Wide mode each native X push still carries one BF16. Gate packets carry four BF16 weights in bits 63–0 and bias in bits 95–64. The alternate routing and X format stays in the low 64 bits. A full routed packet contains 64 low-nibble-first FP4 weights with one scale byte per 32 elements. Odd K/32 uses the low 128 bits and one scale per transfer, including across DMA row boundaries. Shared packets carry 32 FP8 weights and one low scale. The [tile](../rtl/ds_token_tile.sv) rounds each 32-element group independently before adding. Masked 576-bit X and hidden banks store eight independent 72-bit slices per address. A separate read cycle follows the final hidden write. Single-packet W2 rows leave a read cycle between partial sum writes for later experts.

The 384 × 5,120 gate takes at least 491,520 compute clocks with four BF16 lanes. Six routed experts take 3,317,760 clocks at 64 MACs per clock and the shared expert takes 1,105,920 at 32. This **4,915,200-clock floor** excludes loading, phase changes, scale traffic, CPU work and external stalls. Test the [12M target](https://github.com/Arcadia-1/deepseek-rtl/issues/16) using actual cycle counts. Report useful weight bytes and raw AXI beats separately over the first AR through the last R handshake.

RV32IMC uses software floating point for normalization, exponentials, Sinkhorn, rotation, index scoring and attention reductions. Fixed-point underflow, table approximations, rounding, limited scale ranges and differences from TileLang reduction order can change routing and token choices. Full-weight error and generation quality are still unmeasured.
