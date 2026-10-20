#!/usr/bin/env python3
"""
gen_ema_vectors.py - test data for tb/lanes/tb_ema_unit.v (Step 19), with the answers
from model/ema_model.py.

    python model/gen_ema_vectors.py

Writes tb/vectors/ema/ema_vec.txt, one line per clock edge (hex):
    "clear k upd bid ask  valid avg"   inputs during the cycle before the edge, then
                                       what the unit must hold after the edge
The edges cover: the first value after a clear, prices rising and falling (the
negative steps must round down), bid or ask 0 (no update), bid and ask 65535 (the
widest x), every k from 0 to 15, k changed in the middle of a run, a clear on the
same edge as an update (the clear wins), updates on back-to-back edges and long gaps.
Same seed -> same file.
"""
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ema_model import ema_step                             # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "tb/vectors/ema"
N = 20000


def edges(seed=19):
    r = random.Random(seed)
    avg, valid, k, price = 0, False, 3, 17000
    rows = []

    def edge(clear, upd, bid, ask):
        nonlocal avg, valid
        if clear:
            avg, valid = 0, False
        elif upd:
            avg, valid = ema_step(avg, valid, bid, ask, k)
        rows.append((clear, k, upd, bid, ask, int(valid), avg))

    # hand-picked first: first value, a rise, a fall, an empty side, the widest x
    edge(0, 1, 100, 104)
    edge(0, 1, 110, 114)
    edge(0, 1, 90, 94)
    edge(0, 1, 0, 94)
    edge(0, 1, 90, 0)
    edge(1, 1, 50, 60)                       # clear and update on one edge: clear wins
    edge(0, 1, 65535, 65535)
    edge(0, 1, 1, 1)
    for kk in range(16):                     # every k, a jump up and a jump down
        k = kk
        edge(0, 1, 30000, 30010)
        edge(0, 1, 60000, 60010)
        edge(0, 1, 5, 7)
    k = 3
    while len(rows) < N:
        if r.random() < 0.002:
            k = r.randrange(16)
        if r.random() < 0.01:
            price = r.randrange(1, 65000)    # a jump
        price = min(65000, max(1, price + r.randrange(-6, 7)))
        spread = r.randrange(1, 30)
        bid = 0 if r.random() < 0.03 else price
        ask = 0 if r.random() < 0.03 else min(65535, price + spread)
        upd = int(r.random() < 0.6)
        clear = int(r.random() < 0.004)
        edge(clear, upd, bid, ask)
    return rows


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    rows = edges()
    with open(OUT / "ema_vec.txt", "w", newline="\n") as f:
        for clear, k, upd, bid, ask, valid, avg in rows:
            f.write(f"{clear:x} {k:x} {upd:x} {bid:04x} {ask:04x} {valid:x} {avg:07x}\n")
    print(f"ema: {len(rows)} edges, {sum(1 for x in rows if x[0])} clears")


if __name__ == "__main__":
    main()
