#!/usr/bin/env python3
"""
gen_mom_vectors.py - test data for tb/lanes/tb_mom_unit.v (Step 20), with the answers
from model/mom_model.py.

    python model/gen_mom_vectors.py

Writes tb/vectors/mom/mom_vec.txt, one line per clock edge (hex):
    "clear upd bid ask  slope count busy valid"   inputs during the cycle before the
                                                  edge, then what the unit must hold after it
(slope as 25-bit two's complement). The edges cover: the history filling up (no slope
before 16 prices), a steady rise and a steady fall (slope sign), a flat price (slope 0),
the widest prices (65535 + 65535), new prices every edge (every run restarted), new
prices every 5 edges (restarted mid-run), quiet stretches (runs finish), empty sides
(no new price), and clears, also on the edge of a new price (the clear wins).
Same seed -> same file.
"""
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from mom_model import Mom                                   # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "tb/vectors/mom"
N = 30000


def edges(seed=20):
    r = random.Random(seed)
    m = Mom()
    rows = []

    def edge(clear, upd, bid, ask):
        m.edge(clear, upd, bid, ask)
        rows.append((clear, upd, bid, ask, m.slope & 0x1FFFFFF, m.count, int(m.busy), int(m.valid)))

    def quiet(n):
        for _ in range(n):
            edge(0, 0, 0, 0)

    for i in range(20):                       # a steady rise, one price every 2 edges
        edge(0, 1, 1000 + 3 * i, 1004 + 3 * i)
        quiet(1)
    quiet(20)                                 # the last run finishes
    for i in range(16):                       # a steady fall, all at once: every run restarted
        edge(0, 1, 5000 - 7 * i, 5002 - 7 * i)
    quiet(20)
    for i in range(16):                       # flat: slope 0
        edge(0, 1, 300, 302)
        quiet(3)
    quiet(20)
    for i in range(16):                       # the widest prices, alternating with tiny ones
        edge(0, 1, 65535 if i % 2 else 1, 65535 if i % 2 else 1)
    quiet(20)
    edge(1, 1, 400, 401)                      # clear on the edge of a new price: clear wins
    quiet(3)
    price = 20000
    while len(rows) < N:
        g = r.random()
        if g < 0.002:
            edge(1, int(r.random() < 0.5), price, price + 2)
            continue
        if g < 0.05:
            quiet(r.randrange(15, 25))        # let a run finish
            continue
        price = min(65000, max(1, price + r.randrange(-40, 41)))
        bid = 0 if r.random() < 0.03 else price
        ask = 0 if r.random() < 0.03 else price + r.randrange(1, 20)
        edge(0, int(r.random() < 0.4), bid, ask)
    return rows


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    rows = edges()
    with open(OUT / "mom_vec.txt", "w", newline="\n") as f:
        for clear, upd, bid, ask, slope, count, busy, valid in rows:
            f.write(f"{clear:x} {upd:x} {bid:04x} {ask:04x} {slope:07x} {count:x} {busy:x} {valid:x}\n")
    fin = sum(1 for a, b in zip(rows, rows[1:]) if a[6] and not b[6] and not b[0] and not b[1])
    print(f"mom: {len(rows)} edges, {sum(1 for x in rows if x[0])} clears, {fin} slopes finished")


if __name__ == "__main__":
    main()
