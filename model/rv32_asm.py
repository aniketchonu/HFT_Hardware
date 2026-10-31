"""
rv32_asm.py - tiny RV32IM instruction encoders, so tests can build programs
without a RISC-V compiler.

    from rv32_asm import *
    prog = li(5, 0x1234) + [ADD(6, 5, 5), SW(6, 31, 0), EBREAK]

Every function returns one 32-bit instruction word, except li() which returns a
list of two (lui + addi). Register numbers are plain ints (x5 -> 5).
Branch / jump offsets are in BYTES, relative to the branch itself.
"""

M32 = 0xFFFFFFFF


# ---------- raw formats ----------
def R(f7, rs2, rs1, f3, rd, op=0x33):
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def I(imm, rs1, f3, rd, op=0x13):
    return ((imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def S(imm, rs2, rs1, f3):
    return (((imm >> 5) & 0x7F) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((imm & 0x1F) << 7) | 0x23


def B(imm, rs2, rs1, f3):
    return ((((imm >> 12) & 1) << 31) | (((imm >> 5) & 0x3F) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12)
            | (((imm >> 1) & 0xF) << 8) | (((imm >> 11) & 1) << 7) | 0x63)


def U(imm20, rd, op):
    return ((imm20 & 0xFFFFF) << 12) | (rd << 7) | op


def J(imm, rd):
    return ((((imm >> 20) & 1) << 31) | (((imm >> 1) & 0x3FF) << 21) | (((imm >> 11) & 1) << 20)
            | (((imm >> 12) & 0xFF) << 12) | (rd << 7) | 0x6F)


EBREAK = 0x00100073
NOP = 0x00000013


def li(rd, value):
    """lui + addi that loads any 32-bit value"""
    value &= M32
    lo = value & 0xFFF
    if lo >= 0x800:
        lo -= 0x1000
    hi = ((value - lo) >> 12) & 0xFFFFF
    return [U(hi, rd, 0x37), I(lo, rd, 0, rd)]


# ---------- named instructions ----------
# R-type ALU: name -> (funct7, funct3)
R_OPS = {
    "add": (0x00, 0), "sub": (0x20, 0), "sll": (0x00, 1), "slt": (0x00, 2), "sltu": (0x00, 3),
    "xor": (0x00, 4), "srl": (0x00, 5), "sra": (0x20, 5), "or": (0x00, 6), "and": (0x00, 7),
    "mul": (0x01, 0), "mulh": (0x01, 1), "mulhsu": (0x01, 2), "mulhu": (0x01, 3),
    "div": (0x01, 4), "divu": (0x01, 5), "rem": (0x01, 6), "remu": (0x01, 7),
}
# I-type ALU: name -> funct3 (shifts handled separately)
I_OPS = {"addi": 0, "slti": 2, "sltiu": 3, "xori": 4, "ori": 6, "andi": 7}
SHIFT_I = {"slli": (0x00, 1), "srli": (0x00, 5), "srai": (0x20, 5)}
LOADS = {"lb": (0, 1), "lh": (1, 2), "lw": (2, 4), "lbu": (4, 1), "lhu": (5, 2)}   # name -> (f3, size)
STORES = {"sb": (0, 1), "sh": (1, 2), "sw": (2, 4)}
BRANCHES = {"beq": 0, "bne": 1, "blt": 4, "bge": 5, "bltu": 6, "bgeu": 7}


def r_op(name, rd, rs1, rs2):
    f7, f3 = R_OPS[name]
    return R(f7, rs2, rs1, f3, rd)


def i_op(name, rd, rs1, imm):
    if name in SHIFT_I:
        f7, f3 = SHIFT_I[name]
        return R(f7, imm & 31, rs1, f3, rd, 0x13)
    return I(imm, rs1, I_OPS[name], rd)


def load(name, rd, rs1, off):
    return I(off, rs1, LOADS[name][0], rd, 0x03)


def store(name, rs2, rs1, off):
    return S(off, rs2, rs1, STORES[name][0])


def branch(name, rs1, rs2, off):
    return B(off, rs2, rs1, BRANCHES[name])


def lui(rd, imm20):
    return U(imm20, rd, 0x37)


def auipc(rd, imm20):
    return U(imm20, rd, 0x17)


def jal(rd, off):
    return J(off, rd)


def jalr(rd, rs1, off):
    return I(off, rs1, 0, rd, 0x67)


# ---------- Phase 3 custom instructions (docs/PHASE3_SPEC.md) ----------
# R-type, funct7 = 0. In C they are written with .insn, e.g. ".insn r 0x0B, 0, 0, a0, a1, a2".
def ema_upd(rd, rs1, rs2):
    """core L: avg = avg + ((rs1 - avg) >>> rs2[3:0]); rd = avg"""
    return R(0, rs2, rs1, 0, rd, 0x0B)


def ema_rd(rd):
    """core L: rd = avg"""
    return R(0, 0, 0, 1, rd, 0x0B)


def mac_clr():
    """core M: acc = 0"""
    return R(0, 0, 0, 0, 0, 0x2B)


def mac(rs1, rs2):
    """core M: acc = acc + rs1 * rs2 (low 32 bits)"""
    return R(0, rs2, rs1, 1, 0, 0x2B)


def mac_rd(rd):
    """core M: rd = acc"""
    return R(0, 0, 0, 2, rd, 0x2B)


# ---------- Step 28: CSR instructions and mret (core H's 3-stage core) ----------
CSR_MSTATUS, CSR_MIE, CSR_MTVEC, CSR_MSCRATCH = 0x300, 0x304, 0x305, 0x340
CSR_MEPC, CSR_MCAUSE, CSR_MIP = 0x341, 0x342, 0x344
MRET = 0x30200073


def csrrw(rd, csr, rs1):
    return I(csr, rs1, 1, rd, 0x73)


def csrrs(rd, csr, rs1):
    return I(csr, rs1, 2, rd, 0x73)


def csrrc(rd, csr, rs1):
    return I(csr, rs1, 3, rd, 0x73)


def csrrwi(rd, csr, zimm):
    return I(csr, zimm, 5, rd, 0x73)


def csrrsi(rd, csr, zimm):
    return I(csr, zimm, 6, rd, 0x73)


def csrrci(rd, csr, zimm):
    return I(csr, zimm, 7, rd, 0x73)


def mret():
    """return from the interrupt: MIE = MPIE, MPIE = 1, pc = mepc"""
    return MRET


def write_hex(path, words, n_words):
    """write a $readmemh file for a memory of n_words. Trailing zero words are left
    out to keep the files small; a final '@<last index> 00000000' line makes the
    file cover the whole range (so simulators don't warn about a short file)."""
    words = [w & M32 for w in words]
    if len(words) > n_words:
        raise ValueError(f"{len(words)} words do not fit in {n_words}")
    while words and words[-1] == 0:
        words.pop()
    with open(path, "w") as f:
        for w in words:
            f.write(f"{w:08x}\n")
        if len(words) < n_words:
            f.write(f"@{n_words - 1:x}\n00000000\n")
