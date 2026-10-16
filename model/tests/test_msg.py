"""
test_msg.py - checks model/msg.py (the Python side of the 64-bit message).

What is tested and why:
  1. a hand-worked message packs to the exact hex we expect (catches field mix-ups)
  2. pack -> unpack gives back the same fields for 20,000 random messages
  3. every field at its smallest and largest value round-trips (no overflow into neighbours)
  4. flipping ANY one bit of a message is caught by the checksum
  5. out-of-range fields are refused instead of silently truncated
  6. the bit positions in msg.py match rtl/include/msg_format.vh (via hw_defs.py)
"""
import random

from minitest import check, check_eq, run_tests
import hw_defs as H
from msg import ADD, ASK, BID, CANCEL, TRADE, Msg, calc_checksum, unpack


def test_known_message_packs_to_known_hex():
    # type=cancel(01) side=ask(1) sym=5 oid=0x1234 price=0x61A8 qty=0x00C8
    m = Msg(CANCEL, ASK, 5, 0x1234, 0x61A8, 0x00C8)
    body = (1 << 62) | (1 << 61) | (5 << 56) | (0x1234 << 40) | (0x61A8 << 24) | (0x00C8 << 8)
    chk = 0
    for i in range(1, 8):
        chk ^= (body >> (8 * i)) & 0xFF
    check_eq(m.pack(), body | chk, "packed word")
    check_eq(f"{m.pack():016X}", f"{body | chk:016X}", "hex text")


def test_random_round_trip():
    rng = random.Random(1234)
    for _ in range(20000):
        m = Msg(rng.randint(0, 3), rng.randint(0, 1), rng.randint(0, 31), rng.randint(0, 0xFFFF),
                rng.randint(0, 0xFFFF), rng.randint(0, 0xFFFF))
        back, ok = unpack(m.pack())
        check(ok, f"checksum wrong for {m}")
        check_eq(back, m, "round trip")


def test_field_extremes_do_not_leak():
    widths = {"mtype": 2, "side": 1, "symbol": 5, "order_id": 16, "price": 16, "qty": 16}
    for name, w in widths.items():
        for value in (0, (1 << w) - 1):
            fields = dict(mtype=0, side=0, symbol=0, order_id=0, price=0, qty=0)
            fields[name] = value
            m = Msg(**fields)
            back, ok = unpack(m.pack())
            check(ok and back == m, f"{name}={value} did not round trip")
            # all other fields must still be zero
            for other in widths:
                if other != name:
                    check_eq(getattr(back, other), 0, f"{name}={value} leaked into {other}")


def test_single_bit_flip_detected():
    rng = random.Random(99)
    for _ in range(200):
        word = Msg(rng.randint(0, 2), rng.randint(0, 1), rng.randint(0, 31), rng.randint(0, 0xFFFF),
                   rng.randint(1, 0xFFFF), rng.randint(1, 0xFFFF)).pack()
        for bit in range(64):
            _, ok = unpack(word ^ (1 << bit))
            check(not ok, f"flip of bit {bit} not detected in {word:016X}")


def test_corrupt_flag_makes_bad_checksum():
    m = Msg(ADD, BID, 3, 7, 100, 10)
    _, ok = unpack(m.pack(corrupt_checksum=True))
    check(not ok, "corrupt_checksum=True should give a bad checksum")


def test_out_of_range_rejected():
    bad = [dict(mtype=4), dict(side=2), dict(symbol=32), dict(order_id=0x10000),
           dict(price=0x10000), dict(qty=-1)]
    for override in bad:
        fields = dict(mtype=0, side=0, symbol=0, order_id=0, price=0, qty=0)
        fields.update(override)
        try:
            Msg(**fields)
        except ValueError:
            continue
        raise AssertionError(f"{override} should have been rejected")


def test_layout_matches_verilog_header():
    # field order, widths and no gaps: 2+1+5+16+16+16+8 = 64
    check_eq((H.MSG_TYPE_HI, H.MSG_TYPE_LO), (63, 62), "type")
    check_eq(H.MSG_SIDE_BIT, 61, "side")
    check_eq((H.MSG_SYM_HI, H.MSG_SYM_LO), (60, 56), "symbol")
    check_eq((H.MSG_OID_HI, H.MSG_OID_LO), (55, 40), "order_id")
    check_eq((H.MSG_PRICE_HI, H.MSG_PRICE_LO), (39, 24), "price")
    check_eq((H.MSG_QTY_HI, H.MSG_QTY_LO), (23, 8), "qty")
    check_eq((H.MSG_CHK_HI, H.MSG_CHK_LO), (7, 0), "checksum")
    check_eq((ADD, CANCEL, TRADE), (H.MSG_T_ADD, H.MSG_T_CANCEL, H.MSG_T_TRADE), "type codes")


def test_checksum_of_zero_body_is_zero():
    check_eq(calc_checksum(0), 0, "checksum of all-zero body")


if __name__ == "__main__":
    run_tests(globals())
