/* ============================================================================
 * linker.ld - where each part of a program goes in memory
 *
 *   I-BRAM 0x0000_0000 16 KB : code only (.text)
 *   D-BRAM 0x0001_0000 16 KB : constants (.rodata), the saved copy of .data,
 *                              variables (.data/.bss), stack (details below)
 *
 * Why constants live in D-BRAM: our core is Harvard. Loads and stores go to
 * D-BRAM or MMIO and can NOT read I-BRAM. A string literal left in I-BRAM would
 * be unreadable.
 *
 * Why .data is stored twice (Step 7): the reset button restarts the program but
 * does not reload the block RAMs. If a program changed an initialised variable,
 * the next run would start with the changed value. So the starting values of
 * .data are kept in a saved copy (__data_load, never written by the program),
 * and crt0.S copies them over .data (__data_start..__data_end) on every start.
 *
 * D-BRAM is split in two halves of 8 KB, so the saved copy and .data can be
 * placed with the usual "load address" mechanism (AT>), which every linker
 * (GNU ld, LLVM lld) handles the same way:
 *
 *   DROM 0x0001_0000  8 KB   .rodata, then the saved copy of .data (__data_load)
 *                            never written by the program
 *   DRAM 0x0001_2000  8 KB   .data (__data_start .. __data_end; zeros in dmem.hex,
 *                            filled by crt0 from the saved copy), .bss (cleared by
 *                            crt0), free space, stack (4 KB, grows down from 0x0001_4000)
 *
 * Both halves are the same block RAM; the split only decides where the linker puts
 * things. DROM is only a name: the hardware doesn't stop a store there.
 *
 * scripts/build_sw.py turns the ELF into imem.hex and dmem.hex (each loaded part
 * goes to its load address), which Vivado loads into the two BRAMs with $readmemh.
 * ============================================================================ */
OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY {
    IMEM (rx) : ORIGIN = 0x00000000, LENGTH = 16K
    DROM (r)  : ORIGIN = 0x00010000, LENGTH = 8K
    DRAM (rw) : ORIGIN = 0x00012000, LENGTH = 8K
}

STACK_SIZE = 4K;

SECTIONS {
    .text : {
        KEEP(*(.text.init))          /* crt0 first, so reset (pc = 0) lands on _start */
        *(.text .text.*)
    } > IMEM

    .rodata : {
        *(.rodata .rodata.* .srodata .srodata.*)
        . = ALIGN(8);
    } > DROM

    /* .data runs in DRAM; its starting values are stored right after .rodata in DROM */
    .data : {
        __data_start = .;
        *(.data .data.*)
        __global_pointer$ = . + 0x800;
        *(.sdata .sdata.*)
        . = ALIGN(8);
        __data_end = .;
    } > DRAM AT > DROM
    __data_load = LOADADDR(.data);

    .bss (NOLOAD) : {
        __bss_start = .;
        *(.sbss .sbss.* .bss .bss.* COMMON)
        . = ALIGN(4);
        __bss_end = .;
    } > DRAM

    _stack_top = ORIGIN(DRAM) + LENGTH(DRAM);
    _stack_bottom = _stack_top - STACK_SIZE;
    ASSERT(__bss_end <= _stack_bottom, "D-BRAM full: data + bss run into the stack")

    /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.note*) *(.eh_frame*) }
}
