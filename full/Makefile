PYTHON ?= build/venv/bin/python
MEM = ../rtl/ds_pkg.sv ../rtl/ds_sram_dp.sv ../rtl/ds_sram_sp.sv ../rtl/ds_rf.sv
RTL = $(MEM) vendor/picorv32.v $(wildcard rtl/*.sv) $(filter-out $(MEM),$(wildcard ../rtl/*.sv))
ROM = ../rtl/gate.hex ../rtl/silu.hex
SIM = build/obj/Vds_soc
AXI = build/axi/Vds_soc_axi
VL = --x-initial unique --x-assign unique -Wno-TIMESCALEMOD -Wno-PINMISSING -Wno-DECLFILENAME
SIM_FLAGS = $(VL) -DDS_CHECK_SRAM '-DDS_ROM_ROOT="$(abspath ..)"'
.PHONY: all env lint smoke synth chip axi-synth bridge-test audit probe axi-probe index-test tp-test boot-test
all: chip index-test packed-test smoke
chip: lint build/release.elf cache-test cache-proof store-test dense-test bridge-test bridge-proof
.PHONY: bridge-proof cache-proof
cache-proof: | build
	yosys -ql build/cache-proof.log tests/cache_contract.ys
	@test "$$(grep -Fc 'SAT proof finished - no model found: SUCCESS!' build/cache-proof.log)" -eq 1
	@test "$$(grep -Fc 'SAT solving finished - model found:' build/cache-proof.log)" -eq 1
bridge-proof: | build
	yosys -ql build/axi-proof.log tests/axi_contract.ys
	@test "$$(grep -Fc 'SAT proof finished - no model found: SUCCESS!' build/axi-proof.log)" -eq 1
build:
	mkdir -p build
env: | build
	uv venv --allow-existing build/venv --python 3.12
	uv pip install --python $(PYTHON) -r requirements.txt
lint: | build
	$(PYTHON) ../scripts/make_rom.py --check
	$(PYTHON) deploy/physical.py --check
	$(PYTHON) tests/physical_test.py
	verilator --lint-only $(VL) --top-module ds_soc_axi $(RTL)
	verilator --lint-only -Wall --top-module ds_cpu_cache $(MEM) rtl/ds_cpu_cache.sv
	verilator --lint-only -Wall "-GLine64=1'b1" --top-module ds_cpu_cache $(MEM) rtl/ds_cpu_cache.sv
	verilator --lint-only -Wall --top-module ds_dense $(MEM) rtl/ds_dense.sv
	verilator --lint-only -Wall --top-module ds_stream_dma rtl/ds_stream_dma.sv
	verilator --lint-only -Wall --top-module ds_wide_dma $(MEM) rtl/ds_wide_dma.sv
	verilator --lint-only -Wall --top-module ds_moe_mmio ../rtl/ds_pkg.sv rtl/ds_moe_mmio.sv
	verilator --lint-only -Wall --top-module ds_store_queue rtl/ds_store_queue.sv
	verilator --lint-only -Wall --top-module ds_axi_bridge $(MEM) rtl/ds_axi_bridge.sv rtl/ds_weight_map.sv
build/%.elf: fw/model.h fw/index.h fw/projection.h fw/prefill.h fw/main.c fw/link.ld fw/compile.sh | build
	PYTHON=$(PYTHON) sh fw/compile.sh $*
$(SIM): $(RTL) $(ROM) sim/ram.cpp | build
	verilator --cc --exe --build -j 4 -O3 $(SIM_FLAGS) --top-module ds_soc -Mdir build/obj $(RTL) "$(CURDIR)/sim/ram.cpp" >build/cc.log 2>&1 || { tail -40 build/cc.log; exit 1; }
$(AXI): $(RTL) $(ROM) sim/axi.cpp sim/layer_trace.hpp tests/halt.hpp | build
	verilator --cc --exe --build -j 4 -O3 $(SIM_FLAGS) --top-module ds_soc_axi -Mdir build/axi $(RTL) "$(CURDIR)/sim/axi.cpp" >build/axi-cc.log 2>&1 || { tail -40 build/axi-cc.log; exit 1; }
.PHONY: trace-build
trace-build: build/prefill/Vds_soc_burst build/release.elf build/symbols.elf build/prefill.elf build/prefill-symbols.elf
.PHONY: quality-test
quality-test:
	$(PYTHON) tests/quality_test.py
	$(PYTHON) tests/trace_test.py
smoke: quality-test $(SIM) build/small.elf
	$(PYTHON) tests/fixture.py
	cd .. && DS_LOGITS=64 DS_STALL=1 DS_LIMIT=1200000000 full/$(SIM) full/build/small >full/build/tokens.log 2>full/build/small.log || { tail -20 full/build/small.log; exit 1; }
	$(PYTHON) tests/check.py
	$(PYTHON) tests/quality.py build/small/math.f32 build/small/logits.f32 --vocab 64
bridge-test: | build
	iverilog -g2012 -s axi_bridge_test -o build/bridge $(MEM) rtl/ds_axi_bridge.sv rtl/ds_weight_map.sv tests/axi_bridge.sv
	vvp build/bridge
synth: | build
	cd .. && yosys -ql full/build/synthesis.log full/scripts.ys >full/build/synth-errors.log 2>&1 || { tail -30 full/build/synthesis.log; exit 1; }
	cat build/stat.txt
axi-synth: | build
	cd .. && yosys -ql full/build/axi-synthesis.log full/axi.ys >full/build/axi-errors.log 2>&1 || { tail -30 full/build/axi-synthesis.log; exit 1; }
	cat build/axi-stat.txt
audit: build/release.elf
	$(PYTHON) deploy/run.py audit --root build
probe: $(SIM) build/probe.elf audit
	$(PYTHON) tests/probe.py
axi-probe: $(AXI) build/probe.elf audit
	DS_TEST_RESTART=1 $(PYTHON) tests/probe.py --axi
boot-test: axi-probe
	$(PYTHON) tests/release_boot.py
.PHONY: packed-test
packed-test: | build
	$(CC) -O2 -std=c11 -fno-builtin -ffp-contract=off tests/packed.c -o build/packed-test
	build/packed-test
	$(CC) -O2 -std=c11 -fno-builtin -ffp-contract=off -DREDUCED tests/packed.c -o build/packed-small
	build/packed-small
index-test: | build
	$(CC) -O2 -std=c11 -fno-builtin tests/index.c -o build/index-test
	build/index-test
tp-test: probe
	$(PYTHON) tests/tp_test.py

.PHONY: dense-test cache-test
build/dense/Vds_dense: $(MEM) rtl/ds_dense.sv tests/dense.cpp | build
	verilator -Wall --cc --exe --build -j 4 -O3 --top-module ds_dense -Mdir build/dense $(MEM) rtl/ds_dense.sv "$(CURDIR)/tests/dense.cpp" >build/dense-cc.log 2>&1 || { tail -40 build/dense-cc.log; exit 1; }
dense-test: build/dense/Vds_dense
	$<
cache-test: | build
	iverilog -g2012 -s cpu_cache_test -o build/cache $(MEM) rtl/ds_cpu_cache.sv tests/cpu_cache.sv
	vvp build/cache
	iverilog -g2012 -s line_test -o build/line $(MEM) rtl/ds_cpu_cache.sv tests/line.sv
	vvp build/line
.PHONY: store-test
store-test: | build
	iverilog -g2012 -s store_test -o build/store rtl/ds_store_queue.sv tests/store.sv
	vvp build/store

.PHONY: axi-moe layer0
axi-moe: $(AXI) build/moe-probe.elf audit
	$(PYTHON) tests/axi_moe.py
layer0: $(AXI) build/symbols.elf audit
	$(PYTHON) tests/layer0.py

BURST = build/burst/Vds_soc_burst
$(BURST): $(RTL) $(ROM) sim/axi.cpp sim/layer_trace.hpp tests/halt.hpp | build
	verilator --cc --exe --build -j 4 -O3 $(SIM_FLAGS) -CFLAGS -DDS_BURST --top-module ds_soc_burst -Mdir build/burst $(RTL) "$(CURDIR)/sim/axi.cpp" >build/burst-cc.log 2>&1 || { tail -25 build/burst-cc.log; exit 1; }
.PHONY: halt-test mmio-test moe-mmio-test
moe-mmio-test: | build
	iverilog -g2012 -s moe_mmio_test -o build/moe-mmio ../rtl/ds_pkg.sv rtl/ds_moe_mmio.sv tests/moe_mmio.sv
	vvp build/moe-mmio
mmio-test: moe-mmio-test halt-test
	$(PYTHON) tests/mmio_soc.py
halt-test: $(AXI) $(BURST)
	iverilog -g2012 -s host_output_test -o build/host-output rtl/ds_host_output.sv tests/host_output.sv
	vvp build/host-output
	$(AXI) --halt-test
	$(BURST) --halt-test
.PHONY: burst-check
burst-check: $(BURST) build/probe.elf build/moe-probe.elf build/symbols.elf audit
	DS_TEST_RESTART=1 DS_BURST=1 $(PYTHON) tests/probe.py --axi
	DS_BURST=1 $(PYTHON) tests/axi_moe.py
	DS_BURST=1 $(PYTHON) tests/layer0.py

.PHONY: structural burst-proof burst-synth style ics55
structural: | build
	cd .. && yosys -ql full/build/structural.log full/flow/structural.ys
	grep 'Found 0 SCCs' build/structural.log
	$(PYTHON) flow/memory.py
burst-proof: | build
	yosys -ql build/stream-proof.log tests/stream_contract.ys
	@test "$$(grep -Fc 'SAT proof finished - no model found: SUCCESS!' build/stream-proof.log)" -eq 3
	@test "$$(grep -Fc 'Induction step proven: SUCCESS!' build/stream-proof.log)" -eq 1
	@test "$$(grep -Fc 'SAT solving finished - model found:' build/stream-proof.log)" -eq 2
burst-synth: | build
	cd .. && yosys -ql full/build/burst-synthesis.log full/burst.ys >full/build/burst-errors.log 2>&1 || { tail -24 full/build/burst-synthesis.log; exit 1; }
	cat build/burst-stat.txt
style:
	verible-verilog-lint --ruleset=none --rules=always-comb,always-ff-non-blocking,case-missing-default,explicit-parameter-storage-type,forbid-defparam,generate-label,module-filename,no-tabs,no-trailing-spaces ../rtl/*.sv rtl/*.sv
	verilator -Wall --lint-only --top-module ds_axi_stream $(MEM) rtl/ds_axi_stream.sv
	verilator --lint-only $(VL) --top-module ds_soc_burst $(RTL)
.PHONY: toolchain
toolchain: | build
	$(PYTHON) flow/versions.py
.PHONY: ics55-logic
ics55-logic: toolchain
	PYTHON="$(abspath $(PYTHON))" ./flow/block.sh logic-only
ics55: toolchain
	PYTHON="$(abspath $(PYTHON))" ./flow/block.sh

.PHONY: burst-test burst-stress dense-wide-test timing-500 ablation verify verify-real
build/stream-stress/Vds_axi_stream: ../rtl/ds_sram_dp.sv rtl/ds_axi_stream.sv tests/stream_stress.cpp | build
	verilator -Wall --cc --exe --build -j 4 -O3 --top-module ds_axi_stream -Mdir build/stream-stress ../rtl/ds_sram_dp.sv rtl/ds_axi_stream.sv "$(CURDIR)/tests/stream_stress.cpp"
burst-stress: build/stream-stress/Vds_axi_stream
	$<
burst-test: burst-stress | build
	iverilog -g2012 -s stream_test -o build/stream $(MEM) rtl/ds_axi_stream.sv tests/stream.sv
	vvp build/stream
build/dense-wide/Vds_dense: $(MEM) rtl/ds_dense.sv tests/dense.cpp | build
	verilator -Wall --cc --exe --build -j 4 -O3 --top-module ds_dense -GLanes=32 -CFLAGS -DDS_WIDE -Mdir build/dense-wide $(MEM) rtl/ds_dense.sv "$(CURDIR)/tests/dense.cpp" >build/dense-wide-cc.log 2>&1 || { tail -40 build/dense-wide-cc.log; exit 1; }
dense-wide-test: build/dense-wide/Vds_dense
	$<
.PHONY: timing-250 timing-dense timing-stream timing-stack
timing-250 timing-500: ics55
	$(PYTHON) flow/timing.py $(if $(DS_DENSE_MACROS),--dense) $(if $(DS_STREAM_MACROS),--stream) $(if $(DS_STACK_MACROS),--stack) --require $(@:timing-%=%)
timing-stack:
	@test -n "$(DS_STACK_MACROS)" || { echo "Set DS_STACK_MACROS to the ICsprout55 stack bundle"; exit 1; }
	$(MAKE) timing-250
timing-stream:
	@test -n "$(DS_STREAM_MACROS)" || { echo "Set DS_STREAM_MACROS to the ICsprout55 backlog bundle"; exit 1; }
	$(MAKE) timing-250
timing-dense:
	@test -n "$(DS_DENSE_MACROS)" || { echo "Set DS_DENSE_MACROS to the ICsprout55 SRAM bundle"; exit 1; }
	$(MAKE) timing-250
ablation: smoke
	$(PYTHON) tests/ablation.py
verify: all mmio-test tile-test dma-test dense-wide-test burst-test burst-proof structural style ablation
	$(MAKE) -C .. PYTHON="$(abspath $(PYTHON))" all
# Compact and burst use the same memory images. Do not overwrite a running test.
verify-real:
	$(MAKE) -C .. PYTHON="$(abspath $(PYTHON))" checkpoint
	$(MAKE) boot-test axi-moe layer0
	$(MAKE) burst-check

.PHONY: dma-test
dma-test: | build
	iverilog -g2012 -s dma_test -o build/dma rtl/ds_stream_dma.sv tests/dma.sv
	vvp build/dma
	iverilog -g2012 -DDS_CHECK_SRAM -s wide_dma_test -o build/wide-dma $(MEM) rtl/ds_wide_dma.sv tests/wide_dma.sv
	vvp build/wide-dma

.PHONY: tile-test
tile-test: | build
	iverilog -g2012 -s token_tile_test -o build/tile ../rtl/ds_pkg.sv ../rtl/ds_dot32.sv ../rtl/ds_token_tile.sv tests/token_tile.sv
	vvp build/tile

# Isolate cache-line and instruction encoding effects. Keep the same AXI
# memory model, posted queue, wide MoE, numerical checks and data capacity.
build/burst-discard/Vds_soc_burst: $(RTL) $(ROM) sim/axi.cpp sim/layer_trace.hpp tests/halt.hpp | build
	verilator --cc --exe --build -j 4 -O3 $(SIM_FLAGS) "-GProbeStores=1'b0" -CFLAGS -DDS_BURST --top-module ds_soc_burst -Mdir build/burst-discard $(RTL) "$(CURDIR)/sim/axi.cpp" >build/burst-discard.log 2>&1 || { tail -25 build/burst-discard.log; exit 1; }
build/burst-word/Vds_soc_burst: $(RTL) $(ROM) sim/axi.cpp sim/layer_trace.hpp tests/halt.hpp | build
	verilator --cc --exe --build -j 4 -O3 $(SIM_FLAGS) "-GLine64=1'b0" -CFLAGS -DDS_BURST --top-module ds_soc_burst -Mdir build/burst-word $(RTL) "$(CURDIR)/sim/axi.cpp" >build/burst-word.log 2>&1 || { tail -25 build/burst-word.log; exit 1; }
.PHONY: cache-soc-test cpu-compare
cache-soc-test: $(AXI) $(BURST) build/burst-discard/Vds_soc_burst build/burst-word/Vds_soc_burst
	$(PYTHON) tests/cache_soc.py
cpu-compare: cache-soc-test build/im-control.elf build/symbols.elf audit
	$(PYTHON) tests/cpu_compare.py

PREFILL = build/prefill/Vds_soc_burst
$(PREFILL): $(RTL) $(ROM) sim/axi.cpp sim/layer_trace.hpp tests/halt.hpp | build
	verilator --cc --exe --build -j 4 -O3 $(SIM_FLAGS) "-GPrefill=1'b1" -CFLAGS "-DDS_BURST -DDS_PREFILL_TEST" --top-module ds_soc_burst -Mdir build/prefill $(RTL) "$(CURDIR)/sim/axi.cpp" >build/prefill-cc.log 2>&1 || { tail -40 build/prefill-cc.log; exit 1; }

# The resumable diagnostic has its own model and outputs. Keep the normal
# simulator as the uninterrupted reference, including for full checkpoints.
SLICED = build/prefill-sliced/Vds_soc_burst
$(SLICED): $(RTL) $(ROM) sim/axi.cpp sim/layer_trace.hpp sim/slice.hpp tests/halt.hpp | build
	verilator --savable --cc --exe --build -j 4 -O3 $(SIM_FLAGS) "-GPrefill=1'b1" -CFLAGS "-std=c++17 -DDS_BURST -DDS_PREFILL_TEST -DDS_SLICED" --top-module ds_soc_burst -Mdir build/prefill-sliced $(RTL) "$(CURDIR)/sim/axi.cpp" >build/prefill-sliced-cc.log 2>&1 || { tail -40 build/prefill-sliced-cc.log; exit 1; }

.PHONY: prefill-slice-build slice-test
prefill-slice-build: $(SLICED) prefill-build prefill-window-build
slice-test: $(SLICED) build/small.elf build/small-symbols.elf build/small-prefill.elf build/small-prefill-symbols.elf
	$(PYTHON) tests/slice_test.py

.PHONY: fp8-block-test projection-test prefill-test prefill-structural prefill-synth
build/fp8-block/Vds_fp8_block: ../rtl/ds_rf.sv rtl/ds_fp8_block.sv tests/fp8_block.cpp | build
	verilator -Wall --cc --exe --build -j 4 -O3 --top-module ds_fp8_block -Mdir build/fp8-block ../rtl/ds_rf.sv rtl/ds_fp8_block.sv "$(CURDIR)/tests/fp8_block.cpp"
fp8-block-test: build/fp8-block/Vds_fp8_block
	$<
projection-test: | build
	iverilog -g2012 -DDS_CHECK_SRAM -s projection_test -o build/projection $(MEM) rtl/ds_dense.sv rtl/ds_fp8_block.sv rtl/ds_projection_dma.sv tests/projection_dma.sv
	vvp build/projection
.PHONY: prefill-build prefill-window-build
prefill-build: residual-test fp8-block-test projection-test $(PREFILL) build/small.elf build/small-prefill.elf build/prefill.elf build/small-symbols.elf build/small-prefill-symbols.elf
	cd .. && full/$(PREFILL) --halt-test
prefill-test: prefill-build
	$(PYTHON) tests/prefill.py
.PHONY: projection-real prefill-window
prefill-window-build: $(PREFILL) build/window.elf build/window-prefill.elf build/window-symbols.elf build/window-prefill-symbols.elf
prefill-window: prefill-window-build
	$(PYTHON) tests/prefill.py --case window
projection-real: $(PREFILL) $(BURST) build/probe.elf build/projection-serial.elf build/projection-tiled.elf audit
	DS_BURST=1 $(PYTHON) tests/probe.py --axi --projection
prefill-structural: | build
	verilator --lint-only $(VL) "-GPrefill=1'b1" --top-module ds_soc_burst $(RTL)
	sed -e 's/^hierarchy /chparam -set Prefill 1 ds_soc_burst; hierarchy /' -e 's@build/hierarchy.json@build/prefill-hierarchy.json@' flow/structural.ys >build/prefill.ys
	cd .. && yosys -ql full/build/prefill-structural.log full/build/prefill.ys
	grep 'Found 0 SCCs' build/prefill-structural.log
	$(PYTHON) flow/memory.py --prefill
prefill-synth: | build
	sed -e 's/^hierarchy /chparam -set Prefill 1 ds_soc_burst; hierarchy /' -e 's@build/burst-stat.txt@build/prefill-stat.txt@' -e 's@soc_burst_generic.v@soc_prefill_generic.v@' burst.ys >build/prefill-synth.ys
	cd .. && yosys -ql full/build/prefill-synthesis.log full/build/prefill-synth.ys >full/build/prefill-errors.log 2>&1 || { tail -24 full/build/prefill-errors.log; exit 1; }
	cat build/prefill-stat.txt

MIX_RTL = ../rtl/ds_pkg.sv rtl/ds_mix_round.sv rtl/ds_mix_mac.sv
.PHONY: residual-test residual-real residual-profile
build/mix-mac/Vds_mix_mac: $(MIX_RTL) tests/mix_mac.cpp | build
	verilator -Wall --cc --exe --build -j 4 -O3 -CFLAGS "-ffp-contract=off -fno-fast-math" --top-module ds_mix_mac -Mdir build/mix-mac $(MIX_RTL) "$(CURDIR)/tests/mix_mac.cpp"
build/normalize/Vds_value_normalize: rtl/ds_value_normalize.sv tests/value_normalize.cpp | build
	verilator -Wall --cc --exe --build -j 4 -O3 -CFLAGS "-ffp-contract=off -fno-fast-math" --top-module ds_value_normalize -Mdir build/normalize rtl/ds_value_normalize.sv "$(CURDIR)/tests/value_normalize.cpp"
build/residual/Vds_residual_dma: $(MIX_RTL) rtl/ds_value_normalize.sv rtl/ds_residual_dma.sv tests/residual_dma.cpp | build
	verilator -Wall --cc --exe --build -j 4 -O3 -CFLAGS "-ffp-contract=off -fno-fast-math" --top-module ds_residual_dma -Mdir build/residual $(MIX_RTL) rtl/ds_value_normalize.sv rtl/ds_residual_dma.sv "$(CURDIR)/tests/residual_dma.cpp"
residual-test: build/mix-mac/Vds_mix_mac build/normalize/Vds_value_normalize build/residual/Vds_residual_dma
	build/mix-mac/Vds_mix_mac
	build/normalize/Vds_value_normalize
	build/residual/Vds_residual_dma
residual-real: $(PREFILL) build/residual.elf build/symbols.elf audit
	$(PYTHON) tests/residual_real.py
residual-profile: $(PREFILL) build/profile.elf build/residual-profile.elf audit
	$(PYTHON) tests/residual_real.py --profile

.PHONY: integrated-real integrated-profile
# Each comparison reuses build/layer0 for all three captures. Run serially.
integrated-real: $(PREFILL) build/residual.elf build/prefill-dot.elf build/prefill-dot-symbols.elf build/prefill-control.elf build/prefill-control-symbols.elf audit
	$(PYTHON) tests/residual_real.py --integrated
integrated-profile: $(PREFILL) build/residual-profile.elf build/prefill-control-profile.elf build/prefill-dot-profile.elf audit
	$(PYTHON) tests/residual_real.py --integrated --profile

# Private stack variant uses exactly the same firmware as the prefill top.
STACK = build/stack/Vds_soc_burst
$(STACK): $(RTL) $(ROM) sim/axi.cpp sim/layer_trace.hpp tests/halt.hpp | build
	verilator --cc --exe --build -j 4 -O3 $(SIM_FLAGS) "-GPrefill=1'b1" "-GStackRam=1'b1" -CFLAGS "-DDS_BURST -DDS_PREFILL_TEST -DDS_STACK_TEST" --top-module ds_soc_burst -Mdir build/stack $(RTL) "$(CURDIR)/sim/axi.cpp" >build/stack-cc.log 2>&1 || { tail -40 build/stack-cc.log; exit 1; }

.PHONY: stack-test stack-proof stack-build stack-real stack-profile stack-structural stack-synth
stack-test: | build
	verilator -Wall --lint-only --top-module ds_stack_ram ../rtl/ds_sram_sp.sv rtl/ds_stack_ram.sv
	iverilog -g2012 -s stack_ram_test -o build/stack-test ../rtl/ds_sram_sp.sv rtl/ds_stack_ram.sv tests/stack_ram.sv
	vvp build/stack-test
stack-proof: | build
	yosys -ql build/stack-proof.log tests/stack_contract.ys
	@test "$$(grep -Fc 'SAT proof finished - no model found: SUCCESS!' build/stack-proof.log)" -eq 1
	@test "$$(grep -Fc 'SAT solving finished - model found:' build/stack-proof.log)" -eq 1
stack-build: stack-test stack-proof prefill-build $(STACK)
	cd .. && full/$(STACK) --halt-test
	$(PYTHON) tests/stack_soc.py
stack-real: $(STACK) $(PREFILL) build/prefill.elf build/prefill-symbols.elf audit
	$(PYTHON) tests/residual_real.py --stack
stack-profile: $(STACK) $(PREFILL) build/prefill-profile.elf audit
	$(PYTHON) tests/residual_real.py --stack --profile
.PHONY: dot-soc-test
dot-soc-test: $(STACK) $(PREFILL)
	$(PYTHON) tests/dot_soc.py
.PHONY: values-soc-test values-real values-profile normalize-real normalize-profile
values-soc-test: $(STACK) $(PREFILL)
	$(PYTHON) tests/value_soc.py
values-real: $(STACK) build/prefill-cpu-rms.elf build/prefill-cpu-rms-symbols.elf build/prefill-dot.elf build/prefill-dot-symbols.elf audit
	$(PYTHON) tests/residual_real.py --values
values-profile: $(STACK) build/prefill-cpu-rms-profile.elf build/prefill-dot-profile.elf audit
	$(PYTHON) tests/residual_real.py --values --profile
normalize-real: $(STACK) build/prefill.elf build/prefill-symbols.elf build/prefill-raw.elf build/prefill-raw-symbols.elf audit
	$(PYTHON) tests/residual_real.py --normalize
normalize-profile: $(STACK) build/prefill-profile.elf build/prefill-raw-profile.elf audit
	$(PYTHON) tests/residual_real.py --normalize --profile
.PHONY: rms-soc-test rms-real rms-profile
rms-soc-test: $(STACK) $(PREFILL)
	$(PYTHON) tests/rms_soc.py
rms-real: $(STACK) build/prefill.elf build/prefill-symbols.elf build/prefill-cpu-rms.elf build/prefill-cpu-rms-symbols.elf audit
	$(PYTHON) tests/residual_real.py --rms
rms-profile: $(STACK) build/prefill-profile.elf build/prefill-cpu-rms-profile.elf audit
	$(PYTHON) tests/residual_real.py --rms --profile
stack-structural: | build
	sed -e 's/^hierarchy /chparam -set Prefill 1 -set StackRam 1 ds_soc_burst; hierarchy /' -e 's@build/hierarchy.json@build/stack-hierarchy.json@' flow/structural.ys >build/stack.ys
	cd .. && yosys -ql full/build/stack-structural.log full/build/stack.ys
	grep 'Found 0 SCCs' build/stack-structural.log
	$(PYTHON) flow/memory.py --stack
stack-synth: | build
	sed -e 's/^hierarchy /chparam -set Prefill 1 -set StackRam 1 ds_soc_burst; hierarchy /' -e 's@build/burst-stat.txt@build/stack-stat.txt@' -e 's@soc_burst_generic.v@soc_stack_generic.v@' burst.ys >build/stack-synth.ys
	cd .. && yosys -ql full/build/stack-synthesis.log full/build/stack-synth.ys >full/build/stack-errors.log 2>&1 || { tail -24 full/build/stack-errors.log; exit 1; }
	cat build/stack-stat.txt
