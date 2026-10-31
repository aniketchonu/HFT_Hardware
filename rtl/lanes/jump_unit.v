// ============================================================================
// jump_unit.v - lane H's price-jump detector and cool-down (Step 21)
//
// Lane H trades stocks that sit still and then jump. Right after a jump the book is
// thin and the price is still moving, so lane H should not trade for a while. This
// unit watches lane H's book and keeps that rule in hardware: it needs no help from
// the core (core H has no interrupts before Phase 3) and can't be forgotten.
//
// Every time the book takes a message of its stock (upd) and both sides have a
// price, with x = bid + ask (2 x the middle price):
//   - the first price after a clear is only remembered
//   - after that, step = |x - previous x| (16 bits, at most 65535 shown)
//       step > T: a jump. count + 1 (stops at 255), cool-down = N
//       else:     cool-down - 1 (if it isn't 0 already)
//     and x becomes the previous price
// While the cool-down isn't 0, `cooling` is 1 and market_regs ignores lane H's
// decisions (SIGNAL writes), like KILL does.
//
// T and N are set by a write (cfg_wr: cfg_t, cfg_n), take effect from the next edge
// (an update on the write's own edge still uses the old ones), and survive a clear.
// After reset T = 40 and N = 0: jumps are counted, but nothing is blocked until a
// program sets N (so programs written before Step 21 behave as before).
//
// clear (feed START or a new stock for the lane) wins over an update on the same
// edge: the previous price, step, cool-down and count go back to 0.
//
// jumped (Step 28) is 1 in the cycle whose edge records a jump (count goes up, the
// cool-down starts): lane H's interrupt latch in market_regs.v is set on that edge.
//
// Python reference: model/jump_model.py.   Test: tb/lanes/tb_jump_unit.v
// ============================================================================
`timescale 1ns/1ps
`include "mmio_map.vh"

module jump_unit (
    input  wire        clk,
    input  wire        rst,             // active high
    input  wire        clear,           // the lane's book is emptied on this edge
    input  wire        upd,             // the book took a message of its stock (order_book.updated)
    input  wire [15:0] bid,             // best bid / ask right now (0 = side empty)
    input  wire [15:0] ask,
    input  wire        cfg_wr,          // set T and N on this edge
    input  wire [15:0] cfg_t,
    input  wire [3:0]  cfg_n,
    output reg  [15:0] t,               // jump threshold (on bid + ask)
    output reg  [3:0]  n,               // cool-down length (book changes)
    output reg  [15:0] step,            // size of the last price change
    output reg  [3:0]  cool,            // book changes of cool-down left
    output reg  [7:0]  count,           // jumps seen (stops at 255)
    output wire        cooling,         // cool-down running: lane H's decisions are ignored
    output wire        jumped           // (Step 28) this edge records a jump
);
    reg         have;                   // a previous price is there
    reg  [16:0] prev;

    wire        take = upd && (bid != 16'd0) && (ask != 16'd0);
    wire [16:0] x    = {1'b0, bid} + {1'b0, ask};
    wire [16:0] d    = (x >= prev) ? x - prev : prev - x;
    wire [15:0] d16  = d[16] ? 16'hFFFF : d[15:0];
    wire        jump = (d > {1'b0, t});

    assign cooling = (cool != 4'd0);
    assign jumped  = !rst && !clear && take && have && jump;

    always @(posedge clk) begin
        if (rst) begin
            t <= `JUMP_T_RESET; n <= `JUMP_N_RESET;
        end else if (cfg_wr) begin
            t <= cfg_t; n <= cfg_n;
        end
        if (rst || clear) begin
            have <= 1'b0; prev <= 17'd0; step <= 16'd0; cool <= 4'd0; count <= 8'd0;
        end else if (take) begin
            have <= 1'b1;
            prev <= x;
            if (have) begin
                step <= d16;
                if (jump) begin
                    cool <= n;
                    if (count != 8'hFF) count <= count + 8'd1;
                end else if (cool != 4'd0) begin
                    cool <= cool - 4'd1;
                end
            end
        end
    end
endmodule
