#!/bin/sh
# Map once, time the identical netlist against three ICsprout55 corners.
set -eu
cd "$(dirname "$0")/../.."
d=full/build/ics55
"${PYTHON:-python3}" full/flow/ics55.py
docker build -t ds1214-opensta:local - <full/flow/Dockerfile.sta
docker run --network none --rm --entrypoint sta ds1214-opensta:local -version >"$d/opensta-version.txt" 2>&1
cat "$d/opensta-version.txt"
cp full/flow/block.sdc full/flow/block.tcl "$d/"
# Yosys synth lowers $lcu through the built-in parallel-prefix map.
grep -q '_90_lcu_brent_kung' "$(yosys-config --datdir)/techmap.v" || {
    echo "Inspect this Yosys version's carry map before using the baseline" >&2
    exit 1
}
exclude=$("${PYTHON:-python3}" full/flow/cells.py "$d")
extra=
dense_flag=
if [ -n "${DS_DENSE_MACROS:-}" ]; then
    # External, process-specific wrapper and matched memory-only libraries.
    # Keep licensed inputs in the ignored build directory.
    for corner in tt ss ff; do
        cp "$DS_DENSE_MACROS/$corner.lib" "$d/mem-$corner.lib"
    done
    cp "$DS_DENSE_MACROS/ds_sram_sp.sv" "$d/dense_mem.sv"
    extra=full/rtl/ds_dense.sv
    dense_flag=--dense
else
    echo "Dense timing pending ICsprout55 SRAM views (DS_DENSE_MACROS)"
fi
for src in rtl/ds_bf_round.sv rtl/ds_dot8.sv rtl/ds_quant.sv rtl/ds_swiglu.sv full/rtl/ds_stream_dma.sv full/rtl/ds_axi_bridge.sv full/rtl/ds_axi_stream.sv $extra; do
    top=$(basename "$src" .sv)
    mem=rtl/ds_sram_sp.sv
    prep=
    config=
    if [ "$top" = ds_dense ]; then
        mem=$d/dense_mem.sv
        prep="read_liberty -lib -ignore_miss_func $d/mem-tt.lib"
        config="chparam -set Lanes 32 ds_dense"
    fi
    yosys -ql "$d/$top.synth" -p "
        $prep
        read_verilog -sv rtl/ds_pkg.sv rtl/ds_sram_dp.sv $mem rtl/ds_rf.sv rtl/ds_rom.sv $src
        $config
        synth -top $top -flatten
        check -assert
        dfflibmap $exclude -liberty $d/tt.lib
        abc $exclude -D 1800 -liberty $d/tt.lib -constr full/flow/abc.constr
        clean
        read_liberty -lib -ignore_miss_func $d/tt.lib
        write_json $d/$top.raw.json
        write_verilog -simple-lhs -noattr -noexpr -nohex -nodec $d/$top.raw.v
    "
    "${PYTHON:-python3}" full/flow/cells.py "$d" "$top"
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
        for period in 10 4 2; do
            log=$d/$top-$corner-$period.log
            docker run --network none --rm -e TOP="$top" -e CORNER="$corner" -e PERIOD="$period" \
                -v "$PWD/$d:/work:ro" -w /work ds1214-opensta:local block.tcl >"$log" 2>&1
            if grep -E 'Error:|Warning: .*missing|not found' "$log"; then exit 1; fi
            echo "$top $corner ${period}ns"
            grep -E 'slack |tns|Total ' "$log"
        done
    done
done
"${PYTHON:-python3}" full/flow/timing.py $dense_flag --require 100
