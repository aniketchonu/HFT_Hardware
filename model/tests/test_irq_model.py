"""
test_irq_model.py - checks model/irq_model.py (lane H's interrupt latch, Step 28) with
cases worked out by hand, and its use in the market model: a jump of lane H's detector
sets it on the detector's edge, IRQ / IRQ_T read back, START and a new stock don't
touch it, a jump on the edge the book is cleared is lost.
"""
from minitest import check, check_eq, run_tests
import hw_defs as H
from irq_model import IRQ_ENABLE, IRQ_PENDING, IrqDevice, IrqLatch
from lanes_model import H as CH, make_table
from market_model import Market
from msg import ADD, ASK, BID, Msg

LH = H.ADDR_LANE_H


def test_reset():
    q = IrqLatch()
    check_eq(q.state(100), (0, 0), "nothing pending, not enabled after reset")
    check(not q.line(100), "line low")
    check_eq((IRQ_PENDING, IRQ_ENABLE), (H.IRQ_PENDING, H.IRQ_ENABLE), "bits as in mmio_map.vh")


def test_set_enable_clear():
    q = IrqLatch()
    q.set_on(10)
    check_eq(q.state(9), (0, 0), "before the jump's edge")
    check_eq(q.state(10), (1, 0), "pending from its edge on")
    check(not q.line(10), "pending but not enabled: line low")
    q.write(IRQ_ENABLE, 12)
    check(q.line(12), "enabled on edge 12: line high")
    check(not q.line(11), "not yet on edge 11")
    q.write(IRQ_ENABLE | IRQ_PENDING, 20)
    check_eq(q.state(20), (0, 1), "cleared on 20, still enabled")
    check(not q.line(20), "line low again")


def test_jump_wins_over_clear():
    q = IrqLatch()
    q.write(IRQ_ENABLE, 1)
    q.set_on(5)
    q.write(IRQ_ENABLE | IRQ_PENDING, 9)
    q.set_on(9)
    check_eq(q.state(9), (1, 1), "jump on the clear's own edge: still pending")
    q.set_on(15)
    q.write(IRQ_ENABLE | IRQ_PENDING, 16)
    check_eq(q.state(16), (0, 1), "jump one edge before the clear: wiped")


def test_write_without_clear_keeps_pending():
    q = IrqLatch()
    q.set_on(3)
    q.write(IRQ_ENABLE, 4)
    check_eq(q.state(4), (1, 1), "bit0 = 0: pending stays")
    q.write(0, 6)
    check_eq(q.state(6), (1, 0), "disable: pending stays, line low")
    check(not q.line(6), "line low")


def test_read_sees_the_edge_before():
    q = IrqLatch()
    q.write(IRQ_ENABLE, 2)
    q.set_on(7)
    check_eq(q.read(7), IRQ_ENABLE, "a load sampling on edge 7 sees edge 6")
    check_eq(q.read(8), IRQ_ENABLE | IRQ_PENDING, "on edge 8 it sees the jump")


def test_device_owns_its_address():
    d = IrqDevice([5, 3])
    check(d.owns(LH + H.LANE_IRQ_OFF), "lane H's IRQ register")
    check(not d.owns(LH + H.LANE_IND_OFF), "not IND")
    check_eq(d.sets, [3, 5], "jump edges sorted")


def feed_with_jump():
    """stock 9 (lane H): a book, then a jump of bid + ask by 100 (> T = 40)"""
    words = [Msg(ADD, BID, 9, 1, 1000, 1).pack(), Msg(ADD, ASK, 9, 2, 1010, 1).pack(),
             Msg(ADD, BID, 9, 3, 1100, 1).pack()]
    return words


def run_market(words):
    m = Market(words)
    m.write(H.ADDR_CLASSIFIER + H.CLS_LO_OFF, make_table({9: CH})[0], 1)
    m.write(H.ADDR_CLASSIFIER + H.CLS_HI_OFF, make_table({9: CH})[1], 2)
    m.write(LH + H.LANE_CFG_OFF, 9, 3, core=2)
    m.write(LH + H.LANE_IRQ_OFF, IRQ_ENABLE, 4, core=2)
    m.write(H.ADDR_FEED_CTRL + H.FEED_COUNT_OFF, len(words), 5)
    m.write(H.ADDR_FEED_CTRL + H.FEED_START_OFF, 1, 10)
    return m


def test_market_jump_sets_the_latch():
    m = run_market(feed_with_jump())
    # message i reaches the book on edge 10 + 4 + i; the detector (and TIN) on the next edge
    check(not m.irq_line(15), "first price on edge 15: only remembered")
    check(not m.irq_line(16), "second price: bid + ask 2010, no jump yet")
    check(m.irq_line(17), "third message: bid 1100 -> bid + ask 2110, a jump of 100 on edge 17")
    check_eq(m.read(LH + H.LANE_IRQ_OFF, 18, core=2), IRQ_ENABLE | IRQ_PENDING, "IRQ reads pending + enable")
    check_eq(m.read(LH + H.LANE_IRQT_OFF, 18, core=2), m.t_in(2, 18), "IRQ_T = lane H's TIN of that change")
    check_eq(m.read(H.ADDR_LANE_L + H.LANE_IRQ_OFF, 18, core=0), 0, "lane L has no latch")


def test_market_clear_and_start():
    m = run_market(feed_with_jump())
    m.write(LH + H.LANE_IRQ_OFF, IRQ_ENABLE | IRQ_PENDING, 20, core=2)
    check(not m.irq_line(20), "the handler's clear")
    m.write(H.ADDR_FEED_CTRL + H.FEED_START_OFF, 1, 30)
    check_eq(m.read(LH + H.LANE_IRQ_OFF, 31, core=2), IRQ_ENABLE, "START keeps enable, nothing new pending")
    check(m.irq_line(37), "the same jump again in the second run")


def test_market_jump_lost_on_a_book_clear():
    m = run_market(feed_with_jump())
    m.write(LH + H.LANE_CFG_OFF, 9, 17, core=2)          # lane H's book emptied on the jump's edge
    check(not m.irq_line(17), "the jump on the clear's edge is lost")
    check_eq(m.read(LH + H.LANE_IRQT_OFF, 18, core=2), 0, "no IRQ_T either")


if __name__ == "__main__":
    run_tests(globals())
