// ============================================================================
// tb_arbiter3.v - tests rtl/mem/arbiter3.v (who gets the shared RAM this cycle)
//
// WHY: the arbiter decides how long each core waits. Two grants in one cycle would
// let two stores collide; a wrong order would change every cycle count after it;
// a core that is never chosen would hang.
//
// A model inside this testbench applies the same two rules every cycle
// (1. the core waiting longest first, 2. then H > L > M) and is compared with the
// hardware.
//
// Tests:
//   A1 every request pattern (8) from a clean start: grant = the highest asking core
//   A2 two cores asking every cycle: they alternate after the first loss
//   A3 all three asking every cycle: L, M, H each wait at most 2 cycles
//      (the order repeats H, L, M, ...; the first version starved M here)
//   A4 60,000 random cycles: grant and wait equal the model every cycle; exactly one
//      grant whenever somebody asks, none otherwise; nobody waits more than 2 cycles
//      in a row while asking
//   A5 reset clears the waiting state
//
// Run:  python scripts/run_tests.py arbiter3
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_arbiter3;
    localparam T = 10;

    reg clk = 0;
    always #(T/2) clk = ~clk;

    reg        rst = 1;
    reg  [2:0] req = 0;
    wire [2:0] grant, wait_o;

    arbiter3 dut (.clk(clk), .rst(rst), .req(req), .grant(grant), .wait_o(wait_o));

    integer errors = 0, i, j, seed = 14, cyc = 0;
    integer run_len [0:2];
    integer max_run = 0, n_grants = 0;
    reg [2:0] pool, m_grant;
    integer m_cnt [0:2];                // model: cycles each core has been waiting in a row
    integer best;

    task fail(input [8*56-1:0] msg);
        begin
            errors = errors + 1;
            if (errors <= 8) $display("FAIL %0s (cycle %0d: req %b, grant %b, want %b)", msg, cyc, req, grant, m_grant);
        end
    endtask

    // model: compare before the edge, update its state on the edge
    always @(posedge clk) begin
        cyc = cyc + 1;
        best = -1;
        for (j = 0; j < 3; j = j + 1) if (req[j] && m_cnt[j] > best) best = m_cnt[j];
        for (j = 0; j < 3; j = j + 1) pool[j] = req[j] && (m_cnt[j] == best);
        m_grant = pool[2] ? 3'b100 : pool[0] ? 3'b001 : pool[1] ? 3'b010 : 3'b000;
        if (!rst) begin
            if (grant !== m_grant)        fail("grant differs from the model");
            if (wait_o !== (req & ~m_grant)) fail("wait differs");
            if ((grant & (grant - 3'd1)) != 0) fail("more than one grant");
            if ((grant & ~req) != 0)      fail("grant to a core that didn't ask");
            if (req != 0 && grant == 0)   fail("somebody asked, nobody granted");
            if (grant != 0) n_grants = n_grants + 1;
            for (j = 0; j < 3; j = j + 1) begin
                if (req[j] && !grant[j]) run_len[j] = run_len[j] + 1; else run_len[j] = 0;
                if (run_len[j] > max_run) max_run = run_len[j];
                if (run_len[j] > 2) fail("a core waited more than 2 cycles in a row");
            end
        end
        for (j = 0; j < 3; j = j + 1)
            m_cnt[j] = (rst || !req[j] || m_grant[j]) ? 0 : m_cnt[j] + 1;
    end

    task cyc_req(input [2:0] r);
        begin @(negedge clk); req = r; end
    endtask

    initial begin
        run_len[0] = 0; run_len[1] = 0; run_len[2] = 0;
        m_cnt[0] = 0; m_cnt[1] = 0; m_cnt[2] = 0;
        repeat (2) @(negedge clk);
        rst = 0;
        // A1: each pattern from a clean start (a cycle of no requests in between)
        for (i = 0; i < 8; i = i + 1) begin cyc_req(i[2:0]); cyc_req(3'b000); end
        // A2: L and M every cycle
        repeat (10) cyc_req(3'b011);
        cyc_req(3'b000);
        // A3: all three every cycle
        repeat (30) cyc_req(3'b111);
        cyc_req(3'b000);
        // A4: random
        for (i = 0; i < 60000; i = i + 1) cyc_req($random(seed));
        // A5: reset in the middle of waiting
        repeat (3) cyc_req(3'b111);
        @(negedge clk); rst = 1; req = 3'b011;
        @(negedge clk); rst = 0; req = 3'b011;
        #1 if (grant !== 3'b001) begin errors = errors + 1; $display("FAIL A5 reset did not clear the waiting state"); end
        cyc_req(3'b000);
        @(negedge clk);
        if (max_run != 2) begin errors = errors + 1; $display("FAIL the 3-way case never made a core wait 2 cycles"); end
        if (errors == 0) $display("ok   arbiter3: %0d cycles, %0d grants, longest wait %0d cycles", cyc, n_grants, max_run);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
