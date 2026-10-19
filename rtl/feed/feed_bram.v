// ============================================================================
// feed_bram.v - the feed memory: 1024 market messages of 64 bits (HFT Step 8)
//
// Holds a whole test feed, made by model/feed_gen.py (feed.hex, one 64-bit
// message per line). On the board the file is baked into the block RAM by the
// bitstream (INIT_FILE); in simulation the testbench can also fill mem[] itself.
//
//   raddr, re -> rdata   1-cycle registered read: rdata = mem[raddr] from the
//                        last edge where re was 1. With re = 0 rdata holds its
//                        value, so a message can wait while the parser is busy.
//
// 1024 x 64 bits = 64 Kbit: Vivado should map this to 2 x RAMB36 (each 1024 x 36,
// side by side). No write port: the feed is fixed per bitstream.
// Test: tb/feed/tb_feed_bram.v
// ============================================================================
`timescale 1ns/1ps

module feed_bram #(
    parameter DEPTH     = 1024,
    parameter AW        = 10,
    parameter INIT_FILE = ""
) (
    input  wire          clk,
    input  wire          re,
    input  wire [AW-1:0] raddr,
    output reg  [63:0]   rdata
);
    (* ram_style = "block" *) reg [63:0] mem [0:DEPTH-1];

    integer i;
    initial begin
        for (i = 0; i < DEPTH; i = i + 1) mem[i] = 64'h0;
        if (INIT_FILE != "") $readmemh(INIT_FILE, mem);
        rdata = 64'h0;
    end

    always @(posedge clk) begin
        if (re) rdata <= mem[raddr];
    end
endmodule
