#!/usr/bin/env python3
"""
lanes_model.py - the Python reference for the three-lane market hardware (Step 12):
rtl/feed/market_lanes.v = feed_unit + classifier + dispatcher + 3 queues + 3 order books.

It runs the hardware clock edge by clock edge, so it says not only WHAT each
lane's book receives but on WHICH edge, also when lanes are held and queues fill.

    sim = Lanes(words, table=(lo, hi), syms=(sL, sM, sH), depths=DEPTHS)
    sim.start(count)                       # START written on edge 0
    while not sim.done():
        sim.step(hold=(0, 0, 0))           # one clock edge
    sim.applied     -> [(edge, lane, Msg)] every message a book took, in order
    sim.books[lane] -> book_model.Book

Hardware rules modelled (see the Verilog files for the same text):
  feed_unit   the feed memory is read when the feed runs, there are messages left,
              and the memory's output register is free or being emptied; the parser
              takes a word when its output is free or being emptied; bad checksums
              and the reserved type are dropped and counted there
  classifier  32 x 2 bits: 0 L, 1 M, 2 H, 3 ignore (all 3 after reset)
  dispatcher  the parser's message goes into its lane's queue when that queue has
              room (or is giving up its oldest message on the same edge); ignore ->
              dropped and counted at once; a full queue makes everything wait
  queue       8 messages, first in first out
  lane        takes its queue's oldest message on every edge unless held; its book
              applies it on that edge (book_model.Book, 1 message per edge)
  done        feed unit done (all words read and passed on) and every queue empty
With no holds: message i reaches its book on edge 4 + i (edge 0 = START).
"""
import sys
from collections import deque
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from book_model import Book                                # noqa: E402
from feed_model import FEED_DEPTH, parse                   # noqa: E402
import hw_defs                                             # noqa: E402

L, M, H, IGNORE = 0, 1, 2, 3
LANE_NAMES = "LMH"
QDEPTH = 8
DEPTHS = (hw_defs.LANE_L_DEPTH, hw_defs.LANE_M_DEPTH, hw_defs.LANE_H_DEPTH)   # 16 / 8 / 4 since Step 18
CNT_MAX = 0xFFFF


def class_of(table, sym):
    """table = (CLS_LO, CLS_HI) register values -> class of sym"""
    word = table[sym >> 4]
    return (word >> (2 * (sym & 15))) & 3


def make_table(classes):
    """{sym: class} (others ignore) -> (CLS_LO, CLS_HI)"""
    bits = 0
    for s in range(32):
        bits |= (classes.get(s, IGNORE) & 3) << (2 * s)
    return bits & 0xFFFFFFFF, bits >> 32


class Lanes:
    def __init__(self, words, table, syms, depths=DEPTHS, qdepth=QDEPTH):
        w = list(words)[:FEED_DEPTH]
        self.words = w + [0] * (FEED_DEPTH - len(w))
        self.table = table
        self.qdepth = qdepth
        self.books = [Book(depth=d, sym=s) for d, s in zip(depths, syms)]
        self.queues = [deque() for _ in range(3)]
        self.edge = 0
        self.running = False
        self.feed_done = False
        self.count = 0
        self.idx = 0
        self.a_valid, self.a_word = False, 0          # feed memory output register
        self.p_valid, self.p_msg = False, None        # parser output register
        self.bad_chk = self.bad_type = 0
        self.ign = 0
        self.lane_cnt = [0, 0, 0]
        self.applied = []                             # (edge, lane, Msg)
        self.waits = 0                                # edges a message waited in front of a full queue

    def start(self, count):
        """START written on edge 0 (books are cleared by whoever drives clear)"""
        self.count = min(count, FEED_DEPTH)
        self.idx = 0
        self.a_valid = self.p_valid = False
        self.queues = [deque() for _ in range(3)]
        self.running = self.count != 0
        self.feed_done = self.count == 0
        self.bad_chk = self.bad_type = self.ign = 0
        self.lane_cnt = [0, 0, 0]
        self.edge = 0

    def done(self):
        return self.feed_done and not any(self.queues)

    def step(self, hold=(0, 0, 0)):
        """one clock edge; hold[lane] = 1 keeps that lane from taking a message"""
        self.edge += 1
        # ---- what the wires say before the edge ----
        pop = [bool(self.queues[l]) and not hold[l] for l in range(3)]
        lane_ready = [len(self.queues[l]) < self.qdepth or pop[l] for l in range(3)]
        cls = class_of(self.table, self.p_msg.symbol) if self.p_valid else IGNORE
        disp_ready = True if cls == IGNORE else lane_ready[cls]
        hand = self.p_valid and disp_ready
        if self.p_valid and not disp_ready:
            self.waits += 1
        p_in_ready = (not self.p_valid) or disp_ready
        take = self.a_valid and p_in_ready
        issue = self.running and self.idx < self.count and ((not self.a_valid) or p_in_ready)
        all_out = self.idx == self.count and not self.a_valid and not self.p_valid

        # ---- the edge ----
        for l in range(3):
            if pop[l]:
                m = self.queues[l].popleft()
                self.books[l].apply(m.mtype, m.side, m.symbol, m.price, m.qty)
                self.applied.append((self.edge, l, m))
        if hand:
            if cls == IGNORE:
                self.ign = min(CNT_MAX, self.ign + 1)
            else:
                self.queues[cls].append(self.p_msg)
                self.lane_cnt[cls] = min(CNT_MAX, self.lane_cnt[cls] + 1)
        if p_in_ready:
            self.p_valid = False
            if take:
                kind, m = parse(self.a_word)
                if kind == "ok":
                    self.p_valid, self.p_msg = True, m
                elif kind == "bad_chk":
                    self.bad_chk = min(CNT_MAX, self.bad_chk + 1)
                else:
                    self.bad_type = min(0xFF, self.bad_type + 1)
        if issue:
            self.a_word = self.words[self.idx]
            self.idx += 1
            self.a_valid = True
        elif take:
            self.a_valid = False
        if self.running and all_out:
            self.running = False
            self.feed_done = True


def run(words, table, syms, count, holds=None, depths=DEPTHS, max_edges=100000):
    """a whole run; holds(edge) -> (hL, hM, hH) for the cycle before that edge.
    Returns the Lanes object; sim.edge is the edge after which done shows."""
    sim = Lanes(words, table, syms, depths)
    sim.start(count)
    while not sim.done():
        if sim.edge >= max_edges:
            raise RuntimeError("lanes model: run did not finish")
        sim.step(holds(sim.edge + 1) if holds else (0, 0, 0))
    return sim
