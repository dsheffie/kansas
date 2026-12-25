/* sst1ex: all in RAM (64MB), the trace from 16MB up */
ENTRY(_start)
SECTIONS
{
  . = 0x00010000;
  .text   : { KEEP(*(.start)) *(.text*) }
  .rodata : { *(.rodata*) *(.sdata2*) }
  .data   : { *(.data*) *(.sdata*) *(.bss*) *(.sbss*) *(COMMON) }
  __stack_top = 0x00800000;
  . = 0x01000000;
  .trace  : { KEEP(*(.trace)) }
  /DISCARD/ : { *(.comment) *(.eh_frame*) }
}
