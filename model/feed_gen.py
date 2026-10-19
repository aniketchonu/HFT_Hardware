#!/usr/bin/env python3
"""
feed_gen.py - make a test market feed for the feed BRAM.

Every message is consistent: a cancel or trade only removes quantity that is
really sitting in the book at that price and side. The book never crosses (a bid
at or above the best ask, or an ask at or below the best bid): when the price has
moved so far that a new order would cross, the step becomes a trade that takes out
the crossing level on the other side instead, like an exchange matching it (Step 10). Each symbol belongs to a
volatility class, and its price moves like that class:
    L (low)  : small wobble around a fixed average   -> mean reversion lane
    M (mid)  : slow steady trend up or down           -> momentum lane
    H (high) : mostly calm, with sudden big jumps     -> jump-detector lane

Outputs (default folder: tb/vectors/feed):
    feed.hex          one 64-bit message per line, for $readmemh in feed_bram
    feed.csv          the same messages, readable, with the fields
    class_table.hex   32 lines, 2-bit class per symbol (0=L 1=M 2=H 3=ignore)
    classes.csv       symbol -> class, readable

Examples:
    python model/feed_gen.py                       # 1024 messages, seed 1
    python model/feed_gen.py --n 200 --seed 7
    python model/feed_gen.py --bad-every 50        # a bad checksum about every 50th msg (adds only)
"""
import argparse
import csv
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from msg import ADD, BID, ASK, CANCEL, TRADE, Msg, calc_checksum, unpack  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
CLASS_L, CLASS_M, CLASS_H, CLASS_IGNORE = 0, 1, 2, 3
CLASS_NAMES = {CLASS_L: "L", CLASS_M: "M", CLASS_H: "H", CLASS_IGNORE: "ignore"}
FEED_BRAM_DEPTH = 1024


def default_classes(n_symbols):
    """symbols 0-3 L, 4-7 M, 8-11 H by default; anything beyond n_symbols is ignored."""
    table = [CLASS_IGNORE] * 32
    for s in range(n_symbols):
        table[s] = (CLASS_L, CLASS_M, CLASS_H)[min(s // 4, 2)] if n_symbols >= 3 else s % 3
    return table


class SymbolState:
    def __init__(self, sym, cls, rng):
        self.sym, self.cls, self.rng = sym, cls, rng
        self.mid = rng.randint(2000, 30000)   # mid price in ticks
        self.anchor = self.mid
        self.trend = rng.choice((-1, 1))
        self.levels = {BID: {}, ASK: {}}     # price -> qty

    def step_price(self):
        r = self.rng
        if self.cls == CLASS_L:                       # wobble, pulled back to anchor
            self.mid += r.randint(-2, 2) + (1 if self.mid < self.anchor else -1 if self.mid > self.anchor else 0)
        elif self.cls == CLASS_M:                     # trend, occasionally flips
            if r.random() < 0.02:
                self.trend = -self.trend
            self.mid += self.trend * r.randint(0, 3)
        else:                                         # calm, then sudden jumps
            self.mid += r.randint(-1, 1)
            if r.random() < 0.05:
                self.mid += r.choice((-1, 1)) * r.randint(80, 300)
        self.mid = max(500, min(60000, self.mid))

    def spread_ticks(self):
        return {CLASS_L: 1, CLASS_M: 3, CLASS_H: 8}.get(self.cls, 2)

    def plan_add(self):
        """side, price, qty of the next new order (not placed yet)"""
        r = self.rng
        side = r.choice((BID, ASK))
        gap = self.spread_ticks() * (1 + r.randint(0, 5))
        price = self.mid - gap if side == BID else self.mid + gap
        price = max(1, min(0xFFFF, price))
        return side, price, r.randint(1, 500)

    def crossing(self, side, price):
        """the best level on the other side that this order would cross, or None"""
        if side == BID:
            asks = [p for p in self.levels[ASK] if p <= price]
            return (ASK, min(asks)) if asks else None
        bids = [p for p in self.levels[BID] if p >= price]
        return (BID, max(bids)) if bids else None

    def place(self, side, price, qty):
        book = self.levels[side]
        book[price] = min(0xFFFF, book.get(price, 0) + qty)

    def remove(self, side, price, qty):
        book = self.levels[side]
        book[price] -= qty
        if book[price] == 0:
            del book[price]


def generate(n, seed, n_symbols, bad_every=0):
    rng = random.Random(seed)
    classes = default_classes(n_symbols)
    syms = [SymbolState(s, classes[s], rng) for s in range(n_symbols)]
    rows = []
    oid = 0
    bad_pending = False
    for i in range(n):
        st = rng.choice(syms)
        st.step_price()
        live = [(sd, p) for sd in (BID, ASK) for p in st.levels[sd]]
        roll = rng.random()
        if not live or roll < 0.6:
            side, price, qty = st.plan_add()
            cross = st.crossing(side, price)
            if cross:                                   # matched: trade out the crossing level
                side, price = cross
                qty = st.levels[side][price]
                mtype = TRADE
                st.remove(side, price, qty)
            else:
                st.place(side, price, qty)
                mtype = ADD
        else:
            side, price = rng.choice(live)
            have = st.levels[side][price]
            qty = rng.randint(1, have)
            mtype = CANCEL if roll < 0.8 else TRADE
            st.remove(side, price, qty)
        oid = (oid + 1) & 0xFFFF
        m = Msg(mtype, side, st.sym, oid, price, qty)
        # a broken checksum goes on the Nth message if it is an add, else on the next add:
        # a dropped add only means a level is missing (later cancels of it are counted),
        # but a dropped cancel or trade would leave a stale level that can cross the book
        if bad_every > 0 and (i + 1) % bad_every == 0:
            bad_pending = True
        bad = bad_pending and mtype == ADD
        if bad:
            bad_pending = False
        rows.append((m, m.pack(corrupt_checksum=bad), not bad))
    return rows, classes


def write_outputs(rows, classes, out_dir):
    out_dir.mkdir(parents=True, exist_ok=True)
    with open(out_dir / "feed.hex", "w", newline="\n") as f:
        for _, word, _ in rows:
            f.write(f"{word:016X}\n")
    with open(out_dir / "feed.csv", "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["idx", "hex", "type", "side", "symbol", "class", "order_id", "price", "qty", "checksum_ok"])
        for i, (m, word, ok) in enumerate(rows):
            w.writerow([i, f"{word:016X}", m.mtype, m.side, m.symbol, CLASS_NAMES[classes[m.symbol]],
                        m.order_id, m.price, m.qty, int(ok)])
    with open(out_dir / "class_table.hex", "w", newline="\n") as f:
        for c in classes:
            f.write(f"{c:01X}\n")
    with open(out_dir / "classes.csv", "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["symbol", "class"])
        for s, c in enumerate(classes):
            w.writerow([s, CLASS_NAMES[c]])


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--n", type=int, default=FEED_BRAM_DEPTH, help="number of messages (max 1024 for the BRAM)")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--symbols", type=int, default=12, help="how many symbols are traded (max 32)")
    ap.add_argument("--bad-every", type=int, default=0,
                    help="corrupt the checksum of every Nth message (the next add if it isn't one)")
    ap.add_argument("--out", default=str(ROOT / "tb/vectors/feed"))
    a = ap.parse_args(argv)
    if not 1 <= a.symbols <= 32:
        ap.error("--symbols must be 1..32")
    if a.n > FEED_BRAM_DEPTH:
        print(f"warning: {a.n} messages will not all fit in the {FEED_BRAM_DEPTH}-entry feed BRAM")
    rows, classes = generate(a.n, a.seed, a.symbols, a.bad_every)
    # sanity: every message we wrote unpacks back to itself
    for m, word, ok in rows:
        back, chk_ok = unpack(word)
        assert back == m and chk_ok == ok
    write_outputs(rows, classes, Path(a.out))
    print(f"wrote {len(rows)} messages to {a.out}")


if __name__ == "__main__":
    main()
