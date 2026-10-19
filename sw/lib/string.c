/* ============================================================================
 * string.c - memcpy, memset, memcmp, strlen for our programs (Step 7).
 *
 * Simple byte loops: easy to check, and every call takes a time that depends
 * only on n (no alignment tricks). GCC also calls memcpy / memset by itself for
 * struct copies and big zeroed arrays, so they must exist even if a program
 * never names them.
 *
 * build_sw.py compiles this file with -fno-tree-loop-distribute-patterns:
 * without it GCC can turn the loop inside memset into a call to memset itself.
 * Plain C89 style.
 * ============================================================================ */
#include "libc.h"

void *memcpy(void *dst, const void *src, size_t n) {
    unsigned char *d;
    const unsigned char *s;
    d = (unsigned char *)dst;
    s = (const unsigned char *)src;
    while (n--) *d++ = *s++;
    return dst;
}

void *memset(void *dst, int c, size_t n) {
    unsigned char *d;
    d = (unsigned char *)dst;
    while (n--) *d++ = (unsigned char)c;
    return dst;
}

int memcmp(const void *a, const void *b, size_t n) {
    const unsigned char *p, *q;
    p = (const unsigned char *)a;
    q = (const unsigned char *)b;
    for (; n; n--, p++, q++)
        if (*p != *q) return (int)*p - (int)*q;
    return 0;
}

size_t strlen(const char *s) {
    const char *p;
    p = s;
    while (*p) p++;
    return (size_t)(p - s);
}
