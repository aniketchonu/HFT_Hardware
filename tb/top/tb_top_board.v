// ============================================================================
// tb_top_board.v - test of rtl/top/top_board.v, the board top level, through its
//                  pins only: 100 MHz clock, red reset button, UART pins, LEDs.
//
// WHY: tb_soc already checks the system. This checks the board wrapper on top of
// it, the parts that only exist on the board: the 100 -> 50 MHz clock, the reset
// button + clock-lock synchroniser, which UART pin is which, and the LEDs. It runs
// the programs that go on the board, board_check, benchmarks (Step 7) and book_demo
// (Step 10: feed unit + order book), each one twice: the memories are loaded once, like the bitstream does, and the second
// run starts with a press of the reset button, like you would on the board.
//
// (In simulation the MMCM is replaced by a divide-by-2 flip-flop, see top_board.v.)
//
// Checks:
//   B1 while the button is held: core in reset (LED1 off), UART TX pin idle (1)
//   B2 after release: LED1 on, the core clock is half the board clock
//   B3 the bytes on UART_RXD_OUT are exactly what the model printed; the bytes for
//      the echo go into UART_TXD_IN once the program has printed its prompt
//   B4 at the end: LED2 (finished) and LED3 (exit 0) on, LED[15:8] = exit code;
//      also once with a non-zero exit code (LED3 off, code on LED[15:8])
//   B5 pressing the button clears the LEDs; the second run prints exactly the
//      same bytes again. benchmarks sorts an array in .data, so this only works
//      because crt0.S copies .data back from its saved copy at every start (Step 7):
//      without that, the second sort finds the array already sorted, takes fewer
//      cycles and prints a different number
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
    always #5 CLK100MHZ = ~CLK100MHZ;

    top_board #(.CLKS_PER_BIT(CPB)) dut (
        .CLK100MHZ(CLK100MHZ), .CPU_RESETN(CPU_RESETN),
        .UART_TXD_IN(UART_TXD_IN), .UART_RXD_OUT(UART_RXD_OUT), .LED(LED));

    wire clk = dut.clk;

    // ---- listen on the FPGA -> PC pin ----
    wire [7:0] heard;
    wire       heard_got;
    uart_rx #(.CLKS_PER_BIT(CPB)) listen (.clk(clk), .rst(!dut.rst_n), .rx(UART_RXD_OUT), .data(heard), .got(heard_got));
    reg [7:0] got_b [0:MAXB-1];
    integer   n_got = 0;
    always @(posedge clk) if (heard_got) begin
        if (n_got < MAXB) got_b[n_got] = heard;
        n_got = n_got + 1;
    end

    // ---- expected output + bytes to send (from the model) ----
    reg [8*512-1:0] vec_dir, fname;
    reg [8*64-1:0]  prog;
    reg [7:0]  exp_b [0:MAXB-1];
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
            n_got = 0;
            CPU_RESETN = 1;
            // B2
            repeat (10) @(posedge CLK100MHZ);
            repeat (4) @(negedge clk);
            if (LED[1] !== 1'b1) fail("B2 LED1 off after the button was released");
            // B3, part before the echo
            cyc = 0;
            while (n_got < rx_wait && cyc < 400000) begin @(negedge clk); cyc = cyc + 1; end
            if (n_got < rx_wait) fail("B3 the program never printed its prompt");
            for (i = 0; i < n_rx; i = i + 1) begin
                repeat (37 * i % 50) @(negedge clk);          // uneven gaps
                send_byte(rx_list[i][7:0]);
            end
            // B4
            cyc = 0;
            while (!LED[2] && cyc < 400000) begin @(negedge clk); cyc = cyc + 1; end
            if (!LED[2]) fail("B4 LED2 (finished) never came on");
            repeat (20 * CPB) @(negedge clk);                  // last byte reaches the listener
            if (LED[15:8] !== exp_exit[7:0]) fail("B4 LED[15:8] is not the exit code");
            if (LED[3] !== (exp_exit[7:0] == 8'd0)) fail("B4 LED3 (exit 0) wrong");
            if (n_got != n_exp) begin
                $display("  run %0d: %0d bytes on the pin, want %0d", run, n_got, n_exp);
                fail("B3 wrong number of UART bytes");
            end
            for (i = 0; i < n_exp && i < n_got; i = i + 1)
                if (got_b[i] !== exp_b[i]) begin
                    if (errors < 4) $display("  run %0d byte %0d: %h, want %h", run, i, got_b[i], exp_b[i]);
                    fail("B3 UART byte differs");
                end
            $display("%0s run %0d: %0d bytes out, %0d bytes in, LEDs %b", prog, run, n_got, n_rx, LED);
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
            for (i = 0; i < 4096; i = i + 1) load_buf[i] = 32'h0000_0013;
            $sformat(fname, "%0s/core/%0s/imem.hex", vec_dir, prog); $readmemh(fname, load_buf);
            for (i = 0; i < 4096; i = i + 1) dut.u_soc.u_imem.mem[i] = load_buf[i];
            for (i = 0; i < 4096; i = i + 1) load_buf[i] = 32'h0;
            $sformat(fname, "%0s/core/%0s/dmem.hex", vec_dir, prog); $readmemh(fname, load_buf);
            for (i = 0; i < 4096; i = i + 1) dut.u_soc.u_dmem.mem[i] = load_buf[i];
            // the market feed, if the program has one (the board build bakes it in too)
            for (i = 0; i < 1024; i = i + 1) feed_buf[i] = 64'h0;
            $sformat(fname, "%0s/core/%0s/feed.hex", vec_dir, prog);
            efd = $fopen(fname, "r");
            if (efd != 0) begin $fclose(efd); $readmemh(fname, feed_buf); end
            for (i = 0; i < 1024; i = i + 1) dut.u_soc.u_market.u_lanes.u_feed.u_mem.mem[i] = feed_buf[i];
            // expected UART bytes + exit code
            n_exp = 0; exp_exit = 32'hXXXX_XXXX;
            $sformat(fname, "%0s/core/%0s/exp_mmio.txt", vec_dir, prog);
            efd = $fopen(fname, "r");
            if (efd == 0) begin
                $display("FAIL cannot open %0s (run python model/gen_core_vectors.py)", fname);
                $display("TEST FAILED");
                $finish;
            end
            while (!$feof(efd)) begin
                n = $fscanf(efd, "%h %h %h\n", e_addr, e_size, e_data);
                if (n == 3) begin
                    if (e_addr == 32'hF000_0000 && n_exp < MAXB) begin exp_b[n_exp] = e_data[7:0]; n_exp = n_exp + 1; end
                    if (e_addr == 32'hF000_00F0) exp_exit = e_data;
                end
            end
            $fclose(efd);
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
            if (LED[1] !== 1'b0 || LED[2] !== 1'b0 || LED[15:8] !== 8'd0) fail("B5 LEDs not cleared by the button");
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

        // B4 with a non-zero exit code (board_check exits with 0 when all is well, so
        // the code -> LED path is driven directly here)
        @(negedge clk);
        force dut.exit_code = 32'h0000_01A5; force dut.exit_valid = 1'b1;
        @(negedge clk);
        release dut.exit_valid; release dut.exit_code;
        @(negedge clk);
        if (LED[15:8] !== 8'hA5) fail("B4 LED[15:8] does not show exit code A5");
        if (LED[3] !== 1'b0)     fail("B4 LED3 on although the exit code is not 0");
        if (LED[2] !== 1'b1)     fail("B4 LED2 off after an exit");

        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
