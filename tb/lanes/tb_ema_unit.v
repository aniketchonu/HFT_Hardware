// ============================================================================
// tb_ema_unit.v - tests rtl/lanes/ema_unit.v (lane L's running average, Step 19)
//
// WHY: core L's mean-reversion decisions in Phase 2 come straight from this
// average. A wrong rounding on a falling price, a lost bit at the top of the range,
// an update while a side is empty, or a clear that loses to an update would make the
// lane trade on a wrong number, and nothing else in the chip would notice.
//
// The inputs and the answers come from model/ema_model.py (gen_ema_vectors.py):
// 20,000 clock edges, each with clear / k / upd / bid / ask and what avg and valid
// must be after the edge.
//
// Checks:
//   E1 after reset: avg 0, valid 0
//   E2 every edge: avg and valid equal the Python model (the first value after a
//      clear, rises and falls, every k 0..15, k changed mid-run, empty sides, 65535)
//   E3 the run covers what it should: clears, updates with an empty side, k = 0 and 15
//
// Run:  python scripts/run_tests.py ema_unit
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_ema_unit;
    localparam T = 10;
    reg clk = 0, rst = 1;
    always #(T/2) clk = ~clk;

    reg         clear = 0, upd = 0;
    reg  [3:0]  k = 4'd3;
    reg  [15:0] bid = 0, ask = 0;
    wire [24:0] avg;
    wire        valid;

    ema_unit dut (.clk(clk), .rst(rst), .clear(clear), .k(k), .upd(upd), .bid(bid), .ask(ask),
                  .avg(avg), .valid(valid));

    integer errors = 0, n = 0, r, fd, n_clear = 0, n_empty = 0, n_k0 = 0, n_k15 = 0;
    integer v_clear, v_k, v_upd, v_bid, v_ask, v_valid, v_avg;
    reg [8*256-1:0] vec_dir, fname;

    task fail(input [8*64-1:0] msg);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("FAIL %0s (edge %0d: avg %h valid %b, want %h %0d)", msg, n, avg, valid, v_avg, v_valid);
        end
    endtask

    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        $sformat(fname, "%0s/ema/ema_vec.txt", vec_dir);
        fd = $fopen(fname, "r");
        if (fd == 0) begin
            $display("FAIL cannot open %0s (run python model/gen_ema_vectors.py)", fname);
            $display("TEST FAILED");
            $finish;
        end
        repeat (2) @(negedge clk);
        rst = 0;
        // E1
        if (avg !== 25'd0 || valid !== 1'b0) fail("E1 not empty after reset");
        // E2
        while (!$feof(fd)) begin
            r = $fscanf(fd, "%h %h %h %h %h %h %h\n", v_clear, v_k, v_upd, v_bid, v_ask, v_valid, v_avg);
            if (r == 7) begin
                clear = v_clear; k = v_k; upd = v_upd; bid = v_bid; ask = v_ask;
                @(negedge clk);
                n = n + 1;
                if (avg !== v_avg[24:0] || valid !== v_valid[0]) fail("E2 differs from the model");
                n_clear = n_clear + v_clear;
                if (v_upd && (v_bid == 0 || v_ask == 0)) n_empty = n_empty + 1;
                if (v_upd && v_k == 0) n_k0 = n_k0 + 1;
                if (v_upd && v_k == 15) n_k15 = n_k15 + 1;
            end
        end
        $fclose(fd);
        // E3
        if (n < 20000 || n_clear < 10 || n_empty < 10 || n_k0 < 2 || n_k15 < 2) begin
            $display("  edges %0d, clears %0d, empty-side updates %0d, k0 %0d, k15 %0d", n, n_clear, n_empty, n_k0, n_k15);
            fail("E3 test data too thin");
        end
        if (errors == 0) $display("ok   ema_unit: %0d edges equal to the Python model (%0d clears, %0d updates with an empty side)",
                                  n, n_clear, n_empty);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
