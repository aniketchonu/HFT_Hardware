// ============================================================================
// classifier.v - which lane each stock goes to (HFT Step 12)
//
// A table of 32 x 2 bits, one entry per stock (symbol):
//   00 lane L (calm stocks)   01 lane M (trending)   10 lane H (jumpy)   11 ignore
// The table is written once at start-up and not changed while the feed runs:
// moving a live order book from one lane to another would be slow and easy to
// get wrong. After reset every stock is "ignore", so nothing reaches a lane
// until the table has been written.
//
// The table is two 32-bit registers (rtl/include/mmio_map.vh, CLASSIFIER block):
//   +0 CLS_LO  symbols 0-15,  symbol s at bits [2s+1:2s]
//   +4 CLS_HI  symbols 16-31, symbol s at bits [2(s-16)+1:2(s-16)]
// Step 13 connects them to the core's bus; until then the testbench writes them.
//
// Lookup is combinational: sym in, cls out, in the same cycle.
//
// Python reference: model/lanes_model.py (class_of).  Test: tb/feed/tb_classifier.v
// ============================================================================
`timescale 1ns/1ps
`include "mmio_map.vh"

module classifier (
    input  wire        clk,
    input  wire        rst,             // active high: every stock back to "ignore"

    input  wire        wen,             // one-cycle write
    input  wire        waddr,           // 0 CLS_LO, 1 CLS_HI
    input  wire [31:0] wdata,
    input  wire        raddr,           // 0 CLS_LO, 1 CLS_HI
    output wire [31:0] rdata,           // combinational from raddr

    input  wire [4:0]  sym,
    output wire [1:0]  cls
);
    reg [63:0] table_bits;              // symbol s at [2s+1:2s]

    always @(posedge clk) begin
        if (rst)
            table_bits <= {64{1'b1}};
        else if (wen) begin
            if (waddr) table_bits[63:32] <= wdata;
            else       table_bits[31:0]  <= wdata;
        end
    end

    assign rdata = raddr ? table_bits[63:32] : table_bits[31:0];
    assign cls   = table_bits[{sym, 1'b0} +: 2];
endmodule
