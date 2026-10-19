"""
test_book_model.py - checks model/book_model.py, the reference for the order book.

Hand-worked cases, one rule each, so a wrong model can't make wrong hardware pass:
  sorting of both sides, same-price add, partial cancel, removal at 0 (and below 0),
  missing prices, a full side losing its worst level, a full side ignoring a worse
  price, the 65535 quantity cap, the counter cap, other symbols, trades setting the
  last trade price, clear, the snapshot line format; plus a random run that checks
  the book is always sorted, has unique prices and never exceeds DEPTH.
"""
import random

from minitest import check, check_eq, run_tests
from book_model import ADD, ASK, BID, CANCEL, TRADE, Book


def test_sorting_both_sides():
    b = Book(depth=8, sym=1)
    for p in (100, 102, 101):
        b.apply(ADD, BID, 1, p, 1)
    for p in (105, 103, 104):
        b.apply(ADD, ASK, 1, p, 1)
    check_eq([p for p, _ in b.bids], [102, 101, 100], "bids high to low")
    check_eq([p for p, _ in b.asks], [103, 104, 105], "asks low to high")
    check_eq(b.best(), (102, 1, 103, 1))


def test_same_price_and_cancels():
    b = Book(depth=8, sym=0)
    b.apply(ADD, BID, 0, 50, 10)
    b.apply(ADD, BID, 0, 50, 5)
    check_eq(b.bids, [(50, 15)], "same price adds up")
    b.apply(CANCEL, BID, 0, 50, 4)
    check_eq(b.bids, [(50, 11)], "partial cancel")
    b.apply(TRADE, BID, 0, 50, 11)
    check_eq((b.bids, b.last_trade), ([], 50), "trade of everything removes the level, sets last trade")
    b.apply(ADD, ASK, 0, 60, 3)
    b.apply(CANCEL, ASK, 0, 60, 99)
    check_eq(b.asks, [], "taking more than is there removes the level")
    b.apply(CANCEL, ASK, 0, 61, 1)
    check_eq(b.missing, 1, "missing price counted")
    b.apply(TRADE, ASK, 0, 77, 1)
    check_eq((b.missing, b.last_trade), (2, 77), "trade at a missing price: counted, last trade still set")


def test_remove_moves_rest_up():
    b = Book(depth=4, sym=0)
    for p in (10, 20, 30, 40):
        b.apply(ADD, ASK, 0, p, p)
    b.apply(CANCEL, ASK, 0, 20, 20)
    check_eq(b.asks, [(10, 10), (30, 30), (40, 40)])


def test_full_side():
    b = Book(depth=4, sym=0)
    for p in (10, 20, 30, 40):
        b.apply(ADD, BID, 0, p, 1)
    b.apply(ADD, BID, 0, 5, 1)
    check_eq(([p for p, _ in b.bids], b.overflow), ([40, 30, 20, 10], 1), "worse than all: dropped")
    b.apply(ADD, BID, 0, 25, 1)
    check_eq(([p for p, _ in b.bids], b.overflow), ([40, 30, 25, 20], 2), "inserted, worst (10) falls out")
    b.apply(ADD, BID, 0, 30, 1)
    check_eq((b.bids[1], b.overflow), ((30, 2), 2), "existing price in a full side: just adds")
    b.apply(CANCEL, BID, 0, 10, 1)
    check_eq(b.missing, 1, "the level that fell out is gone for good")


def test_caps_and_other_symbols():
    b = Book(depth=2, sym=3)
    b.apply(ADD, BID, 3, 7, 60000)
    b.apply(ADD, BID, 3, 7, 60000)
    check_eq(b.bids, [(7, 0xFFFF)], "quantity stops at 65535")
    check(not b.apply(ADD, BID, 4, 9, 1), "other symbol reported as ours")
    check_eq((b.bids, b.updates), ([(7, 0xFFFF)], 2), "other symbol changed the book")
    b.missing = 0xFFFF
    b.apply(CANCEL, ASK, 3, 1, 1)
    check_eq(b.missing, 0xFFFF, "counter stops at 65535")


def test_clear_and_snapshot():
    b = Book(depth=2, sym=0)
    b.apply(ADD, BID, 0, 0x1234, 5)
    b.apply(TRADE, ASK, 0, 0x99, 1)
    check_eq(b.snapshot_line(), "1 0 0000 0001 0099 1234 0005 0000 0000 0000 0000 0000 0000")
    b.clear()
    check_eq(b.snapshot_line(), "0 0 0000 0000 0000 0000 0000 0000 0000 0000 0000 0000 0000")


def test_random_invariants():
    rng = random.Random(3)
    for depth in (4, 8, 16):
        b = Book(depth=depth, sym=0)
        for _ in range(3000):
            b.apply(rng.choice([ADD, ADD, CANCEL, TRADE]), rng.randint(0, 1), 0,
                    rng.randint(100, 140), rng.randint(1, 400))
            for side, lv in ((BID, b.bids), (ASK, b.asks)):
                ps = [p for p, _ in lv]
                check(len(lv) <= depth, "more levels than DEPTH")
                check(len(set(ps)) == len(ps), "a price twice")
                check(ps == sorted(ps, reverse=(side == BID)), "not sorted")
                check(all(0 < q <= 0xFFFF for _, q in lv), "empty or too big level kept")


if __name__ == "__main__":
    run_tests(globals())
