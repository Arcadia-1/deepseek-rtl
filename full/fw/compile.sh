#!/bin/sh
set -eu
# Run from full/. Small uses the same firmware and all 40 layers.
case "$1" in
  small) defs=-DREDUCED ;;
  probe) defs=-DPROBE ;;
  release) defs= ;;
  *) exit 2 ;;
esac
"${PYTHON:-build/venv/bin/python}" -m ziglang cc -target riscv32-freestanding -mcpu=generic_rv32+m \
  -ffreestanding -fno-builtin -fno-stack-protector -ffp-contract=off -O3 -g0 -Wl,--strip-all -Wl,-T,fw/link.ld \
  $defs fw/main.c -o build/"$1".elf
