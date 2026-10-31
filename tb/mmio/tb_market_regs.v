// ============================================================================
// tb_market_regs.v - tests rtl/mmio/market_regs.v: the feed unit, the class table
//                    and the three lanes as the cores see them, through their MMIO buses
//
// WHY: the core only ever sees the trading hardware through these registers. A
// wrong address, a lane answering for another lane, a STATUS bit that clears at
// the wrong moment, a level select that picks the wrong level, a decision that
// isn't stamped: the program would make decisions on wrong data and the latency
// numbers would be wrong.
//
// The bus is driven like the core drives it (rtl/core/RISCV_CPU.v): a store is
// one cycle of en + wen; a load is en + ren with rd_strobe in the one cycle its
// data is taken. The cycle counter input is a counter in this testbench. The feed
// is tb/vectors/feed_test/feed.hex; the books at the end of a run come from the
// Python models (tb/vectors/book/lane_exp_<lane>.txt, last line; lane depths 16 / 8 / 4).
//
// Tests:
//   M1 reset: every register reads 0 except the class table (all 3 = ignore) and
//      lane L's IND (k = 3, Step 19);
//      hit only for the feed, classifier and lane L / M / H addresses; other MMIO
//      addresses (UART, counter, mailbox, 0x80, 0x400, 0xF000_1100) are not ours
//   M2 for each lane: CFG reads back; LEVEL; SIGNAL keeps 1 / 2 and stamps that
//      lane's TOUT with the cycle counter, ignores other values; only lane L's
//      decisions pulse stamp_out
//   M3 a whole run: stock 3 -> L, 6 -> M, 9 -> H, the rest ignored. At the end
//      every lane's BID, ASK, DEPTH, LAST, CNT, level counts and every level equal
//      the Python model for its stock; IGN = the other stocks' messages; each lane's
//      book changed exactly once per message of its stock; TIN = cycle counter at
//      its last change; stamp_in = lane L's changes; lane L's IND = the Python EMA of
//      the whole run (k 3, lane_ema_L.txt); lane M's IND = the Python history count and
//      slope (lane_mom_M.txt, Step 20); lane H's IND = the Python jump detector with
//      T 40, N 0 (lane_jump_H.txt, Step 21)
//   M4 STATUS bit0 of each lane: set by its book's change only, stays set until a
//      STATUS read of that lane takes it (no rd_strobe: no clear; another lane's
//      read: no clear); a change in the very cycle of the read wins
//   M5 START empties all three books; CFG of one lane empties only that book
//   M6 class table: write / read back both words; IGN and +C can't be written
//   M7 (Step 15, three cores) who may use what: core M / H only their own lane and the
//      feed STATUS; core L can't touch lane M / H while that core runs (no hit, reads
//      0, writes ignored) and can once it has finished; each core's read data goes to
//      that core only; lane i's stamps use core i's counter
//   M8 KILL: SIGNAL writes ignored (no stamp, value kept) while it is set
//   M9 (Step 19) lane L's IND: writing k keeps the average and the book; START and
//      CFG empty it; only core L's lane L port sets k (lanes M / H ignore IND writes).
//      (Step 20) a second run gives lane M the same slope; an IND write doesn't
//      change it; CFG empties the history
//   M10 (Step 21) lane H's jump detector: a whole run with T 0, N 15 (set through IND)
//      ends cooling with the Python state; a decision then is ignored (no stamp,
//      SIGNAL kept); changing N doesn't end a running cool-down; CFG ends it and
//      decisions are taken again
//   M11 (Step 22) risk checks on a real book: lane L's position limit both ways (a
//      reject isn't stored, is counted, gives its reason; lane L keeps only RISK [7:0]);
//      lane H's size, band (price from BID / ASK) and rate (token bucket) rules, the
//      price 0 = best price; RATE of lane M reads 0; START resets positions and rejects
//   M12 (Step 28) lane H's interrupt latch (IRQ 0x40, IRQ_T 0x44): a jump sets pending
//      even while disabled, the line (irq_h) is pending AND enable; writing bit0 = 1
//      clears, bit0 = 0 keeps pending; after a whole run IRQ_T = core H's counter at
//      the last jump; a jump on the clear's own edge wins; START and CFG don't touch
//      it; lanes L / M have no latch; core M can't write it, core H can
// M1-M6 drive core L's bus, with cores M and H "finished" (core L may use every lane).
//
// Run:  python scripts/run_tests.py market_regs
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_market_regs;
    localparam T = 10, DEPTH = 16;     // levels read per side: the deepest lane (Step 18)
    localparam [31:0] FEED = 32'hF000_0070, CLS = 32'hF000_0060;

    reg clk = 0;
    always #(T/2) clk = ~clk;

    reg         rst = 1, en = 0, wen = 0, ren = 0, rd_strobe = 0;     // core L's bus
    reg  [31:0] addr = 0, wdata = 0, cycle = 0;
    reg  [2:0]  en12 = 0, wen12 = 0, ren12 = 0, stb12 = 0;           // cores M ([1]) and H ([2])
    reg  [31:0] addr1 = 0, addr2 = 0, wdata1 = 0, wdata2 = 0;
    reg  [2:0]  owner_done = 3'b110;
    reg         kill = 0;
    wire [95:0] rd_all;
    wire [2:0]  hit_all, st_in, st_out;
    wire [31:0] rdata = rd_all[31:0];
    wire        hit = hit_all[0], stamp_in = st_in[0], stamp_out = st_out[0];
    wire        irq_h;

    market_regs dut (.clk(clk), .rst(rst),
        .en({en12[2], en12[1], en}), .wen({wen12[2], wen12[1], wen}), .ren({ren12[2], ren12[1], ren}),
        .rd_strobe({stb12[2], stb12[1], rd_strobe}), .addr({addr2, addr1, addr}), .wdata({wdata2, wdata1, wdata}),
        .rdata(rd_all), .hit(hit_all), .owner_done(owner_done), .kill(kill),
        .cycle({cycle + 32'h2000_0000, cycle + 32'h1000_0000, cycle}), .stamp_in(st_in), .stamp_out(st_out),
        .irq_h(irq_h));

    always @(posedge clk) cycle <= cycle + 1;

    integer errors = 0, i, l, r, efd, n_lines, s;
    reg [8*512-1:0] vec_dir, fname;
    reg [31:0] v, w, lo;
    reg [15:0] midp;

    function [31:0] LANE(input integer lane);
        LANE = 32'hF000_0100 + 32'h100 * lane;
    endfunction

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

    // ---- watchers: book changes per lane, the cycle value at the last one, stamps ----
    wire [2:0] upd = dut.updated;
    integer n_stamp_in = 0, n_stamp_out = 0;
    integer n_chg [0:2];
    reg [31:0] last_chg [0:2];
    always @(posedge clk) begin
        if (stamp_in) n_stamp_in = n_stamp_in + 1;
        if (stamp_out) n_stamp_out = n_stamp_out + 1;
        for (s = 0; s < 3; s = s + 1)
            if (upd[s]) begin n_chg[s] = n_chg[s] + 1; last_chg[s] = cycle + 32'h1000_0000 * s; end
    end

    // lane H's jumps (Step 28): how many, and core H's counter at the last one
    integer n_jmp_h = 0;
    reg [31:0] last_jmp_h = 0;
    always @(posedge clk)
        if (dut.jmp_jumped) begin n_jmp_h = n_jmp_h + 1; last_jmp_h = cycle + 32'h2000_0000; end

    // a jump forced on the next rising edge (Step 28), optionally with a store in that cycle
    task jump_now(input do_wr, input [31:0] a, input [31:0] d);
        begin
            @(negedge clk);
            force dut.jmp_jumped = 1'b1;
            if (do_wr) begin en = 1; wen = 1; addr = a; wdata = d; end
            @(negedge clk);
            release dut.jmp_jumped;
            en = 0; wen = 0;
        end
    endtask

    // one clock edge with lane `lane`'s book `updated` high (as if a message of its
    // stock was applied): force it for the edge, then let it go right after
    task pulse_updated_now(input integer lane);          // call just before a rising edge
        begin
            case (lane)
                0: force dut.u_lanes.lane[0].u_book.updated = 1'b1;
                1: force dut.u_lanes.lane[1].u_book.updated = 1'b1;
                default: force dut.u_lanes.lane[2].u_book.updated = 1'b1;
            endcase
            @(posedge clk); #1;
            case (lane)
                0: begin release dut.u_lanes.lane[0].u_book.updated; dut.u_lanes.lane[0].u_book.updated = 1'b0; end
                1: begin release dut.u_lanes.lane[1].u_book.updated; dut.u_lanes.lane[1].u_book.updated = 1'b0; end
                default: begin release dut.u_lanes.lane[2].u_book.updated; dut.u_lanes.lane[2].u_book.updated = 1'b0; end
            endcase
        end
    endtask

    initial begin
        #(T * 200_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    reg [63:0] feed_buf [0:1023];
    integer e_ema_v, e_ema_a, e_mom_v, e_mom_n, e_mom_s;
    integer e_jmp_s [0:1], e_jmp_c [0:1], e_jmp_n [0:1];
    integer e_total, e_ours [0:2], e_bn [0:2], e_an [0:2], e_ov [0:2], e_ms [0:2], e_lt [0:2], v1, v2, line;
    reg [15:0] e_bp [0:3*DEPTH-1], e_bq [0:3*DEPTH-1], e_ap [0:3*DEPTH-1], e_aq [0:3*DEPTH-1];
    integer syms [0:2];
    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        for (i = 0; i < 1024; i = i + 1) feed_buf[i] = 64'h0;
        $sformat(fname, "%0s/feed_test/feed.hex", vec_dir);
        $readmemh(fname, feed_buf);
        for (i = 0; i < 1024; i = i + 1) dut.u_lanes.u_feed.u_mem.mem[i] = feed_buf[i];
        // the books the model ends with for stocks 3, 6, 9 at their lane's depth 16 / 8 / 4
        // (last line of lane_exp_<L|M|H>.txt; 16 levels per side, 0 0 past a lane's depth)
        syms[0] = 3; syms[1] = 6; syms[2] = 9;
        for (l = 0; l < 3; l = l + 1) begin
            n_chg[l] = 0; last_chg[l] = 0;
            $sformat(fname, "%0s/book/lane_exp_%0s.txt", vec_dir, l == 0 ? "L" : l == 1 ? "M" : "H");
            efd = $fopen(fname, "r");
            if (efd == 0) begin
                $display("FAIL cannot open %0s (run python model/gen_book_vectors.py)", fname);
                $display("TEST FAILED");
                $finish;
            end
            r = $fscanf(efd, "%d %d\n", e_total, e_ours[l]);
            for (line = 0; line < e_total; line = line + 1) begin
                r = $fscanf(efd, "%h %h %h %h %h", e_bn[l], e_an[l], e_ov[l], e_ms[l], e_lt[l]);
                for (i = 0; i < DEPTH; i = i + 1) begin
                    r = $fscanf(efd, "%h %h", v1, v2); e_bp[l*DEPTH+i] = v1; e_bq[l*DEPTH+i] = v2;
                end
                for (i = 0; i < DEPTH; i = i + 1) begin
                    r = $fscanf(efd, "%h %h", v1, v2); e_ap[l*DEPTH+i] = v1; e_aq[l*DEPTH+i] = v2;
                end
            end
            $fclose(efd);
        end
        // lane L's EMA at the end of that run (k 3), from the Python model
        $sformat(fname, "%0s/book/lane_ema_L.txt", vec_dir);
        efd = $fopen(fname, "r");
        if (efd == 0) begin $display("FAIL cannot open %0s", fname); $display("TEST FAILED"); $finish; end
        r = $fscanf(efd, "%h %h", e_ema_v, e_ema_a);
        $fclose(efd);
        // lane M's history + slope at the end of that run, from the Python model
        $sformat(fname, "%0s/book/lane_mom_M.txt", vec_dir);
        efd = $fopen(fname, "r");
        if (efd == 0) begin $display("FAIL cannot open %0s", fname); $display("TEST FAILED"); $finish; end
        r = $fscanf(efd, "%h %h %h", e_mom_v, e_mom_n, e_mom_s);
        $fclose(efd);
        // lane H's jump detector at the end of that run: T 40 N 0, and T 0 N 15
        $sformat(fname, "%0s/book/lane_jump_H.txt", vec_dir);
        efd = $fopen(fname, "r");
        if (efd == 0) begin $display("FAIL cannot open %0s", fname); $display("TEST FAILED"); $finish; end
        for (i = 0; i < 2; i = i + 1) r = $fscanf(efd, "%h %h %h", e_jmp_s[i], e_jmp_c[i], e_jmp_n[i]);
        $fclose(efd);

        // ---- M1 ----
        repeat (3) @(negedge clk);
        rst = 0;
        for (i = 0; i < 16; i = i + 4) begin rd(FEED + i, v); if (v !== 0) fail("M1 feed register not 0"); end
        rd(CLS + 0, v); if (v !== 32'hFFFF_FFFF) fail("M1 CLS_LO not all ignore");
        rd(CLS + 4, v); if (v !== 32'hFFFF_FFFF) fail("M1 CLS_HI not all ignore");
        rd(CLS + 8, v); if (v !== 0) fail("M1 IGN not 0");
        rd(CLS + 12, v); if (v !== 0) fail("M1 CLS +C not 0");
        for (l = 0; l < 3; l = l + 1)
            for (i = 0; i < 64; i = i + 4) begin
                rd(LANE(l) + i, v);
                if (l == 0 && i == 16) begin if (v !== {3'b0, 4'd3, 25'b0}) fail("M1 lane L IND not k 3"); end
                else if (v !== 0) fail("M1 lane register not 0");
            end
        @(negedge clk); en = 1; ren = 1;
        addr = FEED + 8;          #1 if (!hit) fail("M1 feed address not ours");
        addr = CLS + 8;           #1 if (!hit) fail("M1 classifier address not ours");
        addr = LANE(0) + 32'h3C;  #1 if (!hit) fail("M1 lane L address not ours");
        addr = LANE(1) + 32'h24;  #1 if (!hit) fail("M1 lane M address not ours");
        addr = LANE(2);           #1 if (!hit) fail("M1 lane H address not ours");
        addr = 32'hF000_0000;     #1 if (hit || rdata !== 0) fail("M1 UART address taken");
        addr = 32'hF000_0040;     #1 if (hit || rdata !== 0) fail("M1 counter address taken");
        addr = 32'hF000_0050;     #1 if (hit || rdata !== 0) fail("M1 mailbox address taken");
        addr = 32'hF000_0080;     #1 if (hit || rdata !== 0) fail("M1 0x80 taken");
        addr = 32'hF000_0400;     #1 if (hit || rdata !== 0) fail("M1 0x400 taken");
        addr = 32'hF000_1100;     #1 if (hit || rdata !== 0) fail("M1 0xF000_1100 taken");
        addr = 32'hE000_0100;     #1 if (hit) fail("M1 0xE000_0100 taken");
        en = 0; addr = LANE(1);   #1 if (hit) fail("M1 hit without en");
        ren = 0;

        // ---- M2: per lane CFG, LEVEL select, SIGNAL + TOUT ----
        for (l = 0; l < 3; l = l + 1) begin
            wr(LANE(l) + 32'h20, 32'hFFFF_FFE0 | (5 + l));
        end
        for (l = 0; l < 3; l = l + 1) begin
            rd(LANE(l) + 32'h20, v); if (v !== 5 + l) fail("M2 CFG does not read back [4:0] (or lanes mixed up)");
        end
        n_stamp_out = 0;
        for (l = 0; l < 3; l = l + 1) begin
            @(negedge clk); en = 1; wen = 1; addr = LANE(l) + 32'h3C; wdata = 2 - (l % 2); w = cycle + 32'h1000_0000 * l;
            @(negedge clk); en = 0; wen = 0;
            rd(LANE(l) + 32'h3C, v); if (v !== 2 - (l % 2)) fail("M2 SIGNAL not kept");
            rd(LANE(l) + 32'h28, v); if (v !== w) fail("M2 TOUT not the cycle of the SIGNAL write");
            wr(LANE(l) + 32'h3C, 32'd7);
            rd(LANE(l) + 32'h3C, v); if (v !== 2 - (l % 2)) fail("M2 SIGNAL 7 not ignored");
            rd(LANE(l) + 32'h28, v); if (v !== w) fail("M2 SIGNAL 7 stamped TOUT");
            wr(LANE(l) + 32'h3C, 32'h0101_0105);           // [7:2] not 0: not a decision (Step 22)
            rd(LANE(l) + 32'h3C, v); if (v !== 2 - (l % 2)) fail("M2 SIGNAL with [7:2] set not ignored");
        end
        if (n_stamp_out != 1) fail("M2 stamp_out must be lane L's decisions only");
        for (l = 0; l < 3; l = l + 1) begin
            rd(LANE(l) + 32'h3C, v); if (v !== 2 - (l % 2)) fail("M2 a lane's SIGNAL changed by another lane");
        end

        // ---- M3: a whole run, stock 3 -> L, 6 -> M, 9 -> H, the rest ignored ----
        lo = 32'hFFFF_FFFF;
        lo[7:6] = 2'd0; lo[13:12] = 2'd1; lo[19:18] = 2'd2;
        wr(CLS + 0, lo);
        for (l = 0; l < 3; l = l + 1) wr(LANE(l) + 32'h20, syms[l]);
        wr(FEED + 4, 1024);
        rd(FEED + 4, v); if (v !== 1024) fail("M3 COUNT");
        n_stamp_in = 0;
        for (l = 0; l < 3; l = l + 1) n_chg[l] = 0;
        wr(FEED + 0, 1);
        rd(FEED + 8, v); if (v[0] !== 1'b1 || v[1] !== 1'b0) fail("M3 feed not running after START");
        v = 0;
        while (!v[1]) rd(FEED + 8, v);
        repeat (3) @(negedge clk);
        if (n_stamp_in != e_ours[0]) begin
            $display("  stamp_in %0d, want %0d", n_stamp_in, e_ours[0]); fail("M3 stamp_in is not lane L's changes");
        end
        rd(CLS + 8, v);
        if (v !== e_total - e_ours[0] - e_ours[1] - e_ours[2]) begin
            $display("  IGN %0d, want %0d", v, e_total - e_ours[0] - e_ours[1] - e_ours[2]); fail("M3 IGN");
        end
        for (l = 0; l < 3; l = l + 1) begin
            if (n_chg[l] != e_ours[l]) begin
                $display("  lane %0d: %0d book changes, want %0d", l, n_chg[l], e_ours[l]); fail("M3 book changes per lane");
            end
            rd(LANE(l) + 32'h00, v);
            if (v[15:8] !== e_bn[l] || v[23:16] !== e_an[l] || v[0] !== 1'b1) fail("M3 STATUS levels / changed bit");
            rd(LANE(l) + 32'h04, v); if (v !== e_bp[l*DEPTH]) fail("M3 BID");
            rd(LANE(l) + 32'h08, v); if (v !== e_ap[l*DEPTH]) fail("M3 ASK");
            rd(LANE(l) + 32'h0C, v); if (v !== {e_aq[l*DEPTH], e_bq[l*DEPTH]}) fail("M3 DEPTH");
            rd(LANE(l) + 32'h14, v); if (v !== e_lt[l]) fail("M3 LAST");
            rd(LANE(l) + 32'h1C, v); if (v !== {e_ms[l][15:0], e_ov[l][15:0]}) fail("M3 CNT");
            rd(LANE(l) + 32'h10, v);
            while (l == 1 && v[30]) rd(LANE(l) + 32'h10, v);     // lane M: wait for the last slope to finish
            if (l == 0) begin if (v !== {e_ema_v[0], 2'b0, 4'd3, e_ema_a[24:0]}) begin $display("  IND %h, want valid %0d avg %h", v, e_ema_v, e_ema_a); fail("M3 lane L IND not the Python EMA"); end end
            else if (l == 1) begin if (v !== {e_mom_v[0], 1'b0, e_mom_n[4:0], e_mom_s[24:0]}) begin $display("  IND %h, want valid %0d count %0d slope %h", v, e_mom_v, e_mom_n, e_mom_s); fail("M3 lane M IND not the Python slope"); end end
            else if (v !== {e_jmp_c[0] != 0, 3'b0, e_jmp_n[0][7:0], e_jmp_c[0][3:0], e_jmp_s[0][15:0]}) begin
                $display("  IND %h", v); fail("M3 lane H IND not the Python jump state");
            end
            rd(LANE(l) + 32'h24, v); if (v !== last_chg[l]) fail("M3 TIN not the cycle of the last change");
            for (i = 0; i < DEPTH; i = i + 1) begin
                wr(LANE(l) + 32'h18, i);         rd(LANE(l) + 32'h18, v);
                if (v !== {e_bq[l*DEPTH+i], e_bp[l*DEPTH+i]}) fail("M3 bid level through LEVEL");
                wr(LANE(l) + 32'h18, 32'h100 | i); rd(LANE(l) + 32'h18, v);
                if (v !== {e_aq[l*DEPTH+i], e_ap[l*DEPTH+i]}) fail("M3 ask level through LEVEL");
            end
        end

        // each lane keeps its own LEVEL select: set all three, then read them back
        wr(LANE(0) + 32'h18, 32'h001); wr(LANE(1) + 32'h18, 32'h105); wr(LANE(2) + 32'h18, 32'h102);
        rd(LANE(0) + 32'h18, v); if (v !== {e_bq[0*DEPTH+1], e_bp[0*DEPTH+1]}) fail("M3 lane L's LEVEL changed by another lane");
        rd(LANE(1) + 32'h18, v); if (v !== {e_aq[1*DEPTH+5], e_ap[1*DEPTH+5]}) fail("M3 lane M's LEVEL changed by another lane");
        rd(LANE(2) + 32'h18, v); if (v !== {e_aq[2*DEPTH+2], e_ap[2*DEPTH+2]}) fail("M3 lane H's LEVEL");

        // ---- M4: STATUS bit0 per lane ----
        for (l = 0; l < 3; l = l + 1) begin
            rd(LANE(l) + 32'h00, v); if (v[0] !== 1'b0) fail("M4 bit0 not cleared by the previous STATUS read");
        end
        for (l = 0; l < 3; l = l + 1) begin
            @(negedge clk); pulse_updated_now(l);
            for (i = 0; i < 3; i = i + 1)
                if (i != l) begin
                    rd(LANE(i) + 32'h00, v); if (v[0] !== 1'b0) fail("M4 another lane's change set this lane's bit");
                end
            @(negedge clk); en = 1; ren = 1; rd_strobe = 0; addr = LANE(l);    // a load cycle without the strobe
            @(negedge clk); en = 0; ren = 0;
            rd(LANE(l) + 32'h00, v); if (v[0] !== 1'b1) fail("M4 bit0 not set, or cleared without rd_strobe / by another lane");
            rd(LANE(l) + 32'h00, v); if (v[0] !== 1'b0) fail("M4 bit0 not cleared by the STATUS read");
            // a change in the very cycle of the read: the read sees 0, the bit stays set
            @(negedge clk); en = 1; ren = 1; rd_strobe = 1; addr = LANE(l);
            #1 v = rdata;
            pulse_updated_now(l);
            @(negedge clk); en = 0; ren = 0; rd_strobe = 0;
            if (v[0] !== 1'b0) fail("M4 the read in the change cycle should still see 0");
            rd(LANE(l) + 32'h00, v); if (v[0] !== 1'b1) fail("M4 a change in the read cycle was lost");
        end

        // ---- M5: START empties all books; CFG empties one ----
        for (l = 0; l < 3; l = l + 1) begin @(negedge clk); pulse_updated_now(l); end
        wr(FEED + 4, 0);
        wr(FEED + 0, 1);                       // COUNT 0: done at once, books emptied
        for (l = 0; l < 3; l = l + 1) begin
            rd(LANE(l) + 32'h00, v); if (v !== 0) fail("M5 START did not empty a book / clear bit0");
        end
        rd(FEED + 8, v); if (v[1:0] !== 2'b10) fail("M5 COUNT 0 not done at once");
        wr(FEED + 4, 600); wr(FEED + 0, 1);
        v = 0;
        while (!v[1]) rd(FEED + 8, v);
        wr(LANE(1) + 32'h20, 4);
        rd(LANE(1) + 32'h00, v); if (v !== 0) fail("M5 CFG did not empty lane M's book / clear bit0");
        rd(LANE(1) + 32'h04, v); if (v !== 0) fail("M5 BID not 0 after CFG");
        rd(LANE(0) + 32'h00, v); if (v[15:8] == 0) fail("M5 CFG of lane M emptied lane L");
        rd(LANE(2) + 32'h00, v); if (v[15:8] == 0 && v[23:16] == 0) fail("M5 CFG of lane M emptied lane H");

        // ---- M6: class table registers ----
        wr(CLS + 0, 32'h1234_5678); wr(CLS + 4, 32'h9ABC_DEF0);
        wr(CLS + 8, 32'h5555_5555); wr(CLS + 12, 32'h7777_7777);
        rd(CLS + 0, v); if (v !== 32'h1234_5678) fail("M6 CLS_LO read back");
        rd(CLS + 4, v); if (v !== 32'h9ABC_DEF0) fail("M6 CLS_HI read back");
        rd(CLS + 12, v); if (v !== 0) fail("M6 +C reads 0");
        rd(CLS + 8, v); if (v == 32'h5555_5555) fail("M6 IGN can be written");

        // ---- M7: three cores ----
        owner_done = 3'b000;                                  // cores M and H run
        // core L can't use lane M now
        @(negedge clk); en = 1; ren = 1; addr = LANE(1) + 32'h20;
        #1 if (hit !== 1'b0 || rdata !== 0) fail("M7 core L reads lane M while core M runs");
        @(negedge clk); en = 0; ren = 0;
        wr(LANE(1) + 32'h20, 9);
        // core M: its lane, the feed STATUS, nothing else
        @(negedge clk); en12[1] = 1; ren12[1] = 1; addr1 = LANE(1) + 32'h20;
        #1 if (hit_all[1] !== 1'b1 || rd_all[63:32] !== 32'd4) fail("M7 core M can't read its lane (or core L's write got through)");
        if (rdata !== 0 || rd_all[95:64] !== 0) fail("M7 core M's read data reached another core");
        addr1 = FEED + 8;
        #1 if (hit_all[1] !== 1'b1 || rd_all[33] !== 1'b1) fail("M7 core M can't read the feed STATUS");
        addr1 = FEED + 4;
        #1 if (hit_all[1] !== 1'b0 || rd_all[63:32] !== 0) fail("M7 core M reads the feed COUNT");
        addr1 = CLS;
        #1 if (hit_all[1] !== 1'b0 || rd_all[63:32] !== 0) fail("M7 core M reads the class table");
        addr1 = LANE(2) + 32'h20;
        #1 if (hit_all[1] !== 1'b0 || rd_all[63:32] !== 0) fail("M7 core M reads lane H");
        addr1 = LANE(0) + 32'h20;
        #1 if (hit_all[1] !== 1'b0 || rd_all[63:32] !== 0) fail("M7 core M reads lane L");
        @(negedge clk); en12 = 0; ren12 = 0;
        // core M's writes: its CFG yes, START no
        @(negedge clk); en12[1] = 1; wen12[1] = 1; addr1 = LANE(1) + 32'h20; wdata1 = 7;
        @(negedge clk); addr1 = FEED + 0; wdata1 = 1;
        @(negedge clk); en12 = 0; wen12 = 0;
        rd(FEED + 8, v); if (v[1:0] !== 2'b10) fail("M7 core M could start the feed");
        rd(LANE(0) + 32'h00, v); if (v[15:8] == 0) fail("M7 a START from core M emptied lane L");
        owner_done = 3'b010;                                  // core M has finished: core L takes lane M
        rd(LANE(1) + 32'h20, v); if (v !== 32'd7) fail("M7 core L can't use lane M after core M finished");
        // a STATUS read by core H clears lane H's bit only, and core H's SIGNAL stamps its own counter
        @(negedge clk); pulse_updated_now(2);
        @(negedge clk); pulse_updated_now(0);
        @(negedge clk); en12[2] = 1; ren12[2] = 1; stb12[2] = 1; addr2 = LANE(2);
        #1 if (rd_all[64] !== 1'b1) fail("M7 core H doesn't see its STATUS bit");
        @(negedge clk); en12 = 0; ren12 = 0; stb12 = 0;
        rd(LANE(0) + 32'h00, v); if (v[0] !== 1'b1) fail("M7 core H's STATUS read cleared lane L");
        n_stamp_out = 0;
        @(negedge clk); en12[2] = 1; wen12[2] = 1; addr2 = LANE(2) + 32'h3C; wdata2 = 1; w = cycle + 32'h2000_0000;
        #1 if (st_out !== 3'b100) fail("M7 lane H's decision must stamp only lane H");
        @(negedge clk); en12 = 0; wen12 = 0;
        @(negedge clk); en12[2] = 1; ren12[2] = 1; addr2 = LANE(2) + 32'h28;
        #1 if (rd_all[95:64] !== w) fail("M7 lane H's TOUT is not core H's counter");
        @(negedge clk); en12 = 0; ren12 = 0;
        // ---- M8: KILL ----
        kill = 1;
        @(negedge clk); en12[2] = 1; wen12[2] = 1; addr2 = LANE(2) + 32'h3C; wdata2 = 2;
        #1 if (st_out !== 3'b000) fail("M8 a decision was stamped under KILL");
        @(negedge clk); en12 = 0; wen12 = 0;
        @(negedge clk); en12[2] = 1; ren12[2] = 1; addr2 = LANE(2) + 32'h3C;
        #1 if (rd_all[95:64] !== 32'd1) fail("M8 SIGNAL changed under KILL");
        @(negedge clk); en12 = 0; ren12 = 0;
        kill = 0;

        // ---- M9: lane L's EMA through IND (Step 19) ----
        owner_done = 3'b110;
        lo = 32'hFFFF_FFFF;
        lo[7:6] = 2'd0; lo[13:12] = 2'd1; lo[19:18] = 2'd2;
        wr(CLS + 0, lo); wr(CLS + 4, 32'hFFFF_FFFF);
        wr(LANE(0) + 32'h20, 3); wr(LANE(1) + 32'h20, 6); wr(LANE(2) + 32'h20, 9);
        rd(LANE(0) + 32'h10, v); if (v[31] !== 1'b0) fail("M9 CFG did not empty the EMA");
        if (v[28:25] !== 4'd3) fail("M9 k changed by CFG");
        wr(FEED + 4, 1024); wr(FEED + 0, 1);
        v = 0;
        while (!v[1]) rd(FEED + 8, v);
        rd(LANE(0) + 32'h10, v);
        if (v !== {e_ema_v[0], 2'b0, 4'd3, e_ema_a[24:0]}) fail("M9 a second run gives a different EMA");
        w = v;
        wr(LANE(0) + 32'h10, 32'hFFFF_FFF5);                 // k = 5 (only [3:0] counts)
        rd(LANE(0) + 32'h10, v);
        if (v[28:25] !== 4'd5) fail("M9 IND write did not set k");
        if (v[31] !== 1'b1 || v[24:0] !== w[24:0]) fail("M9 setting k changed the average");
        rd(LANE(0) + 32'h00, v); if (v[15:8] == 0) fail("M9 setting k emptied the book");
        // core M writing its own lane's IND (core M running): no k there, lane L untouched
        owner_done = 3'b000;
        @(negedge clk); en12[1] = 1; wen12[1] = 1; addr1 = LANE(1) + 32'h10; wdata1 = 9;
        @(negedge clk); en12 = 0; wen12 = 0;
        rd(LANE(0) + 32'h10, v); if (v[28:25] !== 4'd5) fail("M9 lane M's IND write changed lane L's k");
        owner_done = 3'b110;
        rd(LANE(1) + 32'h10, v);
        while (v[30]) rd(LANE(1) + 32'h10, v);                 // wait for the last slope to finish
        if (v !== {e_mom_v[0], 1'b0, e_mom_n[4:0], e_mom_s[24:0]}) begin $display("  lane M IND %h", v); fail("M9 lane M slope: 2nd run / IND write"); end
        rd(LANE(2) + 32'h10, v);
        if (v !== {e_jmp_c[0] != 0, 3'b0, e_jmp_n[0][7:0], e_jmp_c[0][3:0], e_jmp_s[0][15:0]}) fail("M9 lane H's jump state, 2nd run");
        wr(LANE(1) + 32'h20, 6);                             // CFG empties lane M's history
        rd(LANE(1) + 32'h10, v); if (v !== 0) fail("M9 CFG did not empty lane M's history");
        wr(FEED + 4, 0); wr(FEED + 0, 1);                    // START empties it, k stays
        rd(LANE(0) + 32'h10, v);
        if (v[31] !== 1'b0 || v[24:0] !== 0) fail("M9 START did not empty the EMA");
        if (v[28:25] !== 4'd5) fail("M9 START changed k");

        // ---- M10: lane H's jump detector and its block (Step 21) ----
        owner_done = 3'b110;
        wr(LANE(2) + 32'h10, {12'b0, 4'd15, 16'd0});           // T 0, N 15
        wr(FEED + 4, 1024); wr(FEED + 0, 1);
        v = 0;
        while (!v[1]) rd(FEED + 8, v);
        rd(LANE(2) + 32'h10, v);
        if (v !== {1'b1, 3'b0, e_jmp_n[1][7:0], e_jmp_c[1][3:0], e_jmp_s[1][15:0]}) begin
            $display("  IND %h, want step %h cool %h count %h", v, e_jmp_s[1], e_jmp_c[1], e_jmp_n[1]);
            fail("M10 lane H's jump state with T 0, N 15");
        end
        rd(LANE(2) + 32'h3C, w);
        n_stamp_out = 0;
        wr(LANE(2) + 32'h3C, (w == 1) ? 2 : 1);
        rd(LANE(2) + 32'h3C, v); if (v !== w) fail("M10 a decision while cooling was taken");
        wr(LANE(2) + 32'h10, {12'b0, 4'd0, 16'd40});           // N 0 now: the running cool-down stays
        wr(LANE(2) + 32'h3C, (w == 1) ? 2 : 1);
        rd(LANE(2) + 32'h3C, v); if (v !== w) fail("M10 changing N ended the cool-down");
        rd(LANE(2) + 32'h10, v); if (v[31] !== 1'b1) fail("M10 not cooling after the N write");
        wr(LANE(2) + 32'h20, 9);                               // CFG: emptied, cool-down over
        rd(LANE(2) + 32'h10, v); if (v !== 0) fail("M10 CFG did not empty lane H's detector");
        wr(LANE(2) + 32'h3C, (w == 1) ? 2 : 1);
        rd(LANE(2) + 32'h3C, v); if (v !== ((w == 1) ? 2 : 1)) fail("M10 a decision after the cool-down was ignored");

        // ---- M11: risk checks (Step 22) ----
        owner_done = 3'b110;
        wr(FEED + 4, 1024); wr(FEED + 0, 1);
        v = 0;
        while (!v[1]) rd(FEED + 8, v);
        // lane L: position limit 2
        wr(LANE(0) + 32'h30, 32'hFFFF_FF02);
        rd(LANE(0) + 32'h30, v); if (v !== 32'h2) fail("M11 lane L keeps more than RISK [7:0]");
        rd(LANE(0) + 32'h3C, w);
        wr(LANE(0) + 32'h3C, {16'd0, 8'd3, 8'd1});                   // buy 3: over the limit
        rd(LANE(0) + 32'h3C, v); if (v !== w) fail("M11 a rejected decision was stored");
        rd(LANE(0) + 32'h38, v); if (v !== {16'd1, 16'd0}) fail("M11 reject not counted / position moved");
        rd(LANE(0) + 32'h2C, v); if (v !== 32'h1) fail("M11 reason not 'position'");
        wr(LANE(0) + 32'h3C, {16'd0, 8'd2, 8'd1});                   // buy 2: taken
        rd(LANE(0) + 32'h3C, v); if (v !== {16'd0, 8'd2, 8'd1}) fail("M11 an accepted decision wasn't stored");
        rd(LANE(0) + 32'h38, v); if (v !== {16'd1, 16'd2}) fail("M11 position not 2");
        wr(LANE(0) + 32'h3C, {16'd0, 8'd5, 8'd2});                   // sell 5: -3, over the limit
        rd(LANE(0) + 32'h38, v); if (v !== {16'd2, 16'd2}) fail("M11 the limit on the short side");
        wr(LANE(0) + 32'h3C, {16'd0, 8'd4, 8'd2});                   // sell 4: -2, taken
        rd(LANE(0) + 32'h38, v); if (v !== {16'd2, 16'hFFFE}) fail("M11 position not -2");
        // lane H: size 3, band 5 around its middle price, 1 token every 200 cycles
        rd(LANE(2) + 32'h04, e_total); rd(LANE(2) + 32'h08, line);  // bid, ask (reuse two integers)
        if (e_total == 0 || line == 0) fail("M11 lane H's book is empty, can't test the band");
        midp = (e_total + line) / 2;
        wr(LANE(2) + 32'h30, {16'd5, 8'd3, 8'd0});
        wr(LANE(2) + 32'h34, {16'd200, 16'd1});
        rd(LANE(2) + 32'h34, v); if (v !== {16'd200, 16'd1}) fail("M11 RATE read back");
        rd(LANE(1) + 32'h34, v); if (v !== 0) fail("M11 lane M has a RATE");
        wr(LANE(2) + 32'h3C, {16'd0, 8'd4, 8'd1});                   // qty 4 > 3
        rd(LANE(2) + 32'h2C, v); if (v !== 32'h2) fail("M11 lane H size rule");
        wr(LANE(2) + 32'h3C, {midp + 16'd6, 8'd1, 8'd1});   // 6 above the middle (rounded down)
        rd(LANE(2) + 32'h2C, v); if (v[2] !== 1'b1) fail("M11 lane H band rule");
        wr(LANE(2) + 32'h3C, {midp, 8'd1, 8'd1});    // at the middle: taken, uses the token
        rd(LANE(2) + 32'h38, v); if (v[15:0] !== 16'd1) fail("M11 lane H decision at the middle not taken");
        wr(LANE(2) + 32'h3C, {midp, 8'd1, 8'd2});    // no token left
        rd(LANE(2) + 32'h2C, v); if (v !== 32'h8) fail("M11 lane H rate rule");
        rd(LANE(2) + 32'h38, v); if (v !== {16'd3, 16'd1}) fail("M11 lane H rejects / position");
        wr(FEED + 4, 0); wr(FEED + 0, 1);                              // START: back to 0
        rd(LANE(0) + 32'h38, v); if (v !== 0) fail("M11 START did not reset lane L's position");
        rd(LANE(2) + 32'h38, v); if (v !== 0) fail("M11 START did not reset lane H's position");
        rd(LANE(2) + 32'h30, v); if (v !== {16'd5, 8'd3, 8'd0}) fail("M11 START changed the limits");

        // ---- M12: lane H's interrupt latch (Step 28) ----
        owner_done = 3'b110;
        rd(LANE(2) + 32'h40, v);
        if (v !== 32'h1 || irq_h !== 1'b0) fail("M12 earlier jumps: want pending, disabled, line low");
        wr(LANE(2) + 32'h40, 32'h3);                            // enable + clear
        rd(LANE(2) + 32'h40, v); if (v !== 32'h2 || irq_h !== 1'b0) fail("M12 clear + enable");
        n_jmp_h = 0;
        wr(FEED + 4, 1024); wr(FEED + 0, 1);                    // a whole run, T 40
        v = 0;
        while (!v[1]) rd(FEED + 8, v);
        if (n_jmp_h == 0) fail("M12 no jumps in the run");
        rd(LANE(2) + 32'h40, v); if (v !== 32'h3 || irq_h !== 1'b1) fail("M12 a jump didn't raise the line");
        rd(LANE(2) + 32'h44, v); if (v !== last_jmp_h) fail("M12 IRQ_T is not core H's counter at the last jump");
        wr(LANE(2) + 32'h40, 32'h2);                            // bit0 = 0: pending stays
        rd(LANE(2) + 32'h40, v); if (v !== 32'h3) fail("M12 a write with bit0 = 0 cleared pending");
        wr(LANE(2) + 32'h40, 32'h0);                            // disable: line low, pending kept
        rd(LANE(2) + 32'h40, v); if (v !== 32'h1 || irq_h !== 1'b0) fail("M12 disable");
        wr(LANE(2) + 32'h40, 32'h3);
        rd(LANE(2) + 32'h40, v); if (v !== 32'h2 || irq_h !== 1'b0) fail("M12 clear");
        w = cycle;
        jump_now(1'b1, LANE(2) + 32'h40, 32'h3);                // a jump on the clear's own edge
        rd(LANE(2) + 32'h40, v); if (v !== 32'h3 || irq_h !== 1'b1) fail("M12 the jump on the clear's edge was lost");
        rd(LANE(2) + 32'h44, v); if (v !== w + 32'h2000_0001) fail("M12 IRQ_T of the forced jump");
        wr(FEED + 4, 0); wr(FEED + 0, 1);                       // START and CFG keep it
        wr(LANE(2) + 32'h20, 9);
        rd(LANE(2) + 32'h40, v); if (v !== 32'h3) fail("M12 START / CFG touched the latch");
        wr(LANE(0) + 32'h40, 32'h3); wr(LANE(1) + 32'h40, 32'h3);    // other lanes: nothing there
        rd(LANE(0) + 32'h40, v); if (v !== 0) fail("M12 lane L has an IRQ register");
        rd(LANE(1) + 32'h44, v); if (v !== 0) fail("M12 lane M has an IRQ_T register");
        rd(LANE(2) + 32'h40, v); if (v !== 32'h3) fail("M12 another lane's write reached lane H's latch");
        owner_done = 3'b000;                                    // cores M and H run
        @(negedge clk); en12[1] = 1; wen12[1] = 1; addr1 = LANE(2) + 32'h40; wdata1 = 32'h1;
        @(negedge clk); en12 = 0; wen12 = 0;
        @(negedge clk); en12[2] = 1; ren12[2] = 1; addr2 = LANE(2) + 32'h40;
        #1 if (rd_all[95:64] !== 32'h3) fail("M12 core M could write lane H's latch");
        @(negedge clk); en12 = 0; ren12 = 0;
        @(negedge clk); en12[2] = 1; wen12[2] = 1; addr2 = LANE(2) + 32'h40; wdata2 = 32'h3;
        @(negedge clk); en12 = 0; wen12 = 0;
        @(negedge clk); en12[2] = 1; ren12[2] = 1; addr2 = LANE(2) + 32'h40;
        #1 if (rd_all[95:64] !== 32'h2 || irq_h !== 1'b0) fail("M12 core H's clear");
        @(negedge clk); en12 = 0; ren12 = 0;
        owner_done = 3'b110;

        $display("%0d errors", errors);
        if (errors == 0) $display("ok   market_regs: decode, 3 lanes (CFG, LEVEL, SIGNAL, TOUT), whole run vs Python, STATUS bit0, START / CFG, class table, ownership, KILL, EMA, jump interrupt latch");
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
