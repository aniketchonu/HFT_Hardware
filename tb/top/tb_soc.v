// ============================================================================
// tb_soc.v - full-system test of rtl/top/hft_soc.v: three cores running programs
//            with the REAL memories and the REAL devices (UART + output merger,
//            cycle counters, SYS, market, mailbox, shared RAM). This is the design
//            that goes on the board.
//
// WHY: tb_core checks the pipeline to the cycle with pretend devices, tb_tri_core
// three cores with the shared RAM. This test checks that all the pieces work
// together: what each core prints really comes out of the UART pin (tagged with
// its lane), bytes sent into the RX pin really reach core L, the exit codes really
// arrive. It watches only the pins and the exit outputs, like the board would.
//
// For each program (list in tb/vectors/core/soc.lst: "name limit cores"; cores
// says which run: 1 = core L alone, 7 = all three):
//   S1 every running core reaches SYS_EXIT within the limit
//   S2 each core's exit code matches the Python model
//   S3 the UART pin carries only well-formed pieces ("L: ", "M+ ", ...), and each
//      core's text, put back together, is exactly what the model printed for that
//      core (the testbench waits until everything has been sent)
//   S4 if the program folder has rx_bytes.hex, those bytes are sent into the RX
//      pin (with random gaps) and no receive overrun happens. If it also has
//      rx_wait.txt (N), sending starts only after core L printed N bytes, the
//      same way scripts/board_check.py waits for the prompt on the board
//   S5 if the folder has feed.hex, it is loaded into the feed memory (Step 10); if it
//      has check_dmem, all of core L's D-BRAM must equal the model's at the end
//      (programs that read the market hardware store what they read, so this checks
//      every value against the cycle-exact Python model)
//   S6 if the folder has exp_seg.hex (seg_demo), the 8-digit display's 8 pages (16
//      words) equal the model's at the end, and with the switches set to each page in
//      turn, the digit and segment pins show that page, digit by digit (active low)
// Core L's files are in the program folder; core M's and core H's in m/ and h/.
//
// Programs: soc_echo, cycle_read, smoke, board_check, benchmarks, market_probe,
// book_demo, lanes_check (core L alone; the cores that don't run count as finished,
// so core L may use their lanes), tri_hello (all three: mailbox ring, shared RAM,
// a lane each, KILL; Step 15), lane_demo (all three, each core trades its own
// lane with its own strategy; Step 16), lane_demo2 (the same in software and then on
// the lane hardware: EMA, slope, jump detector, risk checks; Step 23).
//
// Step 28: with the parameter CORE_H_KIND = 1, hft_soc builds core H as the 3-stage
// core with the interrupt, and the list is soc_h3.lst (+SOCLIST=soc_h3): lane_demo3
// (lane H reacting to price jumps, polling against the interrupt).
//
// UART speed: 8 clocks per bit (fast simulation; the board uses 434).
//
// Run:  python scripts/run_tests.py soc
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_soc;
    parameter CORE_H_KIND = 0;          // Step 28: 1 = core H is the 3-stage core
    localparam T = 10, CPB = 8, MAXB = 8192;

    reg  clk = 0, rst_n = 0;
    always #(T/2) clk = ~clk;

    reg  [2:0]  core_on = 3'b001;
    wire        txd;
    reg         rxd = 1;
    wire [2:0]  exited, exit_valid;
    wire [95:0] exit_code;
    wire [31:0] pc;
    wire [63:0] cycle_count;
    reg  [2:0]  sw = 3'd0;              // the display page (seg7_pages.v)
    wire [7:0]  seg_n, an_n;

    hft_soc #(.CLKS_PER_BIT(CPB), .CORE_H_KIND(CORE_H_KIND)) dut (
        .clk(clk), .rst_n(rst_n), .core_on(core_on), .uart_txd(txd), .uart_rxd(rxd), .ext_freeze(1'b0),
        .exited(exited), .exit_valid(exit_valid), .exit_code(exit_code), .cycle_count(cycle_count), .pc(pc),
        .sw(sw), .seg_n(seg_n), .an_n(an_n));
    defparam dut.u_seg.SCAN_BITS = 2;   // each digit lit 4 clocks: the whole display in 32 (board: 2^15 each)

    // ---- listen on the TX pin and put each core's text back together ----
    wire [7:0] heard;
    wire       heard_got;
    uart_rx #(.CLKS_PER_BIT(CPB)) listen (.clk(clk), .rst(!rst_n), .rx(txd), .data(heard), .got(heard_got));
    reg [7:0] got_b [0:3*MAXB-1];       // lane k's text at [k*MAXB + i]
    integer   n_got [0:2];
    integer   n_got_l = 0;             // = n_got[0] (core L's text so far), for the RX feeder
    integer   n_pin = 0, pstate = 0, plane = 0, bad_format = 0;
    reg       pend_cr = 0;
    // pstate: 0 expect tag letter, 1 expect ':' or '+', 2 expect ' ', 3 text
    always @(posedge clk) if (heard_got && rst_n) begin
        n_pin = n_pin + 1;
        case (pstate)
            0: begin
                if (heard == "L") plane = 0; else if (heard == "M") plane = 1; else if (heard == "H") plane = 2;
                else bad_format = bad_format + 1;
                pstate = 1;
            end
            1: begin if (heard != ":" && heard != "+") bad_format = bad_format + 1; pstate = 2; end
            2: begin if (heard != " ") bad_format = bad_format + 1; pstate = 3; pend_cr = 0; end
            default: begin
                if (heard == 8'h0D) begin
                    if (pend_cr) begin                  // a '\r' that wasn't the merger's: text
                        got_b[plane*MAXB + n_got[plane]] = 8'h0D; n_got[plane] = n_got[plane] + 1;
                    end
                    pend_cr = 1;
                end else if (heard == 8'h0A) begin
                    if (!pend_cr) begin                 // the line's own '\n'
                        got_b[plane*MAXB + n_got[plane]] = 8'h0A; n_got[plane] = n_got[plane] + 1;
                    end
                    pend_cr = 0; pstate = 0;
                end else begin
                    if (pend_cr) begin got_b[plane*MAXB + n_got[plane]] = 8'h0D; n_got[plane] = n_got[plane] + 1; end
                    pend_cr = 0;
                    if (n_got[plane] < MAXB) got_b[plane*MAXB + n_got[plane]] = heard;
                    n_got[plane] = n_got[plane] + 1;
                end
            end
        endcase
        n_got_l = n_got[0];
    end

    // ---- watch for overrun ----
    reg overrun_seen = 0;
    always @(posedge clk) if (dut.c[0].u_dev.rx_overrun) overrun_seen = 1;

    // ---- RX feeder: sends rx_list[0..n_rx-1] with random gaps once feed_go is set ----
    reg [31:0] rx_list [0:255];
    integer   n_rx = 0, rx_wait = 0, seed = 5;
    reg       feed_go = 0;
    integer   fi, fb, gap;
    initial begin
        forever begin
            wait (feed_go);
            wait (n_got_l >= rx_wait);
            for (fi = 0; fi < n_rx; fi = fi + 1) begin
                gap = $random(seed) & 255;
                repeat (gap) @(negedge clk);
                rxd = 0; repeat (CPB) @(negedge clk);
                for (fb = 0; fb < 8; fb = fb + 1) begin rxd = rx_list[fi][fb]; repeat (CPB) @(negedge clk); end
                rxd = 1; repeat (CPB) @(negedge clk);
            end
            feed_go = 0;
        end
    end

    // ---- checking ----
    integer errors = 0, prog_errors = 0;
    reg [8*64-1:0]  prog, name_in;
    reg [8*512-1:0] vec_dir, fname, cdir, soc_list;
    reg [7:0]  exp_b [0:3*MAXB-1];
    integer    n_exp [0:2];
    reg [31:0] load_buf [0:4095];
    reg [63:0] feed_buf [0:1023];
    integer    dm_check, dm_bad, cores_in, sfd, sp, sd, seg_bad;
    reg [31:0] exp_seg [0:15];
    reg [31:0] e_addr, e_size, e_data;
    reg [31:0] exp_exit [0:2];
    integer lst, efd, n, i, k, max_cycles, cyc, n_prog;

    task fail(input [8*64-1:0] msg);
        begin
            errors = errors + 1; prog_errors = prog_errors + 1;
            if (prog_errors <= 8) $display("FAIL [%0s] %0s (t=%0t)", prog, msg, $time);
        end
    endtask

    task load_core(input integer c);
        begin
            if (c == 0) $sformat(cdir, "%0s/core/%0s", vec_dir, prog);
            else if (c == 1) $sformat(cdir, "%0s/core/%0s/m", vec_dir, prog);
            else $sformat(cdir, "%0s/core/%0s/h", vec_dir, prog);
            for (i = 0; i < 4096; i = i + 1) load_buf[i] = 32'h0000_0013;
            $sformat(fname, "%0s/imem.hex", cdir); $readmemh(fname, load_buf);
            for (i = 0; i < 4096; i = i + 1)
                case (c) 0: dut.c[0].u_imem.mem[i] = load_buf[i]; 1: dut.c[1].u_imem.mem[i] = load_buf[i];
                         default: dut.c[2].u_imem.mem[i] = load_buf[i]; endcase
            for (i = 0; i < 4096; i = i + 1) load_buf[i] = 32'h0;
            $sformat(fname, "%0s/dmem.hex", cdir); $readmemh(fname, load_buf);
            for (i = 0; i < 4096; i = i + 1)
                case (c) 0: dut.c[0].u_dmem.mem[i] = load_buf[i]; 1: dut.c[1].u_dmem.mem[i] = load_buf[i];
                         default: dut.c[2].u_dmem.mem[i] = load_buf[i]; endcase
            // expected output: UART TX writes and the exit code, from exp_mmio.txt
            n_exp[c] = 0; exp_exit[c] = 32'hXXXX_XXXX;
            $sformat(fname, "%0s/exp_mmio.txt", cdir);
            efd = $fopen(fname, "r");
            if (efd == 0) fail("cannot open exp_mmio.txt");
            while (efd != 0 && !$feof(efd)) begin
                n = $fscanf(efd, "%h %h %h\n", e_addr, e_size, e_data);
                if (n == 3) begin
                    if (e_addr == 32'hF000_0000 && n_exp[c] < MAXB) begin
                        exp_b[c*MAXB + n_exp[c]] = e_data[7:0]; n_exp[c] = n_exp[c] + 1;
                    end
                    if (e_addr == 32'hF000_00F0) exp_exit[c] = e_data;
                end
            end
            if (efd != 0) $fclose(efd);
        end
    endtask

    task run_program;
        begin
            prog_errors = 0;
            rst_n = 0;
            core_on = cores_in[2:0];
            for (k = 0; k < 3; k = k + 1) begin
                n_exp[k] = 0; exp_exit[k] = 32'h0;
                if (core_on[k]) load_core(k);
            end
            // S5: the program's market feed, if it has one
            $sformat(fname, "%0s/core/%0s/feed.hex", vec_dir, prog);
            efd = $fopen(fname, "r");
            for (i = 0; i < 1024; i = i + 1) feed_buf[i] = 64'h0;
            if (efd != 0) begin $fclose(efd); $readmemh(fname, feed_buf); end
            for (i = 0; i < 1024; i = i + 1) dut.u_market.u_lanes.u_feed.u_mem.mem[i] = feed_buf[i];
            for (i = 0; i < 256; i = i + 1) dut.u_shared.mem[i] = 32'h0;
            $sformat(fname, "%0s/core/%0s/check_dmem", vec_dir, prog);
            efd = $fopen(fname, "r");
            dm_check = (efd != 0);
            if (efd != 0) $fclose(efd);
            // bytes to receive, if any
            n_rx = 0;
            $sformat(fname, "%0s/core/%0s/rx_bytes.hex", vec_dir, prog);
            efd = $fopen(fname, "r");
            if (efd != 0) begin
                $fclose(efd);
                for (i = 0; i < 256; i = i + 1) rx_list[i] = 32'h100;
                $readmemh(fname, rx_list);
                while (n_rx < 256 && rx_list[n_rx] != 32'h100) n_rx = n_rx + 1;
            end
            rx_wait = 0;
            $sformat(fname, "%0s/core/%0s/rx_wait.txt", vec_dir, prog);
            efd = $fopen(fname, "r");
            if (efd != 0) begin
                n = $fscanf(efd, "%d", rx_wait);
                $fclose(efd);
            end

            repeat (4) @(negedge clk);
            overrun_seen = 0; n_pin = 0; pstate = 0; bad_format = 0;
            n_got[0] = 0; n_got[1] = 0; n_got[2] = 0; n_got_l = 0;
            rst_n = 1;
            if (n_rx > 0) feed_go = 1;

            // S1
            max_cycles = 4 * max_cycles + 30 * CPB * (n_exp[0] + n_exp[1] + n_exp[2] + n_rx) + 5000;
            cyc = 0;
            while (exited != 3'b111 && cyc < max_cycles) begin @(negedge clk); cyc = cyc + 1; end
            if (exited != 3'b111) fail("S1 a core never reached SYS_EXIT");
            // let everything leave the pin (line buffers, the merger, the UART queue)
            i = 0;
            while (!(&dut.u_uart.tx_idle) && i < 400 * CPB * 20) begin @(negedge clk); i = i + 1; end
            repeat (12 * CPB) @(negedge clk);

            for (k = 0; k < 3; k = k + 1) if (core_on[k]) begin
                // S2
                if (exit_code[32*k +: 32] !== exp_exit[k]) begin
                    $display("  core %0d: exit code %h, want %h", k, exit_code[32*k +: 32], exp_exit[k]);
                    fail("S2 exit code differs");
                end
                // S3
                if (n_got[k] != n_exp[k]) begin
                    $display("  core %0d: %0d bytes of text, want %0d", k, n_got[k], n_exp[k]);
                    fail("S3 wrong number of UART bytes");
                end
                for (i = 0; i < n_exp[k] && i < n_got[k]; i = i + 1)
                    if (got_b[k*MAXB + i] !== exp_b[k*MAXB + i]) begin
                        if (prog_errors < 4) $display("  core %0d byte %0d: %h, want %h", k, i, got_b[k*MAXB + i], exp_b[k*MAXB + i]);
                        fail("S3 UART byte differs");
                    end
            end
            for (k = 0; k < 3; k = k + 1)
                if (!core_on[k] && n_got[k] != 0) fail("S3 text from a core that doesn't run");
            if (bad_format != 0 || pstate != 0) fail("S3 the pin carried a badly formed piece");
            // S5: all of core L's D-BRAM
            if (dm_check) begin
                for (i = 0; i < 4096; i = i + 1) load_buf[i] = 32'h0;
                $sformat(fname, "%0s/core/%0s/exp_dmem.hex", vec_dir, prog); $readmemh(fname, load_buf);
                dm_bad = 0;
                for (i = 0; i < 4096; i = i + 1)
                    if (dut.c[0].u_dmem.mem[i] !== load_buf[i]) begin
                        if (dm_bad < 6) $display("  D-BRAM word %0d (0x%h): %h, want %h", i, 32'h10000 + 4 * i,
                                                 dut.c[0].u_dmem.mem[i], load_buf[i]);
                        dm_bad = dm_bad + 1;
                    end
                if (dm_bad) begin
                    $display("  %0d D-BRAM words differ", dm_bad);
                    fail("S5 D-BRAM differs from the model");
                end
            end
            // S6: the display's pages, and what the pins show for each switch setting
            $sformat(fname, "%0s/core/%0s/exp_seg.hex", vec_dir, prog);
            sfd = $fopen(fname, "r");
            if (sfd != 0) begin
                $fclose(sfd);
                $readmemh(fname, exp_seg);
                seg_bad = 0;
                for (i = 0; i < 16; i = i + 1)
                    if (dut.u_seg.pages[i] !== exp_seg[i]) begin
                        if (seg_bad < 4) $display("  display word %0d: %h, want %h", i, dut.u_seg.pages[i], exp_seg[i]);
                        seg_bad = seg_bad + 1;
                    end
                if (seg_bad) fail("S6 display pages differ from the model");
                for (sp = 0; sp < 8; sp = sp + 1) begin
                    sw = sp;
                    repeat (40) @(negedge clk);                   // 2 sync flip-flops + a whole scan
                    for (i = 0; i < 64; i = i + 1) begin          // two whole scans, every clock
                        @(negedge clk);
                        for (sd = 0; sd < 8; sd = sd + 1)
                            if (an_n == ~(8'b1 << sd) &&
                                seg_n !== ~exp_seg[2 * sp + sd / 4][8 * (sd % 4) +: 8]) begin
                                if (seg_bad < 4) $display("  page %0d digit %0d: segments %b, want %b", sp, sd, ~seg_n,
                                                          exp_seg[2 * sp + sd / 4][8 * (sd % 4) +: 8]);
                                seg_bad = seg_bad + 1;
                            end
                        if (an_n != 8'hFE && an_n != 8'hFD && an_n != 8'hFB && an_n != 8'hF7 &&
                            an_n != 8'hEF && an_n != 8'hDF && an_n != 8'hBF && an_n != 8'h7F) seg_bad = seg_bad + 1;
                    end
                end
                sw = 3'd0;
                if (seg_bad) fail("S6 the display pins don't show the page the switches pick");
            end
            // S4
            if (overrun_seen) fail("S4 receive overrun");
            if (feed_go) fail("S4 not all RX bytes were sent before the program ended");

            if (prog_errors == 0)
                $display("ok   %0s  (cores %b, %0d cycles, text %0d / %0d / %0d bytes, %0d bytes on the pin, %0d in)",
                         prog, core_on, cyc, n_got[0], n_got[1], n_got[2], n_pin, n_rx);
            else
                $display("BAD  %0s  (%0d errors)", prog, prog_errors);
        end
    endtask

    initial begin
        #(T * 40_000_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    initial begin
        n_got[0] = 0; n_got[1] = 0; n_got[2] = 0;
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        if (!$value$plusargs("SOCLIST=%s", soc_list)) soc_list = "soc";
        $sformat(fname, "%0s/core/%0s.lst", vec_dir, soc_list);
        lst = $fopen(fname, "r");
        if (lst == 0) begin
            $display("FAIL cannot open %0s (run python model/gen_core_vectors.py)", fname);
            $display("TEST FAILED");
            $finish;
        end
        n_prog = 0;
        while (!$feof(lst)) begin
            n = $fscanf(lst, "%s %d %d\n", name_in, max_cycles, cores_in);
            if (n == 3) begin prog = name_in; run_program; n_prog = n_prog + 1; end
        end
        $fclose(lst);
        $display("%0d programs, %0d errors", n_prog, errors);
        // the main list must have several programs; soc_h3 (Step 28) has lane_demo3 alone
        if (n_prog < ((soc_list == "soc") ? 2 : 1)) begin $display("FAIL too few programs"); errors = errors + 1; end
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
