#!/usr/bin/env python3
"""
gen_jump_vectors.py - test data for tb/lanes/tb_jump_unit.v (Step 21), with the answers
from model/jump_model.py.

    python model/gen_jump_vectors.py

Writes tb/vectors/jump/jump_vec.txt, one line per clock edge (hex):
    "clear cfg_wr cfg_t cfg_n upd bid ask  t n step cool count cooling  jumped"
inputs during the cycle before the edge, then what the unit must hold after it, and
(Step 28) whether that edge records a jump (jump_unit.v's `jumped`, which sets lane H's
interrupt latch; also 1 when count is already stuck at 255).
The edges cover: the first price after a clear (no jump), small steps, jumps up and
down, a step exactly T (not a jump) and T + 1 (a jump), a jump during a cool-down
(starts it again), N = 0 (counted, nothing blocked) and N = 15, T and N written in
the middle (the update on the write's edge uses the old ones), the widest step
(131070, shown as 65535), count stopping at 255, empty sides, clears (also on an
update's edge). Same seed -> same file.
"""
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from jump_model import EMPTY, N_RESET, T_RESET, is_jump, jump_step         # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "tb/vectors/jump"
N_EDGES = 30000


def edges(seed=21):
    r = random.Random(seed)
    st, t, n = EMPTY, T_RESET, N_RESET
    rows = []

    def edge(clear=0, cfg=None, upd=0, bid=0, ask=0):
        nonlocal st, t, n
        ct, cn = cfg if cfg else (0, 0)
        jumped = int(not clear and bool(upd) and is_jump(st, bid, ask, t))
        if clear:
            st = EMPTY
        elif upd:
            st = jump_step(st, bid, ask, t, n)
        if cfg:
            t, n = ct, cn
        rows.append((clear, int(bool(cfg)), ct, cn, upd, bid, ask, t, n, st.step, st.cool, st.count, int(st.cool != 0), jumped))

    edge(upd=1, bid=1000, ask=1002)            # first price: remembered only
    edge(upd=1, bid=1010, ask=1012)            # step 20: no jump (N 0 anyway)
    edge(upd=1, bid=1100, ask=1102)            # step 180: a jump, but N 0: counted, not cooling
    edge(cfg=(20, 3))                          # T 20, N 3
    edge(upd=1, bid=1110, ask=1112)            # step exactly 20: not a jump
    edge(upd=1, bid=1121, ask=1122)            # step 21: a jump, cool 3
    edge(upd=1, bid=1121, ask=1122)            # cool 2
    edge(upd=1, bid=1200, ask=1202, cfg=(5, 15))   # a jump on a T/N write: still the old N 3
    edge(upd=1, bid=1201, ask=1202)            # cool 2
    edge(upd=1, bid=1300, ask=1301)            # a jump with N 15 now
    edge(upd=1, bid=0, ask=1301)               # empty side: nothing
    edge(upd=1, bid=1, ask=1)                  # widest step down
    edge(upd=1, bid=65535, ask=65535)          # widest step up: 131068 -> shown 65535
    edge(clear=1, upd=1, bid=500, ask=501)     # clear on an update's edge: clear wins
    edge(cfg=(0, 1))
    for i in range(300):                       # every change a jump: count stops at 255
        edge(upd=1, bid=2000 + (i % 2) * 50, ask=2002 + (i % 2) * 50)
    edge(cfg=(T_RESET, 3))
    price = 30000
    while len(rows) < N_EDGES:
        g = r.random()
        if g < 0.003:
            edge(clear=1, upd=int(r.random() < 0.5), bid=price, ask=price + 1)
            continue
        if g < 0.006:
            edge(cfg=(r.choice((0, 10, 40, 100, 65535)), r.randrange(16)), upd=int(r.random() < 0.5), bid=price, ask=price + 2)
            continue
        if r.random() < 0.03:
            price = min(65000, max(1, price + r.choice((-1, 1)) * r.randrange(30, 3000)))   # a jump
        else:
            price = min(65000, max(1, price + r.randrange(-8, 9)))
        bid = 0 if r.random() < 0.03 else price
        ask = 0 if r.random() < 0.03 else min(65535, price + r.randrange(1, 12))
        edge(upd=int(r.random() < 0.5), bid=bid, ask=ask)
    return rows


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    rows = edges()
    with open(OUT / "jump_vec.txt", "w", newline="\n") as f:
        for row in rows:
            clear, cfgw, ct, cn, upd, bid, ask, t, n, step, cool, count, cooling, jumped = row
            f.write(f"{clear:x} {cfgw:x} {ct:04x} {cn:x} {upd:x} {bid:04x} {ask:04x} "
                    f"{t:04x} {n:x} {step:04x} {cool:x} {count:02x} {cooling:x} {jumped:x}\n")
    print(f"jump: {len(rows)} edges, {sum(1 for x in rows if x[12])} cooling, "
          f"{sum(1 for x in rows if x[13])} jumps")


if __name__ == "__main__":
    main()
