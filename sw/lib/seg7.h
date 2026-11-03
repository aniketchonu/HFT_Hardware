/* ============================================================================
 * seg7.h - the board's 8-digit display (rtl/periph/seg7_pages.v), core L only
 *
 * The display has 8 pages; SW[2:0] on the board picks the one shown. A page is 8
 * digits, digit 7 on the left. Each digit is one byte: bit 0..6 = segments a..g,
 * bit 7 = the dot (1 = lit):
 *
 *        a
 *      f   b
 *        g
 *      e   c
 *        d   .
 *
 *   seg7_text(p, "C  31632")   page p shows exactly these 8 characters; a '.'
 *                              lights the dot of the character before it
 *   seg7_label_num(p, "C", n)  label on the left, n right-aligned
 *   seg7_label_tenths(p, "SP", t)  t / 10 with one decimal, right-aligned (59.8)
 *
 * Characters: 0-9, space, - and the letters A b C c d E F G H h I J L n o P r S t
 * U u y (upper / lower case as they look best; anything else is blank).
 * Header only (static functions), so programs that don't use it don't change.
 * Plain C89 style.
 * ============================================================================ */
#ifndef SEG7_H
#define SEG7_H

#include <stdint.h>
#include "hal.h"

static uint32_t seg7_glyph(char c) {
    static const uint8_t digit[10] = { 0x3Fu, 0x06u, 0x5Bu, 0x4Fu, 0x66u, 0x6Du, 0x7Du, 0x07u, 0x7Fu, 0x6Fu };
    if (c >= '0' && c <= '9') return digit[c - '0'];
    switch (c) {
    case '-': return 0x40u;
    case 'A': case 'a': return 0x77u;
    case 'B': case 'b': return 0x7Cu;
    case 'C':           return 0x39u;
    case 'c':           return 0x58u;
    case 'D': case 'd': return 0x5Eu;
    case 'E': case 'e': return 0x79u;
    case 'F': case 'f': return 0x71u;
    case 'G': case 'g': return 0x3Du;
    case 'H':           return 0x76u;
    case 'h':           return 0x74u;
    case 'I': case 'i': return 0x06u;
    case 'J': case 'j': return 0x1Eu;
    case 'L': case 'l': return 0x38u;
    case 'N': case 'n': return 0x54u;
    case 'O': case 'o': return 0x5Cu;
    case 'P': case 'p': return 0x73u;
    case 'R': case 'r': return 0x50u;
    case 'S': case 's': return 0x6Du;
    case 'T': case 't': return 0x78u;
    case 'U':           return 0x3Eu;
    case 'u':           return 0x1Cu;
    case 'Y': case 'y': return 0x6Eu;
    default:            return 0x00u;
    }
}

/* page p shows the 8 characters of s (a '.' joins the character before it) */
static void seg7_text(uint32_t page, const char *s) {
    uint32_t d[8], n = 0, lo, hi;
    for (n = 0; n < 8u; n++) d[n] = 0;
    n = 0;
    while (*s && n < 8u) {
        d[n] = seg7_glyph(*s);
        s++;
        if (*s == '.') { d[n] |= 0x80u; s++; }
        n++;
    }
    /* d[0] is the leftmost character = digit 7 */
    hi = (d[0] << 24) | (d[1] << 16) | (d[2] << 8) | d[3];
    lo = (d[4] << 24) | (d[5] << 16) | (d[6] << 8) | d[7];
    mmio_write(ADDR_SEG + 8u * page + SEG_HI_OFF, hi);
    mmio_write(ADDR_SEG + 8u * page + SEG_LO_OFF, lo);
}

/* builds "label     123" (8 characters + dots) in out: label on the left, then the
   number right-aligned; with tenths = 1 the last digit comes after a dot */
static void seg7_fill(char *out, const char *label, uint32_t v, int tenths) {
    char num[12];
    uint32_t k = 0, nl = 0, nd = 0, i, room;
    do { num[k++] = (char)('0' + v % 10u); v /= 10u; } while (v || (tenths && k < 2u));
    while (label[nl]) { if (label[nl] != '.') nd++; nl++; }   /* a '.' takes no digit */
    room = 8u - nd;
    if (k > room) k = room;                      /* too long: the low digits are kept */
    for (i = 0; i < nl; i++) out[i] = label[i];
    for (i = 0; i < room - k; i++) out[nl + i] = ' ';
    out += nl + room - k;
    while (k) {
        *out++ = num[--k];
        if (tenths && k == 1u) *out++ = '.';
    }
    *out = 0;
}

static void seg7_label_num(uint32_t page, const char *label, uint32_t v) {
    char buf[16];
    seg7_fill(buf, label, v, 0);
    seg7_text(page, buf);
}

static void seg7_label_tenths(uint32_t page, const char *label, uint32_t t) {
    char buf[16];
    seg7_fill(buf, label, t, 1);
    seg7_text(page, buf);
}

#endif /* SEG7_H */
