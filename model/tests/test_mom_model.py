"""
test_mom_model.py - checks model/mom_model.py (lane M's history and slope, Step 20)
with cases worked out by hand, and its use in the market model (market_model.py):
on which edge a slope appears, what IND shows meanwhile, what empties it.
"""
from minitest import check, check_eq, run_tests
import hw_defs as H
from lanes_model import M as CM, make_table
from market_model import Market
from mom_model import LATENCY, N, WEIGHTS, Mom, ind_value, slope_of
from msg import ADD, ASK, BID, Msg

LM = H.ADDR_LANE_M


def test_weights():
    check_eq(WEIGHTS[0], -15, "oldest weight")
    check_eq(WEIGHTS[-1], 15, "newest weight")
    check_eq(sum(WEIGHTS), 0, "a flat price gives 0")


def test_straight_lines():
    check_eq(slope_of([1000 + 4 * i for i in range(16)]), 4 * 680, "rising 4 a step: 680 x 4")
    check_eq(slope_of([9000 - 7 * i for i in range(16)]), -7 * 680, "falling 7 a step: -680 x 7")
    check_eq(slope_of([123] * 16), 0, "flat: 0")
    check_eq(slope_of([0] * 8 + [131070] * 8), 64 * 131070, "the biggest step up")
    check(64 * 131070 < (1 << 24), "fits 25 bits signed")


def test_fill_and_latency():
    m = Mom()
    for i in range(15):
        m.edge(False, True, 100 + i, 102 + i)
    check_eq((m.count, m.busy, m.valid), (15, False, False), "15 prices: no run yet")
    m.edge(False, True, 115, 117)                    # the 16th: a run starts
    check_eq((m.count, m.busy), (16, True), "16th price starts a run")
    for _ in range(LATENCY - 1):
        m.edge(False, False, 0, 0)
    check(m.busy and not m.valid, "still busy one edge before the end")
    m.edge(False, False, 0, 0)
    check_eq((m.busy, m.valid, m.slope), (False, True, 2 * 680), "done 17 edges after the price")


def test_restart_and_clear():
    m = Mom()
    for i in range(16):
        m.edge(False, True, 100, 102)
    for _ in range(10):
        m.edge(False, False, 0, 0)
    m.edge(False, True, 200, 202)                    # a new price in the middle: start again
    for _ in range(LATENCY - 1):
        m.edge(False, False, 0, 0)
    check(m.busy and not m.valid, "the restarted run is not done 16 edges after the new price")
    m.edge(False, False, 0, 0)
    check_eq(m.slope, 15 * 200, "the newest history: only the last price is up (+200 x weight 15)")
    m.edge(False, True, 0, 300)
    check_eq(m.count, 16, "an empty side is no new price")
    m.edge(True, True, 50, 52)
    check_eq((m.count, m.busy, m.valid, m.slope), (0, False, False, 0), "clear wins over a new price")


def test_ind_layout():
    check_eq(ind_value(-1, 16, True, True), (1 << 31) | (1 << 30) | (16 << 25) | 0x1FFFFFF, "IND layout")
    check_eq(ind_value(5, 3, False, False), (3 << 25) | 5, "count and slope")


def test_market_timing():
    # 16 adds of stock 6 (lane M), each a new price (bid and ask both there from message 1 on)
    feed = [Msg(ADD, ASK, 6, 0, 200, 1).pack()] + [Msg(ADD, BID, 6, 1 + i, 100 + i, 1).pack() for i in range(16)]
    m = Market(feed)
    m.owner_done = (lambda lane, e: lane != 0)
    lo, hi = make_table({6: CM})
    m.write(H.ADDR_CLASSIFIER + H.CLS_LO_OFF, lo, 1)
    m.write(H.ADDR_CLASSIFIER + H.CLS_HI_OFF, hi, 2)
    m.write(LM + H.LANE_CFG_OFF, 6, 3)
    m.write(H.ADDR_FEED_CTRL + H.FEED_COUNT_OFF, len(feed), 4)
    w = 10
    m.write(H.ADDR_FEED_CTRL + H.FEED_START_OFF, 1, w)
    ind = lambda s: m.read(LM + H.LANE_IND_OFF, s)
    # message i applied on W + 4 + i, its price goes in on W + 5 + i, seen from s = W + 6 + i
    check_eq((ind(w + 6 + 1) >> 25) & 31, 1, "message 1: the first price")
    last = w + 5 + 16                                # message 16's price: the 16th, the run starts
    check_eq((ind(last + 1) >> 25) & 31, 16, "16 prices")
    check(ind(last + 1) >> 30 & 1, "busy")
    check(not ind(last + LATENCY) >> 31, "not done after 16 edges")
    v = ind(last + LATENCY + 1)
    check(v >> 31 and not (v >> 30 & 1), "done 17 edges after the 16th price")
    hist = [300 + i for i in range(1, 17)]            # bid 100+i, ask 200
    check_eq(v & 0x1FFFFFF, slope_of(hist), "the slope of those 16 prices")
    m.write(LM + H.LANE_CFG_OFF, 6, last + 40)        # emptied with the book
    check_eq(ind(last + 41), 0, "CFG empties it")
    check_eq(m.read(H.ADDR_LANE_H + H.LANE_IND_OFF, last + 41), 0, "lane H: IND reads 0")


if __name__ == "__main__":
    run_tests(globals())
