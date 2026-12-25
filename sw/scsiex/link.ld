/* scsiex: code + rodata in the ROM image at 0xfff00000 (image offset 0x300000);
 * .data/.bss/stacks in RAM. */
ENTRY(_start)
MEMORY
{
  ROM (rx)  : ORIGIN = 0xfff00000, LENGTH = 1M
  RAM (rwx) : ORIGIN = 0x00100000, LENGTH = 1M
}
SECTIONS
{
  .vectors : { KEEP(*(.vectors)) } > ROM
  .text    : { *(.text*) } > ROM
  .rodata  : { *(.rodata*) *(.sdata2*) } > ROM
  .data    : { __data_start = .; *(.data*) *(.sdata*) . = ALIGN(4); __data_end = .; } > RAM AT> ROM
  __data_lma = LOADADDR(.data);
  .bss (NOLOAD) : { __bss_start = .; *(.bss*) *(.sbss*) *(COMMON) . = ALIGN(4); __bss_end = .; } > RAM
  __stack_top = 0x00180000;
  __trap_stack = 0x001c0000;
  /DISCARD/ : { *(.comment) *(.eh_frame*) }
}
