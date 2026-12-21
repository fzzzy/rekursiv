ENTRY(_start)

MEMORY
{
    /* Place ARM firmware at 16 MiB in DDR3, well clear of boot/page tables (0..16M)
       and well below OBJEKT body RAM (128..192M) and REKURSIV.IMG (192..256M) */
    DDR (rwx) : ORIGIN = 0x01000000, LENGTH = 16M
}

SECTIONS
{
    .text : {
        KEEP(*(.text.start))
        *(.text .text.*)
    } > DDR

    .rodata : ALIGN(4) {
        *(.rodata .rodata.*)
    } > DDR

    .data : ALIGN(4) {
        *(.data .data.*)
    } > DDR

    .bss (NOLOAD) : ALIGN(4) {
        _bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(4);
        _bss_end = .;
    } > DDR

    . = ALIGN(16);
    _stack_bottom = .;
    . += 64K;
    _stack_top = .;
}
