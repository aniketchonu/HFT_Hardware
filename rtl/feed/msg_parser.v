// ============================================================================
// msg_parser.v - checks one 64-bit market message and splits it into fields
//                (HFT Step 8)
//
// The order book must never see a broken message, so this module drops:
//   - a wrong checksum (byte 0 != XOR of bytes 7..1), counted in bad_chk
//   - a correct checksum but type 11 (reserved), counted in bad_type
// The checksum is checked first: a message with both problems counts as bad_chk.
// Everything else comes out with its fields, in the order it went in.
//
// Handshake on both sides (valid/ready): a word moves when in_valid && in_ready,
// a parsed message moves when out_valid && out_ready.
//   in_ready = !out_valid || out_ready   (the output register is free, or being emptied)
// Latency: exactly 1 cycle (a message taken on edge k is on the outputs after
// edge k). Throughput: 1 message per cycle while out_ready stays 1.
//
// flush: drops the message waiting at the output (feed stopped / restarted)
// clear: counters back to 0
// The counters stop at their largest value instead of wrapping.
//
// Field layout from rtl/include/msg_format.vh. Python reference: model/feed_model.py
// Test: tb/feed/tb_msg_parser.v
// ============================================================================
`timescale 1ns/1ps
`include "msg_format.vh"

module msg_parser (
    input  wire        clk,
    input  wire        rst,            // active high
    input  wire        flush,
    input  wire        clear,

    input  wire        in_valid,
    input  wire [63:0] in_msg,
    output wire        in_ready,

    output reg         out_valid,
    input  wire        out_ready,
    output reg  [1:0]  out_type,
    output reg         out_side,
    output reg  [4:0]  out_sym,
    output reg  [15:0] out_oid,
    output reg  [15:0] out_price,
    output reg  [15:0] out_qty,

    output reg  [15:0] bad_chk,        // messages dropped for a wrong checksum
    output reg  [7:0]  bad_type        // messages dropped for type 11
);
    wire chk_ok  = `MSG_CHK_OK(in_msg);
    wire is_rsvd = (`MSG_TYPE(in_msg) == `MSG_T_RSVD);
    wire good    = chk_ok && !is_rsvd;
    wire take    = in_valid && in_ready;

    assign in_ready = !out_valid || out_ready;

    always @(posedge clk) begin
        if (rst || flush) begin
            out_valid <= 1'b0;
        end else if (in_ready) begin
            out_valid <= take && good;
        end
        if (take && good && !rst && !flush) begin
            out_type  <= `MSG_TYPE(in_msg);
            out_side  <= `MSG_SIDE(in_msg);
            out_sym   <= `MSG_SYM(in_msg);
            out_oid   <= `MSG_OID(in_msg);
            out_price <= `MSG_PRICE(in_msg);
            out_qty   <= `MSG_QTY(in_msg);
        end
    end

    always @(posedge clk) begin
        if (rst || clear) begin
            bad_chk  <= 16'd0;
            bad_type <= 8'd0;
        end else if (take && !flush) begin
            if (!chk_ok && bad_chk != 16'hFFFF)            bad_chk  <= bad_chk + 16'd1;
            if (chk_ok && is_rsvd && bad_type != 8'hFF)    bad_type <= bad_type + 8'd1;
        end
    end

    initial begin
        out_type = 2'd0; out_side = 1'b0; out_sym = 5'd0;
        out_oid = 16'd0; out_price = 16'd0; out_qty = 16'd0;
    end
endmodule
