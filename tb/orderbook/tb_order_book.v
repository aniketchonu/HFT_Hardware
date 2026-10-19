// ============================================================================
// tb_order_book.v - tests rtl/orderbook/order_book.v (+ book_side.v), alone
//
// WHY: the order book is what the strategies look at. One level in the wrong
// place, a quantity off by one, a level that isn't removed at 0, or a full book
// that drops the wrong level, and every decision after that is made on a wrong
// market. The book is also where the timing has to stay fixed: every message must
// take exactly one cycle, wherever its price lands.
//
// Three books run side by side on the same messages: DEPTH 4, 8 and 16 (the depths
// the three lanes will use). After every operation each book's whole state (every
// level of both sides, the level counts, the counters, the last trade price) is
// compared with model/book_model.py (tb/vectors/book/stress_exp_d<D>.txt).
//
// Tests:
//   B1 reset: both sides empty, all levels 0, counters 0, msg_ready = 1
//   B2 hand-written sequence (no Python): bids sorted high to low, asks low to high,
//      same price adds up, cancel removes a level and the rest move up, a trade sets
//      the last trade price, cancel of a missing price is counted, clear empties all
//   B3 3,000 operations from Python (narrow price band, so all three depths overflow;
//      many cancels of missing prices; quantities hitting the 65535 cap; other
//      symbols mixed in; two clears), sent with random idle cycles in between: the
//      full state of all three books is checked after every operation, plus
//      best_* = level 0, the read port at a random level, and `updated` exactly in
//      the cycle after a message of our symbol
//   B4 msg_valid = 0 never changes anything, whatever the other inputs are
//
// Run:  python scripts/run_tests.py order_book
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_order_book;
    localparam T = 10, NOPS = 3000, SYM = 5'd1;

    reg clk = 0;
    always #(T/2) clk = ~clk;

    reg         rst = 1, clear = 0, msg_valid = 0, msg_side = 0;
    reg  [1:0]  msg_type = 0;
    reg  [4:0]  msg_sym = 0, sym_sel = SYM;
    reg  [15:0] msg_price = 0, msg_qty = 0;
    reg         rd_side = 0;
    reg  [4:0]  rd_idx = 0;

    // ---- three books, DEPTH 4 / 8 / 16 ----
    wire        rdy4, rdy8, rdy16, upd4, upd8, upd16;
    wire [15:0] bbp4, bbq4, bap4, baq4, lt4, ov4, ms4, rp4, rq4;
    wire [15:0] bbp8, bbq8, bap8, baq8, lt8, ov8, ms8, rp8, rq8;
    wire [15:0] bbp16, bbq16, bap16, baq16, lt16, ov16, ms16, rp16, rq16;
    wire [4:0]  bn4, an4, bn8, an8, bn16, an16;

    order_book #(.DEPTH(4)) d4 (.clk(clk), .rst(rst), .clear(clear), .sym_sel(sym_sel),
        .msg_valid(msg_valid), .msg_ready(rdy4), .msg_type(msg_type), .msg_side(msg_side), .msg_sym(msg_sym),
        .msg_price(msg_price), .msg_qty(msg_qty),
        .best_bid_px(bbp4), .best_bid_qty(bbq4), .best_ask_px(bap4), .best_ask_qty(baq4),
        .bid_n(bn4), .ask_n(an4), .last_trade(lt4), .overflow_cnt(ov4), .missing_cnt(ms4), .updated(upd4),
        .rd_side(rd_side), .rd_idx(rd_idx), .rd_px(rp4), .rd_qty(rq4));
    order_book #(.DEPTH(8)) d8 (.clk(clk), .rst(rst), .clear(clear), .sym_sel(sym_sel),
        .msg_valid(msg_valid), .msg_ready(rdy8), .msg_type(msg_type), .msg_side(msg_side), .msg_sym(msg_sym),
        .msg_price(msg_price), .msg_qty(msg_qty),
        .best_bid_px(bbp8), .best_bid_qty(bbq8), .best_ask_px(bap8), .best_ask_qty(baq8),
        .bid_n(bn8), .ask_n(an8), .last_trade(lt8), .overflow_cnt(ov8), .missing_cnt(ms8), .updated(upd8),
        .rd_side(rd_side), .rd_idx(rd_idx), .rd_px(rp8), .rd_qty(rq8));
    order_book #(.DEPTH(16)) d16 (.clk(clk), .rst(rst), .clear(clear), .sym_sel(sym_sel),
        .msg_valid(msg_valid), .msg_ready(rdy16), .msg_type(msg_type), .msg_side(msg_side), .msg_sym(msg_sym),
        .msg_price(msg_price), .msg_qty(msg_qty),
        .best_bid_px(bbp16), .best_bid_qty(bbq16), .best_ask_px(bap16), .best_ask_qty(baq16),
        .bid_n(bn16), .ask_n(an16), .last_trade(lt16), .overflow_cnt(ov16), .missing_cnt(ms16), .updated(upd16),
        .rd_side(rd_side), .rd_idx(rd_idx), .rd_px(rp16), .rd_qty(rq16));

    integer errors = 0, i, j, r, seed = 31, op, checks = 0;
    reg [8*512-1:0] vec_dir, fname;
    reg [8*48-1:0]  where;

    task fail(input [8*64-1:0] msg);
        begin
            errors = errors + 1;
            if (errors <= 12) $display("FAIL %0s: %0s (op %0d, t=%0t)", where, msg, op, $time);
        end
    endtask

    // ---- expected state of one book, read from its file ----
    reg [15:0] e_bp [0:15], e_bq [0:15], e_ap [0:15], e_aq [0:15];
    integer    e_bn, e_an, e_ov, e_ms, e_lt, v1, v2;

    task read_exp(input integer fd, input integer depth);
        begin
            r = $fscanf(fd, "%h %h %h %h %h", e_bn, e_an, e_ov, e_ms, e_lt);
            for (j = 0; j < depth; j = j + 1) begin r = $fscanf(fd, "%h %h", v1, v2); e_bp[j] = v1; e_bq[j] = v2; end
            for (j = 0; j < depth; j = j + 1) begin r = $fscanf(fd, "%h %h", v1, v2); e_ap[j] = v1; e_aq[j] = v2; end
        end
    endtask

    // compare one book's whole state with e_*
    task check_book(input integer depth, input [16*16-1:0] bpx, input [16*16-1:0] bq,
                    input [16*16-1:0] apx, input [16*16-1:0] aq, input [4:0] bn, input [4:0] an,
                    input [15:0] ov, input [15:0] ms, input [15:0] lt,
                    input [15:0] bbp, input [15:0] bbq, input [15:0] bap, input [15:0] baq);
        begin
            checks = checks + 1;
            if (bn !== e_bn || an !== e_an) fail("level count differs from the model");
            if (ov !== e_ov) fail("overflow counter differs");
            if (ms !== e_ms) fail("missing counter differs");
            if (lt !== e_lt) fail("last trade price differs");
            for (j = 0; j < depth; j = j + 1) begin
                if (bpx[16*j +: 16] !== e_bp[j] || bq[16*j +: 16] !== e_bq[j]) begin
                    if (errors < 6) $display("  bid level %0d: %0d x %0d, want %0d x %0d", j,
                                             bpx[16*j +: 16], bq[16*j +: 16], e_bp[j], e_bq[j]);
                    fail("bid level differs");
                end
                if (apx[16*j +: 16] !== e_ap[j] || aq[16*j +: 16] !== e_aq[j]) begin
                    if (errors < 6) $display("  ask level %0d: %0d x %0d, want %0d x %0d", j,
                                             apx[16*j +: 16], aq[16*j +: 16], e_ap[j], e_aq[j]);
                    fail("ask level differs");
                end
            end
            if (bbp !== e_bp[0] || bbq !== e_bq[0] || bap !== e_ap[0] || baq !== e_aq[0]) fail("best_* is not level 0");
        end
    endtask

    task apply_msg(input [1:0] t, input s, input [4:0] y, input [15:0] p, input [15:0] q);
        begin
            msg_valid = 1; msg_type = t; msg_side = s; msg_sym = y; msg_price = p; msg_qty = q;
            @(negedge clk);
            msg_valid = 0;
        end
    endtask

    initial begin
        #(T * 200_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    integer fin, f4, f8, f16, t, s, y, p, q, gap;
    reg     was_ours;
    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        op = 0;

        // B1
        where = "B1 reset";
        repeat (3) @(negedge clk);
        rst = 0;
        @(negedge clk);
        if (bn8 !== 0 || an8 !== 0 || d8.u_bid.px !== 0 || d8.u_ask.qty !== 0) fail("book not empty");
        if (ov8 !== 0 || ms8 !== 0 || lt8 !== 0 || upd8 !== 0) fail("counters not 0");
        if (rdy4 !== 1 || rdy8 !== 1 || rdy16 !== 1) fail("msg_ready not 1");

        // B2 hand-written (DEPTH 8 book): type 0 add, 1 cancel, 2 trade; side 0 bid, 1 ask
        where = "B2 hand-written";
        apply_msg(0, 0, SYM, 100, 5);
        apply_msg(0, 0, SYM, 102, 3);
        apply_msg(0, 0, SYM, 101, 1);
        if (bn8 !== 3 || d8.u_bid.px[47:0] !== {16'd100, 16'd101, 16'd102}) fail("bids not sorted high to low");
        apply_msg(0, 1, SYM, 105, 2);
        apply_msg(0, 1, SYM, 104, 1);
        if (an8 !== 2 || bap8 !== 104 || baq8 !== 1 || d8.u_ask.px[31:16] !== 105) fail("asks not sorted low to high");
        apply_msg(0, 0, SYM, 100, 7);
        if (d8.u_bid.qty[47:32] !== 12 || bn8 !== 3) fail("same price did not add up");
        apply_msg(1, 0, SYM, 101, 1);
        if (bn8 !== 2 || d8.u_bid.px[31:0] !== {16'd100, 16'd102} || d8.u_bid.px[47:32] !== 0)
            fail("cancel to 0 did not remove the level and move the rest up");
        apply_msg(2, 1, SYM, 104, 5);
        if (lt8 !== 104 || an8 !== 1 || bap8 !== 105) fail("trade: level not removed or last trade not set");
        apply_msg(1, 1, SYM, 999, 5);
        if (ms8 !== 1 || an8 !== 1) fail("cancel of a missing price not counted, or changed the book");
        apply_msg(1, 0, SYM, 102, 1);
        if (bbp8 !== 102 || bbq8 !== 2) fail("partial cancel wrong");
        apply_msg(0, 0, 5'd7, 200, 9);
        if (bbp8 !== 102 || upd8 !== 0) fail("other symbol changed the book");
        clear = 1; @(negedge clk); clear = 0;
        if (bn8 !== 0 || an8 !== 0 || ms8 !== 0 || lt8 !== 0 || d8.u_bid.px !== 0) fail("clear did not empty the book");
        clear = 1; @(negedge clk); clear = 0;     // all three books start the stress run empty

        // B3 stress from Python
        where = "B3 stress";
        $sformat(fname, "%0s/book/stress_in.txt", vec_dir);   fin = $fopen(fname, "r");
        $sformat(fname, "%0s/book/stress_exp_d4.txt", vec_dir);  f4 = $fopen(fname, "r");
        $sformat(fname, "%0s/book/stress_exp_d8.txt", vec_dir);  f8 = $fopen(fname, "r");
        $sformat(fname, "%0s/book/stress_exp_d16.txt", vec_dir); f16 = $fopen(fname, "r");
        if (fin == 0 || f4 == 0 || f8 == 0 || f16 == 0) begin
            $display("FAIL cannot open tb/vectors/book files (run python model/gen_book_vectors.py)");
            $display("TEST FAILED");
            $finish;
        end
        for (op = 0; op < NOPS; op = op + 1) begin
            r = $fscanf(fin, "%h %h %h %h %h\n", t, s, y, p, q);
            gap = $random(seed) & 3;
            for (i = 0; i < gap; i = i + 1) begin        // B4: idle cycles with junk on the inputs
                msg_valid = 0; msg_type = $random(seed); msg_side = $random(seed);
                msg_sym = SYM; msg_price = $random(seed); msg_qty = $random(seed);
                @(negedge clk);
            end
            if (t == 4) begin
                clear = 1; @(negedge clk); clear = 0;
                was_ours = 0;
            end else begin
                was_ours = (y == SYM);
                apply_msg(t[1:0], s[0], y[4:0], p[15:0], q[15:0]);
            end
            // after the edge: the whole state of every book
            rd_side = $random(seed); rd_idx = $random(seed) & 3;
            #1;
            read_exp(f4, 4);
            check_book(4, d4.u_bid.px, d4.u_bid.qty, d4.u_ask.px, d4.u_ask.qty, bn4, an4, ov4, ms4, lt4,
                       bbp4, bbq4, bap4, baq4);
            if (rp4 !== (rd_side ? e_ap[rd_idx] : e_bp[rd_idx]) || rq4 !== (rd_side ? e_aq[rd_idx] : e_bq[rd_idx]))
                fail("read port (DEPTH 4)");
            read_exp(f8, 8);
            check_book(8, d8.u_bid.px, d8.u_bid.qty, d8.u_ask.px, d8.u_ask.qty, bn8, an8, ov8, ms8, lt8,
                       bbp8, bbq8, bap8, baq8);
            read_exp(f16, 16);
            check_book(16, d16.u_bid.px, d16.u_bid.qty, d16.u_ask.px, d16.u_ask.qty, bn16, an16, ov16, ms16, lt16,
                       bbp16, bbq16, bap16, baq16);
            rd_idx = $random(seed) & 15;
            #1;
            if (rp16 !== (rd_side ? e_ap[rd_idx] : e_bp[rd_idx]) || rq16 !== (rd_side ? e_aq[rd_idx] : e_bq[rd_idx]))
                fail("read port (DEPTH 16)");
            if (upd4 !== was_ours || upd8 !== was_ours || upd16 !== was_ours) fail("updated is not exactly 'a message of our symbol'");
            if (rdy4 !== 1 || rdy8 !== 1 || rdy16 !== 1) fail("msg_ready dropped");
        end
        $fclose(fin); $fclose(f4); $fclose(f8); $fclose(f16);

        $display("%0d operations, %0d book states checked, %0d errors", NOPS, checks, errors);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
