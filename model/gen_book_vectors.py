#!/usr/bin/env python3
"""
gen_book_vectors.py - test data for the order book testbenches (Step 9), with the
answers from model/book_model.py.

    python model/gen_book_vectors.py

Writes tb/vectors/book/:
    stress_in.txt        3,000 operations for tb_order_book, one per line (hex):
                         "type side sym price qty"; type 4 = clear the book (not a message).
                         Prices sit in a narrow band so the book overflows at depth 4, 8 and 16;
                         cancels/trades often name a price that isn't there; some quantities
                         are huge (65535 cap); messages of other symbols are mixed in.
    stress_exp_d<D>.txt  for DEPTH 4, 8, 16: the book after each operation
                         (book_model.snapshot_line), symbol 1
    feed_syms.lst        the symbols tb_feed_book follows, one run of the feed each
    feed_exp_s<S>.txt    for each of those symbols: the book (DEPTH 8) after each message
                         the feed unit hands over (the feed of tb/vectors/feed_test/feed.hex)
    lane_exp_<L|M|H>.txt the same for the lanes of tb_market_regs (Step 18): stock 3 in lane L,
                         6 in lane M, 9 in lane H, each book at its lane's depth (16 / 8 / 4),
                         written with 16 levels per side (past a lane's depth: 0 0)
    lane_ema_L.txt       lane L's EMA at the end of that run (Step 19, k 3): "valid avg" (hex)
    lane_mom_M.txt       lane M's history + slope at the end (Step 20): "valid count slope" (hex,
                         slope as 25-bit two's complement), the last run finished
    lane_jump_H.txt      lane H's jump detector at the end (Step 21), two lines (hex):
                         "step cool count" with T 40, N 0 (after reset), then with T 0, N 15
Same seed -> same files on every machine. Needs tb/vectors/feed_test (made by
model/gen_feed_vectors.py, which this script runs first if it's missing).
"""
import random
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from book_model import ADD, CANCEL, TRADE, Book            # noqa: E402
from feed_model import run_feed                            # noqa: E402
import hw_defs as H                                        # noqa: E402
from ema_model import K_RESET, ema_step                    # noqa: E402
from mom_model import Mom                                  # noqa: E402
import jump_model                                          # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "tb/vectors/book"
FEED = ROOT / "tb/vectors/feed_test/feed.hex"
DEPTHS = (4, 8, 16)
STRESS_SYM = 1
FEED_SYMS = (0, 3, 6, 9)            # one of each class L/M/H plus another
CLEAR = 4


def stress_ops(n=3000, seed=21):
    rng = random.Random(seed)
    ops = []
    for i in range(n):
        if i in (1200, 2400):
            ops.append((CLEAR, 0, 0, 0, 0))
            continue
        sym = STRESS_SYM if rng.random() < 0.8 else rng.choice([0, 2, 31])
        side = rng.randint(0, 1)
        k = rng.random()
        price = rng.randint(1000, 1030)
        if rng.random() < 0.02:
            price = rng.choice([0, 0xFFFF, 1, 0xFFFE])          # extreme prices
        qty = rng.randint(1, 300)
        if rng.random() < 0.05:
            qty = rng.choice([0xFFFF, 60000, 40000])           # pushes a level to the 65535 cap
        if k < 0.55:
            ops.append((ADD, side, sym, price, qty))
        else:
            if rng.random() < 0.3:
                qty = rng.randint(300, 2000)                    # often empties the level
            ops.append((CANCEL if k < 0.85 else TRADE, side, sym, price, qty))
    return ops


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    ops = stress_ops()
    with open(OUT / "stress_in.txt", "w", newline="\n") as f:
        for t, s, y, p, q in ops:
            f.write(f"{t:x} {s:x} {y:02x} {p:04x} {q:04x}\n")
    for d in DEPTHS:
        b = Book(depth=d, sym=STRESS_SYM)
        with open(OUT / f"stress_exp_d{d}.txt", "w", newline="\n") as f:
            for t, s, y, p, q in ops:
                if t == CLEAR:
                    b.clear()
                else:
                    b.apply(t, s, y, p, q)
                f.write(b.snapshot_line() + "\n")
        print(f"stress depth {d}: {len(ops)} ops, overflow {b.overflow}, missing {b.missing} (after the last clear)")

    if not FEED.exists():
        subprocess.run([sys.executable, str(ROOT / "model/gen_feed_vectors.py")], check=True)
    words = [int(w, 16) for w in FEED.read_text().split()]
    fed = run_feed(words, 1024).out
    (OUT / "feed_syms.lst").write_text("".join(f"{s}\n" for s in FEED_SYMS))
    for sym in FEED_SYMS:
        b = Book(depth=8, sym=sym)
        with open(OUT / f"feed_exp_s{sym}.txt", "w", newline="\n") as f:
            f.write(f"{len(fed)} {sum(1 for _, m in fed if m.symbol == sym)}\n")
            for _, m in fed:
                b.apply(m.mtype, m.side, m.symbol, m.price, m.qty)
                f.write(b.snapshot_line() + "\n")
        print(f"feed symbol {sym}: {b.updates} messages, {len(b.bids)} bid / {len(b.asks)} ask levels at the end, "
              f"overflow {b.overflow}, missing {b.missing}, best {b.best()}")
    # the three lanes at their own depths (tb_market_regs)
    for name, sym, depth in (("L", 3, H.LANE_L_DEPTH), ("M", 6, H.LANE_M_DEPTH), ("H", 9, H.LANE_H_DEPTH)):
        b = Book(depth=depth, sym=sym)
        avg, valid = 0, False
        mom = Mom()
        jst = [jump_model.EMPTY, jump_model.EMPTY]          # T 40 N 0, T 0 N 15
        with open(OUT / f"lane_exp_{name}.txt", "w", newline="\n") as f:
            f.write(f"{len(fed)} {sum(1 for _, m in fed if m.symbol == sym)}\n")
            for _, m in fed:
                if b.apply(m.mtype, m.side, m.symbol, m.price, m.qty):
                    bp, _, ap, _ = b.best()
                    avg, valid = ema_step(avg, valid, bp, ap, K_RESET)
                    mom.edge(False, True, bp, ap)
                    jst[0] = jump_model.jump_step(jst[0], bp, ap, jump_model.T_RESET, jump_model.N_RESET)
                    jst[1] = jump_model.jump_step(jst[1], bp, ap, 0, 15)
                f.write(b.snapshot_line(pad=H.BOOK_MAX_DEPTH) + "\n")
        if name == "L":
            (OUT / "lane_ema_L.txt").write_text(f"{int(valid):x} {avg:07x}\n")
        if name == "M":
            for _ in range(20):                                  # let the last run finish
                mom.edge(False, False, 0, 0)
            (OUT / "lane_mom_M.txt").write_text(f"{int(mom.valid):x} {mom.count:x} {mom.slope & 0x1FFFFFF:07x}\n")
        if name == "H":
            assert jst[1].cool != 0, "with T 0, N 15 lane H should end cooling (tb_market_regs M10 needs it)"
            (OUT / "lane_jump_H.txt").write_text("".join(f"{s.step:04x} {s.cool:x} {s.count:02x}\n" for s in jst))
        print(f"lane {name} (stock {sym}, depth {depth}): {len(b.bids)} bid / {len(b.asks)} ask levels, "
              f"overflow {b.overflow}, missing {b.missing}")


if __name__ == "__main__":
    main()
