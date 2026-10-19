// ============================================================================
// tb_soc.v - full-system test of rtl/top/hft_soc.v: the core running programs
//            with the REAL memories and the REAL MMIO devices (UART, cycle
//            counter, SYS). This is the design that goes on the board.
//
// WHY: tb_core checks the pipeline to the cycle with pretend devices. This test
// checks that the pieces work together: what the program prints really comes out
// of the UART pin, bytes sent into the RX pin really reach the program, the exit
// code really arrives. It watches only the pins and the SYS_EXIT output, like the
// board would.
//
// For each program (list in tb/vectors/core/soc.lst):
//   S1 the program reaches SYS_EXIT within its limit
//   S2 the exit code matches the Python model
//   S3 the bytes on the UART TX pin are exactly the bytes the model printed, in
//      order (the testbench waits until the transmit queue has drained)
//   S4 if the program folder has rx_bytes.hex, those bytes are sent into the RX
//      pin (with random gaps) and no receive overrun happens. If it also has
//      rx_wait.txt (N), sending starts only after N bytes came out of TX, the
//      same way scripts/board_check.py waits for the prompt on the board
//   S5 if the folder has feed.hex, it is loaded into the feed memory (Step 10); if it
//      has check_dmem, all of D-BRAM must equal the model's at the end (programs that
//      read the feed unit / order book store what they read, so this checks every
//      value against the cycle-exact Python model of the market hardware)
//
// Programs: soc_echo (receive 40 bytes, send each back + 1, using the status bits
// like real software), cycle_read (cycle counter values, exit code = a measured
// cycle difference), smoke (the C program, ~400 characters of output),
// board_check (the program that goes on the board: timings + echo),
// benchmarks (the 5 C benchmarks and the C library, Step 7), market_probe (feed,
// class table and lane registers read at exact moments, Steps 10 and 13; all of
// D-BRAM compared), book_demo (C program that plays the feed and prints the book,
// Step 10), lanes_check (one core watching the three lanes, Step 13).
//
// UART speed: 8 clocks per bit (fast simulation; the board uses 434).
//
// Run:  python scripts/run_tests.py soc
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_soc;
    localparam T = 10, CPB = 8, MAXB = 8192;

    reg  clk = 0, rst_n = 0;
    always #(T/2) clk = ~clk;

    wire        txd, exit_valid;
    reg         rxd = 1;
    wire [31:0] exit_code, pc;
    wire [63:0] cycle_count;

    hft_soc #(.CLKS_PER_BIT(CPB)) dut (
        .clk(clk), .rst_n(rst_n), .uart_txd(txd), .uart_rxd(rxd), .ext_freeze(1'b0),
        .stamp_in(1'b0), .stamp_out(1'b0),
        .exit_valid(exit_valid), .exit_code(exit_code), .cycle_count(cycle_count), .pc(pc));

    // ---- listen on the TX pin ----
    wire [7:0] heard;
    wire       heard_got;
    uart_rx #(.CLKS_PER_BIT(CPB)) listen (.clk(clk), .rst(!rst_n), .rx(txd), .data(heard), .got(heard_got));
    reg [7:0] got_b [0:MAXB-1];
    integer   n_got = 0;
    always @(posedge clk) if (heard_got && rst_n) begin
        if (n_got < MAXB) got_b[n_got] = heard;
        n_got = n_got + 1;
    end

    // ---- watch for exit and overrun ----
    reg exited = 0, overrun_seen = 0;
    always @(posedge clk) begin
        if (exit_valid) exited = 1;
        if (dut.u_mmio.rx_overrun) overrun_seen = 1;
    end

    // ---- RX feeder: sends rx_list[0..n_rx-1] with random gaps once feed_go is set ----
    reg [31:0] rx_list [0:255];
    integer   n_rx = 0, rx_wait = 0, seed = 5;
    reg       feed_go = 0;
    integer   fi, fb, gap;
    initial begin
        forever begin
            wait (feed_go);
            wait (n_got >= rx_wait);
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
    reg [8*512-1:0] vec_dir, fname;
    reg [7:0]  exp_b [0:MAXB-1];
    reg [31:0] load_buf [0:4095];
    reg [63:0] feed_buf [0:1023];
    integer    dm_check, dm_bad;
    reg [31:0] e_addr, e_size, e_data, exp_exit;
    integer lst, efd, n, i, max_cycles, cyc, n_exp, n_prog;

    task fail(input [8*64-1:0] msg);
        begin
            errors = errors + 1; prog_errors = prog_errors + 1;
            if (prog_errors <= 8) $display("FAIL [%0s] %0s (t=%0t)", prog, msg, $time);
        end
    endtask

    task run_program;
        begin
            prog_errors = 0;
            rst_n = 0;
            // memories, through the hierarchy
            for (i = 0; i < 4096; i = i + 1) load_buf[i] = 32'h0000_0013;
            $sformat(fname, "%0s/core/%0s/imem.hex", vec_dir, prog); $readmemh(fname, load_buf);
            for (i = 0; i < 4096; i = i + 1) dut.u_imem.mem[i] = load_buf[i];
            for (i = 0; i < 4096; i = i + 1) load_buf[i] = 32'h0;
            $sformat(fname, "%0s/core/%0s/dmem.hex", vec_dir, prog); $readmemh(fname, load_buf);
            for (i = 0; i < 4096; i = i + 1) dut.u_dmem.mem[i] = load_buf[i];
            // S5: the program's market feed, if it has one
            $sformat(fname, "%0s/core/%0s/feed.hex", vec_dir, prog);
            efd = $fopen(fname, "r");
            for (i = 0; i < 1024; i = i + 1) feed_buf[i] = 64'h0;
            if (efd != 0) begin $fclose(efd); $readmemh(fname, feed_buf); end
            for (i = 0; i < 1024; i = i + 1) dut.u_market.u_lanes.u_feed.u_mem.mem[i] = feed_buf[i];
            $sformat(fname, "%0s/core/%0s/check_dmem", vec_dir, prog);
            efd = $fopen(fname, "r");
            dm_check = (efd != 0);
            if (efd != 0) $fclose(efd);
            // expected output: UART TX writes and the exit code, from exp_mmio.txt
            n_exp = 0; exp_exit = 32'hXXXX_XXXX;
            $sformat(fname, "%0s/core/%0s/exp_mmio.txt", vec_dir, prog);
            efd = $fopen(fname, "r");
            if (efd == 0) fail("cannot open exp_mmio.txt");
            while (efd != 0 && !$feof(efd)) begin
                n = $fscanf(efd, "%h %h %h\n", e_addr, e_size, e_data);
                if (n == 3) begin
                    if (e_addr == 32'hF000_0000 && n_exp < MAXB) begin exp_b[n_exp] = e_data[7:0]; n_exp = n_exp + 1; end
                    if (e_addr == 32'hF000_00F0) exp_exit = e_data;
                end
            end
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
            exited = 0; overrun_seen = 0; n_got = 0;
            rst_n = 1;
            if (n_rx > 0) feed_go = 1;

            // S1
            max_cycles = 4 * max_cycles + 20 * CPB * (n_exp + n_rx) + 1000;
            cyc = 0;
            while (!exited && cyc < max_cycles) begin @(negedge clk); cyc = cyc + 1; end
            if (!exited) fail("S1 never reached SYS_EXIT");
            // let the transmit queue drain, plus one byte time for the listener
            i = 0;
            while (!(dut.u_mmio.txq_empty && !dut.u_mmio.tx_busy) && i < 40 * CPB * 20) begin @(negedge clk); i = i + 1; end
            repeat (12 * CPB) @(negedge clk);

            // S2
            if (exit_code !== exp_exit) begin
                $display("  exit code %h, want %h", exit_code, exp_exit);
                fail("S2 exit code differs");
            end
            // S3
            if (n_got != n_exp) begin
                $display("  %0d bytes on the TX pin, want %0d", n_got, n_exp);
                fail("S3 wrong number of UART bytes");
            end
            for (i = 0; i < n_exp && i < n_got; i = i + 1)
                if (got_b[i] !== exp_b[i]) begin
                    if (prog_errors < 4) $display("  byte %0d: %h, want %h", i, got_b[i], exp_b[i]);
                    fail("S3 UART byte differs");
                end
            // S5: all of D-BRAM
            if (dm_check) begin
                for (i = 0; i < 4096; i = i + 1) load_buf[i] = 32'h0;
                $sformat(fname, "%0s/core/%0s/exp_dmem.hex", vec_dir, prog); $readmemh(fname, load_buf);
                dm_bad = 0;
                for (i = 0; i < 4096; i = i + 1)
                    if (dut.u_dmem.mem[i] !== load_buf[i]) begin
                        if (dm_bad < 6) $display("  D-BRAM word %0d (0x%h): %h, want %h", i, 32'h10000 + 4 * i,
                                                 dut.u_dmem.mem[i], load_buf[i]);
                        dm_bad = dm_bad + 1;
                    end
                if (dm_bad) begin
                    $display("  %0d D-BRAM words differ", dm_bad);
                    fail("S5 D-BRAM differs from the model");
                end
            end
            // S4
            if (overrun_seen) fail("S4 receive overrun");
            if (feed_go) fail("S4 not all RX bytes were sent before the program ended");

            if (prog_errors == 0)
                $display("ok   %0s  (%0d cycles, %0d bytes out, %0d bytes in, exit %0d)", prog, cyc, n_got, n_rx, exit_code);
            else
                $display("BAD  %0s  (%0d errors)", prog, prog_errors);
        end
    endtask

    initial begin
        #(T * 20_000_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        $sformat(fname, "%0s/core/soc.lst", vec_dir);
        lst = $fopen(fname, "r");
        if (lst == 0) begin
            $display("FAIL cannot open %0s (run python model/gen_core_vectors.py)", fname);
            $display("TEST FAILED");
            $finish;
        end
        n_prog = 0;
        while (!$feof(lst)) begin
            n = $fscanf(lst, "%s %d\n", name_in, max_cycles);
            if (n == 2) begin prog = name_in; run_program; n_prog = n_prog + 1; end
        end
        $fclose(lst);
        $display("%0d programs, %0d errors", n_prog, errors);
        if (n_prog < 2) begin $display("FAIL too few programs"); errors = errors + 1; end
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
