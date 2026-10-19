#!/usr/bin/env python3
"""
gen_tri_vectors.py - test programs for three cores sharing one RAM (Step 14), with
the answers from model/multi_iss.py.

    python model/gen_tri_vectors.py

Writes tb/vectors/tri/:
    cases.lst                      "name max_cycles", one line per case
    <case>/c<i>/imem.hex dmem.hex  core i's program and data (i = 0 L, 1 M, 2 H)
    <case>/c<i>/exp_regs.hex       core i's registers at the end
    <case>/c<i>/exp_dmem.hex       core i's D-BRAM at the end
    <case>/c<i>/exp_cycles.txt     "cycles waits": cycles from reset release to its
                                   SYS_EXIT store, and cycles it waited for the shared RAM
    <case>/exp_shared.hex          the shared RAM at the end (256 words)

Cases:
    same_time   all three run the same loop on the same shared word at the same time:
                every access collides, the arbiter decides every time
    store_storm back-to-back stores from all three cores: all three ask on every cycle
    pingpong    L writes a number, M waits for it and passes it on (+1), H the same, back
                to L: real message passing, cores polling the shared RAM
    div_store   stores to the shared RAM with a divide right behind them, while the other
                cores keep the RAM busy (the store waits for the divide, then for the arbiter)
    one_core    only core H uses the shared RAM: no waiting at all
    rand_<n>    random programs (ALU, multiply, divide, branches, loops, D-BRAM and shared
                RAM loads and stores in a small window, so the cores collide and see each
                other's data)
Same seeds -> same files.
"""
import random
import shutil
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hw_defs as H                                                    # noqa: E402
from rv32_asm import NOP, branch, i_op, jal, li, load, r_op, store, write_hex   # noqa: E402
from multi_iss import TriCore                                          # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "tb/vectors/tri"
IWORDS = H.MEM_IMEM_BYTES // 4
DWORDS = H.MEM_DMEM_BYTES // 4
SWORDS = H.MEM_SHARED_BYTES // 4
MMIO, DBASE, LOOPC, SH = 30, 31, 29, 28        # x28 = 0xF000_1000 (shared RAM)
EXIT_OFF = H.ADDR_SYS + H.SYS_EXIT_OFF - (H.MMIO_PREFIX << 28)
WORK = list(range(5, 16))                      # registers random code may change


def prologue():
    return li(MMIO, H.MMIO_PREFIX << 28) + li(DBASE, H.MEM_DMEM_BASE) + li(SH, H.ADDR_SHARED)


def epilogue(exit_reg):
    return [store("sw", exit_reg, MMIO, EXIT_OFF), jal(0, 0)]


def loop(body, times, counter=LOOPC):
    """counter = times; do body; while (--counter)"""
    p = li(counter, times)
    p += body
    p += [i_op("addi", counter, counter, -1), branch("bne", counter, 0, -4 * (len(body) + 1))]
    return p


# ---------------------------------------------------------------- cases
def same_time():
    body = [load("lw", 5, SH, 0), i_op("addi", 5, 5, 1), store("sw", 5, SH, 0),
            load("lw", 6, SH, 4), r_op("add", 7, 7, 6), store("sw", 7, SH, 4)]
    prog = prologue() + li(7, 1) + loop(body, 40) + [load("lw", 10, SH, 0)] + epilogue(10)
    return [(prog, []) for _ in range(3)]


def store_storm():
    """back-to-back stores: a store is in MEM for one cycle, so all three cores ask on
    every cycle at once - the hardest case for the arbiter (each core waits 2 of 3)"""
    progs = []
    for core in range(3):
        p = prologue() + li(5, 1000 * (core + 1))
        for k in range(40):
            p += [store("sw", 5, SH, 4 * (k % 4)), store("sw", 5, SH, 64 + 4 * core)]
            p += [i_op("addi", 5, 5, 1)] if k % 8 == 7 else []
        p += [load("lw", 10, SH, 0)] + epilogue(10)
        progs.append((p, []))
    return progs


def pingpong(rounds=6):
    """slot 0: L -> M, slot 1: M -> H, slot 2: H -> L. Each core waits until its input
    slot holds the round number it expects, then writes it + 1 to its output slot."""
    progs = []
    for core, (inp, out) in enumerate(((2, 0), (0, 1), (1, 2))):
        p = prologue() + li(5, 0)                 # x5 = value expected / last seen
        if core == 0:
            p += [i_op("addi", 6, 0, 1), store("sw", 6, SH, 4 * out), i_op("addi", 5, 0, 3)]   # start the ball
            n = rounds - 1
        else:
            p += [i_op("addi", 5, 0, core)]
            n = rounds
        body = []
        wait = [load("lw", 6, SH, 4 * inp), branch("bne", 6, 5, -4)]       # wait for x5 in the input slot
        body += wait + [i_op("addi", 6, 6, 1), store("sw", 6, SH, 4 * out), i_op("addi", 5, 5, 3)]
        p += loop(body, n)
        if core == 0:
            p += [load("lw", 6, SH, 4 * inp), branch("bne", 6, 5, -4)]
        p += [r_op("add", 10, 6, 0)] + epilogue(10)
        progs.append((p, []))
    return progs


def div_store():
    progs = []
    for core in range(3):
        p = prologue() + li(7, 1000003 + core) + li(8, 7 + core)
        body = [store("sw", 7, SH, 8 + 4 * core), r_op("div", 6, 7, 8), r_op("add", 9, 9, 6),
                store("sw", 9, SH, 8), load("lw", 11, SH, 8 + 4 * ((core + 1) % 3)),
                r_op("rem", 12, 11, 8), store("sw", 12, SH, 0), r_op("divu", 13, 12, 8),
                r_op("xor", 9, 9, 11), i_op("addi", 7, 7, 13)]
        p += loop(body, 12 + 3 * core)
        p += [r_op("add", 10, 9, 12)] + epilogue(10)
        progs.append((p, []))
    return progs


def one_core():
    progs = []
    for core in range(3):
        p = prologue()
        if core == 2:
            p += loop([load("lw", 5, SH, 16), i_op("addi", 5, 5, 3), store("sw", 5, SH, 16),
                       store("sw", 5, SH, 20)], 30)
        else:
            p += loop([i_op("addi", 5, 5, 7), r_op("mul", 6, 5, 5), store("sw", 6, DBASE, 4 * core)], 25)
        p += [r_op("add", 10, 5, 0)] + epilogue(10)
        progs.append((p, []))
    return progs


def random_core(rng, core):
    p = prologue()
    for r in WORK:
        p += li(r, rng.getrandbits(32))
    block = []
    n = rng.randint(40, 70)
    while len(block) < n:
        k = rng.random()
        rd, a, b = rng.choice(WORK), rng.choice(WORK), rng.choice(WORK)
        if k < 0.22:
            block.append(r_op(rng.choice(["add", "sub", "xor", "or", "and", "sll", "srl", "sra", "slt", "sltu",
                                          "mul", "mulh", "mulhu"]), rd, a, b))
        elif k < 0.30:
            block.append(i_op(rng.choice(["addi", "xori", "ori", "andi", "slti"]), rd, a, rng.randint(-2048, 2047)))
        elif k < 0.36:
            block.append(r_op(rng.choice(["div", "divu", "rem", "remu"]), rd, a, b))
        elif k < 0.48:
            block.append(store("sw", a, DBASE, 4 * rng.randint(0, 255)))
        elif k < 0.58:
            block.append(load("lw", rd, DBASE, 4 * rng.randint(0, 255)))
        elif k < 0.74:
            block.append(store("sw", a, SH, 4 * rng.randint(0, 15)))
            if rng.random() < 0.25:
                block.append(r_op(rng.choice(["div", "rem"]), rd, a, b))     # store with a divide behind it
        elif k < 0.92:
            block.append(load("lw", rd, SH, 4 * rng.randint(0, 15)))
        else:
            skip = rng.randint(1, 2)                                          # forward branch over 1-2
            block.append(branch(rng.choice(["beq", "bne", "blt", "bge", "bltu", "bgeu"]), a, b, 4 * (skip + 1)))
            for _ in range(skip):
                block.append(i_op("addi", rd, rd, rng.randint(1, 99)))
    p += loop(block, rng.randint(2, 4))
    p += [r_op("xor", 10, 5, 6), r_op("add", 10, 10, 7)] + epilogue(10)
    return p, []


CASES = [("same_time", same_time), ("store_storm", store_storm), ("pingpong", pingpong), ("div_store", div_store), ("one_core", one_core)]
N_RANDOM = 8


def emit(name, programs):
    sim = TriCore(programs).run()
    d = OUT / name
    d.mkdir(parents=True, exist_ok=True)
    for i, (prog, dmem) in enumerate(programs):
        c = sim.cores[i]
        if c.result.reason != "exit":
            raise SystemExit(f"{name} core {i}: stopped with '{c.result.reason}' - generator bug")
        cd = d / f"c{i}"
        cd.mkdir(exist_ok=True)
        write_hex(cd / "imem.hex", prog, IWORDS)
        write_hex(cd / "dmem.hex", dmem, DWORDS)
        write_hex(cd / "exp_regs.hex", c.result.regs, 32)
        write_hex(cd / "exp_dmem.hex", [int.from_bytes(c.dmem[4 * k:4 * k + 4], "little") for k in range(DWORDS)],
                  DWORDS)
        (cd / "exp_cycles.txt").write_text(f"{sim.cycles(i)} {sim.waits[i]}\n")
    write_hex(d / "exp_shared.hex", sim.shared, SWORDS)
    limit = max(sim.cycles(i) for i in range(3)) + 500
    stores = sum(1 for g in sim.grants if g[2])
    print(f"{name:10s}: cycles L/M/H {[sim.cycles(i) for i in range(3)]}, waited {sim.waits}, "
          f"{len(sim.grants)} shared accesses ({stores} stores), exit codes {[c.result.exit_code for c in sim.cores]}")
    return name, limit


def main():
    if OUT.exists():
        shutil.rmtree(OUT)
    OUT.mkdir(parents=True)
    entries = [emit(name, fn()) for name, fn in CASES]
    for n in range(N_RANDOM):
        rng = random.Random(1400 + n)
        entries.append(emit(f"rand_{n}", [random_core(rng, c) for c in range(3)]))
    (OUT / "cases.lst").write_text("".join(f"{n} {lim}\n" for n, lim in entries))


if __name__ == "__main__":
    main()
