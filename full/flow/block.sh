#!/bin/sh
# Map once, time the identical netlist against three ICsprout55 corners.
set -eu
cd "$(dirname "$0")/../.."
d=full/build/ics55
"${PYTHON:-python3}" full/flow/ics55.py
docker build -t ds1214-opensta:local - <full/flow/Dockerfile.sta
cp full/flow/block.sdc full/flow/block.tcl "$d/"
for src in rtl/ds_bf_round.sv rtl/ds_dot8.sv rtl/ds_quant.sv rtl/ds_swiglu.sv full/rtl/ds_stream_dma.sv full/rtl/ds_axi_bridge.sv full/rtl/ds_axi_stream.sv; do
    top=$(basename "$src" .sv)
    yosys -ql "$d/$top.synth" -p "
        read_verilog -sv rtl/ds_pkg.sv rtl/ds_sram_dp.sv rtl/ds_rom.sv $src
        synth -top $top -flatten
        check -assert
        dfflibmap -liberty $d/tt.lib
        abc -D 1800 -liberty $d/tt.lib -constr full/flow/abc.constr
        clean
        read_liberty -lib -ignore_miss_func $d/tt.lib
        write_json $d/$top.raw.json
    "
    "${PYTHON:-python3}" full/flow/buffer.py "$d" "$top"
    yosys -ql "$d/$top.check" -p "
        read_json $d/$top.json
        hierarchy -check -top $top
        check -assert
        stat -liberty $d/tt.lib
        write_verilog -simple-lhs -noattr -noexpr -nohex -nodec $d/$top.v
    "
    grep 'Chip area' "$d/$top.check"
    for corner in tt ss ff; do
        for period in 10 2; do
            log=$d/$top-$corner-$period.log
            docker run --network none --rm -e TOP="$top" -e CORNER="$corner" -e PERIOD="$period" \
                -v "$PWD/$d:/work:ro" -w /work ds1214-opensta:local block.tcl >"$log" 2>&1
            if grep -E 'Error:|Warning: .*missing|not found' "$log"; then exit 1; fi
            echo "$top $corner ${period}ns"
            grep -E 'slack |tns|Total ' "$log"
        done
    done
done
"${PYTHON:-python3}" full/flow/timing.py --require 100
