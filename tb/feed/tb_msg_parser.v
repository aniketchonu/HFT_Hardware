// ============================================================================
// tb_msg_parser.v - tests rtl/feed/msg_parser.v
//
// WHY: the parser is the only thing between the raw feed and the order book.
// If it lets a broken message through, splits a field one bit off, loses or
// repeats a message when the book is busy, the book is wrong from then on.
//
// The answers come from the Python model (model/feed_model.py through
// model/gen_feed_vectors.py): for each of 4,000 words, whether it must go to the
// book (and with which fields) or be dropped as "bad checksum" / "reserved type".
// A few hand-written words below check the parser without Python.
//
// Tests:
//   T1 reset: no output, ready to take a word, counters 0
//   T2 hand-written words (no Python): a known message comes out with the right
//      fields exactly 1 cycle later; the same message with a broken checksum, and
//      a reserved-type message, don't come out and are counted
//   T3 the order book is busy (out_ready = 0): the output holds still, in_ready is 0,
//      nothing is taken; flush drops the waiting message; clear zeroes the counters
//   T4 4,000 words from Python, sent with random gaps while the order book takes
//      them at random moments: a scoreboard checks every message that comes out,
//      in order, nothing lost, nothing extra; the counters match at the end
//      (the reserved counter already hits its top here: 402 words -> 255)
//   T5 back to back, book always ready: one message per cycle, each 1 cycle after
//      it went in
//   T6 counters stop at their largest value (300 reserved -> 255, 66,000 broken
//      checksums -> 65,535) instead of wrapping
//
// Run:  python scripts/run_tests.py msg_parser
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_msg_parser;
    localparam T = 10, N = 4000;

    reg clk = 0;
    always #(T/2) clk = ~clk;

    reg         rst = 1, flush = 0, clear = 0, in_valid = 0, out_ready = 0;
    reg  [63:0] in_msg = 0;
    wire        in_ready, out_valid, out_side;
    wire [1:0]  out_type;
    wire [4:0]  out_sym;
    wire [15:0] out_oid, out_price, out_qty, bad_chk;
    wire [7:0]  bad_type;

    msg_parser dut (.clk(clk), .rst(rst), .flush(flush), .clear(clear),
        .in_valid(in_valid), .in_msg(in_msg), .in_ready(in_ready),
        .out_valid(out_valid), .out_ready(out_ready), .out_type(out_type), .out_side(out_side),
        .out_sym(out_sym), .out_oid(out_oid), .out_price(out_price), .out_qty(out_qty),
        .bad_chk(bad_chk), .bad_type(bad_type));

    wire [56:0] out_fields = {out_type, out_side, out_sym, out_oid, out_price, out_qty};

    // ---- vectors from Python ----
    reg [63:0] words [0:N-1];
    reg [56:0] exp_f [0:N-1];          // fields of the good ones, in order
    integer    n_good = 0, n_bad = 0, n_rsvd = 0;
    reg [8*512-1:0] vec_dir, fname;
    integer efd, r, kind, ty, sd, sy, oi, pr, qt;

    integer errors = 0, i, k, seed = 777, got = 0, sent;

    task fail(input [8*56-1:0] msg);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("FAIL %0s (t=%0t)", msg, $time);
        end
    endtask

    // ---- scoreboard: every message the book takes must be the next expected one ----
    reg sb_on = 0;
    always @(posedge clk) if (sb_on && out_valid && out_ready) begin
        if (got >= n_good) fail("T4 more messages came out than expected");
        else if (out_fields !== exp_f[got]) begin
            if (errors < 5) $display("  message %0d: got %h want %h", got, out_fields, exp_f[got]);
            fail("T4 wrong message");
        end
        got = got + 1;
    end

    // ---- book: takes a message on random cycles ----
    reg book_rand = 0;
    integer book_seed = 99;
    always @(negedge clk) if (book_rand) out_ready = (($random(book_seed) & 3) != 0);   // ~75%

    initial begin
        #(T * 400_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        $sformat(fname, "%0s/feed_test/parser_in.hex", vec_dir);
        $readmemh(fname, words);
        $sformat(fname, "%0s/feed_test/parser_exp.txt", vec_dir);
        efd = $fopen(fname, "r");
        if (efd == 0) begin
            $display("FAIL cannot open %0s (run python model/gen_feed_vectors.py)", fname);
            $display("TEST FAILED");
            $finish;
        end
        for (i = 0; i < N; i = i + 1) begin
            r = $fscanf(efd, "%d %h %h %h %h %h %h\n", kind, ty, sd, sy, oi, pr, qt);
            if (kind == 0) begin
                exp_f[n_good] = {ty[1:0], sd[0], sy[4:0], oi[15:0], pr[15:0], qt[15:0]};
                n_good = n_good + 1;
            end else if (kind == 1) n_bad = n_bad + 1;
            else n_rsvd = n_rsvd + 1;
        end
        $fclose(efd);
        if (n_good < 1000 || n_bad < 100 || n_rsvd < 100) fail("vectors look wrong (old files?)");

        // T1
        repeat (3) @(negedge clk);
        rst = 0;
        @(negedge clk);
        if (out_valid !== 1'b0) fail("T1 out_valid after reset");
        if (in_ready !== 1'b1)  fail("T1 not ready after reset");
        if (bad_chk !== 16'd0 || bad_type !== 8'd0) fail("T1 counters not 0");

        // T2: hand-written words. a312340f0f00aa2f = trade, ask, symbol 3, oid 1234,
        // price 0f0f, qty 00aa, checksum 2f (worked out by hand: XOR of a3 12 34 0f 0f 00 aa)
        out_ready = 1;
        in_valid = 1; in_msg = 64'ha312340f0f00aa2f;
        @(negedge clk);
        if (out_valid !== 1'b1) fail("T2 good message did not come out after 1 cycle");
        if (out_type !== 2'b10 || out_side !== 1'b1 || out_sym !== 5'd3 || out_oid !== 16'h1234 ||
            out_price !== 16'h0f0f || out_qty !== 16'h00aa) fail("T2 fields wrong");
        in_msg = 64'ha312340f0f00aa75;              // same, checksum byte wrong
        @(negedge clk);
        if (out_valid !== 1'b0) fail("T2 bad checksum came out");
        if (bad_chk !== 16'd1)  fail("T2 bad checksum not counted");
        in_msg = 64'he312340f0f00aa6f;              // type 11, checksum right (a3^e3 = 40: 2f^40 = 6f)
        @(negedge clk);
        if (out_valid !== 1'b0) fail("T2 reserved type came out");
        if (bad_type !== 8'd1)  fail("T2 reserved type not counted");
        if (bad_chk !== 16'd1)  fail("T2 reserved type counted as bad checksum");
        in_msg = 64'he312340f0f00aa00;              // reserved AND bad checksum: counts as bad checksum
        @(negedge clk);
        if (bad_chk !== 16'd2 || bad_type !== 8'd1) fail("T2 both wrong: must count as bad checksum");
        in_valid = 0;

        // T3: book busy
        in_valid = 1; in_msg = 64'ha312340f0f00aa2f; out_ready = 0;
        @(negedge clk);                             // taken (output was empty)
        in_msg = 64'h0;                             // all zeros: a valid message (add, all fields 0)
        for (i = 0; i < 5; i = i + 1) begin
            if (in_ready !== 1'b0)  fail("T3 in_ready while the output waits");
            if (out_valid !== 1'b1 || out_oid !== 16'h1234) fail("T3 waiting output changed");
            @(negedge clk);
        end
        out_ready = 1;                              // book takes it; the zeros word goes in on the same edge
        @(negedge clk);
        if (out_valid !== 1'b1 || out_fields !== 57'd0) fail("T3 next message not right behind");
        in_valid = 0; out_ready = 0;
        @(negedge clk);
        flush = 1;
        @(negedge clk);
        flush = 0;
        if (out_valid !== 1'b0) fail("T3 flush did not drop the waiting message");
        clear = 1;
        @(negedge clk);
        clear = 0;
        if (bad_chk !== 16'd0 || bad_type !== 8'd0) fail("T3 clear did not zero the counters");

        // T4: all 4000 words, random gaps, book at random moments
        sb_on = 1; got = 0; book_rand = 1;
        for (i = 0; i < N; i = i + 1) begin
            in_valid = 0;
            k = $random(seed) & 7;
            if (k < 2) repeat (k + 1) @(negedge clk);       // sometimes a gap
            in_valid = 1; in_msg = words[i];
            @(posedge clk);
            while (!in_ready) @(posedge clk);
            @(negedge clk);
        end
        in_valid = 0;
        repeat (20) @(negedge clk);
        book_rand = 0; out_ready = 1;
        repeat (3) @(negedge clk);
        sb_on = 0;
        if (got != n_good) begin
            $display("  %0d messages came out, want %0d", got, n_good);
            fail("T4 messages lost");
        end
        // (402 reserved words: the 8-bit counter stops at 255)
        if (bad_chk !== n_bad[15:0] || bad_type !== ((n_rsvd > 255) ? 8'hFF : n_rsvd[7:0])) begin
            $display("  counters %0d / %0d, want %0d / %0d (reserved stops at 255)", bad_chk, bad_type, n_bad, n_rsvd);
            fail("T4 counters differ from the model");
        end

        // T5: back to back, always ready: each good word comes out on the next edge
        clear = 1; @(negedge clk); clear = 0;
        out_ready = 1;
        sent = 0;
        for (i = 0; i < 200; i = i + 1) begin
            in_valid = 1; in_msg = words[i];
            @(negedge clk);
            if (in_ready !== 1'b1) fail("T5 not ready with the book always ready");
            if (out_valid !== (words[i][7:0] == (words[i][63:56] ^ words[i][55:48] ^ words[i][47:40] ^
                                                 words[i][39:32] ^ words[i][31:24] ^ words[i][23:16] ^
                                                 words[i][15:8]) && words[i][63:62] != 2'b11))
                fail("T5 out_valid not exactly 1 cycle after the word");
            if (out_valid && out_oid !== words[i][55:40]) fail("T5 wrong message 1 cycle later");
        end
        in_valid = 0;

        // T6: counters stop at the top
        clear = 1; @(negedge clk); clear = 0;
        in_valid = 1; in_msg = 64'he312340f0f00aa6f;        // reserved
        repeat (300) @(negedge clk);
        if (bad_type !== 8'hFF) fail("T6 reserved counter did not stop at 255");
        in_msg = 64'ha312340f0f00aa75;                      // bad checksum
        repeat (66000) @(negedge clk);
        if (bad_chk !== 16'hFFFF) fail("T6 bad checksum counter did not stop at 65535");
        if (bad_type !== 8'hFF)   fail("T6 reserved counter changed");
        in_valid = 0;

        $display("%0d good / %0d bad checksum / %0d reserved words, %0d errors", n_good, n_bad, n_rsvd, errors);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
