#!/usr/bin/env python3
"""
gen_risk_vectors.py - test data for tb/lanes/tb_risk_check.v (Step 22), with the
answers from model/risk_model.py for both versions of the unit: FULL = 1 (lane H, all
five rules) and FULL = 0 (lanes L and M: position limit and kill).

    python model/gen_risk_vectors.py

Writes tb/vectors/risk/risk_vec.txt, one line per clock edge (hex):
    inputs:  clear sig_wr word bid ask kill cooling risk_wr rate_wr cfg
    FULL 1:  is_order accept reasons pos rejects last_reason risk rate
    FULL 0:  is_order accept reasons pos rejects last_reason risk rate
(accept / reasons are the combinational outputs during the cycle; the rest is what
the unit holds after the edge.) The edges cover: plain 1 / 2, quantity and price in
the word, words that aren't decisions, every rule alone and several at once, the
position limit hit from both sides, the band with an empty side, the token bucket
emptied and refilled (period 0, 1 and longer), a RATE write refilling it, KILL and
cooling, START (clear) on a decision's edge, the position held at +-32767, limits
written in the middle. Same seed -> same file.
"""
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from risk_model import Risk                                 # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "tb/vectors/risk"
N_EDGES = 30000


def order(side, qty=0, price=0):
    return (price << 16) | (qty << 8) | side


def edges(seed=22):
    r = random.Random(seed)
    full, basic = Risk(True), Risk(False)
    rows = []
    bid, ask = 1000, 1004
    e = [0]

    def edge(**k):
        e[0] += 1
        ins = dict(clear=False, sig_wr=False, word=0, bid=bid, ask=ask, kill=False, cooling=False,
                   risk_wr=False, rate_wr=False, cfg=0)
        ins.update(k)
        out = []
        for u in (full, basic):
            is_order, acc, reasons = u.cycle(e[0], **ins)
            out.append((int(is_order), int(acc), reasons, u.pos & 0xFFFF, u.rejects, u.reason, u.risk, u.rate))
        rows.append((ins, out))

    def sig(w, **k):
        edge(sig_wr=True, word=w, **k)

    sig(1); sig(2); sig(2); sig(7); sig(0x105); sig(0)                # plain, not decisions
    sig(order(1, 10)); sig(order(2, 3, 1003))
    edge(risk_wr=True, cfg=(10 << 16) | (5 << 8) | 3)                 # band 10, max qty 5, position 3
    sig(order(1, 2)); sig(order(1, 2)); sig(order(2, 6)); sig(order(2, 5))   # position, size
    sig(order(1, 1, 1030)); sig(order(1, 1, 1012)); sig(order(1, 1, 1013))   # band: 1012 ok (24 > 20? no)
    bid = 0
    sig(order(2, 1))                                                  # band with an empty side
    bid = 1000
    edge(rate_wr=True, cfg=(4 << 16) | 2)                             # 2 tokens, one back every 4 cycles
    for _ in range(6):
        sig(order(1 + _ % 2, 1))
    for _ in range(9):
        edge()
    sig(order(1, 1)); sig(order(2, 1)); sig(order(1, 1))
    sig(order(1, 1), kill=True); sig(order(2, 1), cooling=True); sig(order(2, 1), kill=True, cooling=True)
    sig(order(1, 1), clear=True)                                      # START on a decision's edge: clear wins
    edge(rate_wr=True, cfg=(0 << 16) | 3)                             # period 0: a token back every cycle
    for _ in range(6):
        sig(order(1, 1))
    edge(risk_wr=True, cfg=0); edge(rate_wr=True, cfg=0)              # everything off
    for _ in range(140):                                              # position held at +32767
        sig(order(1, 255))
    for _ in range(280):                                              # ... and at -32767
        sig(order(2, 255))
    edge(clear=True)
    while len(rows) < N_EDGES:
        g = r.random()
        if g < 0.004:
            edge(clear=True, sig_wr=r.random() < 0.5, word=order(1, 1))
            continue
        if g < 0.010:
            edge(risk_wr=True, cfg=(r.choice((0, 3, 8, 40)) << 16) | (r.choice((0, 2, 6)) << 8) | r.choice((0, 2, 5, 20)))
            continue
        if g < 0.014:
            edge(rate_wr=True, cfg=(r.choice((0, 1, 3, 9, 30)) << 16) | r.choice((0, 1, 2, 4)))
            continue
        mid = (bid + ask) // 2
        mid = min(60000, max(10, mid + r.randrange(-3, 4)))
        bid = 0 if r.random() < 0.03 else mid - r.randrange(0, 4)
        ask = 0 if r.random() < 0.03 else mid + r.randrange(1, 5)
        if r.random() < 0.55:
            side = r.choice((1, 2, 1, 2, 3, 0))
            w = order(side, r.choice((0, 1, 1, 2, 3, 7)), r.choice((0, 0, mid, max(1, mid + r.randrange(-15, 16)))))
            if r.random() < 0.03:
                w |= 4 << r.randrange(6)                              # a bit in [7:2]: not a decision
            sig(w, kill=r.random() < 0.02, cooling=r.random() < 0.05)
        else:
            edge()
    return rows


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    rows = edges()
    n_acc = n_rej = 0
    with open(OUT / "risk_vec.txt", "w", newline="\n") as f:
        for ins, out in rows:
            f.write(" ".join(f"{int(ins[k]):x}" for k in ("clear", "sig_wr")) + f" {ins['word']:08x} {ins['bid']:04x} {ins['ask']:04x} "
                    + " ".join(f"{int(ins[k]):x}" for k in ("kill", "cooling", "risk_wr", "rate_wr")) + f" {ins['cfg']:08x}")
            for o in out:
                f.write(f"  {o[0]:x} {o[1]:x} {o[2]:02x} {o[3]:04x} {o[4]:04x} {o[5]:02x} {o[6]:08x} {o[7]:08x}")
            f.write("\n")
            if ins["sig_wr"] and out[0][0]:
                n_acc += out[0][1]
                n_rej += not out[0][1]
    print(f"risk: {len(rows)} edges, lane H rules: {n_acc} decisions accepted, {n_rej} rejected")


if __name__ == "__main__":
    main()
