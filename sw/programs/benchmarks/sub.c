/* sub.c - out[i] = a[i] - b[i] for 128 signed pairs, then the sum of out[].
 * Many results are negative, and the first two wrap around
 * (INT_MIN - 1 and INT_MAX - (-1)). The differences are kept in sub_out[]. */
#include "bench.h"

int32_t sub_out[N_SUB];

uint32_t bench_sub(void) {
    uint32_t s;
    int i;
    for (i = 0; i < N_SUB; i++)
        sub_out[i] = (int32_t)((uint32_t)sub_a[i] - (uint32_t)sub_b[i]);   /* wraps, no C overflow */
    s = 0;
    for (i = 0; i < N_SUB; i++) s += (uint32_t)sub_out[i];
    return s;
}
