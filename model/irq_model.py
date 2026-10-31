#!/usr/bin/env python3
"""
irq_model.py - the Python reference for lane H's interrupt latch (Step 28).

The latch sits in rtl/mmio/market_regs.v, at lane H's register IRQ (0xF000_0340):
    read   bit0 = pending (a jump happened since the last clear), bit1 = enable
    write  bit1 = enable (as written); bit0 = 1 clears pending (0 leaves it)
    line   = pending AND enable: the interrupt line to core H (rtl/core3/core3_csr.v)
A jump (rtl/lanes/jump_unit.v: a step over T) sets pending on its edge. If a jump and
a clear land on the same edge, the jump wins (the new jump must not be lost).
After reset: pending 0, enable 0, so nothing changes for programs that don't use it.

Edges: e = the clock edge number, as everywhere in the models (market_model.py).
    latch.set_on(e)            a jump on edge e
    latch.write(value, e)      a store to IRQ on edge e
    latch.state(e)             (pending, enable) just after edge e
    latch.line(e)              the interrupt line just after edge e
    latch.read(s)              what a load with sample edge s reads (as after edge s - 1,
                               like every MMIO register, see market_model.py)
Calls may come in any order: the latch keeps the whole history and replays it.

IrqDevice is the same latch with its jumps on a fixed list of edges: tb_core.v's
pretend interrupt device, for the core-level interrupt tests (gen_core_vectors.py
"irq" suite writes the list to irq_at.txt; tb_core.v reads it).
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hw_defs as H  # noqa: E402

IRQ_PENDING = 1
IRQ_ENABLE = 2


class IrqLatch:
    def __init__(self):
        self.sets = []                 # edges with a jump
        self.writes = []               # (edge, value)

    def set_on(self, e):
        self.sets.append(e)

    def write(self, value, e):
        self.writes.append((e, value))

    def clear(self, e):
        """everything back to the reset state from edge e on (not used by the
        latch itself: market_regs.v keeps it over a feed START)"""
        self.sets = [s for s in self.sets if s < e]
        self.writes = [w for w in self.writes if w[0] < e] + [(e, 0)]

    def state(self, e):
        pending = enable = 0
        events = sorted([(w[0], 0, w[1]) for w in self.writes if w[0] <= e]
                        + [(s, 1, 0) for s in self.sets if s <= e])
        for _, kind, value in events:           # on one edge: the write first, then the jump
            if kind == 0:
                enable = (value >> 1) & 1
                if value & IRQ_PENDING:
                    pending = 0
            else:
                pending = 1
        return pending, enable

    def line(self, e):
        pending, enable = self.state(e)
        return bool(pending and enable)

    def read(self, s):
        pending, enable = self.state(s - 1)
        return pending | (enable << 1)


class IrqDevice(IrqLatch):
    """tb_core.v's pretend interrupt device: the latch at lane H's IRQ address, with
    jumps on the edges in set_edges"""
    ADDR = H.ADDR_LANE_H + H.LANE_IRQ_OFF

    def __init__(self, set_edges=()):
        super().__init__()
        self.sets = sorted(set_edges)

    def owns(self, addr):
        return addr == self.ADDR
