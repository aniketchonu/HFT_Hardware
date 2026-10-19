// ============================================================================
// market_regs.v - the trading hardware on the core's MMIO bus (HFT Step 10)
//
//   feed_unit (feed memory + parser) --> order_book (DEPTH levels, one stock)
//        ^ FEED_CTRL registers               ^ lane L registers
//
// Addresses (rtl/include/mmio_map.vh):
//   0xF000_0070 FEED  +0 START (W), +4 COUNT (RW), +8 STATUS (R)       see feed_unit.v
//   0xF000_0100 LANE L
//     +00 STATUS (R)  bit0 the book changed since the last STATUS read (the read
//                     clears it), [15:8] bid levels in use, [23:16] ask levels in use
//     +04 BID    (R)  best bid price          +08 ASK (R)  best ask price
//     +0C DEPTH  (R)  [15:0] best bid qty, [31:16] best ask qty
//     +10 IND    (R)  0 (indicator, Phase 2)
//     +14 LAST   (R)  price of the last trade of our stock
//     +18 LEVEL  (W)  [8] side, [4:0] level -> (R) [15:0] price, [31:16] qty of that level
//     +1C CNT    (R)  [15:0] overflow, [31:16] missing
//     +20 CFG    (RW) [4:0] the stock the book follows (writing it empties the book)
//     +3C SIGNAL (W)  1 buy / 2 sell: stored, and stamp_out pulses (cycle counter TOUT);
//                     other values ignored.  (R) last decision
// Starting the feed (START bit0 = 1) also empties the book and clears STATUS bit0.
//
// Bus timing is the same as rtl/mmio/mmio_devices.v: writes are one-cycle wen,
// rdata is combinational from addr, rd_strobe marks the one cycle a load's data is
// taken (the STATUS read clears bit0 only then). hit = this module owns addr.
//
// stamp_in pulses when a message of our stock has just been applied to the book
// (the cycle counter keeps the time in TIN), stamp_out on a decision (TOUT), so
// TOUT - TIN is the time from market data to decision.
//
// Test: tb/mmio/tb_market_regs.v; full system: tb/top/tb_soc.v (book_demo)
// ============================================================================
`timescale 1ns/1ps
`include "mmio_map.vh"

module market_regs #(
    parameter FEED_INIT = "",
    parameter DEPTH     = 8
) (
    input  wire        clk,
    input  wire        rst,             // active high
    input  wire        en,
    input  wire        wen,
    input  wire        ren,
    input  wire        rd_strobe,
    input  wire [31:0] addr,
    input  wire [31:0] wdata,
    output reg  [31:0] rdata,
    output wire        hit,
    output wire        stamp_in,
    output wire        stamp_out
);
    localparam [31:0] FEED_BASE = `ADDR_FEED_CTRL;
    localparam [31:0] LANE_BASE = `ADDR_LANE_L;
    localparam [7:0]  O_STATUS = `LANE_STATUS_OFF, O_BID = `LANE_BID_OFF, O_ASK = `LANE_ASK_OFF,
                      O_DEPTH = `LANE_DEPTH_OFF, O_IND = `LANE_IND_OFF, O_LAST = `LANE_LAST_OFF,
                      O_LEVEL = `LANE_LEVEL_OFF, O_CNT = `LANE_CNT_OFF, O_CFG = `LANE_CFG_OFF,
                      O_SIGNAL = `LANE_SIGNAL_OFF;
    localparam [7:0]  O_START = `FEED_START_OFF;

    wire feed_hit = en && (addr[31:4] == FEED_BASE[31:4]);
    wire lane_hit = en && (addr[31:8] == LANE_BASE[31:8]);
    assign hit = feed_hit || lane_hit;
    wire [7:0] off = addr[7:0];

    wire lw = wen && lane_hit;
    wire feed_go = wen && feed_hit && (addr[3:0] == O_START[3:0]) && wdata[0];
    wire cfg_wr  = lw && (off == O_CFG);
    wire book_clear = feed_go || cfg_wr;

    // ---------------- feed unit ----------------
    wire [31:0] feed_rdata;
    wire        m_valid, m_ready, m_side;
    wire [1:0]  m_type;
    wire [4:0]  m_sym;
    wire [15:0] m_oid, m_price, m_qty;
    wire        f_stamp, f_running, f_done;

    feed_unit #(.INIT_FILE(FEED_INIT)) u_feed (
        .clk(clk), .rst(rst),
        .reg_wen(wen && feed_hit), .reg_addr(addr[3:0]), .reg_wdata(wdata), .reg_rdata(feed_rdata),
        .msg_valid(m_valid), .msg_ready(m_ready), .msg_type(m_type), .msg_side(m_side),
        .msg_sym(m_sym), .msg_oid(m_oid), .msg_price(m_price), .msg_qty(m_qty),
        .stamp_in(f_stamp), .running(f_running), .done(f_done));

    // ---------------- order book ----------------
    reg  [4:0]  sym;
    reg  [8:0]  level_sel;
    reg  [1:0]  signal;
    reg         changed;
    wire [15:0] bbp, bbq, bap, baq, last, ovf, miss, rd_px, rd_qty;
    wire [4:0]  bid_n, ask_n;
    wire        updated;

    order_book #(.DEPTH(DEPTH)) u_book (
        .clk(clk), .rst(rst), .clear(book_clear), .sym_sel(sym),
        .msg_valid(m_valid), .msg_ready(m_ready), .msg_type(m_type), .msg_side(m_side),
        .msg_sym(m_sym), .msg_price(m_price), .msg_qty(m_qty),
        .best_bid_px(bbp), .best_bid_qty(bbq), .best_ask_px(bap), .best_ask_qty(baq),
        .bid_n(bid_n), .ask_n(ask_n), .last_trade(last), .overflow_cnt(ovf), .missing_cnt(miss),
        .updated(updated), .rd_side(level_sel[8]), .rd_idx(level_sel[4:0]), .rd_px(rd_px), .rd_qty(rd_qty));

    // ---------------- lane registers ----------------
    wire status_read = ren && rd_strobe && lane_hit && (off == O_STATUS);
    wire sig_wr      = lw && (off == O_SIGNAL) && (wdata[31:0] == 32'd1 || wdata[31:0] == 32'd2);

    always @(posedge clk) begin
        if (rst) begin
            sym <= 5'd0; level_sel <= 9'd0; signal <= 2'd0; changed <= 1'b0;
        end else begin
            if (cfg_wr) sym <= wdata[4:0];
            if (lw && off == O_LEVEL) level_sel <= {wdata[8], 3'b0, wdata[4:0]};
            if (sig_wr) signal <= wdata[1:0];
            if (book_clear)       changed <= 1'b0;
            else if (updated)     changed <= 1'b1;           // a new change wins over a read
            else if (status_read) changed <= 1'b0;
        end
    end

    assign stamp_in  = updated;
    assign stamp_out = sig_wr;

    always @(*) begin
        rdata = 32'h0;
        if (feed_hit) rdata = feed_rdata;
        else if (lane_hit) begin
            case (off)
                O_STATUS: rdata = {8'b0, 3'b0, ask_n, 3'b0, bid_n, 7'b0, changed};
                O_BID:    rdata = {16'b0, bbp};
                O_ASK:    rdata = {16'b0, bap};
                O_DEPTH:  rdata = {baq, bbq};
                O_IND:    rdata = 32'h0;
                O_LAST:   rdata = {16'b0, last};
                O_LEVEL:  rdata = {rd_qty, rd_px};
                O_CNT:    rdata = {miss, ovf};
                O_CFG:    rdata = {27'b0, sym};
                O_SIGNAL: rdata = {30'b0, signal};
                default:  rdata = 32'h0;
            endcase
        end
    end
endmodule
