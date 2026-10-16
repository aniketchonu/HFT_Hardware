# ============================================================================
# crt0.S - the first code that runs after reset (pc = 0)
#   1. set up gp and sp
#   2. clear .bss (BRAM keeps old values across a reset button press)
#   3. call main()
#   4. write main's return value to SYS_EXIT (ends simulation; on the board it
#      is just a register) and then spin forever
# ============================================================================
    .section .text.init
    .globl _start
_start:
    .option push
    .option norelax
    la      gp, __global_pointer$
    .option pop
    la      sp, _stack_top

    la      t0, __bss_start
    la      t1, __bss_end
1:  bgeu    t0, t1, 2f
    sw      zero, 0(t0)
    addi    t0, t0, 4
    j       1b
2:
    call    main

    li      t0, 0xF00000F0          # ADDR_SYS + SYS_EXIT_OFF (see mmio_map.h)
    sw      a0, 0(t0)
3:  j       3b
