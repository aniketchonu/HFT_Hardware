// ============================================================================
// market_lanes.v - the feed split into three lanes, each with its own order book
//                  (HFT Step 12, start of Phase 1)
//
//   feed_unit (feed memory + parser) --> dispatcher --+--> queue L --> order book L
//                                          ^          +--> queue M --> order book M
//                                     classifier      +--> queue H --> order book H
//
// - classifier.v: the class table says which lane each stock goes to (or ignore)
// - dispatcher.v: pushes each good message into its lane's queue; ignored stocks
//   are dropped and counted
// - queues: rtl/periph/sync_fifo.v, 8 messages each
// - order books: rtl/orderbook/order_book.v, one per lane, each following one stock
//   (sym_sel). Depths are parameters: 8 / 8 / 8 in Phase 1, 16 / 8 / 4 since Step 18
//   (LANE_L/M/H_DEPTH in mmio_map.vh).
//
// A lane takes the oldest message of its queue on every edge, unless hold[lane] is
// 1. Nothing holds a lane in Phase 1 (the books take one message per cycle); the
// hold input is there for Phase 2's lane hardware and for the tests. When a queue
// is full, the dispatcher waits, and the feed behind it waits: no message is ever
// lost or reordered, and each book sees its messages in feed order.
//
// Timing with no holds: START written on edge W -> feed message i is handed to the
// dispatcher on edge W + 3 + i (feed_unit.v, unchanged), sits in its queue, and is
// applied to its lane's book on edge W + 4 + i. `updated[lane]` is high in the
// cycle after (when it was the book's own stock). Done after edge W + COUNT + 3,
// with every message in the books.
//
// Feed registers: as feed_unit.v (START, COUNT, STATUS), except STATUS bits 1:0
// now look at the queues too:
//   bit0 running = the feed unit is running, or a queue still holds a message
//   bit1 done    = the feed unit is done and every queue is empty
// Writing START (start or stop) also empties the three queues on that edge.
// Starting the feed clears the dispatcher's counters (like the parser's).
// The books are not cleared here: clear[lane] does that (Step 13's registers clear
// them on START, like Phase 0).
//
// Per-lane buses: lane L in the low bits, then M, then H
// (e.g. best_bid_px[15:0] L, [31:16] M, [47:32] H; bid_n[4:0] L, [9:5] M, [14:10] H).
//
// Python reference: model/lanes_model.py (cycle by cycle).  Test: tb/feed/tb_market_lanes.v
// ============================================================================
`timescale 1ns/1ps
`include "mmio_map.vh"

module market_lanes #(
    parameter FEED_INIT = "",
    parameter DEPTH_L   = `LANE_L_DEPTH,   // 16 (Step 18)
    parameter DEPTH_M   = `LANE_M_DEPTH,   // 8
    parameter DEPTH_H   = `LANE_H_DEPTH,
    parameter QDEPTH    = 8,            // messages per queue (power of 2)
    parameter QAW       = 3             // log2(QDEPTH)
) (
    input  wire         clk,
    input  wire         rst,            // active high

    // feed registers (FEED_CTRL block)
    input  wire         reg_wen,
    input  wire [3:0]   reg_addr,
    input  wire [31:0]  reg_wdata,
    output wire [31:0]  reg_rdata,

    // class table (CLASSIFIER block)
    input  wire         cls_wen,
    input  wire         cls_waddr,      // 0 CLS_LO, 1 CLS_HI
    input  wire [31:0]  cls_wdata,
    input  wire         cls_raddr,
    output wire [31:0]  cls_rdata,
    output wire [15:0]  ign_cnt,        // messages dropped: class "ignore"
    output wire [47:0]  lane_cnt,       // messages pushed into each lane's queue

    // lanes
    input  wire [2:0]   clear,          // empty that lane's book (and zero its counters)
    input  wire [14:0]  sym_sel,        // the stock each book follows
    input  wire [2:0]   hold,           // 1: that lane takes nothing from its queue this cycle
    output wire [11:0]  q_count,        // messages waiting in each queue (4 bits each)

    output wire [47:0]  best_bid_px,
    output wire [47:0]  best_bid_qty,
    output wire [47:0]  best_ask_px,
    output wire [47:0]  best_ask_qty,
    output wire [14:0]  bid_n,
    output wire [14:0]  ask_n,
    output wire [47:0]  last_trade,
    output wire [47:0]  overflow_cnt,
    output wire [47:0]  missing_cnt,
    output wire [2:0]   updated,        // that book applied a message of its stock on the last edge
    input  wire [2:0]   rd_side,
    input  wire [14:0]  rd_idx,
    output wire [47:0]  rd_px,
    output wire [47:0]  rd_qty,

    output wire         running,
    output wire         done,
    output wire [31:0]  feed_status     // the feed STATUS register (for reads by any core, Step 15)
);
    localparam [7:0] OFF_START = `FEED_START_OFF;
    localparam [7:0] OFF_STATUS = `FEED_STATUS_OFF;
    wire wr_start = reg_wen && (reg_addr == OFF_START[3:0]);
    wire go       = wr_start && reg_wdata[0];

    // ---------------- feed unit ----------------
    wire [31:0] f_rdata;
    wire        m_valid, m_ready, m_side, f_stamp, f_running, f_done;
    wire [31:0] f_status;
    wire [1:0]  m_type;
    wire [4:0]  m_sym;
    wire [15:0] m_oid, m_price, m_qty;

    feed_unit #(.INIT_FILE(FEED_INIT)) u_feed (
        .clk(clk), .rst(rst),
        .reg_wen(reg_wen), .reg_addr(reg_addr), .reg_wdata(reg_wdata), .reg_rdata(f_rdata),
        .msg_valid(m_valid), .msg_ready(m_ready), .msg_type(m_type), .msg_side(m_side),
        .msg_sym(m_sym), .msg_oid(m_oid), .msg_price(m_price), .msg_qty(m_qty),
        .stamp_in(f_stamp), .running(f_running), .done(f_done), .status(f_status));

    // ---------------- classifier + dispatcher ----------------
    wire [1:0]  cls;
    wire [2:0]  push, lane_ready;
    wire [55:0] push_data;

    classifier u_cls (
        .clk(clk), .rst(rst), .wen(cls_wen), .waddr(cls_waddr), .wdata(cls_wdata),
        .raddr(cls_raddr), .rdata(cls_rdata), .sym(m_sym), .cls(cls));

    dispatcher u_disp (
        .clk(clk), .rst(rst), .flush(wr_start), .clear(go),
        .in_valid(m_valid), .in_ready(m_ready), .in_type(m_type), .in_side(m_side), .in_sym(m_sym),
        .in_oid(m_oid), .in_price(m_price), .in_qty(m_qty), .cls(cls),
        .lane_ready(lane_ready), .push(push), .push_data(push_data),
        .ign_cnt(ign_cnt), .lane_cnt(lane_cnt));

    // ---------------- three lanes: queue + order book ----------------
    wire [2:0] q_empty, q_full, pop;

    genvar g;
    generate
        for (g = 0; g < 3; g = g + 1) begin : lane
            wire [55:0]  q_data;
            wire [QAW:0] q_cnt;

            assign pop[g]        = !q_empty[g] && !hold[g];
            assign lane_ready[g] = !q_full[g] || pop[g];       // a full queue frees a place on this edge
            assign q_count[4*g +: 4] = q_cnt;

            sync_fifo #(.WIDTH(56), .DEPTH(QDEPTH), .AW(QAW)) u_q (
                .clk(clk), .rst(rst || wr_start),
                .wr_en(push[g]), .wr_data(push_data), .rd_en(pop[g]), .rd_data(q_data),
                .empty(q_empty[g]), .full(q_full[g]), .count(q_cnt));

            order_book #(.DEPTH(g == 0 ? DEPTH_L : g == 1 ? DEPTH_M : DEPTH_H)) u_book (
                .clk(clk), .rst(rst), .clear(clear[g]), .sym_sel(sym_sel[5*g +: 5]),
                .msg_valid(pop[g]), .msg_ready(),
                .msg_type(q_data[55:54]), .msg_side(q_data[53]), .msg_sym(q_data[52:48]),
                .msg_price(q_data[31:16]), .msg_qty(q_data[15:0]),
                .best_bid_px(best_bid_px[16*g +: 16]), .best_bid_qty(best_bid_qty[16*g +: 16]),
                .best_ask_px(best_ask_px[16*g +: 16]), .best_ask_qty(best_ask_qty[16*g +: 16]),
                .bid_n(bid_n[5*g +: 5]), .ask_n(ask_n[5*g +: 5]),
                .last_trade(last_trade[16*g +: 16]), .overflow_cnt(overflow_cnt[16*g +: 16]),
                .missing_cnt(missing_cnt[16*g +: 16]), .updated(updated[g]),
                .rd_side(rd_side[g]), .rd_idx(rd_idx[5*g +: 5]),
                .rd_px(rd_px[16*g +: 16]), .rd_qty(rd_qty[16*g +: 16]));
        end
    endgenerate

    // ---------------- feed STATUS: the queues count too ----------------
    wire q_all_empty = &q_empty;
    assign running   = f_running || !q_all_empty;
    assign done      = f_done && q_all_empty;
    assign feed_status = {f_status[31:2], done, running};
    assign reg_rdata = (reg_addr == OFF_STATUS[3:0]) ? feed_status : f_rdata;
endmodule
