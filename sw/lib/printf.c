/* ============================================================================
 * printf.c - a small printf that prints on the UART (Step 7).
 *
 * Supported: %d %i %u %x %X %c %s %%, flags '-' and '0', a field width, and
 * 'l' (ignored). See libc.h. Numbers are turned into digits with divide and
 * remainder by 10 (or shifts for hex), so printing a decimal number costs
 * about 2 divides (2 x 34 cycles) per digit. Keep printf out of timed code.
 *
 * Output goes through uart_putc() from hal.h, which waits while the UART's
 * 16-byte transmit queue is full.
 * Plain C89 style.
 * ============================================================================ */
#include <stdarg.h>
#include <stdint.h>
#include "hal.h"
#include "libc.h"

int putchar(int c) {
    uart_putc((char)c);
    return (unsigned char)c;
}

/* print s (len characters) in a field of width w; pad with pad on the left,
 * or with spaces on the right when left is set. Returns characters printed. */
static int field(const char *s, int len, int w, int left, char pad) {
    int n;
    n = 0;
    if (!left)
        for (; w > len; w--, n++) uart_putc(pad);
    for (; len > 0; len--, n++) uart_putc(*s++);
    for (; w > n; n++) uart_putc(' ');
    return n;
}

int printf(const char *fmt, ...) {
    va_list ap;
    char buf[12];                 /* "-2147483648" is 11 characters */
    const char *s;
    char *p;
    char pad;
    int n, left, w, neg, len;
    uint32_t u;
    char c;

    n = 0;
    va_start(ap, fmt);
    while ((c = *fmt++) != 0) {
        if (c != '%') {
            uart_putc(c);
            n++;
            continue;
        }
        left = 0;
        pad = ' ';
        w = 0;
        for (;; fmt++) {                         /* flags */
            if (*fmt == '-') left = 1;
            else if (*fmt == '0') pad = '0';
            else break;
        }
        while (*fmt >= '0' && *fmt <= '9') w = w * 10 + (*fmt++ - '0');
        while (*fmt == 'l') fmt++;
        if (left) pad = ' ';                     /* "%-05d" pads with spaces, like standard C */
        c = *fmt;
        if (c == 0) break;                       /* '%' at the very end: stop */
        fmt++;
        p = buf + sizeof(buf);                   /* digits are written backwards */
        neg = 0;
        switch (c) {
        case 'd':
        case 'i':
            u = (uint32_t)va_arg(ap, int);
            if ((int32_t)u < 0) { neg = 1; u = 0u - u; }
            do { *--p = (char)('0' + u % 10u); u /= 10u; } while (u);
            break;
        case 'u':
            u = (uint32_t)va_arg(ap, unsigned int);
            do { *--p = (char)('0' + u % 10u); u /= 10u; } while (u);
            break;
        case 'x':
        case 'X':
            u = (uint32_t)va_arg(ap, unsigned int);
            do {
                *--p = (char)((u & 15u) < 10u ? '0' + (u & 15u) : (c == 'x' ? 'a' : 'A') + (u & 15u) - 10u);
                u >>= 4;
            } while (u);
            break;
        case 'c':
            *--p = (char)va_arg(ap, int);
            break;
        case 's':
            s = va_arg(ap, const char *);
            if (!s) s = "(null)";
            n += field(s, (int)strlen(s), w, left, ' ');
            continue;
        case '%':
            *--p = '%';
            break;
        default:                                 /* unknown: print it as it was */
            *--p = c;
            *--p = '%';
            break;
        }
        len = (int)(buf + sizeof(buf) - p);
        if (neg) {
            if (pad == '0') {                    /* "-0042": sign first, then zeros */
                uart_putc('-');
                n++;
                if (w > 0) w--;
            } else {
                *--p = '-';
                len++;
            }
        }
        n += field(p, len, w, left, pad);
    }
    va_end(ap);
    return n;
}
