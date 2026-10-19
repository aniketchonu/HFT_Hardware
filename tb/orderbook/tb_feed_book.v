// ============================================================================
// tb_feed_book.v - the feed unit and the order book together:
//                  rtl/feed/feed_unit.v -> rtl/orderbook/order_book.v (DEPTH 8)
//
// WHY: this is the first piece of the real trading path: a market feed from the
// feed memory, checked by the parser, kept in the book. Each module has its own
// test; this one checks that they fit: the book takes every message the feed
// hands over, the book is right after every single one, and the timing is fixed.
//
// The feed is tb/vectors/feed_test/feed.hex (1024 realistic messages of 12 stocks,
// some with broken checksums or the reserved type). It is played once for each
// symbol in tb/vectors/book/feed_syms.lst, with the book following that symbol
// (clear + sym_sel before each run). The expected book after every hand-over comes
// from the Python models (feed_model -> book_model): feed_exp_s<S>.txt.
//
// Checks, for each run:
//   FB1 after every hand-over, the whole book (levels, counts, counters, last trade)
//       equals the model
//   FB2 `updated` is high in the cycle after exactly the hand-overs of our symbol
//   FB3 the book never makes the feed wait (msg_ready is never 0 while a message is
//       offered), so the feed keeps its fixed timing: done after START + 1024 + 3
//   FB4 the number of hand-overs and of our symbol's messages match the model
//
// Run:  python scripts/run_tests.py feed_book
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_feed_book;
    localparam T = 10, DEPTH = 8, LAT = 3;

    reg clk = 0;
    always #(T/2) clk = ~clk;

    reg         rst = 1, reg_wen = 0, clear = 0;
    reg  [3:0]  reg_addr = 4'h8;
    reg  [31:0] reg_wdata = 0;
    reg  [4:0]  sym_sel = 0;
    wire [31:0] reg_rdata;
    wire        msg_valid, msg_ready, msg_side, stamp_in, running, done;
    wire [1:0]  msg_type;
    wire [4:0]  msg_sym, bid_n, ask_n;
    wire [15:0] msg_oid, msg_price, msg_qty;
    wire [15:0] bbp, bbq, bap, baq, last_trade, ovf, miss, rd_px, rd_qty;
    wire        updated;

    feed_unit #(.DEPTH(1024), .AW(10)) feed (
        .clk(clk), .rst(rst),
        .reg_wen(reg_wen), .reg_addr(reg_addr), .reg_wdata(reg_wdata), .reg_rdata(reg_rdata),
        .msg_valid(msg_valid), .msg_ready(msg_ready), .msg_type(msg_type), .msg_side(msg_side),
        .msg_sym(msg_sym), .msg_oid(msg_oid), .msg_price(msg_price), .msg_qty(msg_qty),
        .stamp_in(stamp_in), .running(running), .done(done));

    order_book #(.DEPTH(DEPTH)) book (
        .clk(clk), .rst(rst), .clear(clear), .sym_sel(sym_sel),
        .msg_valid(msg_valid), .msg_ready(msg_ready), .msg_type(msg_type), .msg_side(msg_side),
        .msg_sym(msg_sym), .msg_price(msg_price), .msg_qty(msg_qty),
        .best_bid_px(bbp), .best_bid_qty(bbq), .best_ask_px(bap), .best_ask_qty(baq),
        .bid_n(bid_n), .ask_n(ask_n), .last_trade(last_trade), .overflow_cnt(ovf), .missing_cnt(miss),
        .updated(updated), .rd_side(1'b0), .rd_idx(5'd0), .rd_px(rd_px), .rd_qty(rd_qty));

    integer errors = 0, run_err, i, j, r, efd, lst, n, sym, n_runs = 0;
    integer e_total, e_ours, e_bn, e_an, e_ov, e_ms, e_lt, v1, v2;
    integer edge_n = 0, start_edge = 0, handed = 0, ours = 0, upd_seen = 0, checks = 0;
    reg     on = 0, prev_hand_ours = 0;
    reg [8*512-1:0] vec_dir, fname;

    task fail(input [8*64-1:0] msg);
        begin
            errors = errors + 1; run_err = run_err + 1;
            if (run_err <= 6) $display("FAIL [symbol %0d] %0s (hand-over %0d, t=%0t)", sym, msg, handed, $time);
        end
    endtask

    task wr(input [3:0] a, input [31:0] v);
        begin
            @(negedge clk); reg_wen = 1; reg_addr = a; reg_wdata = v;
            @(negedge clk); reg_wen = 0; reg_addr = 4'h8;
        end
    endtask

    // ---- on every rising edge: hand-overs, timing, `updated` ----
    always @(posedge clk) begin
        edge_n = edge_n + 1;
        if (on) begin
            // FB2: updated now belongs to the hand-over on the previous edge
            if (updated !== prev_hand_ours) fail("FB2 updated not exactly after our symbol's hand-overs");
            if (updated) upd_seen = upd_seen + 1;
            prev_hand_ours = 0;
            if (msg_valid && msg_ready) begin
                prev_hand_ours = (msg_sym == sym_sel);
                if (prev_hand_ours) ours = ours + 1;
                handed = handed + 1;
            end
        end
        if (reg_wen && reg_addr == 4'h0) start_edge = edge_n;
    end

    // FB3: the book is always ready, so it never makes the feed wait
    always @(posedge clk) if (on && msg_valid && !msg_ready) fail("FB3 the book made the feed wait");

    initial begin
        #(T * 200_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    reg [63:0] init_buf [0:1023];
    integer last_handed, done_edge;
    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        for (i = 0; i < 1024; i = i + 1) init_buf[i] = 64'h0;
        $sformat(fname, "%0s/feed_test/feed.hex", vec_dir);
        $readmemh(fname, init_buf);
        for (i = 0; i < 1024; i = i + 1) feed.u_mem.mem[i] = init_buf[i];
        repeat (3) @(negedge clk);
        rst = 0;

        $sformat(fname, "%0s/book/feed_syms.lst", vec_dir);
        lst = $fopen(fname, "r");
        if (lst == 0) begin
            $display("FAIL cannot open %0s (run python model/gen_book_vectors.py)", fname);
            $display("TEST FAILED");
            $finish;
        end
        while (!$feof(lst)) begin
            n = $fscanf(lst, "%d\n", sym);
            if (n != 1) sym = -1;
            if (sym >= 0) begin
                run_err = 0;
                $sformat(fname, "%0s/book/feed_exp_s%0d.txt", vec_dir, sym);
                efd = $fopen(fname, "r");
                if (efd == 0) begin fail("cannot open feed_exp file"); end
                else begin
                    r = $fscanf(efd, "%d %d\n", e_total, e_ours);
                    // new run: follow this symbol, empty book
                    @(negedge clk); sym_sel = sym; clear = 1;
                    @(negedge clk); clear = 0;
                    handed = 0; ours = 0; upd_seen = 0; prev_hand_ours = 0;
                    wr(4'h4, 1024);
                    on = 1;
                    wr(4'h0, 1);
                    last_handed = 0; done_edge = -1;
                    // FB1: after every hand-over, compare the whole book
                    i = 0;
                    while (!done && i < 5000) begin
                        @(negedge clk);
                        i = i + 1;
                        if (handed != last_handed) begin
                            last_handed = handed;
                            r = $fscanf(efd, "%h %h %h %h %h", e_bn, e_an, e_ov, e_ms, e_lt);
                            checks = checks + 1;
                            if (bid_n !== e_bn || ask_n !== e_an) fail("FB1 level counts differ");
                            if (ovf !== e_ov || miss !== e_ms || last_trade !== e_lt) fail("FB1 counters / last trade differ");
                            for (j = 0; j < DEPTH; j = j + 1) begin
                                r = $fscanf(efd, "%h %h", v1, v2);
                                if (book.u_bid.px[16*j +: 16] !== v1 || book.u_bid.qty[16*j +: 16] !== v2) fail("FB1 bid level differs");
                            end
                            for (j = 0; j < DEPTH; j = j + 1) begin
                                r = $fscanf(efd, "%h %h", v1, v2);
                                if (book.u_ask.px[16*j +: 16] !== v1 || book.u_ask.qty[16*j +: 16] !== v2) fail("FB1 ask level differs");
                            end
                        end
                        if (done && done_edge < 0) done_edge = edge_n;
                    end
                    repeat (3) @(negedge clk);
                    on = 0;
                    $fclose(efd);
                    // FB3: done exactly START + 1024 + 3 (the book never slowed the feed down)
                    if (done_edge - start_edge != 1024 + LAT) begin
                        $display("  done %0d edges after START, want %0d", done_edge - start_edge, 1024 + LAT);
                        fail("FB3 feed timing changed with the book attached");
                    end
                    // FB4
                    if (handed != e_total || ours != e_ours || upd_seen != e_ours) begin
                        $display("  %0d hand-overs (%0d ours, %0d updates), want %0d (%0d)",
                                 handed, ours, upd_seen, e_total, e_ours);
                        fail("FB4 counts differ");
                    end
                    if (run_err == 0)
                        $display("ok   symbol %0d: %0d hand-overs, %0d for this book, book checked after each; best bid %0d x %0d, best ask %0d x %0d",
                                 sym, handed, ours, bbp, bbq, bap, baq);
                    n_runs = n_runs + 1;
                end
            end
        end
        $fclose(lst);
        if (n_runs < 3) begin sym = -1; fail("too few runs"); end
        $display("%0d runs, %0d book states checked, %0d errors", n_runs, checks, errors);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
