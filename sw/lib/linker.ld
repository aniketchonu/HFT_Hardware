/* ============================================================================
 * linker.ld - where each part of a program goes in memory
 *
 *   I-BRAM 0x0000_0000 16 KB : code only (.text)
 *   D-BRAM 0x0001_0000 16 KB : constants (.rodata), variables (.data/.bss), stack
 *
 * Why constants live in D-BRAM: our core is Harvard. Loads and stores go to
 * D-BRAM or MMIO and can NOT read I-BRAM. A string literal left in I-BRAM would
 * be unreadable. (RV5's script put .rodata in IMEM; we moved it.)
 *
 * scripts/build_sw.py turns the ELF into imem.hex and dmem.hex, which Vivado
 * loads into the two BRAMs with $readmemh, so .data needs no copy at start-up.
 * ============================================================================ */
OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY {
    IMEM (rx) : ORIGIN = 0x00000000, LENGTH = 16K
    DMEM (rw) : ORIGIN = 0x00010000, LENGTH = 16K
}

STACK_SIZE = 4K;

SECTIONS {
    .text : {
        KEEP(*(.text.init))          /* crt0 first, so reset (pc = 0) lands on _start */
        *(.text .text.*)
    } > IMEM

    .rodata : {
        *(.rodata .rodata.* .srodata .srodata.*)
    } > DMEM

    .data : {
        *(.data .data.*)
        __global_pointer$ = . + 0x800;
        *(.sdata .sdata.*)
    } > DMEM

    .bss (NOLOAD) : {
        __bss_start = .;
        *(.sbss .sbss.* .bss .bss.* COMMON)
        . = ALIGN(4);
        __bss_end = .;
    } > DMEM

    _stack_top = ORIGIN(DMEM) + LENGTH(DMEM);
    _stack_bottom = _stack_top - STACK_SIZE;
    ASSERT(__bss_end <= _stack_bottom, "D-BRAM full: data + bss run into the stack")

    /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.note*) *(.eh_frame*) }
}
