#!/usr/bin/env python3
"""
mom_model.py - the Python reference for rtl/lanes/mom_unit.v (Step 20): lane M's
history of the last 16 middle prices and their slope.

    slope_of(hist)        sum of (2i - 15) * hist[i], hist[0] the oldest of 16
    Mom()                 the unit, edge by edge:
        m.edge(clear, upd, bid, ask)   one clock edge with these inputs
        m.slope, m.count, m.busy, m.valid   what the registers hold after it

Rules (the same text as the Verilog): a new price x = bid + ask goes in when the
book took a message of its stock and both sides have a price; once the history is
full, every new price starts a run that finishes 17 edges later (a new price in
between starts again); clear wins and empties everything.

IND register of lane M (market_regs.v): ind_value(slope, count, busy, valid)
    [24:0] slope (two's complement), [29:25] count, [30] busy, [31] valid
"""

N = 16                              # prices in the history
WEIGHTS = [2 * i - 15 for i in range(N)]
LATENCY = 17                        # a run started on edge E finishes on edge E + 17


def slope_of(hist):
    return sum(w * h for w, h in zip(WEIGHTS, hist))


def ind_value(slope, count, busy, valid):
    return (int(valid) << 31) | (int(busy) << 30) | ((count & 0x1F) << 25) | (slope & 0x1FFFFFF)


class Mom:
    def __init__(self):
        self.clear()

    def clear(self):
        self.hist = [0] * N
        self.count = 0
        self.busy = False
        self.valid = False
        self.slope = 0
        self.left = 0               # edges until the running slope finishes

    def edge(self, clear, upd, bid, ask):
        if clear:
            self.clear()
            return
        if upd and bid and ask:
            self.hist = self.hist[1:] + [bid + ask]
            self.count = min(N, self.count + 1)
            self.busy = self.count == N
            self.left = LATENCY if self.busy else 0
            return
        if self.busy:
            self.left -= 1
            if self.left == 0:
                self.slope = slope_of(self.hist)
                self.busy = False
                self.valid = True
