# Code review guidance — deepseek-rtl

This repository implements a synthesizable SystemVerilog inference subsystem for
DeepSeek-V4.1-Flash-1214 targeting the ICsprout55 v2 55 nm ASIC. Review changes
against [AGENTS.md](../AGENTS.md), [full/hardware.md](../full/hardware.md), and
[full/flow/README.md](../full/flow/README.md).

## Hard stops: never suggest these

- **Never suggest silently swallowing bus, arithmetic, or verification errors.**
  Hardware faults (`RRESP`, `BRESP`, `RLAST` mismatch, range/NaN overflow,
  missing descriptors) must latch cleanly and surface to the host rather than
  returning default zeros or silently draining.
- **Never suggest FPGA-specific synthesis, routing, or clock targets.** The
  active target is ICsprout55 v2 55 nm ASIC (`AGENTS.md`).
- **Never comment on vendored third-party code** (`full/vendor/**`), generated
  ROM hex tables (`rtl/*.hex`), or historical reports (`reports/**`,
  `full/reports/**`).

## High-value checks to prioritize

- **SystemVerilog & AXI4 / AXI4-Lite protocol correctness**:
  - Flag inferred latches, combinational loops, blocking assignments in
    `always_ff`, and combinational paths from top-level AXI/config/token
    `*valid`/`*ready` inputs to outputs.
  - Verify `ARVALID`/`AWVALID`/`WVALID` and their payloads remain stable while
    `*READY` is low, burst reads never cross 4 KiB boundaries or overflow mapped
    shard bounds, and `stop_issue` / `Drain` / `fault_clear` preserve fault
    latches and diagnostic `progress`.
  - Any memory > 1,024 bits outside `picorv32` must use `ds_sram_sp`,
    `ds_sram_dp`, `ds_rf`, or `ds_rom` wrappers (`full/flow/memory.py`).
- **Cross-layer ABI & contract sync**:
  - Flag changes to MMIO port offsets (`rtl/ds_pkg.sv`, `full/rtl/ds_soc.sv`),
    RAM base addresses, fault/status codes, tensor descriptor layouts, or
    profiling phase IDs unless synchronized across `full/fw/{model.h,index.h,main.c,link.ld}`,
    `full/deploy/{image.py,physical.py}`, `full/sim/{axi.cpp,ram.cpp}`, and
    `full/tests/`.
- **Freestanding RV32IMC firmware and RV32IM control**:
  - `full/fw/main.c` builds with `-ffreestanding -fno-builtin -ffp-contract=off`.
    Flag UB, unaligned pointer dereferences, missing `volatile` on MMIO/shared
    buffers, and unhandled `NaN`/`Inf`/subnormal/overflow edge cases.
- **Governance (`AGENTS.md`)**:
  - Keep code comments, docs, and PR descriptions in English.
  - Flag automatic EDA jobs, including RTL lint and reduced simulations.
    Each EDA run needs a pinned `simhost` work order with acceptance criteria.
    Keep software checks separate from shared-host RTL and timing evidence.
  - Flag committed model weights, credentials, licensed PDK views, or restricted
    layout/SRAM data.
