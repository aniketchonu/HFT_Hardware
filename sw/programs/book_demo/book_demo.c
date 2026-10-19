/* ============================================================================
 * book_demo.c - the core trading one stock (Step 10)
 *
 * The whole Phase 0 path on one chip:
 *   feed memory -> parser -> order book (hardware)  -> this program (core)
 *
 * 1. Send one stock (DEMO_SYM) to lane L (class table, Step 13), follow it, and
 *    start the feed: 1024 market messages, played by the hardware at one message
 *    per clock cycle.
 * 2. While the feed runs, react to the book: every time the book has changed
 *    (lane STATUS bit0), read best bid and best ask, and decide: the middle price
 *    went up -> BUY, down -> SELL (a toy strategy, just to have a decision). The
 *    decision is written to the lane's SIGNAL register; the hardware stamps the
 *    time (TOUT), and TOUT - TIN is the time from "book changed" to "decision",
 *    in clock cycles.
 * 3. When the feed is done, read the whole book back and compare it with the
 *    answer worked out in Python (book_exp.h, model/book_demo_ref.py).
 * Exit code = number of failed checks (LED3 on the board when 0).
 *
 * Everything this program prints, including the number of decisions and the
 * latencies, is predicted exactly by the Python model (the ISS models the feed and
 * the book to the clock cycle), and scripts/board_check.py compares it byte for
 * byte with what the board prints.
 * Plain C89 style.
 * ============================================================================ */
#include <stdint.h>
#include "hal.h"
#include "libc.h"
#include "book_exp.h"

static int fails;

static void check(const char *what, uint32_t got, uint32_t want) {
    if (got != want) {
        fails++;
        printf("FAIL %s: got %u, want %u\n", what, got, want);
    }
}

int main(void) {
    uint32_t st, bid, ask, mid2, prev_mid2, tin, lat, lat_min, lat_max, lat_sum, v, i, cnt;
    uint32_t decisions, buys, sells, changes;

    printf("\nHFT book demo: stock %u, %u messages from the feed memory\n", DEMO_SYM, DEMO_COUNT);
    class_assign(DEMO_SYM, LANE_L);              /* our stock goes to lane L (the rest: ignored) */
    book_follow(DEMO_SYM);
    feed_start(DEMO_COUNT);

    /* react while the feed runs */
    prev_mid2 = 0; decisions = 0; buys = 0; sells = 0; changes = 0;
    lat_min = 0xFFFFFFFFu; lat_max = 0; lat_sum = 0;
    while (!(feed_status() & FEED_ST_DONE)) {
        st = book_status();                       /* reading it clears the "changed" bit */
        if (!(st & LANE_ST_CHANGED)) continue;
        changes++;
        tin = cycles_tin();                       /* when the book changed */
        bid = book_bid();
        ask = book_ask();
        if (bid == 0 || ask == 0) continue;       /* one side empty: no middle price */
        mid2 = bid + ask;                         /* 2 x middle price, no division needed */
        if (prev_mid2 != 0 && mid2 != prev_mid2) {
            if (mid2 > prev_mid2) { book_signal(LANE_SIGNAL_BUY);  buys++; }
            else                  { book_signal(LANE_SIGNAL_SELL); sells++; }
            decisions++;
            lat = cycles_tout() - tin;            /* book change -> decision written */
            if (lat < lat_min) lat_min = lat;
            if (lat > lat_max) lat_max = lat;
            lat_sum += lat;
        }
        prev_mid2 = mid2;
    }

    printf("feed done: %u bad checksums dropped, %u reserved dropped\n",
           feed_status() >> 16, (feed_status() >> 8) & 0xFFu);
    printf("while it ran: saw %u book changes, made %u decisions (%u buy, %u sell)\n",
           changes, decisions, buys, sells);
    if (decisions)
        printf("book change -> decision: min %u, max %u, total %u cycles\n", lat_min, lat_max, lat_sum);

    /* the book at the end */
    st = book_status();
    printf("book of stock %u: %u bid levels, %u ask levels\n", DEMO_SYM, (st >> 8) & 0xFFu, (st >> 16) & 0xFFu);
    check("bid levels", (st >> 8) & 0xFFu, EXP_BID_N);
    check("ask levels", (st >> 16) & 0xFFu, EXP_ASK_N);
    printf("  level       bid           ask\n");
    for (i = 0; i < BOOK_DEPTH; i++) {
        v = book_level(0, i);
        check("bid price", v & 0xFFFFu, exp_bid_px[i]);
        check("bid qty", v >> 16, exp_bid_qty[i]);
        printf("  %5u  %5u x %-5u", i, v & 0xFFFFu, v >> 16);
        v = book_level(1, i);
        check("ask price", v & 0xFFFFu, exp_ask_px[i]);
        check("ask qty", v >> 16, exp_ask_qty[i]);
        printf("  %5u x %-5u\n", v & 0xFFFFu, v >> 16);
    }
    check("best bid", book_bid(), exp_bid_px[0]);
    check("best ask", book_ask(), exp_ask_px[0]);
    check("depth", book_depth(), ((uint32_t)exp_ask_qty[0] << 16) | exp_bid_qty[0]);
    v = book_last();
    check("last trade", v, EXP_LAST);
    cnt = book_counters();
    check("overflow", cnt & 0xFFFFu, EXP_OVERFLOW);
    check("missing", cnt >> 16, EXP_MISSING);
    check("bad checksums", feed_status() >> 16, EXP_BAD_CHK);
    printf("last trade %u, full-book drops %u, cancels of missing prices %u\n", v, cnt & 0xFFFFu, cnt >> 16);
    printf(fails ? "book demo: FAILED\n" : "book demo: PASS (book = Python model)\n");
    uart_flush();
    return fails;
}
