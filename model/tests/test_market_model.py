"""
test_market_model.py - checks model/market_model.py, the cycle-exact model of the
feed unit + order book on the MMIO bus that the ISS uses (Step 10).

Hand-worked timing on a tiny feed (the hardware rules are in the model's header):
START on edge W, message i handed over on edge W + 3 + i, a load sampling at edge
s sees the registers after edge s - 1. The full check against the hardware is the
soc test (market_probe and book_demo, every value compared); these cases make sure
the model's own rules are what we think they are.
"""
from minitest import check, check_eq, run_tests
import hw_defs as H
from market_model import Market
from msg import ADD, ASK, BID, Msg

F, L = H.ADDR_FEED_CTRL, H.ADDR_LANE_L
NOBASE = (lambda e: 0)
FEED = [Msg(ADD, BID, 3, 1, 100, 5).pack(),          # 0: ours
        Msg(ADD, ASK, 7, 2, 300, 1).pack(),          # 1: other stock
        Msg(ADD, ASK, 3, 3, 105, 2).pack(corrupt_checksum=True),   # 2: dropped
        Msg(ADD, ASK, 3, 4, 104, 9).pack()]          # 3: ours


def started(count=4, w=10):
    m = Market(FEED)
    m.write(L + H.LANE_CFG_OFF, 3, 2, NOBASE)
    m.write(F + H.FEED_COUNT_OFF, count, 3, NOBASE)
    m.write(F + H.FEED_START_OFF, 1, w, NOBASE)
    return m


def test_book_appears_at_the_right_edge():
    m = started()                                             # W = 10: msg 0 on edge 13
    check_eq(m.read(L + H.LANE_BID_OFF, 13, NOBASE), 0, "edge 13 not visible to a load sampling at 13")
    check_eq(m.read(L + H.LANE_BID_OFF, 14, NOBASE), 100, "visible at 14")
    check_eq(m.read(L + H.LANE_ASK_OFF, 16, NOBASE), 0, "msg 3 (edge 16) not yet")
    check_eq(m.read(L + H.LANE_ASK_OFF, 17, NOBASE), 104)
    check_eq(m.read(L + H.LANE_DEPTH_OFF, 17, NOBASE), (9 << 16) | 5)


def test_feed_status_running_done_and_drops():
    m = started()
    check_eq(m.read(F + H.FEED_STATUS_OFF, 11, NOBASE), 1, "running right after START")
    check_eq(m.read(F + H.FEED_STATUS_OFF, 14, NOBASE) >> 16, 0, "word 2 not taken by the parser yet")
    check_eq(m.read(F + H.FEED_STATUS_OFF, 15, NOBASE) >> 16, 1, "word 2 taken on edge W + 2 + 2 = 14")
    check_eq(m.read(F + H.FEED_STATUS_OFF, 17, NOBASE) & 3, 1, "done on edge W + 4 + 3 = 17: not visible at 17")
    check_eq(m.read(F + H.FEED_STATUS_OFF, 18, NOBASE) & 3, 2, "done, not running")


def test_changed_bit_and_tin():
    m = started()
    check_eq(m.read(L + H.LANE_STATUS_OFF, 14, NOBASE) & 1, 0, "msg 0 sets the bit on edge 14")
    check_eq(m.read(L + H.LANE_STATUS_OFF, 15, NOBASE) & 1, 1, "set; this read clears it on edge 15")
    check_eq(m.read(L + H.LANE_STATUS_OFF, 16, NOBASE) & 1, 0, "cleared")
    check_eq(m.read(L + H.LANE_STATUS_OFF, 18, NOBASE) & 1, 1, "msg 3 set it on edge 17")
    check_eq(m.t_in(18, NOBASE), 16, "TIN = counter just before edge 17")
    restarted = (lambda e: 6 if e >= 6 else 0)                # counter restarted on edge 6
    m2 = started()
    check_eq(m2.t_in(18, restarted), 10, "TIN follows a counter restart")


def test_change_on_the_read_edge_wins():
    m = started()
    m.read(L + H.LANE_STATUS_OFF, 15, NOBASE)                 # clears on edge 15
    check_eq(m.read(L + H.LANE_STATUS_OFF, 17, NOBASE) & 1, 0, "msg 3 sets on edge 17; read at 17 sees 0")
    check_eq(m.read(L + H.LANE_STATUS_OFF, 18, NOBASE) & 1, 1, "the read on edge 17 did not clear it")


def test_stop_and_restart():
    m = started(w=10)
    m.write(F + H.FEED_START_OFF, 0, 14, NOBASE)             # stop on edge 14: msg 0 (13) and 1 (14) happened
    check_eq(m.read(F + H.FEED_STATUS_OFF, 30, NOBASE) & 3, 0, "stopped: not running, not done")
    check_eq(m.read(L + H.LANE_ASK_OFF, 30, NOBASE), 0, "msg 3 never came")
    check_eq(m.read(L + H.LANE_BID_OFF, 30, NOBASE), 100)
    m.write(F + H.FEED_START_OFF, 1, 40, NOBASE)              # restart: book emptied
    check_eq(m.read(L + H.LANE_BID_OFF, 41, NOBASE), 0, "book emptied by START")
    check_eq(m.read(L + H.LANE_ASK_OFF, 50, NOBASE), 104, "full run again")


def test_cfg_clears_and_level_signal():
    m = started()
    m.write(L + H.LANE_LEVEL_OFF, 0x100, 20, NOBASE)
    check_eq(m.read(L + H.LANE_LEVEL_OFF, 21, NOBASE), (9 << 16) | 104, "ask level 0")
    check_eq(m.write(L + H.LANE_SIGNAL_OFF, 2, 22, NOBASE), "stamp_out")
    check_eq(m.write(L + H.LANE_SIGNAL_OFF, 5, 23, NOBASE), None, "5 ignored")
    check_eq(m.read(L + H.LANE_SIGNAL_OFF, 24, NOBASE), 2)
    m.write(L + H.LANE_CFG_OFF, 7, 25, NOBASE)
    check_eq(m.read(L + H.LANE_ASK_OFF, 26, NOBASE), 0, "CFG empties the book")
    check_eq(m.read(L + H.LANE_STATUS_OFF, 26, NOBASE), 0)


def test_count_zero_done_at_once():
    m = started(count=0)
    check_eq(m.read(F + H.FEED_STATUS_OFF, 11, NOBASE) & 3, 2)
    check(m.read(L + H.LANE_BID_OFF, 100, NOBASE) == 0, "nothing played")


if __name__ == "__main__":
    run_tests(globals())
