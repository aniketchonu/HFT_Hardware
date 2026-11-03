// ============================================================================
// tb_top_board.v - test of rtl/top/top_board.v, the board top level, through its
//                  pins only: 100 MHz clock, red reset button, UART pins, LEDs.
//
// WHY: tb_soc already checks the system. This checks the board wrapper on top of
// it, the parts that only exist on the board: the 100 -> 50 MHz clock, the reset
// button + clock-lock synchroniser, which UART pin is which, and the LEDs. It runs
// the programs that go on the board, board_check, benchmarks (Step 7), book_demo
// (Step 10: feed unit + order book) on core L alone, tri_hello (Step 15) and
// lane_demo (Step 16), lane_demo2 (Step 23) and p4_demo (Phase 4 mini demo) on all three
// cores, each one twice: the memories are loaded once, like the bitstream
// does, and the second run starts with a press of the reset button, like you would
// on the board. (The board build runs only the cores a program has; here the
// testbench switches cores on and off with a force on hft_soc's core_on.)
//
// (In simulation the MMCM is replaced by a divide-by-2 flip-flop, see top_board.v.)
//
// Checks:
//   B1 while the button is held: core in reset (LED1 off), UART TX pin idle (1)
//   B2 after release: LED1 on, the core clock is half the board clock
//   B3 UART_RXD_OUT carries well-formed pieces ("L: ...", Step 15) and each core's
//      text, put back together, is exactly what the model printed for it; the bytes
//      for the echo go into UART_TXD_IN once core L has printed its prompt
//   B4 at the end: LED2 (finished) and LED3 (exit 0) on, LED4 (fail) off, LED[7:5] =
//      cores finished, LED[15:8] = core L's exit code; also once with a non-zero exit
//      code (LED3 off, LED4 on, code on LED[15:8])
//   B5 pressing the button clears the LEDs; the second run prints exactly the
//      same bytes again. benchmarks sorts an array in .data, so this only works
//      because crt0.S copies .data back from its saved copy at every start (Step 7):
//      without that, the second sort finds the array already sorted, takes fewer
//      cycles and prints a different number
//   B6 the 8-digit display (seg_demo's): the programs here don't write it, so with
//      every switch setting all segments stay off; the digit pins scan one digit at
//      a time (active low, exactly one 0)
//
// UART speed: 8 clocks per bit (fast simulation; the board uses 434).
//
// Run:  python scripts/run_tests.py board
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_top_board;
    localparam CPB = 8, MAXB = 4096;

    reg  CLK100MHZ = 0, CPU_RESETN = 0, UART_TXD_IN = 1;
    wire UART_RXD_OUT;
    wire [15:0] LED;
    reg  [2:0]  SW = 3'd0;
    wire        CA, CB, CC, CD, CE, CF, CG, DP;
    wire [7:0]  AN;
    always #5 CLK100MHZ = ~CLK100MHZ;

    top_board #(.CLKS_PER_BIT(CPB), .CORES(3'b111)) dut (
        .CLK100MHZ(CLK100MHZ), .CPU_RESETN(CPU_RESETN),
        .UART_TXD_IN(UART_TXD_IN), .UART_RXD_OUT(UART_RXD_OUT), .LED(LED),
        .SW(SW), .CA(CA), .CB(CB), .CC(CC), .CD(CD), .CE(CE), .CF(CF), .CG(CG), .DP(DP), .AN(AN));

    wire clk = dut.clk;

    // ---- listen on the FPGA -> PC pin ----
    wire [7:0] heard;
    wire       heard_got;
    uart_rx #(.CLKS_PER_BIT(CPB)) listen (.clk(clk), .rst(!dut.rst_n), .rx(UART_RXD_OUT), .data(heard), .got(heard_got));
    // put each core's text back together: "X: " / "X+ " starts a piece, a piece ends
    // with the line's own '\n' or with "\r\n" added by the merger (rtl/periph/uart_merger.v)
    reg [7:0] got_b [0:3*MAXB-1];
    integer   n_got [0:2];
    integer   n_got_l = 0, n_pin = 0, pstate = 0, plane = 0, bad_format = 0;
    reg       pend_cr = 0;
    task put(input integer l, input [7:0] v);
        begin if (n_got[l] < MAXB) got_b[l*MAXB + n_got[l]] = v; n_got[l] = n_got[l] + 1; end
    endtask
    always @(posedge clk) if (heard_got) begin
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
                if (heard == 8'h0D) begin if (pend_cr) put(plane, 8'h0D); pend_cr = 1; end
                else if (heard == 8'h0A) begin if (!pend_cr) put(plane, 8'h0A); pend_cr = 0; pstate = 0; end
                else begin if (pend_cr) put(plane, 8'h0D); pend_cr = 0; put(plane, heard); end
            end
        endcase
        n_got_l = n_got[0];
    end

    // ---- expected output + bytes to send (from the model) ----
    reg [8*512-1:0] vec_dir, fname;
    reg [8*64-1:0]  prog;
    reg [7:0]  exp_b [0:3*MAXB-1];
    integer    n_expc [0:2];
    reg [31:0] exp_exitc [0:2];
    reg [2:0]  cores;
    reg [8*512-1:0] cdir;
    integer    k;
    reg [31:0] rx_list [0:255];
    reg [31:0] load_buf [0:4095];
    reg [63:0] feed_buf [0:1023];
    reg [31:0] e_addr, e_size, e_data, exp_exit;
    integer n_exp, n_rx, rx_wait, efd, n, i, b, cyc, errors = 0;

    task fail(input [8*64-1:0] msg);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("FAIL %0s (t=%0t)", msg, $time);
        end
    endtask

    task send_byte(input [7:0] v);
        begin
            UART_TXD_IN = 0; repeat (CPB) @(negedge clk);
            for (b = 0; b < 8; b = b + 1) begin UART_TXD_IN = v[b]; repeat (CPB) @(negedge clk); end
            UART_TXD_IN = 1; repeat (CPB) @(negedge clk);
        end
    endtask

    // one run of the program, from releasing the button to the end
    task run_once(input integer run);
        begin
            n_got[0] = 0; n_got[1] = 0; n_got[2] = 0; n_got_l = 0; n_pin = 0; pstate = 0; bad_format = 0;
            CPU_RESETN = 1;
            // B2
            repeat (10) @(posedge CLK100MHZ);
            repeat (4) @(negedge clk);
            if (LED[1] !== 1'b1) fail("B2 LED1 off after the button was released");
            // B3, part before the echo
            cyc = 0;
            while (n_got_l < rx_wait && cyc < 400000) begin @(negedge clk); cyc = cyc + 1; end
            if (n_got_l < rx_wait) fail("B3 the program never printed its prompt");
            for (i = 0; i < n_rx; i = i + 1) begin
                repeat (37 * i % 50) @(negedge clk);          // uneven gaps
                send_byte(rx_list[i][7:0]);
            end
            // B4
            // the cores can finish only after their text has left the pin (uart_flush, and in
            // p4_demo each core waits for the one before it to finish printing), so the limit
            // grows with the text: 30 clocks per bit-time per byte, as tb_soc allows
            cyc = 0;
            while (!LED[2] && cyc < 400000 + 30 * CPB * n_exp) begin @(negedge clk); cyc = cyc + 1; end
            if (!LED[2]) fail("B4 LED2 (finished) never came on");
            cyc = 0;                                           // everything leaves the pin
            while (!(&dut.u_soc.u_uart.tx_idle) && cyc < 400000) begin @(negedge clk); cyc = cyc + 1; end
            repeat (20 * CPB) @(negedge clk);                  // last byte reaches the listener
            if (LED[15:8] !== exp_exitc[0][7:0]) fail("B4 LED[15:8] is not core L's exit code");
            if (LED[3] !== (exp_exitc[0] == 0 && exp_exitc[1] == 0 && exp_exitc[2] == 0)) fail("B4 LED3 (exit 0) wrong");
            if (LED[7:5] !== 3'b111) fail("B4 LED[7:5] not all finished");
            if (LED[4] !== !LED[3])  fail("B4 LED4 (fail) is not the opposite of LED3");
            if (bad_format != 0 || pstate != 0) fail("B3 badly formed piece on the pin");
            for (k = 0; k < 3; k = k + 1) begin
                if (n_got[k] != n_expc[k]) begin
                    $display("  run %0d core %0d: %0d bytes of text, want %0d", run, k, n_got[k], n_expc[k]);
                    fail("B3 wrong number of UART bytes");
                end
                for (i = 0; i < n_expc[k] && i < n_got[k]; i = i + 1)
                    if (got_b[k*MAXB + i] !== exp_b[k*MAXB + i]) begin
                        if (errors < 4) $display("  run %0d core %0d byte %0d: %h, want %h", run, k, i, got_b[k*MAXB + i], exp_b[k*MAXB + i]);
                        fail("B3 UART byte differs");
                    end
            end
            $display("%0s run %0d: text %0d / %0d / %0d bytes (%0d on the pin), %0d bytes in, LEDs %b",
                     prog, run, n_got[0], n_got[1], n_got[2], n_pin, n_rx, LED);
        end
    endtask

    initial begin
        #(200_000_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    // load a program into the memories (the board build bakes the same files in)
    // and read what the model says it prints
    task load_prog(input [8*64-1:0] name);
        begin
            prog = name;
            cores = 3'b001;
            for (k = 0; k < 3; k = k + 1) begin
                n_expc[k] = 0; exp_exitc[k] = 32'h0;
                if (k == 0) $sformat(cdir, "%0s/core/%0s", vec_dir, prog);
                else if (k == 1) $sformat(cdir, "%0s/core/%0s/m", vec_dir, prog);
                else $sformat(cdir, "%0s/core/%0s/h", vec_dir, prog);
                $sformat(fname, "%0s/imem.hex", cdir);
                efd = $fopen(fname, "r");
                if (efd != 0) begin
                    $fclose(efd);
                    cores[k] = 1'b1;
                    for (i = 0; i < 4096; i = i + 1) load_buf[i] = 32'h0000_0013;
                    $readmemh(fname, load_buf);
                    for (i = 0; i < 4096; i = i + 1)
                        case (k) 0: dut.u_soc.c[0].u_imem.mem[i] = load_buf[i]; 1: dut.u_soc.c[1].u_imem.mem[i] = load_buf[i];
                                 default: dut.u_soc.c[2].u_imem.mem[i] = load_buf[i]; endcase
                    for (i = 0; i < 4096; i = i + 1) load_buf[i] = 32'h0;
                    $sformat(fname, "%0s/dmem.hex", cdir); $readmemh(fname, load_buf);
                    for (i = 0; i < 4096; i = i + 1)
                        case (k) 0: dut.u_soc.c[0].u_dmem.mem[i] = load_buf[i]; 1: dut.u_soc.c[1].u_dmem.mem[i] = load_buf[i];
                                 default: dut.u_soc.c[2].u_dmem.mem[i] = load_buf[i]; endcase
                    $sformat(fname, "%0s/exp_mmio.txt", cdir);
                    efd = $fopen(fname, "r");
                    while (efd != 0 && !$feof(efd)) begin
                        n = $fscanf(efd, "%h %h %h\n", e_addr, e_size, e_data);
                        if (n == 3) begin
                            if (e_addr == 32'hF000_0000 && n_expc[k] < MAXB) begin
                                exp_b[k*MAXB + n_expc[k]] = e_data[7:0]; n_expc[k] = n_expc[k] + 1;
                            end
                            if (e_addr == 32'hF000_00F0) exp_exitc[k] = e_data;
                        end
                    end
                    if (efd != 0) $fclose(efd);
                end
            end
            force dut.u_soc.core_on = cores;
            // the market feed, if the program has one (the board build bakes it in too)
            for (i = 0; i < 1024; i = i + 1) feed_buf[i] = 64'h0;
            $sformat(fname, "%0s/core/%0s/feed.hex", vec_dir, prog);
            efd = $fopen(fname, "r");
            if (efd != 0) begin $fclose(efd); $readmemh(fname, feed_buf); end
            for (i = 0; i < 1024; i = i + 1) dut.u_soc.u_market.u_lanes.u_feed.u_mem.mem[i] = feed_buf[i];
            n_exp = n_expc[0] + n_expc[1] + n_expc[2];
            // bytes to send, if the program receives any
            n_rx = 0;
            for (i = 0; i < 256; i = i + 1) rx_list[i] = 32'h100;
            $sformat(fname, "%0s/core/%0s/rx_bytes.hex", vec_dir, prog);
            efd = $fopen(fname, "r");
            if (efd != 0) begin
                $fclose(efd);
                $readmemh(fname, rx_list);
                while (n_rx < 256 && rx_list[n_rx] != 32'h100) n_rx = n_rx + 1;
            end
            rx_wait = 0;
            $sformat(fname, "%0s/core/%0s/rx_wait.txt", vec_dir, prog);
            efd = $fopen(fname, "r");
            if (efd != 0) begin n = $fscanf(efd, "%d", rx_wait); $fclose(efd); end
            if (n_exp < 100) fail("expected output looks wrong (old vectors?)");
        end
    endtask

    // B5: press the button (program finished), check the LEDs are cleared
    task press_button;
        begin
            CPU_RESETN = 0;
            repeat (10) @(negedge clk);
            if (LED[1] !== 1'b0 || LED[2] !== 1'b0 || LED[4] !== 1'b0 || LED[15:8] !== 8'd0)
                fail("B5 LEDs not cleared by the button");
        end
    endtask

    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        load_prog("board_check");
        if (n_rx < 2) fail("board_check has no RX bytes (old vectors?)");

        // B1: button held for a while (the clock locks meanwhile)
        repeat (100) @(posedge CLK100MHZ);
        if (LED[1] !== 1'b0) fail("B1 LED1 on while the button is held");
        if (UART_RXD_OUT !== 1'b1) fail("B1 UART TX pin not idle during reset");
        if (dut.locked !== 1'b1) fail("B1 clock not locked after 100 board clocks");
        // B2: core clock = board clock / 2
        @(posedge clk); cyc = $time; @(posedge clk);
        if ($time - cyc != 20) fail("B2 core clock period is not 20 ns");

        run_once(1);
        press_button;
        run_once(2);

        // the benchmarks, the same way: loaded once, run, button, run again
        press_button;
        load_prog("benchmarks");
        run_once(1);
        press_button;
        run_once(2);

        // the book demo: the feed restarts and the book is emptied on every run
        press_button;
        load_prog("book_demo");
        run_once(1);
        press_button;
        run_once(2);

        // all three cores (Step 15): mailbox, shared RAM, lanes, KILL - the second run
        // must not see the first run's messages, KILL or shared RAM contents... except
        // the shared RAM, which keeps its contents: tri_hello only counts in it after
        // writing it, so both runs print the same
        press_button;
        load_prog("tri_hello");
        if (cores !== 3'b111) fail("tri_hello should run on all three cores");
        run_once(1);
        press_button;
        run_once(2);

        // the three-lane demo (Step 16): every core trades its own lane; the second
        // run must print the same (same feed, same timing, same decisions)
        press_button;
        load_prog("lane_demo");
        if (cores !== 3'b111) fail("lane_demo should run on all three cores");
        run_once(1);
        press_button;
        run_once(2);

        // the lanes in software and on the lane hardware (Step 23): two rounds per run,
        // the lane registers (k, T / N, the limits) set by the program every run
        press_button;
        load_prog("lane_demo2");
        if (cores !== 3'b111) fail("lane_demo2 should run on all three cores");
        run_once(1);
        press_button;
        run_once(2);

        // the Phase 4 mini demo: lane_demo2's two rounds with event logs, then the timed
        // kernels (their cycle counts must equal the predictions the program prints)
        press_button;
        load_prog("p4_demo");
        if (cores !== 3'b111) fail("p4_demo should run on all three cores");
        run_once(1);
        press_button;
        run_once(2);

        // B4 with a non-zero exit code (board_check exits with 0 when all is well, so
        // the code -> LED path is driven directly here)
        @(negedge clk);
        force dut.exit_code = {64'h0, 32'h0000_01A5}; force dut.exit_valid = 3'b001;
        @(negedge clk);
        release dut.exit_valid;
        @(negedge clk);
        if (LED[15:8] !== 8'hA5) fail("B4 LED[15:8] does not show exit code A5");
        release dut.exit_code;
        if (LED[3] !== 1'b0)     fail("B4 LED3 on although the exit code is not 0");
        if (LED[2] !== 1'b1)     fail("B4 LED2 off after an exit");
        if (LED[4] !== 1'b1)     fail("B4 LED4 (fail) off although the exit code is not 0");

        // B6: nothing was written to the display: blank on every page
        for (i = 0; i < 8; i = i + 1) begin
            SW = i;
            repeat (20) @(negedge clk);
            if ({DP, CG, CF, CE, CD, CC, CB, CA} !== 8'hFF) fail("B6 a segment is lit on a page nobody wrote");
            if (!(AN == 8'hFE || AN == 8'hFD || AN == 8'hFB || AN == 8'hF7 ||
                  AN == 8'hEF || AN == 8'hDF || AN == 8'hBF || AN == 8'h7F)) fail("B6 not exactly one digit on");
        end

        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
