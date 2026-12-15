SHELL := /bin/bash
RTL := rtl/ds_pkg.sv $(filter-out rtl/ds_pkg.sv,$(sort $(wildcard rtl/*.sv)))
ROM := rtl/silu.hex rtl/gate.hex
PYTHON ?= python3
JOBS ?= 4
SIM := build/chip/Vds_chip
WIDE := build/wide/Vds_chip

.PHONY: all test lint smoke vectors regression checkpoint synth post prove verify rom clean
all: test prove post
clean:
	rm -rf build
verify: all checkpoint
test: lint smoke regression quant-range
.PHONY: quant-range
quant-range: | build
	iverilog -g2012 -s quant_range -o build/quant-range rtl/ds_pkg.sv rtl/ds_rf.sv rtl/ds_quant.sv tests/quant_range.sv
	vvp build/quant-range

build:
	mkdir -p $@

rom:
	$(PYTHON) scripts/make_rom.py

lint: | build
	verilator --lint-only --top-module ds_chip -Wall $(RTL) >build/lint.log 2>&1 || { cat build/lint.log; exit 1; }
	@echo 'PASS Verilator -Wall'

build/smoke: tests/smoke.sv $(RTL) $(ROM) | build
	iverilog -g2012 -DDS_CHECK_SRAM -s smoke -o $@ tests/smoke.sv $(RTL)
smoke: build/smoke
	vvp $< >build/smoke.log && cat build/smoke.log || { cat build/smoke.log; exit 1; }

$(SIM): $(RTL) tests/stream.cpp $(ROM) | build
	verilator -Wall -DDS_CHECK_SRAM --cc --exe --build -j $(JOBS) --top-module ds_chip -Mdir build/chip $(RTL) "$(CURDIR)/tests/stream.cpp" >build/chip_cc.log 2>&1 || { tail -60 build/chip_cc.log; exit 1; }

$(WIDE): $(RTL) tests/stream.cpp $(ROM) | build
	verilator -Wall -DDS_CHECK_SRAM "-GWide=1'b1" -CFLAGS -DDS_WIDE --cc --exe --build -j $(JOBS) --top-module ds_chip -Mdir build/wide $(RTL) "$(CURDIR)/tests/stream.cpp" >build/wide_cc.log 2>&1 || { tail -60 build/wide_cc.log; exit 1; }

vectors: | build
	$(PYTHON) tests/vectors.py >build/vectors.log
regression: $(SIM) $(WIDE) vectors
	$(SIM) >build/regression.log && cat build/regression.log || { cat build/regression.log; exit 1; }
	$(WIDE) >build/wide.log && cat build/wide.log || { cat build/wide.log; exit 1; }
checkpoint: $(SIM) $(WIDE)
	$(PYTHON) tests/vectors.py --checkpoint
	$(SIM) real >build/full.log && cat build/full.log || { cat build/full.log; exit 1; }
	$(WIDE) real >build/wide-full.log && cat build/wide-full.log || { cat build/wide-full.log; exit 1; }
	cmp build/rtl-output.i64 build/wide-output.i64
	cmp build/rtl-output.bf16 build/wide-output.bf16
	$(PYTHON) tests/metrics.py

synth: build/generic.v
	@cat build/generic-stat.txt

build/generic.v: $(RTL) $(ROM) scripts/generic.ys | build
	yosys -ql build/generic.log scripts/generic.ys >build/generic_console.log 2>&1 || { tail -40 build/generic.log; exit 1; }
post: build/generic.v tests/smoke.sv
	iverilog -g2012 -s smoke -o build/post tests/smoke.sv build/generic.v
	vvp build/post >build/post.log && cat build/post.log || { cat build/post.log; exit 1; }

prove: | build
	yosys -ql build/prove.log scripts/prove.ys >build/prove_console.log 2>&1 || { tail -40 build/prove.log; exit 1; }
	@test "$$(grep -Fc 'SAT proof finished - no model found: SUCCESS!' build/prove.log)" -eq 3

.PHONY: report
report: verify
	$(PYTHON) scripts/report.py
