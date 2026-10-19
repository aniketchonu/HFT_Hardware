// ============================================================================
// tb_classifier.v - tests rtl/feed/classifier.v (the 32 x 2-bit class table)
//
// WHY: one wrong bit in the table sends a stock to the wrong lane, where its
// messages land in the wrong order book. Every symbol is looked up after every
// write, against a copy of the table kept here.
//
// Tests:
//   C1 after reset: both words read 0xFFFFFFFF and every symbol is "ignore" (3)
//   C2 each symbol set alone to L, M, H in turn (all others ignore): only that
//      symbol changes, in the right word and at the right bits
//   C3 2,000 random writes (random word, random value): read-back and all 32
//      lookups equal the copy after every write
//   C4 a write to one word leaves the other alone; no write -> no change
//   C5 reset in the middle: back to all ignore
//
// Run:  python scripts/run_tests.py classifier
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_classifier;
    localparam T = 10;

    reg clk = 0;
    always #(T/2) clk = ~clk;

    reg         rst = 1, wen = 0, waddr = 0, raddr = 0;
    reg  [31:0] wdata = 0;
    reg  [4:0]  sym = 0;
    wire [31:0] rdata;
    wire [1:0]  cls;

    classifier dut (.clk(clk), .rst(rst), .wen(wen), .waddr(waddr), .wdata(wdata),
                    .raddr(raddr), .rdata(rdata), .sym(sym), .cls(cls));

    reg [63:0] model;
    integer errors = 0, i, s, c, seed = 12;

    task wr(input a, input [31:0] v);
        begin
            @(negedge clk); wen = 1; waddr = a; wdata = v;
            @(negedge clk); wen = 0;
            if (a) model[63:32] = v; else model[31:0] = v;
        end
    endtask

    // compare read-back and every symbol's class with the model
    task check_all(input [8*40-1:0] what);
        integer e;
        begin
            e = 0;
            raddr = 0; #1; if (rdata !== model[31:0])  e = e + 1;
            raddr = 1; #1; if (rdata !== model[63:32]) e = e + 1;
            for (s = 0; s < 32; s = s + 1) begin
                sym = s; #1;
                if (cls !== model[2*s +: 2]) begin
                    e = e + 1;
                    if (errors < 6) $display("  symbol %0d: class %0d, want %0d", s, cls, model[2*s +: 2]);
                end
            end
            if (e) begin
                errors = errors + 1;
                if (errors <= 6) $display("FAIL %0s", what);
            end
        end
    endtask

    initial begin
        model = {64{1'b1}};
        repeat (2) @(negedge clk);
        rst = 0;
        // C1
        check_all("C1 after reset not all ignore");
        // C2
        for (s = 0; s < 32; s = s + 1)
            for (c = 0; c < 3; c = c + 1) begin
                model = {64{1'b1}};
                model[2*s +: 2] = c;
                wr(0, model[31:0]); wr(1, model[63:32]);
                check_all("C2 one symbol set");
            end
        // C3
        for (i = 0; i < 2000; i = i + 1) begin
            wr($random(seed) & 1, $random(seed));
            check_all("C3 random write");
        end
        // C4
        model[31:0] = 32'h0;  wr(0, 32'h0);
        model[63:32] = 32'h5555_AAAA; wr(1, 32'h5555_AAAA);
        repeat (5) @(negedge clk);
        check_all("C4 a word changed without a write");
        wr(0, 32'hFFFF_0000);
        if (model[63:32] !== 32'h5555_AAAA) errors = errors + 1;
        check_all("C4 writing LO changed HI");
        // C5
        @(negedge clk); rst = 1; @(negedge clk); rst = 0;
        model = {64{1'b1}};
        check_all("C5 reset did not go back to all ignore");

        if (errors == 0) $display("ok   classifier: reset, each symbol alone, 2000 random writes, word separation, reset");
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
