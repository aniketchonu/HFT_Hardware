#!/usr/bin/env python3
"""
rv32im_iss.py - a simple RV32IM instruction-set simulator (golden model).

It runs a program one instruction at a time with no pipeline, so it says what
the answer SHOULD be. The Verilog core is checked against it: same program,
same final registers, same memory, same UART output, same MMIO writes.

Memory map follows rtl/include/mmio_map.vh (through model/hw_defs.py):
    I-BRAM  0x0000_0000  instructions only (a data load/store there is an error,
                         because in hardware the data port can't reach I-BRAM)
    D-BRAM  0x0001_0000  data
    MMIO    0xFxxx_xxxx  devices: UART TX prints, UART STATUS says "TX idle" (bit2, never
                         full), SYS_EXIT stops the program, CYCLE answers with the
                         timing model; every write is logged

Use from Python:
    iss = ISS.from_hex("build/smoke/imem.hex", "build/smoke/dmem.hex")
    result = iss.run(max_steps=100_000)
    print(result.exit_code, result.uart)

Or from the command line:
    python model/rv32im_iss.py build/smoke/imem.hex build/smoke/dmem.hex
"""
import sys
from dataclasses import dataclass, field
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hw_defs as H  # noqa: E402
from market_model import LOAD_EDGE as MARKET_LOAD_EDGE, STORE_EDGE as MARKET_STORE_EDGE  # noqa: E402
from market_model import Market, owns as market_owns  # noqa: E402
from mailbox_model import Mailbox, owns as mailbox_owns  # noqa: E402

MASK32 = 0xFFFF_FFFF
REG_NAMES = ["zero", "ra", "sp", "gp", "tp", "t0", "t1", "t2", "s0", "s1", "a0", "a1", "a2", "a3", "a4", "a5",
             "a6", "a7", "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11", "t3", "t4", "t5", "t6"]


# ---- the core's timing model (Steps 4-6) ----
# The core's cycle count is fully decided by the instruction stream:
#   cycles = instructions + 2 x (taken branches + JAL + JALR) + 1 x (MMIO loads)
#            + 33 x (DIV/DIVU/REM/REMU) + PIPE_FILL
# (from reset release to the cycle the SYS_EXIT store is in MEM). tb_core.v checks it
# exactly (check C8). The ISS uses the same model to answer cycle-counter reads, so a
# program that reads the counter gets the same value from the ISS as from the core.
PIPE_FILL = 3
TAKEN_PENALTY = 2
MMIO_READ_PENALTY = 1
DIV_PENALTY = 33              # a divide sits in EX for 34 cycles
CYCLE_READ_OFFSET = 2         # counter value = model cycles before the load + this (measured on the core)
CYCLE_CLEAR_OFFSET = 4        # after a write to CYCLE_LO (measured on the core)

# ---- Phase 3 custom instructions (docs/PHASE3_SPEC.md) ----
# Off by default: a core only runs them when its ISS is made with ema=True / mac=True.
# They take one pipeline slot like an add, so they add nothing to the timing model.
OP_CUSTOM0 = 0x0B             # core L: ema.upd (funct3 0), ema.rd (funct3 1)
OP_CUSTOM1 = 0x2B             # core M: mac.clr (funct3 0), mac (1), mac.rd (2)

# ---- core H's 3-stage core (Step 28, rtl/core3/RISCV_CPU3.v, docs/PHASE3_SPEC.md) ----
# Every number the timing model uses, for each kind of core. ISS(core3=True) picks the
# 3-stage set. Measured on the cores (tb_core C8 and the counter / market reads):
#   pipe_fill           reset release -> the SYS_EXIT store's write edge, beyond the formula
#   taken_penalty       cycles a taken branch / JAL / JALR (/ mret) costs
#   cycle_read_offset   counter value = model cycles before the load + this
#   cycle_clear_offset  a write to CYCLE_LO restarts the counter on edge model cycles + this
#   load_edge           an MMIO load sees the devices as they are after edge model cycles + this
#   store_edge          an MMIO store happens on edge model cycles + this
#   ask_edge            the edge of the cycle a load / store asks the shared RAM's arbiter
# The 3-stage core does its memory / MMIO access in WB, its 3rd stage, so its edges are
# one earlier than the 5-stage core's (MEM is the 4th stage there).
TIMING_5STAGE = {"pipe_fill": PIPE_FILL, "taken_penalty": TAKEN_PENALTY, "cycle_read_offset": CYCLE_READ_OFFSET,
                 "cycle_clear_offset": CYCLE_CLEAR_OFFSET, "load_edge": MARKET_LOAD_EDGE,
                 "store_edge": MARKET_STORE_EDGE, "ask_edge": 4}
TIMING_CORE3 = {"pipe_fill": 2, "taken_penalty": 1, "cycle_read_offset": 1, "cycle_clear_offset": 3,
                "load_edge": 2, "store_edge": 3, "ask_edge": 3}

# The interrupt (3-stage core only). An instruction leaves FD in the cycle after edge
# m - late, where m = model cycles before it and late = the cycles in m that happen only
# after it left FD: the MMIO stall and the arbiter waits of the instruction right before
# it (they happen in WB, when this one is already in EX) and its own arbiter waits. (A
# divide right before it does hold it in FD, so that counts.) It is interrupted if, in
# that cycle, the line is 1, mstatus.MIE and mie.MEIE are 1, and the instruction before
# it (in EX) is not a CSR instruction.
# Entering the handler costs TRAP_PENALTY cycle (the FD instruction becomes a bubble).
# A CSR instruction reading mip is in EX in the cycle after edge m + 1.
IRQ_EDGE = 0
MIP_EDGE = 1
TRAP_PENALTY = 1
CAUSE_MEI = 0x8000_000B
INS_MRET = 0x3020_0073
CSR_MSTATUS, CSR_MIE, CSR_MTVEC, CSR_MEPC, CSR_MCAUSE, CSR_MIP = 0x300, 0x304, 0x305, 0x341, 0x342, 0x344
MSTATUS_MIE, MSTATUS_MPIE, MIE_MEIE = 1 << 3, 1 << 7, 1 << 11


class SimError(Exception):
    pass


def is_div(ins):
    """DIV / DIVU / REM / REMU"""
    return (ins & 0x7F) == 0x33 and (ins >> 25) == 1 and ((ins >> 12) & 7) >= 4


def is_shared(addr):
    """the shared RAM (Step 14): 0xF000_1000, MEM_SHARED_BYTES long"""
    return 0 <= addr - H.ADDR_SHARED < H.MEM_SHARED_BYTES


def seg_index(addr):
    """the 8-digit display's pages (rtl/periph/seg7_pages.v): word 0..15, or None"""
    k = addr - H.ADDR_SEG
    return k // 4 if 0 <= k < 8 * H.SEG_PAGES else None


def shared_index(addr):
    if addr % 4:
        raise SimError(f"shared RAM: word accesses only (address 0x{addr:08X})")
    return (addr - H.ADDR_SHARED) // 4


def sx(value, bits):
    """sign-extend the low `bits` of value to a Python int"""
    value &= (1 << bits) - 1
    return value - (1 << bits) if value >> (bits - 1) else value


def s32(v):
    return sx(v, 32)


def load_hex_words(path):
    """read a $readmemh file (one word per line, '@addr' jumps to a word index)"""
    words, at = [], 0
    for tok in Path(path).read_text().split():
        if tok.startswith("//"):
            continue
        if tok.startswith("@"):
            at = int(tok[1:], 16)
            continue
        words += [0] * (at + 1 - len(words))
        words[at] = int(tok, 16)
        at += 1
    return words


# ---- M extension, exactly as the RISC-V spec defines the corner cases ----
def mul_ops(f3, a, b):
    sa, sb = s32(a), s32(b)
    if f3 == 0:                                  # MUL
        return (sa * sb) & MASK32
    if f3 == 1:                                  # MULH   signed x signed, high half
        return ((sa * sb) >> 32) & MASK32
    if f3 == 2:                                  # MULHSU signed x unsigned
        return ((sa * b) >> 32) & MASK32
    if f3 == 3:                                  # MULHU  unsigned x unsigned
        return ((a * b) >> 32) & MASK32
    if f3 == 4:                                  # DIV
        if b == 0:
            return MASK32                        # -1
        if sa == -(1 << 31) and sb == -1:
            return a                             # overflow: result is the dividend
        q = abs(sa) // abs(sb)
        return (q if (sa < 0) == (sb < 0) else -q) & MASK32
    if f3 == 5:                                  # DIVU
        return MASK32 if b == 0 else a // b
    if f3 == 6:                                  # REM
        if b == 0:
            return a
        if sa == -(1 << 31) and sb == -1:
            return 0
        r = abs(sa) % abs(sb)
        return (-r if sa < 0 else r) & MASK32
    if f3 == 7:                                  # REMU
        return a if b == 0 else a % b
    raise SimError("bad M funct3")


@dataclass
class RunResult:
    exit_code: int = None          # value written to SYS_EXIT (None if it never exited)
    reason: str = ""               # "exit", "ecall", "ebreak", "max_steps"
    steps: int = 0
    uart: str = ""
    mmio_writes: list = field(default_factory=list)   # (addr, value, size)
    taken: int = 0                 # taken branches + JAL + JALR (for the core's cycle count)
    mmio_reads: int = 0            # MMIO loads (each freezes the core for 1 cycle)
    divs: int = 0                  # DIV/DIVU/REM/REMU (each freezes the core for 33 cycles)
    traps: int = 0                 # interrupts taken (3-stage core; each costs TRAP_PENALTY cycles)
    regs: list = field(default_factory=list)


class ISS:
    def __init__(self, imem_words, dmem_words=(), imem_bytes=H.MEM_IMEM_BYTES, dmem_bytes=H.MEM_DMEM_BYTES,
                 ema=False, mac=False, div_penalty=DIV_PENALTY, core3=False):
        if len(imem_words) * 4 > imem_bytes:
            raise SimError(f"program is {len(imem_words) * 4} bytes, I-BRAM holds {imem_bytes}")
        if len(dmem_words) * 4 > dmem_bytes:
            raise SimError(f"data is {len(dmem_words) * 4} bytes, D-BRAM holds {dmem_bytes}")
        self.imem = list(imem_words) + [0] * (imem_bytes // 4 - len(imem_words))
        self.dmem = bytearray(dmem_bytes)
        for i, w in enumerate(dmem_words):
            self.dmem[4 * i:4 * i + 4] = (w & MASK32).to_bytes(4, "little")
        self.x = [0] * 32
        self.pc = H.MEM_IMEM_BASE
        self.csr = {}
        self.instret = 0
        self.result = RunResult()
        self.mmio_read_hook = None     # optional fn(addr) -> value or None (None: normal model)
        self.cycle_base = 0            # cycle counter model (see CYCLE_READ_OFFSET)
        self.cycle_hi = 0
        self.restarts = []             # edges where the program restarted the counter
        self.t_out = 0                 # TOUT register (no market attached: stays 0)
        self.market = None             # optional market_model.Market: feed unit + order book (Step 10)
        self.core_id = 0               # 0 L, 1 M, 2 H (Step 15: SYS CORE_ID, my lane)
        self.mailbox = Mailbox()       # messages between cores (shared by model/multi_iss.py)
        self.shared = None             # optional list of words: the shared RAM (Step 14, model/multi_iss.py)
        self.seg = [0] * (2 * H.SEG_PAGES)  # the 8-digit display's pages (core L's bus only; seg_demo)
        self.extra_cycles = 0          # cycles this core waited for the shared RAM (set by multi_iss.py)
        self.ema = ema                 # Phase 3: core L has ema.upd / ema.rd
        self.mac = mac                 # Phase 3: core M has mac.clr / mac / mac.rd
        self.div_penalty = div_penalty # extra cycles per divide (33 for the radix-2 divider)
        self.avg = 0                   # ema.* state register (0 after reset)
        self.acc = 0                   # mac.* state register (0 after reset)
        self.core3 = core3             # Step 28: core H's 3-stage core (timing, mret, the interrupt)
        self.t = TIMING_CORE3 if core3 else TIMING_5STAGE
        self.irq = None                # 3-stage core: the interrupt source, an object with
                                       # line(e) -> True/False (the line just after edge e)
        self.irq_dev = None            # tb_core's pretend interrupt device (irq_model.IrqDevice), if any
        self.last_csr = False          # the instruction just before was a CSR instruction
        self.prev_late = 0             # its MMIO stall + arbiter waits (see IRQ_EDGE)
        self.extra_seen = 0            # extra_cycles when the last instruction finished

    def attach_market(self, feed_words):
        """model the feed unit + order book too (rtl/mmio/market_regs.v), with this feed.
        One core alone (core L): cores M and H don't run, so core L may use their lanes."""
        self.market = Market(feed_words)
        self.market.bases[0] = self.counter_base
        self.market.owner_done = (lambda lane, e: lane != 0)
        return self.market

    def counter_base(self, edge):
        """the cycle counter shows edge - counter_base(edge) after that edge"""
        b = [r for r in self.restarts if r <= edge]
        return b[-1] if b else 0

    @classmethod
    def from_hex(cls, imem_hex, dmem_hex=None):
        return cls(load_hex_words(imem_hex), load_hex_words(dmem_hex) if dmem_hex else ())

    # ---------- memory ----------
    def _dmem_index(self, addr, size):
        if addr % size:
            raise SimError(f"misaligned {size}-byte access at 0x{addr:08X} (pc=0x{self.pc:08X})")
        off = addr - H.MEM_DMEM_BASE
        if 0 <= off and off + size <= len(self.dmem):
            return off
        if H.MEM_IMEM_BASE <= addr < H.MEM_IMEM_BASE + len(self.imem) * 4:
            raise SimError(f"data access to I-BRAM at 0x{addr:08X} (pc=0x{self.pc:08X}); "
                           "rodata/data must be linked into D-BRAM")
        raise SimError(f"access outside memory at 0x{addr:08X} (pc=0x{self.pc:08X})")

    def load(self, addr, size, signed):
        if (addr >> 28) == H.MMIO_PREFIX:
            if is_shared(addr) and size != 4:
                raise SimError(f"shared RAM: word accesses only (lw), pc=0x{self.pc:08X}")
            self.result.mmio_reads += 1
            return self._mmio_read(addr)
        off = self._dmem_index(addr, size)
        v = int.from_bytes(self.dmem[off:off + size], "little")
        return sx(v, 8 * size) & MASK32 if signed else v

    def store(self, addr, value, size):
        if (addr >> 28) == H.MMIO_PREFIX:
            if is_shared(addr) and size != 4:
                raise SimError(f"shared RAM: word accesses only (sw), pc=0x{self.pc:08X}")
            return self._mmio_write(addr, value, size)
        off = self._dmem_index(addr, size)
        self.dmem[off:off + size] = (value & ((1 << (8 * size)) - 1)).to_bytes(size, "little")

    def _mmio_read(self, addr):
        if self.mmio_read_hook:                        # a test can model a device (e.g. UART RX)
            v = self.mmio_read_hook(addr)
            if v is not None:
                return v & MASK32
        if addr == H.ADDR_UART + H.UART_STATUS_OFF:
            return 4                                   # bit2 TX idle: the model's TX is never full or busy
        if addr == H.ADDR_CYCLE + H.CYCLE_LO_OFF:
            v = self.model_cycles() + self.t["cycle_read_offset"] - self.cycle_base
            self.cycle_hi = (v >> 32) & MASK32
            return v & MASK32
        if addr == H.ADDR_CYCLE + H.CYCLE_HI_OFF:
            return self.cycle_hi
        if addr == H.ADDR_SYS + H.SYS_ID_OFF:
            return H.SYS_ID_VALUE
        if addr == H.ADDR_SYS + H.SYS_CORE_ID_OFF:
            return self.core_id
        if is_shared(addr):
            return self.shared[shared_index(addr)] if self.shared is not None else 0
        s = self.model_cycles() + self.t["load_edge"]
        if self.irq_dev is not None and self.irq_dev.owns(addr):
            return self.irq_dev.read(s) & MASK32
        if mailbox_owns(addr):
            return self.mailbox.read(self.core_id, addr, s) & MASK32
        if self.market is not None:
            if market_owns(addr):
                return self.market.read(addr, s, self.core_id) & MASK32
            if addr == H.ADDR_CYCLE + H.CYCLE_TIN_OFF:
                return self.market.t_in(self.core_id, s) & MASK32
            if addr == H.ADDR_CYCLE + H.CYCLE_TOUT_OFF:
                return self.market.tout[self.core_id] & MASK32
        if addr == H.ADDR_CYCLE + H.CYCLE_TOUT_OFF:
            return self.t_out & MASK32
        if self.core_id == 0 and seg_index(addr) is not None:
            return self.seg[seg_index(addr)]
        return 0

    def _mmio_write(self, addr, value, size):
        value &= MASK32
        self.result.mmio_writes.append((addr, value, size))
        if addr == H.ADDR_UART + H.UART_TX_OFF:
            self.result.uart += chr(value & 0xFF)
        elif addr == H.ADDR_CYCLE + H.CYCLE_LO_OFF:          # any write restarts the counter
            self.cycle_base = self.model_cycles() + self.t["cycle_clear_offset"] + self.store_delay()
            self.restarts.append(self.cycle_base)
        elif is_shared(addr):
            if self.shared is not None:
                self.shared[shared_index(addr)] = value
        elif self.irq_dev is not None and self.irq_dev.owns(addr):
            self.irq_dev.write(value, self.model_cycles() + self.t["store_edge"] + self.store_delay())
        elif mailbox_owns(addr):
            t = self.model_cycles() + self.t["store_edge"] + self.store_delay()
            self.mailbox.write(self.core_id, addr, value, t)
            if self.market is not None and self.mailbox.kill_at is not None:
                self.market.kill_at = self.mailbox.kill_at
        elif self.market is not None and market_owns(addr):
            t = self.model_cycles() + self.t["store_edge"] + self.store_delay()
            self.market.write(addr, value, t, self.core_id)
        elif self.core_id == 0 and seg_index(addr) is not None:
            self.seg[seg_index(addr)] = value          # the display keeps the whole word (word stores only)
        elif addr == H.ADDR_SYS + H.SYS_EXIT_OFF:
            self.result.exit_code = value
            self.result.reason = "exit"

    def model_cycles(self):
        """core cycles used by the instructions finished so far (timing model, no fill)"""
        r = self.result
        return (r.steps + self.t["taken_penalty"] * r.taken + MMIO_READ_PENALTY * r.mmio_reads
                + self.div_penalty * r.divs + TRAP_PENALTY * r.traps + self.extra_cycles)

    def core_cycles(self):
        """cycles from reset release to the SYS_EXIT store (what tb_core's C8 checks)"""
        return self.model_cycles() + self.t["pipe_fill"]

    def store_delay(self):
        """cycles a store at self.pc waits in MEM before it happens: the instruction behind
        it (pc + 4; a store never jumps) is in EX at the same time, and if that is a
        divide, the whole pipeline - the store too - waits for the divide (33 cycles)"""
        nxt = self.pc // 4 + 1
        return self.div_penalty if nxt < len(self.imem) and is_div(self.imem[nxt]) else 0

    # ---------- execution ----------
    def wr(self, rd, v):
        if rd:
            self.x[rd] = v & MASK32

    def fd_edge(self):
        """3-stage core: the instruction at self.pc leaves FD in the cycle after this edge"""
        return self.model_cycles() - self.prev_late - (self.extra_cycles - self.extra_seen)

    def take_interrupt(self):
        """3-stage core: is the instruction at self.pc interrupted? If so, enter the
        handler (mepc, mcause, mstatus) and go on at mtvec. See IRQ_EDGE above."""
        if not self.core3 or self.irq is None or self.last_csr:
            return False
        ms = self.csr.get(CSR_MSTATUS, 0)
        if not (ms & MSTATUS_MIE and self.csr.get(CSR_MIE, 0) & MIE_MEIE):
            return False
        if not self.irq.line(self.fd_edge() + IRQ_EDGE):
            return False
        self.csr[CSR_MEPC] = self.pc
        self.csr[CSR_MCAUSE] = CAUSE_MEI
        ms = (ms & ~(MSTATUS_MIE | MSTATUS_MPIE)) | (MSTATUS_MPIE if ms & MSTATUS_MIE else 0)
        self.csr[CSR_MSTATUS] = ms & MASK32
        self.pc = self.csr.get(CSR_MTVEC, 0) & ~3 & MASK32
        self.result.traps += 1
        return True

    def step(self):
        self.take_interrupt()
        mmio_before = self.result.mmio_reads
        waits = self.extra_cycles - self.extra_seen     # this instruction's own arbiter waits
        pc = self.pc
        if pc % 4 or not (0 <= pc < len(self.imem) * 4):
            raise SimError(f"bad pc 0x{pc:08X}")
        ins = self.imem[pc // 4]
        op = ins & 0x7F
        rd = (ins >> 7) & 0x1F
        f3 = (ins >> 12) & 7
        rs1 = (ins >> 15) & 0x1F
        rs2 = (ins >> 20) & 0x1F
        f7 = ins >> 25
        a, b = self.x[rs1], self.x[rs2]
        imm_i = sx(ins >> 20, 12)
        imm_s = sx(((ins >> 25) << 5) | ((ins >> 7) & 0x1F), 12)
        imm_b = sx((((ins >> 31) & 1) << 12) | (((ins >> 7) & 1) << 11) | (((ins >> 25) & 0x3F) << 5)
                   | (((ins >> 8) & 0xF) << 1), 13)
        imm_u = ins & 0xFFFFF000
        imm_j = sx((((ins >> 31) & 1) << 20) | (((ins >> 12) & 0xFF) << 12) | (((ins >> 20) & 1) << 11)
                   | (((ins >> 21) & 0x3FF) << 1), 21)
        next_pc = (pc + 4) & MASK32

        if op == 0x37:                                     # LUI
            self.wr(rd, imm_u)
        elif op == 0x17:                                   # AUIPC
            self.wr(rd, pc + imm_u)
        elif op == 0x6F:                                   # JAL
            self.wr(rd, pc + 4)
            next_pc = (pc + imm_j) & MASK32
        elif op == 0x67 and f3 == 0:                       # JALR
            next_pc = (a + imm_i) & ~1 & MASK32
            self.wr(rd, pc + 4)
        elif op == 0x63:                                   # branches
            taken = {0: a == b, 1: a != b, 4: s32(a) < s32(b), 5: s32(a) >= s32(b),
                     6: a < b, 7: a >= b}.get(f3)
            if taken is None:
                raise SimError(f"illegal branch at 0x{pc:08X}")
            if taken:
                next_pc = (pc + imm_b) & MASK32
        elif op == 0x03:                                   # loads
            size, signed = {0: (1, True), 1: (2, True), 2: (4, False), 4: (1, False), 5: (2, False)}.get(f3, (0, 0))
            if not size:
                raise SimError(f"illegal load at 0x{pc:08X}")
            self.wr(rd, self.load((a + imm_i) & MASK32, size, signed))
        elif op == 0x23:                                   # stores
            size = {0: 1, 1: 2, 2: 4}.get(f3)
            if not size:
                raise SimError(f"illegal store at 0x{pc:08X}")
            self.store((a + imm_s) & MASK32, b, size)
        elif op == 0x13:                                   # OP-IMM
            sh = rs2
            if f3 == 0:
                v = a + imm_i
            elif f3 == 2:
                v = int(s32(a) < imm_i)
            elif f3 == 3:
                v = int(a < (imm_i & MASK32))
            elif f3 == 4:
                v = a ^ (imm_i & MASK32)
            elif f3 == 6:
                v = a | (imm_i & MASK32)
            elif f3 == 7:
                v = a & (imm_i & MASK32)
            elif f3 == 1 and f7 == 0:
                v = a << sh
            elif f3 == 5 and f7 == 0:
                v = a >> sh
            elif f3 == 5 and f7 == 0x20:
                v = s32(a) >> sh
            else:
                raise SimError(f"illegal OP-IMM at 0x{pc:08X}")
            self.wr(rd, v)
        elif op == 0x33:                                   # OP and M
            if f7 == 1:
                v = mul_ops(f3, a, b)
                if f3 >= 4:
                    self.result.divs += 1                  # DIV/DIVU/REM/REMU: fixed extra cycles in the core
            elif f7 in (0, 0x20):
                sh = b & 31
                v = {(0, 0): a + b, (0, 0x20): a - b, (1, 0): a << sh, (2, 0): int(s32(a) < s32(b)),
                     (3, 0): int(a < b), (4, 0): a ^ b, (5, 0): a >> sh, (5, 0x20): s32(a) >> sh,
                     (6, 0): a | b, (7, 0): a & b}.get((f3, f7))
                if v is None:
                    raise SimError(f"illegal OP at 0x{pc:08X}")
            else:
                raise SimError(f"illegal OP at 0x{pc:08X}")
            self.wr(rd, v)
        elif op == OP_CUSTOM0 and self.ema and f7 == 0 and f3 in (0, 1):   # Phase 3, core L
            if f3 == 0:                                    # ema.upd rd, rs1, rs2
                k = b & 15
                self.avg = (self.avg + (s32((a - self.avg) & MASK32) >> k)) & MASK32
            self.wr(rd, self.avg)                          # ema.upd: the new avg; ema.rd: avg
        elif op == OP_CUSTOM1 and self.mac and f7 == 0 and f3 in (0, 1, 2):  # Phase 3, core M
            if f3 == 0:                                    # mac.clr
                self.acc = 0
            elif f3 == 1:                                  # mac rs1, rs2 (low 32 bits, wraps)
                self.acc = (self.acc + a * b) & MASK32
            else:                                          # mac.rd rd
                self.wr(rd, self.acc)
        elif op == 0x0F:                                   # FENCE: nothing to do here
            pass
        elif op == 0x73:                                   # SYSTEM
            if self.core3 and ins == INS_MRET:            # Step 28: back from the interrupt
                next_pc = self.csr.get(CSR_MEPC, 0) & ~3 & MASK32
                ms = self.csr.get(CSR_MSTATUS, 0)
                ms = (ms & ~MSTATUS_MIE) | (MSTATUS_MIE if ms & MSTATUS_MPIE else 0) | MSTATUS_MPIE
                self.csr[CSR_MSTATUS] = ms & MASK32
            elif ins == 0x00000073:
                self.result.reason = "ecall"
            elif ins == 0x00100073:
                self.result.reason = "ebreak"
            elif f3 in (1, 2, 3, 5, 6, 7):                 # CSRRW/S/C (+I)
                csr = ins >> 20
                old = self._csr_read(csr)
                src = rs1 if f3 >= 5 else a
                if f3 in (1, 5):
                    new = src
                elif f3 in (2, 6):
                    new = old | src
                else:
                    new = old & ~src
                if not (f3 in (2, 3, 6, 7) and rs1 == 0):
                    self.csr[csr] = new & MASK32
                self.wr(rd, old)
            else:
                raise SimError(f"illegal SYSTEM at 0x{pc:08X}")
        else:
            raise SimError(f"illegal instruction 0x{ins:08X} at 0x{pc:08X}")

        if op in (0x6F, 0x67) or (op == 0x63 and taken) or (self.core3 and ins == INS_MRET):
            self.result.taken += 1                         # the core flushes 2 instructions here (3-stage: 1)
        self.last_csr = op == 0x73 and f3 in (1, 2, 3, 5, 6, 7)
        self.prev_late = MMIO_READ_PENALTY * (self.result.mmio_reads - mmio_before) + waits
        self.extra_seen = self.extra_cycles
        self.pc = next_pc
        self.instret += 1

    def _csr_read(self, csr):
        if self.core3 and csr == CSR_MIP:  # mip: bit 11 = the interrupt line right now
            line = self.irq is not None and self.irq.line(self.model_cycles() + MIP_EDGE)
            return MIE_MEIE if line else 0
        if csr in (0xC00, 0xB00):          # cycle / mcycle (the model counts instructions)
            return self.instret & MASK32
        if csr in (0xC02, 0xB02):          # instret / minstret
            return self.instret & MASK32
        return self.csr.get(csr, 0)

    def run(self, max_steps=1_000_000):
        while self.result.steps < max_steps:
            self.step()
            self.result.steps += 1
            if self.result.reason:
                break
        else:
            self.result.reason = "max_steps"
        self.result.regs = list(self.x)
        return self.result


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(1)
    iss = ISS.from_hex(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else None)
    r = iss.run()
    print(r.uart, end="" if r.uart.endswith("\n") else "\n")
    print(f"[iss] stopped: {r.reason}, exit_code={r.exit_code}, instructions={r.steps}")
    for i in range(0, 32, 4):
        print("  " + "  ".join(f"{REG_NAMES[j]:>4}={r.regs[j]:08X}" for j in range(i, i + 4)))


if __name__ == "__main__":
    main()
