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

    sim = TriCore([(imem0, dmem0), (imem1, dmem1), (imem2, dmem2)], feed=None)
    sim.run()
    sim.cores[i].result   (regs, exit_code, uart, ...)   sim.cycles(i)   sim.shared   sim.waits

Since Step 15 the cores also share the trading hardware (market_model.Market, one per
system, each core's lane counter = its own counter) and the mailbox
(mailbox_model.Mailbox). Those accesses never wait, but they change shared state, so
the model runs them in edge order too: on an edge, first the shared RAM's grant, then
the reads, then the writes (a read sees the registers after the edge before). A core's
SYS_EXIT store is ordered the same way: from then on core L may use that core's lane.

Step 28: a core can be core H's 3-stage core (option {"core3": True}). Its loads and
stores ask one edge earlier (its memory stage is the 3rd, not the 4th: ISS.t["ask_edge"]),
and its interrupt line is lane H's latch in the market (market_model.Market.irq_line).
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hw_defs as H                                                  # noqa: E402
from rv32im_iss import ISS, SimError, is_div, is_shared, sx   # noqa: E402
from market_model import Market, owns as market_owns                 # noqa: E402
from mailbox_model import Mailbox, owns as mailbox_owns              # noqa: E402

ASK_EDGE = 4                     # 5-stage core: model cycles before the instruction -> edge of its MEM
                                 # cycle (each core's own value: ISS.t["ask_edge"])
PRIORITY = (2, 0, 1)             # H, L, M
SHARED_WORDS = H.MEM_SHARED_BYTES // 4


def mem_access(core):
    """(kind, is_store, address) for the core's next instruction if it is a load or
    store that other cores can see: kind "shared" (the shared RAM, through the
    arbiter) or "ordered" (market, mailbox, SYS_EXIT). Else None."""
    pc = core.pc
    if pc % 4 or not (0 <= pc < len(core.imem) * 4):
        return None
    ins = core.imem[pc // 4]
    op = ins & 0x7F
    a = core.x[(ins >> 15) & 0x1F]
    if op == 0x03:
        addr, store = (a + sx(ins >> 20, 12)) & 0xFFFFFFFF, False
    elif op == 0x23:
        addr, store = (a + sx(((ins >> 25) << 5) | ((ins >> 7) & 0x1F), 12)) & 0xFFFFFFFF, True
    else:
        return None
    if is_shared(addr):
        return "shared", store, addr
    if market_owns(addr) or mailbox_owns(addr) or (store and addr == H.ADDR_SYS + H.SYS_EXIT_OFF):
        return "ordered", store, addr
    return None


class _MarketIrq:
    """core H's interrupt source in the system: lane H's latch (market_regs.v irq_h)"""
    def __init__(self, market):
        self.market = market

    def line(self, e):
        return self.market.irq_line(e)


class TriCore:
    def __init__(self, programs, shared_init=(), feed=None, options=None):
        """options: optional list, one dict per core, passed to ISS (Phase 3), e.g.
        [{"ema": True}, {"mac": True}, {}]. None = every core is the plain RV32IM core."""
        self.shared = list(shared_init) + [0] * (SHARED_WORDS - len(list(shared_init)))
        self.mailbox = Mailbox()
        self.market = Market(feed) if feed is not None else None
        self.exit_edge = [None, None, None]
        self.cores = []
        for i, (imem, dmem) in enumerate(programs):
            c = ISS(imem, dmem, **(options[i] if options else {}))
            c.core_id = i
            c.shared = self.shared
            c.mailbox = self.mailbox
            if self.market is not None:
                c.market = self.market
                self.market.bases[i] = c.counter_base
                if c.core3:
                    c.irq = _MarketIrq(self.market)          # Step 28: lane H's interrupt line
            self.cores.append(c)
        if self.market is not None:
            self.market.owner_done = (lambda lane, e: self.exit_edge[lane] is not None
                                      and self.exit_edge[lane] <= e - 1)
        n = len(self.cores)
        self.done = [False] * n
        self.pending = [None] * n                     # (edge, kind, is_store) the core is waiting on
        self.waited = [0] * n                         # cycles waited in a row so far
        self.waits = [0] * n
        self.grants = []                              # (edge, core, is_store) shared RAM, in grant order

    def cycles(self, i):
        """cycles from reset release to the SYS_EXIT store, like tb_core's C8"""
        return self.cores[i].core_cycles()

    def _step(self, i, edge=None):
        c = self.cores[i]
        c.step()
        c.result.steps += 1
        if c.result.reason:
            self.done[i] = True
            c.result.regs = list(c.x)
            if c.result.reason == "exit" and edge is not None:
                self.exit_edge[i] = edge

    def run(self, max_steps=5_000_000):
        n = len(self.cores)
        total = 0
        while not all(self.done):
            total += 1
            if total > max_steps:
                raise SimError("multi_iss: max_steps")
            asking = [i for i in range(n) if not self.done[i] and self.pending[i] is not None]
            e_min = min(self.pending[i][0] for i in asking) if asking else None
            # a core that could still ask on an edge <= e_min has to be run first
            free = [i for i in range(n) if not self.done[i] and self.pending[i] is None
                    and (e_min is None or self.cores[i].model_cycles() + self.cores[i].t["ask_edge"] <= e_min)]
            if free:
                i = min(free, key=lambda k: (self.cores[k].model_cycles(), k))
                acc = mem_access(self.cores[i])
                if acc is None:
                    self._step(i)
                else:
                    c = self.cores[i]
                    e = c.model_cycles() + c.t["ask_edge"]
                    if acc[1] and is_div(c.imem[c.pc // 4 + 1] if c.pc // 4 + 1 < len(c.imem) else 0):
                        e += c.div_penalty               # a store waits for the divide behind it
                    self.pending[i] = (e, acc[0], acc[1])
                continue
            now = [i for i in asking if self.pending[i][0] == e_min]
            # the shared RAM: the arbiter decides
            sh = [i for i in now if self.pending[i][1] == "shared"]
            if sh:
                longest = max(self.waited[i] for i in sh)
                pool = [i for i in sh if self.waited[i] == longest]
                win = next(k for k in PRIORITY if k in pool)
                for i in sh:
                    if i == win:
                        self.grants.append((e_min, i, self.pending[i][2]))
                        self.pending[i] = None
                        self.waited[i] = 0
                        self._step(i, e_min)
                    else:
                        self.cores[i].extra_cycles += 1
                        self.waits[i] += 1
                        self.pending[i] = (e_min + 1, "shared", self.pending[i][2])
                        self.waited[i] += 1
            # everything else on this edge: reads first, then writes
            rest = [i for i in now if self.pending[i] is not None and self.pending[i][1] == "ordered"]
            for i in sorted(rest, key=lambda k: (self.pending[k][2], k)):
                self.pending[i] = None
                self._step(i, e_min)
        return self
