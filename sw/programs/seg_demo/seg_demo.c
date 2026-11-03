/* ============================================================================
 * seg_demo.c - C cycles vs hardware cycles on the board's 8-digit display
 *              (core L alone; cores M and H are off)
 *
 * The same work as p4_speed's part [1], done twice and timed with the cycle counter:
 *   HW  the feed unit plays the first 512 messages of the demo feed: each one is
 *       checked (checksum, reserved type), routed by the class table and applied to
 *       its lane's order book (L 16 levels, M 8, H 4), one message per clock
 *   C   core L does exactly the same in C on the same 512 messages (p4s_feed.h,
 *       the same code as p4_speed.c), and both results are compared level by level
 * Then core L writes the numbers to the display's 8 pages and finishes. The pages
 * stay; the switches pick the one shown (rtl/periph/seg7_pages.v):
 *
 *   SW2 SW1 SW0   page   shows
 *    0   0   0     0     C  31632     C cycles for the 512 messages
 *    0   0   1     1     H    529     hardware cycles
 *    0   1   x    2, 3   SP  59.8     speed-up (C / hardware)
 *    1   0   0     4     C.   61.8    per message: C
 *    1   0   1     5     H.    1.0    per message: hardware
 *    1   1   x    6, 7   SP  59.8     speed-up
 * If C and the hardware disagree, every page shows "FAIL" and the number of failed
 * checks. The same numbers go to the UART, so board_check compares them with the
 * model byte for byte.
 *
 * Timing: t = cycles() before, cycles() after; the cost of the timer itself
 * (an empty window, measured first) is subtracted.
 * Exit code = number of failed checks (0 = LED3 on the board).
 * Plain C89 style.
 * ============================================================================ */
#include <stdint.h>
#include "hal.h"
#include "libc.h"
#include "seg7.h"
#include "msg_format.h"
#include "p4s_feed.h"

#define QTY_MAX  0xFFFFu
#define CNT_MAX  0xFFFFu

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

/* the whole feed path in C: check, route, apply (p4_speed.c without the slope history) */
static void c_feed(uint32_t nmsg) {
    uint32_t m, hi, lo, chk, type, side, sym, price, qty, lane;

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
    }
}

/* x / y in tenths, rounded (59.8 -> 598) */
static uint32_t tenths(uint32_t x, uint32_t y) {
    return y ? (10u * x + y / 2u) / y : 0u;
}

static void put_tenths(uint32_t t) {
    printf("%u.%u", t / 10u, t % 10u);
}

int main(void) {
    uint32_t i, k, lane, side, t0, t1, ovh, hw_book, c_book, st, v, nlev, sp, c_msg, h_msg;

    printf("===== HFT on RISC-V: C cycles vs hardware cycles =====\n");
    printf("Nexys A7-100T, 50 MHz, core L (RV32IM), 1 clock = 20 ns\n");

    /* set up: stocks 3 / 6 / 9 to lanes L / M / H, everything else ignored,
       in hardware and in C */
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

    /* hardware: start the feed, wait until every message is in the books */
    t0 = cycles();
    feed_start(P4S_NMSG);
    while (!(feed_status() & FEED_ST_DONE)) { }
    t1 = cycles();
    hw_book = t1 - t0 - ovh;

    /* the same work in C */
    t0 = cycles();
    c_feed(P4S_NMSG);
    t1 = cycles();
    c_book = t1 - t0 - ovh;

    /* compare everything (after the timing) */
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

    sp = tenths(c_book, hw_book);
    c_msg = tenths(c_book, P4S_NMSG);
    h_msg = tenths(hw_book, P4S_NMSG);

    /* the display: 8 pages, the switches pick one */
    if (fails) {
        for (i = 0; i < SEG_PAGES; i++) seg7_label_num(i, "FAIL", (uint32_t)fails);
    } else {
        seg7_label_num(0u, "C", c_book);
        seg7_label_num(1u, "H", hw_book);
        seg7_label_tenths(2u, "SP", sp);
        seg7_label_tenths(3u, "SP", sp);
        seg7_label_tenths(4u, "C.", c_msg);
        seg7_label_tenths(5u, "H.", h_msg);
        seg7_label_tenths(6u, "SP", sp);
        seg7_label_tenths(7u, "SP", sp);
    }

    printf("\nORDER BOOKS: %u feed msgs -> 3 lane books\n", P4S_NMSG);
    printf("  check checksum + type, route by stock, update book\n");
    printf("  C   (core L, RV32IM):  %6u cycles  (%u.%u per msg)\n", c_book, c_msg / 10u, c_msg % 10u);
    printf("  HW  (feed + books):    %6u cycles  (%u.%u per msg)\n", hw_book, h_msg / 10u, h_msg % 10u);
    printf("  C books = HW books: %u levels, %u+%u dropped msgs\n", nlev, c_badchk, c_badtype);
    printf("  ==> SPEED-UP: ");
    put_tenths(sp);
    printf("x\n");
    printf("\n8-digit display (flip the switches):\n");
    printf("  SW0 down: C cycles      SW0 up: hardware cycles\n");
    printf("  SW1 up:   speed-up      SW2 up: per message\n");
    printf("timer cost (%u cycles) removed from every number\n", ovh);
    printf(fails ? "RESULT: FAIL (%d checks)\n" : "RESULT: PASS (C = HW, all values equal)\n", fails);
    uart_flush();
    return fails;
}
