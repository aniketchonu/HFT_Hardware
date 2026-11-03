"""
gen_core_vectors.py - makes the programs that tb/core/tb_core.v runs on the
Verilog core, and the answers the core must give (from the Python ISS).

    python model/gen_core_vectors.py               # all suites
    python model/gen_core_vectors.py --n 60 --seed 7

Writes, under tb/vectors/core/:
    <program>/imem.hex       the program (4096 words, I-BRAM image)
    <program>/dmem.hex       starting D-BRAM contents (4096 words)
    <program>/exp_regs.hex   x0..x31 at the end (from the ISS)
    <program>/exp_dmem.hex   D-BRAM at the end
    <program>/exp_mmio.txt   every MMIO write in order: "addr size data"
    directed.lst / random.lst / all.lst / smoke.lst / bench.lst / soc.lst
                             which programs each suite runs + cycle limit

Suites:
    directed  hand-written programs, one per pipeline danger (load-use, forwarding,
              flushes, x0, byte/half access, MUL, MMIO stall, store->load, loops)
    random    random programs with a fixed seed, biased so that instructions use the
              results of the last few instructions (that's where pipelines break).
              Includes CSR instructions on mstatus/mtvec/mepc/mcause and branches /
              jumps to the very next instruction.
    smoke     the C program sw/programs/smoke, compiled. The saved copy is used;
              --rebuild-c recompiles it (needs a RISC-V compiler).
    bench     the 5 C benchmarks, sw/programs/benchmarks (add, sub, sort, fib, xor;
              Step 7). Saved copy used, like smoke.
    all       directed + random together (the freeze test runs this one)
    custom_l  Phase 3 (docs/PHASE3_SPEC.md): directed + random programs with ema.upd /
              ema.rd, answers from an ISS made with ema=True. Only for a core built
              with the EMA unit (core L); a plain core turns them into NOPs.
    custom_m  the same for mac.clr / mac / mac.rd (ISS with mac=True and core M's
              radix-4 divide cost)
    custom_lm custom_l + custom_m (the freeze test, which does not check exact cycles)
    r4        programs that divide (directed div and cycle_read, smoke, 10 random) with
              core M's radix-4 divide cost (17 extra cycles instead of 33)
    core3     Step 28, core H's 3-stage core (rtl/core3): the directed programs, 10
              random and smoke, with the 3-stage core's timing (h3_* folders)
    irq       Step 28: the interrupt on the 3-stage core. Hand-written programs with a
              handler; tb_core's pretend interrupt device raises the line on the edges
              in each folder's irq_at.txt (model/irq_model.py has the same device)
    soc       programs for the full-system test tb_soc (real UART and counter):
              soc_echo (receive bytes, send them back + 1), cycle_read, smoke,
              board_check (the program for the board, sw/programs/board_check),
              benchmarks, market_probe and book_demo (feed unit + order book, Step 10),
              lanes_check (one core watching the three lanes, Step 13), tri_hello
              (all three cores, Step 15), lane_demo2 (the lanes in software and on
              the lane hardware, Step 23), lane_demo (each core trades its own lane,
              Step 16); the last five get the demo feed
              tb/vectors/feed/feed.hex. The list's third column says which cores
              run (1 = core L alone, 7 = all three)
    soc_h3    Step 28: the same for the system with core H = the 3-stage core
              (hft_soc CORE_H_KIND = 1): lane_demo3 (lane H polling vs the interrupt)

The expected answers always come from the ISS. For the C programs, the saved program
(imem.hex / dmem.hex) is re-run on the ISS every time, so its answers stay right
when the timing model or the ISS changes, without recompiling anything.
The C programs check themselves; if one of them ends with a non-zero exit code on
the ISS (a failed self-check), this script stops with an error, so a broken program
or library can't become the "expected" answer.
"""
import argparse
import random
import shutil
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hw_defs as H                                   # noqa: E402
from rv32_asm import (R_OPS, I_OPS, SHIFT_I, LOADS, STORES, BRANCHES, NOP, I,   # noqa: E402
                      r_op, i_op, load, store, branch, lui, auipc, jal, jalr, li, write_hex)
from rv32_asm import ema_upd, ema_rd, mac_clr, mac, mac_rd                         # noqa: E402
from rv32_asm import (csrrw, csrrs, csrrc, csrrsi, csrrci, mret, CSR_MSTATUS, CSR_MIE,  # noqa: E402
                      CSR_MTVEC, CSR_MEPC, CSR_MCAUSE, CSR_MIP, CSR_MSCRATCH)
from irq_model import IrqDevice                                                     # noqa: E402
from rv32im_iss import ISS, load_hex_words, MMIO_READ_PENALTY  # noqa: E402
from multi_iss import TriCore                                            # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "tb/vectors/core"
IWORDS = H.MEM_IMEM_BYTES // 4
DWORDS = H.MEM_DMEM_BYTES // 4
MMIO = 30      # x30 holds 0xF000_0000 in every generated program
MMIO_BASE = H.MMIO_PREFIX << 28
DBASE = 31     # x31 holds 0x0001_0000 (start of D-BRAM)
LOOPC = 29     # x29 is the loop counter in random programs
EXIT_OFF = H.ADDR_SYS + H.SYS_EXIT_OFF - MMIO_BASE     # 0xF0
ID_OFF = H.ADDR_SYS + H.SYS_ID_OFF - MMIO_BASE         # 0xF4
STATUS_OFF = H.ADDR_UART + H.UART_STATUS_OFF - MMIO_BASE
TX_OFF = H.ADDR_UART + H.UART_TX_OFF - MMIO_BASE
RX_OFF = H.ADDR_UART + H.UART_RX_OFF - MMIO_BASE
LO_OFF = H.ADDR_CYCLE + H.CYCLE_LO_OFF - MMIO_BASE
HI_OFF = H.ADDR_CYCLE + H.CYCLE_HI_OFF - MMIO_BASE

NO_DIV = [n for n in R_OPS if n not in ("div", "divu", "rem", "remu")]

# the cores' timing models live in rv32im_iss.py (TIMING_5STAGE, TIMING_CORE3, ...)


# Phase 3: core M has the radix-4 divider (rtl/core/Div_R4.v): a divide sits in EX for
# 18 cycles instead of 34. hft_soc.v builds the cores this way, so the three-core model
# (and the custom_m / r4 suites) use the same options.
R4_DIV_PENALTY = 17
CORE_OPTS = [{"ema": True}, {"mac": True, "div_penalty": R4_DIV_PENALTY}, {}]      # cores L, M, H
# Step 28: core H's 3-stage core (rtl/core3/RISCV_CPU3.v). hft_soc.v builds it for core H
# with CORE_H_KIND = 1; the default (0) keeps the 5-stage core, so CORE_OPTS stays as it is
# and the 3-stage core has its own suites and its own system build.
CORE3_OPTS = {"core3": True}
CORE_OPTS_H3 = CORE_OPTS[:2] + [CORE3_OPTS]


def prologue():
    return li(MMIO, MMIO_BASE) + li(DBASE, H.MEM_DMEM_BASE)


def epilogue(exit_reg=0):
    """write exit_reg to SYS_EXIT, then spin (the core keeps fetching; nothing changes)"""
    return [store("sw", exit_reg, MMIO, EXIT_OFF), jal(0, 0)]


# ============================================================================
# writing one program + its expected results
# ============================================================================
def emit(name, prog, dmem=(), max_steps=200_000, rx_bytes=None, must_pass=False, feed=None, opts=None,
         irq_at=None):
    """run prog on the ISS and write the vector folder. Returns the cycle limit.
    rx_bytes: bytes the UART receives (soc tests); the ISS models RX with them.
    must_pass: the program checks itself (C programs); exit code must be 0.
    feed: market feed words: the ISS models the feed unit + order book (Step 10), and
    the folder gets feed.hex (loaded into the feed memory by tb_soc / the board build)
    and check_dmem (tb_soc also compares all of D-BRAM with the model).
    opts: ISS options for a Phase 3 core, e.g. {"ema": True} (docs/PHASE3_SPEC.md).
    irq_at: (3-stage core, Step 28) edges on which tb_core's pretend interrupt device sees
    a jump; written to irq_at.txt, and the ISS gets the same device."""
    iss = ISS(prog, dmem, **(opts or {}))
    if irq_at is not None:
        iss.irq_dev = IrqDevice(irq_at)
        iss.irq = iss.irq_dev
    if feed is not None:
        iss.attach_market(feed)
    if rx_bytes is not None:
        pending = list(rx_bytes)
        tx_before_rx = []                              # bytes printed before the first RX read

        def rx_model(addr):
            if addr == H.ADDR_UART + H.UART_STATUS_OFF:
                # bit1: a byte is waiting; bit2: TX idle (the model's TX is never full or busy)
                return (2 if pending else 0) | 4
            if addr == H.ADDR_UART + H.UART_RX_OFF:
                if not tx_before_rx:
                    tx_before_rx.append(len(iss.result.uart))
                return pending.pop(0) if pending else 0
            return None
        iss.mmio_read_hook = rx_model
    r = iss.run(max_steps)
    if r.reason != "exit":
        raise SystemExit(f"{name}: the ISS stopped with '{r.reason}' instead of SYS_EXIT - generator bug")
    if must_pass and r.exit_code != 0:
        raise SystemExit(f"{name}: the program's own checks failed on the ISS (exit code {r.exit_code}).\n"
                         f"What it printed:\n{r.uart}")
    d = OUT / name
    d.mkdir(parents=True, exist_ok=True)
    write_hex(d / "imem.hex", prog, IWORDS)
    write_hex(d / "dmem.hex", dmem, DWORDS)
    write_hex(d / "exp_regs.hex", r.regs, 32)
    write_hex(d / "exp_dmem.hex", [int.from_bytes(iss.dmem[4 * i:4 * i + 4], "little") for i in range(DWORDS)],
              DWORDS)
    with open(d / "exp_mmio.txt", "w") as f:
        for addr, value, size in r.mmio_writes:
            f.write(f"{addr:08x} {size:x} {value:08x}\n")
    write_cycles(d, r, iss)
    for f in ("feed.hex", "check_dmem", "irq_at.txt", "exp_seg.hex"):
        if (d / f).exists():
            (d / f).unlink()
    if feed is not None:
        with open(d / "feed.hex", "w", newline="\n") as f:
            f.writelines(f"{w:016X}\n" for w in feed)
        (d / "check_dmem").write_text("tb_soc compares all of D-BRAM with exp_dmem.hex for this program\n")
    if rx_bytes is not None:
        write_hex(d / "rx_bytes.hex", list(rx_bytes) + [0x100], 256)   # 0x100 marks the end
        # the sender waits until this many bytes came out of TX (the program is then
        # ready to receive; the board has a 1-byte RX register, so earlier bytes would be lost)
        (d / "rx_wait.txt").write_text(f"{tx_before_rx[0] if tx_before_rx else 0}\n")
    if any(iss.seg):                    # it wrote the 8-digit display (seg_demo): tb_soc S6 checks it
        write_hex(d / "exp_seg.hex", iss.seg, len(iss.seg))
    if irq_at is not None:
        (d / "irq_at.txt").write_text("".join(f"{e}\n" for e in sorted(irq_at)))
    return 2 * iss.core_cycles() + 200      # cycle limit: twice the exact count (room for random freezes)


def write_cycles(d, r, iss):
    """exp_cycles.txt: the exact cycle count (tb_core C8), the MMIO loads (C9), and how
    the count is made up (the timing model of that kind of core, rv32im_iss.py)"""
    t = iss.t
    with open(d / "exp_cycles.txt", "w") as f:
        f.write(f"{iss.core_cycles()}\n")
        f.write(f"{r.mmio_reads}\n")
        f.write(f"# {r.steps} instructions + {t['taken_penalty']} x {r.taken} taken branches/jumps"
                f" + {MMIO_READ_PENALTY} x {r.mmio_reads} MMIO reads + {iss.div_penalty} x {r.divs} divides"
                + (f" + 1 x {r.traps} interrupts" if iss.core3 else "")
                + f" + {t['pipe_fill']} pipeline fill\n")


def write_list(suite, entries):
    """one line per program: "name cycle_limit"; the soc list adds the cores that run
    (bit 0 L, 1 M, 2 H; Step 15)"""
    with open(OUT / f"{suite}.lst", "w") as f:
        for e in entries:
            extra = f" {e[2] if len(e) > 2 else 1}" if suite.startswith("soc") else ""
            f.write(f"{e[0]} {e[1]}{extra}\n")


# ============================================================================
# directed programs: each one aims at one way a pipeline goes wrong
# ============================================================================
def d_load_use():
    """a load followed IMMEDIATELY by an instruction that needs the loaded value,
    for every load type and every way the value can be used"""
    p = prologue()
    data = [0x8081_F2F3, 0x1234_5678, 0xFFFF_0000, 0x0000_0040]
    for name in LOADS:
        p += [load(name, 5, DBASE, 0), r_op("add", 6, 5, 5)]               # use as rs1+rs2
        p += [load(name, 7, DBASE, 4), r_op("sub", 8, 0, 7)]               # use as rs2 only
        p += [load(name, 9, DBASE, 8), store("sw", 9, DBASE, 0x100)]       # use as store data
        p += [load("lw", 10, DBASE, 12), r_op("add", 10, 10, DBASE),       # use as an address
              load(name, 11, 10, 0x40 - 0x40)]
        p += [load(name, 12, DBASE, 0), branch("bne", 12, 0, 8), i_op("addi", 13, 0, 99),  # branch on it
              i_op("addi", 14, 14, 1)]
        p += [store("sw", 6, DBASE, 0x104), store("sw", 8, DBASE, 0x108), store("sw", 11, DBASE, 0x10C),
              store("sw", 13, DBASE, 0x110)]
    return p + epilogue(14), data


def d_forwarding():
    """chains where each instruction needs the one right before it (EX->EX),
    two before (MEM->EX) and three before (WB->ID)"""
    p = prologue() + li(1, 0x0000_0007) + li(2, 0xFFFF_FFF0)
    p += [r_op("add", 3, 1, 2), r_op("add", 4, 3, 3), r_op("xor", 5, 4, 3)]           # distance 1
    p += [r_op("sub", 6, 1, 2), NOP, r_op("or", 7, 6, 1)]                              # distance 2
    p += [r_op("and", 8, 2, 1), NOP, NOP, r_op("sll", 9, 8, 1)]                        # distance 3
    p += [r_op("add", 10, 1, 1), r_op("add", 10, 10, 1), r_op("add", 10, 10, 10)]      # same rd twice
    p += [r_op("sub", 11, 10, 9), r_op("mul", 12, 11, 11), r_op("mulh", 13, 12, 2)]
    p += [i_op("addi", 14, 0, 5), i_op("addi", 14, 0, 6), r_op("add", 15, 14, 14)]     # newest value wins
    p += [i_op("slli", 16, 15, 3), i_op("srai", 17, 16, 1), i_op("sltiu", 18, 17, 100)]
    p += [store("sw", 15, DBASE, 0), load("lw", 19, DBASE, 0), r_op("add", 20, 19, 15)]
    p += [lui(21, 0x80000), i_op("srai", 22, 21, 31), r_op("sltu", 23, 0, 22)]
    return p + epilogue(23), []


def d_branch_flush():
    """taken branches / jumps must throw away the instructions behind them.
    Each wrong-path instruction would set a 'poison' register; at the end the
    poison registers must still be 0 (and the ISS agrees)."""
    p = prologue() + li(1, 5) + li(2, -3 & 0xFFFFFFFF)
    for name in BRANCHES:
        # condition picked so that the branch is taken: beq 1,1  bne 1,2  blt 2,1  bge 1,2  bltu 1,2  bgeu 2,1
        a, b = {"beq": (1, 1), "bne": (1, 2), "blt": (2, 1), "bge": (1, 2), "bltu": (1, 2), "bgeu": (2, 1)}[name]
        p += [branch(name, a, b, 12), i_op("addi", 20, 20, 1), i_op("addi", 21, 21, 1), i_op("addi", 3, 3, 1)]
        # and a compare that must NOT be taken: the next instructions do run
        a, b = {"beq": (1, 2), "bne": (1, 1), "blt": (1, 2), "bge": (2, 1), "bltu": (2, 1), "bgeu": (1, 2)}[name]
        p += [branch(name, a, b, 8), i_op("addi", 4, 4, 1), i_op("addi", 5, 5, 1)]
    p += [jal(6, 12), i_op("addi", 22, 22, 1), i_op("addi", 23, 23, 1), i_op("addi", 7, 6, 0)]
    # back-to-back taken branches
    p += [branch("beq", 0, 0, 8), i_op("addi", 24, 24, 1), branch("beq", 0, 0, 8), i_op("addi", 24, 24, 1)]
    return p + epilogue(3), []


def d_jal_jalr():
    """calls and returns: link register used right away, jalr target with bit 0 set
    (must be cleared), jalr whose base was just loaded / just computed"""
    p = prologue()
    # main: call f1 twice, f1 doubles a0
    base = len(p)
    p += [i_op("addi", 10, 0, 3)]                       # 0  a0 = 3
    p += [jal(1, 4 * 7)]                                # 1  call f1 (at +7 words)
    p += [jal(1, 4 * 6)]                                # 2  call f1 again
    p += [r_op("add", 11, 1, 0)]                        # 3  use ra right after return
    p += [auipc(5, 0), jalr(6, 5, 4 * 3 + 1)]           # 4,5 jump over 1 word, odd target -> cleared
    p += [i_op("addi", 20, 0, 1)]                       # 6  skipped
    p += [jal(0, 4 * 3)]                                # 7  skip f1 body
    # f1 at word base+8: a0 = a0 + a0, return
    p += [r_op("add", 10, 10, 10), jalr(0, 1, 0)]       # 8,9
    # load a code address from memory and jump through it
    after = len(p)
    target_word = after + 5
    p += li(7, 4 * target_word)                         # address of the 'landing' word
    p += [store("sw", 7, DBASE, 0), load("lw", 8, DBASE, 0), jalr(9, 8, 0)]   # load -> jalr (load-use)
    assert len(p) == target_word
    p += [i_op("addi", 12, 9, 0)]                       # landing: use link value
    assert p[base + 1] == jal(1, 4 * 7)
    return p + epilogue(10), []


def d_x0():
    """x0 is always 0: writes to it are dropped and must never be forwarded"""
    p = prologue() + li(1, 0x55)
    p += [i_op("addi", 0, 0, 77), r_op("add", 2, 0, 0)]           # write x0, use x0 next cycle
    p += [r_op("add", 0, 1, 1), NOP, r_op("add", 3, 0, 1)]        # distance 2
    p += [load("lw", 0, DBASE, 0), r_op("add", 4, 0, 1)]          # load into x0 then use
    p += [lui(0, 0x12345), jal(0, 8), i_op("addi", 5, 0, 9), r_op("or", 6, 0, 1)]
    p += [store("sw", 0, DBASE, 4)]                               # store x0 -> 0
    return p + epilogue(4), [0xDEADBEEF, 0xCAFEF00D]


def d_byte_half():
    """sb/sh to every byte / half position, then every load type from every position"""
    p = prologue() + li(1, 0x8899_AABB) + li(2, 0x0000_7F80)
    for off in range(4):
        p += [store("sb", 1 if off % 2 else 2, DBASE, 0x10 + off)]
        p += [i_op("srli", 1, 1, 8)]
    for off in (0, 2):
        p += [store("sh", 2, DBASE, 0x20 + off), store("sh", 1, DBASE, 0x24 + off)]
    rd = 3
    for name, (_, size) in LOADS.items():
        for off in range(0, 4, size):
            p += [load(name, rd, DBASE, 0x40 + off)]
            p += [store("sw", rd, DBASE, 0x100 + 4 * (rd - 3))]
            rd = rd + 1 if rd < 28 else 3
    data = [0] * 16 + [0x80FF_7F01]          # word 0x40: bytes 01 7F FF 80
    return p + epilogue(0), data


def d_mul():
    """MUL / MULH / MULHSU / MULHU on edge values, with results used right away"""
    vals = [0, 1, 0xFFFFFFFF, 0x80000000, 0x7FFFFFFF, 0x0001_0000, 0xFFFF_0001, 12345]
    p = prologue()
    k = 0
    for a in vals:
        for b in vals[::3]:
            p += li(1, a) + li(2, b)
            for op in ("mul", "mulh", "mulhsu", "mulhu"):
                p += [r_op(op, 3, 1, 2), store("sw", 3, DBASE, 4 * k)]
                k += 1
    p += li(1, 7) + [r_op("mul", 4, 1, 1), r_op("mul", 4, 4, 1), r_op("mul", 4, 4, 4)]   # chain
    return p + epilogue(4), []


def d_mmio():
    """MMIO reads stall the pipeline for a cycle; check every neighbour of an MMIO access"""
    p = prologue()
    p += [load("lw", 1, MMIO, ID_OFF), r_op("add", 2, 1, 1)]                      # read -> use at once
    p += [load("lw", 3, MMIO, ID_OFF), load("lw", 4, MMIO, STATUS_OFF)]           # two reads back to back
    p += [load("lw", 5, MMIO, ID_OFF), load("lw", 6, DBASE, 0)]                   # MMIO read -> D-BRAM read
    p += [load("lw", 7, DBASE, 4), load("lw", 8, MMIO, ID_OFF)]                   # D-BRAM read -> MMIO read
    p += [store("sw", 1, MMIO, TX_OFF), load("lw", 9, DBASE, 8)]                  # MMIO write -> D-BRAM read
    p += [store("sb", 2, MMIO, TX_OFF), load("lw", 10, MMIO, ID_OFF)]             # MMIO write -> MMIO read
    p += [load("lw", 11, MMIO, ID_OFF), store("sw", 11, DBASE, 0x20)]            # MMIO read -> store it
    p += [load("lw", 12, MMIO, ID_OFF), branch("beq", 12, 1, 8), i_op("addi", 13, 0, 1)]   # branch on it
    for ch in b"MMIO ok\n":
        p += [i_op("addi", 14, 0, ch), store("sb", 14, MMIO, TX_OFF)]
    return p + epilogue(13), [0x1111_1111, 0x2222_2222, 0x3333_3333]


def d_store_load():
    """a store and then a load of the same address right after it (and smaller pieces of it)"""
    p = prologue() + li(1, 0xA1B2_C3D4)
    p += [store("sw", 1, DBASE, 0), load("lw", 2, DBASE, 0)]
    p += [store("sb", 0, DBASE, 1), load("lw", 3, DBASE, 0)]
    p += [store("sh", 1, DBASE, 2), load("lhu", 4, DBASE, 2), load("lb", 5, DBASE, 3)]
    p += [store("sw", 1, DBASE, 8), store("sw", 2, DBASE, 8), load("lw", 6, DBASE, 8)]   # last store wins
    p += [load("lw", 7, DBASE, 0), store("sw", 7, DBASE, 12)]                            # load -> store data
    return p + epilogue(6), []


def d_loop():
    """a counted loop (backward branch) 50 times, summing; exercises the branch predictor"""
    p = prologue() + [i_op("addi", 1, 0, 50), i_op("addi", 2, 0, 0)]
    top = len(p)
    p += [r_op("add", 2, 2, 1), load("lw", 3, DBASE, 0), r_op("add", 3, 3, 1), store("sw", 3, DBASE, 0),
          i_op("addi", 1, 1, -1)]
    p += [branch("bne", 1, 0, 4 * (top - len(p)))]
    # nested: 6 x 7
    p += [i_op("addi", 4, 0, 6), i_op("addi", 6, 0, 0)]
    outer = len(p)
    p += [i_op("addi", 5, 0, 7)]
    inner = len(p)
    p += [i_op("addi", 6, 6, 1), i_op("addi", 5, 5, -1)]
    p += [branch("bne", 5, 0, 4 * (inner - len(p)))]          # offset from the branch itself
    p += [i_op("addi", 4, 4, -1)]
    p += [branch("bne", 4, 0, 4 * (outer - len(p)))]
    return p + epilogue(6), [1000]


CSR_RW = [0x300, 0x305, 0x341, 0x342]           # mstatus, mtvec, mepc, mcause
CSR_CYCLE, CSR_INSTRET = 0xC00, 0xC02


def csr(addr, f3, rd, rs1_or_zimm):
    """CSRRW=1 CSRRS=2 CSRRC=3, +4 for the immediate (zimm) forms"""
    return I(addr, rs1_or_zimm, f3, rd, 0x73)


def d_div():
    """DIV/DIVU/REM/REMU: spec corner cases, operands that were just computed or
    loaded, results used right away, divides back to back and next to MMIO reads,
    stores and branches"""
    INT_MIN, M1 = 0x80000000, 0xFFFFFFFF
    cases = [(100, 7), (0xFFFFFF9C, 7), (100, 0xFFFFFFF9), (0xFFFFFF9C, 0xFFFFFFF9),   # 100/7 with signs
             (5, 0), (0xFFFFFFFB, 0), (0, 0),                                       # divide by zero
             (INT_MIN, M1), (INT_MIN, 1), (INT_MIN, INT_MIN), (M1, M1), (M1, 1),    # overflow / extremes
             (0x7FFFFFFF, 2), (1, 0x7FFFFFFF), (12345678, 1000), (0xDEADBEEF, 0x1234)]
    p = prologue()
    k = 0
    for a, b in cases:
        p += li(1, a) + li(2, b)
        for op in ("div", "divu", "rem", "remu"):
            p += [r_op(op, 3, 1, 2), store("sw", 3, DBASE, 4 * k)]   # result stored right away
            k += 1
    p += li(4, 1000) + [i_op("addi", 5, 0, 7)]
    p += [r_op("div", 6, 4, 5), r_op("rem", 7, 4, 5), r_op("divu", 8, 6, 7)]      # back to back, chained
    p += [r_op("add", 9, 4, 5), r_op("div", 10, 9, 5)]                             # operand from previous instr
    p += [load("lw", 11, DBASE, 0), r_op("divu", 12, 11, 5)]                       # operand from a load
    p += [r_op("rem", 13, 4, 5), branch("bne", 13, 0, 8), i_op("addi", 14, 0, 1)]  # branch on the result
    p += [load("lw", 15, MMIO, ID_OFF), r_op("remu", 16, 15, 5)]                   # MMIO read then divide
    p += [r_op("div", 17, 4, 5), load("lw", 18, MMIO, ID_OFF)]                     # divide then MMIO read
    p += [r_op("div", 19, 4, 5), store("sb", 19, MMIO, TX_OFF)]                    # divide then UART write
    p += [r_op("div", 0, 4, 5), r_op("add", 20, 0, 0)]                             # divide into x0
    return p + epilogue(16), []


def d_cycle_read():
    """reads of the cycle counter: back to back, around plain instructions, a taken
    branch and a divide, HI latch, and a restart (write to LO). The ISS answers counter
    reads with the timing model, so every value must match the core exactly. Also a
    restart (store) with a divide right behind it."""
    p = prologue()
    p += [load("lw", 1, MMIO, LO_OFF), load("lw", 2, MMIO, LO_OFF)]                  # back to back
    p += [i_op("addi", 9, 9, 1)] * 5 + [load("lw", 3, MMIO, LO_OFF)]                  # 5 plain instructions
    p += [branch("beq", 0, 0, 8), NOP, i_op("addi", 10, 0, 7)]                        # taken branch
    p += [r_op("div", 11, 10, 10), load("lw", 4, MMIO, LO_OFF), load("lw", 5, MMIO, HI_OFF)]   # divide, HI
    p += [store("sw", 0, MMIO, LO_OFF), load("lw", 6, MMIO, LO_OFF)]                  # restart, read
    p += [NOP, NOP, NOP, load("lw", 7, MMIO, LO_OFF)]
    # a restart with a divide right behind it: the store waits in MEM for the divide
    # (Step 14), so the counter restarts 33 cycles later
    p += [store("sw", 0, MMIO, LO_OFF), r_op("div", 17, 10, 10), load("lw", 8, MMIO, LO_OFF)]
    p += [r_op("sub", 12, 2, 1), r_op("sub", 13, 3, 2), r_op("sub", 14, 4, 3), r_op("sub", 15, 7, 6)]
    p += [i_op("slli", 16, 6, 16), r_op("or", 16, 16, 14)]       # exit code = (x6 << 16) | x14
    return p + epilogue(16), []


def soc_echo():
    """for tb_soc: receive 40 bytes on the UART, send each one back plus 1, waiting on
    the status bits like real software (RX waiting = bit1, TX queue full = bit0)"""
    rng = random.Random(77)
    rx = [rng.randrange(0, 255) for _ in range(40)]
    p = prologue() + [i_op("addi", 5, 0, len(rx))]
    loop = len(p)
    p += [load("lw", 6, MMIO, STATUS_OFF), i_op("andi", 6, 6, 2)]
    p += [branch("beq", 6, 0, -8)]                                   # wait for a byte
    p += [load("lw", 7, MMIO, RX_OFF), i_op("addi", 7, 7, 1)]
    p += [load("lw", 6, MMIO, STATUS_OFF), i_op("andi", 6, 6, 1)]
    p += [branch("bne", 6, 0, -8)]                                   # wait while TX queue full
    p += [store("sb", 7, MMIO, TX_OFF), i_op("addi", 5, 5, -1)]
    p += [branch("bne", 5, 0, 4 * (loop - len(p)))]
    return p + epilogue(7), [], rx


FEED_OFF = H.ADDR_FEED_CTRL - MMIO_BASE           # 0x70
LANE_OFF = H.ADDR_LANE_L - MMIO_BASE              # 0x100
MLANE = H.ADDR_LANE_M - MMIO_BASE                 # 0x200
HLANE = H.ADDR_LANE_H - MMIO_BASE                 # 0x300
CLS_OFF = H.ADDR_CLASSIFIER - MMIO_BASE           # 0x60
TIN_OFF = H.ADDR_CYCLE + H.CYCLE_TIN_OFF - MMIO_BASE
TOUT_OFF = H.ADDR_CYCLE + H.CYCLE_TOUT_OFF - MMIO_BASE
DEMO_FEED = ROOT / "tb/vectors/feed/feed.hex"
P4S2_FEED = ROOT / "tb/vectors/feed_p4_speed2/feed.hex"     # p4_speed2's own 512 messages


def demo_feed():
    return [int(w, 16) for w in DEMO_FEED.read_text().split()]


def p4s2_feed():
    return [int(w, 16) for w in P4S2_FEED.read_text().split()]


def market_probe():
    """for tb_soc (Step 10): drives the feed unit + order book through MMIO and reads
    their registers at exact moments: right after START (feed still running), while
    it runs, after done; levels, counters, time stamps; a stop in the middle, a
    restart, a symbol change in the middle. Every value read is stored in D-BRAM, and
    tb_soc compares all of D-BRAM with the ISS, which models the hardware's timing to
    the cycle (model/market_model.py). Since Step 19 it also reads lane L's EMA (IND)
    back to back from START at every clock residue, and changes its k in the middle
    of a run; since Step 20 lane M's history + slope (IND) the same way, also while
    slopes are being worked out and restarted, and after lane M's stock changes; since
    Step 21 lane H's jump detector (IND), and decisions written to lane H during and
    outside its cool-downs; since Step 22 orders that break each risk rule and hit an
    emptying and refilling token bucket, with POS and REJ read after them. Exit code = polls until the first run was done."""
    p = prologue()
    k = [0]

    def keep(reg):                                    # store a register to the next D-BRAM word
        if 4 * k[0] > 2044:                           # past the store offset's reach: move the base on
            p.append(i_op("addi", DBASE, DBASE, 2000))
            k[0] -= 500
        p.append(store("sw", reg, DBASE, 4 * k[0]))
        k[0] += 1

    def rd(off, reg=5):
        p.append(load("lw", reg, MMIO, off))
        keep(reg)

    def wr(off, value, reg=6):
        p.extend(li(reg, value))
        p.append(store("sw", reg, MMIO, off))

    wr(CLS_OFF + H.CLS_LO_OFF, 0)                     # every stock -> lane L (Step 13: the reset table ignores all)
    wr(CLS_OFF + H.CLS_HI_OFF, 0)
    wr(LANE_OFF + H.LANE_CFG_OFF, 3)
    wr(FEED_OFF + H.FEED_COUNT_OFF, 60)
    wr(FEED_OFF + H.FEED_START_OFF, 1)
    for _ in range(8):                                # right after START, back to back
        rd(FEED_OFF + H.FEED_STATUS_OFF)
        rd(LANE_OFF + H.LANE_STATUS_OFF)
        rd(LANE_OFF + H.LANE_BID_OFF)
        rd(LANE_OFF + H.LANE_DEPTH_OFF)
        rd(LANE_OFF + H.LANE_CNT_OFF)
        rd(H.ADDR_CYCLE + H.CYCLE_TIN_OFF - MMIO_BASE)
    # poll until done, counting polls in x20
    p += [i_op("addi", 20, 0, 0)]
    loop = len(p)
    p += [load("lw", 7, MMIO, FEED_OFF + H.FEED_STATUS_OFF), i_op("addi", 20, 20, 1),
          i_op("andi", 7, 7, 2), branch("beq", 7, 0, 4 * (loop - len(p) - 2))]
    p[-1] = branch("beq", 7, 0, 4 * (loop - (len(p) - 1)))
    keep(20)
    for off in (FEED_OFF + H.FEED_STATUS_OFF, LANE_OFF + H.LANE_STATUS_OFF, LANE_OFF + H.LANE_STATUS_OFF,
                LANE_OFF + H.LANE_BID_OFF, LANE_OFF + H.LANE_ASK_OFF, LANE_OFF + H.LANE_DEPTH_OFF,
                LANE_OFF + H.LANE_LAST_OFF, LANE_OFF + H.LANE_CNT_OFF, LANE_OFF + H.LANE_CFG_OFF,
                FEED_OFF + H.FEED_COUNT_OFF, TIN_OFF):
        rd(off)
    for side in (0, 1):                               # every level of both sides
        for lvl in range(9):
            wr(LANE_OFF + H.LANE_LEVEL_OFF, (side << 8) | lvl)
            rd(LANE_OFF + H.LANE_LEVEL_OFF)
    wr(LANE_OFF + H.LANE_SIGNAL_OFF, 2)
    rd(TOUT_OFF)
    rd(LANE_OFF + H.LANE_SIGNAL_OFF)
    wr(LANE_OFF + H.LANE_SIGNAL_OFF, 7)               # ignored
    rd(LANE_OFF + H.LANE_SIGNAL_OFF)
    rd(TOUT_OFF)
    # second run: symbol 5, stopped after a while
    wr(LANE_OFF + H.LANE_CFG_OFF, 5)
    wr(FEED_OFF + H.FEED_COUNT_OFF, 2000)             # cut to 1024
    wr(FEED_OFF + H.FEED_START_OFF, 1)
    for _ in range(25):
        p += [NOP, NOP, NOP]
        rd(LANE_OFF + H.LANE_STATUS_OFF)
        rd(LANE_OFF + H.LANE_BID_OFF)
    wr(FEED_OFF + H.FEED_START_OFF, 0)                # stop
    for _ in range(4):
        rd(FEED_OFF + H.FEED_STATUS_OFF)
        rd(LANE_OFF + H.LANE_STATUS_OFF)
        rd(LANE_OFF + H.LANE_ASK_OFF)
    rd(FEED_OFF + H.FEED_COUNT_OFF)
    # third run: symbol 1, then switch to symbol 3 in the middle
    wr(LANE_OFF + H.LANE_CFG_OFF, 1)
    wr(FEED_OFF + H.FEED_COUNT_OFF, 300)
    wr(FEED_OFF + H.FEED_START_OFF, 1)
    for _ in range(30):
        rd(LANE_OFF + H.LANE_DEPTH_OFF)
    wr(LANE_OFF + H.LANE_CFG_OFF, 3)
    for _ in range(30):
        rd(LANE_OFF + H.LANE_STATUS_OFF)
        rd(LANE_OFF + H.LANE_BID_OFF)
    loop = len(p)
    p += [load("lw", 7, MMIO, FEED_OFF + H.FEED_STATUS_OFF), i_op("andi", 7, 7, 2)]
    p += [branch("beq", 7, 0, 4 * (loop - len(p)))]
    for off in (LANE_OFF + H.LANE_STATUS_OFF, LANE_OFF + H.LANE_BID_OFF, LANE_OFF + H.LANE_ASK_OFF,
                LANE_OFF + H.LANE_DEPTH_OFF, LANE_OFF + H.LANE_CNT_OFF, FEED_OFF + H.FEED_STATUS_OFF, TIN_OFF):
        rd(off)
    # short runs read back to back from the very START: one read every 3 cycles, started
    # 0, 1 or 2 cycles later, so every edge is hit and a 1-cycle timing error shows up
    for reg in (FEED_OFF + H.FEED_STATUS_OFF, LANE_OFF + H.LANE_BID_OFF, LANE_OFF + H.LANE_STATUS_OFF,
                TIN_OFF, LANE_OFF + H.LANE_DEPTH_OFF, LANE_OFF + H.LANE_IND_OFF):     # IND: lane L's EMA (Step 19)
        for shift in range(3):
            wr(LANE_OFF + H.LANE_CFG_OFF, 3)
            wr(FEED_OFF + H.FEED_COUNT_OFF, 12)
            wr(FEED_OFF + H.FEED_START_OFF, 1)
            p += [NOP] * shift
            for _ in range(8):
                rd(reg)
    # three lanes (Step 13): stock 3 -> L, 6 -> M, 9 -> H, the rest ignored
    lo = sum(c << (2 * s) for s, c in ((3, 0), (6, 1), (9, 2)))
    lo |= sum(3 << (2 * s) for s in range(16) if s not in (3, 6, 9))
    wr(CLS_OFF + H.CLS_LO_OFF, lo)
    wr(CLS_OFF + H.CLS_HI_OFF, 0xFFFFFFFF)
    rd(CLS_OFF + H.CLS_LO_OFF)
    rd(CLS_OFF + H.CLS_HI_OFF)
    for lane, sym in ((0, 3), (1, 6), (2, 9)):
        wr(LANE_OFF + 0x100 * lane + H.LANE_CFG_OFF, sym)
    for reg in (MLANE + H.LANE_STATUS_OFF, HLANE + H.LANE_BID_OFF, HLANE + H.LANE_TIN_OFF,
                CLS_OFF + H.CLS_IGN_OFF, MLANE + H.LANE_DEPTH_OFF, MLANE + H.LANE_IND_OFF,    # lane M's slope (Step 20)
                HLANE + H.LANE_IND_OFF):                                                      # lane H's jumps (Step 21)
        for shift in range(3):                        # back to back from START, every clock residue
            wr(FEED_OFF + H.FEED_COUNT_OFF, 40)
            wr(FEED_OFF + H.FEED_START_OFF, 1)
            p += [NOP] * shift
            for _ in range(12):
                rd(reg)
    wr(FEED_OFF + H.FEED_COUNT_OFF, 1024)            # (400 before Step 20: longer, so lane M's history fills)
    wr(FEED_OFF + H.FEED_START_OFF, 1)
    for _ in range(20):
        rd(MLANE + H.LANE_STATUS_OFF)
        rd(HLANE + H.LANE_ASK_OFF)
        rd(LANE_OFF + H.LANE_TIN_OFF)
        rd(LANE_OFF + H.LANE_IND_OFF)
        rd(MLANE + H.LANE_IND_OFF)
    for _ in range(70):                               # lane M's history fills up; slopes start, restart, finish (Step 20)
        rd(MLANE + H.LANE_IND_OFF)
    wr(LANE_OFF + H.LANE_IND_OFF, 1)                  # lane L's EMA k 3 -> 1 in the middle of the run (Step 19)
    for _ in range(12):
        rd(LANE_OFF + H.LANE_IND_OFF)
    # k written on every edge for a while (1, 6, 1, 6...): some writes land on the very edge
    # of an EMA update, which must still use the k from before that edge
    p.extend(li(6, 1) + li(8, 6))
    for j in range(48):
        p.append(store("sw", 6 if j % 2 == 0 else 8, MMIO, LANE_OFF + H.LANE_IND_OFF))
    for _ in range(4):
        rd(LANE_OFF + H.LANE_IND_OFF)
    wr(LANE_OFF + H.LANE_IND_OFF, 0x3)                # back to 3
    # lane H's jump detector (Step 21): T 0, N 4, so most price changes are jumps; then
    # decisions on every few cycles, some during a cool-down (ignored), some not
    wr(HLANE + H.LANE_IND_OFF, (4 << 16) | 0)
    for j in range(30):
        wr(HLANE + H.LANE_SIGNAL_OFF, 1 + (j % 2))
        rd(HLANE + H.LANE_SIGNAL_OFF)
        rd(HLANE + H.LANE_TOUT_OFF)
        rd(HLANE + H.LANE_IND_OFF)
    wr(HLANE + H.LANE_IND_OFF, (0 << 16) | 40)       # back to T 40, N 0
    # risk checks (Step 22): lane L's position limit 3; lane H's size 2, band 300, 2 tokens
    # back one every 9 cycles; orders written a few cycles apart, so the bucket empties
    # and refills, plus orders that break each rule; every POS / REJ / SIGNAL / TOUT read
    wr(LANE_OFF + H.LANE_RISK_OFF, 3)
    for w in (0x0201, 0x0201, 0x0102, 0x0502, 0x0202, 0x0302, 0x0001, 0x0101):
        wr(LANE_OFF + H.LANE_SIGNAL_OFF, w)
        rd(LANE_OFF + H.LANE_POS_OFF)
        rd(LANE_OFF + H.LANE_REJ_OFF)
    wr(HLANE + H.LANE_RISK_OFF, (300 << 16) | (2 << 8))
    wr(HLANE + H.LANE_RATE_OFF, (9 << 16) | 2)
    for j in range(24):
        side = 1 + (j % 2)
        qty = 3 if j % 7 == 3 else 1
        price = 0 if j % 5 else 1                     # price 1: far outside the band
        wr(HLANE + H.LANE_SIGNAL_OFF, (price << 16) | (qty << 8) | side)
        if j % 3 == 0:
            rd(HLANE + H.LANE_POS_OFF)
            rd(HLANE + H.LANE_REJ_OFF)
    for off in (H.LANE_POS_OFF, H.LANE_REJ_OFF, H.LANE_SIGNAL_OFF, H.LANE_TOUT_OFF, H.LANE_RISK_OFF, H.LANE_RATE_OFF):
        rd(HLANE + off)
    rd(MLANE + H.LANE_RATE_OFF)
    wr(HLANE + H.LANE_RISK_OFF, 0)
    wr(HLANE + H.LANE_RATE_OFF, 0)
    wr(LANE_OFF + H.LANE_RISK_OFF, 0)
    wr(MLANE + H.LANE_CFG_OFF, 4)                     # lane M switches stock in the middle (only M is emptied)
    for _ in range(10):                               # lane M emptied by its CFG (Step 20)
        rd(MLANE + H.LANE_IND_OFF)
    wr(HLANE + H.LANE_SIGNAL_OFF, 1)
    wr(MLANE + H.LANE_SIGNAL_OFF, 2)
    wr(MLANE + H.LANE_SIGNAL_OFF, 9)                  # ignored
    for reg in (HLANE + H.LANE_TOUT_OFF, MLANE + H.LANE_TOUT_OFF, LANE_OFF + H.LANE_TOUT_OFF, TOUT_OFF,
                MLANE + H.LANE_SIGNAL_OFF, HLANE + H.LANE_SIGNAL_OFF, MLANE + H.LANE_CFG_OFF):
        rd(reg)
    loop = len(p)
    p += [load("lw", 7, MMIO, FEED_OFF + H.FEED_STATUS_OFF), i_op("andi", 7, 7, 2)]
    p += [branch("beq", 7, 0, 4 * (loop - len(p)))]
    for lane_off in (LANE_OFF, MLANE, HLANE):
        for off in (H.LANE_STATUS_OFF, H.LANE_BID_OFF, H.LANE_ASK_OFF, H.LANE_DEPTH_OFF, H.LANE_LAST_OFF,
                    H.LANE_CNT_OFF, H.LANE_TIN_OFF, H.LANE_IND_OFF, 0x2C):
            rd(lane_off + off)
        for side in (0, 1):
            for lvl in (0, 3, 7, 8):
                wr(lane_off + H.LANE_LEVEL_OFF, (side << 8) | lvl)
                rd(lane_off + H.LANE_LEVEL_OFF)
    rd(CLS_OFF + H.CLS_IGN_OFF)
    rd(CLS_OFF + 0xC)                                 # nothing there: 0
    rd(TIN_OFF)
    # a decision with a divide right behind it (Step 14): the store waits for the divide,
    # so TOUT is stamped 33 cycles later
    p.extend(li(6, 1) + li(8, 3))
    p += [store("sw", 6, MMIO, HLANE + H.LANE_SIGNAL_OFF), r_op("div", 7, 8, 6)]
    rd(HLANE + H.LANE_TOUT_OFF)
    p += [store("sw", 6, MMIO, LANE_OFF + H.LANE_SIGNAL_OFF), r_op("rem", 7, 8, 6), NOP]
    rd(TOUT_OFF)
    rd(LO_OFF)
    return p + epilogue(20), []


def d_branch_next():
    """taken branches / jumps whose target is the very next instruction: that
    instruction must run exactly once (the old flush logic ran it twice)"""
    p = prologue() + [i_op("addi", 1, 0, 0)]
    for name in BRANCHES:
        a, b = {"beq": (0, 0), "bne": (0, 31), "blt": (0, 31), "bge": (31, 0), "bltu": (0, 31), "bgeu": (31, 0)}[name]
        p += [branch(name, a, b, 4), i_op("addi", 1, 1, 1)]          # taken, target = next
    p += [jal(2, 4), i_op("addi", 1, 1, 10)]                           # jal to next
    p += [auipc(3, 0), jalr(4, 3, 8), i_op("addi", 1, 1, 100)]         # jalr to next
    p += [auipc(5, 0), jalr(6, 5, 9), i_op("addi", 1, 1, 100)]         # odd target, still next
    p += [branch("beq", 1, 1, 4), branch("beq", 1, 1, 4), i_op("addi", 1, 1, 1000)]   # two in a row
    return p + epilogue(1), []


def d_csr():
    """CSRRW/RS/RC and the immediate forms on the 4 plain CSRs, with values that
    were just computed or loaded, and CSR results used right away"""
    MSTATUS, MTVEC, MEPC, MCAUSE = CSR_RW
    p = prologue() + li(1, 0x12345678) + li(5, 0x0000F0F0)
    p += [csr(MSTATUS, 1, 2, 1)]                      # csrrw  x2 = 0, mstatus = x1
    p += [csr(MSTATUS, 2, 3, 0)]                      # csrrs  x3 = mstatus, no write (rs1 = x0)
    p += [csr(MSTATUS, 3, 4, 5)]                      # csrrc  clear bits of x5
    p += [csr(MSTATUS, 2, 6, 0), r_op("add", 7, 6, 6)]   # read, use at once
    p += [csr(MTVEC, 5, 8, 21)]                       # csrrwi mtvec = 21
    p += [csr(MTVEC, 6, 9, 10)]                       # csrrsi |= 10
    p += [csr(MTVEC, 7, 10, 1)]                       # csrrci &= ~1
    p += [csr(MTVEC, 2, 11, 0)]
    p += [i_op("addi", 12, 0, 77), csr(MEPC, 1, 0, 12), csr(MEPC, 2, 13, 0)]   # forward into the write
    p += [load("lw", 14, DBASE, 0), csr(MCAUSE, 1, 0, 14), csr(MCAUSE, 2, 15, 0)]  # load -> CSR write
    p += [csr(MCAUSE, 1, 16, 0), csr(MCAUSE, 2, 17, 0)]   # write 0 from x0
    p += [csr(CSR_CYCLE, 2, 18, 0), csr(CSR_INSTRET, 2, 18, 0), i_op("addi", 18, 0, 0)]  # counters read (value not compared)
    for k, c in enumerate(CSR_RW):
        p += [csr(c, 2, 19, 0), store("sw", 19, DBASE, 0x40 + 4 * k)]
    return p + epilogue(7), [0xDEAD_0001]


DIRECTED = [("load_use", d_load_use), ("forwarding", d_forwarding), ("branch_flush", d_branch_flush),
            ("jal_jalr", d_jal_jalr), ("x0", d_x0), ("byte_half", d_byte_half), ("mul", d_mul),
            ("mmio", d_mmio), ("store_load", d_store_load), ("loop", d_loop),
            ("branch_next", d_branch_next), ("csr", d_csr), ("div", d_div), ("cycle_read", d_cycle_read)]
TIMING_READERS = {"cycle_read"}


# ============================================================================
# Phase 3 custom instructions (docs/PHASE3_SPEC.md): directed programs.
# Every program stores what it saw to D-BRAM, so exp_dmem.hex checks each step,
# not only the last register values.
# ============================================================================
def c_ema_basic():
    """first sample with k = 0, then k = 1, 15, a negative step, k from rs2[3:0] only, ema.rd, rd = x0"""
    p = prologue()
    steps = [(1000 << 8, 0), (2000 << 8, 1), (500 << 8, 1), (0, 2), (0x01FFFFFF, 15), (7, 0x12), (12345, 4)]
    for i, (x, k) in enumerate(steps):
        p += li(1, x) + li(2, k) + [ema_upd(3, 1, 2), store("sw", 3, DBASE, 4 * i)]
    p += [ema_rd(4), store("sw", 4, DBASE, 0x40)]
    p += li(1, 99) + [i_op("addi", 2, 0, 0), ema_upd(0, 1, 2), ema_rd(5), store("sw", 5, DBASE, 0x44)]
    return p + epilogue(5), []


def c_ema_fwd():
    """the ema result used at distance 1, 2 and 3; ema.upd reading registers written just before"""
    p = prologue() + li(1, 4000) + [i_op("addi", 2, 0, 0), ema_upd(0, 1, 2)]
    p += [i_op("addi", 1, 0, 1000), i_op("addi", 2, 0, 2), ema_upd(3, 1, 2), r_op("add", 4, 3, 3)]  # dist 1
    p += [ema_upd(5, 0, 2), NOP, r_op("sub", 6, 0, 5)]                                            # dist 2
    p += [ema_rd(7), NOP, NOP, r_op("xor", 8, 7, 4)]                                              # dist 3
    p += [ema_upd(9, 4, 2), ema_upd(10, 9, 2), ema_rd(11), r_op("add", 12, 11, 10)]               # chain
    p += [ema_rd(13), store("sw", 13, DBASE, 0), ema_upd(14, 13, 2), branch("beq", 14, 13, 8),
          i_op("addi", 15, 0, 1)]                                                                  # store, branch
    for i, r in enumerate((3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 14, 15)):
        p += [store("sw", r, DBASE, 4 + 4 * i)]
    return p + epilogue(12), []


def c_ema_loaduse():
    """the sample and k come from loads right before ema.upd (load-use stall)"""
    p = prologue()
    for i in range(4):
        p += [load("lw", 1, DBASE, 8 * i), load("lw", 2, DBASE, 8 * i + 4), ema_upd(3, 1, 2),
              store("sw", 3, DBASE, 0x100 + 4 * i)]
    p += [load("lw", 1, DBASE, 0), ema_upd(4, 1, 0), load("lbu", 2, DBASE, 4), ema_upd(5, 4, 2)]
    p += [store("sw", 4, DBASE, 0x120), store("sw", 5, DBASE, 0x124)]
    return p + epilogue(5), [256000, 0, 512000, 1, 0, 3, 0xFFFFF000, 15]


def c_ema_flush():
    """ema.upd in the 2 slots behind a taken branch / jal / jalr is flushed and must not change avg;
    an ema.upd as a branch target does run"""
    p = prologue() + li(1, 8000) + [i_op("addi", 2, 0, 0), ema_upd(0, 1, 2)] + li(6, 1 << 30)
    p += [branch("beq", 0, 0, 12), ema_upd(3, 6, 2), ema_upd(3, 6, 2), ema_rd(4), store("sw", 4, DBASE, 0)]
    p += [jal(7, 12), ema_upd(3, 6, 2), ema_rd(3), ema_rd(5), store("sw", 5, DBASE, 4)]
    p += li(8, 0) + [auipc(8, 0), i_op("addi", 8, 8, 20), jalr(9, 8, 0), ema_upd(3, 6, 2), ema_upd(3, 6, 2),
                     ema_rd(10), store("sw", 10, DBASE, 8)]
    p += [i_op("addi", 2, 0, 1), branch("bne", 0, 0, 8), ema_upd(11, 0, 2), ema_rd(12),     # not taken: runs
          store("sw", 12, DBASE, 12)]
    p += [branch("beq", 0, 0, 8), ema_upd(13, 6, 0), ema_upd(13, 0, 2), store("sw", 13, DBASE, 16)]  # target
    return p + epilogue(13), []


def c_ema_freeze():
    """ema.upd next to a divide (34-cycle freeze) and MMIO loads (1-cycle stall): exactly one update each"""
    p = prologue() + li(1, 1 << 20) + [i_op("addi", 2, 0, 1), i_op("addi", 5, 0, 7)]
    p += [r_op("div", 6, 1, 5), ema_upd(3, 1, 2), store("sw", 3, DBASE, 0)]          # behind a divide
    p += [ema_upd(3, 0, 2), r_op("div", 7, 3, 5), store("sw", 3, DBASE, 4)]          # in front of a divide
    p += [ema_upd(3, 1, 2), r_op("divu", 8, 3, 5), ema_rd(9), r_op("add", 10, 9, 8)]  # divide uses the result
    p += [load("lw", 11, MMIO, ID_OFF), ema_upd(12, 11, 2), store("sw", 12, DBASE, 8)]  # MMIO read -> ema
    p += [ema_upd(12, 1, 2), load("lw", 13, MMIO, ID_OFF), ema_rd(14), store("sw", 14, DBASE, 12)]
    p += [ema_upd(15, 0, 0), store("sb", 15, MMIO, TX_OFF), ema_rd(16), store("sw", 16, DBASE, 16)]
    p += [store("sw", 10, DBASE, 20)]
    return p + epilogue(16), []


def c_mac_basic():
    """clear, three macs in a row, extremes (INT_MIN x -1, -1 x -1, wrap), clear again, rd = x0"""
    INT_MIN, M1 = 0x80000000, 0xFFFFFFFF
    p = prologue() + [mac_clr(), mac_rd(1), store("sw", 1, DBASE, 0)]
    p += li(2, 3) + li(3, 4) + [mac(2, 3), mac(2, 3), mac(2, 3), mac_rd(4), store("sw", 4, DBASE, 4)]
    pairs = [(INT_MIN, M1), (M1, M1), (0x7FFFFFFF, 2), (0x7FFFFFFF, 0x7FFFFFFF), (0, M1), (0x12345678, 0x9ABCDEF0)]
    for i, (a, b) in enumerate(pairs):
        p += li(2, a) + li(3, b) + [mac(2, 3), mac_rd(5), store("sw", 5, DBASE, 8 + 4 * i)]
    p += [mac_rd(0), r_op("add", 6, 0, 0), mac_clr(), mac_rd(7), store("sw", 7, DBASE, 0x40)]
    p += li(2, 5) + [mac(2, 2), mac(2, 0), mac(0, 2), mac_rd(8), store("sw", 8, DBASE, 0x44)]
    return p + epilogue(8), []


def c_mac_rd_next():
    """mac.rd right after mac, operands written just before mac, result used at once"""
    p = prologue() + [mac_clr()]
    p += [i_op("addi", 1, 0, 6), i_op("addi", 2, 0, 7), mac(1, 2), mac_rd(3), r_op("add", 4, 3, 3)]
    p += [r_op("add", 1, 3, 3), mac(1, 1), mac_rd(5), mac(5, 2), mac_rd(6), r_op("sub", 7, 6, 5)]
    p += [mac(1, 2), NOP, mac_rd(8), mac(8, 8), NOP, NOP, mac_rd(9)]
    p += [load("lw", 10, DBASE, 0), mac(10, 10), mac_rd(11), store("sw", 11, DBASE, 4)]       # load-use
    p += [mac_rd(12), branch("beq", 12, 11, 8), i_op("addi", 13, 0, 1)]                       # branch on it
    for i, r in enumerate((3, 4, 5, 6, 7, 8, 9, 12, 13)):
        p += [store("sw", r, DBASE, 8 + 4 * i)]
    return p + epilogue(9), [0xFFFFFFFD]


def c_mac_flush():
    """mac / mac.clr in flushed slots must not change acc"""
    p = prologue() + [mac_clr()] + li(1, 10) + li(2, 1000) + [mac(1, 1)]
    p += [branch("beq", 0, 0, 12), mac(2, 2), mac_clr(), mac_rd(3), store("sw", 3, DBASE, 0)]
    p += [jal(4, 12), mac_clr(), mac(2, 2), mac_rd(5), store("sw", 5, DBASE, 4)]
    p += [branch("bne", 0, 0, 8), mac(1, 1), mac_rd(6), store("sw", 6, DBASE, 8)]            # not taken: runs
    p += [branch("beq", 0, 0, 8), mac_clr(), mac(1, 2), mac_rd(7), store("sw", 7, DBASE, 12)]  # target runs
    return p + epilogue(7), []


def c_mac_freeze():
    """mac next to divides and MMIO loads: exactly one add each"""
    p = prologue() + [mac_clr()] + li(1, 100) + [i_op("addi", 2, 0, 7)]
    p += [r_op("div", 3, 1, 2), mac(3, 2), mac_rd(4), store("sw", 4, DBASE, 0)]     # behind a divide
    p += [mac(1, 2), r_op("rem", 5, 1, 2), mac_rd(6), store("sw", 6, DBASE, 4)]     # in front of a divide
    p += [mac(1, 1), mac_rd(7), r_op("divu", 8, 7, 2), store("sw", 8, DBASE, 8)]
    p += [load("lw", 9, MMIO, ID_OFF), mac(9, 2), mac_rd(10), store("sw", 10, DBASE, 12)]
    p += [mac(2, 2), load("lw", 11, MMIO, ID_OFF), mac_rd(12), store("sw", 12, DBASE, 16)]
    p += [mac(2, 2), store("sb", 2, MMIO, TX_OFF), mac_rd(13), store("sw", 13, DBASE, 20)]
    return p + epilogue(13), []


CUSTOM_L = [("c_ema_basic", c_ema_basic), ("c_ema_fwd", c_ema_fwd), ("c_ema_loaduse", c_ema_loaduse),
            ("c_ema_flush", c_ema_flush), ("c_ema_freeze", c_ema_freeze)]
CUSTOM_M = [("c_mac_basic", c_mac_basic), ("c_mac_rd_next", c_mac_rd_next), ("c_mac_flush", c_mac_flush),
            ("c_mac_freeze", c_mac_freeze)]


def custom_random(kind, n, seed, length=200):
    """random programs with the custom instructions mixed into ALU ops, loads/stores,
    divides, MMIO reads and short forward branches. kind "l" (ema) or "m" (mac).
    Sources are usually recent results, so the custom ops sit in forwarding paths."""
    out = []
    for i in range(n):
        rng = random.Random(seed * 100_003 + 50_000 + i + (0 if kind == "l" else 1000))
        p = prologue()
        for r in range(1, 29):
            p += li(r, rng.choice(EDGE) if rng.random() < 0.3 else rng.getrandbits(32))
        recent = [1, 2, 3]

        def src():
            return rng.choice(recent) if rng.random() < 0.7 else rng.randint(0, 28)

        def custom(rd):
            if kind == "l":
                return ema_upd(rd, src(), src()) if rng.random() < 0.75 else ema_rd(rd)
            x = rng.random()
            return mac(src(), src()) if x < 0.6 else (mac_rd(rd) if x < 0.93 else mac_clr())

        body = [] if kind == "l" else [mac_clr()]
        while len(body) < length:
            rd = rng.randint(1, 28)
            x = rng.random()
            if x < 0.35:
                body.append(custom(rd))
            elif x < 0.6:
                body.append(r_op(rng.choice(NO_DIV), rd, src(), src()))
            elif x < 0.7:
                body.append(load("lw", rd, DBASE, 4 * rng.randrange(256)))
            elif x < 0.78:
                body.append(store("sw", src(), DBASE, 4 * rng.randrange(256)))
            elif x < 0.82:
                body.append(r_op(rng.choice(["div", "divu", "rem", "remu"]), rd, src(), src()))
            elif x < 0.86:
                body.append(load("lw", rd, MMIO, ID_OFF))
            elif x < 0.95:                                   # forward branch over 1-2 instructions
                skip = rng.randint(1, 2)
                body.append(branch(rng.choice(list(BRANCHES)), src(), src(), 4 * (skip + 1)))
                body += [custom(rng.randint(1, 28)) for _ in range(skip)]
            else:
                body.append(i_op("addi", rd, src(), rng.randint(-2048, 2047)))
            recent = (recent + [rd])[-3:]
        dmem = [rng.getrandbits(32) for _ in range(256)]
        p += body + [ema_rd(28) if kind == "l" else mac_rd(28)]
        out.append((f"c{kind}_rand_{i:02d}", p + epilogue(28), dmem))
    return out


# ============================================================================
# random programs
# ============================================================================
EDGE = [0, 1, 2, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, 0xFFFFFFFE, 0x00008000, 0xFFFF7FFF, 0x0000FFFF]


class RandomProgram:
    """Random straight-line code with forward branches, jumps, a few counted loops
    and MMIO accesses. Source registers are usually picked from the last few
    destination registers, so almost every instruction depends on a recent one."""

    def __init__(self, rng, length):
        self.rng = rng
        self.length = length
        self.recent = []
        self.p = []

    def rd(self, avoid=()):
        r = self.rng.randint(1, 28)
        while r in avoid:
            r = self.rng.randint(1, 28)
        self.recent = ([r] + self.recent)[:3]
        return r

    def rs(self):
        if self.recent and self.rng.random() < 0.6:
            return self.rng.choice(self.recent)
        return self.rng.choice([0] + list(range(1, 29)) + [DBASE])

    def simple(self):
        """one instruction that never changes control flow"""
        rng, k = self.rng, self.rng.random()
        a, b = self.rs(), self.rs()          # sources first, so they come from EARLIER instructions
        if k < 0.30:
            if rng.random() < 0.08:                    # divides: rare (each one costs 34 cycles)
                return [r_op(rng.choice(["div", "divu", "rem", "remu"]), self.rd(), a, b)]
            return [r_op(rng.choice(NO_DIV), self.rd(), a, b)]
        if k < 0.50:
            if rng.random() < 0.3:
                n = rng.choice(list(SHIFT_I))
                return [i_op(n, self.rd(), a, rng.randint(0, 31))]
            imm = rng.choice([0, 1, -1, 2047, -2048, rng.randint(-2048, 2047)])
            return [i_op(rng.choice(list(I_OPS)), self.rd(), a, imm)]
        if k < 0.55:
            return [rng.choice([lui, auipc])(self.rd(), rng.randint(0, 0xFFFFF))]
        if k < 0.75:
            name = rng.choice(list(LOADS))
            size = LOADS[name][1]
            return [load(name, self.rd(), DBASE, rng.randrange(0, 1024, size))]
        if k < 0.90:
            name = rng.choice(list(STORES))
            size = STORES[name][1]
            return [store(name, a, DBASE, rng.randrange(0, 1024, size))]
        if k < 0.93:                                    # CSR on one of the 4 plain registers
            f3 = rng.choice([1, 2, 3, 5, 6, 7])         # RW, RS, RC and the immediate forms
            src = rng.randint(0, 31) if f3 >= 5 else a  # zimm or a register
            return [csr(rng.choice(CSR_RW), f3, self.rd(), src)]
        # MMIO
        m = rng.random()
        if m < 0.4:
            return [load("lw", self.rd(), MMIO, rng.choice([ID_OFF, STATUS_OFF]))]
        return [store(rng.choice(["sb", "sw"]), a, MMIO, TX_OFF)]

    def block(self):
        """a control-flow shape followed by ordinary instructions"""
        rng, k = self.rng, self.rng.random()
        if k < 0.15:                                   # forward conditional branch over 1..3
            skip = [x for _ in range(rng.randint(0, 3)) for x in self.simple()]
            a, b = self.rs(), self.rs()
            return [branch(rng.choice(list(BRANCHES)), a, b, 4 * (len(skip) + 1))] + skip
        if k < 0.20:                                   # jal over 1..3
            skip = [x for _ in range(rng.randint(0, 3)) for x in self.simple()]
            return [jal(self.rd(), 4 * (len(skip) + 1))] + skip
        if k < 0.24:                                   # auipc + jalr over 1..3
            skip = [x for _ in range(rng.randint(0, 3)) for x in self.simple()]
            t = self.rd()
            return [auipc(t, 0), jalr(self.rd(), t, 4 * (len(skip) + 2) + rng.choice([0, 1]))] + skip
        if k < 0.27:                                   # small counted loop
            body = [x for _ in range(rng.randint(1, 5)) for x in self.simple()]
            n = rng.randint(2, 6)
            return ([i_op("addi", LOOPC, 0, n)] + body + [i_op("addi", LOOPC, LOOPC, -1),
                    branch("bne", LOOPC, 0, -4 * (len(body) + 1))])
        if k < 0.30:                                   # address computed just before the access
            t = self.rd()
            name = rng.choice(list(LOADS) + list(STORES))
            size = (LOADS.get(name) or STORES.get(name))[1]
            pre = [i_op("addi", t, DBASE, rng.randrange(256, 768, 4))]
            off = rng.randrange(-256, 256, size)
            if name in LOADS:
                return pre + [load(name, self.rd(), t, off)]
            return pre + [store(name, self.rs(), t, off)]   # t is in recent[], so often the data too
        return self.simple()

    def build(self):
        rng = self.rng
        p = prologue()
        for r in range(1, 29):
            p += li(r, rng.choice(EDGE) if rng.random() < 0.3 else rng.getrandbits(32))
        body = []
        while len(body) < self.length:
            body += self.block()
        return p + body + epilogue(rng.randint(1, 28))


def random_programs(n, seed, length):
    out = []
    for i in range(n):
        rng = random.Random(seed * 100_003 + i)
        prog = RandomProgram(rng, length).build()
        dmem = [rng.getrandbits(32) for _ in range(256)]
        out.append((f"rand_{i:03d}", prog, dmem))
    return out


# ============================================================================
# smoke: the compiled C program
# ============================================================================
def compiled(name, rebuild, rx_bytes=None, feed=None):
    """Run a compiled C program from sw/programs/<name> and write its vector folder.
    The saved program (imem.hex / dmem.hex in the vector folder) is used as it is, so
    running the tests never changes the program in the repo; only its answers are
    re-made by the ISS. It is recompiled only with --rebuild-c (needs a RISC-V
    compiler), or when no saved copy exists yet. Returns the cycle limit, or None."""
    have = (OUT / name / "imem.hex").exists()
    if have and not rebuild:
        prog = load_hex_words(OUT / name / "imem.hex")
        dmem = load_hex_words(OUT / name / "dmem.hex")
        print(f"{name}: saved program, answers re-made by the ISS (--rebuild-c to recompile)")
        return emit(name, prog, dmem, max_steps=5_000_000, rx_bytes=rx_bytes, must_pass=True, feed=feed)
    build = ROOT / "build" / name
    r = subprocess.run([sys.executable, str(ROOT / "scripts/build_sw.py"), name], cwd=ROOT,
                       capture_output=True, text=True)
    if r.returncode != 0 or not (build / "imem.hex").exists():
        if "No RISC-V compiler" not in r.stdout + r.stderr:
            # there is a compiler, but the program didn't build: that is a real error
            raise SystemExit(f"{name}: compile failed\n{r.stdout}{r.stderr}")
        if have:
            print(f"{name}: no RISC-V compiler, keeping the saved program")
            return compiled(name, False, rx_bytes, feed)
        print(f"{name}: no RISC-V compiler and no saved program; left out")
        return None
    prog = load_hex_words(build / "imem.hex")
    dmem = load_hex_words(build / "dmem.hex") if (build / "dmem.hex").exists() else []
    print(f"{name}: rebuilt from sw/programs/{name}")
    return emit(name, prog, dmem, max_steps=5_000_000, rx_bytes=rx_bytes, must_pass=True, feed=feed)


def compiled_tri(name, rebuild, feed=None, options=None):
    """A C program that runs on all three cores (Step 15): the same image in each
    core's I-BRAM / D-BRAM. model/multi_iss.py runs the three in lockstep. The folder
    gets core L's files, and m/ and h/ with core M's and core H's (same images, their
    own answers). options: the three cores' ISS options (default CORE_OPTS; Step 28:
    CORE_OPTS_H3 for a system with core H = the 3-stage core). Returns the cycle
    limit, or None."""
    build = ROOT / "build" / name
    have = (OUT / name / "imem.hex").exists()
    if rebuild or not have:
        r = subprocess.run([sys.executable, str(ROOT / "scripts/build_sw.py"), name], cwd=ROOT,
                           capture_output=True, text=True)
        if r.returncode == 0 and (build / "imem.hex").exists():
            prog = load_hex_words(build / "imem.hex")
            dmem = load_hex_words(build / "dmem.hex") if (build / "dmem.hex").exists() else []
            print(f"{name}: rebuilt from sw/programs/{name}")
        elif "No RISC-V compiler" not in r.stdout + r.stderr:
            raise SystemExit(f"{name}: compile failed\n{r.stdout}{r.stderr}")
        elif have:
            return compiled_tri(name, False, feed, options)
        else:
            print(f"{name}: no RISC-V compiler and no saved program; left out")
            return None
    else:
        prog = load_hex_words(OUT / name / "imem.hex")
        dmem = load_hex_words(OUT / name / "dmem.hex")
        print(f"{name}: saved program, answers re-made by the three-core model (--rebuild-c to recompile)")
    sim = TriCore([(prog, dmem)] * 3, feed=feed, options=options or CORE_OPTS).run()
    d = OUT / name
    for i, sub in enumerate(("", "m", "h")):
        c = sim.cores[i]
        if c.result.reason != "exit" or c.result.exit_code != 0:
            raise SystemExit(f"{name}: core {i} ended with {c.result.reason} / exit code {c.result.exit_code}.\n"
                             f"What it printed:\n{c.result.uart}")
        cd = d / sub if sub else d
        cd.mkdir(parents=True, exist_ok=True)
        write_hex(cd / "imem.hex", prog, IWORDS)
        write_hex(cd / "dmem.hex", dmem, DWORDS)
        write_hex(cd / "exp_regs.hex", c.result.regs, 32)
        write_hex(cd / "exp_dmem.hex", [int.from_bytes(c.dmem[4 * k:4 * k + 4], "little") for k in range(DWORDS)],
                  DWORDS)
        with open(cd / "exp_mmio.txt", "w") as f:
            for addr, value, size in c.result.mmio_writes:
                f.write(f"{addr:08x} {size:x} {value:08x}\n")
        (cd / "exp_cycles.txt").write_text(f"{sim.cycles(i)}\n{c.result.mmio_reads}\n"
                                           f"# three cores in lockstep (model/multi_iss.py), waited {sim.waits[i]}\n")
    if feed is not None:
        with open(d / "feed.hex", "w", newline="\n") as f:
            f.writelines(f"{w:016X}\n" for w in feed)
    # Step 28: the board build (scripts/build_board.tcl) reads which core H to build
    kind = d / "h" / "core_h_kind.txt"
    if (options or CORE_OPTS)[2].get("core3"):
        kind.write_text("1\n")
    elif kind.exists():
        kind.unlink()
    return 2 * max(sim.cycles(i) for i in range(3)) + 200


# ============================================================================
# Step 28: the interrupt on core H's 3-stage core (docs/PHASE3_SPEC.md).
# Every program: a handler at the end of the program (mtvec), the interrupt enabled
# (pretend device enable, mie.MEIE, mstatus.MIE), then the body. The handler counts
# the interrupts in x28, stores mepc and mcause of each one to D-BRAM (0x100 + 4n,
# 0x200 + 4n), clears the device's pending bit and returns. Registers x24..x28 belong
# to the handler; the bodies don't use them, so the body's registers must come out
# exactly as if no interrupt had happened (exp_regs.hex, from the ISS).
# The edges of the "jumps" are picked from a run of the model (pick_edges): so each
# program hits the instruction it means to (a branch, a divide, an MMIO stall, ...).
# ============================================================================
IRQ_OFF = H.ADDR_LANE_H + H.LANE_IRQ_OFF - MMIO_BASE                   # 0x340
IRQ_CLEAR = H.IRQ_ENABLE | H.IRQ_PENDING                              # clear, stay enabled


def irq_handler():
    return [i_op("addi", 28, 28, 1),                                  # one more interrupt
            csrrs(27, CSR_MEPC, 0), csrrs(26, CSR_MCAUSE, 0),
            i_op("slli", 25, 28, 2), r_op("add", 25, 25, DBASE),
            store("sw", 27, 25, 0x100), store("sw", 26, 25, 0x200),   # where it was, why
            i_op("addi", 24, 0, IRQ_CLEAR), store("sw", 24, MMIO, IRQ_OFF),
            mret()]


def irq_program(body, exit_reg=0, mie_on=True):
    """prologue + interrupt set-up + body + exit, with the handler after it"""
    def build(handler_addr):
        p = prologue() + li(28, 0)
        p += li(5, handler_addr) + [csrrw(0, CSR_MTVEC, 5)]
        p += li(5, 1 << 11) + [csrrs(0, CSR_MIE, 5)]                   # mie.MEIE
        p += [i_op("addi", 5, 0, H.IRQ_ENABLE), store("sw", 5, MMIO, IRQ_OFF)]
        if mie_on:
            p += [csrrsi(0, CSR_MSTATUS, 8)]                          # mstatus.MIE
        return p + body + epilogue(exit_reg)
    p = build(0)
    p = build(4 * len(p))                                             # same length: li is always 2 words
    return p + irq_handler()


def irq_trace(prog, dmem, irq_at):
    """run the 3-stage core's model: [(pc, edge)] per instruction, edge = the one after
    which it sits in FD for the last time (a jump on that edge interrupts it)"""
    iss = ISS(prog, dmem, **CORE3_OPTS)
    iss.irq_dev = IrqDevice(irq_at)
    iss.irq = iss.irq_dev
    tr = []
    while not iss.result.reason and iss.result.steps < 100_000:
        iss.take_interrupt()
        tr.append((iss.pc, iss.fd_edge()))
        iss.step()
        iss.result.steps += 1
    return tr


def body_pc(prog, body_index):
    """address of body instruction number body_index (the body comes right before the
    epilogue's 2 instructions and the handler)"""
    return 4 * (len(prog) - len(irq_handler()) - 2 - BODY_LEN[0] + body_index)


BODY_LEN = [0]


def pick_edges(prog, dmem, targets):
    """targets: list of (pc, nth occurrence, edge offset). One after the other: run the
    model with the edges so far, find the instruction, put a jump on the edge where it
    sits in FD (+ offset). Returns the edge list."""
    edges = []
    for pc, nth, off in targets:
        hits = [m for p_, m in irq_trace(prog, dmem, edges) if p_ == pc]
        edges.append(hits[nth] + off)
    return edges


def irq_case(body, targets, dmem=(), exit_reg=0, mie_on=True):
    """build one interrupt program; targets: (body index, nth time, edge offset)"""
    BODY_LEN[0] = len(body)
    prog = irq_program(body, exit_reg, mie_on)
    edges = pick_edges(prog, dmem, [(body_pc(prog, i), n, o) for i, n, o in targets])
    return prog, list(dmem), edges


def irq_basic():
    """one interrupt in the middle of straight-line code with forwarding chains"""
    body = li(1, 3) + [r_op("add", 2, 1, 1), r_op("add", 3, 2, 1), r_op("sub", 4, 3, 2),
                       r_op("xor", 5, 4, 3), r_op("add", 6, 5, 5), store("sw", 6, DBASE, 0)]
    return irq_case(body, [(4, 0, 0)], exit_reg=6)


def irq_branch():
    """interrupts on a taken branch, on the wrong-path instruction behind it (must not
    be taken there: it goes to the branch target), on a branch target, after a loop"""
    body = [i_op("addi", 1, 0, 6), i_op("addi", 2, 0, 0),
            r_op("add", 2, 2, 1), i_op("addi", 1, 1, -1), branch("bne", 1, 0, -8),   # loop: 2, 3, 4
            i_op("addi", 3, 2, 1), store("sw", 3, DBASE, 0)]
    return irq_case(body, [(4, 0, 0),        # the branch itself
                           (4, 2, 1),        # edge after the branch: FD holds the wrong-path instruction
                           (2, 4, 0),        # a branch target (EX holds the bubble)
                           (5, 0, 0)], exit_reg=3)


def irq_div():
    """interrupts while a divide works in EX (FD frozen: taken when the divide is done),
    on the divide itself, and on a store with a divide right behind it"""
    body = li(1, 1000) + [i_op("addi", 2, 0, 7), r_op("div", 3, 1, 2), r_op("add", 4, 3, 3),
                          r_op("rem", 5, 1, 2), store("sw", 4, DBASE, 0), r_op("divu", 6, 1, 2),
                          r_op("add", 7, 6, 5), store("sw", 7, DBASE, 4)]
    # body: 0 lui, 1 addi (li), 2 addi, 3 div, 4 add, 5 rem, 6 sw, 7 divu, 8 add, 9 sw
    return irq_case(body, [(3, 0, 10),       # jump while the first divide works in EX (add waits in FD)
                           (5, 0, 0),        # on rem
                           (6, 0, 0)], exit_reg=7)    # on a store with a divide right behind it


def irq_mmio():
    """a jump while an MMIO load stalls in WB: taken on the instruction the stall holds
    in FD; and interrupts next to MMIO loads and an MMIO store"""
    body = [load("lw", 1, MMIO, ID_OFF), r_op("add", 2, 1, 1), load("lw", 3, MMIO, STATUS_OFF),
            load("lw", 4, MMIO, ID_OFF), store("sb", 2, MMIO, TX_OFF), load("lw", 5, MMIO, IRQ_OFF),
            r_op("add", 6, 5, 4), store("sw", 6, DBASE, 0)]
    return irq_case(body, [(1, 0, 1),        # jump while the first load stalls in WB
                           (4, 0, 0),        # on the UART store
                           (6, 0, 0)], exit_reg=6)


def irq_masked():
    """MIE = 0: the jump waits; it is taken right after MIE is set again (but not on the
    instruction just behind the CSR instruction); mip shows the line meanwhile"""
    body = [csrrci(0, CSR_MSTATUS, 8), i_op("addi", 1, 0, 1), i_op("addi", 2, 0, 2),
            csrrs(3, CSR_MIP, 0), i_op("addi", 4, 0, 4), csrrsi(0, CSR_MSTATUS, 8),
            i_op("addi", 5, 0, 5), i_op("addi", 6, 0, 6), csrrs(7, CSR_MIP, 0),
            store("sw", 3, DBASE, 0), store("sw", 7, DBASE, 4)]
    return irq_case(body, [(1, 0, 0)], exit_reg=5)


def irq_back2back():
    """a jump on the very edge the handler clears pending: the jump wins, so the
    interrupt is taken again straight after mret (back to back, same mepc); then a jump
    while the second handler runs, before its clear: the clear wipes it (not taken)"""
    body = [i_op("addi", 1, 0, k) for k in range(1, 13)] + [store("sw", 1, DBASE, 0)]
    BODY_LEN[0] = len(body)
    prog = irq_program(body, 1)
    clear_pc = 4 * (len(prog) - len(irq_handler()) + 8)              # the handler's clearing store
    store_edge = ISS([], **CORE3_OPTS).t["store_edge"]
    edges = pick_edges(prog, [], [(body_pc(prog, 3), 0, 0)])
    m1 = [m for p_, m in irq_trace(prog, [], edges) if p_ == clear_pc][0]
    edges.append(m1 + store_edge)                                     # on the clear's own edge
    m2 = [m for p_, m in irq_trace(prog, [], edges) if p_ == clear_pc][1]
    edges.append(m2 + store_edge - 2)                                 # before the second clear
    return prog, [], edges


def irq_csr():
    """CSR instructions next to the interrupt: the instruction right behind a CSR
    instruction is never interrupted; mepc / mtvec / mscratch written and read back"""
    # body: 0 csrrw, 1 addi, 2 csrrw, 3 csrrs, 4 addi, 5 csrrs mip, 6 csrrs, 7 addi, 8 sw
    body = [csrrw(0, CSR_MSCRATCH, 0), i_op("addi", 1, 0, 9), csrrw(2, CSR_MSCRATCH, 1),
            csrrs(3, CSR_MSCRATCH, 0), i_op("addi", 4, 3, 1), csrrs(5, CSR_MIP, 0),
            csrrs(6, CSR_MSTATUS, 0), i_op("addi", 7, 6, 0), store("sw", 4, DBASE, 0)]
    return irq_case(body, [(3, 0, 0),        # 3 and 4 are each right behind a CSR instruction: taken on 5
                           (7, 0, 0)], exit_reg=4)    # 7 is right behind one: taken on 8


def irq_bits():
    """the other enable bits: mie.MEIE = 0 holds the interrupt off even with MIE = 1
    (mip shows the line); and mret copies MPIE into MIE: with MPIE cleared first, MIE is
    0 after mret, so a jump then waits until MIE is set again"""
    # body: 0-1 li, 2 csrrc mie, 3-4 addi, 5 csrrs mip, 6 csrrs mie, 7-8 addi,
    #       9-10 li, 11 csrrc mstatus, 12 auipc, 13 addi, 14 csrrw mepc, 15 mret,
    #       16 csrrs mstatus, 17-18 addi, 19 csrrsi, 20-21 addi, 22-23 sw
    body = li(1, 1 << 11) + [csrrc(0, CSR_MIE, 1), i_op("addi", 2, 0, 2), i_op("addi", 3, 0, 3),
                             csrrs(4, CSR_MIP, 0), csrrs(0, CSR_MIE, 1), i_op("addi", 6, 0, 6),
                             i_op("addi", 7, 0, 7)]
    body += li(8, 0x80) + [csrrc(0, CSR_MSTATUS, 8), auipc(9, 0), i_op("addi", 9, 9, 16),
                           csrrw(0, CSR_MEPC, 9), mret(),                 # to the next instruction
                           csrrs(10, CSR_MSTATUS, 0), i_op("addi", 11, 0, 11), i_op("addi", 12, 0, 12),
                           csrrsi(0, CSR_MSTATUS, 8), i_op("addi", 13, 0, 13), i_op("addi", 14, 0, 14),
                           store("sw", 10, DBASE, 0), store("sw", 4, DBASE, 4)]
    return irq_case(body, [(3, 0, 0),        # MEIE 0: waits; taken on 8 (7 is right behind csrrs mie)
                           (16, 0, 0)], exit_reg=14)  # MIE 0 after mret: taken on 21


IRQ_PROGRAMS = [("irq_basic", irq_basic), ("irq_branch", irq_branch), ("irq_div", irq_div),
                ("irq_mmio", irq_mmio), ("irq_masked", irq_masked), ("irq_back2back", irq_back2back),
                ("irq_csr", irq_csr), ("irq_bits", irq_bits)]


# what board_check receives in the tests (scripts/board_check.py sends the same bytes)
BOARD_RX = b"hello from the PC 0123456789 !?#\x04"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--n", type=int, default=40, help="number of random programs")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--length", type=int, default=250, help="instructions per random program (about)")
    ap.add_argument("--no-smoke", action="store_true", help="don't touch the smoke suite")
    ap.add_argument("--rebuild-c", "--rebuild-smoke", dest="rebuild_c", action="store_true",
                    help="recompile the C programs (smoke, board_check, benchmarks, book_demo, lanes_check, tri_hello, lane_demo, lane_demo2, p3_bench, p4_demo, p4_speed, p4_speed2, lane_demo3, seg_demo) and remake their answers")
    a = ap.parse_args()
    OUT.mkdir(parents=True, exist_ok=True)

    directed = []
    for name, fn in DIRECTED:
        prog, dmem = fn()
        directed.append((name, emit(name, prog, dmem)))
    write_list("directed", directed)
    print(f"directed: {len(directed)} programs")

    # old random folders from a bigger --n would pile up; clear them first
    for old in OUT.glob("rand_*"):
        shutil.rmtree(old)
    entries = [(name, emit(name, prog, dmem)) for name, prog, dmem in random_programs(a.n, a.seed, a.length)]
    write_list("random", entries)
    print(f"random: {len(entries)} programs, seed {a.seed}")
    # freeze test: everything except programs that read the cycle counter (random
    # freezes change the cycle count, so those values would differ on purpose)
    write_list("all", [e for e in directed if e[0] not in TIMING_READERS] + entries)

    # Phase 3 custom instructions: answers from an ISS with the unit switched on
    custom_lm = []
    for suite, progs, kind, opts in (("custom_l", CUSTOM_L, "l", CORE_OPTS[0]),
                                     ("custom_m", CUSTOM_M, "m", CORE_OPTS[1])):
        for old in OUT.glob(f"c{kind}_rand_*"):
            shutil.rmtree(old)
        lst = []
        for name, fn in progs:
            prog, dmem = fn()
            lst.append((name, emit(name, prog, dmem, opts=opts)))
        lst += [(name, emit(name, prog, dmem, opts=opts)) for name, prog, dmem in custom_random(kind, 10, a.seed)]
        write_list(suite, lst)
        custom_lm += lst
        print(f"{suite}: {len(lst)} programs")
    write_list("custom_lm", custom_lm)          # both, for the freeze test (no exact cycle check there)

    # radix-4 divider (core M): the programs that divide, with core M's divide cost
    for old in OUT.glob("r4_*"):
        shutil.rmtree(old)
    r4 = []
    for name, fn in DIRECTED:
        if name in ("div", "cycle_read"):
            prog, dmem = fn()
            r4.append(("r4_" + name, emit("r4_" + name, prog, dmem, opts=CORE_OPTS[1])))
    for name, prog, dmem in random_programs(10, a.seed, a.length):
        r4.append(("r4_" + name, emit("r4_" + name, prog, dmem, opts=CORE_OPTS[1])))
    if (OUT / "smoke" / "imem.hex").exists():           # the C smoke program: every DIV/REM corner case
        r4.append(("r4_smoke", emit("r4_smoke", load_hex_words(OUT / "smoke" / "imem.hex"),
                                    load_hex_words(OUT / "smoke" / "dmem.hex"), max_steps=5_000_000,
                                    must_pass=True, opts=CORE_OPTS[1])))
    write_list("r4", r4)
    print(f"r4: {len(r4)} programs")

    # Step 28: core H's 3-stage core, with its own timing (h3_* folders)
    for old in OUT.glob("h3_*"):
        shutil.rmtree(old)
    h3 = []
    for name, fn in DIRECTED:
        prog, dmem = fn()
        h3.append(("h3_" + name, emit("h3_" + name, prog, dmem, opts=CORE3_OPTS)))
    for name, prog, dmem in random_programs(10, a.seed, a.length):
        h3.append(("h3_" + name, emit("h3_" + name, prog, dmem, opts=CORE3_OPTS)))
    if (OUT / "smoke" / "imem.hex").exists():
        h3.append(("h3_smoke", emit("h3_smoke", load_hex_words(OUT / "smoke" / "imem.hex"),
                                    load_hex_words(OUT / "smoke" / "dmem.hex"), max_steps=5_000_000,
                                    must_pass=True, opts=CORE3_OPTS)))
    write_list("core3", h3)
    write_list("core3_all", [e for e in h3 if e[0] != "h3_cycle_read"])     # for the freeze test
    print(f"core3: {len(h3)} programs")

    irq = []
    for name, fn in IRQ_PROGRAMS:
        prog, dmem, edges = fn()
        irq.append((name, emit(name, prog, dmem, opts=CORE3_OPTS, irq_at=edges)))
    write_list("irq", irq)
    print(f"irq: {len(irq)} programs")

    if not a.no_smoke:
        limit = compiled("smoke", a.rebuild_c)
        write_list("smoke", [("smoke", limit)] if limit else [])
    board = compiled("board_check", a.rebuild_c, rx_bytes=BOARD_RX)
    bench = compiled("benchmarks", a.rebuild_c)
    demo = compiled("book_demo", a.rebuild_c, feed=demo_feed())
    lanes = compiled("lanes_check", a.rebuild_c, feed=demo_feed())
    tri = compiled_tri("tri_hello", a.rebuild_c, feed=demo_feed())
    ldemo = compiled_tri("lane_demo", a.rebuild_c, feed=demo_feed())
    ldemo2 = compiled_tri("lane_demo2", a.rebuild_c, feed=demo_feed())
    p3 = compiled_tri("p3_bench", a.rebuild_c)                    # Phase 3: C vs the new instructions
    # Phase 4 mini demo: the saved image is used, like the other programs. Its p4_pred.h (the
    # predicted cycles) belongs to that exact image, and another GCC version would make a
    # different one, so it is rebuilt only with --rebuild-c (then run model/p4_demo_ref.py too)
    p4 = compiled_tri("p4_demo", a.rebuild_c, feed=demo_feed())
    # mini demo: hardware feed + books vs the same work in C, slope unit vs C (core L alone)
    p4s = compiled("p4_speed", a.rebuild_c, feed=demo_feed())
    # the same program on a second feed (512 messages, other seed, a few corrupted ones)
    p4s2 = compiled("p4_speed2", a.rebuild_c, feed=p4s2_feed())
    # C cycles vs hardware cycles on the 8-digit display (p4_speed's feed work, core L alone)
    segd = compiled("seg_demo", a.rebuild_c, feed=demo_feed())
    write_list("bench", [("benchmarks", bench)] if bench else [])

    # full-system suite for tb_soc (real UART, real counter): program folders + list
    prog, dmem, rx = soc_echo()
    soc = [("soc_echo", emit("soc_echo", prog, dmem, rx_bytes=rx))]
    prog, dmem = market_probe()
    soc.append(("market_probe", emit("market_probe", prog, dmem, feed=demo_feed())))
    soc += [e for e in directed if e[0] == "cycle_read"]
    if (OUT / "smoke.lst").exists():
        soc += [tuple(l.split()[:1] + [int(l.split()[1])]) for l in (OUT / "smoke.lst").read_text().splitlines() if l]
    if board:
        soc.append(("board_check", board))
    if bench:
        soc.append(("benchmarks", bench))
    if demo:
        soc.append(("book_demo", demo))
    if lanes:
        soc.append(("lanes_check", lanes))
    if tri:
        soc.append(("tri_hello", tri, 7))
    if ldemo:
        soc.append(("lane_demo", ldemo, 7))
    if ldemo2:
        soc.append(("lane_demo2", ldemo2, 7))
    if p3:
        soc.append(("p3_bench", p3, 7))
    if p4:
        soc.append(("p4_demo", p4, 7))
    if p4s:
        soc.append(("p4_speed", p4s))
    if p4s2:
        soc.append(("p4_speed2", p4s2))
    if segd:
        soc.append(("seg_demo", segd))
    write_list("soc", soc)
    print(f"soc: {len(soc)} programs")

    # Step 28: the system with core H = the 3-stage core (hft_soc CORE_H_KIND = 1); tb_soc
    # runs this list with +SOCLIST=soc_h3. lane_demo3: lane H polling vs the interrupt.
    ld3 = compiled_tri("lane_demo3", a.rebuild_c, feed=demo_feed(), options=CORE_OPTS_H3)
    write_list("soc_h3", [("lane_demo3", ld3, 7)] if ld3 else [])


if __name__ == "__main__":
    main()
