#!/usr/bin/env python3
"""
market_model.py - cycle-exact Python model of rtl/mmio/market_regs.v as the core
sees it through MMIO: the feed unit, the class table, and the three lanes with
their order books (Step 10; three lanes since Step 13).

The ISS (rv32im_iss.py) knows, from its timing model, on which clock edge every
MMIO load and store of the core happens. This model uses those edge numbers to
work out exactly what the hardware registers hold at that moment: how far the feed
has got, what each book looks like, whether "book changed" is set, the time stamps.
So a program that polls the feed or reads the books in the middle of a run gets the
same values from the ISS as from the hardware, cycle for cycle.

Edge numbers ("t") are in cycle-counter units: the counter shows t - base after
edge t (base moves when the program restarts the counter). The ISS gives:
    a store's write edge         t = model_cycles() + STORE_EDGE
    a load's sample edge         t = model_cycles() + LOAD_EDGE  (the load sees the
                                     registers as they are after edge t - 1)
Hardware timing (feed_unit.v, market_lanes.v, order_book.v, market_regs.v); in the
system nothing holds a lane, so the queues never fill and this is exact:
    START (bit0 = 1) written on edge W: all books emptied, queues emptied, feed restarts
    feed message i handed to the dispatcher on edge W + 3 + i; its class is looked up
      then (table as it is after edge W + 2 + i); "ignore" -> counted (IGN), dropped
    otherwise it is applied to its lane's book on edge W + 4 + i (a message on the
      edge that lane's book is cleared is lost)
    the parser takes word i on edge W + 2 + i (that's when a drop is counted)
    the book's `updated` (its own stock) sets that lane's STATUS bit0 and TIN on edge
      W + 5 + i (TIN = counter value just before that edge)
    done on edge W + COUNT + 3 (COUNT 0: on edge W)
    stop (bit0 = 0) on edge W: messages handed to the dispatcher up to edge W - 1
      still reach their books (on edges up to W); the one handed over on edge W is lost
    SIGNAL 1/2 written on edge W: that lane's TOUT = counter value just before edge W
      (ignored while KILL is set, i.e. KILL written on an edge before W)
    CFG of a lane written on edge W: that lane's book emptied (a message applied on W is lost)
    lane L's EMA (Step 19, ema_model.py): updated on the same edge as STATUS bit0 / TIN
      (W + 5 + i), from the book as it is after W + 4 + i, with k as it is after edge
      W + 4 + i; emptied together with the book (the empty wins over an update on that
      edge). IND written on edge W: k from edge W on (an update on W still uses the old k)
    lane M's history + slope (Step 20, mom_model.py): a new price goes in on the same
      edge as STATUS bit0 / TIN; the unit is then stepped edge by edge (mom_model.Mom),
      emptied together with the book
    lane H's jump detector (Step 21, jump_model.py): updated like lane L's EMA (same edge
      as STATUS bit0 / TIN, T and N as they are before that edge, IND write = new T, N);
      a SIGNAL write to lane H on edge W is ignored while the cool-down after edge W - 1
      isn't 0 (like KILL)
    risk checks (Step 22, risk_model.py): a SIGNAL write on edge W is checked against the
      book, KILL and lane H's cool-down as they are after edge W - 1 and the lane's limits
      and tokens before edge W; only an accepted decision is stored and stamps TOUT.
      START on edge W resets positions, rejects and tokens on W
    lane H's interrupt latch (Step 28, irq_model.py): set on the edge the jump detector
      records a jump (the same edge as its new state); IRQ written on edge W: enable /
      clear from W on (a jump on W still wins); not touched by START or CFG; a jump on
      the edge lane H's book is cleared is lost (like the detector's update); IRQ_T =
      lane H's TIN of that book change, from the same edge
Lane i's TIN / TOUT use core i's cycle counter (bases[i]) and are also core i's
counter TIN / TOUT registers (0xF000_0048 / 4C).
Three cores (Step 15): core L may use the feed, the class table, lane L, and lane M / H
while that lane's core has finished (owner_done(lane, edge)); core M / H only their
own lane and the feed STATUS register. Anything else: reads 0, writes ignored.
Calls must come in edge order (model/multi_iss.py takes care of that).
Not modelled (programs don't do it): changing COUNT while the feed runs.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hw_defs as H                                        # noqa: E402
from book_model import Book                                # noqa: E402
from feed_model import FEED_DEPTH, parse                   # noqa: E402
from ema_model import K_RESET, ema_step, ind_value       # noqa: E402
import mom_model                                          # noqa: E402
from irq_model import IrqLatch                            # noqa: E402
import jump_model                                         # noqa: E402
from risk_model import Risk                               # noqa: E402

STORE_EDGE = 4          # same as the cycle counter's CYCLE_CLEAR_OFFSET (rv32im_iss.py)
LOAD_EDGE = 3           # = CYCLE_READ_OFFSET + 1
HANDOVER = 3            # START edge -> feed message 0 handed to the dispatcher (feed_unit.v)
APPLY = HANDOVER + 1    # ... and applied to its lane's book (one edge in the lane's queue)

FEED = H.ADDR_FEED_CTRL
CLS = H.ADDR_CLASSIFIER
LANES = (H.ADDR_LANE_L, H.ADDR_LANE_M, H.ADDR_LANE_H)
IGNORE = H.CLASS_IGNORE
ALL_IGNORE = 0xFFFFFFFF


def owns(addr):
    return (addr & ~0xF) in (FEED, CLS) or (addr & ~0xFF) in LANES


def lane_of(addr):
    return LANES.index(addr & ~0xFF)


class Market:
    def __init__(self, feed_words=(), depths=(H.LANE_L_DEPTH, H.LANE_M_DEPTH, H.LANE_H_DEPTH)):
        zero = (lambda e: 0)
        self.bases = [zero, zero, zero]        # counter_base(edge) of core L / M / H (their restarts)
        self.owner_done = (lambda lane, e: False)   # has lane's core finished, as seen on edge e
        self.kill_at = None                    # edge KILL was set on (mailbox)
        w = list(feed_words)[:FEED_DEPTH]
        self.words = w + [0] * (FEED_DEPTH - len(w))
        self.msgs = [parse(x) for x in self.words]
        self.count = 0              # COUNT register (cut to 1024)
        self.table_writes = [(-1, ALL_IGNORE, ALL_IGNORE)]     # (edge, CLS_LO, CLS_HI) after that edge
        self.syms = [0, 0, 0]
        self.level_sel = [(0, 0)] * 3
        self.signal = [0, 0, 0]
        self.tout = [0, 0, 0]
        self.books = [Book(depth=d, sym=0) for d in depths]   # 16 / 8 / 4 since Step 18
        self.applied_to = None      # last edge whose book updates have been applied
        self.started = None         # START edge W of the current run (None: never started)
        self.run_count = 0          # COUNT at that START
        self.stop_edge = None       # edge of a stop during this run
        self.done_flag = False
        self.lost_at = [None] * 3   # edge on which a lane's book was cleared (its update there is lost)
        self.changed_set = [[], [], []]   # edges where STATUS bit0 gets set
        self.changed_clear = [-1, -1, -1]
        self.tin_events = [[], [], []]    # (edge TIN is written, value)
        self.ema_events = [(-1, 0, False)]   # lane L's EMA: (edge, avg, valid) from that edge on
        self.ema_k = [(-1, K_RESET)]         # (edge, k) from that edge on
        self.mom = mom_model.Mom()           # lane M's unit, stepped up to edge mom_at
        self.mom_at = -1
        self.mom_samples = {}                # edge -> (bid, ask) of a new price on that edge
        self.mom_clears = set()              # edges lane M's book (and the unit) is emptied on
        self.jump_events = [(-1, jump_model.EMPTY)]   # lane H's detector: (edge, state) from that edge on
        self.jump_cfg = [(-1, jump_model.T_RESET, jump_model.N_RESET)]   # (edge, T, N) from that edge on
        self.risk = [Risk(False), Risk(False), Risk(True)]                 # lane H has all five rules
        self.irq = IrqLatch()                # lane H's interrupt latch (Step 28)
        self.irq_t = [(-1, 0)]               # (edge, IRQ_T) from that edge on

    # ---- helpers ----
    def k_at(self, e):
        """lane L's EMA k as it is after edge e"""
        return [k for edge, k in self.ema_k if edge <= e][-1]

    def ind_at(self, s):
        """lane L's IND as a load sampling at edge s sees it"""
        _, avg, valid = [ev for ev in self.ema_events if ev[0] <= s - 1][-1]
        return ind_value(avg, valid, self.k_at(s - 1))

    def jump_cfg_at(self, e):
        """(edge, T, N) of lane H's detector as they are after edge e"""
        return [c for c in self.jump_cfg if c[0] <= e][-1]

    def jump_at(self, e):
        """lane H's detector state as it is after edge e"""
        return [st for edge, st in self.jump_events if edge <= e][-1]

    def mom_to(self, e):
        """step lane M's unit through every edge up to e (skipping quiet stretches)"""
        while self.mom_at < e:
            if not self.mom.busy:
                nxt = [x for x in list(self.mom_samples) + list(self.mom_clears) if self.mom_at < x <= e]
                if not nxt:
                    self.mom_at = e
                    break
                self.mom_at = min(nxt) - 1
            self.mom_at += 1
            x = self.mom_samples.get(self.mom_at)
            self.mom.edge(self.mom_at in self.mom_clears, x is not None, *(x or (0, 0)))

    def table_at(self, e):
        """(CLS_LO, CLS_HI) as they are after edge e"""
        lo, hi = ALL_IGNORE, ALL_IGNORE
        for edge, a, b in self.table_writes:
            if edge <= e:
                lo, hi = a, b
        return lo, hi

    def class_at(self, sym, e):
        """class of sym for a message handed to the dispatcher on edge e + 1"""
        word = self.table_at(e)[sym >> 4]
        return (word >> (2 * (sym & 15))) & 3

    def _last_take(self):
        """last edge on which the dispatcher keeps a message of this run"""
        if self.started is None:
            return -1
        end = self.started + HANDOVER + self.run_count - 1
        if self.stop_edge is not None:
            end = min(end, self.stop_edge - 1)
        return end

    def _advance(self, upto):
        """apply every book update on an edge <= upto"""
        if self.started is None:
            return
        first = self.started + APPLY
        lo = first if self.applied_to is None else max(first, self.applied_to + 1)
        hi = min(upto, self._last_take() + 1)
        for e in range(lo, hi + 1):
            i = e - first
            kind, m = self.msgs[i]
            if kind != "ok":
                continue
            lane = self.class_at(m.symbol, e - 2)
            if lane == IGNORE or self.lost_at[lane] == e:
                continue
            if self.books[lane].apply(m.mtype, m.side, m.symbol, m.price, m.qty):
                self.changed_set[lane].append(e + 1)
                self.tin_events[lane].append((e + 1, e - self.bases[lane](e)))   # counter just before edge e + 1
                if lane == 0:
                    bp, _, ap, _ = self.books[0].best()
                    _, avg, valid = self.ema_events[-1]
                    avg, valid = ema_step(avg, valid, bp, ap, self.k_at(e))
                    self.ema_events.append((e + 1, avg, valid))
                if lane == 1:
                    bp, _, ap, _ = self.books[1].best()
                    self.mom_samples[e + 1] = (bp, ap)
                if lane == 2:
                    bp, _, ap, _ = self.books[2].best()
                    _, t, n = self.jump_cfg_at(e)
                    if jump_model.is_jump(self.jump_events[-1][1], bp, ap, t):
                        self.irq.set_on(e + 1)                   # the interrupt latch, same edge
                        self.irq_t.append((e + 1, e - self.bases[2](e)))   # = lane H's TIN
                    st = jump_model.jump_step(self.jump_events[-1][1], bp, ap, t, n)
                    self.jump_events.append((e + 1, st))
        if self.applied_to is None or upto > self.applied_to:
            self.applied_to = upto

    def _clear_book(self, lane, t):
        """lane's book emptied on edge t: earlier updates stay in history, the one on t is lost"""
        self.books[lane].clear()
        self.books[lane].sym = self.syms[lane]
        self.lost_at[lane] = t
        self.changed_set[lane] = []
        self.changed_clear[lane] = t
        if lane == 0:                       # the EMA is emptied too; an update on t is lost
            self.ema_events = [ev for ev in self.ema_events if ev[0] < t] + [(t, 0, False)]
        if lane == 1:                       # lane M's history too (the clear wins on t)
            self.mom_clears.add(t)
        if lane == 2:                       # lane H's detector too (T and N stay)
            self.jump_events = [ev for ev in self.jump_events if ev[0] < t] + [(t, jump_model.EMPTY)]
            self.irq.sets = [e for e in self.irq.sets if e < t]   # a jump on t is lost too
            self.irq_t = [ev for ev in self.irq_t if ev[0] < t]

    def _changed_at(self, lane, s):
        """STATUS bit0 of a lane as a load sampling at edge s sees it"""
        sets = [e for e in self.changed_set[lane] if e <= s - 1]
        return bool(sets) and max(sets) > self.changed_clear[lane]

    def _ignored(self, s):
        """IGN as a load sampling at edge s sees it"""
        if self.started is None:
            return 0
        n = 0
        last = min(s - 1, self._last_take())
        for e in range(self.started + HANDOVER, last + 1):
            kind, m = self.msgs[e - self.started - HANDOVER]
            if kind == "ok" and self.class_at(m.symbol, e - 1) == IGNORE:
                n += 1
        return min(n, 0xFFFF)

    # ---- bus ----
    def allowed(self, addr, e, core, store):
        """may this core use this address on edge e (Step 15 rules)"""
        if (addr & ~0xF) == FEED:
            return core == 0 or (not store and (addr & 0xF) == H.FEED_STATUS_OFF)
        if (addr & ~0xF) == CLS:
            return core == 0
        lane = lane_of(addr)
        if core == lane:
            return True
        return core == 0 and self.owner_done(lane, e)

    def write(self, addr, value, t, core=0):
        """store of value to addr on edge t by core (0 L, 1 M, 2 H)"""
        if not self.allowed(addr, t, core, True):
            return
        self._advance(t - 1)
        if (addr & ~0xF) == FEED:
            off = addr & 0xF
            if off == H.FEED_COUNT_OFF:
                self.count = min(value, FEED_DEPTH)
            elif off == H.FEED_START_OFF:
                if value & 1:
                    self._restart_books(t)                        # every book cleared on t: updates on t lost
                    for r in self.risk:                           # positions, rejects, tokens back to start
                        r.cycle(t, clear=True)
                    self.started, self.run_count, self.stop_edge = t, self.count, None
                    self.done_flag = (self.count == 0)
                    self.applied_to = t
                elif self.started is not None and not self._done_by(t):
                    self.stop_edge = t                            # takes up to t - 1 still arrive
            return None
        if (addr & ~0xF) == CLS:
            off = addr & 0xF
            if off in (H.CLS_LO_OFF, H.CLS_HI_OFF):
                lo, hi = self.table_at(t)
                if off == H.CLS_LO_OFF:
                    lo = value
                else:
                    hi = value
                self.table_writes.append((t, lo, hi))
            return None
        lane = lane_of(addr)
        off = addr & 0xFF
        if off == H.LANE_CFG_OFF:
            self.lost_at[lane] = t
            self._advance(t)                                      # other lanes' updates on t happen
            self.syms[lane] = value & 0x1F
            self._clear_book(lane, t)
        elif off == H.LANE_LEVEL_OFF:
            self.level_sel[lane] = ((value >> 8) & 1, value & 0x1F)
        elif off == H.LANE_IND_OFF and lane == 0:
            self.ema_k.append((t, value & 0xF))
        elif off == H.LANE_IND_OFF and lane == 2:
            self.jump_cfg.append((t, value & 0xFFFF, (value >> 16) & 0xF))
        elif off == H.LANE_SIGNAL_OFF:
            bp, _, ap, _ = self.books[lane].best()                # the book after edge t - 1
            kill = self.kill_at is not None and self.kill_at <= t - 1
            cooling = lane == 2 and self.jump_at(t - 1).cool != 0
            _, accept, _ = self.risk[lane].cycle(t, sig_wr=True, word=value & 0xFFFFFFFF, bid=bp, ask=ap,
                                                 kill=kill, cooling=cooling)
            if accept:
                self.signal[lane] = value & 0xFFFFFFFF
                self.tout[lane] = ((t - 1) - self.bases[lane](t - 1)) & 0xFFFFFFFF
        elif off == H.LANE_RISK_OFF:
            self.risk[lane].cycle(t, risk_wr=True, cfg=value & 0xFFFFFFFF)
        elif off == H.LANE_RATE_OFF:
            self.risk[lane].cycle(t, rate_wr=True, cfg=value & 0xFFFFFFFF)
        elif off == H.LANE_IRQ_OFF and lane == 2:
            self.irq.write(value & 0xFFFFFFFF, t)

    def _restart_books(self, t):
        for lane in range(3):
            self._clear_book(lane, t)

    def _done_by(self, s_minus_1):
        """is the run done in the registers after edge s_minus_1"""
        if self.started is None:
            return self.done_flag
        if self.stop_edge is not None and self.stop_edge <= s_minus_1:
            return False
        if self.run_count == 0:
            return self.started <= s_minus_1
        return self.started + self.run_count + 3 <= s_minus_1

    def read(self, addr, s, core=0, strobe=True):
        """load from addr by core, sampling at edge s; returns the 32-bit value"""
        if not self.allowed(addr, s, core, False):
            return 0
        self._advance(s - 1)
        if (addr & ~0xF) == FEED:
            off = addr & 0xF
            if off == H.FEED_COUNT_OFF:
                return self.count
            if off == H.FEED_STATUS_OFF:
                return self._feed_status(s)
            return 0
        if (addr & ~0xF) == CLS:
            off = addr & 0xF
            if off == H.CLS_LO_OFF:
                return self.table_at(s - 1)[0]
            if off == H.CLS_HI_OFF:
                return self.table_at(s - 1)[1]
            if off == H.CLS_IGN_OFF:
                return self._ignored(s)
            return 0
        lane = lane_of(addr)
        off = addr & 0xFF
        b = self.books[lane]
        if off == H.LANE_STATUS_OFF:
            v = (int(self._changed_at(lane, s)) | (len(b.bids) << 8) | (len(b.asks) << 16))
            if strobe:
                # the read clears bit0 on edge s, unless a new change lands on that same edge
                if s not in self.changed_set[lane]:
                    self.changed_clear[lane] = max(self.changed_clear[lane], s)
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
            side, idx = self.level_sel[lane]
            lv = b.asks if side else b.bids
            p, q = lv[idx] if idx < len(lv) else (0, 0)
            return (q << 16) | p
        if off == H.LANE_CNT_OFF:
            return (b.missing << 16) | b.overflow
        if off == H.LANE_CFG_OFF:
            return self.syms[lane]
        if off == H.LANE_IND_OFF:
            if lane == 0:
                return self.ind_at(s)
            if lane == 1:
                self.mom_to(s - 1)
                m = self.mom
                return mom_model.ind_value(m.slope, m.count, m.busy, m.valid)
            return jump_model.ind_value(self.jump_at(s - 1))
        if off == H.LANE_TIN_OFF:
            return self.t_in(lane, s)
        if off == H.LANE_TOUT_OFF:
            return self.tout[lane]
        if off == H.LANE_SIGNAL_OFF:
            return self.signal[lane]
        r = self.risk[lane]
        if off == H.LANE_RISK_OFF:
            return r.risk
        if off == H.LANE_RATE_OFF:
            return r.rate
        if off == H.LANE_POS_OFF:
            return r.pos_reg()
        if off == H.LANE_REJ_OFF:
            return r.reason
        if off == H.LANE_IRQ_OFF and lane == 2:
            return self.irq.read(s)
        if off == H.LANE_IRQT_OFF and lane == 2:
            return [v for e, v in self.irq_t if e <= s - 1][-1] & 0xFFFFFFFF
        return 0

    def irq_line(self, e):
        """(Step 28) lane H's interrupt line just after edge e (core H's 3-stage core)"""
        self._advance(e)
        return self.irq.line(e)

    def t_in(self, lane, s):
        """lane's TIN (= its core's counter TIN) as a load sampling at edge s sees it"""
        self._advance(s - 1)
        vals = [v for e, v in self.tin_events[lane] if e <= s - 1]
        return (vals[-1] if vals else 0) & 0xFFFFFFFF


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
            k = self.msgs[i][0]
            bad += k == "bad_chk"
            rsvd += k == "rsvd"
        return (min(bad, 0xFFFF) << 16) | (min(rsvd, 0xFF) << 8) | (int(done) << 1) | int(running)
