// ============================================================================
// tb_mom_unit.v - tests rtl/lanes/mom_unit.v (lane M's history and slope, Step 20)
//
// WHY: core M's momentum decisions in Phase 2 come straight from this slope. A
// history that drops the wrong price, a weight with the wrong sign, a sum that
// finishes a cycle early (before the last product is in), a run that isn't
// restarted by a new price, or a clear that loses to a new price would all give a
// wrong trend, and nothing else in the chip would notice.
//
// The inputs and the answers come from model/mom_model.py (gen_mom_vectors.py):
// 30,000 clock edges, each with clear / upd / bid / ask and what slope, count, busy
// and valid must be after the edge.
//
// Checks:
//   P1 after reset: everything 0
//   P2 every edge: slope, count, busy and valid equal the Python model (filling up,
//      rise, fall, flat, the widest prices, restarts, quiet stretches, empty sides,
//      clears)
//   P3 the run covers what it should: finished slopes of both signs, restarts, clears
//   P4 the steady rise gives a positive slope and the fall a negative one
//
// Run:  python scripts/run_tests.py mom_unit
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_mom_unit;
    localparam T = 10;
    reg clk = 0, rst = 1;
    always #(T/2) clk = ~clk;

    reg         clear = 0, upd = 0;
    reg  [15:0] bid = 0, ask = 0;
    wire signed [24:0] slope;
    wire [4:0]  count;
    wire        busy, valid;

    mom_unit dut (.clk(clk), .rst(rst), .clear(clear), .upd(upd), .bid(bid), .ask(ask),
                  .slope(slope), .count(count), .busy(busy), .valid(valid));

    integer errors = 0, n = 0, r, fd, n_pos = 0, n_neg = 0, n_restart = 0, n_clear = 0, first_pos = 0, first_neg = 0;
    integer v_clear, v_upd, v_bid, v_ask, v_slope, v_count, v_busy, v_valid;
    reg was_busy = 0;
    reg signed [24:0] prev_slope = 0;
    reg [8*256-1:0] vec_dir, fname;

    task fail(input [8*64-1:0] msg);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("FAIL %0s (edge %0d: slope %h count %0d busy %b valid %b, want %h %0d %0d %0d)",
                                       msg, n, slope, count, busy, valid, v_slope, v_count, v_busy, v_valid);
        end
    endtask

    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        $sformat(fname, "%0s/mom/mom_vec.txt", vec_dir);
        fd = $fopen(fname, "r");
        if (fd == 0) begin
            $display("FAIL cannot open %0s (run python model/gen_mom_vectors.py)", fname);
            $display("TEST FAILED");
            $finish;
        end
        repeat (2) @(negedge clk);
        rst = 0;
        // P1
        if (slope !== 0 || count !== 0 || busy !== 0 || valid !== 0) fail("P1 not empty after reset");
        // P2
        while (!$feof(fd)) begin
            r = $fscanf(fd, "%h %h %h %h %h %h %h %h\n", v_clear, v_upd, v_bid, v_ask, v_slope, v_count, v_busy, v_valid);
            if (r == 8) begin
                clear = v_clear; upd = v_upd; bid = v_bid; ask = v_ask;
                if (busy && upd && bid != 0 && ask != 0 && !clear) n_restart = n_restart + 1;
                was_busy = busy;
                @(negedge clk);
                n = n + 1;
                if (slope !== v_slope[24:0] || count !== v_count[4:0] || busy !== v_busy[0] || valid !== v_valid[0])
                    fail("P2 differs from the model");
                n_clear = n_clear + v_clear;
                if (was_busy && !busy && !v_clear && !(v_upd && v_bid != 0 && v_ask != 0)) begin
                    if (slope > 0) begin n_pos = n_pos + 1; if (first_pos == 0) first_pos = n; end
                    if (slope < 0) begin n_neg = n_neg + 1; if (first_neg == 0) first_neg = n; end
                end
                prev_slope = slope;
            end
        end
        $fclose(fd);
        // P3
        if (n < 30000 || n_pos < 50 || n_neg < 50 || n_restart < 100 || n_clear < 10) begin
            $display("  edges %0d, positive %0d, negative %0d, restarts %0d, clears %0d", n, n_pos, n_neg, n_restart, n_clear);
            fail("P3 test data too thin");
        end
        // P4: the first finished slope is the steady rise, the next sign change the fall
        if (!(first_pos > 0 && first_pos < first_neg)) fail("P4 the rise did not give the first positive slope before the fall's negative one");
        if (errors == 0) $display("ok   mom_unit: %0d edges equal to the Python model (%0d positive and %0d negative slopes, %0d restarts, %0d clears)",
                                  n, n_pos, n_neg, n_restart, n_clear);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
