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

/* time stamps: counter value when the book last changed for our stock (TIN), and
 * when a decision was last written to the lane's SIGNAL register (TOUT) */
HAL_INLINE uint32_t cycles_tin(void)  { return mmio_read(ADDR_CYCLE + CYCLE_TIN_OFF); }
HAL_INLINE uint32_t cycles_tout(void) { return mmio_read(ADDR_CYCLE + CYCLE_TOUT_OFF); }

/* ---- feed unit (Step 8/10): plays the feed memory into the order book ----
 * Always use these (word stores): a byte store would repeat the byte in all 4 lanes. */
#define FEED_ST_RUNNING  1u
#define FEED_ST_DONE     2u
HAL_INLINE void feed_start(uint32_t count) {
    mmio_write(ADDR_FEED_CTRL + FEED_COUNT_OFF, count);
    mmio_write(ADDR_FEED_CTRL + FEED_START_OFF, 1u);   /* also empties the book */
}
HAL_INLINE void feed_stop(void) { mmio_write(ADDR_FEED_CTRL + FEED_START_OFF, 0u); }
HAL_INLINE uint32_t feed_status(void) { return mmio_read(ADDR_FEED_CTRL + FEED_STATUS_OFF); }

/* ---- order book of lane L (Step 9/10) ---- */
#define LANE_ST_CHANGED  1u                          /* reading STATUS clears it */
#define LANE_SIGNAL_BUY  1u
#define LANE_SIGNAL_SELL 2u
HAL_INLINE void     book_follow(uint32_t symbol) { mmio_write(ADDR_LANE_L + LANE_CFG_OFF, symbol); }
HAL_INLINE uint32_t book_status(void)   { return mmio_read(ADDR_LANE_L + LANE_STATUS_OFF); }
HAL_INLINE uint32_t book_bid(void)      { return mmio_read(ADDR_LANE_L + LANE_BID_OFF); }
HAL_INLINE uint32_t book_ask(void)      { return mmio_read(ADDR_LANE_L + LANE_ASK_OFF); }
HAL_INLINE uint32_t book_depth(void)    { return mmio_read(ADDR_LANE_L + LANE_DEPTH_OFF); }
HAL_INLINE uint32_t book_last(void)     { return mmio_read(ADDR_LANE_L + LANE_LAST_OFF); }
HAL_INLINE uint32_t book_counters(void) { return mmio_read(ADDR_LANE_L + LANE_CNT_OFF); }
/* one level: side 0 bid / 1 ask; returns [15:0] price, [31:16] qty (0 if the level is empty) */
HAL_INLINE uint32_t book_level(uint32_t side, uint32_t level) {
    mmio_write(ADDR_LANE_L + LANE_LEVEL_OFF, (side << 8) | level);
    return mmio_read(ADDR_LANE_L + LANE_LEVEL_OFF);
}
HAL_INLINE void     book_signal(uint32_t decision) { mmio_write(ADDR_LANE_L + LANE_SIGNAL_OFF, decision); }

/* ---- system ---- */
HAL_INLINE void sys_exit(uint32_t code) {
    mmio_write(ADDR_SYS + SYS_EXIT_OFF, code);
    for (;;) { }
}

#endif /* HAL_H */
