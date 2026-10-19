/* xor.c - 512 values from a xorshift32 random-number generator
 * (x ^= x << 13; x ^= x >> 17; x ^= x << 5), each XORed with an entry of
 * xor_table[], all XORed together into one result. Shifts and XORs only. */
#include "bench.h"

uint32_t bench_xor(void) {
    uint32_t x, acc;
    int i;
    x = XS_SEED;
    acc = 0;
    for (i = 0; i < N_XOR; i++) {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        acc ^= x ^ xor_table[i & (N_XOR_TABLE - 1)];
    }
    return acc;
}
