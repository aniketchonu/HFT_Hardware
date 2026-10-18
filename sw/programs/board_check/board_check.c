/* ============================================================================
 * board_check.c - the first program for the real board (Step 6b).
 *
 * What it shows, over the USB-UART (115200 baud, 8N1):
 *   1. the core runs and the UART works       (banner, SYS ID)
 *   2. the cycle counts on the board are exactly the ones the Python model
 *      predicts: a few small pieces of work are timed with the cycle counter
 *      and the numbers are printed. scripts/board_check.py compares every
 *      byte with the model, so one cycle off shows up as a mismatch.
 *   3. results are right                       (checks: PASS)
 *   4. receiving works: everything sent to the board is echoed back, until a
 *      0x04 byte (Ctrl-D) arrives. Then it prints "bye" and stops.
 * Exit code = number of failed checks (shown on the LEDs by top_board).
 *
 * Only .rodata and .bss are written to. Initialised .data is NOT reloaded when
 * the reset button is pressed (the BRAM keeps whatever the last run left), so a
 * program that changes .data would behave differently on the second run.
 *
 * The timed functions read their input from a volatile variable, so the
 * compiler can't move the work outside the two counter reads.
 * Plain C89 style.
 * ============================================================================ */
#include <stdint.h>
#include "hal.h"

static const volatile uint32_t vin[4] = {1000u, 7u, 123456789u, 15u};
static volatile uint32_t sink;
static int fails;

static void line(const char *name, uint32_t v, const char *unit) {
    uart_puts(name);
    uart_put_dec(v);
    uart_puts(unit);
}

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

/* 0 + 1 + ... + (n-1) */
static uint32_t __attribute__((noinline)) sum_loop(void) {
    uint32_t s, i, n;
    n = vin[0];
    s = 0;
    for (i = 0; i < n; i++) s += i;
    return s;
}

/* ten divides in a row, each one using the last result */
static uint32_t __attribute__((noinline)) div_chain(void) {
    uint32_t x, d;
    int i;
    x = vin[2];
    d = vin[1];
    for (i = 0; i < 10; i++) x = x / d + 1000u;
    return x;
}

/* sum of i*i for i < n */
static uint32_t __attribute__((noinline)) mul_acc(void) {
    uint32_t s, i, n;
    n = vin[0];
    s = 0;
    for (i = 0; i < n; i++) s += i * i;
    return s;
}

static uint32_t fib(uint32_t n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }

static uint32_t __attribute__((noinline)) fib_run(void) { return fib(vin[3]); }

int main(void) {
    uint32_t t0, t1, r;
    uint8_t c;

    uart_puts("\nHFT board check\n");
    uart_puts("id: ");
    uart_put_hex(mmio_read(ADDR_SYS + SYS_ID_OFF));
    uart_putc('\n');

    t0 = cycles(); t1 = cycles();
    line("counter read to read: ", t1 - t0, " cycles\n");

    t0 = cycles(); r = sum_loop(); t1 = cycles();
    check("sum_loop", r, 499500u);
    line("sum of 1000 numbers: ", t1 - t0, " cycles\n");

    t0 = cycles(); r = mul_acc(); t1 = cycles();
    check("mul_acc", r, 332833500u);
    line("1000 multiply-adds:  ", t1 - t0, " cycles\n");

    t0 = cycles(); r = div_chain(); t1 = cycles();
    sink = r;
    line("10 divides in a row: ", t1 - t0, " cycles\n");

    t0 = cycles(); r = fib_run(); t1 = cycles();
    check("fib(15)", r, 610u);
    line("fib(15), recursive:  ", t1 - t0, " cycles\n");

    uart_puts(fails ? "checks: FAILED\n" : "checks: PASS\n");

    uart_puts("echo on (Ctrl-D ends)\n");
    for (;;) {
        c = uart_getc();
        if (c == 4) break;
        uart_putc((char)c);
    }
    uart_puts("\nbye\n");
    uart_flush();
    return fails;
}
