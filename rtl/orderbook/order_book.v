// ============================================================================
// order_book.v - the order book for one stock (HFT Step 9)
//
// Takes the parsed messages from feed_unit (rtl/feed/) and keeps the best DEPTH
// price levels on each side for ONE symbol (sym_sel). Messages of other symbols
// are accepted and ignored. DEPTH is a parameter: 8 in Phases 0 and 1; since Step 18
// the three lanes use 16 / 8 / 4 (LANE_L/M/H_DEPTH in mmio_map.vh). A level read
// past DEPTH gives 0.
//
//   bids (book_side, IS_BID=1)  highest price first
//   asks (book_side, IS_BID=0)  lowest price first
//
// Every message takes exactly 1 clock cycle, so msg_ready is always 1: the feed
// never waits for the book, and the time from message to updated book is fixed.
// A message handed over on edge k is in the book (and in the best_* outputs)
// right after edge k; `updated` is high in the cycle after it (for the lanes /
// cycle counter later).
//
// Rules (model/book_model.py is the reference):
//   add          same price -> qty added (stops at 65535); new price -> inserted in
//                order, the worst level of a full side falls out (overflow)
//   cancel/trade price there -> qty taken away, level removed at 0; not there ->
//                ignored (missing)
//   trade        also sets last_trade (the price of the last trade of our symbol)
// Counters (overflow, missing) stop at 65535. clear empties the book and zeroes
// the counters (e.g. when a new feed starts).
//
// Read port (for the lanes and the core in Step 10): rd_side / rd_idx select one
// level, rd_px / rd_qty show it (combinational). The best levels are also outputs.
//
// Test: tb/orderbook/tb_order_book.v (book alone, DEPTH 4/8/16) and
//       tb/orderbook/tb_feed_book.v (feed unit + book)
// ============================================================================
`timescale 1ns/1ps
`include "msg_format.vh"

module order_book #(
    parameter DEPTH = 8,
    parameter CW    = 5                 // width of a level count / index (DEPTH < 2^CW)
) (
    input  wire          clk,
    input  wire          rst,           // active high
    input  wire          clear,
    input  wire [4:0]    sym_sel,       // the stock this book follows

    // from feed_unit
    input  wire          msg_valid,
    output wire          msg_ready,
    input  wire [1:0]    msg_type,
    input  wire          msg_side,
    input  wire [4:0]    msg_sym,
    input  wire [15:0]   msg_price,
    input  wire [15:0]   msg_qty,

    // the book
    output wire [15:0]   best_bid_px,
    output wire [15:0]   best_bid_qty,
    output wire [15:0]   best_ask_px,
    output wire [15:0]   best_ask_qty,
    output wire [CW-1:0] bid_n,
    output wire [CW-1:0] ask_n,
    output reg  [15:0]   last_trade,
    output reg  [15:0]   overflow_cnt,
    output reg  [15:0]   missing_cnt,
    output reg           updated,       // a message of our symbol was applied on the last edge

    input  wire          rd_side,       // 0 bid, 1 ask
    input  wire [CW-1:0] rd_idx,
    output reg  [15:0]   rd_px,
    output reg  [15:0]   rd_qty
);
    assign msg_ready = 1'b1;

    wire ours   = msg_valid && (msg_sym == sym_sel) && !clear;
    wire is_add = (msg_type == `MSG_T_ADD);
    wire is_sub = (msg_type == `MSG_T_CANCEL) || (msg_type == `MSG_T_TRADE);

    wire [16*DEPTH-1:0] bpx, bq, apx, aq;
    wire bovf, bmiss, aovf, amiss;

    book_side #(.DEPTH(DEPTH), .CW(CW), .IS_BID(1)) u_bid (
        .clk(clk), .rst(rst), .clear(clear),
        .op_add(ours && is_add && msg_side == `SIDE_BID), .op_sub(ours && is_sub && msg_side == `SIDE_BID),
        .price(msg_price), .qty_in(msg_qty),
        .px(bpx), .qty(bq), .n(bid_n), .overflow(bovf), .missing(bmiss));

    book_side #(.DEPTH(DEPTH), .CW(CW), .IS_BID(0)) u_ask (
        .clk(clk), .rst(rst), .clear(clear),
        .op_add(ours && is_add && msg_side == `SIDE_ASK), .op_sub(ours && is_sub && msg_side == `SIDE_ASK),
        .price(msg_price), .qty_in(msg_qty),
        .px(apx), .qty(aq), .n(ask_n), .overflow(aovf), .missing(amiss));

    assign best_bid_px  = bpx[15:0];
    assign best_bid_qty = bq[15:0];
    assign best_ask_px  = apx[15:0];
    assign best_ask_qty = aq[15:0];

    always @(posedge clk) begin
        if (rst || clear) begin
            last_trade <= 16'd0; overflow_cnt <= 16'd0; missing_cnt <= 16'd0; updated <= 1'b0;
        end else begin
            updated <= ours;
            if (ours && msg_type == `MSG_T_TRADE) last_trade <= msg_price;
            if ((bovf || aovf) && overflow_cnt != 16'hFFFF) overflow_cnt <= overflow_cnt + 16'd1;
            if ((bmiss || amiss) && missing_cnt != 16'hFFFF) missing_cnt <= missing_cnt + 16'd1;
        end
    end

    // read port: one level of one side
    integer i;
    always @(*) begin
        rd_px = 16'd0;
        rd_qty = 16'd0;
        for (i = 0; i < DEPTH; i = i + 1)
            if (rd_idx == i[CW-1:0]) begin
                rd_px  = rd_side ? apx[16*i +: 16] : bpx[16*i +: 16];
                rd_qty = rd_side ? aq[16*i +: 16]  : bq[16*i +: 16];
            end
    end
endmodule
