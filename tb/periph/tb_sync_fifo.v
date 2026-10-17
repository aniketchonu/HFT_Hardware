// ============================================================================
// tb_sync_fifo.v - tests rtl/periph/sync_fifo.v
//
// WHY: the UART queue uses it now and every lane's message queue will use it in
// Phase 1. A FIFO that loses, repeats or reorders an entry once in a while breaks
// everything behind it, so it's checked against a simple model every cycle.
//
// The model is an array with head/tail counters inside the testbench. Every cycle
// the testbench compares empty, full, count and (when not empty) rd_data.
//
// Tests:
//   T1 after reset: empty = 1, full = 0, count = 0
//   T2 fill to full, write when full is ignored, drain in order, read when empty ignored
//   T3 write + read on the same edge when full (one leaves, one enters) and when empty
//      (the read is ignored, the write goes in)
//   T4 reset in the middle empties it
//   T5 30,000 random cycles (fixed seed) with random write/read rates
//
// Run:  python scripts/run_tests.py fifo
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_sync_fifo;
    localparam T = 10, W = 8, D = 8, AW = 3;

    reg clk = 0, rst = 1;
    always #(T/2) clk = ~clk;

    reg          wr_en = 0, rd_en = 0;
    reg  [W-1:0] wr_data = 0;
    wire [W-1:0] rd_data;
    wire         empty, full;
    wire [AW:0]  count;

    sync_fifo #(.WIDTH(W), .DEPTH(D), .AW(AW)) dut (.clk(clk), .rst(rst), .wr_en(wr_en), .wr_data(wr_data),
        .rd_en(rd_en), .rd_data(rd_data), .empty(empty), .full(full), .count(count));

    // ---- model ----
    reg [W-1:0] q [0:1023];
    integer head = 0, tail = 0, errors = 0, checks = 0, i, seed = 99, wr_pct, rd_pct;

    task check;
        integer n;
        begin
            n = tail - head;
            checks = checks + 1;
            if (empty !== (n == 0) || full !== (n == D) || count !== n || (n > 0 && rd_data !== q[head % 1024])) begin
                errors = errors + 1;
                if (errors <= 10)
                    $display("FAIL t=%0t model n=%0d head=%h | dut empty=%b full=%b count=%0d rd_data=%h",
                             $time, n, q[head % 1024], empty, full, count, rd_data);
            end
        end
    endtask

    // apply wr_en/rd_en/wr_data on the next edge, update the model the same way, check
    task step;
        reg do_rd, do_wr;
        begin
            do_rd = rd_en && (tail != head);
            do_wr = wr_en && ((tail - head) < D || do_rd);
            @(posedge clk);
            if (do_wr) begin q[tail % 1024] = wr_data; tail = tail + 1; end
            if (do_rd) head = head + 1;
            @(negedge clk);
            check;
        end
    endtask

    initial begin
        #(T * 1_000_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    initial begin
        repeat (3) @(negedge clk);
        if (!(empty === 1 && full === 0 && count === 0)) begin errors = errors + 1; $display("FAIL T1"); end
        rst = 0;
        @(negedge clk); check;
        $display("T1 empty after reset");

        // T2
        for (i = 0; i < D + 3; i = i + 1) begin wr_en = 1; rd_en = 0; wr_data = 8'hA0 + i; step; end
        wr_en = 0;
        for (i = 0; i < D + 3; i = i + 1) begin rd_en = 1; step; end
        rd_en = 0;
        $display("T2 fill, write-when-full ignored, drain in order, read-when-empty ignored");

        // T3
        for (i = 0; i < D; i = i + 1) begin wr_en = 1; wr_data = i; step; end
        wr_en = 1; rd_en = 1; wr_data = 8'h77; step;          // full: one out, one in
        wr_en = 0;
        for (i = 0; i < D; i = i + 1) begin rd_en = 1; step; end
        rd_en = 1; wr_en = 1; wr_data = 8'h55; step;          // empty: read ignored, write in
        wr_en = 0; rd_en = 1; step; rd_en = 0;
        $display("T3 same-edge write+read when full and when empty");

        // T4
        for (i = 0; i < 5; i = i + 1) begin wr_en = 1; wr_data = i; step; end
        wr_en = 0;
        @(negedge clk); rst = 1; @(negedge clk); rst = 0;
        head = tail;                                          // model: empty too
        @(negedge clk); check;
        $display("T4 reset empties it");

        // T5
        for (i = 0; i < 30000; i = i + 1) begin
            if (i % 3000 == 0) begin wr_pct = 20 + ($random(seed) & 63); rd_pct = 20 + ($random(seed) & 63); end
            wr_en = (($random(seed) & 32'h7FFF_FFFF) % 100) < wr_pct;
            rd_en = (($random(seed) & 32'h7FFF_FFFF) % 100) < rd_pct;
            wr_data = $random(seed);
            step;
        end
        wr_en = 0; rd_en = 0;
        $display("T5 30000 random cycles");

        $display("%0d checks, %0d errors", checks, errors);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
