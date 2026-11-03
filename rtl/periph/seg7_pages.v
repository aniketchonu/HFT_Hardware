`timescale 1ns/1ps
// ============================================================================
// seg7_pages.v - the board's 8-digit 7-segment display, as 8 "pages" that core L
//                fills and the switches pick (seg_demo)
//
// Core L writes what each page shows; the switches SW[2:0] choose which page is on
// the display (page number = SW[2:0]). The core doesn't have to stay running: the
// pages keep what was written until reset, so after a program has finished you can
// flip the switches and look at its results (seg_demo: C cycles / hardware cycles /
// speed-up).
//
//   0xF000_0080 + 8p      page p, digits 3..0 (W / R)   [7:0] digit 0 (the rightmost) ... [31:24] digit 3
//   0xF000_0080 + 8p + 4  page p, digits 7..4 (W / R)   [7:0] digit 4 ... [31:24] digit 7 (the leftmost)
//                         p = 0..7. Word stores only (sw).
// A digit is one byte: bit 0..6 = segments a..g, bit 7 = the dot; 1 = lit. The C
// font is in sw/lib/seg7.h. After reset every page is blank (all 0).
//
// Only core L's bus is connected (hft_soc.v). Reads give the page back, so a
// program (and the tests) can check what it wrote. Reads have no side effect.
//
// Display: the digits are lit one at a time, each for 2^SCAN_BITS clocks
// (2^15 = 655 us at 50 MHz, the whole display 190 times a second: no flicker).
// The board's segment and digit pins are active low (seg_n, an_n). The switches
// go through two flip-flops (they come from outside the clock domain); a bouncing
// switch only shows the old page for a few microseconds, so no debouncer.
//
// Test: tb/periph/tb_seg7_pages.v
// ============================================================================
`include "mmio_map.vh"

module seg7_pages #(
    parameter SCAN_BITS = 15
) (
    input  wire        clk,
    input  wire        rst,                 // active high
    // core L's MMIO bus
    input  wire        en,
    input  wire        wen,
    input  wire [31:0] addr,
    input  wire [31:0] wdata,
    output wire [31:0] rdata,
    // the board
    input  wire [2:0]  sw,                  // which page is shown
    output reg  [7:0]  seg_n,               // {DP, CG, CF, CE, CD, CC, CB, CA}, 0 = lit
    output reg  [7:0]  an_n                 // digit 7 .. 0, 0 = this digit is on
);
    // ---------------- the pages ----------------
    // word w = 2p + (0: digits 3..0, 1: digits 7..4)
    wire        hit  = en && (addr[31:6] == `ADDR_SEG >> 6);
    wire [3:0]  w    = addr[5:2];
    reg  [31:0] pages [0:15];
    integer i;

    always @(posedge clk) begin
        if (rst) begin
            for (i = 0; i < 16; i = i + 1) pages[i] <= 32'h0;
        end else if (hit && wen) begin
            pages[w] <= wdata;
        end
    end
    assign rdata = hit ? pages[w] : 32'h0;

    // ---------------- switches: 2 flip-flops ----------------
    reg [2:0] sw_m, sw_s;
    always @(posedge clk) begin
        if (rst) begin sw_m <= 3'd0; sw_s <= 3'd0; end
        else     begin sw_m <= sw;   sw_s <= sw_m; end
    end

    // ---------------- scanning: one digit at a time ----------------
    reg  [SCAN_BITS+2:0] scan;
    wire [2:0]  d    = scan[SCAN_BITS+2:SCAN_BITS];       // the digit lit now
    wire [63:0] shown = {pages[{sw_s, 1'b1}], pages[{sw_s, 1'b0}]};
    always @(posedge clk) begin
        if (rst) begin
            scan <= 0; seg_n <= 8'hFF; an_n <= 8'hFF;
        end else begin
            scan  <= scan + 1'b1;
            seg_n <= ~shown[8*d +: 8];
            an_n  <= ~(8'b1 << d);
        end
    end
endmodule
