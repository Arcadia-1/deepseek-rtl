ENTRY(_start)
SECTIONS {
  . = 0x10000;
  .text : { KEEP(*(.start)) *(.text*) }
  .rodata : { *(.srodata*) *(.rodata*) }
  .data : { *(.sdata*) *(.data*) }
  .bss (NOLOAD) : { *(.sbss*) *(.bss*) *(COMMON) }
  ASSERT(. < 0x3e00000, "firmware overlaps stack")
}
