/* ============================================================================
 * p4_demo.c - Phase 4 mini demo (docs/PHASE4_MINI_DEMO_SPEC.md)
 *
 * The same program runs on all three cores; core_id() says which one it is.
 * It is lane_demo2 (Step 23) with three additions for a live demo on a terminal:
 *
 *   1. every decision of both trading rounds is logged while the round runs
 *      (book change number, cycles since the round's first change, bid, ask,
 *      BUY / SELL, accepted or rejected by the lane's risk checks and why,
 *      position, cycles from book change to decision) and printed straight after
 *      the round (the 1024-message feed takes about 1,000 cycles; one UART
 *      character takes 4,340, so printing during the round would change it);
 *   2. a fixed decision kernel per core, over the real best bid / ask sequence
 *      of its lane's stock in the demo feed (p4_data.h), once in plain C and once
 *      with the core's own instructions (L ema.*, M mac.*; H has none). Before
 *      anything runs the core prints the predicted cycles of each timed window:
 *      the instruction counts of this exact binary (p4_pred.h, from
 *      model/p4_demo_ref.py) put into the timing formula, worked out here. Then
 *      it times the window with the cycle counter and compares, exactly;
 *   3. core L prints both comparison tables and one final PASS / FAIL line.
 *
 * Timed window = from the first cycles() load to the second one: the kernel call,
 * its loop and its return; no UART, no setup. A counter difference has no
 * pipeline fill (the +3 of the formula is from reset to exit only).
 *
 * The live rounds are lane_demo2's code; their numbers (book changes seen, cycles
 * from book change to decision) are measured, and are checked against the
 * three-core model by the simulations and by scripts/board_check.py.
 * The books both rounds must end with are lane_demo2's (its lane2_exp.h, read only).
 *
 * Exit code = number of failed checks of that core (0 on every core = LED3).
 * Plain C89 style.
 * ============================================================================ */
#include <stdint.h>
#include "hal.h"
#include "libc.h"
#include "custom.h"
#include "../lane_demo2/lane2_exp.h"    /* the books both rounds must end with (lane_demo2's, unchanged) */
#include "p4_data.h"                    /* kernel inputs + Python's decisions (model/p4_demo_ref.py) */
#include "p4_pred.h"                    /* instruction counts of the timed windows (model/p4_demo_ref.py) */

#define POS_MAX   4             /* position limit, every lane (round 1 in C, round 2 in hardware) */
#define WARMUP    4u            /* book changes to see before the first decision */
#define L_MARGIN  48            /* lane L: |16 x mid2 - average16| to act on (round 1) */
#define M_SLOPE8  84            /* lane M: slope of 8 to act on (round 1) */
#define M_SLOPE16 680           /* lane M: slope of 16 to act on (round 2 and the kernel) */
#define H_WIDE    6u            /* lane H: spread (ask - bid) to act on */
#define H_JUMP    40            /* lane H: change of mid2 that counts as a jump */
#define H_COOL    3u            /* lane H: book changes to sit out after a jump */
#define EMA_K2    5u            /* lane L, round 2: EMA unit k (see lane_demo2.c) */
#define H_BAND    40u           /* lane H, round 2: price band */
#define H_TOKENS  2u            /* lane H, round 2: orders at once ... */
#define H_PERIOD  200u          /* ... and one more every 200 cycles */
#define K_EMA     EMA_K2        /* kernel L: EMA k 5, the EMA unit's k in round 2: like the unit, the
                                   kernel sees every update of the stock (k 3 gives no decision at
                                   all on this feed, which would make the comparison empty) */
#define K_MARGIN  (L_MARGIN * 16)   /* kernel L: margin in units of mid2 x 256 */
#define K_WARM    (WARMUP - 1u) /* kernel: first index that may decide (the 4th change) */

/* the shared RAM: core k's numbers of round r at words SH_BASE + 32k + 16(r - 1) (as lane_demo2),
   its kernel numbers at SH_K + 8k */
#define SH_BASE   64u
#define SH_K      160u
enum { S_CHANGES, S_TAKEN, S_REJECTED, S_POS, S_LMIN, S_LMAX, S_LSUM, S_FAILS, S_COOLREJ, S_N };
enum { K_CCYC, K_HCYC, K_PRED, K_EQ, K_FAILS, K_CPRED, K_HPRED };
/* p4_pred.h, per window: */
enum { P_INS, P_BR, P_RD, P_DIV, P_DCOST, P_WAIT, P_CYC };

static int fails;
static const char name[3] = { 'L', 'M', 'H' };
static const char *what[3] = { "mean reversion (ema.* instr)", "momentum (mac.* instr, radix-4)",
                               "wide spread + jumps (plain)" };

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

/* ---- round 1: the strategies in software (lane_demo2.c's code, unchanged) ---- */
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

/* ---- the event log: one entry per decision, stored while the round runs ---- */
#define EV_MAX 16u
struct ev { uint32_t n, t, bid, ask, d, ok, why, lat; int32_t pos; };
static struct ev evlog[EV_MAX];
static uint32_t n_ev;                   /* decisions in this round (may be more than EV_MAX) */
static uint32_t tin0;                   /* TIN of the round's first book change */

static void log_ev(uint32_t tin, uint32_t bid, uint32_t ask, uint32_t d, uint32_t ok, uint32_t why,
                   uint32_t lat) {
    struct ev *e;
    if (n_ev < EV_MAX) {
        e = &evlog[n_ev];
        e->n = changes; e->t = tin - tin0; e->bid = bid; e->ask = ask; e->d = d;
        e->ok = ok; e->why = why; e->lat = lat; e->pos = pos;
    }
    n_ev++;
}

/* lane_demo2's trading loop; added: tin0, the log_ev() calls (after a decision,
   never while waiting for a book change) and the position counted in round 2 too */
static void trade(uint32_t id, uint32_t r) {
    uint32_t st, bid, ask, tin, lat, d, rej0, rej1, why;
    int32_t mid2;
    changes = 0; taken = 0; rejected = 0; cool_rej = 0; pos = 0; n_ev = 0; tin0 = 0;
    lat_min = 0xFFFFFFFFu; lat_max = 0; lat_sum = 0;
    seen = 0; hpos = 0; cool = 0;
    rej0 = lane_rejects(id);                  /* only my own orders change it */
    while (!(feed_status() & FEED_ST_DONE)) {
        st = lane_status(id);                 /* reading it clears the "changed" bit */
        if (!(st & LANE_ST_CHANGED)) continue;
        changes++;
        tin = lane_tin(id);
        if (changes == 1u) tin0 = tin;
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
                why = lane_rej_why(id);
                if (why & REJ_COOL) cool_rej++;
                log_ev(tin, bid, ask, d, 0u, why, 0u);
                continue;
            }
        }
        if (d == LANE_SIGNAL_BUY) pos++; else pos--;
        log_ev(tin, bid, ask, d, 1u, 0u, lat);
        taken++;
        if (lat < lat_min) lat_min = lat;
        if (lat > lat_max) lat_max = lat;
        lat_sum += lat;
    }
    if (r == 2u) check("position: core count vs lane", (uint32_t)lane_pos(id), (uint32_t)pos);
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

static const char *side_name(uint32_t d) { return d == LANE_SIGNAL_BUY ? "BUY " : "SELL"; }

/* the first rule the lane's risk check says the order broke */
static const char *why_name(uint32_t w) {
    if (w & REJ_COOL) return "jump cool-down";
    if (w & REJ_KILL) return "kill switch";
    if (w & REJ_POS)  return "position limit";
    if (w & REJ_SIZE) return "order size";
    if (w & REJ_BAND) return "price band";
    if (w & REJ_RATE) return "rate limit";
    return "?";
}

/* after the round: the events, then this core's numbers (also into the shared RAM) */
static void report(uint32_t id, uint32_t r) {
    uint32_t i, k;
    struct ev *e;
    printf("R%u events (logged live): #change +cycles bid/ask\n", r);
    for (i = 0; i < n_ev && i < EV_MAX; i++) {
        e = &evlog[i];
        if (e->ok)
            printf("R%u #%u +%u %u/%u %s -> ACCEPT pos %d lat %u\n", r, e->n, e->t, e->bid, e->ask,
                   side_name(e->d), e->pos, e->lat);
        else
            printf("R%u #%u +%u %u/%u %s -> REJECT %s\n", r, e->n, e->t, e->bid, e->ask,
                   side_name(e->d), why_name(e->why));
    }
    if (n_ev > EV_MAX) printf("R%u (%u more events not shown)\n", r, n_ev - EV_MAX);
    printf("R%u done: %u changes, %u taken, %u rejected, pos %d\n", r, changes, taken, rejected, pos);
    if (taken)
        printf("R%u measured latency %u..%u, avg %u cycles\n", r, lat_min, lat_max, lat_sum / taken);
    k = SH_BASE + 32u * id + 16u * (r - 1u);
    SHARED(k + S_CHANGES) = changes;   SHARED(k + S_TAKEN) = taken;
    SHARED(k + S_REJECTED) = rejected; SHARED(k + S_POS) = (uint32_t)pos;
    SHARED(k + S_LMIN) = lat_min;      SHARED(k + S_LMAX) = lat_max;
    SHARED(k + S_LSUM) = lat_sum;      SHARED(k + S_FAILS) = (uint32_t)fails;
    SHARED(k + S_COOLREJ) = cool_rej;
}



/* ==== the decision kernel (spec section 4) ====
 * Input: the best bid / ask after every update of the lane's stock in the demo feed
 * (p4_data.h, from the Python lanes model). Setup (untimed) makes mid2 = bid + ask
 * and the spread. Every kernel has the same signature and is called through the
 * same noinline run_kernel(), so the timed window around the C version and the
 * hardware version is the same code; only the kernel differs. No kernel touches
 * MMIO or the shared RAM, so nothing in the window waits.
 * C and hardware versions do the same arithmetic (ema.upd: avg + ((x - avg) >> k),
 * arithmetic shift; mac: low 32 bits of the sum of products). */
#define NOINL   __attribute__((noinline, noclone))
#define BARRIER() __asm__ __volatile__("" ::: "memory")
typedef void (*kfn)(const uint32_t *m, const uint32_t *sp, uint32_t n, uint8_t *out);

static uint32_t km[K_NMAX];             /* mid2 = bid + ask */
static uint32_t ksp[K_NMAX];            /* ask - bid */
static uint8_t  dec_c[K_NMAX], dec_h[K_NMAX];

/* L: mean reversion on an EMA (k 3) of mid2 x 256 */
static NOINL void kl_c(const uint32_t *m, const uint32_t *sp, uint32_t n, uint8_t *out) {
    uint32_t i, x, avg, d;
    int32_t dev;
    (void)sp;
    avg = m[0] << 8;
    out[0] = 0u;
    for (i = 1u; i < n; i++) {
        x = m[i] << 8;
        avg = avg + (uint32_t)((int32_t)(x - avg) >> K_EMA);
        dev = (int32_t)(x - avg);
        d = 0u;
        if (i >= K_WARM) {
            if (dev > K_MARGIN) d = LANE_SIGNAL_SELL;
            else if (dev < -K_MARGIN) d = LANE_SIGNAL_BUY;
        }
        out[i] = (uint8_t)d;
    }
}
static NOINL void kl_h(const uint32_t *m, const uint32_t *sp, uint32_t n, uint8_t *out) {
    uint32_t i, x, avg, d;
    int32_t dev;
    (void)sp;
    ema_upd(m[0] << 8, 0u);                                 /* first sample: avg = x */
    out[0] = 0u;
    for (i = 1u; i < n; i++) {
        x = m[i] << 8;
        avg = ema_upd(x, K_EMA);
        dev = (int32_t)(x - avg);
        d = 0u;
        if (i >= K_WARM) {
            if (dev > K_MARGIN) d = LANE_SIGNAL_SELL;
            else if (dev < -K_MARGIN) d = LANE_SIGNAL_BUY;
        }
        out[i] = (uint8_t)d;
    }
}

/* M: momentum, slope = sum of (2j - 15) x mid2 over the last 16 updates */
static NOINL void km_c(const uint32_t *m, const uint32_t *sp, uint32_t n, uint8_t *out) {
    uint32_t i, j, d;
    int32_t s;
    (void)sp;
    for (i = 0; i < n; i++) {
        d = 0u;
        if (i >= 15u) {
            s = 0;
            for (j = 0; j < 16u; j++) s += (int32_t)(2u * j - 15u) * (int32_t)m[i - 15u + j];
            if (s > M_SLOPE16) d = LANE_SIGNAL_BUY;
            else if (s < -M_SLOPE16) d = LANE_SIGNAL_SELL;
        }
        out[i] = (uint8_t)d;
    }
}
static NOINL void km_h(const uint32_t *m, const uint32_t *sp, uint32_t n, uint8_t *out) {
    uint32_t i, j, d;
    int32_t s;
    (void)sp;
    for (i = 0; i < n; i++) {
        d = 0u;
        if (i >= 15u) {
            mac_clr();
            for (j = 0; j < 16u; j++) mac(2u * j - 15u, m[i - 15u + j]);
            s = (int32_t)mac_rd();
            if (s > M_SLOPE16) d = LANE_SIGNAL_BUY;
            else if (s < -M_SLOPE16) d = LANE_SIGNAL_SELL;
        }
        out[i] = (uint8_t)d;
    }
}

/* H: wide spread, sit out H_COOL updates after a jump (core H has no custom instructions) */
static NOINL void kh_c(const uint32_t *m, const uint32_t *sp, uint32_t n, uint8_t *out) {
    uint32_t i, cl, d;
    int32_t step, pv;
    pv = (int32_t)m[0];
    cl = 0u;
    for (i = 0; i < n; i++) {
        step = (int32_t)m[i] - pv;
        pv = (int32_t)m[i];
        d = 0u;
        if (step > H_JUMP || step < -H_JUMP) cl = H_COOL;
        else if (cl) cl--;
        else if (i >= K_WARM && sp[i] >= H_WIDE) {
            if (step < 0) d = LANE_SIGNAL_BUY;
            else if (step > 0) d = LANE_SIGNAL_SELL;
        }
        out[i] = (uint8_t)d;
    }
}

/* the timed window: first cycles() load .. second cycles() load (the two reads in
   p4_pred.h's windows; model/p4_demo_ref.py counts exactly these instructions) */
static NOINL uint32_t run_kernel(kfn f, uint32_t n, uint8_t *out) {
    uint32_t t0, t1;
    BARRIER();
    t0 = cycles();
    BARRIER();
    f(km, ksp, n, out);
    BARRIER();
    t1 = cycles();
    BARRIER();
    return t1 - t0;
}

/* the prediction of window w of this core: the timing formula on p4_pred.h's counts */
static uint32_t pred_cyc(uint32_t id, uint32_t w) {
    return p4_pred[id][w][P_INS] + 2u * p4_pred[id][w][P_BR] + p4_pred[id][w][P_RD]
         + p4_dcost[id] * p4_pred[id][w][P_DIV] + p4_pred[id][w][P_WAIT];
}

static const char *hw_name[3] = { "ema", "mac", "-" };

static void print_pred(uint32_t id, uint32_t w) {
    printf(" %s: ins %u br %u rd %u div %u wait %u -> %u cyc\n", w ? hw_name[id] : "C  ",
           p4_pred[id][w][P_INS], p4_pred[id][w][P_BR], p4_pred[id][w][P_RD], p4_pred[id][w][P_DIV],
           p4_pred[id][w][P_WAIT], pred_cyc(id, w));
}

static void predict(uint32_t id) {
    uint32_t i, n;
    n = k_n[id];
    for (i = 0; i < n; i++) {                                 /* setup, not timed */
        km[i] = (uint32_t)k_bid[id][i] + k_ask[id][i];
        ksp[i] = (uint32_t)k_ask[id][i] - k_bid[id][i];
    }
    printf("PREDICTION kernel: %u updates of stock %u (feed)\n", n, ld_sym[id]);
    printf(" cyc = ins + 2*br + rd + %u*div + wait\n", p4_dcost[id]);
    print_pred(id, 0u);
    if (id != LANE_H) print_pred(id, 1u);
}

/* decisions -> count of buys / sells and an order-sensitive hash (h = 31 h + d) */
static uint32_t dec_hash(const uint8_t *d, uint32_t n, uint32_t *nb, uint32_t *ns) {
    uint32_t i, h = 0u;
    *nb = 0u; *ns = 0u;
    for (i = 0; i < n; i++) {
        h = h * 31u + d[i];
        if (d[i] == LANE_SIGNAL_BUY) (*nb)++;
        if (d[i] == LANE_SIGNAL_SELL) (*ns)++;
    }
    return h;
}


static void print_ratio(uint32_t a, uint32_t b) {        /* a / b with 2 decimals (after timing) */
    uint32_t q = (a * 100u + b / 2u) / b;
    printf("%u.%02u", q / 100u, q % 100u);
}

/* run the kernel(s), timed; nothing is printed here (printing waits for this core's turn) */
static const kfn kc[3] = { kl_c, km_c, kh_c };
static const kfn kh[3] = { kl_h, km_h, 0 };
static uint32_t tc, th;                                        /* measured cycles, C and HW */
static void kernel_run(uint32_t id) {
    tc = run_kernel(kc[id], k_n[id], dec_c);
    th = 0u;
    if (kh[id]) th = run_kernel(kh[id], k_n[id], dec_h);
}

/* compare with the prediction and with Python (p4_data.h), print, share with core L */
static void kernel(uint32_t id) {
    uint32_t n, h, nb, ns, pc, ph, ok_p, ok_e;
    n = k_n[id];
    ph = 0u;
    printf("KERNEL (ran after round 2, timed; results now)\n");

    pc = pred_cyc(id, 0u);
    ok_p = tc == pc;
    printf("KERNEL C  : measured %u cyc, predicted %u -> %s\n", tc, pc, ok_p ? "PASS" : "FAIL");
    check("kernel C cycles = prediction", tc, pc);
    if (kh[id]) {
        ph = pred_cyc(id, 1u);
        printf("KERNEL %s: measured %u cyc, predicted %u -> %s\n", hw_name[id], th, ph,
               th == ph ? "PASS" : "FAIL");
        check("kernel HW cycles = prediction", th, ph);
        ok_p = ok_p && th == ph;
    }
    h = dec_hash(dec_c, n, &nb, &ns);
    ok_e = h == k_hash[id] && nb == k_buys[id] && ns == k_sells[id];
    check("kernel C decisions = Python", h, k_hash[id]);
    if (kh[id]) {
        ok_e = ok_e && memcmp(dec_c, dec_h, n) == 0;
        check("kernel HW decisions = C", (uint32_t)memcmp(dec_c, dec_h, n), 0u);
        printf("decisions C = %s = Python: BUY %u SELL %u hold %u -> %s\n", hw_name[id], nb, ns,
               n - nb - ns, ok_e ? "PASS" : "FAIL");
        printf("speedup C / %s: ", hw_name[id]);
        print_ratio(tc, th);
        printf("x (same inputs, same results)\n");
    } else {
        printf("decisions C = Python: BUY %u SELL %u hold %u -> %s\n", nb, ns, n - nb - ns,
               ok_e ? "PASS" : "FAIL");
        printf("core H: plain core, no custom instr (no HW kernel)\n");
    }
    SHARED(SH_K + 8u * id + K_CCYC) = tc;
    SHARED(SH_K + 8u * id + K_HCYC) = th;
    SHARED(SH_K + 8u * id + K_PRED) = ok_p;
    SHARED(SH_K + 8u * id + K_EQ) = ok_e;
    SHARED(SH_K + 8u * id + K_FAILS) = (uint32_t)fails;
    SHARED(SH_K + 8u * id + K_CPRED) = pc;
    SHARED(SH_K + 8u * id + K_HPRED) = ph;
}

/* core L at the end: both tables and the result */
static void summary(void) {
    uint32_t i, r, k, t, s, c, hc;
    printf("== live rounds (measured; C and HW rounds use different\n");
    printf("   parameters, decisions differ by design; books equal) ==\n");
    printf("lane round    changes taken rej  cyc/decision min..max, avg\n");
    for (i = 0; i < 3u; i++) {
        for (r = 1u; r <= 2u; r++) {
            k = SH_BASE + 32u * i + 16u * (r - 1u);
            t = SHARED(k + S_TAKEN);
            s = SHARED(k + S_LSUM);
            printf(" %c  %s %7u %5u %3u", name[i], r == 1u ? "software" : "hardware",
                   SHARED(k + S_CHANGES), t, SHARED(k + S_REJECTED));
            if (t) printf("  %u..%u, %u", SHARED(k + S_LMIN), SHARED(k + S_LMAX), s / t);
            printf("\n");
        }
    }
    /* C and HW cycles are measured on the FPGA; the predicted numbers (from the
       instruction counts, printed before the run) are in brackets */
    printf("== kernel: C vs HW, same inputs, cycles measured ==\n");
    printf("Core  C cycles  HW cycles  Speedup  Prediction check\n");
    for (i = 0; i < 3u; i++) {
        k = SH_K + 8u * i;
        c = SHARED(k + K_CCYC);
        hc = SHARED(k + K_HCYC);
        printf(" %c%12u", name[i], c);
        if (i == LANE_H) printf("%11s      N/A", "N/A");
        else { printf("%11u    ", hc); print_ratio(c, hc); printf("x"); }
        printf("  %s (pred %u", SHARED(k + K_PRED) ? "PASS" : "FAIL", SHARED(k + K_CPRED));
        if (i != LANE_H) printf("/%u", SHARED(k + K_HPRED));
        printf(")\n");
    }
    printf("decisions C = HW = Python: L %s, M %s, H %s\n", SHARED(SH_K + K_EQ) ? "PASS" : "FAIL",
           SHARED(SH_K + 8u + K_EQ) ? "PASS" : "FAIL", SHARED(SH_K + 16u + K_EQ) ? "PASS" : "FAIL");
    t = (uint32_t)fails;                                       /* mine, and M's and H's at the end */
    for (i = 1; i < 3u; i++) t += SHARED(SH_K + 8u * i + K_FAILS);
    if (t) printf("P4 DEMO RESULT: FAIL (%u checks failed)\n", t);
    else   printf("P4 DEMO RESULT: PASS (books, predictions, decisions)\n");
}

/* ---- one core prints at a time ----
 * The merger keeps every line whole but takes the three cores' lines in turn, so
 * if all three print at once their blocks get mixed line by line. Here a token goes
 * L -> M -> H through the mailbox (L -> M and M -> H slots): a core prints its block
 * only when the core before it has handed over, and empties its own UART buffer
 * (uart_flush: everything it wrote has left the pin) before handing on. Tokens are
 * passed only between trading rounds and timed kernels, never inside them. */
#define TOKEN 50u
static void my_turn(uint32_t id) {                             /* wait for the core before me */
    if (id == LANE_M) mb_wait(LANE_L);
    else if (id == LANE_H) mb_wait(LANE_M);
}
static void pass_on(uint32_t id) {                             /* my block is out: next core */
    uart_flush();
    if (id == LANE_L) mb_send(LANE_M, TOKEN);
    else if (id == LANE_M) mb_send(LANE_H, TOKEN);
}

int main(void) {
    uint32_t id, r, i;

    id = core_id();
    my_turn(id);
    if (id == LANE_L) {
        printf("===== HFT on RISC-V: Phase 4 mini demo (p4_demo) =====\n");
        printf("Nexys A7-100T, 50 MHz, 3 RV32IM cores, feed %u msgs\n", LD_COUNT);
    }
    printf("core %c: lane %c, stock %u, %s\n", name[id], name[id], ld_sym[id], what[id]);
    predict(id);                                               /* before anything is timed */
    pass_on(id);
    lane_follow(id, ld_sym[id]);
    if (id == LANE_L) for (i = 0; i < 3u; i++) class_assign(ld_sym[i], i);
    else mb_send(LANE_L, 1u);                                  /* ready for round 1 */

    for (r = 1u; r <= 2u; r++) {
        if (id == LANE_L) {
            mb_wait(LANE_M);                                   /* M and H ready */
            mb_wait(LANE_H);
            round_setup(id, r);
            printf("ROUND %u (%s): feed started\n", r, r == 1u ? "software strategies" : "lane hardware + risk");
            feed_start(LD_COUNT);                              /* also resets positions, rejects, tokens */
            mb_send(LANE_M, r);                                /* go */
            mb_send(LANE_H, r);
        } else {
            mb_wait(LANE_L);                                   /* go */
        }
        trade(id, r);
        check_book(id);
        if (r == 2u) {
            if (id == LANE_L) check("ignored", class_ignored(), EXP_IGNORED);
            kernel_run(id);                                    /* timed now, printed in my turn */
        }
        my_turn(id);                                           /* the round is over: print in turn */
        report(id, r);
        if (r == 2u) kernel(id);
        if (r == 2u) printf(fails ? "core %c: FAILED\n" : "core %c: PASS\n", name[id]);
        pass_on(id);
        if (id != LANE_L && r == 1u) round_setup(id, 2u);
        if (id == LANE_M && r == 1u) mb_send(LANE_L, 11u);     /* done with round 1 = ready for round 2 */
        if (id == LANE_H) mb_send(LANE_L, 10u + r);            /* 11: ready for round 2; 12: all printed */
    }
    if (id == LANE_L) {
        mb_wait(LANE_H);                                       /* H (the last) has printed: all numbers are in */
        summary();                                             /* the shared RAM */
    }
    uart_flush();
    return fails;
}

