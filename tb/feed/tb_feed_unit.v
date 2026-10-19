// ============================================================================
// tb_feed_unit.v - tests rtl/feed/feed_unit.v (feed memory + parser + control)
//
// WHY: this is what will drive the order book (Step 9). The book must get every
// good message of the feed exactly once, in order, never a broken one, whether
// it is always ready or busy now and then; and with the book always ready, the
// timing must be exactly what the design says (fixed latency, 1 message per cycle).
//
// The feed is tb/vectors/feed_test/feed.hex (1024 realistic messages, every 37th
// with a broken checksum, every 101st with the reserved type). What the book must
// receive for each run comes from model/feed_model.py (case_<name>.txt), and the
// list of runs from cases.lst: "name COUNT ready% seed".
//
// The registers are written the way the core will write them in Step 10:
// a one-cycle reg_wen with reg_addr 0 (START), 4 (COUNT), 8 (STATUS read).
//
// Tests:
//   F1 reset: not running, not done, nothing offered to the book, STATUS 0, COUNT 0
//   F2 each run in cases.lst (COUNT 0, 1, 5, 100, 1024, 1024 with a slow book,
//      2000 -> cut to 1024): a scoreboard checks every hand-over against the model
//      (all fields, in order, none missing, none extra), stamp_in pulses exactly on
//      hand-overs, and at the end STATUS = model counters + done, COUNT reads back
//      the cut value, and nothing more comes out afterwards.
//      With the book always ready (100%) the timing is checked to the cycle:
//      feed message i is handed over on edge START + 3 + i, done after edge
//      START + COUNT + 3 (COUNT 0: done at once)
//   F3 while the book isn't ready, the offered message doesn't change
//   F4 stop in the middle (START = 0) while a message waits for a busy book: when the
//      book is ready again, not one more message is handed over (messages in flight
//      are dropped), running and done 0
//   F5 restart in the middle (START = 1 again): the feed starts over from message 0
//      and the whole run must match the model, counters cleared
//
// Run:  python scripts/run_tests.py feed_unit
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_feed_unit;
    localparam T = 10, DEPTH = 1024, MAXE = 1100;
    localparam LAT = 3;                  // START edge -> first hand-over (design value)

    reg clk = 0;
    always #(T/2) clk = ~clk;

    reg         rst = 1, reg_wen = 0, msg_ready = 0;
    reg  [3:0]  reg_addr = 0;
    reg  [31:0] reg_wdata = 0;
    wire [31:0] reg_rdata;
    wire        msg_valid, msg_side, stamp_in, running, done;
    wire [1:0]  msg_type;
    wire [4:0]  msg_sym;
    wire [15:0] msg_oid, msg_price, msg_qty;

    feed_unit #(.DEPTH(DEPTH), .AW(10)) dut (
        .clk(clk), .rst(rst),
        .reg_wen(reg_wen), .reg_addr(reg_addr), .reg_wdata(reg_wdata), .reg_rdata(reg_rdata),
        .msg_valid(msg_valid), .msg_ready(msg_ready), .msg_type(msg_type), .msg_side(msg_side),
        .msg_sym(msg_sym), .msg_oid(msg_oid), .msg_price(msg_price), .msg_qty(msg_qty),
        .stamp_in(stamp_in), .running(running), .done(done));

    wire [56:0] fields = {msg_type, msg_side, msg_sym, msg_oid, msg_price, msg_qty};

    // ---- expected output of one run ----
    reg [56:0] exp_f [0:MAXE-1];
    integer    exp_i [0:MAXE-1];
    integer    e_count, e_n, e_bad, e_rsvd;
    reg [8*512-1:0] vec_dir, fname;
    reg [8*64-1:0]  cname, name_in;
    integer lst, efd, r, n, ix, ty, sd, sy, oi, pr, qt, c_count, c_ready, c_seed;

    integer errors = 0, case_errors, i, n_cases = 0;
    integer edge_n = 0, start_edge = 0, got = 0, done_edge;
    reg     sb_on = 0, sb_arm = 0, timing_on = 0, stop_watch = 0;
    integer after_stop = 0;

    task fail(input [8*56-1:0] msg);
        begin
            errors = errors + 1; case_errors = case_errors + 1;
            if (case_errors <= 6) $display("FAIL [%0s] %0s (t=%0t)", cname, msg, $time);
        end
    endtask

    // register write: one cycle of reg_wen, on the edge between two falling edges
    task wr(input [3:0] a, input [31:0] v);
        begin
            @(negedge clk);
            reg_wen = 1; reg_addr = a; reg_wdata = v;
            @(negedge clk);
            reg_wen = 0; reg_addr = 4'h8;
        end
    endtask

    // ---- monitor on every rising edge (sees the values just before the edge) ----
    reg [56:0] held;
    reg        was_waiting = 0;
    always @(posedge clk) begin
        edge_n = edge_n + 1;
        if (stamp_in !== (msg_valid && msg_ready)) fail("stamp_in is not exactly the hand-over");
        // F3: an offered message stays the same until it is taken
        if (was_waiting && msg_valid && fields !== held) fail("F3 offered message changed before it was taken");
        was_waiting = msg_valid && !msg_ready;
        held = fields;
        if (stop_watch && msg_valid && msg_ready) after_stop = after_stop + 1;
        if (sb_on && msg_valid && msg_ready) begin
            if (got >= e_n) fail("F2 more messages than the model says");
            else begin
                if (fields !== exp_f[got]) begin
                    if (case_errors < 4) $display("  hand-over %0d: got %h want %h", got, fields, exp_f[got]);
                    fail("F2 wrong message");
                end
                if (timing_on && edge_n - start_edge != LAT + exp_i[got]) begin
                    if (case_errors < 4) $display("  feed msg %0d handed over %0d edges after START, want %0d",
                                                  exp_i[got], edge_n - start_edge, LAT + exp_i[got]);
                    fail("F2 timing differs from START + 3 + i");
                end
            end
            got = got + 1;
        end
        // a START write: the scoreboard follows the new run from the next edge on
        // (a message taken on this very edge still belongs to the old run)
        if (reg_wen && reg_addr == 4'h0) begin
            start_edge = edge_n;
            if (sb_arm && reg_wdata[0]) begin sb_on = 1; got = 0; sb_arm = 0; end
            if (!reg_wdata[0]) begin stop_watch = 1; after_stop = 0; end   // count hand-overs after a stop
        end
    end

    // ---- the order book: ready on c_ready % of cycles ----
    reg book_on = 0;
    always @(negedge clk) if (book_on) msg_ready = (c_ready >= 100) ? 1'b1 : (($random(c_seed) % 100 + 100) % 100 < c_ready);

    task load_case(input [8*64-1:0] nm);
        begin
            cname = nm;
            $sformat(fname, "%0s/feed_test/case_%0s.txt", vec_dir, nm);
            efd = $fopen(fname, "r");
            if (efd == 0) begin
                $display("FAIL cannot open %0s (run python model/gen_feed_vectors.py)", fname);
                errors = errors + 1;
                e_n = 0;
            end else begin
                r = $fscanf(efd, "%d %d %d %d\n", e_count, e_n, e_bad, e_rsvd);
                for (i = 0; i < e_n; i = i + 1) begin
                    r = $fscanf(efd, "%h %h %h %h %h %h %h\n", ix, ty, sd, sy, oi, pr, qt);
                    exp_i[i] = ix;
                    exp_f[i] = {ty[1:0], sd[0], sy[4:0], oi[15:0], pr[15:0], qt[15:0]};
                end
                $fclose(efd);
            end
        end
    endtask

    // run the loaded case to the end and check STATUS
    task run_case;
        begin
            case_errors = 0;
            got = 0;
            wr(4'h4, c_count);
            reg_addr = 4'h4; #1;
            if (reg_rdata !== e_count) fail("F2 COUNT reads back wrong");
            timing_on = (c_ready >= 100);
            book_on = 1; sb_on = 0; sb_arm = 1;
            wr(4'h0, 32'h1);
            done_edge = done ? start_edge : -1;          // COUNT 0: done on the START edge itself
            i = 0;
            while (!done && i < 20000) begin
                @(posedge clk); #0.1;
                if (done && done_edge < 0) done_edge = edge_n;
                i = i + 1;
            end
            if (!done) fail("F2 never done");
            if (timing_on && done_edge - start_edge != ((e_count == 0) ? 0 : e_count + LAT))
                begin
                    $display("  done %0d edges after START, want %0d", done_edge - start_edge,
                             (e_count == 0) ? 0 : e_count + LAT);
                    fail("F2 done at the wrong time");
                end
            repeat (30) @(negedge clk);              // nothing more may come out
            if (msg_valid) fail("F2 still offering a message after done");
            sb_on = 0; book_on = 0; msg_ready = 0;
            if (got != e_n) begin
                $display("  %0d messages handed over, want %0d", got, e_n);
                fail("F2 messages missing");
            end
            reg_addr = 4'h8; #1;
            if (reg_rdata !== {e_bad[15:0], e_rsvd[7:0], 6'b0, 1'b1, 1'b0}) begin
                $display("  STATUS %h, want %h", reg_rdata, {e_bad[15:0], e_rsvd[7:0], 6'b0, 1'b1, 1'b0});
                fail("F2 STATUS wrong at the end");
            end
            if (case_errors == 0)
                $display("ok   %0s: COUNT %0d, %0d messages to the book, %0d bad checksum, %0d reserved, book ready %0d%%",
                         cname, c_count, got, e_bad, e_rsvd, c_ready);
        end
    endtask

    initial begin
        #(T * 300_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    reg [63:0] init_buf [0:DEPTH-1];
    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        for (i = 0; i < DEPTH; i = i + 1) init_buf[i] = 64'h0;
        $sformat(fname, "%0s/feed_test/feed.hex", vec_dir);
        $readmemh(fname, init_buf);
        for (i = 0; i < DEPTH; i = i + 1) dut.u_mem.mem[i] = init_buf[i];

        // F1
        cname = "reset"; case_errors = 0;
        repeat (3) @(negedge clk);
        rst = 0;
        @(negedge clk);
        reg_addr = 4'h8; #1;
        if (running !== 1'b0 || done !== 1'b0) fail("F1 running/done after reset");
        if (msg_valid !== 1'b0) fail("F1 offering a message after reset");
        if (reg_rdata !== 32'h0) fail("F1 STATUS not 0");
        reg_addr = 4'h4; #1;
        if (reg_rdata !== 32'h0) fail("F1 COUNT not 0");

        // F2: every case
        $sformat(fname, "%0s/feed_test/cases.lst", vec_dir);
        lst = $fopen(fname, "r");
        if (lst == 0) begin
            $display("FAIL cannot open %0s (run python model/gen_feed_vectors.py)", fname);
            $display("TEST FAILED");
            $finish;
        end
        while (!$feof(lst)) begin
            n = $fscanf(lst, "%s %d %d %d\n", name_in, c_count, c_ready, c_seed);
            if (n == 4) begin
                load_case(name_in);
                run_case;
                n_cases = n_cases + 1;
            end
        end
        $fclose(lst);
        if (n_cases < 5) begin cname = "cases"; fail("too few cases in cases.lst"); end

        // F4: stop in the middle
        load_case("full");
        cname = "stop"; case_errors = 0;
        c_ready = 100; c_seed = 3; got = 0;
        wr(4'h4, 1024);
        book_on = 1; sb_on = 0; sb_arm = 1; timing_on = 1;
        wr(4'h0, 32'h1);
        while (got < 50) @(negedge clk);
        book_on = 0; msg_ready = 0;                        // book busy: a message waits in the parser
        repeat (3) @(negedge clk);
        if (!msg_valid) fail("F4 no message waiting before the stop");
        wr(4'h0, 32'h0);
        book_on = 1;                                       // book ready again: nothing may come
        sb_on = 0;
        n = got;
        repeat (100) @(negedge clk);
        stop_watch = 0;
        if (after_stop != 0) begin
            $display("  %0d messages handed over after the stop", after_stop);
            fail("F4 messages came out after stop");
        end
        if (msg_valid) fail("F4 still offering a message after stop");
        if (running !== 1'b0 || done !== 1'b0) fail("F4 running or done after stop");
        book_on = 0; msg_ready = 0;
        if (case_errors == 0) $display("ok   stop: stopped after %0d messages, nothing more came out", n);

        // F5: restart in the middle, then the whole run must match the model
        cname = "restart"; case_errors = 0;
        c_ready = 60; c_seed = 8;
        book_on = 1;
        wr(4'h0, 32'h1);
        while (dut.u_parse.bad_chk < 3) @(negedge clk);   // somewhere in the middle, counters not 0
        sb_on = 0;
        c_count = 1024;
        run_case;                                          // writes COUNT and START again

        $display("%0d cases, %0d errors", n_cases, errors);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
