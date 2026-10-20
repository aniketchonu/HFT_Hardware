#!/usr/bin/env python3
"""
risk_model.py - the Python reference for rtl/lanes/risk_check.v (Step 22): the risk
checks on one lane's decisions.

    r = Risk(full)                 full = True for lane H (all five rules)
    r.cycle(e, ...)                one clock edge e with these inputs (see below);
                                   returns (is_order, accept, reasons)
    r.advance_to(e)                quiet edges up to e (only the token bucket moves)

The rules, the decision format and the reason bits are the same text as in the
Verilog. Reads (market_regs.v):
    RISK (+0x30) r.risk     RATE (+0x34) r.rate (lane H only)
    POS  (+0x38) (rejects << 16) | (pos & 0xFFFF)     REJ (+0x2C) last reasons
"""

R_POS, R_SIZE, R_BAND, R_RATE, R_KILL, R_COOL = (1 << i for i in range(6))
POS_MAX = 32767


def decode(word):
    """(is_order, buy, qty, price or 0) of a SIGNAL value"""
    side = word & 3
    is_order = side in (1, 2) and (word >> 2) & 0x3F == 0
    qty = (word >> 8) & 0xFF or 1
    return is_order, side == 1, qty, (word >> 16) & 0xFFFF


class Risk:
    def __init__(self, full):
        self.full = full
        self.risk = 0
        self.rate_r = 0
        self.pos = 0
        self.rejects = 0
        self.reason = 0
        self.tokens = 0
        self.cnt = 0
        self.at = -1                       # the state is as it is after edge `at`

    @property
    def rate(self):
        return self.rate_r if self.full else 0

    def _size(self):
        return self.rate_r & 0xFF if self.full else 0

    def _period(self):
        return max(1, self.rate_r >> 16)

    def advance_to(self, e):
        """quiet edges at + 1 .. e: the bucket ticks every P cycles (exactly as the counter does)"""
        n = e - self.at
        if n <= 0:
            return
        p = self._period()
        ticks = (self.cnt + n) // p
        self.cnt = (self.cnt + n) % p
        self.tokens = min(self._size(), self.tokens + ticks) if self._size() else self.tokens
        self.at = e

    def check(self, word, bid, ask, kill, cooling):
        """(is_order, reasons, new position) for a decision now"""
        is_order, buy, qty, px = decode(word)
        if px == 0:
            px = ask if buy else bid
        newpos = self.pos + qty if buy else self.pos - qty
        reasons = 0
        lim = self.risk & 0xFF
        if lim and abs(newpos) > lim:
            reasons |= R_POS
        if self.full:
            maxq, band = (self.risk >> 8) & 0xFF, self.risk >> 16
            if maxq and qty > maxq:
                reasons |= R_SIZE
            if band and (bid == 0 or ask == 0 or abs(2 * px - (bid + ask)) > 2 * band):
                reasons |= R_BAND
            if self._size() and self.tokens == 0:
                reasons |= R_RATE
        if kill:
            reasons |= R_KILL
        if cooling:
            reasons |= R_COOL
        return is_order, reasons, newpos

    def cycle(self, e, clear=False, sig_wr=False, word=0, bid=0, ask=0, kill=False, cooling=False,
              risk_wr=False, rate_wr=False, cfg=0):
        """one edge e; returns (is_order, accept, reasons) of a SIGNAL write on it"""
        self.advance_to(e - 1)
        is_order, reasons, newpos = self.check(word, bid, ask, kill, cooling)
        accept = sig_wr and is_order and reasons == 0
        reject = sig_wr and is_order and reasons != 0
        size, p = self._size(), self._period()
        # the bucket on this edge (with the state before the edge)
        tick = self.cnt >= p - 1
        t1 = self.tokens - (1 if accept and size else 0)
        t2 = t1 + 1 if tick and t1 < size else t1
        # registers after the edge
        if risk_wr:
            self.risk = cfg if self.full else cfg & 0xFF
        if rate_wr and self.full:
            self.rate_r = cfg
        if clear:
            self.pos, self.rejects, self.reason = 0, 0, 0
        elif accept:
            self.pos = max(-POS_MAX, min(POS_MAX, newpos))
        elif reject:
            self.rejects = min(0xFFFF, self.rejects + 1)
            self.reason = reasons
        if clear or (rate_wr and self.full):
            self.tokens = cfg & 0xFF if (rate_wr and self.full) else size
            self.cnt = 0
        else:
            self.tokens = t2
            self.cnt = 0 if tick else self.cnt + 1
        self.at = e
        return is_order, accept, reasons

    def pos_reg(self):
        return (self.rejects << 16) | (self.pos & 0xFFFF)
