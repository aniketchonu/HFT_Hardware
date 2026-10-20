// ============================================================================
// risk_check.v - the risk checks on one lane's decisions (Step 22)
//
// Every decision a core writes to its lane's SIGNAL register goes through here in
// the same clock cycle. A decision that breaks a rule is rejected: it isn't stored,
// TOUT isn't stamped, and the reject is counted. The rules can't be skipped by a
// program, and every limit is 0 = off after reset.
//
// A decision (SIGNAL write):
//     [1:0]  side: 1 buy, 2 sell          (anything else: not a decision, ignored)
//     [7:2]  must be 0                    (else not a decision, ignored)
//     [15:8] quantity, 0 = 1
//     [31:16] price, 0 = the best price (the ask for a buy, the bid for a sell)
// So writing just 1 or 2 is one share at the best price, as before Step 22.
//
// Rules (a reason bit each, all checked at once):
//   bit0 position  (every lane) RISK [7:0] = L: |position after the order| <= L
//   bit1 size      (FULL only)  RISK [15:8] = Q: quantity <= Q
//   bit2 band      (FULL only)  RISK [31:16] = B: |price - middle price| <= B, i.e.
//                               |2 x price - (bid + ask)| <= 2 x B; with a side of the
//                               book empty there is no middle price: rejected
//   bit3 rate      (FULL only)  RATE [7:0] = S tokens, RATE [31:16] = P: a token comes
//                               back every P cycles (P 0 or 1: every cycle), up to S;
//                               a decision needs a token and uses one
//   bit4 kill      (every lane) the mailbox KILL is set
//   bit5 cooling   (lane H)     the jump detector's cool-down runs (rtl/lanes/jump_unit.v)
// A rule whose limit is 0 is off. Lanes L and M are built with FULL = 0 (position
// limit and kill only, as in the design); lane H with FULL = 1.
//
// State: position (signed, +quantity for a buy, -quantity for a sell, held within
// +-32767), rejects (stops at 65535), the reasons of the last reject, the tokens.
// clear (feed START) wins over a decision on the same edge: position, rejects and
// reasons 0, the tokens back to S. A RATE write also fills the tokens to the new S.
// The limits themselves stay until written.
//
// Python reference: model/risk_model.py.   Test: tb/lanes/tb_risk_check.v
// ============================================================================
`timescale 1ns/1ps

module risk_check #(
    parameter FULL = 0
) (
    input  wire               clk,
    input  wire               rst,          // active high
    input  wire               clear,        // feed START on this edge
    input  wire               sig_wr,       // a SIGNAL write on this edge
    input  wire [31:0]        wdata,        // ... and its value
    input  wire [15:0]        bid,          // the lane's best bid / ask right now (0 = empty)
    input  wire [15:0]        ask,
    input  wire               kill,
    input  wire               cooling,
    input  wire               risk_wr,      // RISK / RATE written on this edge
    input  wire               rate_wr,
    input  wire [31:0]        cfg_wdata,
    output wire               is_order,     // the write is a decision (side 1 / 2, [7:2] 0)
    output wire               accept,       // ... and it passes every rule
    output wire [5:0]         reasons,      // the rules it breaks (when it's a decision)
    output wire [31:0]        risk,
    output wire [31:0]        rate,
    output reg  signed [15:0] pos,
    output reg  [15:0]        rejects,
    output reg  [5:0]         last_reason
);
    reg  [31:0] risk_r, rate_r;
    reg  [7:0]  tokens;
    reg  [15:0] cnt;

    assign risk = risk_r;
    assign rate = FULL ? rate_r : 32'h0;

    // ---- the decision ----
    wire [1:0]  side = wdata[1:0];
    wire        buy  = (side == 2'd1);
    assign is_order  = (side == 2'd1 || side == 2'd2) && (wdata[7:2] == 6'd0);
    wire [7:0]  q    = (wdata[15:8] == 8'd0) ? 8'd1 : wdata[15:8];
    wire [15:0] px   = (wdata[31:16] != 16'd0) ? wdata[31:16] : (buy ? ask : bid);

    // ---- position ----
    wire signed [16:0] p17    = {pos[15], pos};
    wire signed [16:0] q17    = {9'd0, q};
    wire signed [16:0] newpos = buy ? p17 + q17 : p17 - q17;
    wire signed [16:0] lim    = {9'd0, risk_r[7:0]};
    wire r_pos  = (risk_r[7:0] != 8'd0) && (newpos > lim || newpos < -lim);

    // ---- size, band, rate (lane H) ----
    wire [7:0]  maxq  = risk_r[15:8];
    wire [15:0] band  = risk_r[31:16];
    wire [17:0] px2   = {1'b0, px, 1'b0};
    wire [17:0] mid2  = {2'b0, bid} + {2'b0, ask};
    wire [17:0] dist  = (px2 >= mid2) ? px2 - mid2 : mid2 - px2;
    wire [7:0]  size  = rate_r[7:0];
    wire [15:0] per   = rate_r[31:16];
    wire r_size = FULL && (maxq != 8'd0) && (q > maxq);
    wire r_band = FULL && (band != 16'd0) && (bid == 16'd0 || ask == 16'd0 || dist > {1'b0, band, 1'b0});
    wire r_rate = FULL && (size != 8'd0) && (tokens == 8'd0);

    assign reasons = {cooling, kill, r_rate, r_band, r_size, r_pos};
    assign accept  = sig_wr && is_order && (reasons == 6'd0);
    wire   reject  = sig_wr && is_order && (reasons != 6'd0);

    // ---- token bucket ----
    wire        tick = (per == 16'd0) || (cnt >= per - 16'd1);
    wire [7:0]  t1   = tokens - ((accept && size != 8'd0) ? 8'd1 : 8'd0);
    wire [7:0]  t2   = (tick && t1 < size) ? t1 + 8'd1 : t1;

    always @(posedge clk) begin
        if (rst) begin
            risk_r <= 32'h0; rate_r <= 32'h0;
        end else begin
            if (risk_wr) risk_r <= FULL ? cfg_wdata : {24'h0, cfg_wdata[7:0]};
            if (rate_wr && FULL) rate_r <= cfg_wdata;
        end
        if (rst || clear) begin
            pos <= 16'sd0; rejects <= 16'd0; last_reason <= 6'd0;
        end else if (accept) begin
            pos <= (newpos > 17'sd32767) ? 16'sd32767 : (newpos < -17'sd32767) ? -16'sd32767 : newpos[15:0];
        end else if (reject) begin
            if (rejects != 16'hFFFF) rejects <= rejects + 16'd1;
            last_reason <= reasons;
        end
        if (rst) begin
            tokens <= 8'd0; cnt <= 16'd0;
        end else if (clear || (rate_wr && FULL)) begin
            tokens <= (rate_wr && FULL) ? cfg_wdata[7:0] : size;
            cnt <= 16'd0;
        end else begin
            tokens <= t2;
            cnt <= tick ? 16'd0 : cnt + 16'd1;
        end
    end
endmodule
