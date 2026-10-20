/* ============================================================================
 * lane_demo.c - three cores, three lanes, three strategies (Step 16)
 *
 * The same program runs on all three cores; core_id() says which one it is.
 * The class table sends stock 3 to lane L, stock 6 to lane M and stock 9 to lane
 * H (ld_sym in lane_exp.h); every other stock is ignored. Each core follows the
 * book of its own lane and trades it with its own strategy, all at the same time:
 *
 *   core L, mean reversion: a running average (EMA, made with shifts) of the
 *           middle price; price well above it -> SELL, well below -> BUY
 *   core M, momentum: the slope of the last 8 middle prices (a sum of weights x
 *           prices, done with MUL); going up fast -> BUY, down fast -> SELL
 *   core H, wide spread: trade only when the spread (ask - bid) is wide: price
 *           just fell -> BUY, rose -> SELL; after a sudden jump, sit out a few
 *           book changes ("cool down")
 *
 * Every core keeps a position (BUY +1, SELL -1) and never goes past +-POS_MAX.
 * A decision goes to the lane's SIGNAL register; the lane stamps TOUT with its own
 * core's counter, so TOUT - TIN is that lane's "book changed -> decision" time.
 *
 * Order of events:
 *   1. cores M and H set their lane's stock and tell core L "ready" (mailbox)
 *   2. core L fills the class table, sets its own lane and, when both are ready,
 *      starts the feed (1024 messages)
 *   3. every core trades its lane until the feed is done
 *   4. every core checks its own book against Python (lane_exp.h) and prints
 *      its numbers; M and H put theirs in the shared RAM and tell L "done"
 *   5. core L prints the totals of all three lanes
 * Exit code = number of failed checks of that core (0 on every core = LED3).
 * Everything printed is predicted to the cycle by model/multi_iss.py.
 * Plain C89 style.
 * ============================================================================ */
#include <stdint.h>
#include "hal.h"
#include "libc.h"
#include "lane_exp.h"

#define POS_MAX   4             /* position limit, every lane */
#define WARMUP    4u            /* book changes to see before the first decision */
#define L_MARGIN  48            /* lane L: |16 x mid2 - average| to act on */
#define M_SLOPE   84            /* lane M: slope to act on (84 = 1 tick of mid2 per change) */
#define H_WIDE    6u            /* lane H: spread (ask - bid) to act on */
#define H_JUMP    40            /* lane H: change of mid2 that counts as a jump */
#define H_COOL    3u            /* lane H: book changes to sit out after a jump */

/* the shared RAM: core k's numbers at words SH_BASE + 16k */
#define SH_BASE   32u
enum { S_CHANGES, S_DECISIONS, S_BUYS, S_SELLS, S_POS, S_LMIN, S_LMAX, S_LSUM, S_FAILS, S_N };

static int fails;
static const char name[3] = { 'L', 'M', 'H' };
static const char *what[3] = { "mean reversion (EMA)", "momentum (slope of 8)", "wide spread, cool down after a jump" };

static void check(const char *what_, uint32_t got, uint32_t want) {
    if (got != want) {
        fails++;
        printf("FAIL %s: got %u, want %u\n", what_, got, want);
    }
}

/* v / 2^n, rounded toward zero, for negative v too (no signed shift) */
static int32_t shr(int32_t v, uint32_t n) {
    return v >= 0 ? (int32_t)((uint32_t)v >> n) : -(int32_t)((uint32_t)(-v) >> n);
}

/* ---- strategies: given 2 x middle price (and the book), return 0, BUY or SELL ---- */
static uint32_t seen;           /* book changes with both sides, so far */
static int32_t  ema16;          /* lane L: average of 16 x mid2 */
static int32_t  hist[8];        /* lane M: last 8 mid2, hist[hpos] is the oldest */
static uint32_t hpos;
static int32_t  prev;           /* lane H: mid2 of the change before */
static uint32_t cool, jumps;

static uint32_t decide_l(int32_t mid2) {
    int32_t dev;
    if (seen == 1u) ema16 = mid2 << 4;
    else            ema16 += shr((mid2 << 4) - ema16, 3);
    if (seen < WARMUP) return 0u;
    dev = (mid2 << 4) - ema16;
    if (dev >  L_MARGIN) return LANE_SIGNAL_SELL;
    if (dev < -L_MARGIN) return LANE_SIGNAL_BUY;
    return 0u;
}

static uint32_t decide_m(int32_t mid2) {
    int32_t slope;
    uint32_t i;
    if (seen == 1u) for (i = 0; i < 8u; i++) hist[i] = mid2;
    hist[hpos] = mid2;                       /* the oldest goes, the newest comes */
    hpos = (hpos + 1u) & 7u;
    if (seen < WARMUP) return 0u;
    slope = 0;
    for (i = 0; i < 8u; i++)                 /* weights -7, -5, ... 5, 7, oldest first */
        slope += (2 * (int32_t)i - 7) * hist[(hpos + i) & 7u];
    if (slope >  M_SLOPE) return LANE_SIGNAL_BUY;
    if (slope < -M_SLOPE) return LANE_SIGNAL_SELL;
    return 0u;
}

static uint32_t decide_h(int32_t mid2, uint32_t bid, uint32_t ask) {
    int32_t step;
    uint32_t d;
    if (seen == 1u) prev = mid2;
    step = mid2 - prev;
    prev = mid2;
    d = 0u;
    if (step > H_JUMP || step < -H_JUMP) { cool = H_COOL; jumps++; return 0u; }
    if (cool) { cool--; return 0u; }
    if (seen >= WARMUP && ask - bid >= H_WIDE) {
        if (step < 0) d = LANE_SIGNAL_BUY;
        if (step > 0) d = LANE_SIGNAL_SELL;
    }
    return d;
}

int main(void) {
    uint32_t id, sym, st, bid, ask, tin, lat, v, i, cnt, d, k;
    uint32_t changes, decisions, buys, sells, lat_min, lat_max, lat_sum;
    uint32_t t_dec, t_buy, t_sell, t_fail, t_lsum, t_lmin, t_lmax;
    int32_t pos, mid2;

    id = core_id();
    sym = ld_sym[id];
    printf("core %c: lane %c, stock %u, %s\n", name[id], name[id], sym, what[id]);

    /* 1, 2: set up, then start the feed when everybody is ready */
    lane_follow(id, sym);
    if (id == LANE_L) {
        for (i = 0; i < 3u; i++) class_assign(ld_sym[i], i);
        mb_wait(LANE_M);
        mb_wait(LANE_H);
        feed_start(LD_COUNT);
    } else {
        mb_send(LANE_L, 1u);                  /* "ready" */
    }

    /* 3. trade my lane while the feed runs */
    changes = 0; decisions = 0; buys = 0; sells = 0; pos = 0;
    lat_min = 0xFFFFFFFFu; lat_max = 0; lat_sum = 0;
    seen = 0; hpos = 0; cool = 0; jumps = 0;
    while (!(feed_status() & FEED_ST_DONE)) {
        st = lane_status(id);                 /* reading it clears the "changed" bit */
        if (!(st & LANE_ST_CHANGED)) continue;
        changes++;
        tin = lane_tin(id);
        bid = lane_bid(id);
        ask = lane_ask(id);
        if (bid == 0 || ask == 0) continue;   /* one side empty: no middle price */
        mid2 = (int32_t)(bid + ask);
        seen++;
        if (id == LANE_L)      d = decide_l(mid2);
        else if (id == LANE_M) d = decide_m(mid2);
        else                   d = decide_h(mid2, bid, ask);
        if (d == LANE_SIGNAL_BUY && pos >= POS_MAX)   d = 0u;   /* position limit */
        if (d == LANE_SIGNAL_SELL && pos <= -POS_MAX) d = 0u;
        if (d == 0u) continue;
        lane_signal(id, d);
        lat = lane_tout(id) - tin;            /* book change -> decision written */
        if (d == LANE_SIGNAL_BUY) { buys++; pos++; } else { sells++; pos--; }
        decisions++;
        if (lat < lat_min) lat_min = lat;
        if (lat > lat_max) lat_max = lat;
        lat_sum += lat;
    }

    /* 4. my numbers and my book */
    printf("saw %u book changes, made %u decisions (%u buy, %u sell), position %d\n",
           changes, decisions, buys, sells, pos);
    if (id == LANE_H) printf("jumps seen: %u\n", jumps);
    if (decisions)
        printf("book change -> decision: min %u, max %u, total %u cycles\n", lat_min, lat_max, lat_sum);
    st = lane_status(id);
    check("bid levels", (st >> 8) & 0xFFu, exp_bid_n[id]);
    check("ask levels", (st >> 16) & 0xFFu, exp_ask_n[id]);
    for (i = 0; i < LD_DEPTH; i++) {
        v = lane_level(id, 0, i);
        check("bid price", v & 0xFFFFu, exp_bid_px[id][i]);
        check("bid qty", v >> 16, exp_bid_qty[id][i]);
        v = lane_level(id, 1, i);
        check("ask price", v & 0xFFFFu, exp_ask_px[id][i]);
        check("ask qty", v >> 16, exp_ask_qty[id][i]);
    }
    check("last trade", lane_last(id), exp_last[id]);
    cnt = lane_counters(id);
    check("overflow", cnt & 0xFFFFu, exp_overflow[id]);
    check("missing", cnt >> 16, exp_missing[id]);
    printf("book: %u bid / %u ask levels, best %u x %u / %u x %u, last trade %u\n",
           (st >> 8) & 0xFFu, (st >> 16) & 0xFFu,
           lane_bid(id), lane_depth(id) & 0xFFFFu, lane_ask(id), lane_depth(id) >> 16, lane_last(id));

    k = SH_BASE + 16u * id;
    SHARED(k + S_CHANGES) = changes;   SHARED(k + S_DECISIONS) = decisions;
    SHARED(k + S_BUYS) = buys;         SHARED(k + S_SELLS) = sells;
    SHARED(k + S_POS) = (uint32_t)pos;
    SHARED(k + S_LMIN) = lat_min;      SHARED(k + S_LMAX) = lat_max;
    SHARED(k + S_LSUM) = lat_sum;      SHARED(k + S_FAILS) = (uint32_t)fails;

    /* 5. core L: the totals of all three lanes */
    if (id == LANE_L) {
        check("ignored", class_ignored(), EXP_IGNORED);
        check("bad checksums", feed_status() >> 16, EXP_BAD_CHK);
        mb_wait(LANE_M);
        mb_wait(LANE_H);
        t_dec = 0; t_buy = 0; t_sell = 0; t_fail = 0; t_lsum = 0; t_lmin = 0xFFFFFFFFu; t_lmax = 0;
        for (i = 0; i < 3u; i++) {
            k = SH_BASE + 16u * i;
            t_dec += SHARED(k + S_DECISIONS);
            t_buy += SHARED(k + S_BUYS);
            t_sell += SHARED(k + S_SELLS);
            t_fail += SHARED(k + S_FAILS);
            t_lsum += SHARED(k + S_LSUM);
            if (SHARED(k + S_DECISIONS)) {
                if (SHARED(k + S_LMIN) < t_lmin) t_lmin = SHARED(k + S_LMIN);
                if (SHARED(k + S_LMAX) > t_lmax) t_lmax = SHARED(k + S_LMAX);
            }
        }
        printf("feed done: %u messages, %u of other stocks ignored, %u bad checksums dropped\n",
               LD_COUNT, class_ignored(), feed_status() >> 16);
        printf("all lanes: %u decisions (%u buy, %u sell); positions L %d, M %d, H %d\n",
               t_dec, t_buy, t_sell, (int32_t)SHARED(SH_BASE + S_POS),
               (int32_t)SHARED(SH_BASE + 16u + S_POS), (int32_t)SHARED(SH_BASE + 32u + S_POS));
        if (t_dec)
            printf("all lanes: book change -> decision %u..%u cycles, total %u\n", t_lmin, t_lmax, t_lsum);
        t_fail = t_fail - (uint32_t)SHARED(SH_BASE + S_FAILS) + (uint32_t)fails;   /* mine, now */
        printf(t_fail ? "lane demo: FAILED (%u checks)\n" : "lane demo: PASS (3 books = Python model)\n", t_fail);
    } else {
        mb_send(LANE_L, 2u);                  /* "done" */
    }
    printf(fails ? "core %c: FAILED\n" : "core %c: PASS\n", name[id]);
    uart_flush();
    return fails;
}
