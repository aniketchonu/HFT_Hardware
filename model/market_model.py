#!/usr/bin/env python3
"""
market_model.py - cycle-exact Python model of rtl/mmio/market_regs.v (Step 10):
the feed unit + order book as the core sees them through MMIO.

The ISS (rv32im_iss.py) knows, from its timing model, on which clock edge every
MMIO load and store of the core happens. This model uses those edge numbers to
work out exactly what the hardware registers hold at that moment: how far the feed
has got, what the book looks like, whether "book changed" is set, the time stamps.
So a program that polls the feed or reads the book in the middle of a run gets the
same values from the ISS as from the hardware, cycle for cycle.

Edge numbers ("t") are in cycle-counter units: the counter shows t - base after
edge t (base moves when the program restarts the counter). The ISS gives:
    a store's write edge         t = model_cycles() + STORE_EDGE
    a load's sample edge         t = model_cycles() + LOAD_EDGE  (the load sees the
                                     registers as they are after edge t - 1)
Hardware timing (feed_unit.v, order_book.v, market_regs.v):
    START (bit0 = 1) written on edge W: book emptied, feed restarts
    feed message i handed to the book on edge W + 3 + i (the book is always ready)
      and applied on that edge (a message on the edge of a book clear is lost)
    the parser takes word i on edge W + 2 + i (that's when a drop is counted)
    `updated` (our stock) is high in the cycle after; it sets STATUS bit0 and TIN
      on edge W + 4 + i (TIN = counter value just before that edge)
    done on edge W + COUNT + 3 (COUNT 0: on edge W)
    stop (bit0 = 0) on edge W: hand-overs up to and including edge W still happen
    SIGNAL 1/2 written on edge W: TOUT = counter value just before edge W
Not modelled (programs don't do it): changing COUNT while the feed runs.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hw_defs as H                                        # noqa: E402
from book_model import Book                                # noqa: E402
from feed_model import FEED_DEPTH, parse                   # noqa: E402

STORE_EDGE = 4          # same as the cycle counter's CYCLE_CLEAR_OFFSET (rv32im_iss.py)
LOAD_EDGE = 3           # = CYCLE_READ_OFFSET + 1
HANDOVER = 3            # START edge -> hand-over of feed message 0 (feed_unit.v)

FEED = H.ADDR_FEED_CTRL
LANE = H.ADDR_LANE_L


def owns(addr):
    return (addr & ~0xF) == FEED or (addr & ~0xFF) == LANE


class Market:
    def __init__(self, feed_words=(), depth=8):
        self.words = list(feed_words)[:FEED_DEPTH] + [0] * (FEED_DEPTH - len(list(feed_words)[:FEED_DEPTH]))
        self.depth = depth
        self.count = 0              # COUNT register (cut to 1024)
        self.sym = 0
        self.level_sel = (0, 0)     # (side, level) for LEVEL reads
        self.signal = 0
        self.book = Book(depth=depth, sym=0)
        self.applied_to = None      # last edge whose hand-overs are in the book
        self.started = None         # START edge W of the current run (None: never started)
        self.run_count = 0          # COUNT at that START
        self.stop_edge = None       # edge of a stop during this run
        self.done_flag = False      # sticky done from an earlier finished run
        self.changed_set = []       # edges where STATUS bit0 gets set (W + 4 + i)
        self.changed_clear = -1     # last edge STATUS bit0 was cleared
        self.tin_events = []        # (edge TIN is written, value)

    # ---- helpers ----
    def _last_handover(self):
        """last edge a message can be handed over in this run"""
        if self.started is None:
            return -1
        end = self.started + HANDOVER + self.run_count - 1
        if self.stop_edge is not None:
            end = min(end, self.stop_edge)
        return end

    def _advance(self, upto, counter_base):
        """apply every hand-over with edge <= upto to the book"""
        if self.started is None:
            return
        lo = self.applied_to + 1 if self.applied_to is not None else self.started + HANDOVER
        hi = min(upto, self._last_handover())
        for e in range(max(lo, self.started + HANDOVER), hi + 1):
            i = e - (self.started + HANDOVER)
            kind, m = parse(self.words[i])
            if kind != "ok":
                continue
            if self.book.apply(m.mtype, m.side, m.symbol, m.price, m.qty):
                self.changed_set.append(e + 1)
                self.tin_events.append((e + 1, e - counter_base(e)))   # counter just before edge e + 1
        if upto > (self.applied_to if self.applied_to is not None else -1):
            self.applied_to = upto

    def _clear_book(self, t):
        """book clear on edge t: hand-overs before t stay in history, the one on t is lost"""
        self.book.clear()
        self.book.sym = self.sym
        self.applied_to = t
        self.changed_set = []
        self.changed_clear = t

    def _changed_at(self, s):
        """STATUS bit0 as a load sampling at edge s sees it (registers after edge s - 1)"""
        sets = [e for e in self.changed_set if e <= s - 1]
        return bool(sets) and max(sets) > self.changed_clear

    # ---- bus ----
    def write(self, addr, value, t, counter_base):
        """store of value to addr on edge t. counter_base(e) = counter base in force at edge e"""
        self._advance(t - 1, counter_base)
        off = addr & 0xFF
        if (addr & ~0xF) == FEED:
            off &= 0xF
            if off == H.FEED_COUNT_OFF:
                self.count = min(value, FEED_DEPTH)
            elif off == H.FEED_START_OFF:
                if value & 1:
                    self._clear_book(t)
                    self.started, self.run_count, self.stop_edge = t, self.count, None
                    self.done_flag = (self.count == 0)
                    self.applied_to = t
                elif self.started is not None:
                    self._advance(t, counter_base)                # the hand-over on the stop edge happens
                    if not self._done_by(t):
                        self.stop_edge = t
            return None
        if off == H.LANE_CFG_OFF:
            self.sym = value & 0x1F
            self._clear_book(t)
        elif off == H.LANE_LEVEL_OFF:
            self.level_sel = ((value >> 8) & 1, value & 0x1F)
        elif off == H.LANE_SIGNAL_OFF and value in (1, 2):
            self.signal = value
            return "stamp_out"                                    # the ISS sets TOUT
        return None

    def _done_by(self, s_minus_1):
        """is the run done in the registers after edge s_minus_1"""
        if self.started is None:
            return self.done_flag
        if self.stop_edge is not None and self.stop_edge <= s_minus_1:
            return False
        if self.run_count == 0:
            return self.started <= s_minus_1
        return self.started + self.run_count + 3 <= s_minus_1

    def read(self, addr, s, counter_base, strobe=True):
        """load from addr sampling at edge s; returns the 32-bit value"""
        self._advance(s - 1, counter_base)
        off = addr & 0xFF
        if (addr & ~0xF) == FEED:
            off &= 0xF
            if off == H.FEED_COUNT_OFF:
                return self.count
            if off == H.FEED_STATUS_OFF:
                return self._feed_status(s)
            return 0
        b = self.book
        if off == H.LANE_STATUS_OFF:
            v = (int(self._changed_at(s)) | (len(b.bids) << 8) | (len(b.asks) << 16))
            if strobe:
                # the read clears bit0 on edge s, unless a new change lands on that same edge
                if s not in self.changed_set:
                    self.changed_clear = max(self.changed_clear, s)
            return v
        bp, bq, ap, aq = b.best()
        if off == H.LANE_BID_OFF:
            return bp
        if off == H.LANE_ASK_OFF:
            return ap
        if off == H.LANE_DEPTH_OFF:
            return (aq << 16) | bq
        if off == H.LANE_LAST_OFF:
            return b.last_trade
        if off == H.LANE_LEVEL_OFF:
            side, idx = self.level_sel
            lv = b.asks if side else b.bids
            p, q = lv[idx] if idx < len(lv) else (0, 0)
            return (q << 16) | p
        if off == H.LANE_CNT_OFF:
            return (b.missing << 16) | b.overflow
        if off == H.LANE_CFG_OFF:
            return self.sym
        if off == H.LANE_SIGNAL_OFF:
            return self.signal
        return 0

    def t_in(self, s, counter_base):
        """TIN as a load sampling at edge s sees it"""
        self._advance(s - 1, counter_base)
        vals = [v for e, v in self.tin_events if e <= s - 1]
        return vals[-1] if vals else 0

    def _feed_status(self, s):
        if self.started is None:
            return 0
        done = self._done_by(s - 1)
        stopped = self.stop_edge is not None and self.stop_edge <= s - 1
        running = not done and not stopped
        # drops counted when the parser takes word i on edge W + 2 + i
        last_word = s - 1 - (self.started + 2)
        if self.stop_edge is not None:
            last_word = min(last_word, self.stop_edge - 1 - (self.started + 2))
        n = min(last_word + 1, self.run_count)
        bad = rsvd = 0
        for i in range(max(0, n)):
            k = parse(self.words[i])[0]
            bad += k == "bad_chk"
            rsvd += k == "rsvd"
        return (min(bad, 0xFFFF) << 16) | (min(rsvd, 0xFF) << 8) | (int(done) << 1) | int(running)
