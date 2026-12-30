/* SPDX-License-Identifier: MIT */
ENTRY(DriverEntry)
SECTIONS
{
  . = 0x220;
  .text : { *(.text.DriverEntry) *(.text*) *(.rodata*) }
  . = ALIGN(0x20);
  .data : { *(.data*) *(.bss*) *(COMMON) }
  . = ALIGN(0x20);
  /DISCARD/ : { *(.ARM.exidx*) *(.ARM.extab*) *(.comment) *(.note*) *(.ARM.attributes) }
}
