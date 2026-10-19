/* add.c - sum of 256 unsigned numbers. Some are huge, so the sum wraps past
 * 2^32 several times, the way 32-bit hardware adds. */
#include "bench.h"

uint32_t bench_add(void) {
    uint32_t s;
    int i;
    s = 0;
    for (i = 0; i < N_ADD; i++) s += add_data[i];
    return s;
}
