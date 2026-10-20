"""
test_market_model.py - checks model/market_model.py, the cycle-exact model of the
feed unit, class table and three lanes on the MMIO bus that the ISS uses
(Step 10; three lanes since Step 13).

Hand-worked timing on a tiny feed (the hardware rules are in the model's header):
START on edge W, message i handed to the dispatcher on edge W + 3 + i and applied
to its lane's book on edge W + 4 + i, a load sampling at edge s sees the registers
after edge s - 1. The full check against the hardware is the soc test
(market_probe, book_demo, lanes_check: every value compared); these cases make sure
the model's own rules are what we think they are.
"""
from minitest import check, check_eq, run_tests
import hw_defs as H
from lanes_model import L as CL, M as CM, H as CH, make_table
from market_model import Market
from msg import ADD, ASK, BID, Msg

F, C = H.ADDR_FEED_CTRL, H.ADDR_CLASSIFIER
L, M, LH = H.ADDR_LANE_L, H.ADDR_LANE_M, H.ADDR_LANE_H
FEED = [Msg(ADD, BID, 3, 1, 100, 5).pack(),          # 0: lane L's stock
        Msg(ADD, ASK, 7, 2, 300, 1).pack(),          # 1: stock 7 -> lane H
        Msg(ADD, ASK, 3, 3, 105, 2).pack(corrupt_checksum=True),   # 2: dropped by the parser
        Msg(ADD, ASK, 3, 4, 104, 9).pack(),          # 3: lane L
        Msg(ADD, BID, 9, 5, 50, 1).pack()]           # 4: stock 9: ignore
TABLE = make_table({3: CL, 5: CM, 7: CH})


def started(count=4, w=10, table=TABLE):
    m = Market(FEED)
    m.owner_done = (lambda lane, e: lane != 0)          # one core: core L may use every lane
    m.write(C + H.CLS_LO_OFF, table[0], 1)
    m.write(C + H.CLS_HI_OFF, table[1], 2)
    m.write(L + H.LANE_CFG_OFF, 3, 3)
    m.write(LH + H.LANE_CFG_OFF, 7, 4)
    m.write(F + H.FEED_COUNT_OFF, count, 5)
    m.write(F + H.FEED_START_OFF, 1, w)
    return m


def test_book_appears_at_the_right_edge():
    m = started()                                             # W = 10: msg 0 applied on edge 14
    check_eq(m.read(L + H.LANE_BID_OFF, 14), 0, "edge 14 not visible to a load sampling at 14")
    check_eq(m.read(L + H.LANE_BID_OFF, 15), 100, "visible at 15")
    check_eq(m.read(L + H.LANE_ASK_OFF, 17), 0, "msg 3 (edge 17) not yet")
    check_eq(m.read(L + H.LANE_ASK_OFF, 18), 104)
    check_eq(m.read(L + H.LANE_DEPTH_OFF, 18), (9 << 16) | 5)


def test_each_lane_gets_its_stocks():
    m = started(count=5)
    check_eq(m.read(LH + H.LANE_ASK_OFF, 15), 0, "msg 1 on edge 15")
    check_eq(m.read(LH + H.LANE_ASK_OFF, 16), 300, "lane H has stock 7")
    check_eq(m.read(M + H.LANE_STATUS_OFF, 30), 0, "lane M got nothing")
    check_eq(m.read(L + H.LANE_ASK_OFF, 30), 104, "lane L doesn't see stock 7")
    check_eq(m.read(C + H.CLS_IGN_OFF, 17), 0, "stock 9 handed over on edge 17")
    check_eq(m.read(C + H.CLS_IGN_OFF, 18), 1, "counted after edge 17")
    check_eq(m.read(C + H.CLS_LO_OFF, 30), TABLE[0])


def test_reset_table_ignores_everything():
    m = started(table=(0xFFFFFFFF, 0xFFFFFFFF))
    check_eq(m.read(L + H.LANE_BID_OFF, 40), 0, "nothing reaches a lane")
    check_eq(m.read(C + H.CLS_IGN_OFF, 40), 3, "3 good messages ignored")


def test_table_change_counts_at_the_hand_over():
    m = started()
    m.write(C + H.CLS_LO_OFF, 0xFFFFFFFF, 15)        # after edge 15: msg 3 (handed over on 16) ignored
    check_eq(m.read(L + H.LANE_ASK_OFF, 30), 0, "msg 3 ignored")
    m2 = started()
    m2.write(C + H.CLS_LO_OFF, 0xFFFFFFFF, 16)       # too late for msg 3 (looked up before edge 16)
    check_eq(m2.read(L + H.LANE_ASK_OFF, 30), 104)


def test_feed_status_running_done_and_drops():
    m = started()
    check_eq(m.read(F + H.FEED_STATUS_OFF, 11), 1, "running right after START")
    check_eq(m.read(F + H.FEED_STATUS_OFF, 14) >> 16, 0, "word 2 not taken by the parser yet")
    check_eq(m.read(F + H.FEED_STATUS_OFF, 15) >> 16, 1, "word 2 taken on edge W + 2 + 2 = 14")
    check_eq(m.read(F + H.FEED_STATUS_OFF, 17) & 3, 1, "done on edge W + 4 + 3 = 17: not visible at 17")
    check_eq(m.read(F + H.FEED_STATUS_OFF, 18) & 3, 2, "done, not running")


def test_changed_bit_and_tin_per_lane():
    m = started()
    check_eq(m.read(L + H.LANE_STATUS_OFF, 15) & 1, 0, "msg 0 sets the bit on edge 15")
    check_eq(m.read(L + H.LANE_STATUS_OFF, 16) & 1, 1, "set; this read clears it on edge 16")
    check_eq(m.read(L + H.LANE_STATUS_OFF, 17) & 1, 0, "cleared")
    check_eq(m.read(L + H.LANE_STATUS_OFF, 19) & 1, 1, "msg 3 set it on edge 18")
    check_eq(m.t_in(0, 19), 17, "TIN = counter just before edge 18")
    check_eq(m.read(L + H.LANE_TIN_OFF, 19), 17, "lane L's own TIN is the same")
    check_eq(m.read(LH + H.LANE_TIN_OFF, 19), 15, "lane H: msg 1 applied on 15, TIN = 15")
    check_eq(m.read(LH + H.LANE_STATUS_OFF, 19) & 1, 1)
    restarted = (lambda e: 6 if e >= 6 else 0)                # counter restarted on edge 6
    m2 = started()
    m2.bases[0] = restarted
    check_eq(m2.t_in(0, 19), 11, "TIN follows a counter restart")


def test_change_on_the_read_edge_wins():
    m = started()
    m.read(L + H.LANE_STATUS_OFF, 16)                 # clears on edge 16
    check_eq(m.read(L + H.LANE_STATUS_OFF, 18) & 1, 0, "msg 3 sets on edge 18; read at 18 sees 0")
    check_eq(m.read(L + H.LANE_STATUS_OFF, 19) & 1, 1, "the read on edge 18 did not clear it")


def test_stop_and_restart():
    m = started(w=10)
    m.write(F + H.FEED_START_OFF, 0, 14)             # stop on edge 14: msg 0 (handed over 13) arrives,
    check_eq(m.read(F + H.FEED_STATUS_OFF, 30) & 3, 0, "stopped: not running, not done")
    check_eq(m.read(L + H.LANE_BID_OFF, 30), 100, "msg 0 arrived on edge 14")
    check_eq(m.read(LH + H.LANE_ASK_OFF, 30), 0, "msg 1 (handed over on 14) lost")
    m.write(F + H.FEED_START_OFF, 1, 40)              # restart: books emptied
    check_eq(m.read(L + H.LANE_BID_OFF, 41), 0, "book emptied by START")
    check_eq(m.read(L + H.LANE_ASK_OFF, 60), 104, "full run again")


def test_cfg_clears_one_lane_and_level_signal_tout():
    m = started()
    m.write(L + H.LANE_LEVEL_OFF, 0x100, 20)
    check_eq(m.read(L + H.LANE_LEVEL_OFF, 21), (9 << 16) | 104, "ask level 0")
    m.write(L + H.LANE_SIGNAL_OFF, 2, 22)
    m.write(LH + H.LANE_SIGNAL_OFF, 1, 23)
    check_eq(m.read(LH + H.LANE_TOUT_OFF, 24), 22)
    check_eq(m.read(L + H.LANE_TOUT_OFF, 24), 21)
    m.write(L + H.LANE_SIGNAL_OFF, 5, 25)                     # ignored
    check_eq(m.read(L + H.LANE_SIGNAL_OFF, 26), 2)
    m.write(L + H.LANE_CFG_OFF, 7, 27)
    check_eq(m.read(L + H.LANE_ASK_OFF, 28), 0, "CFG empties lane L's book")
    check_eq(m.read(L + H.LANE_STATUS_OFF, 28), 0)
    check_eq(m.read(LH + H.LANE_ASK_OFF, 28), 300, "lane H untouched")


def test_cfg_on_the_apply_edge_loses_only_that_lane():
    m = started()
    m.write(L + H.LANE_CFG_OFF, 3, 14)              # msg 0 for lane L applied on 14: lost
    check_eq(m.read(L + H.LANE_BID_OFF, 30), 0)
    m2 = started()
    m2.write(LH + H.LANE_CFG_OFF, 7, 14)            # lane H cleared on 14: lane L's msg 0 still there
    check_eq(m2.read(L + H.LANE_BID_OFF, 30), 100)
    check_eq(m2.read(LH + H.LANE_ASK_OFF, 30), 300, "msg 1 (edge 15) after the clear")


def test_who_may_use_what():
    m = started()
    m.owner_done = (lambda lane, e: lane == 2 and e >= 30)      # core H finishes, seen from edge 30
    check_eq(m.read(L + H.LANE_ASK_OFF, 25, core=1), 0, "core M can't read lane L")
    check_eq(m.read(F + H.FEED_STATUS_OFF, 25, core=1) & 3, 2, "core M may read the feed STATUS")
    check_eq(m.read(F + H.FEED_COUNT_OFF, 25, core=2), 0, "...but nothing else of the feed")
    check_eq(m.read(C + H.CLS_LO_OFF, 25, core=2), 0, "nor the class table")
    check_eq(m.read(LH + H.LANE_ASK_OFF, 25, core=0), 0, "core L can't use lane H while core H runs")
    check_eq(m.read(LH + H.LANE_ASK_OFF, 25, core=2), 300, "core H can")
    check_eq(m.read(LH + H.LANE_ASK_OFF, 31, core=0), 300, "core L can once core H has finished")
    m.write(LH + H.LANE_CFG_OFF, 4, 26, core=0)                # ignored: lane H still core H's
    check_eq(m.read(LH + H.LANE_CFG_OFF, 27, core=2), 7)
    m.write(F + H.FEED_START_OFF, 1, 28, core=1)               # ignored: only core L starts the feed
    check_eq(m.read(L + H.LANE_ASK_OFF, 29), 104, "book still there")


def test_kill_blocks_decisions_from_the_next_edge():
    m = started()
    m.write(L + H.LANE_SIGNAL_OFF, 1, 20)
    m.kill_at = 22
    m.write(LH + H.LANE_SIGNAL_OFF, 2, 22)                     # same edge as KILL: still goes through
    check_eq(m.read(LH + H.LANE_SIGNAL_OFF, 23), 2)
    m.write(L + H.LANE_SIGNAL_OFF, 2, 23)                      # after: ignored
    check_eq(m.read(L + H.LANE_SIGNAL_OFF, 24), 1)
    check_eq(m.read(L + H.LANE_TOUT_OFF, 24), 19, "TOUT not stamped either")


def test_count_zero_done_at_once():
    m = started(count=0)
    check_eq(m.read(F + H.FEED_STATUS_OFF, 11) & 3, 2)
    check(m.read(L + H.LANE_BID_OFF, 100) == 0, "nothing played")


if __name__ == "__main__":
    run_tests(globals())
