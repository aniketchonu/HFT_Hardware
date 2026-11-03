// ============================================================================
// tb_seg7_pages.v - tests rtl/periph/seg7_pages.v (the 8-digit display, seg_demo)
//
// WHY: the display is what the prof looks at. A digit in the wrong place, a page
// that doesn't follow the switches, a segment the wrong way round (the board's pins
// are active low) or a write landing on the wrong page would show the wrong number,
// and no UART check would notice.
//
// Checks (SCAN_BITS = 2 here: each digit lit for 4 clocks; the board uses 15):
//   G1 after reset: every page reads 0, all segments off, exactly one digit on
//   G2 all 16 words written and read back (different values); a write with en or wen
//      low, or just outside the range (0x7C, 0xC0), changes nothing; reads outside
//      the range give 0
//   G3 for every switch setting: the pins show that page, digit 0 (the rightmost,
//      AN0) = bits [7:0] of the page's first word ... digit 7 (AN7) = bits [31:24]
//      of its second; segments active low; the digits light in order 0..7, each for
//      exactly 2^SCAN_BITS clocks, exactly one at a time
//   G4 a new switch setting shows on the pins 3 clocks later (2 sync flip-flops +
//      the output register), not sooner
//   G5 reset blanks every page again
//
// Run:  python scripts/run_tests.py seg7
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps
`include "mmio_map.vh"

module tb_seg7_pages;
    localparam T = 10, SB = 2;
    reg clk = 0, rst = 1;
    always #(T/2) clk = ~clk;

    reg         en = 0, wen = 0;
    reg  [31:0] addr = 0, wdata = 0;
    reg  [2:0]  sw = 0;
    wire [31:0] rdata;
    wire [7:0]  seg_n, an_n;

    seg7_pages #(.SCAN_BITS(SB)) dut (.clk(clk), .rst(rst), .en(en), .wen(wen), .addr(addr), .wdata(wdata),
                                      .rdata(rdata), .sw(sw), .seg_n(seg_n), .an_n(an_n));

    localparam [31:0] BASE = `ADDR_SEG;
    integer errors = 0, i, p, d, n, run, last_d;
    reg [31:0] v, want [0:15];

    task fail(input [8*64-1:0] msg);
        begin
            errors = errors + 1;
            if (errors <= 12) $display("FAIL %0s (t=%0t)", msg, $time);
        end
    endtask

    task wr(input [31:0] a, input [31:0] dta, input e, input w);
        begin
            @(negedge clk); en = e; wen = w; addr = a; wdata = dta;
            @(negedge clk); en = 0; wen = 0;
        end
    endtask

    task rd(input [31:0] a, output [31:0] dta);
        begin
            @(negedge clk); en = 1; addr = a;
            #1 dta = rdata;
            @(negedge clk); en = 0;
        end
    endtask

    function integer onehot_digit(input [7:0] an);   // which digit is on, -1 if not exactly one
        integer k, c;
        begin
            onehot_digit = -1; c = 0;
            for (k = 0; k < 8; k = k + 1) if (!an[k]) begin onehot_digit = k; c = c + 1; end
            if (c != 1) onehot_digit = -1;
        end
    endfunction

    // the whole display for page p: 2 scans, every clock
    task check_page(input integer pg);
        begin
            n = 0; run = 0; last_d = -1;
            for (i = 0; i < 16 * (1 << SB); i = i + 1) begin
                @(negedge clk);
                d = onehot_digit(an_n);
                if (d < 0) fail("G3 not exactly one digit on");
                else begin
                    if (seg_n !== ~want[2 * pg + d / 4][8 * (d % 4) +: 8]) begin
                        if (errors < 12) $display("  page %0d digit %0d: segments %b, want %b", pg, d, ~seg_n,
                                                  want[2 * pg + d / 4][8 * (d % 4) +: 8]);
                        fail("G3 wrong segments");
                    end
                    if (d == last_d) run = run + 1;
                    else begin
                        if (last_d >= 0 && d != (last_d + 1) % 8) fail("G3 digits not lit in order");
                        if (last_d >= 0 && n > 0 && run != (1 << SB)) fail("G3 a digit not lit for 2^SCAN_BITS clocks");
                        if (last_d >= 0) n = n + 1;
                        run = 1; last_d = d;
                    end
                end
            end
            if (n < 8) fail("G3 the scan didn't go round");
        end
    endtask

    initial begin
        repeat (3) @(negedge clk);
        rst = 0;
        // G1
        for (p = 0; p < 16; p = p + 1) begin rd(BASE + 4 * p, v); if (v !== 0) fail("G1 page not 0 after reset"); end
        for (i = 0; i < 40; i = i + 1) begin
            @(negedge clk);
            if (seg_n !== 8'hFF) fail("G1 a segment lit after reset");
            if (onehot_digit(an_n) < 0) fail("G1 not exactly one digit on");
        end
        // G2
        for (p = 0; p < 16; p = p + 1) begin
            want[p] = 32'h0102_0408 * (p + 1) ^ {p[3:0], 4'h5, p[3:0], 4'hA, 16'h3C69};
            wr(BASE + 4 * p, want[p], 1'b1, 1'b1);
        end
        wr(BASE + 4, 32'hDEAD_BEEF, 1'b0, 1'b1);           // en low
        wr(BASE + 8, 32'hDEAD_BEEF, 1'b1, 1'b0);           // wen low
        wr(BASE - 4, 32'hDEAD_BEEF, 1'b1, 1'b1);           // 0x7C: not ours
        wr(BASE + 64, 32'hDEAD_BEEF, 1'b1, 1'b1);          // 0xC0: not ours
        for (p = 0; p < 16; p = p + 1) begin
            rd(BASE + 4 * p, v);
            if (v !== want[p]) begin $display("  word %0d: %h, want %h", p, v, want[p]); fail("G2 read back"); end
        end
        rd(BASE - 4, v);  if (v !== 0) fail("G2 0x7C answered");
        rd(BASE + 64, v); if (v !== 0) fail("G2 0xC0 answered");
        // G3
        for (p = 0; p < 8; p = p + 1) begin
            sw = p;
            repeat (8) @(negedge clk);
            check_page(p);
        end
        // G4: from page 7 to page 2; digit 0's segments differ on these pages
        sw = 3'd7;
        repeat (40) @(negedge clk);
        while (an_n !== 8'hFE) @(negedge clk);              // digit 0 on, it stays on for 4 clocks
        sw = 3'd2;
        for (i = 1; i <= 3; i = i + 1) begin
            @(negedge clk);
            if (i < 3 && an_n == 8'hFE && seg_n !== ~want[14][7:0]) fail("G4 new page shown too soon");
            if (i == 3 && (an_n !== 8'hFE || seg_n !== ~want[4][7:0])) fail("G4 new page not shown after 3 clocks");
        end
        if (want[14][7:0] == want[4][7:0]) fail("G4 test data: digit 0 the same on both pages");
        // G5
        @(negedge clk); rst = 1; @(negedge clk); @(negedge clk); rst = 0;
        for (p = 0; p < 16; p = p + 1) begin rd(BASE + 4 * p, v); if (v !== 0) fail("G5 page not blank after reset"); end

        if (errors == 0) $display("ok   seg7_pages: 16 words, 8 pages shown digit by digit, switch timing, reset");
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
