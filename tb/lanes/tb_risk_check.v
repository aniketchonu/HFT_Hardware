// ============================================================================
// tb_risk_check.v - tests rtl/lanes/risk_check.v (the risk checks on decisions, Step 22)
//
// WHY: these rules are the last line before a decision counts. A position check
// that only looks one way, a size or band rule off by one, a token bucket that
// refills too fast or lets a decision through with no token, a clear that loses to
// a decision, or a position that wraps around at 32767 would let a lane trade past
// its limits, and nothing else in the chip would stop it.
//
// Two copies of the unit see the same inputs: FULL = 1 (lane H, all five rules) and
// FULL = 0 (lanes L and M: position limit and kill only). The inputs and both sets
// of answers come from model/risk_model.py (gen_risk_vectors.py), 30,000 edges.
//
// Checks:
//   R1 after reset: everything 0
//   R2 every edge, both copies: is_order, accept and reasons during the cycle, and
//      position, rejects, last reasons, RISK and RATE after the edge, equal the model
//      (plain 1 / 2, quantity and price, non-decisions, every rule alone and together,
//      the bucket emptied and refilled, RATE writes, KILL, cooling, clear on a
//      decision's edge, the position held at +-32767, limits written mid-run)
//   R3 the run covers what it should: every reason bit seen, accepts and rejects
//
// Run:  python scripts/run_tests.py risk_check
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_risk_check;
    localparam T = 10;
    reg clk = 0, rst = 1;
    always #(T/2) clk = ~clk;

    reg         clear = 0, sig_wr = 0, kill = 0, cooling = 0, risk_wr = 0, rate_wr = 0;
    reg  [31:0] word = 0, cfg = 0;
    reg  [15:0] bid = 0, ask = 0;
    wire [1:0]  is_order, accept;
    wire [11:0] reasons, last_reason;
    wire [63:0] risk, rate;
    wire [31:0] pos, rejects;

    genvar g;
    generate
        for (g = 0; g < 2; g = g + 1) begin : u
            risk_check #(.FULL(g == 0)) dut (
                .clk(clk), .rst(rst), .clear(clear), .sig_wr(sig_wr), .wdata(word), .bid(bid), .ask(ask),
                .kill(kill), .cooling(cooling), .risk_wr(risk_wr), .rate_wr(rate_wr), .cfg_wdata(cfg),
                .is_order(is_order[g]), .accept(accept[g]), .reasons(reasons[6*g +: 6]),
                .risk(risk[32*g +: 32]), .rate(rate[32*g +: 32]), .pos(pos[16*g +: 16]),
                .rejects(rejects[16*g +: 16]), .last_reason(last_reason[6*g +: 6]));
        end
    endgenerate

    integer errors = 0, n = 0, r, fd, k, n_acc = 0, n_rej = 0;
    integer i_clear, i_sig, i_word, i_bid, i_ask, i_kill, i_cool, i_rw, i_aw, i_cfg;
    integer e_ord [0:1], e_acc [0:1], e_rsn [0:1], e_pos [0:1], e_rej [0:1], e_last [0:1], e_risk [0:1], e_rate [0:1];
    reg  [5:0] seen = 0;
    reg  [8*256-1:0] vec_dir, fname;

    task fail(input [8*64-1:0] msg, input integer which);
        begin
            errors = errors + 1;
            if (errors <= 10)
                $display("FAIL %0s (edge %0d, FULL %0d: order %b acc %b rsn %h pos %h rej %h last %h risk %h rate %h; want %0d %0d %h %h %h %h %h %h)",
                         msg, n, 1 - which, is_order[which], accept[which], reasons[6*which +: 6], pos[16*which +: 16],
                         rejects[16*which +: 16], last_reason[6*which +: 6], risk[32*which +: 32], rate[32*which +: 32],
                         e_ord[which], e_acc[which], e_rsn[which], e_pos[which], e_rej[which], e_last[which], e_risk[which], e_rate[which]);
        end
    endtask

    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        $sformat(fname, "%0s/risk/risk_vec.txt", vec_dir);
        fd = $fopen(fname, "r");
        if (fd == 0) begin
            $display("FAIL cannot open %0s (run python model/gen_risk_vectors.py)", fname);
            $display("TEST FAILED");
            $finish;
        end
        repeat (2) @(negedge clk);
        rst = 0;
        // R1
        if (pos !== 0 || rejects !== 0 || last_reason !== 0 || risk !== 0 || rate !== 0) fail("R1 not 0 after reset", 0);
        // R2
        while (!$feof(fd)) begin
            r = $fscanf(fd, "%h %h %h %h %h %h %h %h %h %h", i_clear, i_sig, i_word, i_bid, i_ask, i_kill, i_cool, i_rw, i_aw, i_cfg);
            for (k = 0; k < 2; k = k + 1)
                r = r + $fscanf(fd, "%h %h %h %h %h %h %h %h", e_ord[k], e_acc[k], e_rsn[k], e_pos[k], e_rej[k], e_last[k], e_risk[k], e_rate[k]);
            if (r == 26) begin
                clear = i_clear; sig_wr = i_sig; word = i_word; bid = i_bid; ask = i_ask; kill = i_kill; cooling = i_cool;
                risk_wr = i_rw; rate_wr = i_aw; cfg = i_cfg;
                #1;
                for (k = 0; k < 2; k = k + 1)
                    if (is_order[k] !== e_ord[k][0] || (sig_wr && (accept[k] !== e_acc[k][0] || (is_order[k] && reasons[6*k +: 6] !== e_rsn[k][5:0]))))
                        fail("R2 decision check differs from the model", k);
                if (sig_wr && is_order[0]) begin
                    if (accept[0]) n_acc = n_acc + 1; else n_rej = n_rej + 1;
                    seen = seen | reasons[5:0];
                end
                @(negedge clk);
                n = n + 1;
                for (k = 0; k < 2; k = k + 1)
                    if (pos[16*k +: 16] !== e_pos[k][15:0] || rejects[16*k +: 16] !== e_rej[k][15:0] ||
                        last_reason[6*k +: 6] !== e_last[k][5:0] || risk[32*k +: 32] !== e_risk[k] || rate[32*k +: 32] !== e_rate[k])
                        fail("R2 registers differ from the model", k);
            end else if (!$feof(fd)) begin
                fail("R2 a line of the test data can't be read", 0);
                $display("TEST FAILED");
                $finish;
            end
        end
        $fclose(fd);
        // R3
        if (n < 30000 || seen !== 6'h3F || n_acc < 1000 || n_rej < 1000) begin
            $display("  edges %0d, reason bits seen %b, accepted %0d, rejected %0d", n, seen, n_acc, n_rej);
            fail("R3 test data too thin", 0);
        end
        if (errors == 0) $display("ok   risk_check: %0d edges, both versions equal to the Python model (lane H: %0d accepted, %0d rejected, every rule seen)",
                                  n, n_acc, n_rej);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
