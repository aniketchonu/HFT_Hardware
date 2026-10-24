/* ============================================================================
 * custom.h - the Phase 3 custom instructions (docs/PHASE3_SPEC.md)
 *
 * The compiler does not know these instructions, so they are written with GCC's
 * .insn directive (R-type, funct7 = 0). Only the core that has the unit may use
 * them: core L has ema_*, core M has mac_*. On another core they do nothing (the
 * register you read is not written), so check core_id() first.
 *
 *   ema_upd(x, k)  avg = avg + ((x - avg) >> k), arithmetic shift, k = 0..15;
 *                  returns the new avg. The first sample: ema_upd(x, 0) sets avg = x.
 *   ema_rd()       returns avg
 *   mac_clr()      acc = 0
 *   mac(a, b)      acc = acc + a * b (low 32 bits, wraps)
 *   mac_rd()       returns acc
 * Plain C89 style (static __inline__ comes from HAL_INLINE in hal.h).
 * ============================================================================ */
#ifndef CUSTOM_H
#define CUSTOM_H
#include <stdint.h>
#include "hal.h"

/* ---- core L: EMA (custom-0, opcode 0x0B) ---- */
HAL_INLINE uint32_t ema_upd(uint32_t x, uint32_t k) {
    uint32_t r;
    __asm__ __volatile__(".insn r 0x0B, 0, 0, %0, %1, %2" : "=r"(r) : "r"(x), "r"(k));
    return r;
}
HAL_INLINE uint32_t ema_rd(void) {
    uint32_t r;
    __asm__ __volatile__(".insn r 0x0B, 1, 0, %0, x0, x0" : "=r"(r));
    return r;
}

/* ---- core M: multiply-accumulate (custom-1, opcode 0x2B) ---- */
HAL_INLINE void mac_clr(void) {
    __asm__ __volatile__(".insn r 0x2B, 0, 0, x0, x0, x0");
}
HAL_INLINE void mac(uint32_t a, uint32_t b) {
    __asm__ __volatile__(".insn r 0x2B, 1, 0, x0, %0, %1" : : "r"(a), "r"(b));
}
HAL_INLINE uint32_t mac_rd(void) {
    uint32_t r;
    __asm__ __volatile__(".insn r 0x2B, 2, 0, %0, x0, x0" : "=r"(r));
    return r;
}

#endif /* CUSTOM_H */
