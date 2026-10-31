#!/usr/bin/env python3
"""
jump_model.py - the Python reference for rtl/lanes/jump_unit.v (Step 21): lane H's
price-jump detector and cool-down.

    st = jump_step(st, bid, ask, t, n)    one edge where lane H's book took a message
                                          of its stock (t, n: as before that edge)
    st = EMPTY                            after a clear (feed START, new stock)
    st.cool != 0                          cooling: lane H's decisions are ignored
    is_jump(st, bid, ask, t)              (Step 28) this edge records a jump (interrupt latch)

State (have, prev, step, cool, count). With x = bid + ask: the first price after a
clear is only remembered; after that step = |x - prev| (at most 65535 shown), a step
over t is a jump (count + 1 up to 255, cool = n), anything else counts the cool-down
down by one. Nothing changes while a side of the book is empty.

IND register of lane H (market_regs.v):
    read  ind_value(st): [15:0] step, [19:16] cool, [27:20] count, [31] cooling
    write [15:0] t, [19:16] n           (after reset t = 40, n = 0)
"""
from collections import namedtuple

T_RESET = 40
N_RESET = 0

State = namedtuple("State", "have prev step cool count")
EMPTY = State(False, 0, 0, 0, 0)


def jump_step(st, bid, ask, t, n):
    if bid == 0 or ask == 0:
        return st
    x = bid + ask
    if not st.have:
        return State(True, x, st.step, st.cool, st.count)
    d = abs(x - st.prev)
    if d > t:
        return State(True, x, min(d, 0xFFFF), n, min(st.count + 1, 255))
    return State(True, x, min(d, 0xFFFF), max(st.cool - 1, 0), st.count)


def is_jump(st, bid, ask, t):
    """(Step 28) does this edge record a jump? jump_unit.v's `jumped`: lane H's interrupt
    latch (market_regs.v, irq_model.py) is set on that edge"""
    if bid == 0 or ask == 0 or not st.have:
        return False
    return abs(bid + ask - st.prev) > t


def ind_value(st):
    return (int(st.cool != 0) << 31) | (st.count << 20) | (st.cool << 16) | st.step
