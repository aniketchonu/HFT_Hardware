#!/usr/bin/env python3
"""
book_model.py - the Python reference for the order book (Step 9, rtl/orderbook/order_book.v).

The book follows ONE stock (symbol SYM, a register) and keeps, for each side, the
best DEPTH price levels: a price and the total quantity resting at that price.
    bids: highest price first      asks: lowest price first
Level 0 is the best bid / best ask.

Why price levels and not single orders: in our feed a cancel or a trade names a
side and a price and takes quantity away there (model/feed_gen.py). The order id
is not needed to keep the book, so the hardware doesn't store it.

Rules for a message of our symbol (other symbols are ignored, still accepted):
  add      price already in the book -> quantity added (stops at 65535)
           new price -> inserted in order; levels behind it move down one place.
             If the side was full, the worst level falls out (counted: overflow).
             If the side is full and the new price is worse than all of them,
             the add is dropped (counted: overflow).
  cancel   price in the book -> quantity taken away; at 0 or below the level is
  trade      removed and the levels behind it move up one place.
           price not in the book -> nothing changes (counted: missing). This
             happens for a level that fell out of a full book, or for orders whose
             add message had a broken checksum and never reached the book.
  trade    also sets "last trade price" (whether or not the price was in the book)
Every message takes exactly 1 clock cycle in the hardware.

Counters stop at their largest value (16 bits).
"""
from dataclasses import dataclass, field

ADD, CANCEL, TRADE = 0, 1, 2
BID, ASK = 0, 1
QTY_MAX = 0xFFFF
CNT_MAX = 0xFFFF


@dataclass
class Book:
    depth: int = 8
    sym: int = 0
    bids: list = field(default_factory=list)      # [(price, qty)], best (highest) first
    asks: list = field(default_factory=list)      # [(price, qty)], best (lowest) first
    overflow: int = 0
    missing: int = 0
    last_trade: int = 0
    updates: int = 0                              # messages of our symbol

    def side(self, s):
        return self.bids if s == BID else self.asks

    @staticmethod
    def better(s, a, b):
        """is price a better than price b on side s"""
        return a > b if s == BID else a < b

    def apply(self, mtype, side, sym, price, qty):
        """one message; returns True if it was for our symbol"""
        if sym != self.sym:
            return False
        self.updates += 1
        lv = self.side(side)
        prices = [p for p, _ in lv]
        if mtype == TRADE:
            self.last_trade = price
        if mtype == ADD:
            if price in prices:
                i = prices.index(price)
                lv[i] = (price, min(QTY_MAX, lv[i][1] + qty))
            else:
                k = sum(1 for p in prices if self.better(side, p, price))
                if k >= self.depth:
                    self.overflow = min(CNT_MAX, self.overflow + 1)       # worse than a full side
                else:
                    lv.insert(k, (price, qty))
                    if len(lv) > self.depth:
                        lv.pop()                                          # worst level falls out
                        self.overflow = min(CNT_MAX, self.overflow + 1)
        else:
            if price in prices:
                i = prices.index(price)
                left = lv[i][1] - qty
                if left <= 0:
                    lv.pop(i)
                else:
                    lv[i] = (price, left)
            else:
                self.missing = min(CNT_MAX, self.missing + 1)
        return True

    def clear(self):
        self.bids, self.asks = [], []
        self.overflow = self.missing = self.last_trade = self.updates = 0

    def best(self):
        """(bid price, bid qty, ask price, ask qty); an empty side reads 0, 0"""
        b = self.bids[0] if self.bids else (0, 0)
        a = self.asks[0] if self.asks else (0, 0)
        return b[0], b[1], a[0], a[1]

    def snapshot_line(self, pad=None):
        """the line format of the expected-output files (hex):
        n_bid n_ask overflow missing last_trade, then DEPTH x (bid px qty), then DEPTH x (ask px qty);
        empty levels are 0 0. pad: write that many levels per side instead of DEPTH (the levels
        past DEPTH are 0 0, which is what the hardware's level read gives there)"""
        def levels(lv):
            full = lv + [(0, 0)] * ((pad or self.depth) - len(lv))
            return " ".join(f"{p:04x} {q:04x}" for p, q in full)
        return (f"{len(self.bids):x} {len(self.asks):x} {self.overflow:04x} {self.missing:04x} "
                f"{self.last_trade:04x} {levels(self.bids)} {levels(self.asks)}")
