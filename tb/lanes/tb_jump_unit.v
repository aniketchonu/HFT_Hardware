// ============================================================================
// tb_jump_unit.v - tests rtl/lanes/jump_unit.v (lane H's jump detector, Step 21)
//
// WHY: the cool-down is a safety rule: right after a jump lane H must not trade,
// whatever core H does. A step measured the wrong way round, a jump that doesn't
// restart the cool-down, a step of exactly T taken as a jump, a new T used one edge
// too early, or a clear that loses to an update would let lane H trade when it
// shouldn't, or block it when it should trade.
//
// The inputs and the answers come from model/jump_model.py (gen_jump_vectors.py):
// 30,000 clock edges, each with clear / T,N write / upd / bid / ask and what T, N,
// step, cool-down, count and cooling must be after the edge.
//
// Checks:
//   J1 after reset: T 40, N 0, everything else 0, not cooling
//   J2 every edge: all outputs equal the Python model (first price, steps, jumps
//      up and down, T exactly / T + 1, a jump during a cool-down, N 0 and 15, T and N
//      written on an update's edge, the widest step, count stopping at 255, empty
//      sides, clears)
//   J3 the run covers what it should: many jumps, long cooling stretches, count at 255
//   J4 (Step 28) `jumped`, the pulse that sets lane H's interrupt latch, is 1 in the
//      cycle before exactly the edges that record a jump: not on a step of exactly T,
//      not on the first price, not with an empty side, not on a clear's edge, but also
//      when count is already stuck at 255
//
// Run:  python scripts/run_tests.py jump_unit
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_jump_unit;
    localparam T = 10;
    reg clk = 0, rst = 1;
    always #(T/2) clk = ~clk;

    reg         clear = 0, upd = 0, cfg_wr = 0;
    reg  [15:0] bid = 0, ask = 0, cfg_t = 0;
    reg  [3:0]  cfg_n = 0;
    wire [15:0] t, step;
    wire [3:0]  n, cool;
    wire [7:0]  count;
    wire        cooling, jumped;

    jump_unit dut (.clk(clk), .rst(rst), .clear(clear), .upd(upd), .bid(bid), .ask(ask),
                   .cfg_wr(cfg_wr), .cfg_t(cfg_t), .cfg_n(cfg_n),
                   .t(t), .n(n), .step(step), .cool(cool), .count(count), .cooling(cooling),
                   .jumped(jumped));

    integer errors = 0, nn = 0, r, fd, n_cool = 0, n_jump = 0, n_max = 0, last_count = 0, n_pulse = 0, n_pulse255 = 0;
    integer v_clear, v_cfg, v_ct, v_cn, v_upd, v_bid, v_ask, v_t, v_n, v_step, v_cool, v_count, v_cooling, v_jumped;
    reg [8*256-1:0] vec_dir, fname;

    task fail(input [8*64-1:0] msg);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("FAIL %0s (edge %0d: t %h n %h step %h cool %h count %h cooling %b; want %h %h %h %h %h %0d)",
                                       msg, nn, t, n, step, cool, count, cooling, v_t, v_n, v_step, v_cool, v_count, v_cooling);
        end
    endtask

    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        $sformat(fname, "%0s/jump/jump_vec.txt", vec_dir);
        fd = $fopen(fname, "r");
        if (fd == 0) begin
            $display("FAIL cannot open %0s (run python model/gen_jump_vectors.py)", fname);
            $display("TEST FAILED");
            $finish;
        end
        repeat (2) @(negedge clk);
        rst = 0;
        // J1
        if (t !== 16'd40 || n !== 4'd0 || step !== 0 || cool !== 0 || count !== 0 || cooling !== 0)
            fail("J1 wrong values after reset");
        // J2
        while (!$feof(fd)) begin
            r = $fscanf(fd, "%h %h %h %h %h %h %h %h %h %h %h %h %h %h\n", v_clear, v_cfg, v_ct, v_cn, v_upd, v_bid, v_ask,
                        v_t, v_n, v_step, v_cool, v_count, v_cooling, v_jumped);
            if (r == 14) begin
                clear = v_clear; cfg_wr = v_cfg; cfg_t = v_ct; cfg_n = v_cn; upd = v_upd; bid = v_bid; ask = v_ask;
                #1;                                       // J4: the pulse, before the edge
                if (jumped !== v_jumped[0]) fail("J4 jumped pulse differs from the model");
                if (v_jumped) n_pulse = n_pulse + 1;
                if (v_jumped && last_count == 255) n_pulse255 = n_pulse255 + 1;
                @(negedge clk);
                nn = nn + 1;
                if (t !== v_t[15:0] || n !== v_n[3:0] || step !== v_step[15:0] || cool !== v_cool[3:0] ||
                    count !== v_count[7:0] || cooling !== v_cooling[0])
                    fail("J2 differs from the model");
                if (v_cooling) n_cool = n_cool + 1;
                if (v_count > last_count) n_jump = n_jump + 1;
                if (v_count == 255) n_max = n_max + 1;
                last_count = v_count;
            end
        end
        $fclose(fd);
        // J3
        if (nn < 30000 || n_jump < 1000 || n_cool < 1000 || n_max < 10 || n_pulse < n_jump || n_pulse255 < 10) begin
            $display("  edges %0d, jumps %0d, cooling %0d, at 255 %0d, pulses %0d (%0d at 255)", nn, n_jump, n_cool, n_max,
                     n_pulse, n_pulse255);
            fail("J3 test data too thin");
        end
        if (errors == 0) $display("ok   jump_unit: %0d edges equal to the Python model (%0d jumps, %0d edges cooling, %0d jumped pulses)",
                                 nn, n_jump, n_cool, n_pulse);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
