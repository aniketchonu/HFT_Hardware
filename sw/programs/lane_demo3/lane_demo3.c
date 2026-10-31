/* ============================================================================
 * lane_demo3.c - lane H reacts to price jumps: polling against the interrupt (Step 28)
 *
 * Built for the system with core H = the 3-stage core with the interrupt
 * (hft_soc.v CORE_H_KIND = 1). The same program runs on all three cores:
 *   core L: sends stock 9 to lane H (everything else is ignored) and starts the demo
 *           feed for each round when core H asks for it
 *   core M: nothing (returns at once)
 *   core H: follows stock 9; its jump detector counts every step of bid + ask over
 *           T = 40 (no cool-down). During the feed core H does background work (a
 *           fixed block of arithmetic, a "work unit", over and over), and reacts to
 *           every jump it notices:
 *     round 1, polling: after each work unit it reads the jump counter; if it went up,
 *       it reacts
 *     round 2, interrupt: lane H's latch raises core H's interrupt line on the jump;
 *       the handler reacts at once, wherever the work is, and returns to it
 *   A reaction measures how late it is: cycles() - irq_time(), where IRQ_T is the
 *   hardware's own time stamp of the jump (market_regs.v). Then it prints, per round:
 *   the jumps the hardware counted, the reactions, their latency (min..max, average)
 *   and the work units done.
 * Everything printed is predicted to the cycle by model/multi_iss.py (tb_soc checks it).
 * Exit code = number of failed checks of that core (0 on every core = LED3).
 * Plain C89 style.
 * ============================================================================ */
#include <stdint.h>
#include "hal.h"
#include "libc.h"

#define FEED_COUNT 1024u        /* the demo feed */
#define STOCK_H    9u           /* lane H's stock in the demo feed */
#define JUMP_T     40u          /* a step of bid + ask over 40 is a jump */
#define UNIT_LOOPS 24u          /* size of one work unit */

static int fails;

static void check(const char *what, uint32_t ok) {
    if (!ok) {
        fails++;
        printf("FAIL %s\n", what);
    }
}

/* ---- the background work: a small fixed block of arithmetic ---- */
static uint32_t work[16];

static uint32_t work_unit(uint32_t x) {
    uint32_t i;
    for (i = 0; i < UNIT_LOOPS; i++) {
        x = x * 1664525u + 1013904223u;
        work[i & 15u] ^= x;
    }
    return x;
}

/* ---- the reactions of one round ---- */
static volatile uint32_t n_react, lat_min, lat_max, lat_sum;

static void react(void) {
    uint32_t lat = cycles() - irq_time();               /* how late we are, by the hardware's clock */
    n_react++;
    if (lat < lat_min) lat_min = lat;
    if (lat > lat_max) lat_max = lat;
    lat_sum += lat;
}

/* round 2: the handler. GCC saves the registers it uses and returns with mret. */
static void __attribute__((interrupt("machine"))) on_jump(void) {
    react();
    irq_ack();                                           /* clear pending, stay enabled */
}

static uint32_t avg_of(uint32_t sum, uint32_t n) { return n ? sum / n : 0u; }

/* one round on core H; returns the work units done */
static uint32_t round_h(uint32_t r, uint32_t *jumps) {
    uint32_t units = 0, x = 12345u, seen, c0;
    n_react = 0; lat_min = 0xFFFFFFFFu; lat_max = 0; lat_sum = 0;
    c0 = jump_count();
    if (r == 1u) {
        seen = c0;
        while (!(feed_status() & FEED_ST_DONE)) {
            x = work_unit(x);
            units++;
            if (jump_count() != seen) {                  /* polling: look after each unit */
                seen = jump_count();
                react();
            }
        }
    } else {
        irq_latch(1u);                                   /* clear old jumps, line on */
        irq_handler_set(on_jump);
        irq_core_on();
        while (!(feed_status() & FEED_ST_DONE)) {
            x = work_unit(x);
            units++;
        }
        irq_core_off();
        irq_latch(0u);
    }
    *jumps = (jump_count() - c0) & 0xFFu;
    work[0] ^= x;
    return units;
}

int main(void) {
    uint32_t id, r, units[3], jumps[3], n[3], mn[3], mx[3], av[3];

    id = core_id();
    if (id == LANE_M) return 0;
    if (id == LANE_L) {
        printf("lane demo 3: lane H reacts to price jumps, polling vs interrupt\n");
        class_assign(STOCK_H, LANE_H);
        for (r = 1u; r <= 2u; r++) {
            mb_wait(LANE_H);                             /* core H ready */
            feed_start(FEED_COUNT);
            mb_send(LANE_H, r);                          /* go */
        }
        mb_wait(LANE_H);                                 /* core H done */
        printf("core L: PASS\n");
        uart_flush();
        return 0;
    }

    /* core H */
    lane_follow(LANE_H, STOCK_H);
    jump_set(JUMP_T, 0u);
    for (r = 1u; r <= 2u; r++) {
        mb_send(LANE_L, r);                              /* ready */
        mb_wait(LANE_L);                                 /* go */
        units[r] = round_h(r, &jumps[r]);
        n[r] = n_react; mn[r] = lat_min; mx[r] = lat_max; av[r] = avg_of(lat_sum, n_react);
    }
    for (r = 1u; r <= 2u; r++) {
        printf("round %u (%s): %u jumps, %u reactions, latency %u..%u, avg %u cycles, %u work units\n",
               r, r == 1u ? "polling  " : "interrupt", jumps[r], n[r], mn[r], mx[r], av[r], units[r]);
    }
    check("jumps in round 1", jumps[1] > 0u);
    check("same jumps in both rounds", jumps[1] == jumps[2]);
    check("a reaction in each round", n[1] > 0u && n[2] > 0u);
    check("interrupt reacts faster on average", av[2] < av[1]);
    if (av[2]) printf("interrupt vs polling: %u.%02ux faster on average\n", av[1] / av[2],
                      (av[1] % av[2]) * 100u / av[2]);
    mb_send(LANE_L, 3u);                                 /* done */
    printf(fails ? "core H: FAILED\n" : "core H: PASS\n");
    uart_flush();
    return fails;
}
