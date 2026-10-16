// ============================================================================
// tb_uart_loopback.v - tests rtl/periph/uart_tx.v and uart_rx.v
//
// WHY: the UART is how every result leaves the board. If it drops or garbles
// a byte, we'd blame the core or the order book for a UART bug.
//
// Two receivers are used:
//   dut_rx  : CLKS_PER_BIT = 16, fed by dut_tx (fast loopback tests)
//   dut_rx2 : CLKS_PER_BIT = 100, fed by the testbench, for clock-mismatch tests
//             (16 clocks per bit is too coarse to model a 3% error honestly;
//             the real design uses 434)
//
// Tests:
//   T1 reset state: tx line idles high, busy = 0
//   T2 frame shape: start bit low, 8 data bits LSB first, stop bit high,
//      busy high for exactly 10 bit times (measured with time stamps)
//   T3 loopback of all 256 byte values, every byte received once, in order
//   T4 back-to-back bytes: next byte loaded the first cycle busy is low, none lost
//   T5 receiver tolerates the sender's clock being 3% fast or 3% slow
//   T6 glitch rejection: a short low pulse (1/4 bit) on rx gives no byte
//   T7 reset in the middle of a frame: tx back to idle high, busy = 0, still works after
//
// Testbench style: inputs change on the FALLING clock edge, the DUT samples on
// the rising edge, so the testbench never races the hardware.
//
// Run:  python scripts/run_tests.py uart
//       or in Vivado: simulation set sim_uart -> Run Simulation
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_uart_loopback;
    localparam CPB  = 16;          // clocks per bit, loopback pair
    localparam CPB2 = 100;         // clocks per bit, mismatch receiver
    localparam T    = 10;          // clock period, ns

    reg clk = 0, rst = 1;
    always #(T/2) clk = ~clk;

    // ---- DUTs ----
    reg  [7:0] tx_data = 0;
    reg        tx_valid = 0;
    wire       tx_busy, tx_line;

    reg        use_tb_line = 0;    // 0: dut_rx listens to tx, 1: listens to tb_line
    reg        tb_line = 1;
    wire       rx_line = use_tb_line ? tb_line : tx_line;
    wire [7:0] rx_data;
    wire       rx_got;

    reg        tb_line2 = 1;
    wire [7:0] rx2_data;
    wire       rx2_got;

    uart_tx #(.CLKS_PER_BIT(CPB))  dut_tx  (.clk(clk), .rst(rst), .data(tx_data), .valid(tx_valid),
                                            .busy(tx_busy), .tx(tx_line));
    uart_rx #(.CLKS_PER_BIT(CPB))  dut_rx  (.clk(clk), .rst(rst), .rx(rx_line),  .data(rx_data),  .got(rx_got));
    uart_rx #(.CLKS_PER_BIT(CPB2)) dut_rx2 (.clk(clk), .rst(rst), .rx(tb_line2), .data(rx2_data), .got(rx2_got));

    // ---- error reporting ----
    integer errors = 0;
    task fail(input [8*56-1:0] msg);
        begin errors = errors + 1; $display("FAIL %0s (t=%0t)", msg, $time); end
    endtask

    // ---- scoreboards: every received byte is logged in order ----
    reg [7:0] rx_log  [0:1023];
    reg [7:0] rx2_log [0:63];
    integer   rx_count = 0, rx2_count = 0;
    always @(posedge clk) begin
        if (rx_got)  begin rx_log[rx_count]   = rx_data;  rx_count  = rx_count + 1;  end
        if (rx2_got) begin rx2_log[rx2_count] = rx2_data; rx2_count = rx2_count + 1; end
    end

    // ---- busy pulse length monitor (time stamps, no counting races) ----
    realtime busy_rise = 0, busy_len = 0;
    always @(posedge tx_busy) busy_rise = $realtime;
    always @(negedge tx_busy) busy_len  = $realtime - busy_rise;

    // ---- helpers ----
    task send(input [7:0] b);
        begin
            @(negedge clk);
            while (tx_busy) @(negedge clk);
            tx_data = b; tx_valid = 1;
            @(negedge clk);              // the rising edge in between accepted the byte
            tx_valid = 0;
        end
    endtask

    // drive one 8N1 frame on tb_line2, each bit lasting bit_ns nanoseconds.
    // (drives the signal directly: a task "output" argument would only be
    //  copied out when the task ends, so the line would never toggle)
    task drive_frame2(input [7:0] b, input real bit_ns);
        integer i;
        begin
            tb_line2 = 0; #(bit_ns);                                    // start bit
            for (i = 0; i < 8; i = i + 1) begin tb_line2 = b[i]; #(bit_ns); end
            tb_line2 = 1; #(bit_ns);                                    // stop bit
        end
    endtask

    task wait_count(input integer which, input integer expected, input integer max_clks);
        integer k;
        begin
            k = 0;
            while (((which == 1) ? rx_count : rx2_count) < expected && k < max_clks) begin
                @(posedge clk); k = k + 1;
            end
        end
    endtask

    integer i, k;
    reg [7:0] sampled;
    reg [7:0] t5_bytes [0:7];

    initial begin
        #(T * 3_000_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    initial begin
        repeat (5) @(negedge clk);
        rst = 0;
        repeat (3) @(negedge clk);

        // ---------- T1 reset state ----------
        if (tx_line !== 1'b1) fail("T1 tx not idle high after reset");
        if (tx_busy !== 1'b0) fail("T1 busy not 0 after reset");
        $display("T1 reset state checked");

        // ---------- T2 frame shape ----------
        send(8'hA5);
        wait (tx_busy == 0);
        #1;                              // let the monitor record the length first
        if (busy_len != 10 * CPB * T) fail("T2 busy is not exactly 10 bit times");
        $display("T2 busy lasted %0.0f ns (10 bit times = %0d ns)", busy_len, 10 * CPB * T);
        wait_count(1, 1, 4 * CPB);
        if (rx_count != 1 || rx_log[0] !== 8'hA5) fail("T2 0xA5 not received");

        // sample the line in the middle of every bit of 0x3C
        send(8'h3C);                     // returns half a clock after the start bit began
        #(CPB * T / 2);                  // now in the middle of the start bit
        if (tx_line !== 1'b0) fail("T2 start bit not low");
        for (i = 0; i < 8; i = i + 1) begin
            #(CPB * T);
            sampled[i] = tx_line;
        end
        if (sampled !== 8'h3C) fail("T2 data bits wrong order or value");
        #(CPB * T);
        if (tx_line !== 1'b1) fail("T2 stop bit not high");
        wait_count(1, 2, 4 * CPB);
        if (rx_log[1] !== 8'h3C) fail("T2 0x3C not received");
        $display("T2 frame shape checked: start low, LSB first, stop high");

        // ---------- T3 all 256 values ----------
        rx_count = 0;
        for (i = 0; i < 256; i = i + 1) send(i[7:0]);
        wait_count(1, 256, 20 * CPB);
        if (rx_count != 256) fail("T3 wrong number of bytes received");
        for (i = 0; i < 256 && i < rx_count; i = i + 1)
            if (rx_log[i] !== i[7:0]) begin
                $display("  byte %0d: got %h", i, rx_log[i]);
                fail("T3 byte mismatch");
            end
        $display("T3 loopback of all 256 byte values: received %0d", rx_count);

        // ---------- T4 back-to-back ----------
        rx_count = 0;
        for (i = 0; i < 20; i = i + 1) send(8'h40 + i);   // send() loads the moment busy is low
        wait_count(1, 20, 20 * CPB);
        if (rx_count != 20) fail("T4 lost bytes in back-to-back sending");
        for (i = 0; i < rx_count; i = i + 1)
            if (rx_log[i] !== 8'h40 + i) fail("T4 byte mismatch");
        $display("T4 back-to-back: %0d of 20 bytes received", rx_count);

        // ---------- T5 sender clock 3% off ----------
        t5_bytes[0] = 8'hC3; t5_bytes[1] = 8'h5A; t5_bytes[2] = 8'hFF; t5_bytes[3] = 8'h00;
        t5_bytes[4] = 8'h80; t5_bytes[5] = 8'h01; t5_bytes[6] = 8'hAA; t5_bytes[7] = 8'h55;
        rx2_count = 0;
        for (i = 0; i < 4; i = i + 1) drive_frame2(t5_bytes[i], CPB2 * T * 1.03);   // 3% slow
        for (i = 4; i < 8; i = i + 1) drive_frame2(t5_bytes[i], CPB2 * T * 0.97);   // 3% fast
        wait_count(2, 8, 4 * CPB2);
        if (rx2_count != 8) fail("T5 bytes lost with 3% clock mismatch");
        for (i = 0; i < rx2_count && i < 8; i = i + 1)
            if (rx2_log[i] !== t5_bytes[i]) begin
                $display("  byte %0d: got %h want %h", i, rx2_log[i], t5_bytes[i]);
                fail("T5 wrong value with 3% clock mismatch");
            end
        $display("T5 receiver with sender 3%% slow / 3%% fast: %0d of 8 bytes", rx2_count);

        // ---------- T6 glitch rejection ----------
        use_tb_line = 1; tb_line = 1;
        repeat (2 * CPB) @(negedge clk);
        rx_count = 0;
        tb_line = 0; repeat (CPB / 4) @(negedge clk); tb_line = 1;   // 1/4-bit low pulse
        repeat (20 * CPB) @(negedge clk);
        if (rx_count != 0) fail("T6 glitch produced a byte");
        $display("T6 glitch rejected (bytes received: %0d)", rx_count);
        use_tb_line = 0;

        // ---------- T7 reset mid-frame ----------
        send(8'h00);
        repeat (3 * CPB) @(negedge clk);           // inside the data bits
        rst = 1; repeat (2) @(negedge clk);
        if (tx_line !== 1'b1) fail("T7 tx not idle high after reset");
        if (tx_busy !== 1'b0) fail("T7 busy not cleared by reset");
        rst = 0;
        repeat (2 * CPB) @(negedge clk);
        rx_count = 0;
        send(8'h77);
        wait_count(1, 1, 15 * CPB);
        if (rx_count != 1 || rx_log[0] !== 8'h77) fail("T7 UART not working after reset");
        $display("T7 reset mid-frame recovered");

        $display("%0d errors", errors);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
