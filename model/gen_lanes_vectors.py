#!/usr/bin/env python3
"""
gen_lanes_vectors.py - test data for tb/feed/tb_market_lanes.v (Step 12), with the
answers from model/lanes_model.py (cycle by cycle).

    python model/gen_lanes_vectors.py

Writes tb/vectors/lanes/:
    cases.lst          one run per line: "name count cls_lo cls_hi symL symM symH" (hex for the table)
    holds_<name>.hex   one hex digit per clock edge, from edge 1 (edge 0 = START):
                       bit0 hold lane L, bit1 hold lane M, bit2 hold lane H for the cycle
                       before that edge
    exp_<name>.txt     line 1: "done_edge applied ign lane_L lane_M lane_H bad_chk bad_type waits"
                       then one line per message a book took, in order:
                       "edge lane ours <book after that edge, book_model.snapshot_line, 16 levels per side>"
The feed is tb/vectors/feed_test/feed.hex (12 stocks, made by gen_feed_vectors.py,
which this script runs first if it's missing). Same seeds -> same files.
"""
import random
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lanes_model import H, L, M, Lanes, make_table                 # noqa: E402
import hw_defs                                                     # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "tb/vectors/lanes"
FEED = ROOT / "tb/vectors/feed_test/feed.hex"
MAX_EDGES = 16000                  # the testbench's hold array is this long

# the classes feed_gen gives the 12 stocks of the test feed: 0-3 L, 4-7 M, 8-11 H
GEN_CLASSES = {s: (L, M, H)[s // 4] for s in range(12)}


def holds_none(n):
    return [0] * n


def holds_random(n, seed, p):
    rng = random.Random(seed)
    return [sum((1 << l) for l in range(3) if rng.random() < p[l]) for _ in range(n)]


def holds_bursts(n, seed, lanes, on=(20, 80), off=(5, 30)):
    """long holds on the given lanes: their queues fill up and the feed has to wait"""
    rng = random.Random(seed)
    out = [0] * n
    for l in lanes:
        e = rng.randint(0, 50)
        while e < n:
            k = rng.randint(*on)
            for j in range(e, min(n, e + k)):
                out[j] |= 1 << l
            e += k + rng.randint(*off)
    return out


# name, count, classes, (symL, symM, symH), holds
CASES = [
    ("free",      1024, GEN_CLASSES, (0, 6, 9), holds_none(MAX_EDGES)),
    ("light",     1024, GEN_CLASSES, (3, 4, 11), holds_random(MAX_EDGES, 1, (0.2, 0.2, 0.2))),
    ("m_burst",   1024, GEN_CLASSES, (1, 5, 8), holds_bursts(MAX_EDGES, 2, [M])),
    ("all_burst", 1024, GEN_CLASSES, (2, 7, 10), holds_bursts(MAX_EDGES, 3, [L, M, H], on=(5, 40), off=(5, 40))),
    ("remap",     1024, {s: (H, L, M)[s // 4] for s in range(12)}, (5, 10, 2),
     holds_random(MAX_EDGES, 4, (0.5, 0.1, 0.7))),
    ("one_lane",  700,  {3: L, 4: L}, (3, 0, 0), holds_random(MAX_EDGES, 5, (0.6, 0, 0))),
    ("short",     37,   {0: H, 1: M, 2: L, 6: L, 9: M}, (6, 9, 0), holds_bursts(MAX_EDGES, 6, [H], on=(30, 30))),
]


def main():
    if not FEED.exists():
        subprocess.run([sys.executable, str(ROOT / "model/gen_feed_vectors.py")], check=True)
    words = [int(w, 16) for w in FEED.read_text().split()]
    OUT.mkdir(parents=True, exist_ok=True)
    lst = []
    for name, count, classes, syms, holds in CASES:
        table = make_table(classes)
        sim = Lanes(words, table, syms)
        sim.start(count)
        lines = []
        while not sim.done():
            assert sim.edge < MAX_EDGES - 10, name
            before = len(sim.applied)
            sim.step([(holds[sim.edge] >> l) & 1 for l in range(3)])     # holds[k] is for edge k + 1
            for e, l, m in sim.applied[before:]:
                lines.append(f"{e} {l} {int(m.symbol == syms[l])} {sim.books[l].snapshot_line(pad=hw_defs.BOOK_MAX_DEPTH)}")
        lst.append(f"{name} {count} {table[0]:08x} {table[1]:08x} {syms[0]} {syms[1]} {syms[2]}")
        (OUT / f"holds_{name}.hex").write_text("".join(f"{h:x}\n" for h in holds))
        head = (f"{sim.edge} {len(sim.applied)} {sim.ign} {sim.lane_cnt[0]} {sim.lane_cnt[1]} {sim.lane_cnt[2]} "
                f"{sim.bad_chk} {sim.bad_type} {sim.waits}")
        (OUT / f"exp_{name}.txt").write_text(head + "\n" + "\n".join(lines) + "\n")
        per_lane = [sum(1 for _, l, _ in sim.applied if l == k) for k in range(3)]
        print(f"{name:10s} count {count:4d}: done after edge {sim.edge:5d}, to lanes L/M/H {per_lane}, "
              f"ignored {sim.ign}, feed waited {sim.waits} edges")
    (OUT / "cases.lst").write_text("\n".join(lst) + "\n")


if __name__ == "__main__":
    main()
