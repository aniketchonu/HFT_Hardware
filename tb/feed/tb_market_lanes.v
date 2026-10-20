// ============================================================================
// tb_market_lanes.v - tests rtl/feed/market_lanes.v: the feed split into three
//                     lanes (classifier, dispatcher, 3 queues, 3 order books)
//
// WHY: this is the Phase 1 market path. Every message has to reach the right
// lane's book, in feed order, on exactly the clock edge the model says, also when
// lanes are held and queues fill up (then the feed must wait and lose nothing).
//
// Runs every case of tb/vectors/lanes/cases.lst (made by model/gen_lanes_vectors.py
// from model/lanes_model.py): class table, the stock each book follows, COUNT, and
// a hold pattern (which lanes are held before each edge).
//
// Checks, for each run:
//   ML1 every message a book takes: on the model's edge, in the model's lane, and
//       the whole book of that lane after it equals the model
//   ML2 `updated[lane]` is high in the cycle after exactly the messages of that
//       book's own stock
//   ML3 done on the model's edge; then the counters (ignored, per lane, bad
//       checksums, reserved) and the number of edges the feed waited equal the model
//   ML4 a queue never holds more than 8 messages; nothing is taken from a held lane
// Directed checks:
//   D1 STATUS: feed unit done but a held queue still has a message -> running, not done
//   D2 restart (START) with full queues: queues empty on that edge, counters back to 0
//   D3 stop (START bit0 = 0) with full queues: queues empty, not running, not done
//   D4 class table read back; reset table = all ignore (nothing reaches a lane)
//
// Run:  python scripts/run_tests.py market_lanes
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_market_lanes;
    localparam T = 10, NH = 16000;

    reg clk = 0;
    always #(T/2) clk = ~clk;

    reg         rst = 1, reg_wen = 0, cls_wen = 0, cls_waddr = 0, cls_raddr = 0;
    reg  [3:0]  reg_addr = 4'h8;
    reg  [31:0] reg_wdata = 0, cls_wdata = 0;
    reg  [2:0]  clear = 0, hold = 0, rd_side = 0;
    reg  [14:0] sym_sel = 0, rd_idx = 0;
    wire [31:0] reg_rdata, cls_rdata;
    wire [15:0] ign_cnt;
    wire [47:0] lane_cnt, bbp, bbq, bap, baq, last_trade, ovf, miss, rd_px, rd_qty;
    wire [14:0] bid_n, ask_n;
    wire [11:0] q_count;
    wire [2:0]  updated;
    wire        running, done;

    market_lanes dut (
        .clk(clk), .rst(rst),
        .reg_wen(reg_wen), .reg_addr(reg_addr), .reg_wdata(reg_wdata), .reg_rdata(reg_rdata),
        .cls_wen(cls_wen), .cls_waddr(cls_waddr), .cls_wdata(cls_wdata), .cls_raddr(cls_raddr),
        .cls_rdata(cls_rdata), .ign_cnt(ign_cnt), .lane_cnt(lane_cnt),
        .clear(clear), .sym_sel(sym_sel), .hold(hold), .q_count(q_count),
        .best_bid_px(bbp), .best_bid_qty(bbq), .best_ask_px(bap), .best_ask_qty(baq),
        .bid_n(bid_n), .ask_n(ask_n), .last_trade(last_trade), .overflow_cnt(ovf), .missing_cnt(miss),
        .updated(updated), .rd_side(rd_side), .rd_idx(rd_idx), .rd_px(rd_px), .rd_qty(rd_qty),
        .running(running), .done(done));

    integer errors = 0, run_err = 0, i, j, l, r, n, fd, lst, efd, checks = 0, n_runs = 0;
    integer cnt, s0, s1, s2, e_done, e_n, e_ign, e_l0, e_l1, e_l2, e_bc, e_bt, e_wait;
    integer e_edge, e_lane, e_ours, e_bn, e_an, e_ov, e_ms, e_lt, v1, v2;
    integer edge_n = 0, start_edge = 0, k, waits = 0, popped_total = 0, done_edge;
    reg     on = 0;
    reg [31:0] lo, hi;
    reg [3:0]  holds [0:NH-1];
    reg [2:0]  popped, pend_upd, ours_q;
    reg [8*64-1:0]  cname;
    reg [8*512-1:0] vec_dir, fname;

    task fail(input [8*72-1:0] msg);
        begin
            errors = errors + 1; run_err = run_err + 1;
            if (run_err <= 6) $display("FAIL [%0s] %0s (edge %0d after START, t=%0t)", cname, msg, edge_n - start_edge, $time);
        end
    endtask

    task wr_feed(input [3:0] a, input [31:0] v);
        begin
            @(negedge clk); reg_wen = 1; reg_addr = a; reg_wdata = v;
            @(negedge clk); reg_wen = 0; reg_addr = 4'h8;
        end
    endtask

    task wr_cls(input a, input [31:0] v);
        begin
            @(negedge clk); cls_wen = 1; cls_waddr = a; cls_wdata = v;
            @(negedge clk); cls_wen = 0;
        end
    endtask

    // the hold pattern for the next edge (k edges after START so far)
    always @(negedge clk) if (on) begin
        k = edge_n - start_edge;               // the next edge is k + 1
        hold = (k < NH) ? holds[k][2:0] : 3'b000;
    end

    // ---- on every rising edge: which lanes take a message, queue sizes, the feed waiting ----
    always @(posedge clk) begin
        edge_n = edge_n + 1;
        popped = 3'b000;
        if (on) begin
            for (l = 0; l < 3; l = l + 1) begin
                if (dut.pop[l]) popped[l] = 1'b1;
                if (dut.pop[l] && hold[l]) fail("ML4 a held lane took a message");
                if (q_count[4*l +: 4] > 8) fail("ML4 a queue holds more than 8");
            end
            if (dut.m_valid && !dut.m_ready) waits = waits + 1;
            // ML2: updated now belongs to the pops of the previous edge
            if (updated !== pend_upd) fail("ML2 updated not exactly after the book's own stock");
            pend_upd = 3'b000;
            pend_upd[0] = popped[0] && (dut.lane[0].q_data[52:48] == sym_sel[4:0]);
            pend_upd[1] = popped[1] && (dut.lane[1].q_data[52:48] == sym_sel[9:5]);
            pend_upd[2] = popped[2] && (dut.lane[2].q_data[52:48] == sym_sel[14:10]);
        end
        if (reg_wen && reg_addr == 4'h0) start_edge = edge_n;
    end

    // ML1: after the edge, compare each lane that took a message with the next model line
    task check_book(input integer lane);
        begin
            r = $fscanf(efd, "%d %d %d", e_edge, e_lane, e_ours);
            r = $fscanf(efd, "%h %h %h %h %h", e_bn, e_an, e_ov, e_ms, e_lt);
            checks = checks + 1;
            if (r != 5) fail("ML1 a book took more messages than the model");
            else begin
                if (e_edge != edge_n - start_edge) fail("ML1 message on the wrong edge");
                if (e_lane != lane)                fail("ML1 message in the wrong lane");
                if (bid_n[5*lane +: 5] !== e_bn || ask_n[5*lane +: 5] !== e_an) fail("ML1 level counts differ");
                if (ovf[16*lane +: 16] !== e_ov || miss[16*lane +: 16] !== e_ms || last_trade[16*lane +: 16] !== e_lt)
                    fail("ML1 counters / last trade differ");
            end
            for (j = 0; j < 16; j = j + 1) begin
                r = $fscanf(efd, "%h %h", v1, v2);
                rd_side[lane] = 1'b0; rd_idx[5*lane +: 5] = j; #0.01;
                if (rd_px[16*lane +: 16] !== v1 || rd_qty[16*lane +: 16] !== v2) fail("ML1 bid level differs");
            end
            for (j = 0; j < 16; j = j + 1) begin
                r = $fscanf(efd, "%h %h", v1, v2);
                rd_side[lane] = 1'b1; rd_idx[5*lane +: 5] = j; #0.01;
                if (rd_px[16*lane +: 16] !== v1 || rd_qty[16*lane +: 16] !== v2) fail("ML1 ask level differs");
            end
        end
    endtask

    initial begin
        #(T * 400_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    reg [63:0] init_buf [0:1023];
    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        for (i = 0; i < 1024; i = i + 1) init_buf[i] = 64'h0;
        $sformat(fname, "%0s/feed_test/feed.hex", vec_dir);
        $readmemh(fname, init_buf);
        for (i = 0; i < 1024; i = i + 1) dut.u_feed.u_mem.mem[i] = init_buf[i];
        repeat (3) @(negedge clk);
        rst = 0;

        // ---- D4: reset table, read back ----
        cname = "D4";
        cls_raddr = 0; #1; if (cls_rdata !== 32'hFFFF_FFFF) fail("D4 CLS_LO after reset not all ignore");
        cls_raddr = 1; #1; if (cls_rdata !== 32'hFFFF_FFFF) fail("D4 CLS_HI after reset not all ignore");
        wr_cls(0, 32'h1234_5678); wr_cls(1, 32'h9ABC_DEF0);
        cls_raddr = 0; #1; if (cls_rdata !== 32'h1234_5678) fail("D4 CLS_LO read back");
        cls_raddr = 1; #1; if (cls_rdata !== 32'h9ABC_DEF0) fail("D4 CLS_HI read back");

        // ---- the model's cases ----
        $sformat(fname, "%0s/lanes/cases.lst", vec_dir);
        lst = $fopen(fname, "r");
        if (lst == 0) begin
            $display("FAIL cannot open %0s (run python model/gen_lanes_vectors.py)", fname);
            $display("TEST FAILED");
            $finish;
        end
        while (!$feof(lst)) begin
            n = $fscanf(lst, "%s %d %h %h %d %d %d\n", cname, cnt, lo, hi, s0, s1, s2);
            if (n == 7) begin
                run_err = 0;
                $sformat(fname, "%0s/lanes/holds_%0s.hex", vec_dir, cname);
                for (i = 0; i < NH; i = i + 1) holds[i] = 4'h0;
                $readmemh(fname, holds);
                $sformat(fname, "%0s/lanes/exp_%0s.txt", vec_dir, cname);
                efd = $fopen(fname, "r");
                r = $fscanf(efd, "%d %d %d %d %d %d %d %d %d\n", e_done, e_n, e_ign, e_l0, e_l1, e_l2, e_bc, e_bt, e_wait);
                // set up: table, stocks, empty books
                wr_cls(0, lo); wr_cls(1, hi);
                @(negedge clk); sym_sel = {s2[4:0], s1[4:0], s0[4:0]}; clear = 3'b111;
                @(negedge clk); clear = 3'b000;
                wr_feed(4'h4, cnt);
                waits = 0; popped_total = 0; pend_upd = 3'b000; done_edge = -1;
                @(negedge clk); reg_wen = 1; reg_addr = 4'h0; reg_wdata = 1;
                @(posedge clk); on = 1;
                @(negedge clk); reg_wen = 0; reg_addr = 4'h8;
                // run: after every edge, check the lanes that took a message
                while (done_edge < 0 && edge_n - start_edge < NH) begin
                    for (l = 0; l < 3; l = l + 1)
                        if (popped[l]) begin check_book(l); popped_total = popped_total + 1; end
                    if (done) done_edge = edge_n - start_edge;
                    else @(negedge clk);
                end
                @(negedge clk); @(negedge clk);
                on = 0; hold = 0;
                $fclose(efd);
                // ML3
                if (done_edge != e_done) begin
                    $display("  done after edge %0d, model %0d", done_edge, e_done); fail("ML3 done on the wrong edge");
                end
                if (popped_total != e_n) fail("ML3 number of messages taken differs");
                if (ign_cnt !== e_ign || lane_cnt[15:0] !== e_l0 || lane_cnt[31:16] !== e_l1 || lane_cnt[47:32] !== e_l2)
                    fail("ML3 ignored / per-lane counters differ");
                if (reg_rdata[31:16] !== e_bc || reg_rdata[15:8] !== e_bt) fail("ML3 parser drop counters differ");
                if (reg_rdata[1:0] !== 2'b10) fail("ML3 STATUS not done");
                if (waits != e_wait) begin
                    $display("  feed waited %0d edges, model %0d", waits, e_wait); fail("ML3 waiting differs");
                end
                if (run_err == 0)
                    $display("ok   %0s count %4d: %4d messages to the books on the model's edges, done after edge %0d, ignored %0d, feed waited %0d",
                             cname, cnt, popped_total, done_edge, ign_cnt, waits);
                n_runs = n_runs + 1;
            end
        end
        $fclose(lst);
        if (n_runs < 7) begin cname = "cases"; fail("too few runs"); end

        // ---- D1: feed done but a queue still holds a message ----
        cname = "D1"; run_err = 0;
        wr_cls(0, 32'hFFFF_FFFC); wr_cls(1, 32'hFFFF_FFFF);   // symbol 0 -> lane L, the rest ignored
        wr_feed(4'h4, 40);
        @(negedge clk); hold = 3'b001;
        wr_feed(4'h0, 1);
        repeat (60) @(negedge clk);
        if (dut.f_done !== 1'b1) fail("D1 feed unit should be done");
        if (q_count[3:0] == 0)   fail("D1 lane L's queue should hold messages");
        if (reg_rdata[1:0] !== 2'b01 || running !== 1'b1 || done !== 1'b0) fail("D1 STATUS must say running, not done");
        hold = 3'b000;
        repeat (12) @(negedge clk);
        if (reg_rdata[1:0] !== 2'b10) fail("D1 STATUS done once the queue is empty");
        if (run_err == 0) $display("ok   D1 STATUS waits for the queues");

        // ---- D2: restart with full queues ----
        cname = "D2"; run_err = 0;
        wr_cls(0, 32'h0024_9249); wr_cls(1, 32'hFFFF_FFFF);   // 0..11 -> L M H L M H ...
        @(negedge clk); hold = 3'b111;
        wr_feed(4'h4, 1024);
        wr_feed(4'h0, 1);
        repeat (80) @(negedge clk);
        if (q_count[3:0] != 8 && q_count[7:4] != 8 && q_count[11:8] != 8) fail("D2 a queue should be full");
        if (lane_cnt == 0 || reg_rdata[0] !== 1'b1) fail("D2 should be running with messages pushed");
        @(negedge clk); reg_wen = 1; reg_addr = 4'h0; reg_wdata = 1;
        @(negedge clk); reg_wen = 0; reg_addr = 4'h8;
        if (q_count !== 12'd0) fail("D2 START must empty the queues");
        if (lane_cnt !== 48'd0 || ign_cnt !== 16'd0) fail("D2 START must clear the counters");

        // ---- D3: stop with full queues ----
        cname = "D3"; run_err = 0;
        repeat (80) @(negedge clk);
        if (q_count == 12'd0) fail("D3 queues should have filled again");
        wr_feed(4'h0, 0);
        if (q_count !== 12'd0) fail("D3 stop must empty the queues");
        if (reg_rdata[1:0] !== 2'b00) fail("D3 stopped: neither running nor done");
        hold = 3'b000;
        repeat (20) @(negedge clk);
        if (q_count !== 12'd0 || reg_rdata[1:0] !== 2'b00) fail("D3 nothing moves after a stop");
        if (errors == 0) $display("ok   D2 D3 restart / stop empty the queues");

        $display("%0d runs, %0d book states checked, %0d errors", n_runs, checks, errors);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
