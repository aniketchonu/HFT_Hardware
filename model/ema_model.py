#!/usr/bin/env python3
"""
ema_model.py - the Python reference for rtl/lanes/ema_unit.v (Step 19): lane L's
running average of the middle price.

    avg, valid = ema_step(avg, valid, bid, ask, k)

is what the unit does on one edge where the lane's book took a message of its
stock: with x = (bid + ask) << 8 (2 x the middle price, 8 fraction bits),
    the first time after a clear: avg = x
    after that:                   avg = avg + ((x - avg) >> k)
(Python's >> on a negative number rounds down, like Verilog's >>>). Nothing
changes if a side of the book is empty (bid or ask 0).

IND register of lane L (market_regs.v): ind_value(avg, valid, k)
    [24:0] avg, [28:25] k, [31] valid
"""

FRAC = 8                # fraction bits of avg
K_RESET = 3             # k after reset


def ema_step(avg, valid, bid, ask, k):
    if bid == 0 or ask == 0:
        return avg, valid
    x = (bid + ask) << FRAC
    if not valid:
        return x, True
    return avg + ((x - avg) >> k), True


def ind_value(avg, valid, k):
    return (int(valid) << 31) | ((k & 0xF) << 25) | (avg & 0x1FFFFFF)
