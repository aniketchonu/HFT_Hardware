"""
test_iss.py - checks model/rv32im_iss.py, the golden model for the core.

If the golden model is wrong, the real core would be "fixed" to match a wrong
answer, so it gets its own tests. Instructions are hand-encoded here (no compiler
needed). What is tested:
  1. M extension corner cases, straight from the RISC-V spec table
     (divide by zero, INT_MIN / -1, MULH signed/unsigned mixes)
  2. every RV32I ALU / immediate instruction on a few operand pairs,
     compared with Python arithmetic
  3. branches taken/not taken (signed vs unsigned compares), JAL/JALR link values
  4. loads sign/zero-extend, stores write only the right bytes
  5. x0 stays 0 even when written
  6. errors are raised for misaligned access and for data access to I-BRAM
  7. MMIO: UART TX collects text, STATUS says TX idle, SYS_EXIT stops with the exit code
  8. the compiled smoke program passes (skipped if no RISC-V compiler)
"""
import random
import subprocess
import sys
from pathlib import Path

from minitest import check, check_eq, run_tests, skip
import hw_defs as H
from rv32im_iss import ISS, SimError, mul_ops, s32

M32 = 0xFFFFFFFF
ROOT = Path(__file__).resolve().parents[2]


# instruction encoders live in model/rv32_asm.py (shared with the core tests)
from rv32_asm import R, I, S, B, U, J, EBREAK, li  # noqa: E402


def run(prog, dmem=(), steps=1000):
    iss = ISS(prog + [EBREAK], dmem)
    iss.run(steps)
    return iss


# ---------- 1. M extension corner cases (RISC-V spec, table "Semantics for division by zero and overflow") ----------
def test_m_extension_spec_table():
    INT_MIN = 0x80000000
    cases = [  # (funct3, a, b, expected)
        (4, 7, 0, M32), (5, 7, 0, M32), (6, 7, 0, 7), (7, 7, 0, 7),            # divide by zero
        (4, INT_MIN, M32, INT_MIN), (6, INT_MIN, M32, 0),                        # overflow
        (4, (-7) & M32, 2, (-3) & M32), (6, (-7) & M32, 2, (-1) & M32),          # rounds toward zero
        (4, 7, (-2) & M32, (-3) & M32), (6, 7, (-2) & M32, 1),
        (5, M32, 2, 0x7FFFFFFF), (7, M32, 2, 1),
        (0, 0xFFFF, 0xFFFF, 0xFFFE0001),                                         # MUL low half
        (1, INT_MIN, INT_MIN, 0x40000000), (1, M32, M32, 0),                     # MULH  s x s
        (3, M32, M32, 0xFFFFFFFE),                                               # MULHU u x u
        (2, M32, M32, M32), (2, 2, M32, 1),                                      # MULHSU s x u
    ]
    for f3, a, b, want in cases:
        check_eq(mul_ops(f3, a, b), want, f"funct3={f3} a={a:08X} b={b:08X}")


def test_m_extension_random_vs_python():
    rng = random.Random(7)
    for _ in range(3000):
        a, b = rng.getrandbits(32), rng.getrandbits(32)
        sa, sb = s32(a), s32(b)
        check_eq(mul_ops(0, a, b), (sa * sb) & M32, "mul")
        check_eq(mul_ops(3, a, b), (a * b) >> 32, "mulhu")
        if b:
            check_eq(mul_ops(5, a, b), a // b, "divu")
            check_eq(mul_ops(7, a, b), a % b, "remu")
            q = mul_ops(4, a, b)
            r = mul_ops(6, a, b)
            if not (sa == -(1 << 31) and sb == -1):
                check_eq((s32(q) * sb + s32(r)) & M32, a, "div/rem identity a = q*b + r")
                check(abs(s32(r)) < abs(sb), "|rem| < |divisor|")


# ---------- 2. ALU instructions ----------
def test_alu_register_ops():
    rng = random.Random(3)
    ops = {  # (f7, f3): python function
        (0, 0): lambda a, b: a + b, (0x20, 0): lambda a, b: a - b, (0, 1): lambda a, b: a << (b & 31),
        (0, 2): lambda a, b: int(s32(a) < s32(b)), (0, 3): lambda a, b: int(a < b),
        (0, 4): lambda a, b: a ^ b, (0, 5): lambda a, b: a >> (b & 31),
        (0x20, 5): lambda a, b: s32(a) >> (b & 31), (0, 6): lambda a, b: a | b, (0, 7): lambda a, b: a & b,
    }
    for _ in range(40):
        a, b = rng.getrandbits(32), rng.getrandbits(32)
        for (f7, f3), fn in ops.items():
            iss = run(li(1, a) + li(2, b) + [R(f7, 2, 1, f3, 3)])
            check_eq(iss.x[3], fn(a, b) & M32, f"f7={f7:x} f3={f3} a={a:08X} b={b:08X}")


def test_alu_immediate_ops():
    for a in (0, 1, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, 0x12345678):
        for imm in (0, 1, -1, 2047, -2048, 0x555):
            u_imm = imm & M32
            want = {0: (a + imm) & M32, 2: int(s32(a) < imm), 3: int(a < u_imm),
                    4: a ^ u_imm, 6: a | u_imm, 7: a & u_imm}
            for f3, w in want.items():
                iss = run(li(1, a) + [I(imm, 1, f3, 3)])
                check_eq(iss.x[3], w, f"opimm f3={f3} a={a:08X} imm={imm}")
        for sh in (0, 1, 31):
            check_eq(run(li(1, a) + [I(sh, 1, 1, 3)]).x[3], (a << sh) & M32, "slli")
            check_eq(run(li(1, a) + [I(sh, 1, 5, 3)]).x[3], a >> sh, "srli")
            check_eq(run(li(1, a) + [I(0x400 | sh, 1, 5, 3)]).x[3], (s32(a) >> sh) & M32, "srai")


def test_lui_auipc():
    iss = run([U(0x12345, 1, 0x37), U(0x1, 2, 0x17)])
    check_eq(iss.x[1], 0x12345000, "lui")
    check_eq(iss.x[2], 0x4 + 0x1000, "auipc at pc=4")


# ---------- 3. branches and jumps ----------
def test_branches_signed_and_unsigned():
    pairs = [(1, 2), (2, 1), (5, 5), (0xFFFFFFFF, 1), (1, 0xFFFFFFFF), (0x80000000, 0x7FFFFFFF)]
    conds = {0: lambda a, b: a == b, 1: lambda a, b: a != b, 4: lambda a, b: s32(a) < s32(b),
             5: lambda a, b: s32(a) >= s32(b), 6: lambda a, b: a < b, 7: lambda a, b: a >= b}
    for a, b in pairs:
        for f3, cond in conds.items():
            # branch over one instruction that would set x3 = 1
            prog = li(1, a) + li(2, b) + [B(8, 2, 1, f3), I(1, 0, 0, 3)]
            iss = run(prog)
            check_eq(iss.x[3], 0 if cond(a, b) else 1, f"branch f3={f3} a={a:08X} b={b:08X}")


def test_jal_jalr_link_and_target():
    # 0: jal x1, +8 ; 4: addi x3,x0,1 (skipped) ; 8: jalr x2, x1, 8 -> jumps to 4+8=12 ; 12: ebreak
    iss = run([J(8, 1), I(1, 0, 0, 3), I(8, 1, 0, 2, op=0x67)])
    check_eq(iss.x[1], 4, "jal link")
    check_eq(iss.x[2], 12, "jalr link")
    check_eq(iss.x[3], 0, "skipped instruction")


# ---------- 4. loads and stores ----------
def test_loads_extend_and_stores_mask():
    base = H.MEM_DMEM_BASE
    prog = li(1, base) + li(2, 0x80FF7F01) + [
        S(0, 2, 1, 2),             # sw  x2, 0(x1)
        I(0, 1, 0, 3, op=0x03),    # lb  x3, 0(x1)  -> 0x01
        I(1, 1, 0, 4, op=0x03),    # lb  x4, 1(x1)  -> 0x7F
        I(2, 1, 0, 5, op=0x03),    # lb  x5, 2(x1)  -> sign-extended 0xFF
        I(2, 1, 4, 6, op=0x03),    # lbu x6, 2(x1)  -> 0xFF
        I(2, 1, 1, 7, op=0x03),    # lh  x7, 2(x1)  -> 0x80FF sign-extended
        I(2, 1, 5, 8, op=0x03),    # lhu x8, 2(x1)
        S(4, 2, 1, 0),             # sb  x2, 4(x1)  -> only one byte written
        I(4, 1, 2, 9, op=0x03),    # lw  x9, 4(x1)
    ]
    iss = run(prog)
    check_eq(iss.x[3], 0x01, "lb +0")
    check_eq(iss.x[4], 0x7F, "lb +1")
    check_eq(iss.x[5], 0xFFFFFFFF, "lb sign")
    check_eq(iss.x[6], 0xFF, "lbu")
    check_eq(iss.x[7], 0xFFFF80FF, "lh sign")
    check_eq(iss.x[8], 0x80FF, "lhu")
    check_eq(iss.x[9], 0x01, "sb wrote one byte")


def test_x0_stays_zero():
    iss = run([I(123, 0, 0, 0), U(0xFFFFF, 0, 0x37)])
    check_eq(iss.x[0], 0, "x0")


# ---------- 5. error checking ----------
def test_misaligned_and_imem_data_access_raise():
    for prog, what in [(li(1, H.MEM_DMEM_BASE + 2) + [I(0, 1, 2, 3, op=0x03)], "misaligned lw"),
                       (li(1, 0x100) + [I(0, 1, 2, 3, op=0x03)], "lw from I-BRAM"),
                       (li(1, 0x20000000) + [I(0, 1, 2, 3, op=0x03)], "lw outside memory")]:
        try:
            run(prog)
        except SimError:
            continue
        raise AssertionError(f"{what} should raise SimError")


# ---------- 6. MMIO ----------
def test_uart_and_exit():
    prog = li(1, H.ADDR_UART) + li(2, ord("H")) + [S(0, 2, 1, 2)] + li(2, ord("i")) + [S(0, 2, 1, 2)] \
        + li(1, H.ADDR_SYS) + li(2, 42) + [S(0, 2, 1, 2)] + [I(1, 0, 0, 5)]   # this addi must not run
    iss = ISS(prog + [EBREAK])
    r = iss.run(100)
    check_eq(r.uart, "Hi", "uart text")
    check_eq((r.reason, r.exit_code), ("exit", 42), "exit")
    check_eq(iss.x[5], 0, "stopped right after SYS_EXIT")


def test_uart_status_never_busy():
    """STATUS reads 4: TX queue never full (bit0 = 0), TX idle (bit2 = 1), nothing
    received (bit1 = 0). With bit2 set, uart_flush() in C finishes (Step 7)."""
    prog = li(1, H.ADDR_UART) + [I(H.UART_STATUS_OFF, 1, 2, 6, 0x03)] \
        + li(1, H.ADDR_SYS) + [S(0, 6, 1, 2)]                 # lw x6, STATUS; exit code = x6
    r = ISS(prog + [EBREAK]).run(100)
    check_eq((r.reason, r.exit_code), ("exit", 4), "STATUS value")


# ---------- 7. helpers used by the core tests ----------
def test_hex_files_with_address_jump(tmp=ROOT / "build/test_hex"):
    """write_hex leaves out trailing zeros and ends with '@last 0'; load_hex_words reads it back"""
    from rv32_asm import write_hex
    from rv32im_iss import load_hex_words
    tmp.mkdir(parents=True, exist_ok=True)
    words = [5, 0, 0xFFFFFFFF, 0, 0]
    write_hex(tmp / "a.hex", words, 16)
    back = load_hex_words(tmp / "a.hex")
    check_eq(len(back), 16, "covers the whole memory")
    check_eq(back[:5], words, "values")
    check_eq(sum(back[5:]), 0, "rest is zero")


def test_timing_counters():
    """taken branches/jumps, MMIO reads and divides are counted (they feed the core's timing model)"""
    prog = li(1, H.ADDR_SYS) + [
        B(8, 0, 0, 0),            # beq x0,x0,+8  taken
        I(1, 0, 0, 5),            #   skipped
        B(8, 1, 0, 0),            # beq x0,x1     not taken
        J(4, 0),                  # jal x0,+4     taken (target = next)
        I(4, 1, 2, 6, 0x03),      # lw x6, 4(x1)  MMIO read (SYS_ID)
        R(1, 1, 1, 4, 7),         # div x7, x1, x1
        R(1, 1, 1, 7, 8),         # remu
        R(1, 1, 1, 0, 9),         # mul (not a divide)
    ]
    r = ISS(prog + [EBREAK]).run(100)
    check_eq((r.taken, r.mmio_reads, r.divs), (2, 1, 2), "taken, mmio_reads, divs")


# ---------- 8. compiled program ----------
def test_smoke_program_passes():
    r = subprocess.run([sys.executable, str(ROOT / "scripts/build_sw.py"), "smoke"], capture_output=True, text=True)
    if r.returncode != 0:
        if "No RISC-V compiler" in (r.stdout + r.stderr):
            skip("no RISC-V compiler installed")
        raise AssertionError(r.stdout + r.stderr)
    iss = ISS.from_hex(ROOT / "build/smoke/imem.hex", ROOT / "build/smoke/dmem.hex")
    res = iss.run(1_000_000)
    check_eq(res.reason, "exit", "smoke stop reason")
    check("SMOKE: PASS" in res.uart, f"smoke output:\n{res.uart}")
    check_eq(res.exit_code, 0, "smoke exit code (number of failed checks)")


if __name__ == "__main__":
    run_tests(globals())
