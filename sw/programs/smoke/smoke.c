/* ============================================================================
 * smoke.c - first test program. Checks that the tool flow works end to end:
 *   - crt0 runs, stack works, function calls work
 *   - .rodata (string), .data (initialised array) and .bss (zeroed) are in D-BRAM
 *   - every RV32M instruction gives the spec answer, including the corner cases
 *   - UART output and SYS_EXIT work
 * It checks itself: main() returns the number of failed checks (0 = all good).
 * Today it runs on the Python ISS; from Step 1 it runs on the Verilog core.
 * Plain C89 style: all variables declared at the top of a block.
 * ============================================================================ */
#include <stdint.h>
#include "hal.h"

static const char banner[] = "SMOKE: start\n";             /* .rodata */
static int32_t table[4] = {7, -3, 100000, -2147483647 - 1}; /* .data   */
static uint32_t zeros[8];                                  /* .bss    */

static int fails;

static void check(const char *name, uint32_t got, uint32_t want) {
    if (got != want) {
        fails++;
        uart_puts("FAIL ");
        uart_puts(name);
        uart_puts(" got=");
        uart_put_hex(got);
        uart_puts(" want=");
        uart_put_hex(want);
        uart_putc('\n');
    }
}

/* volatile so the compiler can't work the answers out at compile time */
static volatile int32_t  vs[6] = {7, -3, 0, -2147483647 - 1, -1, 100};
static volatile uint32_t vu[3] = {0xFFFFFFFFu, 3u, 0u};

static int32_t  mulh(int32_t a, int32_t b)    { return (int32_t)(((int64_t)a * b) >> 32); }
static uint32_t mulhu(uint32_t a, uint32_t b) { return (uint32_t)(((uint64_t)a * b) >> 32); }
static int32_t  mulhsu(int32_t a, uint32_t b) { return (int32_t)(((int64_t)a * (uint64_t)b) >> 32); }

static uint32_t fib(uint32_t n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }  /* uses the stack */

int main(void) {
    int i;
    int32_t a, b, zero, imin, m1;
    uint32_t umax, three, uzero;

    uart_puts(banner);

    /* memory sections */
    check("data[0]", (uint32_t)table[0], 7u);
    check("data[3]", (uint32_t)table[3], 0x80000000u);
    for (i = 0; i < 8; i++) check("bss", zeros[i], 0u);
    table[1] = 42;
    check("data write", (uint32_t)table[1], 42u);

    a = vs[0]; b = vs[1]; zero = vs[2]; imin = vs[3]; m1 = vs[4];
    umax = vu[0]; three = vu[1]; uzero = vu[2];

    /* multiply */
    check("mul", (uint32_t)(a * b), (uint32_t)-21);
    check("mulh neg", (uint32_t)mulh(imin, imin), 0x40000000u);
    check("mulhu", mulhu(umax, umax), 0xFFFFFFFEu);
    check("mulhsu", (uint32_t)mulhsu(m1, umax), 0xFFFFFFFFu);

    /* divide, normal and corner cases (RISC-V spec table 7.1) */
    check("div", (uint32_t)(vs[5] / a), 14u);
    check("div neg", (uint32_t)(vs[5] / b), (uint32_t)-33);
    check("rem neg", (uint32_t)(vs[5] % b), 1u);
    check("rem neg dividend", (uint32_t)(-vs[5] % a), (uint32_t)-2);
    check("divu", umax / three, 0x55555555u);
    check("remu", umax % three, 0u);
    check("div by 0", (uint32_t)(a / zero), 0xFFFFFFFFu);
    check("divu by 0", umax / uzero, 0xFFFFFFFFu);
    check("rem by 0", (uint32_t)(a % zero), 7u);
    check("remu by 0", three % uzero, 3u);
    check("div overflow", (uint32_t)(imin / m1), 0x80000000u);
    check("rem overflow", (uint32_t)(imin % m1), 0u);

    /* calls and stack */
    check("fib(15)", fib(15), 610u);

    uart_puts(fails ? "SMOKE: FAILED\n" : "SMOKE: PASS\n");
    return fails;
}