"""
test_lanes_model.py - checks model/lanes_model.py, the cycle-by-cycle model of the
three-lane market hardware (Step 12: feed unit -> classifier -> dispatcher -> 3 queues
-> 3 order books).

Small hand-worked feeds: edge 0 = START. With no holds, feed message i is handed to
the dispatcher on edge 3 + i and reaches its book on edge 4 + i. The full check
against the hardware is tb/feed/tb_market_lanes.v; these cases make sure the model's
own rules are what the docs say.
"""
from minitest import check, check_eq, run_tests
import hw_defs as H
from lanes_model import IGNORE, L, M, H as LH, Lanes, class_of, make_table, run
from msg import ADD, ASK, BID, CANCEL, Msg

TABLE = make_table({3: L, 5: M, 7: LH})               # 9 and the rest: ignore


def msgs(*specs):
    return [Msg(*s).pack() for s in specs]


def test_table_layout_matches_the_registers():
    lo, hi = make_table({0: M, 15: LH, 16: L, 31: M})
    check_eq(lo & 3, 1, "symbol 0 at bits 1:0")
    check_eq((lo >> 30) & 3, 2, "symbol 15 at bits 31:30")
    check_eq(hi & 3, 0, "symbol 16 at CLS_HI bits 1:0")
    check_eq(hi >> 30, 1, "symbol 31 at CLS_HI bits 31:30")
    check_eq(class_of((lo, hi), 1), IGNORE, "unlisted = ignore")
    check_eq(class_of((0xFFFFFFFF, 0xFFFFFFFF), 20), IGNORE, "reset table: all ignore")
    check_eq((H.CLASS_L, H.CLASS_M, H.CLASS_H, H.CLASS_IGNORE), (L, M, LH, IGNORE), "codes = mmio_map.vh")


def test_each_message_reaches_its_lane_on_edge_4_plus_i():
    feed = msgs((ADD, BID, 3, 1, 100, 5), (ADD, ASK, 5, 2, 200, 1), (ADD, BID, 7, 3, 300, 2),
                (ADD, ASK, 9, 4, 400, 3), (ADD, ASK, 3, 5, 101, 4))
    sim = run(feed, TABLE, (3, 5, 7), 5)
    check_eq([(e, l, m.order_id) for e, l, m in sim.applied],
             [(4, L, 1), (5, M, 2), (6, LH, 3), (8, L, 5)], "lane and edge of every message")
    check_eq(sim.edge, 5 + 3, "done after edge COUNT + 3")
    check_eq(sim.ign, 1, "symbol 9 ignored")
    check_eq(sim.lane_cnt, [2, 1, 1])
    check_eq(sim.books[L].best(), (100, 5, 101, 4))
    check_eq(sim.books[M].best(), (0, 0, 200, 1))
    check_eq(sim.waits, 0)


def test_a_lane_takes_any_stock_of_its_class_but_its_book_keeps_one():
    table = make_table({3: L, 4: L})
    sim = run(msgs((ADD, BID, 4, 1, 50, 1), (ADD, BID, 3, 2, 60, 1)), table, (3, 0, 0), 2)
    check_eq([(e, l) for e, l, _ in sim.applied], [(4, L), (5, L)], "both go through lane L")
    check_eq(sim.books[L].bids, [(60, 1)], "the book follows symbol 3 only")


def test_dropped_words_leave_gaps_not_shifts():
    feed = msgs((ADD, BID, 3, 1, 100, 5)) + [Msg(ADD, BID, 3, 2, 99, 1).pack(corrupt_checksum=True)] \
        + msgs((ADD, BID, 3, 3, 98, 1))
    sim = run(feed, TABLE, (3, 5, 7), 3)
    check_eq([e for e, _, _ in sim.applied], [4, 6], "message 2 still on edge 4 + 2")
    check_eq(sim.bad_chk, 1)


def test_a_full_queue_makes_the_feed_wait_and_nothing_is_lost():
    # 12 messages for lane M, lane M held for edges 1..20: the queue fills with 8,
    # the 9th waits in front of it, the feed behind it waits too
    feed = msgs(*[(ADD, BID, 5, i, 100 + i, 1) for i in range(12)])
    sim = run(feed, TABLE, (3, 5, 7), 12, holds=lambda e: (0, 1 if e <= 20 else 0, 0))
    edges = [e for e, _, _ in sim.applied]
    check_eq(len(edges), 12, "every message arrives")
    check_eq(edges[0], 21, "first one when the hold ends")
    check_eq(edges, list(range(21, 33)), "then one per edge, in order")
    check_eq([m.order_id for _, _, m in sim.applied], list(range(12)))
    check(sim.waits > 0, "the dispatcher had to wait")
    check_eq(len(sim.books[M].bids), 8, "book depth 8: the 4 lowest bids fell out")


def test_a_held_lane_does_not_stop_the_others_until_its_queue_is_full():
    # M held all the time at first; L messages keep flowing until 9 M messages block the feed
    feed = msgs(*[(ADD, BID, 5, i, 100, 1) for i in range(9)]) + msgs((ADD, ASK, 3, 99, 200, 1))
    sim = run(feed, TABLE, (3, 5, 7), 10, holds=lambda e: (0, 1 if e <= 40 else 0, 0))
    l_edge = [e for e, l, _ in sim.applied if l == L]
    check(l_edge[0] > 40, "the L message is behind the 9th M message, which waits for the queue")
    feed2 = msgs(*[(ADD, BID, 5, i, 100, 1) for i in range(8)]) + msgs((ADD, ASK, 3, 99, 200, 1))
    sim2 = run(feed2, TABLE, (3, 5, 7), 9, holds=lambda e: (0, 1 if e <= 40 else 0, 0))
    check_eq([e for e, l, _ in sim2.applied if l == L], [4 + 8], "8 fit in the queue: L on time")


def test_ignored_stocks_never_wait():
    feed = msgs(*[(ADD, BID, 9, i, 100, 1) for i in range(20)])
    sim = run(feed, TABLE, (3, 5, 7), 20, holds=lambda e: (1, 1, 1))
    check_eq(sim.ign, 20)
    check_eq(sim.edge, 23, "same timing as with no holds")


def test_count_zero_and_restart():
    sim = Lanes(msgs((ADD, BID, 3, 1, 100, 5)), TABLE, (3, 5, 7))
    sim.start(0)
    check(sim.done(), "COUNT 0: done at once")
    sim.start(1)
    while not sim.done():
        sim.step((1, 0, 0) if sim.edge < 5 else (0, 0, 0))
    check_eq([(e, l) for e, l, _ in sim.applied], [(6, L)], "held until edge 5, taken on edge 6")


def test_cancel_through_a_lane():
    feed = msgs((ADD, ASK, 7, 1, 300, 5), (CANCEL, ASK, 7, 1, 300, 5))
    sim = run(feed, TABLE, (3, 5, 7), 2)
    check_eq(sim.books[LH].asks, [], "add then cancel: empty")


if __name__ == "__main__":
    run_tests(globals())
