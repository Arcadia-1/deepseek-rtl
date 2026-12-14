# ICsprout55 implementation and timing

The implementation target is **ICsprout55 v2 SC9T BASIC SVT**. The 667-bit `ds_soc_burst` interface defines the on-chip compute subsystem boundary. Integration connects it to a NoC, memory controllers and system control. Package pads, external memory PHYs and clock-domain crossings require separate integration.

## Shared Linux worker

Use a clean checkout and record the Git SHA, Yosys/ABC and OpenSTA versions and all return codes. Prerequisites include Python 3.11+, uv, Docker, curl, Yosys with yosys-config, ABC and network access. The historical baseline used Yosys 0.65, Verilator 5.048 and OpenSTA 2.0.17. The new worker requirements are Yosys ≥ 0.71, Verilator ≥ 5.054, Icarus ≥ 13 and Verible (preferred v0.0-4318-g18044dc8). The [container](Dockerfile.sta) builds [OpenSTA 3eb8c695](https://github.com/The-OpenROAD-Project/OpenSTA/commit/3eb8c695ffd3e65eba8ff7c9db072f0cc51351fc) and pinned CUDD from source. Worker qualification is pending.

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

1. [ics55.py](ics55.py) downloads the pinned [ICsprout55 release](https://github.com/openecos-projects/icsprout55-pdk/releases/tag/v2-2026.10.28) into the ignored build area and checks the archive and three Liberty digests. Review the [official usage terms](https://github.com/openecos-projects/icsprout55-pdk) before use. Keep licensed libraries, views and layouts out of the public repository.
2. [block.sh](block.sh) checks for the Yosys Brent–Kung LCU map and maps each block once against TT. ABC targets 1,800 ps with BUFX2 drive and 5 fF load. [cells.py](cells.py) excludes X0P5 and CLK-prefixed cells from ordinary logic and audits the resulting cell types. Inspect the actual mapped critical paths, since ABC can restructure the prefix network.
3. [OpenSTA](block.tcl) analyzes the same block netlist at SS 1.08 V 125 °C, TT 1.20 V 25 °C and FF 1.32 V −40 °C at periods of 10, 4 and 2 ns. The [SDC](block.sdc) uses ideal clocks, setup/hold uncertainties 0.10/0.03 ns, input delays 0.30/0.10 ns, output delays 0.30/−0.05 ns, input transition 0.05 ns and 5 fF load. No false paths or multicycle exceptions are declared.
4. [timing.py](timing.py) requires all 63 reports for seven blocks, or 72 with dense. It requires setup and hold slack and both TNS reports. Warnings and unconstrained endpoints fail the run, with no constant-pin exceptions. These estimates use default switching activity. Report them separately from activity-based power.

## Memory integration

The [logical inventory](memories.csv) comes from the burst hierarchy. Regenerate it in `full/build/memories.csv` with `make -C full structural`. The design requests nine single-port SRAMs, two independent-read/write SRAMs, three local register files and two coefficient ROMs. Physical macro counts can differ if a compiler requires tiling. Match one-clock read latency, write priority, mask polarity, collision semantics and both ROM checksums. The vector banks use eight independent 16-bit write enables. A write to the single-port wrapper holds its output. Hidden activations and the stream backlog use independent read/write ports.

To include **32-lane dense**, provide a private directory containing a real `ds_sram_sp.sv` adapter matching [the wrapper](../../rtl/ds_sram_sp.sv) plus memory-only `ss.lib`, `tt.lib` and `ff.lib` views. The adapter must instantiate the actual cells for four 1024 × 128 masked banks and a 1024 × 8 scale bank or their physical tiles. Verify the adapter against RTL before timing.

```sh
export DS_DENSE_MACROS=/path/to/authorized/ics55-memory-bundle
make -C full timing-dense
full/build/venv/bin/python full/flow/timing.py --dense --require 500
```

Without this bundle the seven-block run excludes dense and the dedicated dense target fails. Check the binding and macro areas separately. A count of instances and matching cell names cannot establish equivalence. The stand-alone stream and quantizer runs may map local memories to flops and the SiLU ROM to constant logic. They provide early timing estimates only.

## OpenROAD handoff

**Use the mapped netlist before [buffer.py](buffer.py).** Each block emits `*.raw.v` and `*.raw.json` before the logical fanout tree. The subsequent `*.v` files include an artificial BUFX4 tree and output buffers solely for stand-alone timing. For subsystem place and route, first map the integrated burst top with verified macro bindings and retain its unbuffered netlist. The block script does not generate an integrated physical netlist.

Use physical RC estimates and OpenROAD `repair_design` and `repair_timing`. Record macro placement, power grid, placement, clock tree, routing, extraction, corner setup and hold, constraints, equivalence, SDF replay, switching activity, IR drop, antenna, DRC/LVS and remaining violations in [#13](https://github.com/Arcadia-1/deepseek-rtl/issues/13).

## Historical baseline

The [e9ef265 timing matrix](../reports/ics55/timing.csv) covered seven stand-alone blocks. It passed 21/21 cases at 100 MHz and 3/21 at 500 MHz. Worst SS setup slack at 500 MHz was −5.4162 ns in SwiGLU. This older matrix has no 250 MHz measurements. Full-chip closure and current-revision timing remain open.
