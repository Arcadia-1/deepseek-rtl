# ICsprout55 implementation and timing

The implementation target is **ICsprout55 v2 SC9T BASIC SVT**. The 667-bit `ds_soc_burst` interface defines the on-chip compute subsystem boundary. Integration connects it to a NoC, memory controllers and system control. Package pads, external memory PHYs and clock-domain crossings require separate integration.

## Two-clock integration handoff

[The optional two-clock burst top](../hardware.md#optional-two-clock-weight-interface) adds independent memory clock and coordinated reset pins. Keep the original single-clock top as a separate implementation. On simhost run `make -C full cdc-test cdc-structural cdc-soc-test` after environment setup. The isolated structural job checks the depths, widths, ports and clock directions in `build/cdc-hierarchy.json`. The integrated job also checks the flattened SoC for loops and combinational handshakes. The ordinary single-clock inventory excludes the two FIFOs.

The recovery test uses a core period of 10 simulation units and memory periods of 6 and 14. Each run checks both half-periods after reset release and reports its ratio only after the fault, drain and restart sequence passes. Require both lines from the unmodified timing build with no zero-delay warning waiver. These simulation ratios do not establish a physical frequency.

- The default request payload store is 8 × 53, written on `core_clk` and read on `mem_clk`. The 8 × 259 response store uses the opposite directions. Both need independent 1R1W clocks, a one-cycle enabled read and held output while disabled. Qualify an authorized macro or explicitly cost and time a register implementation. Same-address read and write must never coincide.
- Preserve both stages of each Gray pointer synchronizer and the reset release chains. Check domain crossings and reset recovery/removal after mapping. Constrain each source Gray register to the first receiving stage for maximum datapath delay and bus skew within one fast clock period including margin. Verify these constraints survive exception ordering. Time the second stages in the receiving domains and inspect synchronizer placement and MTBF. Check minimum asynchronous reset pulse widths and endpoint reset coverage.
- The standalone `ds_icg` model is transparent while the clock is low. With `DS_ICS55_ICG` defined, provide a private `ds_ics55_icg` adapter with `clk_i`, `en_i`, `test_en_i` and `clk_o` ports. Verify the actual library polarity, enable timing, minimum pulse width and scan behavior. No engine clock is gated by this wrapper yet.

Single-clock block STA, generic FIFO simulation and a correct post-reset token do not establish physical CDC safety, scan coverage or power savings. Keep process views private and list missing adapters or constraints in #13.

## Shared Linux worker

Use a clean checkout and record the Git SHA, Yosys/ABC and OpenSTA versions and all return codes. Prerequisites include Python 3.11+, uv, Docker, curl, Yosys with yosys-config, ABC and network access. The historical baseline used Yosys 0.65, Verilator 5.048 and OpenSTA 2.0.17. The [shared worker report](https://github.com/Arcadia-1/deepseek-rtl/issues/22#issuecomment-7715245115) records Yosys 0.71, Verilator 5.054, Icarus 14.0 development and Verible v0.0-4318-g18044dc8 for 1f2b421, with generic replay fixed at 275e83f. Use Yosys ≥ 0.71, Verilator ≥ 5.054 and Icarus ≥ 13. The [container](Dockerfile.sta) builds [OpenSTA 3eb8c695](https://github.com/The-OpenROAD-Project/OpenSTA/commit/3eb8c695ffd3e65eba8ff7c9db072f0cc51351fc) and pinned CUDD from source. Backend qualification is pending.

If Yosys or Verilator is missing, the Linux worker can build both with the optional script below. Use a fresh prefix with CMake ≥ 3.28, C++ compiler, git, gawk, autoconf, make, flex, bison, Python, Perl, help2man, pkg-config, Tcl, zlib, readline, libffi and libfl development packages. Install Icarus and Verible separately.

```sh
export SIMHOST_TOOLS="$HOME/ds1214-tools-071"
sh full/flow/simhost-tools.sh
export PATH="$SIMHOST_TOOLS/bin:$PATH"
unset VERILATOR_ROOT
```

Archive `full/build/eda-versions.txt` and `full/build/ics55/opensta-version.txt` with each run.

```sh
make -C full env
make -C full toolchain structural
make -C full ics55
full/build/venv/bin/python full/flow/timing.py --require 250
full/build/venv/bin/python full/flow/timing.py --require 500
```

Preserve failures at each frequency. The flow saves the CSV before applying the requested gate. Run the two stricter checks separately even when the preceding gate fails. Stop and investigate missing or malformed reports.

For technology-independent checks, `make synth` from the repository root produces the standalone generic replay netlist. `make -C full synth axi-synth burst-synth` generates generic netlists of the three subsystem tops with memories retained. Only the separate ICsprout55 flow below uses process timing libraries.

1. [ics55.py](ics55.py) downloads the pinned [ICsprout55 release](https://github.com/openecos-projects/icsprout55-pdk/releases/tag/v2-2026.10.28) into the ignored build area and checks the archive and three Liberty digests. Review the [official usage terms](https://github.com/openecos-projects/icsprout55-pdk) before use. Keep licensed libraries, views and layouts out of the public repository.
2. [block.sh](block.sh) checks for the Yosys Brent–Kung LCU map and maps each block once against TT. ABC targets 1,800 ps with BUFX2 drive and 5 fF load. [cells.py](cells.py) excludes X0P5 and CLK-prefixed cells from ordinary logic and audits the resulting cell types. Inspect the actual mapped critical paths, since ABC can restructure the prefix network.
3. [OpenSTA](block.tcl) analyzes the same block netlist at SS 1.08 V 125 °C, TT 1.20 V 25 °C and FF 1.32 V −40 °C at periods of 10, 4 and 2 ns. The [SDC](block.sdc) uses ideal clocks, setup/hold uncertainties 0.10/0.03 ns, input delays 0.30/0.10 ns, output delays 0.30/−0.05 ns, BUFX2_9TSVT input drivers and 5 fF load. The design fanout limit is 16. [Control nets](fanout.sh) with 8 and 24 sinks must yield zero and positive violation counts respectively. Each case requires zero reported max slew, capacitance and fanout violations. Audit the available Liberty limits and document any unconstrained electrical checks. No false paths or multicycle exceptions are declared.
4. [timing.py](timing.py) requires all nine reports per block in the current run's `completed-blocks.txt`. The twelve required blocks include `ds_fp8_block`, `ds_host_output`, `ds_moe_mmio` and the complete `ds_residual_dma` arithmetic pipeline and produce 108 reports. Each authorized SRAM bundle adds nine. All three give 135. Missing bundles leave the corresponding timing unqualified. The parser requires setup and hold slack and both TNS reports. Warnings and unconstrained endpoints fail the run. These estimates use default switching activity. Report them separately from activity-based power.

The standalone MoE control block covers accepted-transfer counting, pointer validity and phase checks. In the integrated design also inspect CPU address and strobe decode, command-ready to rejection, result-ready to commit, fault status, token gating and the shared-expert selection path into each DMA. Block timing alone cannot qualify those paths.

## Memory integration

The [logical inventory](memories.csv) comes from the burst hierarchy. Regenerate it in `full/build/memories.csv` with `make -C full structural`. The design requests eleven single-port SRAMs, one independent-read/write SRAM, six local register files and two coefficient ROMs. Two 64 × 80 files receive the same map writes and provide independent synchronous reads. Physical macro counts can differ if a compiler requires tiling. Match one-clock read latency, write priority, mask polarity, collision semantics and both ROM checksums. The vector banks use eight independent 16-bit write enables. A write to the single-port wrapper holds its output. X and hidden banks each have eight 72-bit write slices. The gate bank has four 30-bit slices. Only the stream backlog requires independent SRAM read/write ports. The new 384 × 32 bias file may need physical tiling or a compiled memory. The structural job checks the exact inventory against the tracked CSV.

For the experimental four-position build, `make -C full prefill-structural` audits a separate `build/prefill-hierarchy.json` and exports `build/prefill-memories.csv`. Expect the baseline plus twelve 256 × 128 vector banks with 16-bit masks and three 256 × 8 scale banks. Each extra SRAM has one synchronous read/write port. The activation quantizer adds a 64 × 16 register file with concurrent read and write ports. Expect 26 single-port SRAMs, one independent-read/write SRAM, seven register files and two ROMs. Use `make -C full prefill-synth` for a separate generic netlist (`full/build/soc_prefill_generic.v`) and statistics (`full/build/prefill-stat.txt`). Inspect inferred memories before technology mapping. The residual controller uses 20 coefficient registers and four accumulation registers. Inspect their mapping and the normalize, alignment and rounding paths. Stand-alone timing leaves the companion SRAMs, shared RAM arbitration, cache invalidation, broadcast and integrated top unqualified.

The optional private-stack variant adds one synchronous 2,048 × 32 single-port SRAM with four independent byte enables. Run `make -C full stack-structural stack-synth` and inspect `full/build/stack-memories.csv`, `stack-stat.txt` and `soc_stack_generic.v`. Expect 28 SRAMs, seven register files and two ROMs. Include bank translation, compare, SRAM-to-CPU return, masked write and reset sweep paths during integration.

Use private, absolute directories for the SRAM bundles. Each must contain its adapter and memory-only `ss.lib`, `tt.lib` and `ff.lib` views with matching cell names. Verify each adapter against the behavioral wrappers before timing.

| Environment variable | Required adapter and physical organization |
|---|---|
| `DS_STACK_MACROS` | [ds_sram_sp.sv](../../rtl/ds_sram_sp.sv) for the 2,048 × 32 stack with four byte strobes. Require one synchronous read cycle and held output on write. |
| `DS_STREAM_MACROS` | [ds_sram_dp.sv](../../rtl/ds_sram_dp.sv) for a 32 × 256 synchronous 1R1W AXI backlog or equivalent parallel tiles. Support simultaneous reads and writes to different addresses. |
| `DS_DENSE_MACROS` | [ds_sram_sp.sv](../../rtl/ds_sram_sp.sv) for four 1024 × 128 masked vector banks and a 1024 × 8 scale bank or their physical tiles. |

```sh
export DS_STACK_MACROS=/path/to/authorized/ics55-stack-bundle
export DS_STREAM_MACROS=/path/to/authorized/ics55-stream-bundle
export DS_DENSE_MACROS=/path/to/authorized/ics55-dense-bundle
make -C full ics55
full/build/venv/bin/python full/flow/timing.py --stream --dense --stack --require 250
full/build/venv/bin/python full/flow/timing.py --stream --dense --stack --require 500
```

The dedicated `timing-stream`, `timing-dense` and `timing-stack` make targets require the corresponding bundle and apply the 250 MHz gate. Without a bundle the default run skips that block. There is no flip-flop fallback for the 8,192-bit backlog or 65,536-bit stack. Inspect actual bindings and macro areas separately. Instance counts and matching cell names cannot establish equivalence. Quantizer register files may still map to flops and the SiLU ROM to constant logic. These are early estimates.

Area comes from the buffered TT block netlist. Each memory-backed block uses both the standard-cell and memory Liberty files in the same Yosys statistics pass. The flow removes flattening metadata and rejects unknown cell areas, inconsistent block totals and missing power summaries. Confirm the units and each macro area against its authorized views. A write or a disabled read must hold the single-port output. Test gate and expert prefetch, the last accumulator row, row-to-row dense scale reuse and long backpressure with the actual adapters.

## OpenROAD handoff

**Use the mapped netlist before [buffer.py](buffer.py).** Each block emits `*.raw.v` and `*.raw.json` before the logical fanout tree. The subsequent `*.v` files include an artificial BUFX4 tree and output buffers solely for stand-alone timing. For subsystem place and route, first map the integrated burst top with verified macro bindings and retain its unbuffered netlist. The block script does not generate an integrated physical netlist.

Use physical RC estimates and OpenROAD `repair_design` and `repair_timing`. Record macro placement, power grid, placement, clock tree, routing, extraction, corner setup and hold, constraints, equivalence, SDF replay, switching activity, IR drop, antenna, DRC/LVS and remaining violations in [#13](https://github.com/Arcadia-1/deepseek-rtl/issues/13).

## Historical baseline

The [e9ef265 timing matrix](https://github.com/Arcadia-1/deepseek-rtl/blob/8bd8193f26f3e21f31e2cdb7b509890cf6ed1662/full/reports/ics55/timing.csv) covered seven stand-alone blocks. It passed 21/21 cases at 100 MHz and 3/21 at 500 MHz. Worst SS setup slack at 500 MHz was −5.4162 ns in SwiGLU. This older matrix has no 250 MHz measurements. Full-chip closure and current-revision timing remain open.

## Isolated logic timing without memory views

```sh
make -C full ics55-logic
full/build/venv/bin/python full/flow/timing.py --logic-only --require 250
full/build/venv/bin/python full/flow/timing.py --logic-only --require 500
```

The [cut script](cut_memory.py) removes the elaborated memory instances from the 32-lane dense, AXI stream, wide MoE DMA, private stack and 8-byte CPU cache blocks. For `ds_stack_ram`, require one 2,048 × 32 single-port array. A cut excludes the SRAM read delay and the SoC return mux. For `ds_cpu_cache`, require exactly one 2,048 × 87 single-port array. Inspect the paths from the SRAM output through the tag comparison and byte merge back to its write inputs. Separate input and output budgets cannot establish that the whole read-to-write path meets a cycle. The cache also needs an integrated check of PicoRV32 look-ahead, the posted queue and DMA invalidation with authorized memory timing and switching activity. It exposes every data, address, mask and enable connection at the block boundary. Inspect each *.ports.txt. The standard IO budgets apply to those ports. This measures logic paths only and excludes memory clock-to-Q, setup, hold, internal paths, true loads, area and power. No fabricated SRAM timing views are used. The 45 cases use a separate full/build/ics55-logic-only directory, explicit DS_SCOPE markers and a logic_only CSV field. The parser rejects mixing scopes or requesting macro qualification here. Only the authorized-view flow can qualify memory-backed paths.
