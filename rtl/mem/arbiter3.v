// ============================================================================
// arbiter3.v - decides which of three cores gets a shared resource this cycle
//              (HFT Step 14)
//
// Each cycle every core may ask (req). Exactly one asking core is granted:
//   1. the core that has been waiting longest comes first (2 cycles, then 1, then 0)
//   2. among equals, the fixed priority H > L > M   (index 0 = L, 1 = M, 2 = H)
// The others are told to wait (wait_o = req & ~grant): their pipeline freezes for
// this cycle and they ask again next cycle. Rule 1 means nobody waits for ever:
// a core waits at most 2 cycles in a row. (A first version only put "waited last
// cycle" first; with all three asking every cycle, H and L then took turns and M
// never got in. tb_arbiter3 A3 found it.)
//
// The decision is combinational (grant in the same cycle as req); only how long
// each core has been waiting is a register.
//
// Python reference: model/multi_iss.py (the same two rules).  Test: tb/mem/tb_arbiter3.v
// ============================================================================
`timescale 1ns/1ps

module arbiter3 (
    input  wire       clk,
    input  wire       rst,              // active high
    input  wire [2:0] req,              // [0] L, [1] M, [2] H
    output reg  [2:0] grant,            // one-hot (or 0 when nobody asks)
    output wire [2:0] wait_o            // asked, not granted: freeze this cycle
);
    reg  [2:0] waited1, waited2;        // has waited 1 / 2 cycles in a row
    wire [2:0] long2 = req & waited2;
    wire [2:0] long1 = req & waited1;
    wire [2:0] pool  = (|long2) ? long2 : (|long1) ? long1 : req;

    always @(*) begin
        if (pool[2])      grant = 3'b100;   // H
        else if (pool[0]) grant = 3'b001;   // L
        else if (pool[1]) grant = 3'b010;   // M
        else              grant = 3'b000;
    end

    assign wait_o = req & ~grant;

    always @(posedge clk) begin
        if (rst) begin
            waited1 <= 3'b000; waited2 <= 3'b000;
        end else begin
            waited1 <= wait_o & ~waited1 & ~waited2;                   // first cycle of waiting
            waited2 <= wait_o & (waited1 | waited2);                   // second (or more)
        end
    end
endmodule
