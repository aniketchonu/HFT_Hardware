/* ============================================================================
 * tri_hello.c - the three cores work together for the first time (Step 15)
 *
 * The same program runs on all three cores; core_id() says which one it is.
 *   1. each core says hello (its lines come out tagged "L: ", "M: ", "H: ")
 *   2. a message goes round the ring L -> M -> H -> L through the mailbox, each core
 *      adding its own number
 *   3. each core counts in its own word of the shared RAM, then core L adds them up
 *      (the cores reach the shared RAM through the arbiter, at the same time)
 *   4. each core makes a decision in its own lane: its TOUT and the lane's TOUT
 *      must be the same; core L must not be able to change lane M (core M runs)
 *   5. core H sets KILL; after that, a decision in any lane is ignored
 * Exit code = number of failed checks (0 on every core = LED3 on the board).
 * Everything printed is predicted by model/multi_iss.py (three cores in lockstep).
 * Plain C89 style.
 * ============================================================================ */
#include <stdint.h>
#include "hal.h"
#include "libc.h"

static int fails;
static const char name[3] = { 'L', 'M', 'H' };

static void check(const char *what, uint32_t got, uint32_t want) {
    if (got != want) {
        fails++;
        printf("FAIL %s: got %u, want %u\n", what, got, want);
    }
}

int main(void) {
    uint32_t id, v, i, sum, next, prev;

    id = core_id();
    next = (id + 1u) % 3u;
    prev = (id + 2u) % 3u;
    printf("core %c here (id %u), my lane is at %x\n", name[id], id, LANE_ADDR(id, 0));
    /* the shared RAM keeps its contents over the reset button (like the block RAMs):
     * clear my words first. The ring below makes sure every core has done this
     * before core L looks at them. */
    SHARED(8u + id) = 0u;
    SHARED(16u + id) = 0u;

    /* 2. the ring: L starts it, each core adds 10 x (its id + 1) */
    if (id == LANE_L) {
        mb_send(next, 100u);
        v = mb_wait(prev);
        printf("ring: back at L with %u\n", v);
        check("ring", v, 100u + 20u + 30u);
    } else {
        v = mb_wait(prev);
        printf("ring: got %u from %c\n", v, name[prev]);
        mb_send(next, v + 10u * (id + 1u));
    }

    /* 3. shared RAM: each core counts in its own word, all at the same time */
    for (i = 0; i < 40u; i++) SHARED(8u + id) = SHARED(8u + id) + id + 1u;
    SHARED(16u + id) = 1u;                            /* "I'm done counting" */
    if (id == LANE_L) {
        while (!(SHARED(16u) && SHARED(17u) && SHARED(18u))) { }
        sum = SHARED(8u) + SHARED(9u) + SHARED(10u);
        printf("shared RAM: %u + %u + %u = %u\n", SHARED(8u), SHARED(9u), SHARED(10u), sum);
        check("shared sum", sum, 40u * (1u + 2u + 3u));
    }

    /* 4. a decision in my own lane: my TOUT and my lane's TOUT are the same */
    lane_signal(id, LANE_SIGNAL_BUY);
    check("TOUT", lane_tout(id), cycles_tout());
    check("signal kept", mmio_read(LANE_ADDR(id, LANE_SIGNAL_OFF)), LANE_SIGNAL_BUY);
    if (id == LANE_L) {
        lane_follow(LANE_M, 5u);                      /* not allowed: core M is running */
        mb_send(LANE_M, 1u);                          /* tell M to look */
    }
    if (id == LANE_M) {
        mb_wait(LANE_L);
        check("lane M untouched by core L", mmio_read(LANE_ADDR(LANE_M, LANE_CFG_OFF)), 0u);
        printf("lane M still follows stock %u\n", mmio_read(LANE_ADDR(LANE_M, LANE_CFG_OFF)));
        mb_send(LANE_H, 2u);
    }

    /* 5. KILL */
    if (id == LANE_H) {
        mb_wait(LANE_M);
        mb_kill();
        mb_send(LANE_L, 3u);
        mb_send(LANE_M, 3u);
        printf("KILL sent\n");
    } else {
        while (!(mb_status() & MB_KILL)) { }
    }
    lane_signal(id, LANE_SIGNAL_SELL);                /* must be ignored now */
    check("signal after KILL", mmio_read(LANE_ADDR(id, LANE_SIGNAL_OFF)), LANE_SIGNAL_BUY);
    printf("after KILL my lane's decision is still %u\n", mmio_read(LANE_ADDR(id, LANE_SIGNAL_OFF)));
    printf(fails ? "core %c: FAILED\n" : "core %c: PASS\n", name[id]);
    uart_flush();
    return fails;
}
