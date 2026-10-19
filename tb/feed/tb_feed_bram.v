// ============================================================================
// tb_feed_bram.v - tests rtl/feed/feed_bram.v (the 1024 x 64 feed memory)
//
// WHY: every market message the order book ever sees comes out of this memory.
// A wrong word, an off-by-one address or a read that is one cycle late would
// feed the book a different market than the one the Python model expects.
//
// A copy of the memory contents (tb/vectors/feed_test/feed.hex, the feed the
// feed_unit test plays) lives in this testbench; the memory is filled with the
// same file through the hierarchy.
//
// Tests:
//   T1 right after power-up rdata is 0
//   T2 read latency is exactly 1 cycle: rdata keeps its old value until the edge,
//      and shows the new address's word right after it
//   T3 every one of the 1024 addresses, in order, back to back
//   T4 re = 0 holds rdata while the address changes (a message can wait)
//   T5 5,000 random cycles (fixed seed), random address and re, checked every cycle
//
// Run:  python scripts/run_tests.py feed_bram
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_feed_bram;
    localparam T = 10, DEPTH = 1024, AW = 10;

    reg clk = 0;
    always #(T/2) clk = ~clk;

    reg           re = 0;
    reg  [AW-1:0] raddr = 0;
    wire [63:0]   rdata;

    feed_bram #(.DEPTH(DEPTH), .AW(AW)) dut (.clk(clk), .re(re), .raddr(raddr), .rdata(rdata));

    reg [63:0] model [0:DEPTH-1];
    reg [63:0] want, before;
    reg [8*512-1:0] vec_dir, fname;
    integer errors = 0, i, seed = 4242, checks = 0, nonzero = 0;

    task fail(input [8*48-1:0] msg);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("FAIL %0s: raddr=%0d got %h want %h (t=%0t)", msg, raddr, rdata, want, $time);
        end
    endtask

    initial begin
        #(T * 200_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        for (i = 0; i < DEPTH; i = i + 1) model[i] = 64'h0;
        $sformat(fname, "%0s/feed_test/feed.hex", vec_dir);
        $readmemh(fname, model);
        for (i = 0; i < DEPTH; i = i + 1) begin
            dut.mem[i] = model[i];
            if (model[i] != 64'h0) nonzero = nonzero + 1;
        end
        if (nonzero < 1000) begin
            want = 0; fail("feed.hex missing or short (run model/gen_feed_vectors.py)");
        end

        // T1
        #1;
        want = 64'h0;
        if (rdata !== 64'h0) fail("T1 rdata not 0 after power-up");

        // T2: exactly one cycle
        @(negedge clk); re = 1; raddr = 10'd5;
        before = rdata;
        @(posedge clk); #0.1;              // just after the edge
        want = model[5];
        if (rdata !== want) fail("T2 word not there right after the edge");
        @(negedge clk); raddr = 10'd6;
        #(T/2 - 1);                        // just before the next edge: still the old word
        if (rdata !== want) fail("T2 rdata changed before the edge");

        // T3: every address back to back
        for (i = 0; i < DEPTH; i = i + 1) begin
            @(negedge clk); re = 1; raddr = i;
            @(posedge clk); #0.1;
            want = model[i];
            checks = checks + 1;
            if (rdata !== want) fail("T3 wrong word");
        end

        // T4: re = 0 holds
        @(negedge clk); re = 1; raddr = 10'd100;
        @(negedge clk); want = model[100];
        re = 0;
        for (i = 0; i < 50; i = i + 1) begin
            raddr = $random(seed);
            @(negedge clk);
            checks = checks + 1;
            if (rdata !== want) fail("T4 rdata changed with re = 0");
        end

        // T5: random
        for (i = 0; i < 5000; i = i + 1) begin
            re = $random(seed);
            raddr = $random(seed);
            if (re) want = model[raddr];
            @(negedge clk);
            checks = checks + 1;
            if (rdata !== want) fail("T5 random read");
        end

        $display("%0d checks, %0d errors", checks, errors);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
