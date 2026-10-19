"""
test_feed_model.py - checks model/feed_model.py, the reference for the feed unit.

  1. hand-worked words: a known good message, the same with a broken checksum,
     the reserved type, both problems at once (counts as bad checksum)
  2. run_feed: order kept, dropped messages counted, COUNT cut to 1024,
     COUNT 0, counters stop at their largest value in the STATUS view
  3. 2,000 random messages: parse() agrees with msg.unpack() field for field
  4. the generated test vectors (tb/vectors/feed_test) agree with the model
"""
import random
import sys
from pathlib import Path

from minitest import check, check_eq, run_tests, skip
import feed_model as F
from msg import RSVD, Msg, unpack

ROOT = Path(__file__).resolve().parents[2]
GOOD = 0xA312340F0F00AA2F          # trade, ask, sym 3, oid 1234, px 0f0f, qty 00aa; chk worked out by hand
BADCHK = 0xA312340F0F00AA75
RSVD_W = 0xE312340F0F00AA6F        # type 11, checksum right (2f ^ a3 ^ e3)
BOTH = 0xE312340F0F00AA00


def test_hand_worked_words():
    kind, m = F.parse(GOOD)
    check_eq(kind, "ok")
    check_eq((m.mtype, m.side, m.symbol, m.order_id, m.price, m.qty), (2, 1, 3, 0x1234, 0x0F0F, 0x00AA))
    check_eq(F.parse(BADCHK), ("bad_chk", None))
    check_eq(F.parse(RSVD_W), ("rsvd", None))
    check_eq(F.parse(BOTH), ("bad_chk", None), "checksum is checked first")
    check_eq(F.parse(0)[0], "ok", "all zeros is a valid add (checksum of zeros is 0)")
    check_eq(F.fields_line(F.parse(GOOD)[1]), "2 1 03 1234 0f0f 00aa")


def test_run_feed_order_and_counts():
    words = [GOOD, BADCHK, RSVD_W, 0, BOTH, GOOD]
    r = F.run_feed(words, 6)
    check_eq([i for i, _ in r.out], [0, 3, 5], "feed indexes that reach the book")
    check_eq((r.bad_chk, r.bad_type, r.count), (2, 1, 6))
    check_eq(r.status_counts(), (2 << 16) | (1 << 8))
    r = F.run_feed(words, 2)
    check_eq(([i for i, _ in r.out], r.bad_chk, r.bad_type), ([0], 1, 0), "COUNT 2 reads only 2")
    r = F.run_feed(words, 0)
    check_eq((r.out, r.count), ([], 0))


def test_count_cut_to_memory_size():
    r = F.run_feed([GOOD] * 1024, 5000)
    check_eq(r.count, 1024)
    check_eq(len(r.out), 1024)
    r = F.run_feed([GOOD] * 3, 10)              # rest of the memory is zeros = valid adds
    check_eq(len(r.out), 10)


def test_status_saturates():
    r = F.FeedResult(bad_chk=70000, bad_type=300)
    check_eq(r.status_counts(), (0xFFFF << 16) | (0xFF << 8))


def test_random_agrees_with_unpack():
    rng = random.Random(5)
    for _ in range(2000):
        w = rng.getrandbits(64)
        if rng.random() < 0.5:
            w = Msg(rng.randint(0, 3), rng.randint(0, 1), rng.randint(0, 31), rng.getrandbits(16),
                    rng.getrandbits(16), rng.getrandbits(16)).pack()
        m, ok = unpack(w)
        kind, pm = F.parse(w)
        want = "bad_chk" if not ok else "rsvd" if m.mtype == RSVD else "ok"
        check_eq(kind, want, f"word {w:016X}")
        if kind == "ok":
            check_eq(pm, m)


def test_generated_vectors_match_model():
    d = ROOT / "tb/vectors/feed_test"
    if not (d / "cases.lst").exists():
        skip("no tb/vectors/feed_test (run python model/gen_feed_vectors.py)")
    words = [int(l, 16) for l in (d / "feed.hex").read_text().split()]
    check_eq(len(words), 1024)
    for line in (d / "cases.lst").read_text().splitlines():
        name, count = line.split()[:2]
        lines = (d / f"case_{name}.txt").read_text().splitlines()
        r = F.run_feed(words, int(count))
        check_eq(lines[0], f"{r.count} {len(r.out)} {r.bad_chk} {r.bad_type}", f"case {name} header")
        check_eq(lines[1:], [f"{i:x} {F.fields_line(m)}" for i, m in r.out], f"case {name} messages")
    full = F.run_feed(words, 1024)
    check(full.bad_chk > 10 and full.bad_type > 5, "the test feed must contain both kinds of bad messages")


if __name__ == "__main__":
    run_tests(globals())
