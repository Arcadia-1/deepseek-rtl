#!/bin/sh
set -eu
# Run from full/. Small uses the same firmware and all 40 layers.
strip=-Wl,--strip-all
cpu=generic_rv32+m+c
variant=$1
case "$variant" in
  *-symbols) variant=${variant%-symbols}; strip= ;;
esac
tiled="-DDS_PREFILL -DDS_RESIDUAL"
dot="$tiled -DDS_DOT"
values="$dot -DDS_VALUES"
prefill="$values -DDS_RMS_SCALE"
case "$variant" in
  small) defs=-DREDUCED ;;
  window) defs="-DREDUCED -DDS_LONG_WINDOW" ;;
  window-prefill) defs="-DREDUCED -DDS_LONG_WINDOW $prefill" ;;
  small-prefill) defs="-DREDUCED $prefill" ;;
  prefill) defs=$prefill ;;
  prefill-profile) defs="$prefill -DDS_PROFILE_PHASES" ; strip= ;;
  prefill-cpu-rms) defs=$values ;;
  prefill-cpu-rms-profile) defs="$values -DDS_PROFILE_PHASES" ; strip= ;;
  prefill-raw) defs="$prefill -DDS_RAW_VALUES" ;;
  prefill-raw-profile) defs="$prefill -DDS_RAW_VALUES -DDS_PROFILE_PHASES" ; strip= ;;
  prefill-dot) defs=$dot ;;
  prefill-dot-profile) defs="$dot -DDS_PROFILE_PHASES" ; strip= ;;
  prefill-control) defs=$tiled ;;
  prefill-control-profile) defs="$tiled -DDS_PROFILE_PHASES" ; strip= ;;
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
