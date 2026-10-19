/* fib.c - Fibonacci numbers fib(0) .. fib(47) with a loop, into fib_table[].
 * Result: fib(47) = 2971215073, the largest one that fits in 32 bits.
 * main.c also checks the sum of the whole table. */
#include "bench.h"

uint32_t fib_table[FIB_N + 1];

uint32_t bench_fib(void) {
    int i;
    fib_table[0] = 0;
    fib_table[1] = 1;
    for (i = 2; i <= FIB_N; i++) fib_table[i] = fib_table[i - 1] + fib_table[i - 2];
    return fib_table[FIB_N];
}
