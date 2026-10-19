// ============================================================================
// tb_dispatcher.v - tests rtl/feed/dispatcher.v (parsed message -> lane queue)
//
// WHY: the dispatcher decides where every message goes and when the feed has to
// wait. A message pushed into two queues, into the wrong one, or taken while its
// queue is full would break a lane's book. A model inside this testbench predicts
// in_ready, push and the counters for every cycle.
//
// Tests (every cycle compared with the model):
//   D1 each class: L/M/H push into exactly that queue when it's ready; ignore is
//      taken at once and never pushes
//   D2 a full queue (lane_ready = 0): in_ready = 0, nothing pushed, nothing counted;
//      the other lanes' readiness does not matter
//   D3 the data pushed is {type, side, sym, oid, price, qty}
//   D4 flush: the push still shows on the wires (the queues empty themselves), but
//      nothing is counted; clear zeroes the counters
//   D5 30,000 random cycles: random valid, class, lane_ready, flush, clear
//   D6 counters stop at 65535
//
// Run:  python scripts/run_tests.py dispatcher
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_dispatcher;
    localparam T = 10;

    reg clk = 0;
    always #(T/2) clk = ~clk;

    reg         rst = 1, flush = 0, clear = 0, in_valid = 0, in_side = 0;
    reg  [1:0]  in_type = 0, cls = 0;
    reg  [4:0]  in_sym = 0;
    reg  [15:0] in_oid = 0, in_price = 0, in_qty = 0;
    reg  [2:0]  lane_ready = 0;
    wire        in_ready;
    wire [2:0]  push;
    wire [55:0] push_data;
    wire [15:0] ign_cnt;
    wire [47:0] lane_cnt;

    dispatcher dut (
        .clk(clk), .rst(rst), .flush(flush), .clear(clear),
        .in_valid(in_valid), .in_ready(in_ready), .in_type(in_type), .in_side(in_side), .in_sym(in_sym),
        .in_oid(in_oid), .in_price(in_price), .in_qty(in_qty), .cls(cls),
        .lane_ready(lane_ready), .push(push), .push_data(push_data), .ign_cnt(ign_cnt), .lane_cnt(lane_cnt));

    integer errors = 0, i, seed = 5, cyc = 0;
    integer m_ign = 0, m_l0 = 0, m_l1 = 0, m_l2 = 0, n_push = 0, n_wait = 0, n_ign = 0;
    reg     w_ready;
    reg [2:0] w_push;

    task fail(input [8*56-1:0] msg);
        begin
            errors = errors + 1;
            if (errors <= 8) $display("FAIL %0s (cycle %0d: valid %0b cls %0d ready %b)", msg, cyc, in_valid, cls, lane_ready);
        end
    endtask

    // model: check the wires before the edge, then update the counters on the edge
    always @(posedge clk) if (!rst) begin
        cyc = cyc + 1;
        w_ready = (cls == 2'd3) ? 1'b1 : lane_ready[cls];
        w_push  = 3'b000;
        if (in_valid && w_ready && cls != 2'd3) w_push[cls] = 1'b1;
        if (in_ready !== w_ready) fail("D1/D2 in_ready wrong");
        if (push !== w_push)      fail("D1/D2 push wrong");
        if (push_data !== {in_type, in_side, in_sym, in_oid, in_price, in_qty}) fail("D3 push_data wrong");
        if (ign_cnt !== m_ign || lane_cnt !== {m_l2[15:0], m_l1[15:0], m_l0[15:0]}) fail("D4/D6 counters wrong");
        if (in_valid && !w_ready) n_wait = n_wait + 1;
        if (|w_push) n_push = n_push + 1;
        if (clear) begin
            m_ign = 0; m_l0 = 0; m_l1 = 0; m_l2 = 0;
        end else if (!flush && in_valid && w_ready) begin
            if (cls == 2'd3) begin
                n_ign = n_ign + 1;
                if (m_ign != 65535) m_ign = m_ign + 1;
            end
            if (w_push[0] && m_l0 != 65535) m_l0 = m_l0 + 1;
            if (w_push[1] && m_l1 != 65535) m_l1 = m_l1 + 1;
            if (w_push[2] && m_l2 != 65535) m_l2 = m_l2 + 1;
        end
    end

    task drive(input v, input [1:0] c, input [2:0] rdy);
        begin
            @(negedge clk);
            in_valid = v; cls = c; lane_ready = rdy;
            in_type = $random(seed); in_side = $random(seed); in_sym = $random(seed);
            in_oid = $random(seed); in_price = $random(seed); in_qty = $random(seed);
        end
    endtask

    initial begin
        repeat (2) @(negedge clk);
        rst = 0;
        // D1 / D2: every class with every lane_ready combination
        for (i = 0; i < 32; i = i + 1) drive(1, i[1:0], i[4:2]);
        // D4: flush and clear
        drive(1, 0, 3'b111); flush = 1; drive(1, 3, 3'b111); flush = 0;
        drive(1, 1, 3'b111); clear = 1; drive(0, 0, 0); clear = 0;
        // D5: random
        for (i = 0; i < 30000; i = i + 1) begin
            drive(($random(seed) & 3) != 0, $random(seed), $random(seed));
            flush = (($random(seed) & 63) == 0);
            clear = (($random(seed) & 255) == 0);
        end
        flush = 0; clear = 0;
        // D6: saturate the ignore and lane-H counters
        @(negedge clk); clear = 1; @(negedge clk); clear = 0;
        for (i = 0; i < 65540; i = i + 1) drive(1, 3, 0);
        for (i = 0; i < 65540; i = i + 1) drive(1, 2, 3'b100);
        drive(0, 0, 0);
        @(negedge clk);
        if (ign_cnt !== 16'hFFFF || lane_cnt[47:32] !== 16'hFFFF) fail("D6 counters did not stop at 65535");
        if (n_push < 5000 || n_wait < 5000 || n_ign < 5000) fail("random run too thin");

        if (errors == 0) $display("ok   dispatcher: %0d cycles, %0d pushes, %0d waits, %0d ignored, counters saturate", cyc, n_push, n_wait, n_ign);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
