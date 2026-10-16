// ============================================================================
// msg_format.vh - the 64-bit market message. ONE place for the layout.
//
//   bit 63..62  type      00 add, 01 cancel, 10 trade, 11 reserved
//   bit 61      side      0 bid (buy), 1 ask (sell)
//   bit 60..56  symbol_id which stock, 0..31 (decides the lane)
//   bit 55..40  order_id  order number
//   bit 39..24  price     price in ticks
//   bit 23..8   qty       number of units
//   bit  7..0   checksum  XOR of bytes 7..1 (all bytes above this one)
//
// scripts/gen_headers.py reads the `define lines below and writes the same
// numbers into sw/lib/msg_format.h and model/hw_defs.py, so C, Python and
// Verilog can't drift apart. Change it here, then rerun gen_headers.py.
// ============================================================================
`ifndef MSG_FORMAT_VH
`define MSG_FORMAT_VH

`define MSG_W          64

`define MSG_TYPE_HI    63
`define MSG_TYPE_LO    62
`define MSG_SIDE_BIT   61
`define MSG_SYM_HI     60
`define MSG_SYM_LO     56
`define MSG_OID_HI     55
`define MSG_OID_LO     40
`define MSG_PRICE_HI   39
`define MSG_PRICE_LO   24
`define MSG_QTY_HI     23
`define MSG_QTY_LO      8
`define MSG_CHK_HI      7
`define MSG_CHK_LO      0

`define MSG_TYPE_W      2
`define MSG_SYM_W       5
`define MSG_OID_W      16
`define MSG_PRICE_W    16
`define MSG_QTY_W      16

`define MSG_T_ADD      2'b00
`define MSG_T_CANCEL   2'b01
`define MSG_T_TRADE    2'b10
`define MSG_T_RSVD     2'b11

`define SIDE_BID       1'b0
`define SIDE_ASK       1'b1

// field extract helpers:  `MSG_PRICE(m)  ->  m[39:24]
`define MSG_TYPE(m)    m[`MSG_TYPE_HI:`MSG_TYPE_LO]
`define MSG_SIDE(m)    m[`MSG_SIDE_BIT]
`define MSG_SYM(m)     m[`MSG_SYM_HI:`MSG_SYM_LO]
`define MSG_OID(m)     m[`MSG_OID_HI:`MSG_OID_LO]
`define MSG_PRICE(m)   m[`MSG_PRICE_HI:`MSG_PRICE_LO]
`define MSG_QTY(m)     m[`MSG_QTY_HI:`MSG_QTY_LO]
`define MSG_CHK(m)     m[`MSG_CHK_HI:`MSG_CHK_LO]

// checksum the sender should have put in byte 0 (pure combinational XOR)
`define MSG_CALC_CHK(m) (m[63:56] ^ m[55:48] ^ m[47:40] ^ m[39:32] ^ m[31:24] ^ m[23:16] ^ m[15:8])
`define MSG_CHK_OK(m)   (`MSG_CALC_CHK(m) == `MSG_CHK(m))

`endif
