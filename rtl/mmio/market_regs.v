// ============================================================================
// market_regs.v - the trading hardware on the core's MMIO bus
//                 (HFT Step 10; three lanes since Step 13)
//
//   market_lanes: feed unit --> classifier/dispatcher --> 3 queues --> 3 order books
//        ^ FEED registers        ^ CLASSIFIER registers        ^ lane L / M / H registers
//
// Addresses (rtl/include/mmio_map.vh):
//   0xF000_0060 CLASSIFIER
//     +0 CLS_LO (RW)  classes of stocks 0-15, 2 bits each (0 L, 1 M, 2 H, 3 ignore)
//     +4 CLS_HI (RW)  stocks 16-31            (all 3 = ignore after reset)
//     +8 IGN    (R)   messages dropped because their stock is "ignore" (this run)
//   0xF000_0070 FEED  +0 START (W), +4 COUNT (RW), +8 STATUS (R)       see feed_unit.v
//                     (STATUS done = feed done and every lane queue empty)
//   0xF000_0100 LANE L, 0xF000_0200 LANE M, 0xF000_0300 LANE H, each:
//     +00 STATUS (R)  bit0 the book changed since the last STATUS read (the read
//                     clears it), [15:8] bid levels in use, [23:16] ask levels in use
//     +04 BID    (R)  best bid price          +08 ASK (R)  best ask price
//     +0C DEPTH  (R)  [15:0] best bid qty, [31:16] best ask qty
//     +10 IND    (R)  0 (indicator, Phase 2)
//     +14 LAST   (R)  price of the last trade of the lane's stock
//     +18 LEVEL  (W)  [8] side, [4:0] level -> (R) [15:0] price, [31:16] qty of that level
//     +1C CNT    (R)  [15:0] overflow, [31:16] missing
//     +20 CFG    (RW) [4:0] the stock the lane's book follows (writing it empties that book)
//     +24 TIN    (R)  cycle counter [31:0] when this lane's book last changed
//     +28 TOUT   (R)  cycle counter [31:0] when this lane's last decision was written
//     +3C SIGNAL (W)  1 buy / 2 sell: stored and TOUT stamped; other values ignored.
//                     (R) last decision
// Starting the feed (START bit0 = 1) empties all three books and clears their
// STATUS bit0. The class table should be written before the feed starts.
//
// Bus timing is the same as rtl/mmio/mmio_devices.v: writes are one-cycle wen,
// rdata is combinational from addr, rd_strobe marks the one cycle a load's data is
// taken (a STATUS read clears bit0 only then). hit = this module owns addr.
//
// stamp_in / stamp_out are lane L's (book changed / decision written): they drive
// the cycle counter's TIN / TOUT registers, so Phase 0 programs keep working. Each
// lane also has its own TIN / TOUT (+24 / +28), taken from `cycle` on the same edge.
//
// Test: tb/mmio/tb_market_regs.v; full system: tb/top/tb_soc.v (market_probe,
// book_demo, lanes_check)
// ============================================================================
`timescale 1ns/1ps
`include "mmio_map.vh"

module market_regs #(
    parameter FEED_INIT = "",
    parameter DEPTH_L   = 8,
    parameter DEPTH_M   = 8,
    parameter DEPTH_H   = 8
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
    input  wire [31:0] cycle,           // the cycle counter (for the lanes' TIN / TOUT)
    output wire        stamp_in,
    output wire        stamp_out
);
    localparam [31:0] FEED_BASE = `ADDR_FEED_CTRL;
    localparam [31:0] CLS_BASE  = `ADDR_CLASSIFIER;
    localparam [7:0]  O_STATUS = `LANE_STATUS_OFF, O_BID = `LANE_BID_OFF, O_ASK = `LANE_ASK_OFF,
                      O_DEPTH = `LANE_DEPTH_OFF, O_IND = `LANE_IND_OFF, O_LAST = `LANE_LAST_OFF,
                      O_LEVEL = `LANE_LEVEL_OFF, O_CNT = `LANE_CNT_OFF, O_CFG = `LANE_CFG_OFF,
                      O_TIN = `LANE_TIN_OFF, O_TOUT = `LANE_TOUT_OFF, O_SIGNAL = `LANE_SIGNAL_OFF;
    localparam [7:0]  O_START = `FEED_START_OFF;
    localparam [7:0]  O_CLS_LO = `CLS_LO_OFF, O_CLS_HI = `CLS_HI_OFF, O_CLS_IGN = `CLS_IGN_OFF;

    wire feed_hit = en && (addr[31:4] == FEED_BASE[31:4]);
    wire cls_hit  = en && (addr[31:4] == CLS_BASE[31:4]);
    // lanes: 0xF000_0100 / 0200 / 0300 -> lane 0 / 1 / 2
    wire lane_grp = en && (addr[31:12] == 20'hF0000) && (addr[11:8] >= 4'h1) && (addr[11:8] <= 4'h3);
    wire [1:0] lane = addr[9:8] - 2'd1;
    assign hit = feed_hit || cls_hit || lane_grp;
    wire [7:0] off = addr[7:0];

    wire feed_go = wen && feed_hit && (addr[3:0] == O_START[3:0]) && wdata[0];
    wire cls_wr  = wen && cls_hit && (addr[3:0] == O_CLS_LO[3:0] || addr[3:0] == O_CLS_HI[3:0]);

    // ---------------- feed + classifier + 3 lanes ----------------
    wire [31:0] feed_rdata, cls_rdata;
    wire [15:0] ign_cnt;
    wire [47:0] lane_cnt, bbp, bbq, bap, baq, last, ovf, miss, rd_px, rd_qty;
    wire [14:0] bid_n, ask_n;
    wire [11:0] q_count;
    wire [2:0]  updated;
    wire        m_running, m_done;
    reg  [2:0]  book_clear;
    reg  [14:0] sym;                    // the stock each lane follows (5 bits each)
    reg  [2:0]  rd_side;                // LEVEL select of each lane: side bit...
    reg  [14:0] rd_idx;                 // ...and level (5 bits each)

    market_lanes #(.FEED_INIT(FEED_INIT), .DEPTH_L(DEPTH_L), .DEPTH_M(DEPTH_M), .DEPTH_H(DEPTH_H)) u_lanes (
        .clk(clk), .rst(rst),
        .reg_wen(wen && feed_hit), .reg_addr(addr[3:0]), .reg_wdata(wdata), .reg_rdata(feed_rdata),
        .cls_wen(cls_wr), .cls_waddr(addr[2]), .cls_wdata(wdata), .cls_raddr(addr[2]), .cls_rdata(cls_rdata),
        .ign_cnt(ign_cnt), .lane_cnt(lane_cnt),
        .clear(book_clear), .sym_sel(sym), .hold(3'b000), .q_count(q_count),
        .best_bid_px(bbp), .best_bid_qty(bbq), .best_ask_px(bap), .best_ask_qty(baq),
        .bid_n(bid_n), .ask_n(ask_n), .last_trade(last), .overflow_cnt(ovf), .missing_cnt(miss),
        .updated(updated), .rd_side(rd_side), .rd_idx(rd_idx), .rd_px(rd_px), .rd_qty(rd_qty),
        .running(m_running), .done(m_done));

    // ---------------- lane registers ----------------
    reg  [5:0]  signal;                 // 2 bits per lane
    reg  [95:0] t_in, t_out;            // 32 bits per lane
    reg  [2:0]  changed;
    reg  [2:0]  cfg_wr, sig_wr, lvl_wr, status_read;
    integer l;

    always @(*) begin
        for (l = 0; l < 3; l = l + 1) begin
            cfg_wr[l]      = wen && lane_grp && (lane == l) && (off == O_CFG);
            lvl_wr[l]      = wen && lane_grp && (lane == l) && (off == O_LEVEL);
            sig_wr[l]      = wen && lane_grp && (lane == l) && (off == O_SIGNAL) &&
                             (wdata == 32'd1 || wdata == 32'd2);
            status_read[l] = ren && rd_strobe && lane_grp && (lane == l) && (off == O_STATUS);
            book_clear[l]  = feed_go || cfg_wr[l];
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            sym <= 15'd0; changed <= 3'b000; rd_side <= 3'b000; rd_idx <= 15'd0;
            signal <= 6'd0; t_in <= 96'd0; t_out <= 96'd0;
        end else begin
            for (l = 0; l < 3; l = l + 1) begin
                if (cfg_wr[l]) sym[5*l +: 5] <= wdata[4:0];
                if (lvl_wr[l]) begin rd_side[l] <= wdata[8]; rd_idx[5*l +: 5] <= wdata[4:0]; end
                if (sig_wr[l]) begin signal[2*l +: 2] <= wdata[1:0]; t_out[32*l +: 32] <= cycle; end
                if (updated[l]) t_in[32*l +: 32] <= cycle;
                if (book_clear[l])         changed[l] <= 1'b0;
                else if (updated[l])       changed[l] <= 1'b1;   // a new change wins over a read
                else if (status_read[l])   changed[l] <= 1'b0;
            end
        end
    end

    assign stamp_in  = updated[0];
    assign stamp_out = sig_wr[0];

    // ---------------- read data ----------------
    reg [31:0] lane_rdata;
    always @(*) begin
        lane_rdata = 32'h0;
        case (off)
            O_STATUS: lane_rdata = {8'b0, 3'b0, ask_n[5*lane +: 5], 3'b0, bid_n[5*lane +: 5], 7'b0, changed[lane]};
            O_BID:    lane_rdata = {16'b0, bbp[16*lane +: 16]};
            O_ASK:    lane_rdata = {16'b0, bap[16*lane +: 16]};
            O_DEPTH:  lane_rdata = {baq[16*lane +: 16], bbq[16*lane +: 16]};
            O_IND:    lane_rdata = 32'h0;
            O_LAST:   lane_rdata = {16'b0, last[16*lane +: 16]};
            O_LEVEL:  lane_rdata = {rd_qty[16*lane +: 16], rd_px[16*lane +: 16]};
            O_CNT:    lane_rdata = {miss[16*lane +: 16], ovf[16*lane +: 16]};
            O_CFG:    lane_rdata = {27'b0, sym[5*lane +: 5]};
            O_TIN:    lane_rdata = t_in[32*lane +: 32];
            O_TOUT:   lane_rdata = t_out[32*lane +: 32];
            O_SIGNAL: lane_rdata = {30'b0, signal[2*lane +: 2]};
            default:  lane_rdata = 32'h0;
        endcase
    end

    always @(*) begin
        rdata = 32'h0;
        if (feed_hit) rdata = feed_rdata;
        else if (cls_hit) begin
            if (addr[3:0] == O_CLS_IGN[3:0])                                   rdata = {16'b0, ign_cnt};
            else if (addr[3:0] == O_CLS_LO[3:0] || addr[3:0] == O_CLS_HI[3:0]) rdata = cls_rdata;
        end
        else if (lane_grp) rdata = lane_rdata;
    end
endmodule
