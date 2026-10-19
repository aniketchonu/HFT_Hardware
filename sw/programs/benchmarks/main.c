/* ============================================================================
 * main.c - the 5 C benchmarks (Step 7): add, sub, sort, fib, xor.
 *
 * Shows that the processor runs ordinary compiled C correctly, in simulation and
 * on the board. For each benchmark it:
 *   1. reads the cycle counter, calls the benchmark, reads the counter again
 *   2. compares the result with the answer worked out in Python
 *      (model/bench_ref.py -> bench_data.h)
 *   3. prints one line: name, what it does, result, cycles, PASS/FAIL
 * Before that it checks the small C library (memcpy, memset, memcmp, strlen) and
 * prints a printf test line that model/tests/test_bench_ref.py compares with
 * Python's own formatting.
 *
 * Exit code = number of failed checks (0 = all good; shown on the LEDs).
 * Each benchmark is in its own file, so the compiler can't move its work outside
 * the two counter reads. The cycle counts are exact: the model predicts every
 * one of them, and scripts/board_check.py compares the board's output with the
 * model byte for byte.
 *
 * Running it twice (reset button in between) must print exactly the same text:
 * sort changes .data, and crt0.S puts the starting values back (Step 7).
 * Plain C89 style.
 * ============================================================================ */
#include <stdint.h>
#include "hal.h"
#include "libc.h"
#include "bench.h"

static int fails;

static void lib_fail(const char *what) {
    fails++;
    printf("lib: FAIL %s\n", what);
}

/* the small C library from sw/lib/string.c */
static void lib_check(void) {
    char a[16], b[16];
    int i, bad;
    int before;

    before = fails;
    memset(a, 0x5A, sizeof(a));
    bad = 0;
    for (i = 0; i < 16; i++) bad |= (a[i] != 0x5A);
    if (bad) lib_fail("memset");

    memset(b, 0, sizeof(b));
    memcpy(b, "hello, board", 13);
    if (strlen(b) != 12) lib_fail("strlen");
    if (memcmp(b, "hello, board", 13) != 0) lib_fail("memcpy/memcmp equal");
    if (memcmp("abc", "abd", 3) >= 0) lib_fail("memcmp less");
    if (memcmp("abd", "abc", 3) <= 0) lib_fail("memcmp greater");
    if (memcmp("abx", "aby", 2) != 0) lib_fail("memcmp length");
    if (strlen("") != 0) lib_fail("strlen empty");

    memcpy(a + 4, b, 5);                      /* "hello" into the middle */
    if (a[3] != 0x5A || a[4] != 'h' || a[8] != 'o' || a[9] != 0x5A) lib_fail("memcpy bounds");
    memset(a + 2, 0, 1);
    if (strlen(a) != 2) lib_fail("strlen stops at 0");

    if (fails == before) printf("lib: memset memcpy memcmp strlen PASS\n");
}

static void result(const char *name, const char *what, uint32_t got, uint32_t want, uint32_t dt, int ok,
                   int *passed) {
    if (got != want) ok = 0;
    if (ok) (*passed)++;
    else fails++;
    printf("%-5s %-27s 0x%08X %6u cycles  %s\n", name, what, got, dt, ok ? "PASS" : "FAIL");
}

int main(void) {
    uint32_t t0, t1, r, s;
    int i, passed, sorted;

    printf("\nHFT benchmarks (cycles at 50 MHz)\n");
    lib_check();
    printf("printf: [%d] [%u] [%x] [%08X] [%5d] [%-5d] [%05d] [%c] [%-4s] [%2s] [%%]\n",
           -123, (uint32_t)-123, 0xFF85u, 0xBEEFu, 42, 42, -42, 'x', "hi", "abcd");

    passed = 0;

    t0 = cycles(); r = bench_add(); t1 = cycles();
    result("add", "sum of 256 numbers", r, ADD_EXPECT, t1 - t0, 1, &passed);

    t0 = cycles(); r = bench_sub(); t1 = cycles();
    result("sub", "128 differences, summed", r, SUB_EXPECT, t1 - t0, 1, &passed);

    t0 = cycles(); r = bench_sort(); t1 = cycles();
    sorted = 1;
    for (i = 1; i < N_SORT; i++)
        if (sort_data[i - 1] > sort_data[i]) sorted = 0;
    result("sort", "insertion sort, 64 numbers", r, SORT_EXPECT, t1 - t0, sorted, &passed);

    t0 = cycles(); r = bench_fib(); t1 = cycles();
    s = 0;
    for (i = 0; i <= FIB_N; i++) s += fib_table[i];
    result("fib", "fib(0..47) in a loop", r, FIB_EXPECT, t1 - t0, s == FIB_SUM_EXPECT, &passed);

    t0 = cycles(); r = bench_xor(); t1 = cycles();
    result("xor", "512 xorshift values, xor-ed", r, XOR_EXPECT, t1 - t0, 1, &passed);

    printf("benchmarks: %d of 5 passed\n", passed);
    uart_flush();
    return fails;
}
