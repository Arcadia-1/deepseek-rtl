#!/bin/sh
# Map once, time the identical netlist against three ICsprout55 corners.
set -eu
cd "$(dirname "$0")/../.."
mode=${1:-blocks}
case "$mode" in
    blocks) d=full/build/ics55 ;;
    logic-only) d=full/build/ics55-logic-only ;;
    *) exit 2 ;;
esac
mkdir -p "$d"
rm -f "$d/completed-blocks.txt" "$d/timing.csv"
"${PYTHON:-python3}" full/flow/ics55.py
if [ "$mode" = logic-only ]; then
    for corner in tt ss ff; do
        cp "full/build/ics55/$corner.lib" "$d/"
    done
fi
docker build -t ds1214-opensta:local - <full/flow/Dockerfile.sta
docker run --network none --rm --entrypoint sta ds1214-opensta:local -version >"$d/opensta-version.txt" 2>&1
cat "$d/opensta-version.txt"
cp full/flow/block.sdc full/flow/block.tcl "$d/"
sh full/flow/fanout.sh "$d"
# Yosys synth lowers $lcu through the built-in parallel-prefix map.
grep -q '_90_lcu_brent_kung' "$(yosys-config --datdir)/techmap.v" || {
    echo "Inspect this Yosys version's carry map before using the baseline" >&2
    exit 1
}
exclude=$("${PYTHON:-python3}" full/flow/cells.py "$d")
sources="rtl/ds_bf_round.sv rtl/ds_dot8.sv rtl/ds_dot32.sv full/rtl/ds_store_queue.sv rtl/ds_quant.sv rtl/ds_swiglu.sv full/rtl/ds_stream_dma.sv full/rtl/ds_axi_bridge.sv"
sources="$sources full/rtl/ds_fp8_block.sv full/rtl/ds_host_output.sv full/rtl/ds_residual_dma.sv full/rtl/ds_moe_mmio.sv"
completed=
add_memory_block() {
    # Keep licensed inputs isolated by block, including when both run.
    if [ -z "$2" ]; then
        echo "SKIPPED $1: missing ICsprout55 SRAM views ($4)"
        return
    fi
    for corner in tt ss ff; do
        cp "$2/$corner.lib" "$d/$1-mem-$corner.lib"
    done
    cp "$2/$3.sv" "$d/$1-mem.sv"
    sources="$sources full/rtl/$1.sv"
}
report_flag=
if [ "$mode" = logic-only ]; then
    echo 'LOGIC ONLY: SRAM and register-file arcs excluded. No macro qualification.'
    sources="full/rtl/ds_dense.sv full/rtl/ds_axi_stream.sv full/rtl/ds_wide_dma.sv full/rtl/ds_cpu_cache.sv full/rtl/ds_stack_ram.sv"
    report_flag=--logic-only
else
    add_memory_block ds_axi_stream "${DS_STREAM_MACROS:-}" ds_sram_dp DS_STREAM_MACROS
    add_memory_block ds_stack_ram "${DS_STACK_MACROS:-}" ds_sram_sp DS_STACK_MACROS
    add_memory_block ds_dense "${DS_DENSE_MACROS:-}" ds_sram_sp DS_DENSE_MACROS
fi
for src in $sources; do
    top=$(basename "$src" .sv)
    mem=
    prep=
    memstat=
    config=
    if [ "$mode" = logic-only ]; then
        if [ "$top" = ds_dense ]; then config="chparam -set Lanes 32 ds_dense"; fi
        if [ "$top" = ds_cpu_cache ]; then config="chparam -set Line64 1 ds_cpu_cache"; fi
        yosys -ql "$d/$top.elab" -p "
            read_verilog -sv rtl/ds_pkg.sv rtl/ds_sram_sp.sv rtl/ds_sram_dp.sv rtl/ds_rf.sv $src
            $config
            hierarchy -check -top $top
            proc
            write_json $d/$top.hier.json
        "
        "${PYTHON:-python3}" full/flow/cut_memory.py "$d" "$top"
        config="read_json $d/$top.cut.json"
    elif [ "$top" = ds_dense ] || [ "$top" = ds_axi_stream ] || [ "$top" = ds_stack_ram ]; then
        mem=$d/$top-mem.sv
        prep="read_liberty -lib -ignore_miss_func $d/$top-mem-tt.lib"
        memstat="-liberty $d/$top-mem-tt.lib"
        if [ "$top" = ds_dense ]; then
            config="chparam -set Lanes 32 ds_dense"
        else
            # Neither the stack nor the stream controller has another array.
            # Refuse behavioral memories before they can expand into flops.
            config="hierarchy -check -top $top; proc; select -assert-none */m:*"
        fi
    fi
    if [ "$top" = ds_residual_dma ]; then
        src="full/rtl/ds_mix_round.sv full/rtl/ds_mix_mac.sv full/rtl/ds_value_normalize.sv $src"
    fi
    if [ "$mode" = blocks ]; then
        prep="$prep
            read_verilog -sv rtl/ds_pkg.sv $mem rtl/ds_rf.sv rtl/ds_rom.sv $src"
    fi
    yosys -ql "$d/$top.synth" -p "
        $prep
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
    # Drop flattening metadata only. Every physical cell needs an area.
    yosys -ql "$d/$top.check" -p "
        read_json $d/$top.json
        hierarchy -check -top $top
        check -assert
        delete t:\$scopeinfo
        stat -liberty $d/tt.lib $memstat
        write_verilog -simple-lhs -noattr -noexpr -nohex -nodec $d/$top.v
    "
    grep 'Chip area' "$d/$top.check"
    if grep 'Area for cell type .* is unknown' "$d/$top.check"; then exit 1; fi
    for corner in tt ss ff; do
        for period in 10 4 2; do
            log=$d/$top-$corner-$period.log
            docker run --network none --rm -e DS_MODE="$mode" -e TOP="$top" -e CORNER="$corner" -e PERIOD="$period" \
                -v "$PWD/$d:/work:ro" -w /work ds1214-opensta:local block.tcl >"$log" 2>&1
            if grep -E 'Error:|Warning: .*missing|not found' "$log"; then exit 1; fi
            echo "$top $corner ${period}ns"
            grep -E 'slack |tns|Total ' "$log"
        done
    done
    completed="$completed $top"
done
printf '%s\n' $completed >"$d/completed-blocks.txt"
"${PYTHON:-python3}" full/flow/timing.py $report_flag --require 100
