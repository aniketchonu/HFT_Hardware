/* ============================================================================
 * lane_demo2.c - the three lanes in software and on the lane hardware (Step 23)
 *
 * The same program runs on all three cores; core_id() says which one it is. As in
 * lane_demo, stock 3 goes to lane L, 6 to lane M and 9 to lane H, and each core
 * trades its own lane. The demo feed is played twice:
 *
 *   round 1, software: each core works its strategy out in C (lane_demo's code):
 *     L mean reversion: a running average of 16 x (bid + ask), SELL well above it,
 *       BUY well below
 *     M momentum: the slope of the last 8 prices (8 multiplies)
 *     H wide spread: trade only when ask - bid is wide; after a jump, sit out 3
 *       book changes
 *     and keeps its own position limit (4)
 *   round 2, hardware (Steps 19-22): each core reads its lane's unit and decides
 *     L: the EMA unit's average (IND), same margin; k 5 instead of 3, because the
 *       unit sees every book change, not only the ones the core gets to
 *     M: the slope unit's 16-price slope (IND)
 *     H: the same spread rule; the jump detector (T 40, N 3) blocks orders after a
 *       jump in hardware
 *     and every lane's risk checks hold the position limit (4); lane H also takes
 *     only 1 at a time, inside a price band, with a rate limit (2 orders, one more
 *     every 200 cycles). Orders the hardware rejects are counted, with the reasons.
 *
 * Each round, each core prints what it saw and did, and how many cycles each
 * decision took from the book change (TOUT - TIN), and checks its book against
 * Python (lane2_exp.h). At the end core L prints both rounds side by side.
 * Exit code = number of failed checks of that core (0 on every core = LED3).
 * Everything printed is predicted to the cycle by model/multi_iss.py.
 *
 * Order of events in a round: cores M and H set up their lane and tell core L
 * "ready" (after round 1 the "done" message is also the "ready" for round 2); core
 * L sets up its lane, starts the feed and tells M and H "go"; everybody trades until
 * the feed is done, checks its book, prints; M and H put their numbers in the shared
 * RAM and tell L "done".
 * Plain C89 style.
 * ============================================================================ */
#include <stdint.h>
#include "hal.h"
#include "libc.h"
#include "lane2_exp.h"

#define POS_MAX   4             /* position limit, every lane (round 1 in C, round 2 in hardware) */
#define WARMUP    4u            /* book changes to see before the first decision */
#define L_MARGIN  48            /* lane L: |16 x mid2 - average16| to act on (round 1) */
#define M_SLOPE8  84            /* lane M: slope of 8 to act on (1 tick of mid2 per change) */
#define M_SLOPE16 680           /* lane M: slope of 16 to act on (the same: 680 = 1 tick per change) */
#define H_WIDE    6u            /* lane H: spread (ask - bid) to act on */
#define H_JUMP    40            /* lane H: change of mid2 that counts as a jump */
#define H_COOL    3u            /* lane H: book changes to sit out after a jump */
#define EMA_K2    5u            /* lane L, round 2: the EMA unit sees every book change (about 5 x
                                   as many as the core in round 1), so a slower average (k 5: about
                                   32 changes) covers about the same stretch of time as k 3 did */
#define H_BAND    40u           /* lane H, round 2: price band (ticks from the middle price) */
#define H_TOKENS  2u            /* lane H, round 2: orders at once ... */
#define H_PERIOD  200u          /* ... and one more every 200 cycles */

/* the shared RAM: core k's numbers of round r at words SH_BASE + 32k + 16(r - 1) */
#define SH_BASE   64u
enum { S_CHANGES, S_TAKEN, S_REJECTED, S_POS, S_LMIN, S_LMAX, S_LSUM, S_FAILS, S_COOLREJ, S_N };

static int fails;
static const char name[3] = { 'L', 'M', 'H' };
static const char *what[3] = { "mean reversion", "momentum", "wide spread + jumps" };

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

/* ---- round 1: the strategies in software (as in lane_demo) ---- */
static uint32_t seen;
static int32_t  ema16;
static int32_t  hist[8];
static uint32_t hpos;
static int32_t  prev;
static uint32_t cool;

static uint32_t soft_l(int32_t mid2) {
    int32_t dev;
    if (seen == 1u) ema16 = mid2 << 4;
    else            ema16 += shr((mid2 << 4) - ema16, 3);
    if (seen < WARMUP) return 0u;
    dev = (mid2 << 4) - ema16;
    if (dev >  L_MARGIN) return LANE_SIGNAL_SELL;
    if (dev < -L_MARGIN) return LANE_SIGNAL_BUY;
    return 0u;
}

static uint32_t soft_m(int32_t mid2) {
    int32_t slope;
    uint32_t i;
    if (seen == 1u) for (i = 0; i < 8u; i++) hist[i] = mid2;
    hist[hpos] = mid2;
    hpos = (hpos + 1u) & 7u;
    if (seen < WARMUP) return 0u;
    slope = 0;
    for (i = 0; i < 8u; i++)
        slope += (2 * (int32_t)i - 7) * hist[(hpos + i) & 7u];
    if (slope >  M_SLOPE8) return LANE_SIGNAL_BUY;
    if (slope < -M_SLOPE8) return LANE_SIGNAL_SELL;
    return 0u;
}

/* lane H, both rounds: the spread rule; in round 1 also the jump check and cool-down */
static uint32_t spread_h(int32_t mid2, uint32_t bid, uint32_t ask, uint32_t soft) {
    int32_t step;
    uint32_t d;
    if (seen == 1u) prev = mid2;
    step = mid2 - prev;
    prev = mid2;
    d = 0u;
    if (soft) {
        if (step > H_JUMP || step < -H_JUMP) { cool = H_COOL; return 0u; }
        if (cool) { cool--; return 0u; }
    }
    if (seen >= WARMUP && ask - bid >= H_WIDE) {
        if (step < 0) d = LANE_SIGNAL_BUY;
        if (step > 0) d = LANE_SIGNAL_SELL;
    }
    return d;
}

/* ---- round 2: the lane hardware decides the numbers, the core only compares ---- */
static uint32_t hard_l(int32_t mid2) {
    uint32_t ind;
    int32_t dev;
    ind = ema_ind();
    if (seen < WARMUP || !(ind & EMA_VALID)) return 0u;
    dev = (mid2 << 8) - (int32_t)(ind & 0x1FFFFFFu);        /* both x 256 */
    if (dev >  L_MARGIN * 16) return LANE_SIGNAL_SELL;
    if (dev < -L_MARGIN * 16) return LANE_SIGNAL_BUY;
    return 0u;
}

static uint32_t hard_m(void) {
    uint32_t ind;
    int32_t slope;
    ind = mom_ind();
    if (!(ind & MOM_VALID)) return 0u;
    slope = mom_slope_of(ind);
    if (slope >  M_SLOPE16) return LANE_SIGNAL_BUY;
    if (slope < -M_SLOPE16) return LANE_SIGNAL_SELL;
    return 0u;
}

/* this core's numbers of one round */
static uint32_t changes, taken, rejected, cool_rej, lat_min, lat_max, lat_sum;
static int32_t pos;

static void round_setup(uint32_t id, uint32_t r) {
    if (r == 1u) return;                                      /* round 1: every limit off (reset) */
    lane_risk_set(id, POS_MAX, id == LANE_H ? 1u : 0u, id == LANE_H ? H_BAND : 0u);
    if (id == LANE_L) ema_set_k(EMA_K2);
    if (id == LANE_H) { jump_set(H_JUMP, H_COOL); lane_rate_set(H_TOKENS, H_PERIOD); }
}

static void trade(uint32_t id, uint32_t r) {
    uint32_t st, bid, ask, tin, lat, d, rej0, rej1;
    int32_t mid2;
    changes = 0; taken = 0; rejected = 0; cool_rej = 0; pos = 0;
    lat_min = 0xFFFFFFFFu; lat_max = 0; lat_sum = 0;
    seen = 0; hpos = 0; cool = 0;
    rej0 = lane_rejects(id);                  /* only my own orders change it */
    while (!(feed_status() & FEED_ST_DONE)) {
        st = lane_status(id);                 /* reading it clears the "changed" bit */
        if (!(st & LANE_ST_CHANGED)) continue;
        changes++;
        tin = lane_tin(id);
        bid = lane_bid(id);
        ask = lane_ask(id);
        if (bid == 0 || ask == 0) continue;
        mid2 = (int32_t)(bid + ask);
        seen++;
        if (r == 1u) {
            if (id == LANE_L)      d = soft_l(mid2);
            else if (id == LANE_M) d = soft_m(mid2);
            else                   d = spread_h(mid2, bid, ask, 1u);
            if (d == LANE_SIGNAL_BUY && pos >= POS_MAX)   d = 0u;
            if (d == LANE_SIGNAL_SELL && pos <= -POS_MAX) d = 0u;
            if (d == 0u) continue;
            lane_signal(id, d);
            lat = lane_tout(id) - tin;
            if (d == LANE_SIGNAL_BUY) pos++; else pos--;
        } else {
            if (id == LANE_L)      d = hard_l(mid2);
            else if (id == LANE_M) d = hard_m();
            else                   d = spread_h(mid2, bid, ask, 0u);
            if (d == 0u) continue;
            lane_order(id, d, 1u, 0u);        /* 1 at the best price, through the risk checks */
            lat = lane_tout(id) - tin;        /* (TOUT is only new if the order was taken) */
            rej1 = lane_rejects(id);
            if (rej1 != rej0) {
                rej0 = rej1;
                rejected++;
                if (lane_rej_why(id) & REJ_COOL) cool_rej++;
                continue;
            }
        }
        taken++;
        if (lat < lat_min) lat_min = lat;
        if (lat > lat_max) lat_max = lat;
        lat_sum += lat;
    }
    if (r == 2u) pos = lane_pos(id);
}

static void check_book(uint32_t id) {
    uint32_t st, i, v, cnt;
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
}

static void report(uint32_t id, uint32_t r) {
    uint32_t k;
    printf("round %u (%s): saw %u book changes, %u decisions taken", r, r == 1u ? "software" : "hardware",
           changes, taken);
    if (r == 2u) printf(", %u rejected by the lane (%u in a cool-down)", rejected, cool_rej);
    printf(", position %d\n", pos);
    if (taken)
        printf("round %u: book change -> decision %u..%u cycles, total %u\n", r, lat_min, lat_max, lat_sum);
    k = SH_BASE + 32u * id + 16u * (r - 1u);
    SHARED(k + S_CHANGES) = changes;   SHARED(k + S_TAKEN) = taken;
    SHARED(k + S_REJECTED) = rejected; SHARED(k + S_POS) = (uint32_t)pos;
    SHARED(k + S_LMIN) = lat_min;      SHARED(k + S_LMAX) = lat_max;
    SHARED(k + S_LSUM) = lat_sum;      SHARED(k + S_FAILS) = (uint32_t)fails;
    SHARED(k + S_COOLREJ) = cool_rej;
}

/* core L at the end: both rounds of each lane side by side */
static void summary(void) {
    uint32_t i, r, k, t, s;
    printf("lane  round     changes  taken  rejected  cycles/decision (min..max, average)\n");
    for (i = 0; i < 3u; i++) {
        for (r = 1u; r <= 2u; r++) {
            k = SH_BASE + 32u * i + 16u * (r - 1u);
            t = SHARED(k + S_TAKEN);
            s = SHARED(k + S_LSUM);
            printf("  %c   %s  %7u  %5u  %8u", name[i], r == 1u ? "software" : "hardware",
                   SHARED(k + S_CHANGES), t, SHARED(k + S_REJECTED));
            if (t) printf("  %u..%u, %u", SHARED(k + S_LMIN), SHARED(k + S_LMAX), s / t);
            printf("\n");
        }
    }
    t = (uint32_t)fails;                                       /* mine, and M's and H's after round 2 */
    for (i = 1; i < 3u; i++) t += SHARED(SH_BASE + 32u * i + 16u + S_FAILS);
    printf(t ? "lane demo 2: FAILED (%u checks)\n" : "lane demo 2: PASS (6 books = Python model)\n", t);
}

int main(void) {
    uint32_t id, r, i;

    id = core_id();
    printf("core %c: lane %c, stock %u, %s\n", name[id], name[id], ld_sym[id], what[id]);
    lane_follow(id, ld_sym[id]);
    if (id == LANE_L) for (i = 0; i < 3u; i++) class_assign(ld_sym[i], i);
    else mb_send(LANE_L, 1u);                               /* ready for round 1 */

    for (r = 1u; r <= 2u; r++) {
        if (id == LANE_L) {
            mb_wait(LANE_M);                                /* M and H ready */
            mb_wait(LANE_H);
            round_setup(id, r);
            feed_start(LD_COUNT);                           /* also resets positions, rejects, tokens */
            mb_send(LANE_M, r);                             /* go */
            mb_send(LANE_H, r);
        } else {
            mb_wait(LANE_L);                                /* go */
        }
        trade(id, r);
        check_book(id);
        report(id, r);
        if (id != LANE_L) {
            if (r == 1u) round_setup(id, 2u);
            mb_send(LANE_L, 10u + r);                       /* done (and ready for the next round) */
        }
    }
    if (id == LANE_L) {
        check("ignored", class_ignored(), EXP_IGNORED);
        mb_wait(LANE_M);                                    /* M and H done with round 2 */
        mb_wait(LANE_H);
        summary();
    }
    printf(fails ? "core %c: FAILED\n" : "core %c: PASS\n", name[id]);
    uart_flush();
    return fails;
}
