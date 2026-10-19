#!/usr/bin/env python3
"""
bench_ref.py - the Python reference for the 5 C benchmarks (Step 7).

The benchmarks (sw/programs/benchmarks/) are five small C programs that show the
processor runs ordinary C code correctly: add, sub, sort, fib, xor. Each one
checks its own answer. So that the C code doesn't get to mark its own homework,
the input data AND the right answers come from this file, worked out in plain
Python with no RISC-V involved:

    python model/bench_ref.py           # write sw/programs/benchmarks/bench_data.c/.h
    python model/bench_ref.py --check   # fail if those files are out of date
    python model/bench_ref.py --show    # print the inputs' sizes and the answers

What each benchmark computes (all arithmetic is 32-bit, wrapping like the hardware):

    add   sum of 256 unsigned numbers (some huge, so the sum wraps past 2^32)
    sub   out[i] = a[i] - b[i] for 128 signed pairs (many results negative),
          result = sum of out[]
    sort  insertion sort of 64 signed numbers (with duplicates, INT_MIN, INT_MAX),
          sorted in place in .data; result = sum of (i+1) * v[i], which changes if
          any two numbers end up in the wrong order
    fib   fib(0..47) with a loop into a table; result = fib(47) = 2971215073
          (the largest that fits in 32 bits); the table's sum is checked too
    xor   512 values from a xorshift32 generator, each XORed with a table entry,
          all XORed together

model/tests/test_bench_ref.py checks this file with hand-worked cases, checks the
generated C files are current, and checks that what the program printed on the
Python ISS (and so on the core and the board) has exactly these answers.
"""
import argparse
import random
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUT_DIR = ROOT / "sw/programs/benchmarks"
M32 = 0xFFFF_FFFF
SEED = 2026

N_ADD, N_SUB, N_SORT, FIB_N, N_XOR, N_XOR_TABLE = 256, 128, 64, 47, 512, 256
XS_SEED = 0x1234_5678          # xorshift32 start value

INT_MIN, INT_MAX = -0x8000_0000, 0x7FFF_FFFF


def s32(v):
    v &= M32
    return v - (1 << 32) if v >> 31 else v


# ---------------------------------------------------------------------------
# input data (fixed seed: same files on every machine)
# ---------------------------------------------------------------------------
def make_data():
    rng = random.Random(SEED)
    add = [rng.choice([rng.getrandbits(32), rng.getrandbits(8), M32, 0x8000_0000]) for _ in range(N_ADD)]
    sub_a = [s32(rng.getrandbits(32)) if rng.random() < 0.5 else rng.randint(-1000, 1000) for _ in range(N_SUB)]
    sub_b = [s32(rng.getrandbits(32)) if rng.random() < 0.5 else rng.randint(-1000, 1000) for _ in range(N_SUB)]
    sub_a[0], sub_b[0] = INT_MIN, 1                   # wraps to INT_MAX
    sub_a[1], sub_b[1] = INT_MAX, -1                  # wraps to INT_MIN
    sort = [rng.randint(-50, 50) if rng.random() < 0.3 else s32(rng.getrandbits(32)) for _ in range(N_SORT)]
    sort[5], sort[17], sort[40] = INT_MIN, INT_MAX, sort[3]   # extremes and a duplicate
    xor_table = [rng.getrandbits(32) for _ in range(N_XOR_TABLE)]
    return {"add": add, "sub_a": sub_a, "sub_b": sub_b, "sort": sort, "xor_table": xor_table}


# ---------------------------------------------------------------------------
# the reference answers
# ---------------------------------------------------------------------------
def ref_add(data):
    return sum(data) & M32


def ref_sub(a, b):
    out = [s32(x - y) for x, y in zip(a, b)]
    return sum(out) & M32, out


def ref_sort(values):
    v = sorted(values)
    return sum((i + 1) * x for i, x in enumerate(v)) & M32, v


def ref_fib(n):
    t = [0, 1]
    while len(t) <= n:
        t.append((t[-1] + t[-2]) & M32)
    return t[n], sum(t[:n + 1]) & M32, t[:n + 1]


def xorshift32(x):
    x ^= (x << 13) & M32
    x ^= x >> 17
    x ^= (x << 5) & M32
    return x


def ref_xor(table, n=N_XOR, seed=XS_SEED):
    x, acc = seed, 0
    for i in range(n):
        x = xorshift32(x)
        acc ^= x ^ table[i % len(table)]
    return acc


def answers(d=None):
    d = d or make_data()
    fib, fib_sum, _ = ref_fib(FIB_N)
    return {"add": ref_add(d["add"]), "sub": ref_sub(d["sub_a"], d["sub_b"])[0],
            "sort": ref_sort(d["sort"])[0], "fib": fib, "fib_sum": fib_sum,
            "xor": ref_xor(d["xor_table"])}


# What the benchmark program prints, line by line, apart from the cycle counts.
# The printf test line is formatted here by Python's own % operator, which follows
# the C rules for these conversions, so our printf is checked against it.
PRINTF_FMT = "printf: [%d] [%u] [%x] [%08X] [%5d] [%-5d] [%05d] [%c] [%-4s] [%2s] [%%]"
PRINTF_ARGS = (-123, (-123) & M32, 0xFF85, 0xBEEF, 42, 42, -42, "x", "hi", "abcd")
NAMES = ["add", "sub", "sort", "fib", "xor"]


def printf_line():
    return PRINTF_FMT % PRINTF_ARGS


# ---------------------------------------------------------------------------
# writing the C files
# ---------------------------------------------------------------------------
def c_array(kind, name, values, const=True, per_line=6):
    fmt = (lambda v: f"0x{v & M32:08X}u") if kind == "uint32_t" else \
          (lambda v: "(-2147483647 - 1)" if v == INT_MIN else str(v))
    lines = [", ".join(fmt(v) for v in values[i:i + per_line]) for i in range(0, len(values), per_line)]
    q = "const " if const else ""
    return f"{q}{kind} {name}[{len(values)}] = {{\n    " + ",\n    ".join(lines) + "\n};\n"


HEADER_NOTE = "/* GENERATED by model/bench_ref.py - do not edit. Remake: python model/bench_ref.py */\n"


def render():
    d = make_data()
    a = answers(d)
    h = [HEADER_NOTE,
         "/* Inputs and right answers for the 5 benchmarks. The answers were worked out in\n"
         " * Python (model/bench_ref.py), not by the C code that is being checked. */\n",
         "#ifndef BENCH_DATA_H\n#define BENCH_DATA_H\n\n#include <stdint.h>\n\n",
         f"#define N_ADD        {N_ADD}\n#define N_SUB        {N_SUB}\n#define N_SORT       {N_SORT}\n"
         f"#define FIB_N        {FIB_N}\n#define N_XOR        {N_XOR}\n#define N_XOR_TABLE  {N_XOR_TABLE}\n"
         f"#define XS_SEED      0x{XS_SEED:08X}u\n\n",
         f"#define ADD_EXPECT     0x{a['add']:08X}u\n#define SUB_EXPECT     0x{a['sub']:08X}u\n"
         f"#define SORT_EXPECT    0x{a['sort']:08X}u\n#define FIB_EXPECT     0x{a['fib']:08X}u\n"
         f"#define FIB_SUM_EXPECT 0x{a['fib_sum']:08X}u\n#define XOR_EXPECT     0x{a['xor']:08X}u\n\n",
         "extern const uint32_t add_data[N_ADD];\n",
         "extern const int32_t  sub_a[N_SUB];\nextern const int32_t  sub_b[N_SUB];\n",
         "extern int32_t        sort_data[N_SORT];   /* .data: sorted in place */\n",
         "extern const uint32_t xor_table[N_XOR_TABLE];\n\n#endif\n"]
    c = [HEADER_NOTE,
         "/* Benchmark inputs. Constant ones go to .rodata; sort_data is in .data because the\n"
         " * sort changes it, and crt0.S puts its starting values back on every reset. */\n",
         '#include "bench_data.h"\n\n',
         c_array("uint32_t", "add_data", d["add"]), "\n",
         c_array("int32_t", "sub_a", d["sub_a"]), "\n",
         c_array("int32_t", "sub_b", d["sub_b"]), "\n",
         c_array("int32_t", "sort_data", d["sort"], const=False), "\n",
         c_array("uint32_t", "xor_table", d["xor_table"])]
    return {"bench_data.h": "".join(h), "bench_data.c": "".join(c)}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--check", action="store_true", help="only check the generated files are up to date")
    ap.add_argument("--show", action="store_true", help="print the answers")
    a = ap.parse_args()
    if a.show:
        for k, v in answers().items():
            print(f"{k:<8} 0x{v:08X}  {v}")
        print(printf_line())
        return 0
    stale = []
    for name, text in render().items():
        path = OUT_DIR / name
        if a.check:
            if not path.exists() or path.read_text() != text:
                stale.append(name)
        else:
            path.write_bytes(text.encode())          # "\n" line ends on every OS
            print(f"wrote {path.relative_to(ROOT)}")
    if a.check:
        if stale:
            print(f"out of date: {', '.join(stale)} (run: python model/bench_ref.py)")
            return 1
        print("bench_data.c / bench_data.h are up to date")
    return 0


if __name__ == "__main__":
    sys.exit(main())
