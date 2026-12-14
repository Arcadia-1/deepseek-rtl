#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
d=full/build/ecp5
script=full/flow/ecp5.ys
set -- "${1:-compact}"
case "$1" in
    compact) set -- --lpf-allow-unconstrained --textcfg "$d/soc.config" ;;
    burst) d=full/build/ecp5-burst; script=full/flow/ecp5-burst.ys
        set -- --out-of-context --write "$d/routed.json" ;;
    *) exit 2 ;;
esac
mkdir -p "$d"
yosys -ql "$d/synth.log" "$script" >"$d/console" 2>&1 || { tail -30 "$d/console"; exit 1; }
"${NEXTPNR:-nextpnr-ecp5}" --85k --package CABGA756 --speed 6 --seed 1214 --freq 25 \
    --json "$d/chip.json" --report "$d/report.json" \
    "$@" >"$d/pnr.log" 2>&1 || { tail -35 "$d/pnr.log"; exit 1; }
grep 'Max frequency' "$d/pnr.log" | tail -1
python3 full/flow/ecp5.py "$d"
