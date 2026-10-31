// ============================================================================
// market_regs.v - the trading hardware on the cores' MMIO buses
//                 (HFT Step 10; three lanes since Step 13; three cores since Step 15)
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
//     +10 IND    lane L (Step 19, rtl/lanes/ema_unit.v): (R) [24:0] running average of
//                     (bid + ask) x 256, [28:25] k, [31] 1 = the average has a value;
//                     (W) [3:0] k, how slowly the average follows (3 after reset;
//                     writing it doesn't empty the book).
//                     lane M (Step 20, rtl/lanes/mom_unit.v): (R) [24:0] slope of the
//                     last 16 prices (signed), [29:25] prices in the history, [30] busy,
//                     [31] a slope has finished.
//                     lane H (Step 21, rtl/lanes/jump_unit.v): (R) [15:0] last price step,
//                     [19:16] cool-down left, [27:20] jumps seen, [31] cooling: lane H's
//                     SIGNAL writes are ignored; (W) [15:0] jump threshold T, [19:16]
//                     cool-down N (T 40, N 0 after reset; writing doesn't empty the book)
//     +14 LAST   (R)  price of the last trade of the lane's stock
//     +18 LEVEL  (W)  [8] side, [4:0] level -> (R) [15:0] price, [31:16] qty of that level
//     +1C CNT    (R)  [15:0] overflow, [31:16] missing
//     +20 CFG    (RW) [4:0] the stock the lane's book follows (writing it empties that book)
//     +24 TIN    (R)  the lane's core's cycle counter [31:0] when its book last changed
//     +28 TOUT   (R)  ... when its last decision was written
//     +2C REJ    (R)  the rules the last rejected decision broke (Step 22, risk_check.v):
//                     bit0 position, 1 size, 2 band, 3 rate, 4 kill, 5 cooling
//     +30 RISK   (RW) [7:0] position limit; lane H also [15:8] max quantity, [31:16]
//                     price band (ticks from the middle price); 0 = off (after reset)
//     +34 RATE   (RW) lane H: [7:0] tokens, [31:16] cycles per token back; 0 = off
//     +38 POS    (R)  [15:0] position (signed), [31:16] rejected decisions
//     +3C SIGNAL (W)  a decision: [1:0] 1 buy / 2 sell, [7:2] 0, [15:8] quantity (0 = 1),
//                     [31:16] price (0 = the best price). It goes through the lane's
//                     risk checks; only an accepted one is stored and stamps TOUT. A
//                     value that isn't a decision is ignored. (R) last accepted decision
//                     Feed START: positions, rejects and tokens back to their start
//     +40 IRQ    lane H only (Step 28): the interrupt latch to core H's 3-stage core.
//                     (R) bit0 pending: a jump since the last clear, bit1 enable;
//                     (W) bit1 enable, bit0 = 1 clears pending. irq_h = pending & enable.
//                     A jump on the same edge as a clear wins. 0 / 0 after reset; a feed
//                     START or a new stock doesn't touch it. Lanes L / M read 0 there.
//     +44 IRQ_T  lane H only (R): core H's cycle counter when the last jump happened
//                     (the TIN of that book change), so a program can measure how long
//                     it took to react: cycles() - IRQ_T. 0 after reset.
// Starting the feed (START bit0 = 1) empties all three books and clears their
// STATUS bit0. The class table should be written before the feed starts.
//
// Who may use what (three cores, Step 15) - so two cores never touch the same
// register in the same cycle, and nothing has to wait:
//   core L (port 0): the feed, the class table, lane L; and lane M / lane H while
//                    that lane's core has finished (owner_done), e.g. when it isn't
//                    running at all - so one-core programs can still use all lanes
//   core M (port 1): lane M; the feed STATUS register (read)
//   core H (port 2): lane H; the feed STATUS register (read)
// An access a core isn't allowed: no hit, reads 0, writes are ignored.
//
// Bus timing is the same as rtl/mmio/mmio_devices.v: writes are one-cycle wen,
// rdata is combinational from addr, rd_strobe marks the one cycle a load's data is
// taken (a STATUS read clears bit0 only then). hit = this module answers.
//
// Each lane stamps its own core's cycle counter (cycle[32*lane +: 32]): TIN when
// its book changes, TOUT on a decision; the same stamps go out (stamp_in /
// stamp_out) to that core's counter TIN / TOUT registers.
//
// Test: tb/mmio/tb_market_regs.v; full system: tb/top/tb_soc.v
// ============================================================================
`timescale 1ns/1ps
`include "mmio_map.vh"

module market_regs #(
    parameter FEED_INIT = "",
    parameter DEPTH_L   = `LANE_L_DEPTH,   // 16 (Step 18)
    parameter DEPTH_M   = `LANE_M_DEPTH,   // 8
    parameter DEPTH_H   = `LANE_H_DEPTH
) (
    input  wire        clk,
    input  wire        rst,             // active high

    // the three cores' MMIO buses: [0] L, [1] M, [2] H
    input  wire [2:0]  en,
    input  wire [2:0]  wen,
    input  wire [2:0]  ren,
    input  wire [2:0]  rd_strobe,
    input  wire [95:0] addr,
    input  wire [95:0] wdata,
    output wire [95:0] rdata,
    output wire [2:0]  hit,

    input  wire [2:0]  owner_done,      // that core has finished: core L may use its lane
    input  wire        kill,            // mailbox KILL: SIGNAL writes ignored
    input  wire [95:0] cycle,           // each core's cycle counter [31:0]
    output wire [2:0]  stamp_in,        // lane i's book changed      -> core i's TIN
    output wire [2:0]  stamp_out,       // lane i's decision written  -> core i's TOUT
    output wire        irq_h            // (Step 28) lane H's interrupt line -> core H
);
    localparam [31:0] FEED_BASE = `ADDR_FEED_CTRL;
    localparam [31:0] CLS_BASE  = `ADDR_CLASSIFIER;
    localparam [7:0]  O_STATUS = `LANE_STATUS_OFF, O_BID = `LANE_BID_OFF, O_ASK = `LANE_ASK_OFF,
                      O_DEPTH = `LANE_DEPTH_OFF, O_IND = `LANE_IND_OFF, O_LAST = `LANE_LAST_OFF,
                      O_LEVEL = `LANE_LEVEL_OFF, O_CNT = `LANE_CNT_OFF, O_CFG = `LANE_CFG_OFF,
                      O_TIN = `LANE_TIN_OFF, O_TOUT = `LANE_TOUT_OFF, O_SIGNAL = `LANE_SIGNAL_OFF,
                      O_RISK = `LANE_RISK_OFF, O_RATE = `LANE_RATE_OFF, O_POS = `LANE_POS_OFF, O_REJ = `LANE_REJ_OFF,
                      O_IRQ = `LANE_IRQ_OFF, O_IRQT = `LANE_IRQT_OFF;
    localparam [7:0]  O_START = `FEED_START_OFF, O_FSTATUS = `FEED_STATUS_OFF;
    localparam [7:0]  O_CLS_LO = `CLS_LO_OFF, O_CLS_HI = `CLS_HI_OFF, O_CLS_IGN = `CLS_IGN_OFF;

    // ---------------- core L: feed and class table ----------------
    wire [31:0] a0 = addr[31:0];
    wire feed_hit0 = en[0] && (a0[31:4] == FEED_BASE[31:4]);
    wire cls_hit0  = en[0] && (a0[31:4] == CLS_BASE[31:4]);
    wire feed_go   = wen[0] && feed_hit0 && (a0[3:0] == O_START[3:0]) && wdata[0];
    wire cls_wr    = wen[0] && cls_hit0 && (a0[3:0] == O_CLS_LO[3:0] || a0[3:0] == O_CLS_HI[3:0]);

    // ---------------- feed + classifier + 3 lanes ----------------
    wire [31:0] feed_rdata, cls_rdata, feed_status;
    wire [15:0] ign_cnt;
    wire [47:0] lane_cnt, bbp, bbq, bap, baq, last, ovf, miss, rd_px, rd_qty;
    wire [14:0] bid_n, ask_n;
    wire [11:0] q_count;
    wire [2:0]  updated;
    wire        m_running, m_done;
    wire [2:0]  book_clear;
    reg  [14:0] sym;                    // the stock each lane follows (5 bits each)
    reg  [2:0]  rd_side;                // LEVEL select of each lane: side bit...
    reg  [14:0] rd_idx;                 // ...and level (5 bits each)

    market_lanes #(.FEED_INIT(FEED_INIT), .DEPTH_L(DEPTH_L), .DEPTH_M(DEPTH_M), .DEPTH_H(DEPTH_H)) u_lanes (
        .clk(clk), .rst(rst),
        .reg_wen(wen[0] && feed_hit0), .reg_addr(a0[3:0]), .reg_wdata(wdata[31:0]), .reg_rdata(feed_rdata),
        .cls_wen(cls_wr), .cls_waddr(a0[2]), .cls_wdata(wdata[31:0]), .cls_raddr(a0[2]), .cls_rdata(cls_rdata),
        .ign_cnt(ign_cnt), .lane_cnt(lane_cnt),
        .clear(book_clear), .sym_sel(sym), .hold(3'b000), .q_count(q_count),
        .best_bid_px(bbp), .best_bid_qty(bbq), .best_ask_px(bap), .best_ask_qty(baq),
        .bid_n(bid_n), .ask_n(ask_n), .last_trade(last), .overflow_cnt(ovf), .missing_cnt(miss),
        .updated(updated), .rd_side(rd_side), .rd_idx(rd_idx), .rd_px(rd_px), .rd_qty(rd_qty),
        .running(m_running), .done(m_done), .feed_status(feed_status));

    // ---------------- lane L's EMA unit (Step 19) ----------------
    reg  [3:0]  ema_k;                  // IND write [3:0]
    wire [24:0] ema_avg;
    wire        ema_valid;
    ema_unit u_ema (
        .clk(clk), .rst(rst), .clear(book_clear[0]), .k(ema_k), .upd(updated[0]),
        .bid(bbp[15:0]), .ask(bap[15:0]), .avg(ema_avg), .valid(ema_valid));

    // ---------------- lane M's history + slope unit (Step 20) ----------------
    wire signed [24:0] mom_slope;
    wire [4:0]  mom_count;
    wire        mom_busy, mom_valid;
    mom_unit u_mom (
        .clk(clk), .rst(rst), .clear(book_clear[1]), .upd(updated[1]),
        .bid(bbp[31:16]), .ask(bap[31:16]),
        .slope(mom_slope), .count(mom_count), .busy(mom_busy), .valid(mom_valid));

    // lane H's jump detector outputs (the unit is below, after the lane ports)
    wire [15:0] jmp_t, jmp_step;
    wire [3:0]  jmp_n, jmp_cool;
    wire [7:0]  jmp_count;
    wire        jmp_cooling, jmp_jumped;
    reg         irq_pending, irq_enable;    // lane H's interrupt latch (Step 28)
    reg  [31:0] irq_t;                      // ... and when the last jump happened

    // ---------------- the three lane register blocks ----------------
    reg  [95:0] signal;                 // the last accepted decision of each lane (32 bits each)
    reg  [95:0] t_in, t_out;            // 32 bits per lane
    reg  [2:0]  changed;
    wire [2:0]  use_l;                  // lane i is driven by core L's bus (borrowed)
    wire [2:0]  p_hit, cfg_wr, lvl_wr, sig_wr, status_read, ind_wr, irq_wr;
    wire [95:0] p_wdata, l_rdata;
    wire [23:0] p_off;

    genvar g;
    generate
        for (g = 0; g < 3; g = g + 1) begin : lane
            wire        src_l = (g != 0) && owner_done[g];
            wire        p_en  = src_l ? en[0]        : en[g];
            wire        p_wen = src_l ? wen[0]       : wen[g];
            wire        p_ren = src_l ? ren[0]       : ren[g];
            wire        p_stb = src_l ? rd_strobe[0] : rd_strobe[g];
            wire [31:0] p_a   = src_l ? addr[31:0]   : addr[32*g +: 32];
            assign use_l[g] = src_l;
            assign p_hit[g] = p_en && (p_a[31:12] == 20'hF0000) && (p_a[11:8] == g + 1);
            assign p_off[8*g +: 8]    = p_a[7:0];
            assign p_wdata[32*g +: 32] = src_l ? wdata[31:0] : wdata[32*g +: 32];
            assign cfg_wr[g]      = p_hit[g] && p_wen && (p_a[7:0] == O_CFG);
            assign lvl_wr[g]      = p_hit[g] && p_wen && (p_a[7:0] == O_LEVEL);
            // a decision goes through the lane's risk checks (Step 22); only an accepted
            // one is stored and stamps TOUT (KILL and lane H's cool-down are rules there)
            wire        sig_try = p_hit[g] && p_wen && (p_a[7:0] == O_SIGNAL);
            wire        acc;
            wire [31:0] rk_risk, rk_rate;
            wire signed [15:0] rk_pos;
            wire [15:0] rk_rej;
            wire [5:0]  rk_reason, rk_now;
            wire        rk_order;
            risk_check #(.FULL(g == 2)) u_risk (
                .clk(clk), .rst(rst), .clear(feed_go),
                .sig_wr(sig_try), .wdata(p_wdata[32*g +: 32]),
                .bid(bbp[16*g +: 16]), .ask(bap[16*g +: 16]),
                .kill(kill), .cooling((g == 2) ? jmp_cooling : 1'b0),
                .risk_wr(p_hit[g] && p_wen && (p_a[7:0] == O_RISK)),
                .rate_wr(p_hit[g] && p_wen && (p_a[7:0] == O_RATE)),
                .cfg_wdata(p_wdata[32*g +: 32]),
                .is_order(rk_order), .accept(acc), .reasons(rk_now),
                .risk(rk_risk), .rate(rk_rate), .pos(rk_pos), .rejects(rk_rej), .last_reason(rk_reason));
            assign sig_wr[g]      = acc;
            assign status_read[g] = p_hit[g] && p_ren && p_stb && (p_a[7:0] == O_STATUS);
            assign ind_wr[g]      = p_hit[g] && p_wen && (p_a[7:0] == O_IND);
            assign irq_wr[g]      = p_hit[g] && p_wen && (p_a[7:0] == O_IRQ) && (g == 2);
            assign book_clear[g]  = feed_go || cfg_wr[g];

            reg [31:0] r;
            always @(*) begin
                case (p_a[7:0])
                    O_STATUS: r = {8'b0, 3'b0, ask_n[5*g +: 5], 3'b0, bid_n[5*g +: 5], 7'b0, changed[g]};
                    O_BID:    r = {16'b0, bbp[16*g +: 16]};
                    O_ASK:    r = {16'b0, bap[16*g +: 16]};
                    O_DEPTH:  r = {baq[16*g +: 16], bbq[16*g +: 16]};
                    O_IND:    r = (g == 0) ? {ema_valid, 2'b0, ema_k, ema_avg} :
                                  (g == 1) ? {mom_valid, mom_busy, mom_count, mom_slope} :
                                             {jmp_cooling, 3'b0, jmp_count, jmp_cool, jmp_step};
                    O_LAST:   r = {16'b0, last[16*g +: 16]};
                    O_LEVEL:  r = {rd_qty[16*g +: 16], rd_px[16*g +: 16]};
                    O_CNT:    r = {miss[16*g +: 16], ovf[16*g +: 16]};
                    O_CFG:    r = {27'b0, sym[5*g +: 5]};
                    O_TIN:    r = t_in[32*g +: 32];
                    O_TOUT:   r = t_out[32*g +: 32];
                    O_SIGNAL: r = signal[32*g +: 32];
                    O_RISK:   r = rk_risk;
                    O_RATE:   r = rk_rate;
                    O_POS:    r = {rk_rej, rk_pos};
                    O_REJ:    r = {26'b0, rk_reason};
                    O_IRQ:    r = (g == 2) ? {30'b0, irq_enable, irq_pending} : 32'h0;
                    O_IRQT:   r = (g == 2) ? irq_t : 32'h0;
                    default:  r = 32'h0;
                endcase
            end
            assign l_rdata[32*g +: 32] = p_hit[g] ? r : 32'h0;
        end
    endgenerate

    // ---------------- lane H's jump detector (Step 21) ----------------
    jump_unit u_jump (
        .clk(clk), .rst(rst), .clear(book_clear[2]), .upd(updated[2]),
        .bid(bbp[47:32]), .ask(bap[47:32]),
        .cfg_wr(ind_wr[2]), .cfg_t(p_wdata[64 +: 16]), .cfg_n(p_wdata[80 +: 4]),
        .t(jmp_t), .n(jmp_n), .step(jmp_step), .cool(jmp_cool), .count(jmp_count), .cooling(jmp_cooling),
        .jumped(jmp_jumped));

    // ---------------- lane H's interrupt latch (Step 28) ----------------
    // set by a jump, cleared by core H's handler (write bit0 = 1). The jump is assigned
    // after the write, so a jump on the clear's own edge wins (it must not be lost).
    always @(posedge clk) begin
        if (rst) begin
            irq_pending <= 1'b0; irq_enable <= 1'b0; irq_t <= 32'h0;
        end else begin
            if (irq_wr[2]) begin
                irq_enable <= p_wdata[64 + 1];
                if (p_wdata[64]) irq_pending <= 1'b0;
            end
            if (jmp_jumped) begin
                irq_pending <= 1'b1;
                irq_t       <= cycle[64 +: 32];          // same value as lane H's TIN on this edge
            end
        end
    end
    assign irq_h = irq_pending && irq_enable;

    integer l;
    always @(posedge clk) begin
        if (rst) begin
            sym <= 15'd0; changed <= 3'b000; rd_side <= 3'b000; rd_idx <= 15'd0; ema_k <= `EMA_K_RESET;
            signal <= 96'd0; t_in <= 96'd0; t_out <= 96'd0;
        end else begin
            if (ind_wr[0]) ema_k <= p_wdata[3:0];
            for (l = 0; l < 3; l = l + 1) begin
                if (cfg_wr[l]) sym[5*l +: 5] <= p_wdata[32*l +: 5];
                if (lvl_wr[l]) begin rd_side[l] <= p_wdata[32*l + 8]; rd_idx[5*l +: 5] <= p_wdata[32*l +: 5]; end
                if (sig_wr[l]) begin signal[32*l +: 32] <= p_wdata[32*l +: 32]; t_out[32*l +: 32] <= cycle[32*l +: 32]; end
                if (updated[l]) t_in[32*l +: 32] <= cycle[32*l +: 32];
                if (book_clear[l])         changed[l] <= 1'b0;
                else if (updated[l])       changed[l] <= 1'b1;   // a new change wins over a read
                else if (status_read[l])   changed[l] <= 1'b0;
            end
        end
    end

    assign stamp_in  = updated;
    assign stamp_out = sig_wr;

    // ---------------- read data and hit, per core ----------------
    // core L: feed, class table, lane L, and the lanes it borrows
    wire [31:0] cls_r = (a0[3:0] == O_CLS_IGN[3:0]) ? {16'b0, ign_cnt} :
                        (a0[3:0] == O_CLS_LO[3:0] || a0[3:0] == O_CLS_HI[3:0]) ? cls_rdata : 32'h0;
    wire [2:0] own0 = {use_l[2] & p_hit[2], use_l[1] & p_hit[1], p_hit[0]};
    assign hit[0] = feed_hit0 || cls_hit0 || (|own0);
    assign rdata[31:0] = feed_hit0 ? feed_rdata : cls_hit0 ? cls_r :
                         (l_rdata[31:0] | (use_l[1] ? l_rdata[63:32] : 32'h0) | (use_l[2] ? l_rdata[95:64] : 32'h0));
    // cores M and H: their own lane (unless lent to core L) and the feed STATUS
    generate
        for (g = 1; g < 3; g = g + 1) begin : other
            wire [31:0] a = addr[32*g +: 32];
            wire fs = en[g] && (a == FEED_BASE + {24'b0, O_FSTATUS});
            wire mine = p_hit[g] && !use_l[g];
            assign hit[g] = fs || mine;
            assign rdata[32*g +: 32] = fs ? feed_status : mine ? l_rdata[32*g +: 32] : 32'h0;
        end
    endgenerate
endmodule
