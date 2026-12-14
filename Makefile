SHELL := /bin/bash
RTL := rtl/ds_pkg.sv $(filter-out rtl/ds_pkg.sv,$(sort $(wildcard rtl/*.sv)))
ROM := rtl/silu.hex rtl/gate.hex
PYTHON ?= python3
JOBS ?= 4
SIM := build/chip/Vds_chip

.PHONY: all test lint smoke vectors regression checkpoint synth post prove verify rom
all: test prove synth post
verify: all checkpoint
test: lint smoke regression

build:
	mkdir -p $@

rom:
	$(PYTHON) scripts/make_rom.py

lint: | build
	verilator --lint-only --top-module ds_chip -Wall $(RTL) >build/lint.log 2>&1 || { cat build/lint.log; exit 1; }
	@echo 'PASS Verilator -Wall'

build/smoke: tests/smoke.sv $(RTL) $(ROM) | build
	iverilog -g2012 -s smoke -o $@ tests/smoke.sv $(RTL)
smoke: build/smoke
	vvp $< >build/smoke.log && cat build/smoke.log || { cat build/smoke.log; exit 1; }

$(SIM): $(RTL) tests/stream.cpp $(ROM) | build
	verilator -Wall --cc --exe --build -j $(JOBS) --top-module ds_chip -Mdir build/chip $(RTL) "$(CURDIR)/tests/stream.cpp" >build/chip_cc.log 2>&1 || { tail -60 build/chip_cc.log; exit 1; }

vectors: | build
	$(PYTHON) tests/vectors.py >build/vectors.log
regression: $(SIM) vectors
	$(SIM) >build/regression.log && cat build/regression.log || { cat build/regression.log; exit 1; }
checkpoint: $(SIM)
	$(PYTHON) tests/vectors.py --checkpoint
	$(SIM) real >build/full.log && cat build/full.log || { cat build/full.log; exit 1; }
	$(PYTHON) tests/metrics.py

build/ds_chip_xc7.v: $(RTL) $(ROM) scripts/synth.ys | build
	yosys -ql build/synth.log scripts/synth.ys >build/synth_console.log 2>&1 || { tail -40 build/synth.log; exit 1; }
synth: build/ds_chip_xc7.v
	@cat build/stat.txt

build/generic.v: $(RTL) $(ROM) scripts/generic.ys | build
	yosys -ql build/generic.log scripts/generic.ys >build/generic_console.log 2>&1 || { tail -40 build/generic.log; exit 1; }
post: build/generic.v tests/smoke.sv
	iverilog -g2012 -s smoke -o build/post tests/smoke.sv build/generic.v
	vvp build/post >build/post.log && cat build/post.log || { cat build/post.log; exit 1; }

prove: | build
	yosys -ql build/prove.log scripts/prove.ys >build/prove_console.log 2>&1 || { tail -40 build/prove.log; exit 1; }
	@grep 'SAT proof finished' build/prove.log

.PHONY: report
report: verify
	$(PYTHON) scripts/report.py
