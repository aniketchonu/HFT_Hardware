#!/usr/bin/env python3
"""
gen_feed_vectors.py - test data for the feed unit testbenches (Step 8), with the
answers from model/feed_model.py.

    python model/gen_feed_vectors.py

Writes tb/vectors/feed_test/:
    parser_in.hex     4000 words for tb_msg_parser: good messages, wrong checksums
                      (one flipped bit anywhere), reserved type, both, random junk,
                      all-zeros / all-ones
    parser_exp.txt    for each word: "kind type side sym oid price qty"
                      kind 0 = goes to the book, 1 = bad checksum, 2 = reserved type
    feed.hex          1024 messages for tb_feed_unit / tb_feed_bram: a realistic feed
                      (model/feed_gen.py, seed 8) with every 37th checksum broken and
                      every 101st message turned into the reserved type
    case_<n>.txt      what the order book must receive for one run of the feed:
                      line 1 "count n_out bad_chk bad_type", then "idx type side sym oid price qty"
    cases.lst         the runs tb_feed_unit does: "case count ready_percent seed"
Same seed -> same files on every machine.
"""
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import feed_gen                                                     # noqa: E402
from feed_model import FEED_DEPTH, fields_line, parse, run_feed    # noqa: E402
from msg import RSVD, Msg, calc_checksum                           # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "tb/vectors/feed_test"

# runs of the feed unit: (name, COUNT written, % of cycles the order book is ready, seed)
CASES = [("c0", 0, 100, 1), ("c1", 1, 100, 2), ("c5", 5, 100, 3), ("c100", 100, 30, 4),
         ("full", 1024, 100, 5), ("full_slow", 1024, 50, 6), ("over", 2000, 80, 7)]


def with_checksum(word):
    word &= ~0xFF
    return word | calc_checksum(word)


def random_msg(rng):
    return Msg(rng.randint(0, 2), rng.randint(0, 1), rng.randint(0, 31), rng.getrandbits(16),
               rng.getrandbits(16), rng.getrandbits(16))


def parser_words(n=4000, seed=11):
    rng = random.Random(seed)
    words = [0, with_checksum(0xFFFFFFFFFFFFFFFF), 0xFFFFFFFFFFFFFFFF]     # zeros is a valid add
    while len(words) < n:
        k = rng.random()
        w = random_msg(rng).pack()
        if k < 0.55:
            pass                                                         # good
        elif k < 0.75:
            w ^= 1 << rng.randrange(64)                                  # one bit flipped anywhere
        elif k < 0.85:
            w = with_checksum((w & ~(3 << 62)) | (RSVD << 62))           # reserved, good checksum
        elif k < 0.90:
            w = with_checksum((w & ~(3 << 62)) | (RSVD << 62)) ^ (1 << rng.randrange(8))   # both
        else:
            w = rng.getrandbits(64)                                      # junk
        words.append(w)
    return words


def feed_words():
    rows, _ = feed_gen.generate(FEED_DEPTH, seed=8, n_symbols=12, bad_every=37)
    words = [w for _, w, _ in rows]
    for i in range(50, FEED_DEPTH, 101):                                 # some reserved types too
        words[i] = with_checksum((words[i] & ~(3 << 62)) | (RSVD << 62))
    return words


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    pw = parser_words()
    with open(OUT / "parser_in.hex", "w", newline="\n") as f:
        f.writelines(f"{w:016X}\n" for w in pw)
    kinds = {"ok": 0, "bad_chk": 1, "rsvd": 2}
    with open(OUT / "parser_exp.txt", "w", newline="\n") as f:
        for w in pw:
            kind, m = parse(w)
            f.write(f"{kinds[kind]} {fields_line(m) if m else '0 0 00 0000 0000 0000'}\n")
    print(f"parser: {len(pw)} words, "
          f"{sum(parse(w)[0] == 'ok' for w in pw)} good, "
          f"{sum(parse(w)[0] == 'bad_chk' for w in pw)} bad checksum, "
          f"{sum(parse(w)[0] == 'rsvd' for w in pw)} reserved")

    fw = feed_words()
    with open(OUT / "feed.hex", "w", newline="\n") as f:
        f.writelines(f"{w:016X}\n" for w in fw)
    with open(OUT / "cases.lst", "w", newline="\n") as lst:
        for name, count, ready, seed in CASES:
            r = run_feed(fw, count)
            with open(OUT / f"case_{name}.txt", "w", newline="\n") as f:
                f.write(f"{r.count} {len(r.out)} {r.bad_chk} {r.bad_type}\n")
                for i, m in r.out:
                    f.write(f"{i:x} {fields_line(m)}\n")
            lst.write(f"{name} {count} {ready} {seed}\n")
            print(f"case {name}: count {count} -> {r.count} read, {len(r.out)} to the book, "
                  f"{r.bad_chk} bad checksum, {r.bad_type} reserved")


if __name__ == "__main__":
    main()
