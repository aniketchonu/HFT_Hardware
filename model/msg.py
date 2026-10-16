"""
msg.py - pack / unpack the 64-bit market message.

The bit positions come from model/hw_defs.py, which is generated from
rtl/include/msg_format.vh. So this file never hard-codes a bit position.
"""
from dataclasses import dataclass

import hw_defs as H

ADD, CANCEL, TRADE, RSVD = 0, 1, 2, 3
BID, ASK = 0, 1
TYPE_NAMES = {ADD: "add", CANCEL: "cancel", TRADE: "trade", RSVD: "rsvd"}


def _mask(width):
    return (1 << width) - 1


def _field(word, hi, lo):
    return (word >> lo) & _mask(hi - lo + 1)


def calc_checksum(word):
    """XOR of bytes 7..1 (everything above the checksum byte)."""
    c = 0
    for byte_idx in range(1, 8):
        c ^= (word >> (8 * byte_idx)) & 0xFF
    return c


@dataclass(frozen=True)
class Msg:
    mtype: int
    side: int
    symbol: int
    order_id: int
    price: int
    qty: int

    def __post_init__(self):
        limits = {
            "mtype": H.MSG_TYPE_W, "side": 1, "symbol": H.MSG_SYM_W,
            "order_id": H.MSG_OID_W, "price": H.MSG_PRICE_W, "qty": H.MSG_QTY_W,
        }
        for name, width in limits.items():
            v = getattr(self, name)
            if not (0 <= v <= _mask(width)):
                raise ValueError(f"{name}={v} does not fit in {width} bits")

    def pack(self, corrupt_checksum=False):
        w = 0
        w |= self.mtype << H.MSG_TYPE_LO
        w |= self.side << H.MSG_SIDE_BIT
        w |= self.symbol << H.MSG_SYM_LO
        w |= self.order_id << H.MSG_OID_LO
        w |= self.price << H.MSG_PRICE_LO
        w |= self.qty << H.MSG_QTY_LO
        chk = calc_checksum(w)
        if corrupt_checksum:
            chk ^= 0x5A          # any non-zero change makes it wrong
        return w | (chk << H.MSG_CHK_LO)

    def __str__(self):
        side = "bid" if self.side == BID else "ask"
        return (f"{TYPE_NAMES[self.mtype]:6} {side} sym={self.symbol:2} "
                f"oid={self.order_id:5} px={self.price:5} qty={self.qty:5}")


def unpack(word):
    """64-bit int -> (Msg, checksum_ok)."""
    if not (0 <= word < (1 << 64)):
        raise ValueError("message must be a 64-bit unsigned value")
    m = Msg(
        mtype=_field(word, H.MSG_TYPE_HI, H.MSG_TYPE_LO),
        side=_field(word, H.MSG_SIDE_BIT, H.MSG_SIDE_BIT),
        symbol=_field(word, H.MSG_SYM_HI, H.MSG_SYM_LO),
        order_id=_field(word, H.MSG_OID_HI, H.MSG_OID_LO),
        price=_field(word, H.MSG_PRICE_HI, H.MSG_PRICE_LO),
        qty=_field(word, H.MSG_QTY_HI, H.MSG_QTY_LO),
    )
    ok = _field(word, H.MSG_CHK_HI, H.MSG_CHK_LO) == calc_checksum(word)
    return m, ok
