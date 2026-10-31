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

/* time stamps of lane L: counter value when its book last changed (TIN), and when
 * a decision was last written to its SIGNAL register (TOUT). Every lane also has
 * its own: lane_tin() / lane_tout() below. */
HAL_INLINE uint32_t cycles_tin(void)  { return mmio_read(ADDR_CYCLE + CYCLE_TIN_OFF); }
HAL_INLINE uint32_t cycles_tout(void) { return mmio_read(ADDR_CYCLE + CYCLE_TOUT_OFF); }

/* ---- feed unit (Step 8/10): plays the feed memory into the lanes' order books ----
 * Always use these (word stores): a byte store would repeat the byte in all 4 lanes. */
#define FEED_ST_RUNNING  1u
#define FEED_ST_DONE     2u
HAL_INLINE void feed_start(uint32_t count) {
    mmio_write(ADDR_FEED_CTRL + FEED_COUNT_OFF, count);
    mmio_write(ADDR_FEED_CTRL + FEED_START_OFF, 1u);   /* also empties the three books */
}
HAL_INLINE void feed_stop(void) { mmio_write(ADDR_FEED_CTRL + FEED_START_OFF, 0u); }
HAL_INLINE uint32_t feed_status(void) { return mmio_read(ADDR_FEED_CTRL + FEED_STATUS_OFF); }

/* ---- class table (Step 13): which lane each stock goes to ----
 * After reset every stock is CLASS_IGNORE: set the table before starting the feed. */
HAL_INLINE void class_assign(uint32_t symbol, uint32_t cls) {
    uint32_t addr, shift, v;
    addr  = ADDR_CLASSIFIER + ((symbol & 16u) ? CLS_HI_OFF : CLS_LO_OFF);
    shift = 2u * (symbol & 15u);
    v = mmio_read(addr);
    v = (v & ~(3u << shift)) | ((cls & 3u) << shift);
    mmio_write(addr, v);
}
/* messages dropped in this run because their stock is CLASS_IGNORE */
HAL_INLINE uint32_t class_ignored(void) { return mmio_read(ADDR_CLASSIFIER + CLS_IGN_OFF); }

/* ---- the three lanes (Step 13): lane 0 = L, 1 = M, 2 = H ----
 * Each lane has an order book that follows one stock, and the same registers. */
#define LANE_L           0u
#define LANE_M           1u
#define LANE_H           2u
#define LANE_ST_CHANGED  1u                          /* reading STATUS clears it */
#define LANE_SIGNAL_BUY  1u
#define LANE_SIGNAL_SELL 2u
#define LANE_ADDR(lane, off) (ADDR_LANE_L + 0x100u * (lane) + (off))
HAL_INLINE void     lane_follow(uint32_t lane, uint32_t symbol) { mmio_write(LANE_ADDR(lane, LANE_CFG_OFF), symbol); }
HAL_INLINE uint32_t lane_status(uint32_t lane)   { return mmio_read(LANE_ADDR(lane, LANE_STATUS_OFF)); }
HAL_INLINE uint32_t lane_bid(uint32_t lane)      { return mmio_read(LANE_ADDR(lane, LANE_BID_OFF)); }
HAL_INLINE uint32_t lane_ask(uint32_t lane)      { return mmio_read(LANE_ADDR(lane, LANE_ASK_OFF)); }
HAL_INLINE uint32_t lane_depth(uint32_t lane)    { return mmio_read(LANE_ADDR(lane, LANE_DEPTH_OFF)); }
HAL_INLINE uint32_t lane_last(uint32_t lane)     { return mmio_read(LANE_ADDR(lane, LANE_LAST_OFF)); }
HAL_INLINE uint32_t lane_counters(uint32_t lane) { return mmio_read(LANE_ADDR(lane, LANE_CNT_OFF)); }
/* one level: side 0 bid / 1 ask; returns [15:0] price, [31:16] qty (0 if the level is empty) */
HAL_INLINE uint32_t lane_level(uint32_t lane, uint32_t side, uint32_t level) {
    mmio_write(LANE_ADDR(lane, LANE_LEVEL_OFF), (side << 8) | level);
    return mmio_read(LANE_ADDR(lane, LANE_LEVEL_OFF));
}
HAL_INLINE void     lane_signal(uint32_t lane, uint32_t decision) { mmio_write(LANE_ADDR(lane, LANE_SIGNAL_OFF), decision); }
/* the lane's own time stamps: counter value when its book last changed / its last decision */
HAL_INLINE uint32_t lane_tin(uint32_t lane)  { return mmio_read(LANE_ADDR(lane, LANE_TIN_OFF)); }
HAL_INLINE uint32_t lane_tout(uint32_t lane) { return mmio_read(LANE_ADDR(lane, LANE_TOUT_OFF)); }

/* ---- lane L's EMA unit (Step 19) ----
 * The hardware keeps a running average of 2 x the middle price, updated on every
 * change of lane L's book: avg += (2*mid - avg) >> k. ema_avg() is that average
 * x 256 (so ema_avg() >> 8 is in the same units as bid + ask). */
#define EMA_VALID 0x80000000u
HAL_INLINE uint32_t ema_ind(void)         { return mmio_read(ADDR_LANE_L + LANE_IND_OFF); }
HAL_INLINE uint32_t ema_avg(void)         { return ema_ind() & 0x1FFFFFFu; }
HAL_INLINE uint32_t ema_valid(void)       { return (ema_ind() & EMA_VALID) != 0u; }
HAL_INLINE void     ema_set_k(uint32_t k) { mmio_write(ADDR_LANE_L + LANE_IND_OFF, k & 15u); }

/* ---- lane M's history + slope unit (Step 20) ----
 * The hardware keeps the last 16 values of bid + ask of lane M's book and, after
 * each new one, works out their slope: sum of (2i - 15) x price[i], oldest first
 * (17 cycles; positive = rising). mom_slope() is the last finished one. */
#define MOM_VALID 0x80000000u
#define MOM_BUSY  0x40000000u
HAL_INLINE uint32_t mom_ind(void)   { return mmio_read(ADDR_LANE_M + LANE_IND_OFF); }
HAL_INLINE int32_t  mom_slope_of(uint32_t ind) {        /* the 25-bit slope, sign-extended */
    return (ind & 0x1000000u) ? (int32_t)(ind | 0xFE000000u) : (int32_t)(ind & 0x1FFFFFFu);
}
HAL_INLINE int32_t  mom_slope(void) { return mom_slope_of(mom_ind()); }
HAL_INLINE uint32_t mom_count(void) { return (mom_ind() >> 25) & 31u; }
HAL_INLINE uint32_t mom_valid(void) { return (mom_ind() & MOM_VALID) != 0u; }

/* ---- lane H's jump detector (Step 21) ----
 * The hardware compares each new bid + ask of lane H's book with the one before; a
 * step bigger than T is a jump and starts a cool-down of N book changes, during which
 * lane H ignores decisions (like KILL). After reset T = 40, N = 0 (counting only). */
#define JUMP_COOLING 0x80000000u
HAL_INLINE uint32_t jump_ind(void)     { return mmio_read(ADDR_LANE_H + LANE_IND_OFF); }
HAL_INLINE uint32_t jump_cooling(void) { return (jump_ind() & JUMP_COOLING) != 0u; }
HAL_INLINE uint32_t jump_count(void)   { return (jump_ind() >> 20) & 0xFFu; }
HAL_INLINE uint32_t jump_step(void)    { return jump_ind() & 0xFFFFu; }
HAL_INLINE void     jump_set(uint32_t t, uint32_t n) {
    mmio_write(ADDR_LANE_H + LANE_IND_OFF, ((n & 15u) << 16) | (t & 0xFFFFu));
}

/* ---- core H's interrupt (Step 28; the 3-stage core, hft_soc CORE_H_KIND = 1) ----
 * Lane H's interrupt latch (market_regs.v): a jump sets "pending"; the line to core H
 * is pending AND enable. IRQ_T is core H's cycle counter on the last jump, so
 * cycles() - irq_time() is how long the reaction took. The core takes the interrupt
 * when mstatus.MIE and mie.MEIE are on: it jumps to the handler set with
 * irq_handler_set(); a handler is a function with __attribute__((interrupt("machine")))
 * (GCC saves the registers it uses and returns with mret). The handler must call
 * irq_ack(), or the same jump interrupts again right after it returns. */
HAL_INLINE void     irq_latch(uint32_t enable) {        /* clear pending; line on (1) / off (0) */
    mmio_write(ADDR_LANE_H + LANE_IRQ_OFF, (enable ? IRQ_ENABLE : 0u) | IRQ_PENDING);
}
HAL_INLINE void     irq_ack(void)       { mmio_write(ADDR_LANE_H + LANE_IRQ_OFF, IRQ_ENABLE | IRQ_PENDING); }
HAL_INLINE uint32_t irq_status(void)    { return mmio_read(ADDR_LANE_H + LANE_IRQ_OFF); }
HAL_INLINE uint32_t irq_time(void)      { return mmio_read(ADDR_LANE_H + LANE_IRQT_OFF); }
HAL_INLINE void     irq_handler_set(void (*handler)(void)) {
    __asm__ __volatile__("csrw mtvec, %0" : : "r"(handler));
}
HAL_INLINE void     irq_core_on(void) {                 /* mie.MEIE, then mstatus.MIE */
    uint32_t meie = 1u << 11;
    __asm__ __volatile__("csrs mie, %0" : : "r"(meie));
    __asm__ __volatile__("csrsi mstatus, 8" : : : "memory");
}
HAL_INLINE void     irq_core_off(void)  { __asm__ __volatile__("csrci mstatus, 8" : : : "memory"); }

/* ---- orders and risk checks (Step 22) ----
 * A decision can carry a quantity and a price: lane_order(lane, LANE_SIGNAL_BUY, 10, 0)
 * buys 10 at the best ask (price 0 = the best price). lane_signal(lane, 1 / 2) is still
 * one share at the best price. Every decision goes through the lane's risk checks;
 * a rejected one isn't stored and doesn't stamp TOUT. All limits are 0 = off. */
#define REJ_POS   1u
#define REJ_SIZE  2u
#define REJ_BAND  4u
#define REJ_RATE  8u
#define REJ_KILL  16u
#define REJ_COOL  32u
HAL_INLINE void lane_order(uint32_t lane, uint32_t side, uint32_t qty, uint32_t price) {
    mmio_write(LANE_ADDR(lane, LANE_SIGNAL_OFF), ((price & 0xFFFFu) << 16) | ((qty & 0xFFu) << 8) | (side & 3u));
}
/* position limit (every lane); max quantity and price band (lane H only; 0 = off) */
HAL_INLINE void lane_risk_set(uint32_t lane, uint32_t pos_limit, uint32_t max_qty, uint32_t band) {
    mmio_write(LANE_ADDR(lane, LANE_RISK_OFF), ((band & 0xFFFFu) << 16) | ((max_qty & 0xFFu) << 8) | (pos_limit & 0xFFu));
}
/* lane H's rate limit: `tokens` decisions at once, one more every `period` cycles (0 = off) */
HAL_INLINE void lane_rate_set(uint32_t tokens, uint32_t period) {
    mmio_write(LANE_ADDR(LANE_H, LANE_RATE_OFF), ((period & 0xFFFFu) << 16) | (tokens & 0xFFu));
}
HAL_INLINE int32_t  lane_pos(uint32_t lane) {                 /* the position, sign-extended */
    uint32_t v = mmio_read(LANE_ADDR(lane, LANE_POS_OFF)) & 0xFFFFu;
    return (v & 0x8000u) ? (int32_t)(v | 0xFFFF0000u) : (int32_t)v;
}
HAL_INLINE uint32_t lane_rejects(uint32_t lane) { return mmio_read(LANE_ADDR(lane, LANE_POS_OFF)) >> 16; }
HAL_INLINE uint32_t lane_rej_why(uint32_t lane) { return mmio_read(LANE_ADDR(lane, LANE_REJ_OFF)); }

/* ---- lane L under its Phase 0 names (Steps 9/10) ---- */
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

/* ---- three cores (Step 15) ---- */
/* which core this is: 0 L, 1 M, 2 H (all three can run the same program) */
HAL_INLINE uint32_t core_id(void) { return mmio_read(ADDR_SYS + SYS_CORE_ID_OFF); }

/* mailbox: one slot per (sender, receiver); the bits in mb_status() say which have news */
#define MB_KILL 8u
HAL_INLINE void     mb_send(uint32_t to, uint32_t value) { mmio_write(ADDR_MAILBOX + 4u * to, value); }
HAL_INLINE uint32_t mb_status(void) { return mmio_read(ADDR_MAILBOX + MB_STATUS_OFF); }
/* the last message from core `from` (reading it clears its bit in mb_status) */
HAL_INLINE uint32_t mb_read(uint32_t from) { return mmio_read(ADDR_MAILBOX + 4u * from); }
/* wait for a message from core `from` and return it */
HAL_INLINE uint32_t mb_wait(uint32_t from) {
    while (!(mb_status() & (1u << from))) { }
    return mb_read(from);
}
/* KILL: from now on every lane ignores decisions (until reset) */
HAL_INLINE void     mb_kill(void) { mmio_write(ADDR_MAILBOX + MB_STATUS_OFF, 1u); }

/* shared RAM: 256 words all three cores see (word accesses only) */
#define SHARED(i) REG32(ADDR_SHARED + 4u * (i))

/* ---- system ---- */
HAL_INLINE void sys_exit(uint32_t code) {
    mmio_write(ADDR_SYS + SYS_EXIT_OFF, code);
    for (;;) { }
}

#endif /* HAL_H */
