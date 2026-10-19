#!/usr/bin/env python3
"""
multi_iss.py - three cores running at the same time, sharing one RAM (Step 14).

Each core is an ISS (rv32im_iss.py) with its own program and data memory. They
share the 1 KB shared RAM (0xF000_1000, rtl/mem/shared_ram.v) through the 3-way
arbiter (rtl/mem/arbiter3.v). The model runs them in lockstep, so it knows on
which clock cycle each core touches the shared RAM, which core gets it when two
or three want it at once, and how many cycles the others wait. So it predicts the
hardware exactly: final registers, memories, shared RAM, and the cycle each core
finishes on.

When a core wants the shared RAM (all cores start together, cycles counted from
reset release, "edge E" = the end of the cycle):
    a load or store is in MEM, and asks, in the cycle that ends on edge
        E = model_cycles (before the instruction, waits included) + 4
    except a store with a divide right behind it: the divide freezes the pipeline,
    so the store asks only when the divide is done (E + 33)
The arbiter, each cycle, among the cores asking:
    1. the core that has waited longest (in a row) first; 2. then H > L > M (core 2 > 0 > 1)
The winner's access happens on edge E (stores are visible to loads on later
edges); every loser waits one cycle (its extra_cycles + 1) and asks again on E + 1.

    sim = TriCore([(imem0, dmem0), (imem1, dmem1), (imem2, dmem2)])
    sim.run()
    sim.cores[i].result   (regs, exit_code, ...)   sim.cycles(i)   sim.shared   sim.waits
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hw_defs as H                                                  # noqa: E402
from rv32im_iss import ISS, DIV_PENALTY, PIPE_FILL, SimError, is_div, is_shared, sx   # noqa: E402

ASK_EDGE = 4                     # model cycles before the instruction -> edge of its MEM cycle
PRIORITY = (2, 0, 1)             # H, L, M
SHARED_WORDS = H.MEM_SHARED_BYTES // 4


def shared_access(core):
    """(is_store, address) if the core's next instruction is a load/store to the
    shared RAM, else None"""
    pc = core.pc
    if pc % 4 or not (0 <= pc < len(core.imem) * 4):
        return None
    ins = core.imem[pc // 4]
    op = ins & 0x7F
    a = core.x[(ins >> 15) & 0x1F]
    if op == 0x03:
        addr = (a + sx(ins >> 20, 12)) & 0xFFFFFFFF
        return (False, addr) if is_shared(addr) else None
    if op == 0x23:
        imm = sx(((ins >> 25) << 5) | ((ins >> 7) & 0x1F), 12)
        addr = (a + imm) & 0xFFFFFFFF
        return (True, addr) if is_shared(addr) else None
    return None


class TriCore:
    def __init__(self, programs, shared_init=()):
        self.shared = list(shared_init) + [0] * (SHARED_WORDS - len(list(shared_init)))
        self.cores = []
        for imem, dmem in programs:
            c = ISS(imem, dmem)
            c.shared = self.shared
            self.cores.append(c)
        self.done = [False] * len(self.cores)
        self.pending = [None] * len(self.cores)       # edge the core is asking on
        self.waited = [0] * len(self.cores)           # cycles waited in a row so far
        self.waits = [0] * len(self.cores)
        self.grants = []                              # (edge, core, is_store) in grant order

    def cycles(self, i):
        """cycles from reset release to the SYS_EXIT store, like tb_core's C8"""
        return self.cores[i].model_cycles() + PIPE_FILL

    def _step(self, i):
        c = self.cores[i]
        c.step()
        c.result.steps += 1
        if c.result.reason:
            self.done[i] = True
            c.result.regs = list(c.x)

    def run(self, max_steps=2_000_000):
        n = len(self.cores)
        total = 0
        while not all(self.done):
            total += 1
            if total > max_steps:
                raise SimError("multi_iss: max_steps")
            asking = [i for i in range(n) if not self.done[i] and self.pending[i] is not None]
            e_min = min(self.pending[i] for i in asking) if asking else None
            # a core that could still ask on an edge <= e_min has to be run first
            free = [i for i in range(n) if not self.done[i] and self.pending[i] is None
                    and (e_min is None or self.cores[i].model_cycles() + ASK_EDGE <= e_min)]
            if free:
                i = min(free, key=lambda k: (self.cores[k].model_cycles(), k))
                acc = shared_access(self.cores[i])
                if acc is None:
                    self._step(i)
                else:
                    c = self.cores[i]
                    e = c.model_cycles() + ASK_EDGE
                    if acc[0] and is_div(c.imem[c.pc // 4 + 1] if c.pc // 4 + 1 < len(c.imem) else 0):
                        e += DIV_PENALTY
                    self.pending[i] = e
                continue
            # everybody who can ask on e_min is asking: the arbiter decides
            now = [i for i in asking if self.pending[i] == e_min]
            longest = max(self.waited[i] for i in now)
            pool = [i for i in now if self.waited[i] == longest]
            win = next(k for k in PRIORITY if k in pool)
            for i in now:
                if i == win:
                    self.grants.append((e_min, i, shared_access(self.cores[i])[0]))
                    self._step(i)                   # the access happens (in grant order)
                    self.pending[i] = None
                    self.waited[i] = 0
                else:
                    self.cores[i].extra_cycles += 1
                    self.waits[i] += 1
                    self.pending[i] = e_min + 1
                    self.waited[i] += 1
        return self
