// ============================================================================
// ema_unit.v - lane L's running average of the middle price (Step 19)
//
// Lane L trades mean reversion: it compares the middle price with its recent
// average. This unit keeps that average in hardware, so the core only has to read
// it. Every time the lane's book takes a message of its stock (upd) and both sides
// have a price, it does, in one clock edge:
//
//     x   = (bid + ask) << 8          2 x the middle price, with 8 fraction bits
//     avg = x                         the first time after a clear
//     avg = avg + ((x - avg) >>> k)   after that (k = 0..15: bigger k, slower average)
//
// ">>>" is an arithmetic shift, so a falling price is rounded down like a rising
// one is (Python: (x - avg) >> k gives the same). x and avg are both below 2^25, and
// the new avg always lies between them, so 25 bits are enough.
//
// clear (feed START or a new stock for the lane) wins over an update on the same
// edge: avg 0, valid 0. The output is a register: the new avg can be read one edge
// after the book change, the same edge the lane's STATUS bit0 and TIN show it.
//
// Python reference: model/ema_model.py.   Test: tb/lanes/tb_ema_unit.v
// ============================================================================
`timescale 1ns/1ps

module ema_unit (
    input  wire        clk,
    input  wire        rst,             // active high
    input  wire        clear,           // the lane's book is emptied on this edge
    input  wire [3:0]  k,               // how slowly the average follows (0 = no averaging)
    input  wire        upd,             // the book took a message of its stock (order_book.updated)
    input  wire [15:0] bid,             // best bid / ask right now (0 = side empty)
    input  wire [15:0] ask,
    output reg  [24:0] avg,             // average of (bid + ask), x 256
    output reg         valid            // avg holds a value (at least one update since the clear)
);
    wire [16:0]        sum  = {1'b0, bid} + {1'b0, ask};
    wire [24:0]        x    = {sum, 8'b0};
    wire signed [25:0] diff = $signed({1'b0, x}) - $signed({1'b0, avg});
    wire signed [25:0] step = diff >>> k;
    wire               take = upd && (bid != 16'd0) && (ask != 16'd0);

    always @(posedge clk) begin
        if (rst || clear) begin
            avg <= 25'd0;
            valid <= 1'b0;
        end else if (take) begin
            avg <= valid ? avg + step[24:0] : x;
            valid <= 1'b1;
        end
    end
endmodule
