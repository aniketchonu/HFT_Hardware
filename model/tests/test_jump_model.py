"""
test_jump_model.py - checks model/jump_model.py (lane H's jump detector, Step 21)
with cases worked out by hand, and its use in the market model (market_model.py):
on which edge a jump shows, which SIGNAL writes are ignored, what empties it.
"""
from minitest import check, check_eq, run_tests
import hw_defs as H
from jump_model import EMPTY, N_RESET, T_RESET, ind_value, jump_step
from lanes_model import H as CH, make_table
from market_model import Market
from msg import ADD, ASK, BID, Msg

LH = H.ADDR_LANE_H


def test_reset_values():
    check_eq((T_RESET, N_RESET), (40, 0), "T 40, N 0 after reset")
    check_eq((H.JUMP_T_RESET, H.JUMP_N_RESET), (40, 0), "same as mmio_map.vh")


def test_first_price_then_steps():
    st = jump_step(EMPTY, 100, 102, 40, 3)
    check_eq(st, (True, 202, 0, 0, 0), "first price: only remembered")
    st = jump_step(st, 110, 112, 40, 3)
    check_eq((st.step, st.cool, st.count), (20, 0, 0), "step 20: no jump")
    st = jump_step(st, 130, 132, 40, 3)
    check_eq((st.step, st.cool, st.count), (40, 0, 0), "step exactly T: no jump")
    st = jump_step(st, 151, 152, 40, 3)
    check_eq((st.step, st.cool, st.count), (41, 3, 1), "step T + 1: a jump, cool N")


def test_cooldown():
    st = EMPTY._replace(have=True, prev=1000, cool=3, count=1)
    st = jump_step(st, 500, 501, 40, 3)
    check_eq(st.cool, 2, "a quiet change counts it down")
    st = jump_step(st, 300, 300, 40, 3)
    check_eq((st.cool, st.count), (3, 2), "a jump down restarts it")
    for _ in range(3):
        st = jump_step(st, 300, 300, 40, 3)          # the same price again: quiet
    check_eq(st.cool, 0, "three quiet changes later: over")
    st = jump_step(st, 300, 300, 40, 3)
    check_eq(st.cool, 0, "doesn't go below 0")
    check_eq(jump_step(st, 0, 999, 40, 3), st, "an empty side changes nothing")


def test_edges_of_the_range():
    st = jump_step(EMPTY._replace(have=True, prev=2), 65535, 65535, 40, 15)
    check_eq(st.step, 0xFFFF, "a step of 131068 is shown as 65535")
    st = EMPTY._replace(have=True, prev=0, count=255)
    check_eq(jump_step(st, 50, 50, 0, 1).count, 255, "count stops at 255")
    check_eq(jump_step(EMPTY._replace(have=True, prev=10), 50, 50, 0, 0).cool, 0, "N 0: counted, nothing blocked")


def test_ind_layout():
    st = EMPTY._replace(step=0x1234, cool=5, count=0x9A)
    check_eq(ind_value(st), (1 << 31) | (0x9A << 20) | (5 << 16) | 0x1234, "IND = cooling, count, cool, step")


FEED = [Msg(ADD, BID, 9, 1, 1000, 5).pack(),         # 0: only a bid
        Msg(ADD, ASK, 9, 2, 1002, 1).pack(),         # 1: first price 2002
        Msg(ADD, BID, 9, 3, 1001, 2).pack(),         # 2: 2003: a step of 1
        Msg(ADD, ASK, 9, 4, 1050, 1).pack(),         # 3: a deeper ask: no change of price, step 0
        Msg(ADD, BID, 9, 5, 1040, 1).pack()]         # 4: best bid 1040: 2042, a step of 39


def started(t=10, n=2, w=10):
    m = Market(FEED)
    m.owner_done = (lambda lane, e: lane != 0)
    lo, hi = make_table({9: CH})
    m.write(H.ADDR_CLASSIFIER + H.CLS_LO_OFF, lo, 1)
    m.write(H.ADDR_CLASSIFIER + H.CLS_HI_OFF, hi, 2)
    m.write(LH + H.LANE_CFG_OFF, 9, 3)
    m.write(LH + H.LANE_IND_OFF, (n << 16) | t, 4)
    m.write(H.ADDR_FEED_CTRL + H.FEED_COUNT_OFF, len(FEED), 5)
    m.write(H.ADDR_FEED_CTRL + H.FEED_START_OFF, 1, w)
    return m


def test_market_timing_and_block():
    # message i applied on W + 4 + i, the detector updates on W + 5 + i, seen from s = W + 6 + i
    m = started()
    ind = lambda s: m.read(LH + H.LANE_IND_OFF, s)
    w = 10
    check_eq(ind(w + 6 + 2) & 0xFFFF, 1, "message 2: step 1")
    check_eq(ind(w + 6 + 4 - 1) >> 31, 0, "one edge before message 4's update: not cooling")
    v = ind(w + 6 + 4)
    check_eq((v >> 31, (v >> 16) & 15, (v >> 20) & 0xFF, v & 0xFFFF), (1, 2, 1, 39), "message 4: a jump (39 > 10), cool 2")
    # a SIGNAL on edge W + 5 + 4 (the jump's own edge) is still taken; one edge later it's ignored
    m.write(LH + H.LANE_SIGNAL_OFF, 1, w + 5 + 4)
    check_eq(m.read(LH + H.LANE_SIGNAL_OFF, w + 5 + 4 + 1), 1, "SIGNAL on the jump's edge: taken")
    m.write(LH + H.LANE_SIGNAL_OFF, 2, w + 5 + 4 + 1)
    check_eq(m.read(LH + H.LANE_SIGNAL_OFF, w + 5 + 4 + 2), 1, "SIGNAL while cooling: ignored")
    m.write(LH + H.LANE_CFG_OFF, 9, w + 30)          # emptied with the book: not cooling any more
    check_eq(ind(w + 31), 0, "CFG empties it")
    m.write(LH + H.LANE_SIGNAL_OFF, 2, w + 31)
    check_eq(m.read(LH + H.LANE_SIGNAL_OFF, w + 32), 2, "after the empty: decisions taken again")


def test_market_reset_values():
    m = Market(FEED)
    m.owner_done = (lambda lane, e: lane != 0)       # one core: core L may use lane H
    check_eq(m.read(LH + H.LANE_IND_OFF, 5), 0, "after reset: nothing")
    m.write(LH + H.LANE_IND_OFF, (3 << 16) | 100, 6)
    check_eq(m.jump_cfg_at(6)[1:], (100, 3), "IND write sets T and N")


if __name__ == "__main__":
    run_tests(globals())
