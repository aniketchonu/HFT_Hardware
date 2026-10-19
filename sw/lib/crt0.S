# ============================================================================
# crt0.S - the first code that runs after reset (pc = 0)
#   1. set up gp and sp
#   2. copy the starting values of .data from their saved copy (Step 7), so a
#      press of the reset button really starts the program from scratch
#      (the block RAMs are not reloaded by the button)
#   3. clear .bss
#   4. call main()
#   5. write main's return value to SYS_EXIT (ends simulation; on the board it
#      is just a register) and then spin forever
# Symbols __data_load, __data_start, __data_end, __bss_start, __bss_end come
# from linker.ld. Both copies are word aligned and a whole number of words.
# ============================================================================
    .section .text.init
    .globl _start
_start:
    .option push
    .option norelax
    la      gp, __global_pointer$
    .option pop
    la      sp, _stack_top

    la      t0, __data_load         # from: saved copy
    la      t1, __data_start        # to:   .data
    la      t2, __data_end
1:  bgeu    t1, t2, 2f
    lw      t3, 0(t0)
    sw      t3, 0(t1)
    addi    t0, t0, 4
    addi    t1, t1, 4
    j       1b
2:
    la      t0, __bss_start
    la      t1, __bss_end
3:  bgeu    t0, t1, 4f
    sw      zero, 0(t0)
    addi    t0, t0, 4
    j       3b
4:
    call    main

    li      t0, 0xF00000F0          # ADDR_SYS + SYS_EXIT_OFF (see mmio_map.h)
    sw      a0, 0(t0)
5:  j       5b
