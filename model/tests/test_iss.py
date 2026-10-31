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
  9. Phase 3 custom instructions (ema.*, mac.*), the divide cost option
 10. Step 28, core H's 3-stage core (core3=True): its timing model, mret, the CSRs,
     the interrupt (when it is taken and when not)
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
from rv32_asm import ema_upd, ema_rd, mac_clr, mac, mac_rd  # noqa: E402
from rv32_asm import (csrrw, csrrs, csrrsi, csrrci, mret, CSR_MSTATUS, CSR_MIE,  # noqa: E402
                      CSR_MTVEC, CSR_MEPC, CSR_MCAUSE, CSR_MIP)
from irq_model import IrqDevice  # noqa: E402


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


# ---------- 9. Phase 3 custom instructions (docs/PHASE3_SPEC.md) ----------
def run_opt(prog, steps=1000, **opt):
    iss = ISS(prog + [EBREAK], **opt)
    iss.run(steps)
    return iss


def test_custom_encodings_match_spec():
    """the hex values written in the spec (checked there with GCC .insn)"""
    check_eq(ema_upd(10, 11, 12), 0x00C5850B, "ema.upd a0,a1,a2")
    check_eq(ema_rd(10), 0x0000150B, "ema.rd a0")
    check_eq(mac_clr(), 0x0000002B, "mac.clr")
    check_eq(mac(11, 12), 0x00C5902B, "mac a1,a2")
    check_eq(mac_rd(10), 0x0000252B, "mac.rd a0")


def test_ema_hand_worked():
    # first sample with k = 0 loads avg exactly; then k = 1 halves the step; ema.rd reads it back
    iss = run_opt(li(1, 1000) + li(2, 0) + [ema_upd(3, 1, 2)]
                  + li(1, 2000) + li(2, 1) + [ema_upd(4, 1, 2), ema_rd(5)], ema=True)
    check_eq((iss.x[3], iss.x[4], iss.x[5], iss.avg), (1000, 1500, 1500, 1500), "k=0 then k=1")
    # negative step with k = 1: 1500 + ((-1500) >>> 1) = 750; k = 15 with a small step moves nothing
    iss = run_opt(li(1, 1500) + li(2, 0) + [ema_upd(0, 1, 2)]
                  + li(1, 0) + li(2, 1) + [ema_upd(3, 1, 2)]
                  + li(1, 751) + li(2, 15) + [ema_upd(4, 1, 2)], ema=True)
    check_eq((iss.x[3], iss.x[4]), (750, 750), "negative step, k=15")
    check_eq(iss.x[0], 0, "rd = x0 stays 0 (state still updated)")
    # arithmetic shift: step -3 >>> 1 = -2 (rounds down, like Python >>)
    iss = run_opt(li(1, 10) + li(2, 0) + [ema_upd(0, 1, 2)] + li(1, 7) + li(2, 1) + [ema_upd(3, 1, 2)], ema=True)
    check_eq(iss.x[3], 8, "10 + (-3 >>> 1) = 8")


def test_ema_only_low_4_bits_of_k():
    iss = run_opt(li(1, 64) + li(2, 0) + [ema_upd(0, 1, 2)] + li(1, 0) + li(2, 0x12) + [ema_upd(3, 1, 2)], ema=True)
    check_eq(iss.x[3], 48, "k = 0x12 -> rs2[3:0] = 2 -> 64 + (-64 >>> 2) = 48")


def test_ema_random_vs_ema_model():
    from ema_model import ema_step, FRAC
    rng = random.Random(11)
    for _ in range(20000):
        avg0 = rng.randrange(0, 1 << 25)
        bid, ask = rng.randrange(1, 1 << 16), rng.randrange(1, 1 << 16)
        k = rng.randrange(16)
        want, _v = ema_step(avg0, True, bid, ask, k)
        iss = ISS([EBREAK], ema=True)
        iss.avg = avg0
        iss.x[1], iss.x[2] = (bid + ask) << FRAC, k
        iss.imem[0] = ema_upd(3, 1, 2)
        iss.imem[1] = EBREAK
        iss.run(10)
        check_eq(iss.x[3], want & M32, f"avg={avg0} bid={bid} ask={ask} k={k}")


def test_mac_hand_worked():
    INT_MIN = 0x80000000
    iss = run_opt([mac_clr()] + li(1, 3) + li(2, 4) + [mac(1, 2), mac(1, 2), mac(1, 2), mac_rd(5)], mac=True)
    check_eq(iss.x[5], 36, "three macs then mac.rd")
    iss = run_opt(li(1, INT_MIN) + li(2, M32) + [mac(1, 2), mac_rd(5)], mac=True)
    check_eq(iss.x[5], INT_MIN, "INT_MIN * -1 wraps to INT_MIN")
    iss = run_opt(li(1, 0x7FFFFFFF) + li(2, 2) + [mac(1, 2), mac_rd(5), mac(1, 2), mac_rd(6), mac_clr(), mac_rd(7)],
                  mac=True)
    check_eq((iss.x[5], iss.x[6], iss.x[7]), (0xFFFFFFFE, 0xFFFFFFFC, 0), "wraps, then clear")
    iss = run_opt(li(1, M32) + li(2, M32) + [mac(1, 2), mac_rd(0)], mac=True)
    check_eq((iss.x[0], iss.acc), (0, 1), "-1 * -1 = 1; mac.rd x0 leaves x0 = 0")


def test_mac_random_vs_c_reference():
    rng = random.Random(12)
    for _ in range(200):
        pairs = [(rng.randrange(1 << 32), rng.randrange(1 << 32)) for _ in range(rng.randrange(1, 9))]
        prog = [mac_clr()]
        for a, b in pairs:
            prog += li(1, a) + li(2, b) + [mac(1, 2)]
        iss = run_opt(prog + [mac_rd(5)], 2000, mac=True)
        want = 0
        for a, b in pairs:
            want = (want + a * b) & M32                    # C: acc = acc + a * b; (uint32_t)
        check_eq(iss.x[5], want, "mac sum")


def test_custom_ops_cost_no_cycles():
    iss = run_opt([ema_upd(1, 0, 0), ema_rd(2), ema_upd(1, 0, 0), ema_rd(2)], ema=True)
    plain = run_opt([I(1, 0, 0, 1)] * 4)
    check_eq(iss.model_cycles(), plain.model_cycles(), "4 custom ops cost the same as 4 addi")


def test_custom_ops_illegal_without_option_or_bad_funct():
    cases = [
        ([ema_upd(1, 2, 3)], {}),                          # core without the EMA unit
        ([ema_rd(1)], {"mac": True}),                      # EMA op on the MAC core
        ([mac(1, 2)], {"ema": True}),                      # MAC op on the EMA core
        ([R(0, 0, 0, 2, 1, 0x0B)], {"ema": True}),         # reserved funct3 under custom-0
        ([R(0, 0, 0, 3, 1, 0x2B)], {"mac": True}),         # reserved funct3 under custom-1
        ([R(1, 0, 0, 0, 1, 0x0B)], {"ema": True}),         # funct7 != 0
    ]
    for prog, opt in cases:
        try:
            run_opt(prog, **opt)
        except SimError as e:
            check("illegal" in str(e), str(e))
        else:
            raise AssertionError(f"no error for 0x{prog[0]:08X} with {opt}")


def test_div_penalty_option():
    prog = [R(1, 1, 1, 4, 7)]                              # div
    a = run_opt(prog)
    b = run_opt(prog, div_penalty=16)
    check_eq(a.model_cycles() - b.model_cycles(), 33 - 16, "per-core divide cost")


def test_tricore_options():
    from multi_iss import TriCore
    prog_l = li(1, 500) + [ema_upd(2, 1, 0), EBREAK]
    prog_m = li(1, 6) + li(2, 7) + [mac(1, 2), mac_rd(3), EBREAK]
    tc = TriCore([(prog_l, ()), (prog_m, ()), ([EBREAK], ())], options=[{"ema": True}, {"mac": True}, {}])
    check_eq((tc.cores[0].ema, tc.cores[1].mac, tc.cores[2].ema, tc.cores[2].mac), (True, True, False, False),
             "options reach each core")
    tc.run(1000)
    check_eq((tc.cores[0].x[2], tc.cores[1].x[3]), (500, 42), "core L ran ema.upd, core M ran mac")
    try:
        TriCore([([mac(1, 2), EBREAK], ())]).run(100)
    except SimError:
        pass
    else:
        raise AssertionError("no options: custom op must be illegal")


# ---------- 10. Step 28: core H's 3-stage core ----------
def test_core3_timing_model():
    """1 cycle per taken branch / jump, pipeline fill 2 (the 5-stage core: 2 and 3)"""
    prog = [I(3, 0, 0, 1), B(8, 0, 0, 0), I(1, 0, 0, 2), J(8, 0), I(1, 0, 0, 3), I(1, 0, 0, 4), EBREAK]
    five, three = ISS(prog), ISS(prog, core3=True)
    five.run(100)
    three.run(100)
    check_eq((five.result.steps, five.result.taken), (three.result.steps, three.result.taken), "same instructions")
    check_eq(five.core_cycles(), five.result.steps + 2 * 2 + 3, "5-stage: 2 per taken + 3")
    check_eq(three.core_cycles(), three.result.steps + 1 * 2 + 2, "3-stage: 1 per taken + 2")
    check_eq((three.t["load_edge"], three.t["store_edge"]), (five.t["load_edge"] - 1, five.t["store_edge"] - 1),
             "memory access one stage earlier")


def irq_iss(prog, edges, dmem=()):
    iss = ISS(prog, dmem, core3=True)
    iss.irq_dev = IrqDevice(edges)
    iss.irq = iss.irq_dev
    return iss


def handler_prog(body, handler):
    """mtvec = handler (after the body), MEIE + MIE on, latch enabled (x30 = 0xF000_0000)"""
    pre = li(30, 0xF000_0000) + li(5, 0) + [csrrw(0, CSR_MTVEC, 5)] + li(5, 1 << 11) + [csrrs(0, CSR_MIE, 5)]
    pre += [I(H.IRQ_ENABLE, 0, 0, 6), S(H.LANE_IRQ_OFF + 0x300, 6, 30, 2), csrrsi(0, CSR_MSTATUS, 8)]
    p = pre + body + [EBREAK]
    p[2:4] = li(5, 4 * len(p))                                    # the handler's address into mtvec
    return p + handler


def test_core3_interrupt_entry_and_mret():
    handler = [csrrs(20, CSR_MEPC, 0), csrrs(21, CSR_MCAUSE, 0), csrrs(22, CSR_MSTATUS, 0),
               I(3, 0, 0, 23), S(H.LANE_IRQ_OFF + 0x300, 23, 30, 2), mret()]
    body = [I(1, 1, 0, 1)] * 10
    prog = handler_prog(body, handler)
    plain = irq_iss(prog, [])
    plain.run(200)
    check_eq(plain.result.traps, 0, "no jump: no interrupt")
    iss = irq_iss(prog, [16])
    iss.run(200)
    check_eq(iss.result.traps, 1, "one interrupt")
    check_eq(iss.x[1], 10, "the body still ran all 10 instructions")
    check_eq(iss.x[21], 0x8000_000B, "mcause = machine external interrupt")
    check(4 * 11 <= iss.x[20] < 4 * 21, "mepc points into the body")
    check_eq(iss.x[22] & 0x88, 0x80, "in the handler: MIE 0, MPIE 1")
    check_eq(iss.csr[CSR_MSTATUS] & 0x88, 0x88, "after mret: MIE 1 again, MPIE 1")
    check_eq(iss.core_cycles(), plain.core_cycles() + 1 + len(handler) + 1,
             "costs 1 (entry) + the handler + 1 (mret, like a jump)")


def test_core3_no_interrupt_behind_csr_or_with_mie_off():
    handler = [csrrs(20, CSR_MEPC, 0), I(3, 0, 0, 23), S(H.LANE_IRQ_OFF + 0x300, 23, 30, 2), mret()]
    body = [csrrci(0, CSR_MSTATUS, 8), I(1, 0, 0, 1), I(2, 0, 0, 2), csrrs(7, CSR_MIP, 0),
            csrrsi(0, CSR_MSTATUS, 8), I(3, 0, 0, 3), I(4, 0, 0, 4)]
    prog = handler_prog(body, handler)
    start = len(prog) - len(handler) - len(body) - 1
    iss = irq_iss(prog, [14])
    iss.run(200)
    check_eq(iss.result.traps, 1, "taken once")
    check_eq(iss.x[7], 1 << 11, "mip.MEIP = 1 while the line is high and MIE is off")
    check_eq(iss.x[20], 4 * (start + 6), "not on the instruction right behind csrrsi: on the one after it")


def test_core3_mret_only_on_core3():
    try:
        ISS([mret(), EBREAK]).run(10)
    except SimError:
        pass
    else:
        raise AssertionError("mret must be illegal on the 5-stage core")
    iss = ISS([I(16, 0, 0, 1), csrrw(0, CSR_MEPC, 1), mret(), I(9, 0, 0, 2), I(7, 0, 0, 2), EBREAK], core3=True)
    iss.run(10)
    check_eq(iss.x[2], 7, "mret goes to mepc (skips the instruction at 12)")
    check_eq(iss.result.taken, 1, "and costs like a taken jump")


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
