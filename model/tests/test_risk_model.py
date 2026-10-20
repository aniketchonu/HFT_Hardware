"""
test_risk_model.py - checks model/risk_model.py (the risk checks on decisions, Step 22)
with cases worked out by hand, and its use in the market model (market_model.py):
which decisions are taken, POS / REJ / RISK / RATE, the token bucket's exact timing,
what START resets.
"""
from minitest import check, check_eq, run_tests
import hw_defs as H
from lanes_model import H as CH, make_table
from market_model import Market
from msg import ADD, ASK, BID, Msg
from risk_model import R_BAND, R_COOL, R_KILL, R_POS, R_RATE, R_SIZE, Risk, decode

LH, LL = H.ADDR_LANE_H, H.ADDR_LANE_L


def order(side, qty=0, price=0):
    return (price << 16) | (qty << 8) | side


def test_decode():
    check_eq(decode(1), (True, True, 1, 0), "1: buy 1 at the best price")
    check_eq(decode(2), (True, False, 1, 0), "2: sell 1 at the best price")
    check_eq(decode(order(1, 7, 500)), (True, True, 7, 500), "quantity and price")
    check(not decode(3)[0] and not decode(0)[0], "side 3 / 0: not a decision")
    check(not decode(0x105)[0], "a bit in [7:2]: not a decision")


def test_position_limit():
    r = Risk(False)
    r.cycle(1, risk_wr=True, cfg=3)
    for e, (w, want) in enumerate([(order(1, 2), True), (order(1, 2), False), (order(2, 5), True),
                                   (order(2, 1), False), (order(1, 6), True)], start=2):
        _, acc, why = r.cycle(e, sig_wr=True, word=w, bid=100, ask=102)
        check_eq(acc, want, f"position step {e}")
    check_eq((r.pos, r.rejects, r.reason), (3, 2, R_POS), "position 3, 2 rejects, reason position")
    r.cycle(9, risk_wr=True, cfg=0xFFFF_FF00 | 3)
    check_eq(r.risk, 3, "lanes L / M keep only the position limit")


def test_lane_h_rules():
    r = Risk(True)
    r.cycle(1, risk_wr=True, cfg=(10 << 16) | (4 << 8))         # band 10, max 4, no position limit
    check_eq(r.check(order(1, 5), 100, 104, False, False)[1], R_SIZE, "5 > 4: size")
    check_eq(r.check(order(1, 1, 112), 100, 104, False, False)[1], 0, "2 x 112 - 204 = 20: inside the band")
    check_eq(r.check(order(1, 1, 113), 100, 104, False, False)[1], R_BAND, "22 > 20: outside")
    check_eq(r.check(order(2, 1, 92), 100, 104, False, False)[1], 0, "below the middle, 20: inside")
    check_eq(r.check(order(2, 1), 0, 104, False, False)[1], R_BAND, "no bid: no middle price")
    check_eq(r.check(order(1, 9), 100, 104, True, True)[1], R_SIZE | R_KILL | R_COOL, "several reasons at once")


def test_token_bucket():
    r = Risk(True)
    r.cycle(10, rate_wr=True, cfg=(3 << 16) | 2)                # 2 tokens, one back every 3 cycles
    got = []
    for e in range(11, 21):
        got.append(r.cycle(e, sig_wr=True, word=1, bid=10, ask=12)[1])
    # tokens 2 after edge 10; the counter ticks on edges 13, 16, 19 (every 3rd edge after the write)
    check_eq(got, [True, True, False, True, False, False, True, False, False, True], "accepted edges")
    r.advance_to(40)
    check_eq(r.tokens, 2, "refilled to 2, no more")
    r.cycle(41, rate_wr=True, cfg=0)
    check_eq(r.check(1, 10, 12, False, False)[1], 0, "size 0: no rate rule")


def test_clear():
    r = Risk(True)
    r.cycle(1, rate_wr=True, cfg=(100 << 16) | 1)
    r.cycle(2, sig_wr=True, word=1, bid=10, ask=12)
    r.cycle(3, sig_wr=True, word=1, bid=10, ask=12)               # no token: rejected
    check_eq((r.pos, r.rejects), (1, 1), "one taken, one rejected")
    r.cycle(4, clear=True, sig_wr=True, word=1, bid=10, ask=12)   # START on a decision's edge: START wins
    check_eq((r.pos, r.rejects, r.reason, r.tokens), (0, 0, 0, 1), "START: all back, bucket full")
    check_eq(r.rate, (100 << 16) | 1, "the limits stay")


def test_position_held():
    r = Risk(False)
    for e in range(1, 140):
        r.cycle(e, sig_wr=True, word=order(1, 255), bid=1, ask=1)
    check_eq(r.pos, 32767, "held at 32767")


FEED = [Msg(ADD, BID, 9, 1, 1000, 5).pack(), Msg(ADD, ASK, 9, 2, 1004, 1).pack()]


def test_market():
    m = Market(FEED)
    m.owner_done = (lambda lane, e: lane != 0)
    lo, hi = make_table({9: CH})
    m.write(H.ADDR_CLASSIFIER + H.CLS_LO_OFF, lo, 1)
    m.write(H.ADDR_CLASSIFIER + H.CLS_HI_OFF, hi, 2)
    m.write(LH + H.LANE_CFG_OFF, 9, 3)
    m.write(H.ADDR_FEED_CTRL + H.FEED_COUNT_OFF, 2, 4)
    m.write(LH + H.LANE_RISK_OFF, (3 << 16) | 2, 5)                 # band 3, position 2
    m.write(H.ADDR_FEED_CTRL + H.FEED_START_OFF, 1, 10)            # ask applied on edge 15
    m.write(LH + H.LANE_SIGNAL_OFF, order(1, 1, 1003), 15)          # the book after 14: no ask yet
    check_eq(m.read(LH + H.LANE_REJ_OFF, 16), R_BAND, "no ask on edge 14: no middle price")
    m.write(LH + H.LANE_SIGNAL_OFF, order(1, 1, 1003), 16)          # 2 x 1003 - 2004 = 2 <= 6
    check_eq(m.read(LH + H.LANE_SIGNAL_OFF, 17), order(1, 1, 1003), "taken once the ask is there")
    m.write(LH + H.LANE_SIGNAL_OFF, order(1, 2), 17)                # position 3 > 2
    check_eq(m.read(LH + H.LANE_POS_OFF, 18), (2 << 16) | 1, "position 1, 2 rejects (band, then position)...")
    check_eq(m.read(LH + H.LANE_REJ_OFF, 18), R_POS, "... for the position")
    check_eq(m.read(LH + H.LANE_RISK_OFF, 18), (3 << 16) | 2, "RISK reads back")
    m.write(H.ADDR_FEED_CTRL + H.FEED_START_OFF, 1, 30)
    check_eq(m.read(LH + H.LANE_POS_OFF, 31), 0, "START resets position and rejects")
    check_eq(m.read(LL + H.LANE_RATE_OFF, 31), 0, "lane L has no RATE")


if __name__ == "__main__":
    run_tests(globals())
