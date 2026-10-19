// ============================================================================
// tb_market_regs.v - tests rtl/mmio/market_regs.v: the feed unit and the order
//                    book as the core sees them, through the MMIO bus
//
// WHY: the core only ever sees the trading hardware through these registers. A
// wrong address, a STATUS bit that clears at the wrong moment (or twice), a level
// select that picks the wrong level, a decision that isn't stamped: the program
// would make decisions on wrong data and the latency numbers would be wrong.
//
// The bus is driven like the core drives it (rtl/core/RISCV_CPU.v): a store is
// one cycle of en + wen; a load is en + ren with rd_strobe in the one cycle its
// data is taken. The feed is tb/vectors/feed_test/feed.hex; the book at the end
// of a run comes from the Python models (tb/vectors/book/feed_exp_s3.txt, last
// line).
//
// Tests:
//   M1 reset: every register reads 0, hit only for the feed and lane L addresses,
//      other MMIO addresses (UART, counter, SYS, lane M) are not ours and read 0
//   M2 CFG reads back; LEVEL select; SIGNAL keeps 1 / 2 and pulses stamp_out once
//      per write, ignores other values (no stamp)
//   M3 a whole run for stock 3: STATUS / COUNT of the feed; at the end BID, ASK,
//      DEPTH, LAST, CNT, the level counts and every level (through LEVEL) equal the
//      Python model; stamp_in pulses exactly when the book changes for stock 3
//   M4 STATUS bit0: set by a book change, stays set until a STATUS read takes it
//      (a load cycle without rd_strobe doesn't clear it), cleared by that read; a
//      change in the very cycle of the read wins (bit stays set)
//   M5 starting the feed and writing CFG empty the book and clear STATUS bit0
//
// Run:  python scripts/run_tests.py market_regs
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_market_regs;
    localparam T = 10, DEPTH = 8;
    localparam [31:0] FEED = 32'hF000_0070, LANE = 32'hF000_0100;

    reg clk = 0;
    always #(T/2) clk = ~clk;

    reg         rst = 1, en = 0, wen = 0, ren = 0, rd_strobe = 0;
    reg  [31:0] addr = 0, wdata = 0;
    wire [31:0] rdata;
    wire        hit, stamp_in, stamp_out;

    market_regs #(.DEPTH(DEPTH)) dut (.clk(clk), .rst(rst), .en(en), .wen(wen), .ren(ren),
        .rd_strobe(rd_strobe), .addr(addr), .wdata(wdata), .rdata(rdata), .hit(hit),
        .stamp_in(stamp_in), .stamp_out(stamp_out));

    integer errors = 0, i, r, efd, n_lines;
    reg [8*512-1:0] vec_dir, fname;
    reg [31:0] v;

    task fail(input [8*64-1:0] msg);
        begin
            errors = errors + 1;
            if (errors <= 12) $display("FAIL %0s (t=%0t)", msg, $time);
        end
    endtask

    // a store: one cycle of en + wen
    task wr(input [31:0] a, input [31:0] d);
        begin
            @(negedge clk); en = 1; wen = 1; addr = a; wdata = d;
            @(negedge clk); en = 0; wen = 0;
        end
    endtask

    // a load: the value is taken (rd_strobe) in its cycle; returns rdata of that cycle
    task rd(input [31:0] a, output [31:0] d);
        begin
            @(negedge clk); en = 1; ren = 1; rd_strobe = 1; addr = a;
            #1 d = rdata;
            @(negedge clk); en = 0; ren = 0; rd_strobe = 0;
        end
    endtask

    // ---- watchers ----
    integer n_stamp_in = 0, n_stamp_out = 0, n_book_changes = 0;
    always @(posedge clk) begin
        if (stamp_in) n_stamp_in = n_stamp_in + 1;
        if (stamp_out) n_stamp_out = n_stamp_out + 1;
        if (dut.u_book.updated) n_book_changes = n_book_changes + 1;
    end

    // one clock edge with the book's `updated` high (as if a message of our stock was
    // applied): force it for the edge, then put it back to 0 right after the edge
    task pulse_updated_now;          // call just before a rising edge (after a falling edge)
        begin
            force dut.u_book.updated = 1'b1;
            @(posedge clk); #1;
            release dut.u_book.updated;
            dut.u_book.updated = 1'b0;
        end
    endtask

    initial begin
        #(T * 100_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    reg [63:0] feed_buf [0:1023];
    integer e_total, e_ours, e_bn, e_an, e_ov, e_ms, e_lt, v1, v2;
    reg [15:0] e_bp [0:DEPTH-1], e_bq [0:DEPTH-1], e_ap [0:DEPTH-1], e_aq [0:DEPTH-1];
    integer line;
    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        for (i = 0; i < 1024; i = i + 1) feed_buf[i] = 64'h0;
        $sformat(fname, "%0s/feed_test/feed.hex", vec_dir);
        $readmemh(fname, feed_buf);
        for (i = 0; i < 1024; i = i + 1) dut.u_feed.u_mem.mem[i] = feed_buf[i];
        // the book the model ends with for stock 3 (last line of feed_exp_s3.txt)
        $sformat(fname, "%0s/book/feed_exp_s3.txt", vec_dir);
        efd = $fopen(fname, "r");
        if (efd == 0) begin
            $display("FAIL cannot open %0s (run python model/gen_book_vectors.py)", fname);
            $display("TEST FAILED");
            $finish;
        end
        r = $fscanf(efd, "%d %d\n", e_total, e_ours);
        for (line = 0; line < e_total; line = line + 1) begin
            r = $fscanf(efd, "%h %h %h %h %h", e_bn, e_an, e_ov, e_ms, e_lt);
            for (i = 0; i < DEPTH; i = i + 1) begin r = $fscanf(efd, "%h %h", v1, v2); e_bp[i] = v1; e_bq[i] = v2; end
            for (i = 0; i < DEPTH; i = i + 1) begin r = $fscanf(efd, "%h %h", v1, v2); e_ap[i] = v1; e_aq[i] = v2; end
        end
        $fclose(efd);

        // M1
        repeat (3) @(negedge clk);
        rst = 0;
        for (i = 0; i < 16; i = i + 4) begin rd(FEED + i, v); if (v !== 0) fail("M1 feed register not 0"); end
        for (i = 0; i < 64; i = i + 4) begin rd(LANE + i, v); if (v !== 0) fail("M1 lane register not 0"); end
        @(negedge clk); en = 1; ren = 1;
        addr = FEED + 8;          #1 if (!hit) fail("M1 feed address not ours");
        addr = LANE + 32'h3C;     #1 if (!hit) fail("M1 lane address not ours");
        addr = 32'hF000_0000;     #1 if (hit || rdata !== 0) fail("M1 UART address taken");
        addr = 32'hF000_0040;     #1 if (hit || rdata !== 0) fail("M1 counter address taken");
        addr = 32'hF000_0080;     #1 if (hit || rdata !== 0) fail("M1 0x80 taken");
        addr = 32'hF000_0200;     #1 if (hit || rdata !== 0) fail("M1 lane M address taken");
        en = 0;                   #1 if (hit) fail("M1 hit without en");
        ren = 0;

        // M2
        wr(LANE + 32'h20, 32'hFFFF_FFE5); rd(LANE + 32'h20, v);
        if (v !== 32'd5) fail("M2 CFG does not read back [4:0]");
        wr(LANE + 32'h3C, 32'd2); rd(LANE + 32'h3C, v);
        if (v !== 32'd2 || n_stamp_out != 1) fail("M2 SIGNAL 2 not kept or not stamped once");
        wr(LANE + 32'h3C, 32'd7); rd(LANE + 32'h3C, v);
        if (v !== 32'd2 || n_stamp_out != 1) fail("M2 SIGNAL 7 not ignored");
        wr(LANE + 32'h3C, 32'h0101_0101); rd(LANE + 32'h3C, v);
        if (v !== 32'd2 || n_stamp_out != 1) fail("M2 SIGNAL with high bits set not ignored");
        wr(LANE + 32'h3C, 32'd1); rd(LANE + 32'h3C, v);
        if (v !== 32'd1 || n_stamp_out != 2) fail("M2 SIGNAL 1 not kept or not stamped");

        // M3: a whole run for stock 3
        wr(LANE + 32'h20, 3);
        wr(FEED + 4, 1024);
        rd(FEED + 4, v); if (v !== 1024) fail("M3 COUNT");
        n_stamp_in = 0; n_book_changes = 0;
        wr(FEED + 0, 1);
        rd(FEED + 8, v); if (v[0] !== 1'b1 || v[1] !== 1'b0) fail("M3 feed not running after START");
        v = 0;
        while (!v[1]) rd(FEED + 8, v);
        repeat (3) @(negedge clk);
        if (n_stamp_in != e_ours || n_book_changes != e_ours) begin
            $display("  stamp_in %0d, book changes %0d, want %0d", n_stamp_in, n_book_changes, e_ours);
            fail("M3 stamp_in is not one per book change of stock 3");
        end
        rd(LANE + 32'h00, v);
        if (v[15:8] !== e_bn || v[23:16] !== e_an || v[0] !== 1'b1) fail("M3 STATUS levels / changed bit");
        rd(LANE + 32'h04, v); if (v !== e_bp[0]) fail("M3 BID");
        rd(LANE + 32'h08, v); if (v !== e_ap[0]) fail("M3 ASK");
        rd(LANE + 32'h0C, v); if (v !== {e_aq[0], e_bq[0]}) fail("M3 DEPTH");
        rd(LANE + 32'h14, v); if (v !== e_lt) fail("M3 LAST");
        rd(LANE + 32'h1C, v); if (v !== {e_ms[15:0], e_ov[15:0]}) fail("M3 CNT");
        rd(LANE + 32'h10, v); if (v !== 0) fail("M3 IND not 0");
        for (i = 0; i < DEPTH; i = i + 1) begin
            wr(LANE + 32'h18, i);         rd(LANE + 32'h18, v);
            if (v !== {e_bq[i], e_bp[i]}) fail("M3 bid level through LEVEL");
            wr(LANE + 32'h18, 32'h100 | i); rd(LANE + 32'h18, v);
            if (v !== {e_aq[i], e_ap[i]}) fail("M3 ask level through LEVEL");
        end

        // M4: STATUS bit0
        rd(LANE + 32'h00, v); if (v[0] !== 1'b0) fail("M4 bit0 not cleared by the previous STATUS read");
        @(negedge clk); pulse_updated_now;
        @(negedge clk); en = 1; ren = 1; rd_strobe = 0; addr = LANE;      // a load cycle without the strobe
        @(negedge clk); en = 0; ren = 0;
        rd(LANE + 32'h00, v); if (v[0] !== 1'b1) fail("M4 bit0 not set, or cleared without rd_strobe");
        rd(LANE + 32'h00, v); if (v[0] !== 1'b0) fail("M4 bit0 not cleared by the STATUS read");
        // a change in the very cycle of the read: the read sees 0, the bit stays set
        @(negedge clk); en = 1; ren = 1; rd_strobe = 1; addr = LANE;
        #1 v = rdata;
        pulse_updated_now;                      // the change lands on the read's own edge
        @(negedge clk); en = 0; ren = 0; rd_strobe = 0;
        if (v[0] !== 1'b0) fail("M4 the read in the change cycle should still see 0");
        rd(LANE + 32'h00, v); if (v[0] !== 1'b1) fail("M4 a change in the read cycle was lost");

        // M5: START and CFG empty the book and clear bit0
        @(negedge clk); pulse_updated_now;
        wr(FEED + 4, 0);
        wr(FEED + 0, 1);                       // COUNT 0: done at once, book emptied
        rd(LANE + 32'h00, v); if (v !== 0) fail("M5 START did not empty the book / clear bit0");
        rd(FEED + 8, v); if (v[1:0] !== 2'b10) fail("M5 COUNT 0 not done at once");
        wr(FEED + 4, 300); wr(FEED + 0, 1);
        v = 0;
        while (!v[1]) rd(FEED + 8, v);
        rd(LANE + 32'h00, v); if (v[15:8] == 0) fail("M5 no book after a 300-message run");
        wr(LANE + 32'h20, 4);
        rd(LANE + 32'h00, v); if (v !== 0) fail("M5 CFG did not empty the book / clear bit0");
        rd(LANE + 32'h04, v); if (v !== 0) fail("M5 BID not 0 after CFG");

        $display("%0d errors", errors);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
