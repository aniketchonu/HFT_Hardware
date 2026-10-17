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

/* ---- UART ----
 * STATUS bits: 0 TX queue full, 1 RX byte waiting, 2 TX idle, 3 RX overrun.
 * The transmit side has a 16-byte queue, so uart_putc only waits when it is full. */
#define UART_ST_TX_FULL   1u
#define UART_ST_RX_READY  2u
#define UART_ST_TX_IDLE   4u
#define UART_ST_RX_OVR    8u

HAL_INLINE void uart_putc(char c) {
    while (mmio_read(ADDR_UART + UART_STATUS_OFF) & UART_ST_TX_FULL) { }
    mmio_write(ADDR_UART + UART_TX_OFF, (uint8_t)c);
}

/* wait until every queued byte has left the pin (e.g. before stopping) */
HAL_INLINE void uart_flush(void) {
    while (!(mmio_read(ADDR_UART + UART_STATUS_OFF) & UART_ST_TX_IDLE)) { }
}

HAL_INLINE int uart_rx_ready(void) {
    return (mmio_read(ADDR_UART + UART_STATUS_OFF) & UART_ST_RX_READY) != 0;
}

/* blocking read of one received byte */
HAL_INLINE uint8_t uart_getc(void) {
    while (!uart_rx_ready()) { }
    return (uint8_t)mmio_read(ADDR_UART + UART_RX_OFF);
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
/* upper 32 bits, as latched by the last cycles() call */
HAL_INLINE uint32_t cycles_hi(void) { return mmio_read(ADDR_CYCLE + CYCLE_HI_OFF); }
/* restart the counter from 0 */
HAL_INLINE void cycles_reset(void) { mmio_write(ADDR_CYCLE + CYCLE_LO_OFF, 0u); }

/* ---- system ---- */
HAL_INLINE void sys_exit(uint32_t code) {
    mmio_write(ADDR_SYS + SYS_EXIT_OFF, code);
    for (;;) { }
}

#endif /* HAL_H */
