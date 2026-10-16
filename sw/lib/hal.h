/* ============================================================================
 * hal.h - small helpers to talk to our hardware from C.
 * Addresses come from mmio_map.h, which is generated from rtl/include/mmio_map.vh.
 * Everything is static inline, so there is no extra .c file to link.
 * Written in plain C89 style (variables declared at the top of each block)
 * so it also compiles with older GCC versions.
 * ============================================================================ */
#ifndef HAL_H
#define HAL_H

#include <stdint.h>
#include "mmio_map.h"

/* __inline__ works in every GCC version and every -std mode (plain "inline" is not C89) */
#define HAL_INLINE static __inline__

#define REG32(addr) (*(volatile uint32_t *)(uintptr_t)(addr))

HAL_INLINE void mmio_write(uint32_t addr, uint32_t v) { REG32(addr) = v; }
HAL_INLINE uint32_t mmio_read(uint32_t addr) { return REG32(addr); }

/* ---- UART ---- */
HAL_INLINE void uart_putc(char c) {
    while (mmio_read(ADDR_UART + UART_STATUS_OFF) & 1u) { }   /* wait while tx_busy */
    mmio_write(ADDR_UART + UART_TX_OFF, (uint8_t)c);
}

HAL_INLINE void uart_puts(const char *s) {
    while (*s) uart_putc(*s++);
}

HAL_INLINE void uart_put_hex(uint32_t v) {
    int i;
    uint32_t n;
    for (i = 28; i >= 0; i -= 4) {
        n = (v >> i) & 0xFu;
        uart_putc((char)(n < 10 ? '0' + n : 'A' + n - 10));
    }
}

HAL_INLINE void uart_put_dec(uint32_t v) {
    char buf[11];
    int i;
    i = 0;
    do { buf[i++] = (char)('0' + v % 10u); v /= 10u; } while (v);
    while (i) uart_putc(buf[--i]);
}

/* ---- cycle counter ---- */
HAL_INLINE uint32_t cycles(void) { return mmio_read(ADDR_CYCLE + CYCLE_LO_OFF); }

/* ---- system ---- */
HAL_INLINE void sys_exit(uint32_t code) {
    mmio_write(ADDR_SYS + SYS_EXIT_OFF, code);
    for (;;) { }
}

#endif /* HAL_H */
