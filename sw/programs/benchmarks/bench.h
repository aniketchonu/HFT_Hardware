/* ============================================================================
 * bench.h - the 5 benchmarks (Step 7). One function per file, each returns its
 * 32-bit result. main.c times each call with the cycle counter and compares the
 * result with the answer from model/bench_ref.py (bench_data.h).
 * ============================================================================ */
#ifndef BENCH_H
#define BENCH_H

#include <stdint.h>
#include "bench_data.h"

uint32_t bench_add(void);     /* add.c  */
uint32_t bench_sub(void);     /* sub.c  */
uint32_t bench_sort(void);    /* sort.c */
uint32_t bench_fib(void);     /* fib.c  */
uint32_t bench_xor(void);     /* xor.c  */

extern int32_t  sub_out[N_SUB];        /* sub.c: the 128 differences */
extern uint32_t fib_table[FIB_N + 1];  /* fib.c: fib(0) .. fib(47) */

#endif
