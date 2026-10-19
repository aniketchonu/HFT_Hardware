"""
test_feed_gen.py - checks model/feed_gen.py (the test feed generator).

The feed is the input to almost every HFT testbench, so a broken feed would make
good hardware look bad. What is tested:
  1. same seed -> same feed (tests must be repeatable)
  2. a cancel or trade never removes more than is resting at that price/side
     (we replay the feed into a simple book and check nothing goes negative)
  3. all three message types and all three classes appear
  4. --bad-every N corrupts one checksum per N messages, only on adds
  5. the book never crosses (best bid < best ask)
  5. the class table has 32 entries; unused symbols are 'ignore'
  6. prices of a high-volatility symbol jump much more than a low-volatility one
  7. the output files are written in the format $readmemh expects
"""
import tempfile
from collections import defaultdict
from pathlib import Path

from minitest import check, check_eq, run_tests
from feed_gen import CLASS_H, CLASS_IGNORE, CLASS_L, CLASS_M, generate, main
from msg import ADD, ASK, BID, CANCEL, TRADE, unpack


def test_same_seed_same_feed():
    a, _ = generate(500, seed=5, n_symbols=12)
    b, _ = generate(500, seed=5, n_symbols=12)
    c, _ = generate(500, seed=6, n_symbols=12)
    check_eq([w for _, w, _ in a], [w for _, w, _ in b], "same seed")
    check([w for _, w, _ in a] != [w for _, w, _ in c], "different seeds should differ")


def test_book_never_goes_negative():
    rows, _ = generate(5000, seed=11, n_symbols=12)
    book = defaultdict(int)          # (sym, side, price) -> qty
    for m, _, _ in rows:
        key = (m.symbol, m.side, m.price)
        if m.mtype == ADD:
            book[key] += m.qty
        else:
            check(book[key] >= m.qty, f"{m} removes {m.qty} but only {book[key]} rests there")
            book[key] -= m.qty
    check(all(v >= 0 for v in book.values()), "negative level")


def test_book_never_crosses():
    """after every message, each symbol's best bid is below its best ask (Step 10)"""
    rows, _ = generate(1024, seed=4, n_symbols=12)
    book = {}
    for m, _, _ in rows:
        lv = book.setdefault((m.symbol, m.side), {})
        if m.mtype == ADD:
            lv[m.price] = lv.get(m.price, 0) + m.qty
        else:
            lv[m.price] -= m.qty
            if lv[m.price] == 0:
                del lv[m.price]
        bids, asks = book.get((m.symbol, BID), {}), book.get((m.symbol, ASK), {})
        if bids and asks:
            check(max(bids) < min(asks), f"symbol {m.symbol} crossed: bid {max(bids)} ask {min(asks)}")


def test_all_types_and_classes_present():
    rows, classes = generate(1000, seed=1, n_symbols=12)
    types = {m.mtype for m, _, _ in rows}
    check_eq(types, {ADD, CANCEL, TRADE}, "message types")
    used_classes = {classes[m.symbol] for m, _, _ in rows}
    check_eq(used_classes, {CLASS_L, CLASS_M, CLASS_H}, "classes")


def test_bad_every_corrupts_only_adds():
    """--bad-every N: one broken checksum per N messages, always on an add (the Nth
    message, or the next add after it), so a dropped message never leaves a stale level"""
    n_every = 7
    rows, _ = generate(300, seed=2, n_symbols=6, bad_every=n_every)
    bad = [i for i, (m, w, ok) in enumerate(rows) if not ok]
    check(len(bad) >= 300 // n_every - 2, "too few broken checksums")
    pending = False
    for i, (m, w, ok_flag) in enumerate(rows):
        _, ok = unpack(w)
        check_eq(ok_flag, ok, f"message {i} flag")
        if (i + 1) % n_every == 0:
            pending = True
        should_be_bad = pending and m.mtype == ADD
        check_eq(ok, not should_be_bad, f"message {i} checksum")
        if should_be_bad:
            pending = False


def test_class_table_shape():
    _, classes = generate(10, seed=1, n_symbols=12)
    check_eq(len(classes), 32, "class table length")
    check(all(c == CLASS_IGNORE for c in classes[12:]), "unused symbols must be ignore")
    check_eq(classes[:12], [CLASS_L] * 4 + [CLASS_M] * 4 + [CLASS_H] * 4, "default classes")


def test_high_vol_jumps_more_than_low_vol():
    rows, classes = generate(4000, seed=21, n_symbols=12)
    def biggest_step(cls):
        last, big = {}, 0
        for m, _, _ in rows:
            if classes[m.symbol] == cls and m.mtype == ADD:
                if m.symbol in last:
                    big = max(big, abs(m.price - last[m.symbol]))
                last[m.symbol] = m.price
        return big
    check(biggest_step(CLASS_H) > 3 * biggest_step(CLASS_L),
          f"H max step {biggest_step(CLASS_H)} vs L {biggest_step(CLASS_L)}")


def test_files_written_for_readmemh():
    with tempfile.TemporaryDirectory() as d:
        main(["--n", "50", "--seed", "2", "--out", d])
        lines = (Path(d) / "feed.hex").read_text().splitlines()
        check_eq(len(lines), 50, "feed.hex lines")
        check(all(len(l) == 16 and int(l, 16) >= 0 for l in lines), "16 hex digits per line")
        ct = (Path(d) / "class_table.hex").read_text().splitlines()
        check_eq(len(ct), 32, "class_table.hex lines")
        csv_lines = (Path(d) / "feed.csv").read_text().splitlines()
        check_eq(len(csv_lines), 51, "feed.csv has header + 50 rows")


if __name__ == "__main__":
    run_tests(globals())
