// ============================================================================
// mom_unit.v - lane M's price history and slope (Step 20)
//
// Lane M trades momentum: it follows the trend of the last prices. This unit keeps
// the last 16 middle prices of lane M's book and works out how steeply they rise
// or fall, so core M only has to read the answer.
//
// History: every time the book takes a message of its stock (upd) and both sides
// have a price, x = bid + ask (2 x the middle price) goes in at the new end and the
// oldest drops out. h[0] is the oldest, h[15] the newest.
//
// Slope: once 16 prices are in, every new price starts a multiply-accumulate run:
//     slope = sum over i = 0..15 of (2i - 15) * h[i]      (weights -15, -13, ... 13, 15)
// That is the least-squares slope of a straight line through the 16 points, times a
// constant (680), so no division is needed: a rising price gives a positive slope.
// One product per clock, through a register (the DSP48's own), then added:
//     edge E      a new price goes in: history shifts, the run starts (busy)
//     edge E+1+i  product i (i = 0..15)
//     edge E+2+i  ... added
//     edge E+17   slope = the whole sum, busy off, valid on
// A new price during a run starts a new run with the new history (the newest
// price wins; the slope shown is always the last finished one). |slope| is at most
// 64 x 2 x 131070 < 2^24, so 25 bits hold it.
//
// clear (feed START or a new stock for the lane) wins over a new price on the same
// edge: history, slope, busy and valid all 0.
//
// Python reference: model/mom_model.py.   Test: tb/lanes/tb_mom_unit.v
// ============================================================================
`timescale 1ns/1ps

module mom_unit (
    input  wire               clk,
    input  wire               rst,      // active high
    input  wire               clear,    // the lane's book is emptied on this edge
    input  wire               upd,      // the book took a message of its stock (order_book.updated)
    input  wire [15:0]        bid,      // best bid / ask right now (0 = side empty)
    input  wire [15:0]        ask,
    output reg  signed [24:0] slope,    // last finished slope
    output reg  [4:0]         count,    // prices in the history (0..16)
    output reg                busy,     // a slope is being worked out
    output reg                valid     // a slope has finished since the clear
);
    reg  [16:0] h [0:15];
    reg  [4:0]  step;                   // 0..16 while busy
    (* use_dsp = "yes" *) reg signed [24:0] prod;
    reg  signed [24:0] acc;

    wire        take = upd && (bid != 16'd0) && (ask != 16'd0);
    wire [16:0] x    = {1'b0, bid} + {1'b0, ask};
    wire [3:0]  i    = step[3:0];
    wire signed [5:0]  w   = {1'b0, i, 1'b0} - 6'sd15;    // 2i - 15
    wire signed [17:0] hv  = {1'b0, h[i]};

    integer j;
    always @(posedge clk) begin
        if (rst || clear) begin
            for (j = 0; j < 16; j = j + 1) h[j] <= 17'd0;
            count <= 5'd0; busy <= 1'b0; valid <= 1'b0; step <= 5'd0;
            slope <= 25'sd0; prod <= 25'sd0; acc <= 25'sd0;
        end else if (take) begin
            for (j = 0; j < 15; j = j + 1) h[j] <= h[j + 1];
            h[15] <= x;
            if (count != 5'd16) count <= count + 5'd1;
            busy <= (count >= 5'd15);    // full after this price: start a run
            step <= 5'd0; prod <= 25'sd0; acc <= 25'sd0;
        end else if (busy) begin
            if (step != 5'd16) prod <= w * hv;
            if (step != 5'd0)  acc  <= acc + prod;
            if (step == 5'd16) begin
                slope <= acc + prod;
                busy  <= 1'b0;
                valid <= 1'b1;
            end
            step <= step + 5'd1;
        end
    end
endmodule
