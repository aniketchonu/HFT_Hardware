#!/usr/bin/env python3
"""
mailbox_model.py - the Python reference for rtl/mmio/mailbox3.v (Step 15): messages
between the three cores, and the KILL switch.

One 32-bit slot per (sender, receiver) pair. On each core's bus (0xF000_0050):
    +4k  write: send to core k          read: the last message core k sent to me
    +C   read: bit k = new message from core k (reading +4k clears it), bit3 = KILL
         write: bit0 = 1 sets KILL (until reset)
Edge rules (like every register): a read sampling at edge s sees the registers after
edge s - 1, and its "clear" happens on edge s; a send on the same edge wins (the bit
stays set). The calls must come in edge order, with the reads of an edge before its
writes (model/multi_iss.py does that).
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hw_defs as H                                        # noqa: E402


def owns(addr):
    return (addr & ~0xF) == H.ADDR_MAILBOX


class Mailbox:
    def __init__(self):
        self.msg = [[0] * 3 for _ in range(3)]      # msg[from][to]
        self.fresh = [[False] * 3 for _ in range(3)]
        self.kill_at = None                          # edge KILL was set on

    def kill_seen(self, s):
        return self.kill_at is not None and self.kill_at <= s - 1

    def read(self, core, addr, s, strobe=True):
        off = addr & 0xF
        if off == H.MB_STATUS_OFF:
            bits = sum(1 << k for k in range(3) if self.fresh[k][core])
            return bits | (8 if self.kill_seen(s) else 0)
        k = off // 4
        if k == core:
            return 0
        if strobe:
            self.fresh[k][core] = False
        return self.msg[k][core]

    def write(self, core, addr, value, t):
        off = addr & 0xF
        if off == H.MB_STATUS_OFF:
            if value & 1 and self.kill_at is None:
                self.kill_at = t
            return
        k = off // 4
        if k == core:
            return
        self.msg[core][k] = value & 0xFFFFFFFF
        self.fresh[core][k] = True
