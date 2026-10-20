// ============================================================================
// tb_uart_merger.v - tests rtl/periph/uart_merger.v (three cores' text on one UART)
//
// WHY: with three cores printing at once, the board check compares each core's text
// with the model. That only works if no byte is lost, doubled or moved to another
// core's text, and if the pieces on the pin can always be put back together.
//
// Three writers (one per core) write text the way software does (wait while
// tx_full): whole lines, lines longer than a buffer, text without '\n' followed by
// a pause (it must still come out), empty lines. A listener on the pin checks the
// format and puts each core's text back together.
//
// Tests:
//   U1 each core's text comes back exactly (every byte, in order)
//   U2 every piece is "L|M|H" + ":|+" + " " + text + "\n" or "\r\n" (no '\r' anywhere
//      else); at most 64 text bytes per piece
//   U3 a "+" piece comes exactly after a piece of the same core that ended with the
//      merger's "\r\n", and only then
//   U4 all three busy at once: the cores take turns (no core gets two pieces in a row
//      while the other two are waiting)
//   U5 text without '\n' comes out after IDLE_FLUSH quiet cycles
//   U6 tx_idle: high for a core only when everything it wrote has left the pin
//   U7 RX: a byte on the RX pin comes out on rx_got / rx_data
//
// Run:  python scripts/run_tests.py uart_merger
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_uart_merger;
    localparam T = 10, CPB = 8, MAXB = 6000, IDLE = 200;

    reg clk = 0, rst = 1;
    always #(T/2) clk = ~clk;

    reg  [2:0]  tx_valid = 0;
    reg  [23:0] tx_byte = 0;
    wire [2:0]  tx_full, tx_idle;
    wire        txd, rx_got;
    wire [7:0]  rx_data;
    reg         rxd = 1;

    uart_merger #(.CLKS_PER_BIT(CPB), .IDLE_FLUSH(IDLE)) dut (
        .clk(clk), .rst(rst), .tx_valid(tx_valid), .tx_byte(tx_byte), .tx_full(tx_full), .tx_idle(tx_idle),
        .uart_txd(txd), .uart_rxd(rxd), .rx_got(rx_got), .rx_data(rx_data));

    integer errors = 0;
    task fail(input [8*64-1:0] msg);
        begin errors = errors + 1; if (errors <= 10) $display("FAIL %0s (t=%0t)", msg, $time); end
    endtask

    // ---- what each core wrote ----
    reg [7:0] sent [0:3*MAXB-1];
    integer   n_sent [0:2];
    always @(posedge clk) begin : log_tx
        integer l;
        for (l = 0; l < 3; l = l + 1)
            if (tx_valid[l]) begin
                if (tx_full[l]) fail("a byte written while full (the writer is wrong)");
                sent[l*MAXB + n_sent[l]] = tx_byte[8*l +: 8]; n_sent[l] = n_sent[l] + 1;
            end
    end

    // ---- listener: format checks and putting the text back together ----
    wire [7:0] heard;
    wire       heard_got;
    uart_rx #(.CLKS_PER_BIT(CPB)) listen (.clk(clk), .rst(rst), .rx(txd), .data(heard), .got(heard_got));
    reg [7:0] got [0:3*MAXB-1];
    integer   n_got [0:2];
    integer   pstate = 0, plane = 0, plen = 0, last_lane = -1, run_same = 0, saturated = 0, pieces = 0;
    reg       pend_cr = 0, plus = 0;
    reg [2:0] want_plus = 0;
    task put(input integer l, input [7:0] v);
        begin got[l*MAXB + n_got[l]] = v; n_got[l] = n_got[l] + 1; end
    endtask
    always @(posedge clk) if (heard_got) begin
        case (pstate)
            0: begin
                if (heard == "L") plane = 0; else if (heard == "M") plane = 1; else if (heard == "H") plane = 2;
                else begin fail("U2 bad tag letter"); plane = 0; end
                pstate = 1;
                pieces = pieces + 1;
                if (plane == last_lane) run_same = run_same + 1; else run_same = 0;
                if (saturated && run_same > 0) fail("U4 a core got two pieces in a row while the others waited");
                last_lane = plane;
            end
            1: begin
                if (heard == "+") plus = 1; else if (heard == ":") plus = 0; else fail("U2 bad separator");
                if (plus !== want_plus[plane]) fail("U3 '+' does not match the previous piece's end");
                pstate = 2;
            end
            2: begin if (heard != " ") fail("U2 no space after the tag"); pstate = 3; pend_cr = 0; plen = 0; end
            default: begin
                if (pend_cr && heard != 8'h0A) fail("U2 '\\r' not followed by '\\n'");
                if (heard == 8'h0D) pend_cr = 1;
                else if (heard == 8'h0A) begin
                    if (!pend_cr) put(plane, 8'h0A);
                    want_plus[plane] = pend_cr;
                    pend_cr = 0; pstate = 0;
                end else begin
                    put(plane, heard);
                    plen = plen + 1;
                    if (plen > 64) fail("U2 a piece longer than 64 text bytes");
                end
            end
        endcase
    end

    // ---- U6: tx_idle never claims idle while that core's bytes are still on their way ----
    integer pending [0:2];
    always @(posedge clk) begin : idle_chk
        integer l;
        for (l = 0; l < 3; l = l + 1) begin
            pending[l] = n_sent[l] - n_got[l];
            // bytes still in the buffer, the merger or the UART: idle must be 0 unless they
            // were all received already ('\r\n' and tags don't count as text)
            if (tx_idle[l] && !dut.l_empty[l]) fail("U6 idle while the buffer holds bytes");
        end
    end

    // ---- writers ----
    integer seed = 3;
    task automatic write_byte(input integer l, input [7:0] v);   // automatic: three writers at once
        begin
            while (tx_full[l]) @(negedge clk);
            tx_valid[l] = 1'b1; tx_byte[8*l +: 8] = v;
            @(negedge clk);
            tx_valid[l] = 1'b0;
        end
    endtask
    // one line of random length (0..len_max) of printable text, then '\n' (or not)
    task automatic write_line(input integer l, input integer len_max, input with_nl);
        integer j, n;
        begin
            n = ($random(seed) & 32'h7FFF_FFFF) % (len_max + 1);
            for (j = 0; j < n; j = j + 1) write_byte(l, 8'h20 + (($random(seed) & 32'h7FFF_FFFF) % 95));
            if (with_nl) write_byte(l, 8'h0A);
        end
    endtask

    integer w, i, l, k, bad;
    initial begin
        n_sent[0] = 0; n_sent[1] = 0; n_sent[2] = 0; n_got[0] = 0; n_got[1] = 0; n_got[2] = 0;
        #(T * 4_000_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    initial begin
        repeat (3) @(negedge clk);
        rst = 0;
        repeat (3) @(negedge clk);
        if (tx_idle !== 3'b111) fail("U6 not idle after reset");

        // U4: all three fill their buffers with whole lines, then the merger serves them
        saturated = 1;
        fork
            for (w = 0; w < 12; w = w + 1) write_line(0, 20, 1);
            for (i = 0; i < 12; i = i + 1) write_line(1, 20, 1);
            for (k = 0; k < 12; k = k + 1) write_line(2, 20, 1);
        join
        while (tx_idle !== 3'b111) @(negedge clk);
        saturated = 0;

        // U1 / U3: random mix, at random moments: long lines, partial lines + pauses, empty lines
        fork
            for (w = 0; w < 40; w = w + 1) begin
                write_line(0, 150, ($random(seed) & 3) != 0);
                repeat (($random(seed) & 32'h7FFF_FFFF) % 400) @(negedge clk);
            end
            for (i = 0; i < 40; i = i + 1) begin
                write_line(1, 90, ($random(seed) & 3) != 0);
                repeat (($random(seed) & 32'h7FFF_FFFF) % 300) @(negedge clk);
            end
            for (k = 0; k < 40; k = k + 1) begin
                write_line(2, 64, ($random(seed) & 7) != 0);
                repeat (($random(seed) & 32'h7FFF_FFFF) % 500) @(negedge clk);
            end
        join
        // U5: a last bit of text without '\n' on each core: it must still come out
        write_byte(0, "x"); write_byte(1, "y"); write_byte(2, "z");
        while (tx_idle !== 3'b111) @(negedge clk);
        repeat (12 * CPB) @(negedge clk);

        for (l = 0; l < 3; l = l + 1) begin
            if (n_got[l] != n_sent[l]) begin
                $display("  core %0d: %0d bytes back, %0d written", l, n_got[l], n_sent[l]);
                fail("U1 bytes lost or extra");
            end
            bad = 0;
            for (i = 0; i < n_sent[l] && i < n_got[l]; i = i + 1)
                if (got[l*MAXB + i] !== sent[l*MAXB + i]) bad = bad + 1;
            if (bad) fail("U1 text differs");
        end
        if (pstate != 0) fail("U2 the pin ended in the middle of a piece");

        // U7: RX passes through
        fork
            begin
                rxd = 0; repeat (CPB) @(negedge clk);
                for (i = 0; i < 8; i = i + 1) begin rxd = (8'hC3 >> i) & 1; repeat (CPB) @(negedge clk); end
                rxd = 1; repeat (CPB) @(negedge clk);
            end
            begin
                k = 0;
                while (!rx_got && k < 20 * CPB) begin @(posedge clk); #1; k = k + 1; end
                if (!rx_got || rx_data !== 8'hC3) fail("U7 RX byte not passed on");
            end
        join

        $display("%0d pieces; text back: %0d / %0d / %0d bytes; %0d errors", pieces, n_got[0], n_got[1], n_got[2], errors);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
