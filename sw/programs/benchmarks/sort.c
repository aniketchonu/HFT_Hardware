/* sort.c - insertion sort of 64 signed numbers (with duplicates, INT_MIN and
 * INT_MAX), in place in sort_data[] (.data). Result: sum of (i+1) * v[i], which
 * changes if any two numbers end up in the wrong order.
 *
 * Sorting in place is on purpose: the reset button doesn't reload the memories,
 * so without crt0.S copying .data back, a second run would sort an already
 * sorted array and take a different number of cycles. */
#include "bench.h"

uint32_t bench_sort(void) {
    int i, j;
    int32_t key;
    uint32_t s;
    for (i = 1; i < N_SORT; i++) {
        key = sort_data[i];
        j = i - 1;
        while (j >= 0 && sort_data[j] > key) {
            sort_data[j + 1] = sort_data[j];
            j--;
        }
        sort_data[j + 1] = key;
    }
    s = 0;
    for (i = 0; i < N_SORT; i++) s += (uint32_t)(i + 1) * (uint32_t)sort_data[i];
    return s;
}
