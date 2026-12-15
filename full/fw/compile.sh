#!/bin/sh
set -eu
# Run from full/. Small uses the same firmware and all 40 layers.
strip=-Wl,--strip-all
cpu=generic_rv32+m+c
variant=$1
case "$variant" in
  *-symbols) variant=${variant%-symbols}; strip= ;;
esac
case "$variant" in
  small) defs=-DREDUCED ;;
  window) defs="-DREDUCED -DDS_LONG_WINDOW" ;;
  window-prefill) defs="-DREDUCED -DDS_LONG_WINDOW -DDS_PREFILL -DDS_RESIDUAL -DDS_DOT -DDS_VALUES" ;;
  small-prefill) defs="-DREDUCED -DDS_PREFILL -DDS_RESIDUAL -DDS_DOT -DDS_VALUES" ;;
  prefill) defs="-DDS_PREFILL -DDS_RESIDUAL -DDS_DOT -DDS_VALUES" ;;
  prefill-raw) defs="-DDS_PREFILL -DDS_RESIDUAL -DDS_DOT -DDS_VALUES -DDS_RAW_VALUES" ;;
  prefill-raw-profile) defs="-DDS_PREFILL -DDS_RESIDUAL -DDS_DOT -DDS_VALUES -DDS_RAW_VALUES -DDS_PROFILE_PHASES" ; strip= ;;
  prefill-dot) defs="-DDS_PREFILL -DDS_RESIDUAL -DDS_DOT" ;;
  prefill-dot-profile) defs="-DDS_PREFILL -DDS_RESIDUAL -DDS_DOT -DDS_PROFILE_PHASES" ; strip= ;;
  prefill-control) defs="-DDS_PREFILL -DDS_RESIDUAL" ;;
  prefill-control-profile) defs="-DDS_PREFILL -DDS_RESIDUAL -DDS_PROFILE_PHASES" ; strip= ;;
  prefill-profile) defs="-DDS_PREFILL -DDS_RESIDUAL -DDS_DOT -DDS_VALUES -DDS_PROFILE_PHASES" ; strip= ;;
  residual) defs=-DDS_RESIDUAL ; strip= ;;
  residual-profile) defs="-DDS_RESIDUAL -DDS_PROFILE_PHASES" ; strip= ;;
  projection-serial) defs="-DDS_PREFILL -DPROJECTION_PROBE=1" ;;
  projection-tiled) defs="-DDS_PREFILL -DPROJECTION_PROBE=4" ;;
  probe) defs=-DPROBE ;;
  moe-probe) defs=-DMOE_PROBE ;;
  profile) defs=-DDS_PROFILE_PHASES ; strip= ;;
  im-control) defs= ; strip= ; cpu=generic_rv32+m ;;
  symbols) defs= ; strip= ;;
  release) defs= ;;
  *) exit 2 ;;
esac
"${PYTHON:-build/venv/bin/python}" -m ziglang cc -target riscv32-freestanding -mcpu="$cpu" \
  -ffreestanding -fno-builtin -fno-stack-protector -ffp-contract=off -O3 -g0 $strip -Wl,-T,fw/link.ld \
  $defs fw/main.c -o build/"$1".elf
