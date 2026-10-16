#!/usr/bin/env python3
"""
gen_msg_vectors.py - test vectors for tb/include/tb_msg_format.v

Each line:  <64-bit word> <type> <side> <symbol> <order_id> <price> <qty> <checksum_ok>   (all hex)
The Verilog testbench reads a line, unpacks the word with the `MSG_* macros
from rtl/include/msg_format.vh, and checks it gets the same fields as Python.

Contents: hand-picked edge cases, 2000 random messages, and 300 with a bad
checksum (random single-bit flips), so the Verilog checksum check is tested too.

    python model/gen_msg_vectors.py            -> tb/vectors/msg_vectors.txt
"""
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from msg import Msg, unpack  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "tb/vectors/msg_vectors.txt"


def vectors(seed=2024):
    rng = random.Random(seed)
    words = []
    # edge cases: all-zero, all-max, each field alone at max
    words.append(Msg(0, 0, 0, 0, 0, 0).pack())
    words.append(Msg(3, 1, 31, 0xFFFF, 0xFFFF, 0xFFFF).pack())
    for f in ("mtype", "side", "symbol", "order_id", "price", "qty"):
        d = dict(mtype=0, side=0, symbol=0, order_id=0, price=0, qty=0)
        d[f] = {"mtype": 3, "side": 1, "symbol": 31}.get(f, 0xFFFF)
        words.append(Msg(**d).pack())
    for _ in range(2000):
        words.append(Msg(rng.randint(0, 3), rng.randint(0, 1), rng.randint(0, 31), rng.getrandbits(16),
                         rng.getrandbits(16), rng.getrandbits(16)).pack())
    for _ in range(300):                              # bad checksums
        w = rng.choice(words[10:])
        words.append(w ^ (1 << rng.randint(0, 63)))
    return words


def main():
    OUT.parent.mkdir(parents=True, exist_ok=True)
    with open(OUT, "w", newline="\n") as f:
        for w in vectors():
            m, ok = unpack(w)
            f.write(f"{w:016X} {m.mtype:X} {m.side:X} {m.symbol:X} {m.order_id:X} {m.price:X} {m.qty:X} {int(ok):X}\n")
    print(f"wrote {OUT.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
