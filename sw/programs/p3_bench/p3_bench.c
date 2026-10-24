/* ============================================================================
 * p3_bench.c - Phase 3: the same work done in plain C and with each core's new
 * hardware, timed with the cycle counter (docs/PHASE3_SPEC.md)
 *
 * The same program runs on all three cores; core_id() says which one it is.
 *   core L: 64-sample EMA (k = 3): plain C vs ema_upd()          (custom-0)
 *   core M: 32 slopes, sum of (2i - 15) x price[i] over 16 prices:
 *           plain C (mul) vs mac()                               (custom-1)
 *   all  : 20 divides; core M has the radix-4 divider, L and H the radix-2 one
 * Both versions must give the same answers. Every number printed (also the cycle
 * counts) is predicted by model/multi_iss.py, so the board output is checked byte
 * for byte. Exit code = number of failed checks.
 * Plain C89 style.
 * ============================================================================ */
#include <stdint.h>
#include "hal.h"
#include "libc.h"
#include "custom.h"

#define N_EMA   64u
#define K_EMA   3u
#define N_PRICE 47u          /* 32 windows of 16 prices */
#define N_SLOPE 32u
#define N_DIV   20u

static int fails;
static const char name[3] = { 'L', 'M', 'H' };
static uint32_t price[N_EMA];
static int32_t  slope_sw[N_SLOPE], slope_hw[N_SLOPE];

static void check(const char *what, uint32_t got, uint32_t want) {
    if (got != want) {
        fails++;
        printf("FAIL %s: got %x, want %x\n", what, got, want);
    }
}

/* made-up prices: a slow wave plus noise, around 1000 */
static void make_prices(void) {
    uint32_t i, s = 12345u;
    for (i = 0; i < N_EMA; i++) {
        s = s * 1103515245u + 12345u;
        price[i] = 1000u + ((i * 7u) % 40u) + ((s >> 16) & 15u);
    }
}

static void bench_ema(void) {
    uint32_t i, t0, t_sw, t_hw, avg, x, hw;

    t0 = cycles();
    avg = price[0] << 9;                                   /* (bid + ask) x 256 with bid = ask */
    for (i = 1; i < N_EMA; i++) {
        x = price[i] << 9;
        avg = avg + (uint32_t)((int32_t)(x - avg) >> K_EMA);
    }
    t_sw = cycles() - t0;

    t0 = cycles();
    ema_upd(price[0] << 9, 0u);
    for (i = 1; i < N_EMA; i++) ema_upd(price[i] << 9, K_EMA);
    hw = ema_rd();
    t_hw = cycles() - t0;

    check("ema result", hw, avg);
    printf("EMA %u samples: avg %u, C %u cycles, ema.upd %u cycles\n", N_EMA, avg >> 8, t_sw, t_hw);
}

static void bench_slope(void) {
    uint32_t w, i, t0, t_sw, t_hw;
    int32_t s;

    t0 = cycles();
    for (w = 0; w < N_SLOPE; w++) {
        s = 0;
        for (i = 0; i < 16u; i++) s += (int32_t)(2u * i - 15u) * (int32_t)price[w + i];
        slope_sw[w] = s;
    }
    t_sw = cycles() - t0;

    t0 = cycles();
    for (w = 0; w < N_SLOPE; w++) {
        mac_clr();
        for (i = 0; i < 16u; i++) mac(2u * i - 15u, price[w + i]);
        slope_hw[w] = (int32_t)mac_rd();
    }
    t_hw = cycles() - t0;

    for (w = 0; w < N_SLOPE; w++) check("slope", (uint32_t)slope_hw[w], (uint32_t)slope_sw[w]);
    printf("slope x%u: first %d, last %d, C %u cycles, mac %u cycles\n", N_SLOPE, slope_sw[0],
           slope_sw[N_SLOPE - 1u], t_sw, t_hw);
}

static void bench_div(uint32_t id) {
    uint32_t i, t0, t, q, sum = 0u;
    volatile uint32_t d = 7u;                              /* keeps the divide in the loop */

    t0 = cycles();
    for (i = 0; i < N_DIV; i++) {
        q = (1000000u + i) / d;
        sum += q;
    }
    t = cycles() - t0;
    check("divide sum", sum, 2857161u);
    printf("core %c: %u divides took %u cycles\n", name[id], N_DIV, t);
}

int main(void) {
    uint32_t id = core_id();

    make_prices();
    if (id == LANE_L) bench_ema();
    if (id == LANE_M) bench_slope();
    bench_div(id);
    printf(fails ? "core %c: FAILED\n" : "core %c: PASS\n", name[id]);
    uart_flush();
    return fails;
}
