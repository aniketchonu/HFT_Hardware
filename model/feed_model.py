#!/usr/bin/env python3
"""
feed_model.py - the Python reference for the feed unit (Step 8):
rtl/feed/feed_bram.v + rtl/feed/msg_parser.v + rtl/feed/feed_unit.v.

It says exactly what the hardware must hand to the order book, in order:

    parse(word)              -> ("ok", Msg) | ("bad_chk", None) | ("rsvd", None)
    run_feed(words, count)   -> FeedResult(out=[(feed index, Msg)], bad_chk, bad_type, ...)

The rules (same as the hardware):
  - the checksum is checked first: a wrong checksum is dropped and counted as
    "bad checksum", whatever its type field says
  - a correct checksum with type 11 (reserved) is dropped and counted as
    "reserved type"
  - everything else goes to the order book, in feed order
  - COUNT larger than the feed memory (1024) is cut to 1024
  - the counters stop at their largest value (bad checksums 16 bits, reserved 8 bits)

Timing (checked to the cycle by tb/feed/tb_feed_unit.v when the order book is
always ready): message i of the feed comes out of the parser FIRST_OUT_LATENCY
cycles after the START write, plus i. Dropped messages leave a 1-cycle gap.
The run is done (STATUS bit1) DONE_LATENCY cycles after the START write plus COUNT
(COUNT 0: done on the START edge itself).
"""
import sys
from dataclasses import dataclass, field
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from msg import RSVD, unpack  # noqa: E402

FEED_DEPTH = 1024
BAD_CHK_MAX = 0xFFFF
BAD_TYPE_MAX = 0xFF

# cycles from the clock edge that takes the START write to the edge where
# feed message i is handed to the order book (always ready): FIRST_OUT_LATENCY + i
#   edge 0: START written -> running
#   edge 1: feed memory reads message 0
#   edge 2: parser registers message 0 -> out_valid, taken on edge 3
FIRST_OUT_LATENCY = 3
# STATUS shows done (and not running) after the edge START + COUNT + DONE_LATENCY
DONE_LATENCY = 3


def parse(word):
    """one 64-bit word -> (kind, Msg or None); kind is 'ok', 'bad_chk' or 'rsvd'"""
    m, ok = unpack(word)
    if not ok:
        return "bad_chk", None
    if m.mtype == RSVD:
        return "rsvd", None
    return "ok", m


@dataclass
class FeedResult:
    out: list = field(default_factory=list)     # (feed index, Msg) in the order the book gets them
    bad_chk: int = 0
    bad_type: int = 0
    count: int = 0                              # messages actually read (COUNT after the cut)

    def status_counts(self):
        """STATUS bits [31:16] and [15:8] at the end of the run"""
        return (min(self.bad_chk, BAD_CHK_MAX) << 16) | (min(self.bad_type, BAD_TYPE_MAX) << 8)


def run_feed(words, count):
    n = min(count, FEED_DEPTH)
    words = list(words) + [0] * (n - len(words))
    r = FeedResult(count=n)
    for i in range(n):
        kind, m = parse(words[i])
        if kind == "ok":
            r.out.append((i, m))
        elif kind == "bad_chk":
            r.bad_chk += 1
        else:
            r.bad_type += 1
    return r


def fields_line(m):
    """the line format used in the expected-output files: type side sym oid price qty (hex)"""
    return f"{m.mtype:x} {m.side:x} {m.symbol:02x} {m.order_id:04x} {m.price:04x} {m.qty:04x}"
