"""
test_ema_model.py - checks model/ema_model.py (lane L's running average, Step 19)
with cases worked out by hand, and its use in the market model (market_model.py):
when the average changes, what IND shows, what empties it.
"""
from minitest import check, check_eq, run_tests
import hw_defs as H
from ema_model import FRAC, K_RESET, ema_step, ind_value
from lanes_model import L as CL, make_table
from market_model import Market
from msg import ADD, ASK, BID, Msg

L = H.ADDR_LANE_L


def test_first_value():
    avg, valid = ema_step(0, False, 100, 104, 3)
    check_eq((avg, valid), (204 << FRAC, True), "first value after a clear = (bid + ask) x 256")


def test_rise_and_fall():
    avg = 204 << 8                                     # 52224
    avg, _ = ema_step(avg, True, 110, 114, 3)          # x = 57344, diff 5120, step 640
    check_eq(avg, 52864, "rise: avg + (x - avg) / 8")
    avg, _ = ema_step(avg, True, 90, 94, 3)            # x = 47104, diff -5760, step -720
    check_eq(avg, 52144, "fall: same size of step down")
    avg2, _ = ema_step(52145, True, 90, 94, 3)         # diff -5041: -630.1 rounds down to -631
    check_eq(avg2, 52145 - 631, "a falling step rounds down, like Verilog >>>")


def test_empty_side():
    check_eq(ema_step(1000, True, 0, 50, 3), (1000, True), "bid 0: nothing changes")
    check_eq(ema_step(0, False, 50, 0, 3), (0, False), "ask 0 on an empty average: still empty")


def test_k_edges():
    check_eq(ema_step(5000, True, 10, 10, 0)[0], 20 << 8, "k 0: avg = x")
    check_eq(ema_step(5000, True, 10, 10, 15)[0], 5000 + ((5120 - 5000) >> 15), "k 15: tiny step")
    check_eq(ema_step(0, False, 65535, 65535, 3)[0], 131070 << 8, "widest x fits 25 bits")
    check((131070 << 8) < (1 << 25), "25 bits are enough")


def test_ind_layout():
    check_eq(ind_value(0x123456, True, 5), (1 << 31) | (5 << 25) | 0x123456, "IND = valid, k, avg")
    check_eq(ind_value(0, False, K_RESET), 3 << 25, "after reset: k 3, nothing else")


FEED = [Msg(ADD, BID, 3, 1, 100, 5).pack(),          # 0: only a bid: no average yet
        Msg(ADD, ASK, 3, 2, 104, 1).pack(),          # 1: both sides: first value
        Msg(ADD, BID, 3, 3, 102, 2).pack()]          # 2: new best bid 102: bid + ask = 206, a step up


def started(w=10):
    m = Market(FEED)
    m.owner_done = (lambda lane, e: lane != 0)
    lo, hi = make_table({3: CL})
    m.write(H.ADDR_CLASSIFIER + H.CLS_LO_OFF, lo, 1)
    m.write(H.ADDR_CLASSIFIER + H.CLS_HI_OFF, hi, 2)
    m.write(L + H.LANE_CFG_OFF, 3, 3)
    m.write(H.ADDR_FEED_CTRL + H.FEED_COUNT_OFF, 3, 4)
    m.write(H.ADDR_FEED_CTRL + H.FEED_START_OFF, 1, w)
    return m


def test_market_timing():
    # message i applied on edge W + 4 + i; the EMA updates on W + 5 + i (with STATUS / TIN);
    # a load sampling at edge s sees it from s = W + 6 + i
    m = started()
    ind = lambda s: m.read(L + H.LANE_IND_OFF, s)
    check_eq(ind(10), 3 << 25, "before any message: k 3, empty")
    check_eq(ind(10 + 6 + 0) >> 31, 0, "after message 0 (bid only): still empty")
    check_eq(ind(10 + 6 + 1 - 1) >> 31, 0, "one edge too early for message 1")
    check_eq(ind(10 + 6 + 1) & 0x1FFFFFF, 204 << 8, "message 1: first value")
    want = (204 << 8) + (((206 << 8) - (204 << 8)) >> 3)
    check_eq(ind(10 + 6 + 2) & 0x1FFFFFF, want, "message 2: one step up (k 3)")


def test_market_k_and_clear():
    m = started()
    m.write(L + H.LANE_IND_OFF, 0, 15)                # k 0 from edge 15 on: message 1 (applied on 15) updates on 16 with k 0
    check_eq(m.read(L + H.LANE_IND_OFF, 17) & 0x1FFFFFF, 204 << 8, "message 1: first value (k does not matter)")
    check_eq(m.read(L + H.LANE_IND_OFF, 18) & 0x1FFFFFF, 206 << 8, "k 0: avg = x")
    check_eq((m.read(L + H.LANE_IND_OFF, 18) >> 25) & 15, 0, "IND shows the new k")
    m.write(L + H.LANE_CFG_OFF, 3, 20)                # new stock: book and average emptied
    check_eq(m.read(L + H.LANE_IND_OFF, 21) >> 31, 0, "emptied with the book")
    check_eq(m.read(H.ADDR_LANE_M + H.LANE_IND_OFF, 21), 0, "lane M: IND reads 0")


if __name__ == "__main__":
    run_tests(globals())
