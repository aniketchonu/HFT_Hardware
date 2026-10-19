/* ============================================================================
 * libc.h - our own small C library (Step 7).
 *
 * The full C standard library doesn't fit in 16 KB of I-BRAM and needs things we
 * don't have (files, heap, floating point). This is the part our programs use:
 *
 *   memcpy, memset, memcmp, strlen    sw/lib/string.c   (same meaning as standard C)
 *   printf, putchar                   sw/lib/printf.c   (prints on the UART)
 *
 * printf understands:  %d %i %u %x %X %c %s %%
 *   flags  '-' (left-justify), '0' (pad with zeros)
 *   width  a number, e.g. %8u, %08X, %-6s
 *   'l'    accepted and ignored (int and long are both 32 bits here)
 * Anything else is printed as it is. No floating point, no precision (.N), no %p.
 * Returns the number of characters printed.
 *
 * scripts/build_sw.py compiles these files into every program, and unused
 * functions are left out by the linker (--gc-sections). Plain C89 style.
 * ============================================================================ */
#ifndef LIBC_H
#define LIBC_H

#include <stddef.h>

void  *memcpy(void *dst, const void *src, size_t n);
void  *memset(void *dst, int c, size_t n);
int    memcmp(const void *a, const void *b, size_t n);
size_t strlen(const char *s);

int    putchar(int c);
int    printf(const char *fmt, ...);

#endif /* LIBC_H */
