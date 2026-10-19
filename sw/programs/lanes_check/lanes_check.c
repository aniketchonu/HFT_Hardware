/* ============================================================================
 * lanes_check.c - one core watching all three lanes (Step 13)
 *
 * The class table sends one stock to each lane: lane L follows stock 3, lane M
 * stock 6, lane H stock 9 (lc_sym in lanes_exp.h); every other stock is ignored.
 * Then the demo feed (1024 messages) is played, and while it runs this program
 * goes round the three lanes: whenever a lane's book has changed, it reads that
 * book's best bid and ask and makes a toy decision (middle price up -> buy, down
 * -> sell, the same rule as book_demo), written to that lane's SIGNAL register.
 * Each lane stamps its own times (TIN when its book changed, TOUT when its
 * decision was written), so TOUT - TIN is that lane's latency.
 *
 * At the end, all three books, the counters and the number of ignored messages
 * are checked against the Python models (lanes_exp.h, model/lanes_check_ref.py).
 * Everything printed, the decision counts and latencies too, is predicted exactly
 * by the ISS, which models the lanes to the clock cycle.
 * Exit code = number of failed checks (LED3 on the board when 0).
 *
 * With one core polling three lanes, a lane may wait while the core looks at
 * the other two; Phase 1's next steps give each lane its own core.
 * Plain C89 style.
 * ============================================================================ */
#include <stdint.h>
#include "hal.h"
#include "libc.h"
#include "lanes_exp.h"

static int fails;
static const char lane_name[3] = { 'L', 'M', 'H' };

static void check(uint32_t lane, const char *what, uint32_t got, uint32_t want) {
    if (got != want) {
        fails++;
        printf("FAIL lane %c %s: got %u, want %u\n", lane_name[lane], what, got, want);
    }
}

int main(void) {
    uint32_t lane, st, bid, ask, mid2, tin, lat, v, i, cnt;
    uint32_t prev_mid2[3], changes[3], decisions[3], buys[3], sells[3];
    uint32_t lat_min[3], lat_max[3], lat_sum[3];

    printf("\nHFT lanes check: one core, three lanes, %u messages\n", LC_COUNT);
    for (lane = 0; lane < 3; lane++) {
        class_assign(lc_sym[lane], lane);
        lane_follow(lane, lc_sym[lane]);
        prev_mid2[lane] = 0; changes[lane] = 0; decisions[lane] = 0; buys[lane] = 0; sells[lane] = 0;
        lat_min[lane] = 0xFFFFFFFFu; lat_max[lane] = 0; lat_sum[lane] = 0;
    }
    feed_start(LC_COUNT);

    /* go round the lanes while the feed runs */
    while (!(feed_status() & FEED_ST_DONE)) {
        for (lane = 0; lane < 3; lane++) {
            st = lane_status(lane);                   /* reading it clears the "changed" bit */
            if (!(st & LANE_ST_CHANGED)) continue;
            changes[lane]++;
            tin = lane_tin(lane);
            bid = lane_bid(lane);
            ask = lane_ask(lane);
            if (bid == 0 || ask == 0) continue;
            mid2 = bid + ask;
            if (prev_mid2[lane] != 0 && mid2 != prev_mid2[lane]) {
                if (mid2 > prev_mid2[lane]) { lane_signal(lane, LANE_SIGNAL_BUY);  buys[lane]++; }
                else                        { lane_signal(lane, LANE_SIGNAL_SELL); sells[lane]++; }
                decisions[lane]++;
                lat = lane_tout(lane) - tin;
                if (lat < lat_min[lane]) lat_min[lane] = lat;
                if (lat > lat_max[lane]) lat_max[lane] = lat;
                lat_sum[lane] += lat;
            }
            prev_mid2[lane] = mid2;
        }
    }

    printf("feed done: %u bad checksums dropped, %u messages of other stocks ignored\n",
           feed_status() >> 16, class_ignored());
    check(0, "ignored", class_ignored(), EXP_IGNORED);
    check(0, "bad checksums", feed_status() >> 16, EXP_BAD_CHK);
    for (lane = 0; lane < 3; lane++) {
        printf("lane %c, stock %u: saw %u changes, %u decisions (%u buy, %u sell)",
               lane_name[lane], lc_sym[lane], changes[lane], decisions[lane], buys[lane], sells[lane]);
        if (decisions[lane])
            printf(", latency %u..%u, total %u cycles", lat_min[lane], lat_max[lane], lat_sum[lane]);
        printf("\n");
    }

    /* the three books at the end */
    for (lane = 0; lane < 3; lane++) {
        st = lane_status(lane);
        check(lane, "bid levels", (st >> 8) & 0xFFu, exp_bid_n[lane]);
        check(lane, "ask levels", (st >> 16) & 0xFFu, exp_ask_n[lane]);
        for (i = 0; i < LC_DEPTH; i++) {
            v = lane_level(lane, 0, i);
            check(lane, "bid price", v & 0xFFFFu, exp_bid_px[lane][i]);
            check(lane, "bid qty", v >> 16, exp_bid_qty[lane][i]);
            v = lane_level(lane, 1, i);
            check(lane, "ask price", v & 0xFFFFu, exp_ask_px[lane][i]);
            check(lane, "ask qty", v >> 16, exp_ask_qty[lane][i]);
        }
        check(lane, "last trade", lane_last(lane), exp_last[lane]);
        cnt = lane_counters(lane);
        check(lane, "overflow", cnt & 0xFFFFu, exp_overflow[lane]);
        check(lane, "missing", cnt >> 16, exp_missing[lane]);
        printf("book %c: %u bid / %u ask levels, best %u x %u / %u x %u, last trade %u\n",
               lane_name[lane], (st >> 8) & 0xFFu, (st >> 16) & 0xFFu,
               lane_bid(lane), lane_depth(lane) & 0xFFFFu, lane_ask(lane), lane_depth(lane) >> 16,
               lane_last(lane));
    }
    printf(fails ? "lanes check: FAILED\n" : "lanes check: PASS (3 books = Python model)\n");
    uart_flush();
    return fails;
}
