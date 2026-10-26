/* ============================================================================
 * p4_speed2.c - mini demo: the same work done by our hardware and by C code on
 * core L, timed with the cycle counter (core L alone; cores M and H are off)
 *
 * This is p4_speed with a second market feed: the code below is the same as in
 * p4_speed.c; only p4s_feed.h differs (512 new messages: seed 7, other prices,
 * another add / cancel / trade mix, a few corrupted messages;
 * python model/p4_speed2_data.py).
 *
 *   [1] ORDER BOOKS. The hardware feed plays all 512 messages of that feed:
 *       every message is checked (checksum, reserved type), sent to its
 *       lane by the class table, and applied to that lane's order book (lane L
 *       16 levels, M 8, H 4), one message per clock. Then core L does exactly the
 *       same work in C on the same 512 messages (p4s_feed.h): the same checks, the
 *       same class table, three books with the same rules as the hardware
 *       (model/book_model.py). Both results are compared level by level, with the
 *       overflow / missing / last-trade counters and the dropped-message counts.
 *   [2] MOMENTUM SLOPE. Lane M's slope unit keeps the last 16 values of bid + ask
 *       and works out sum (2i - 15) x price[i] in 17 cycles, in parallel with the
 *       core. The C version keeps the same history and computes the same sum.
 *       Compared: the core's cycles to get the slope (C: compute it, hardware:
 *       one load of the IND register); both values must be equal.
 *
 * Timing: t = cycles() before, cycles() after; the cost of the timer itself
 * (an empty window, measured first) is subtracted from every window.
 * Exit code = number of failed checks (0 = LED3 on the board).
 * Plain C89 style.
 * ============================================================================ */
#include <stdint.h>
#include "hal.h"
#include "libc.h"
#include "msg_format.h"
#include "p4s_feed.h"

#define QTY_MAX  0xFFFFu
#define CNT_MAX  0xFFFFu
#define NHIST    16u

static const uint32_t stock[3] = { 3u, 6u, 9u };                 /* lane_demo2's stocks */
static const uint32_t depth[3] = { LANE_L_DEPTH, LANE_M_DEPTH, LANE_H_DEPTH };

/* ---- the software order book (same rules as rtl/orderbook, model/book_model.py) ---- */
typedef struct {
    uint32_t n;                       /* levels in use */
    uint32_t px[BOOK_MAX_DEPTH];      /* best first: bids highest, asks lowest */
    uint32_t qty[BOOK_MAX_DEPTH];
} side_t;

typedef struct {
    side_t   s[2];                    /* 0 bid, 1 ask */
    uint32_t depth, sym, overflow, missing, last;
} book_t;

static book_t   bk[3];
static uint32_t cls[32];              /* class table: lane 0..2, 3 = ignore */
static uint32_t c_badchk, c_badtype;  /* dropped messages */
static uint32_t hist[NHIST], nhist;   /* lane M: last 16 values of bid + ask (oldest first) */
static int fails;

static void check(const char *what, uint32_t got, uint32_t want) {
    if (got != want) {
        fails++;
        printf("FAIL %s: C %u, HW %u\n", what, got, want);
    }
}

static int better(uint32_t side, uint32_t a, uint32_t b) {
    return side == SIDE_BID ? (a > b) : (a < b);
}

static void book_apply(book_t *b, uint32_t type, uint32_t side, uint32_t price, uint32_t qty) {
    side_t *s = &b->s[side];
    uint32_t i, k;
    int32_t left;

    if (type == MSG_T_TRADE) b->last = price;
    for (i = 0; i < s->n; i++)                       /* is the price already a level? */
        if (s->px[i] == price) break;
    if (type == MSG_T_ADD) {
        if (i < s->n) {
            s->qty[i] += qty;
            if (s->qty[i] > QTY_MAX) s->qty[i] = QTY_MAX;
            return;
        }
        for (k = 0; k < s->n; k++)                   /* where it goes: after the better ones */
            if (!better(side, s->px[k], price)) break;
        if (k >= b->depth) {                         /* worse than a full side: dropped */
            if (b->overflow < CNT_MAX) b->overflow++;
            return;
        }
        if (s->n == b->depth) {                      /* full: the worst level falls out */
            if (b->overflow < CNT_MAX) b->overflow++;
            s->n--;
        }
        for (i = s->n; i > k; i--) {                 /* move the worse levels down */
            s->px[i] = s->px[i - 1];
            s->qty[i] = s->qty[i - 1];
        }
        s->px[k] = price;
        s->qty[k] = qty;
        s->n++;
        return;
    }
    /* cancel or trade: take quantity away at that price */
    if (i == s->n) {
        if (b->missing < CNT_MAX) b->missing++;
        return;
    }
    left = (int32_t)s->qty[i] - (int32_t)qty;
    if (left > 0) {
        s->qty[i] = (uint32_t)left;
        return;
    }
    for (k = i; k + 1u < s->n; k++) {                /* level removed: the worse ones move up */
        s->px[k] = s->px[k + 1u];
        s->qty[k] = s->qty[k + 1u];
    }
    s->n--;
}

/* the whole feed path in C: check, route, apply; lane M also feeds its price history */
static void c_feed(uint32_t nmsg) {
    uint32_t m, hi, lo, chk, type, side, sym, price, qty, lane, x;

    for (m = 0; m < nmsg; m++) {
        hi = feed_hi[m];
        lo = feed_lo[m];
        chk = (hi >> 24) ^ (hi >> 16) ^ (hi >> 8) ^ hi ^ (lo >> 24) ^ (lo >> 16) ^ (lo >> 8);
        if ((chk & 0xFFu) != (lo & 0xFFu)) { c_badchk++; continue; }
        type = hi >> 30;
        if (type == MSG_T_RSVD) { c_badtype++; continue; }
        sym = (hi >> 24) & 31u;
        lane = cls[sym];
        if (lane > 2u) continue;                      /* stock not traded */
        if (sym != bk[lane].sym) continue;            /* not the stock this lane's book follows */
        side = (hi >> 29) & 1u;
        price = lo >> 24 | ((hi & 0xFFu) << 8);
        qty = (lo >> 8) & 0xFFFFu;
        book_apply(&bk[lane], type, side, price, qty);
        if (lane == 1u && bk[1].s[0].n && bk[1].s[1].n) {   /* like the slope unit: both sides priced */
            x = bk[1].s[0].px[0] + bk[1].s[1].px[0];
            for (sym = 0; sym + 1u < NHIST; sym++) hist[sym] = hist[sym + 1u];
            hist[NHIST - 1u] = x;
            if (nhist < NHIST) nhist++;
        }
    }
}

/* the slope in C: sum of (2i - 15) x price[i], oldest first */
static int32_t c_slope(void) {
    int32_t s = 0;
    uint32_t i;
    for (i = 0; i < NHIST; i++) s += ((int32_t)(2u * i) - 15) * (int32_t)hist[i];
    return s;
}

/* x / y with 1 decimal */
static void put_div(uint32_t x, uint32_t y) {
    uint32_t t = y ? (10u * x + y / 2u) / y : 0u;
    printf("%u.%u", t / 10u, t % 10u);
}

/* the speed-up x / y, e.g. 59.8x */
static void put_ratio(uint32_t x, uint32_t y) {
    put_div(x, y);
    printf("x");
}

int main(void) {
    uint32_t i, k, lane, side, t0, t1, ovh, hw_book, c_book, hw_slope_cyc, c_slope_cyc, st, ind, v, nlev;
    volatile int32_t sink;
    int32_t cs, hs;

    printf("===== HFT on RISC-V: hardware vs C speed =====\n");
    printf("Nexys A7-100T, 50 MHz, core L (RV32IM), 1 clock = 20 ns\n");

    /* set up: the class table (stocks 3 / 6 / 9 to lanes L / M / H, everything else
       ignored) and the stock each lane's book follows, in hardware and in C */
    for (i = 0; i < 32u; i++) cls[i] = 3u;
    for (lane = 0; lane < 3u; lane++) {
        class_assign(stock[lane], lane);
        lane_follow(lane, stock[lane]);
        cls[stock[lane]] = lane;
        bk[lane].sym = stock[lane];
        bk[lane].depth = depth[lane];
    }

    t0 = cycles();                                    /* the timer's own cost */
    t1 = cycles();
    ovh = t1 - t0;

    /* [1a] hardware: start the feed, wait until every message is in the books */
    t0 = cycles();
    feed_start(P4S_NMSG);
    while (!(feed_status() & FEED_ST_DONE)) { }
    t1 = cycles();
    hw_book = t1 - t0 - ovh;

    /* [1b] the same work in C */
    t0 = cycles();
    c_feed(P4S_NMSG);
    t1 = cycles();
    c_book = t1 - t0 - ovh;

    /* [2] the slope: C computes it, hardware: one load */
    t0 = cycles();
    cs = c_slope();
    t1 = cycles();
    c_slope_cyc = t1 - t0 - ovh;
    sink = cs;
    t0 = cycles();
    ind = mom_ind();
    t1 = cycles();
    hw_slope_cyc = t1 - t0 - ovh;
    hs = mom_slope_of(ind);

    /* compare everything (after the timing, so the checks cost nothing above) */
    nlev = 0;
    for (lane = 0; lane < 3u; lane++) {
        st = lane_status(lane);
        check("bid levels", bk[lane].s[0].n, (st >> 8) & 0xFFu);
        check("ask levels", bk[lane].s[1].n, (st >> 16) & 0xFFu);
        for (side = 0; side < 2u; side++)
            for (k = 0; k < bk[lane].depth; k++) {
                v = lane_level(lane, side, k);
                if (k < bk[lane].s[side].n) {
                    check("level price", bk[lane].s[side].px[k], v & 0xFFFFu);
                    check("level qty", bk[lane].s[side].qty[k], v >> 16);
                } else {
                    check("empty level", 0u, v);
                }
                nlev++;
            }
        v = lane_counters(lane);
        check("overflow", bk[lane].overflow, v & 0xFFFFu);
        check("missing", bk[lane].missing, v >> 16);
        check("last trade", bk[lane].last, lane_last(lane));
    }
    v = feed_status();
    check("bad checksum", c_badchk, v >> 16);
    check("reserved type", c_badtype, (v >> 8) & 0xFFu);
    check("slope ready", (ind & MOM_VALID) && !(ind & MOM_BUSY) && nhist == NHIST, 1u);
    check("slope", (uint32_t)cs, (uint32_t)hs);

    printf("\n[1] ORDER BOOKS: %u feed msgs -> 3 lane books\n", P4S_NMSG);
    printf("    check checksum + type, route by stock, update\n");
    printf("    book (L 16 lvls, M 8, H 4): same msgs, same rules\n");
    printf("  HW  (feed + 3 book units):  %6u cycles\n", hw_book);
    printf("  C   (core L, RV32IM):       %6u cycles\n", c_book);
    printf("  per message: HW ");
    put_div(hw_book, P4S_NMSG);
    printf(" cyc, C ");
    put_div(c_book, P4S_NMSG);
    printf(" cyc\n");
    printf("  C books = HW books: %u levels, %u+%u dropped msgs\n", nlev, c_badchk, c_badtype);
    printf("  ==> ORDER BOOK SPEED-UP: ");
    put_ratio(c_book, hw_book);
    printf("\n");

    printf("\n[2] MOMENTUM SLOPE, last 16 prices of lane M\n");
    printf("    sum (2i-15) x price[i]: 16 multiply-adds\n");
    printf("  C   (core computes it):     %6u cycles\n", c_slope_cyc);
    printf("  HW  (core reads the unit):  %6u cycles\n", hw_slope_cyc);
    printf("    (the unit itself takes 17 cycles, in parallel)\n");
    printf("  slope: C %d, HW %d\n", cs, hs);
    printf("  ==> SLOPE SPEED-UP (core cycles): ");
    put_ratio(c_slope_cyc, hw_slope_cyc);
    printf("\n");

    printf("\ntimer cost (%u cycles) removed from every number\n", ovh);
    printf(fails ? "RESULT: FAIL (%d checks)\n" : "RESULT: PASS (C = HW, all values equal)\n", fails);
    uart_flush();
    (void)sink;
    return fails;
}
