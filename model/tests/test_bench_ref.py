"""
test_bench_ref.py - checks the Python reference for the 5 C benchmarks
(model/bench_ref.py) and what the benchmark program really printed.

  1. the reference functions on small hand-worked cases (so a wrong reference
     can't make a wrong program look right)
  2. sw/programs/benchmarks/bench_data.c/.h are up to date with bench_ref.py
  3. the program's output on the Python ISS (tb/vectors/core/benchmarks/exp_mmio.txt,
     the same bytes the core, the full system and the board must print):
       - every benchmark prints the answer the Python reference gives, and PASS
       - the printf test line is exactly what Python's % formatting gives
       - the library line says PASS, the last line says 5 of 5, exit code is 0
  4. the same for a fresh build of sw/programs/benchmarks from its C source, run on
     the ISS (skipped without a RISC-V compiler). The saved program in
     tb/vectors is what the core and board tests run; this catches a change to the
     C source or sw/lib/ that breaks the program before it is saved.
"""
import re
import subprocess
import sys
from pathlib import Path

from minitest import check, check_eq, run_tests, skip
import bench_ref as B

ROOT = Path(__file__).resolve().parents[2]
VEC = ROOT / "tb/vectors/core/benchmarks"
M32 = 0xFFFFFFFF


# ---------- 1. hand-worked cases ----------
def test_add_wraps():
    check_eq(B.ref_add([1, 2, 3]), 6)
    check_eq(B.ref_add([0xFFFFFFFF, 2]), 1)                 # wraps past 2^32
    check_eq(B.ref_add([0x80000000, 0x80000000, 5]), 5)


def test_sub_wraps_and_signs():
    total, out = B.ref_sub([5, -2147483648, 2147483647], [7, 1, -1])
    check_eq(out, [-2, 2147483647, -2147483648])
    check_eq(total, (-2 + 2147483647 - 2147483648) & M32)


def test_sort_weighted_sum():
    s, v = B.ref_sort([3, -1, 2, -1])
    check_eq(v, [-1, -1, 2, 3])
    check_eq(s, (1 * -1 + 2 * -1 + 3 * 2 + 4 * 3) & M32)        # = 15
    s2, _ = B.ref_sort([-2147483648, 2147483647])
    check_eq(s2, (-2147483648 + 2 * 2147483647) & M32)
    # a swapped pair gives a different sum (that is what makes it a sort check)
    check(sum((i + 1) * x for i, x in enumerate([-1, 2, -1, 3])) & M32 != s, "weighted sum misses a swap")


def test_fib():
    f, total, t = B.ref_fib(10)
    check_eq(f, 55)
    check_eq(t[:8], [0, 1, 1, 2, 3, 5, 8, 13])
    check_eq(total, 143)                                         # fib(12) - 1
    f47, sum47, _ = B.ref_fib(47)
    check_eq(f47, 2971215073)
    check_eq(sum47, (7778742049 - 1) & M32)                      # fib(49) - 1, wrapped


def test_xorshift():
    check_eq(B.xorshift32(1), 270369)                            # 1 -> 8193 -> 8193 -> 270369
    check_eq(B.ref_xor([0], n=1, seed=1), 270369)
    check_eq(B.ref_xor([5, 9], n=2, seed=1), 270369 ^ 5 ^ B.xorshift32(270369) ^ 9)


def test_printf_reference_line():
    check_eq(B.printf_line(),
             "printf: [-123] [4294967173] [ff85] [0000BEEF] [   42] [42   ] [-0042] [x] [hi  ] [abcd] [%]")


# ---------- 2. generated C files ----------
def test_generated_files_up_to_date():
    for name, text in B.render().items():
        path = B.OUT_DIR / name
        check(path.exists(), f"{path} missing: run python model/bench_ref.py")
        check(path.read_text() == text, f"{name} is out of date: run python model/bench_ref.py")


# ---------- 3. what the program printed ----------
def model_output():
    f = VEC / "exp_mmio.txt"
    if not f.exists():
        skip("no tb/vectors/core/benchmarks (run python model/gen_core_vectors.py)")
    text, code = "", None
    for line in f.read_text().splitlines():
        addr, _, val = line.split()
        if int(addr, 16) == 0xF0000000:
            text += chr(int(val, 16) & 0xFF)
        elif int(addr, 16) == 0xF00000F0:
            code = int(val, 16)
    return text, code


def check_output(text, code):
    lines = text.splitlines()
    want = B.answers()
    for name in B.NAMES:
        found = [l for l in lines if l.startswith(name + " ")]
        check_eq(len(found), 1, f"one line for {name}")
        m = re.search(r"0x([0-9A-F]{8})\s+(\d+) cycles\s+(\w+)$", found[0])
        check(m is not None, f"bad line: {found[0]!r}")
        check_eq(int(m.group(1), 16), want[name], f"{name} result")
        check_eq(m.group(3), "PASS", f"{name} status")
        check(int(m.group(2)) > 0, f"{name} cycle count")
    check(B.printf_line() in lines, "printf line differs from Python's formatting:\n  "
          + "\n  ".join(l for l in lines if l.startswith("printf")))
    check("lib: memset memcpy memcmp strlen PASS" in lines, "library check line")
    check_eq(lines[-1], "benchmarks: 5 of 5 passed")
    check_eq(code, 0, "exit code")


def test_program_output_matches_reference():
    check_output(*model_output())


# ---------- 4. fresh build from the C source ----------
def test_fresh_build_matches_reference():
    from rv32im_iss import ISS
    r = subprocess.run([sys.executable, str(ROOT / "scripts/build_sw.py"), "benchmarks"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        if "No RISC-V compiler" in r.stdout + r.stderr:
            skip("no RISC-V compiler installed")
        raise AssertionError(r.stdout + r.stderr)
    res = ISS.from_hex(ROOT / "build/benchmarks/imem.hex", ROOT / "build/benchmarks/dmem.hex").run(2_000_000)
    check_eq(res.reason, "exit", "stop reason")
    check_output(res.uart, res.exit_code)


if __name__ == "__main__":
    run_tests(globals())
