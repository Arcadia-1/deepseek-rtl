PYTHON ?= build/venv/bin/python
RTL = vendor/picorv32.v $(wildcard rtl/*.sv) $(wildcard ../rtl/*.sv)
ROM = ../rtl/gate.hex ../rtl/silu.hex
SIM = build/obj/Vds_soc
AXI = build/axi/Vds_soc_axi
VL = -Wno-TIMESCALEMOD -Wno-PINMISSING -Wno-DECLFILENAME
.PHONY: all env lint smoke synth chip axi-synth bridge-test audit probe axi-probe index-test tp-test boot-test
all: chip index-test smoke synth
chip: lint build/release.elf cache-test dense-test bridge-test bridge-proof axi-synth
.PHONY: bridge-proof
bridge-proof: | build
	yosys -ql build/axi-proof.log tests/axi_contract.ys
	grep 'SAT proof finished' build/axi-proof.log
build:
	mkdir -p build
env: | build
	uv venv --allow-existing build/venv --python 3.12
	uv pip install --python $(PYTHON) -r requirements.txt
lint: | build
	$(PYTHON) deploy/physical.py --check
	verilator --lint-only $(VL) --top-module ds_soc_axi $(RTL)
	verilator --lint-only -Wall --top-module ds_cpu_cache rtl/ds_cpu_cache.sv
	verilator --lint-only -Wall --top-module ds_dense rtl/ds_dense.sv
	verilator --lint-only -Wall --top-module ds_stream_dma rtl/ds_stream_dma.sv
	verilator --lint-only -Wall --top-module ds_axi_bridge rtl/ds_axi_bridge.sv rtl/ds_weight_map.sv
build/%.elf: fw/model.h fw/index.h fw/main.c fw/link.ld fw/compile.sh | build
	PYTHON=$(PYTHON) sh fw/compile.sh $*
$(SIM): $(RTL) $(ROM) sim/ram.cpp | build
	verilator --cc --exe --build -j 4 -O3 $(VL) --top-module ds_soc -Mdir build/obj $(RTL) "$(CURDIR)/sim/ram.cpp" >build/cc.log 2>&1 || { tail -40 build/cc.log; exit 1; }
$(AXI): $(RTL) $(ROM) sim/axi.cpp | build
	verilator --cc --exe --build -j 4 -O3 $(VL) --top-module ds_soc_axi -Mdir build/axi $(RTL) "$(CURDIR)/sim/axi.cpp" >build/axi-cc.log 2>&1 || { tail -40 build/axi-cc.log; exit 1; }
smoke: $(SIM) build/small.elf
	$(PYTHON) tests/fixture.py
	cd .. && DS_LOGITS=64 DS_STALL=1 DS_LIMIT=1200000000 full/$(SIM) full/build/small >full/build/tokens.log 2>full/build/small.log || { tail -20 full/build/small.log; exit 1; }
	$(PYTHON) tests/check.py
bridge-test: | build
	iverilog -g2012 -s axi_bridge_test -o build/bridge rtl/ds_axi_bridge.sv rtl/ds_weight_map.sv tests/axi_bridge.sv
	vvp build/bridge
synth: | build
	cd .. && yosys -ql full/build/synthesis.log full/scripts.ys >full/build/synth-errors.log 2>&1 || { tail -30 build/synthesis.log; exit 1; }
	cat build/stat.txt
axi-synth: | build
	cd .. && yosys -ql full/build/axi-synthesis.log full/axi.ys >full/build/axi-errors.log 2>&1 || { tail -30 build/axi-synthesis.log; exit 1; }
	cat build/axi-stat.txt
audit: build/release.elf
	$(PYTHON) deploy/run.py audit --root build
probe: $(SIM) build/probe.elf audit
	$(PYTHON) tests/probe.py
axi-probe: $(AXI) build/probe.elf audit
	$(PYTHON) tests/probe.py --axi
boot-test: axi-probe
	$(PYTHON) tests/release_boot.py
index-test: | build
	$(CC) -O2 -std=c11 -fno-builtin tests/index.c -o build/index-test
	build/index-test
tp-test: probe
	$(PYTHON) tests/tp_test.py

.PHONY: dense-test cache-test
build/dense/Vds_dense: rtl/ds_dense.sv tests/dense.cpp | build
	verilator -Wall --cc --exe --build -j 4 -O3 --top-module ds_dense -Mdir build/dense rtl/ds_dense.sv "$(CURDIR)/tests/dense.cpp" >build/dense-cc.log 2>&1 || { tail -40 build/dense-cc.log; exit 1; }
dense-test: build/dense/Vds_dense
	$<
cache-test: | build
	iverilog -g2012 -s cpu_cache_test -o build/cache rtl/ds_cpu_cache.sv tests/cpu_cache.sv
	vvp build/cache

.PHONY: axi-moe layer0
axi-moe: $(AXI) build/moe-probe.elf audit
	$(PYTHON) tests/axi_moe.py
layer0: $(AXI) build/symbols.elf audit
	$(PYTHON) tests/layer0.py
