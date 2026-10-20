// ============================================================================
// tb_mmio_devices.v - tests rtl/mmio/mmio_devices.v (one core's UART register,
//                     cycle counter, SYS; one per core since Step 15)
//
// WHY: everything the software sees of the outside world goes through these
// registers: printed results, the cycle counts we'll put in the report, the exit
// code. A lost byte or a counter that's off by one would show up as a "core bug"
// or a wrong latency number much later.
//
// The testbench acts like the core on the bus (same timing: a store is one cycle
// of wen; a load holds ren and gives one rd_strobe cycle, where the data is taken),
// and like the output merger on the other side (tx_full, tx_idle, rx_got / rx_data;
// the merger itself: tb/periph/tb_uart_merger.v). The device is core H's (CORE_ID 2).
//
// Tests:
//   T1 reset state: STATUS = TX idle only, ID = 0x48465433, CORE_ID = 2, unmapped
//      addresses read 0
//   T2 TX: each write to TX hands its byte to the merger (tx_valid, one cycle);
//      while tx_full a write is dropped; STATUS bit0 = tx_full, bit2 = tx_idle
//   T3 TX the way software does it (wait while full) with tx_full going on and off:
//      100 bytes, none lost, in order
//   T4 RX: a received byte sets bit1; reading RX returns it and clears bit1; holding
//      ren without rd_strobe (a frozen core) does NOT clear it; two bytes without a
//      read set the overrun bit and keep the newer byte
//   T5 cycle counter: two reads N cycles apart differ by exactly N; HI is latched by
//      the LO read; writing LO restarts from 0 (exact value checked)
//   T6 time stamps: TIN/TOUT hold the counter value of the stamp_in/stamp_out cycle
//   T7 SYS_EXIT: exit_valid pulses once, exit_code holds the value, EXIT reads it back,
//      exited stays set
//   T8 writes to read-only and unmapped addresses change nothing
//
// Run:  python scripts/run_tests.py mmio
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps
`include "mmio_map.vh"

module tb_mmio_devices;
    localparam T = 10, CPB = 8;
    localparam [31:0] A_TX = `ADDR_UART + `UART_TX_OFF, A_ST = `ADDR_UART + `UART_STATUS_OFF,
                      A_RX = `ADDR_UART + `UART_RX_OFF, A_LO = `ADDR_CYCLE + `CYCLE_LO_OFF,
                      A_HI = `ADDR_CYCLE + `CYCLE_HI_OFF, A_TIN = `ADDR_CYCLE + `CYCLE_TIN_OFF,
                      A_TOUT = `ADDR_CYCLE + `CYCLE_TOUT_OFF, A_EXIT = `ADDR_SYS + `SYS_EXIT_OFF,
                      A_ID = `ADDR_SYS + `SYS_ID_OFF, A_CID = `ADDR_SYS + `SYS_CORE_ID_OFF;

    reg clk = 0, rst = 1;
    always #(T/2) clk = ~clk;

    reg         en = 0, wen = 0, ren = 0, rd_strobe = 0, stamp_in = 0, stamp_out = 0;
    reg  [31:0] addr = 0, wdata = 0;
    wire [31:0] rdata, exit_code;
    wire [63:0] cycle_count;
    wire        exit_valid, exited, tx_valid;
    wire [7:0]  tx_byte;
    reg         tx_full = 0, tx_idle = 1, rx_got = 0;
    reg  [7:0]  rx_data = 0;

    mmio_devices #(.CORE_ID(2'd2)) dut (
        .clk(clk), .rst(rst), .en(en), .wen(wen), .ren(ren), .rd_strobe(rd_strobe),
        .addr(addr), .wdata(wdata), .rdata(rdata),
        .tx_valid(tx_valid), .tx_byte(tx_byte), .tx_full(tx_full), .tx_idle(tx_idle),
        .rx_got(rx_got), .rx_data(rx_data),
        .stamp_in(stamp_in), .stamp_out(stamp_out),
        .exit_valid(exit_valid), .exit_code(exit_code), .exited(exited), .cycle_count(cycle_count));

    // what the merger gets
    reg [7:0] log [0:255];
    integer   n_heard = 0, tx_while_full = 0;
    always @(posedge clk) if (tx_valid) begin
        if (tx_full) tx_while_full = tx_while_full + 1;
        log[n_heard] = tx_byte; n_heard = n_heard + 1;
    end
    // T3: the merger's buffer fills up after some of our bytes (only our own write can
    // fill it) and empties again a few cycles later
    reg  wobble = 0, last_tx = 0;
    integer wb = 0;
    always @(negedge clk) if (wobble) begin
        if (tx_full) begin wb = wb + 1; if (wb % 5 == 0) tx_full = 0; end
        else if (last_tx && n_heard % 3 == 0) tx_full = 1;
    end
    always @(posedge clk) last_tx = tx_valid;

    integer exits = 0;
    always @(posedge clk) if (exit_valid) exits = exits + 1;

    integer errors = 0, i, k;
    reg [7:0] sent [0:127];
    reg [31:0] v, v2;

    task fail(input [8*56-1:0] msg);
        begin errors = errors + 1; $display("FAIL %0s (t=%0t)", msg, $time); end
    endtask

    // ---- bus helpers (inputs change on the falling edge) ----
    task bus_write(input [31:0] a, input [31:0] d);
        begin
            @(negedge clk); en = 1; wen = 1; addr = a; wdata = d;
            @(negedge clk); en = 0; wen = 0;
        end
    endtask

    // a load: like the core, data is taken at the end of the rd_strobe cycle
    task bus_read(input [31:0] a, output [31:0] d);
        begin
            @(negedge clk); en = 1; ren = 1; rd_strobe = 1; addr = a;
            @(posedge clk); d = rdata;
            @(negedge clk); en = 0; ren = 0; rd_strobe = 0;
        end
    endtask

    task send_rx(input [7:0] b);                // a byte from the receiver: one cycle of rx_got
        begin
            @(negedge clk); rx_got = 1; rx_data = b;
            @(negedge clk); rx_got = 0;
        end
    endtask

    initial begin
        #(T * 500_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    initial begin
        repeat (4) @(negedge clk);
        rst = 0;
        repeat (2) @(negedge clk);

        // ---------- T1 ----------
        bus_read(A_ST, v);  if (v !== 32'h4) fail("T1 STATUS after reset is not just TX idle");
        bus_read(A_ID, v);  if (v !== 32'h48465433) fail("T1 ID");
        bus_read(A_CID, v); if (v !== 32'd2) fail("T1 CORE_ID");
        if (exited !== 1'b0) fail("T1 exited after reset");
        bus_read(32'hF000_0050, v); if (v !== 0) fail("T1 mailbox (unmapped) not 0");
        bus_read(32'hF000_0104, v); if (v !== 0) fail("T1 lane (unmapped) not 0");
        bus_read(32'hF000_0F00, v); if (v !== 0) fail("T1 perf (unmapped) not 0");
        $display("T1 reset state checked");

        // ---------- T2 TX: bytes to the merger, dropped while full ----------
        n_heard = 0;
        for (i = 0; i < 5; i = i + 1) bus_write(A_TX, 8'h30 + i);
        @(negedge clk); tx_full = 1;
        bus_read(A_ST, v); if (v[0] !== 1'b1) fail("T2 STATUS bit0 does not follow tx_full");
        bus_write(A_TX, 8'h99);                              // dropped
        @(negedge clk); tx_full = 0; tx_idle = 0;
        bus_read(A_ST, v); if (v[2] !== 1'b0 || v[0] !== 1'b0) fail("T2 STATUS bit2 does not follow tx_idle");
        @(negedge clk); tx_idle = 1;
        if (n_heard != 5) begin $display("  merger got %0d bytes", n_heard); fail("T2 wrong number of bytes"); end
        for (i = 0; i < n_heard && i < 5; i = i + 1)
            if (log[i] !== 8'h30 + i) fail("T2 byte wrong or out of order");
        if (tx_while_full != 0) fail("T2 a byte was handed over while full");
        $display("T2 5 bytes handed over in order, 1 dropped while full");

        // ---------- T3 TX the software way ----------
        n_heard = 0; wobble = 1;
        for (i = 0; i < 100; i = i + 1) begin
            v = 1;
            while (v[0]) bus_read(A_ST, v);
            sent[i] = $random;
            bus_write(A_TX, {24'b0, sent[i]});
        end
        wobble = 0; @(negedge clk); tx_full = 0;
        if (n_heard != 100 || tx_while_full != 0) begin $display("  merger got %0d bytes", n_heard); fail("T3 bytes lost"); end
        for (i = 0; i < 100 && i < n_heard; i = i + 1)
            if (log[i] !== sent[i]) fail("T3 byte differs");
        $display("T3 100 bytes with polling while the buffer fills and empties, none lost");

        // ---------- T4 RX ----------
        send_rx(8'hA7);
        bus_read(A_ST, v); if (!v[1]) fail("T4 rx waiting bit not set");
        // a frozen core keeps ren high without rd_strobe: must not consume the byte
        @(negedge clk); en = 1; ren = 1; rd_strobe = 0; addr = A_RX;
        repeat (5) @(negedge clk);
        en = 0; ren = 0;
        bus_read(A_ST, v); if (!v[1]) fail("T4 byte consumed without rd_strobe");
        bus_read(A_RX, v); if (v !== 32'hA7) fail("T4 wrong RX byte");
        bus_read(A_ST, v); if (v[1]) fail("T4 rx waiting not cleared by the read");
        send_rx(8'h11); send_rx(8'h22);
        bus_read(A_ST, v); if (!v[3]) fail("T4 overrun not flagged");
        bus_read(A_RX, v); if (v !== 32'h22) fail("T4 overrun did not keep the newer byte");
        bus_read(A_ST, v); if (v[3] || v[1]) fail("T4 overrun/waiting not cleared by the read");
        $display("T4 RX: byte, read clears, no clear while frozen, overrun");

        // ---------- T5 cycle counter ----------
        bus_read(A_LO, v);
        repeat (37) @(negedge clk);
        bus_read(A_LO, v2);
        // the two reads are 37 + 2 cycles apart (bus_read itself takes 2 cycles)
        if (v2 - v !== 39) begin $display("  diff %0d", v2 - v); fail("T5 counter difference not exact"); end
        bus_write(A_LO, 32'hDEAD);                       // any value clears
        bus_read(A_LO, v);
        if (v !== 1) begin $display("  after clear: %0d", v); fail("T5 counter not restarted at 0"); end
        @(negedge clk); dut.cnt = 64'h0000_0005_FFFF_FFF0;
        bus_read(A_LO, v); bus_read(A_HI, v2);
        if (v2 !== 5) fail("T5 HI not latched by the LO read");
        repeat (40) @(negedge clk);                      // LO wraps, HI becomes 6
        bus_read(A_HI, v2); if (v2 !== 5) fail("T5 HI changed without a new LO read");
        bus_read(A_LO, v); bus_read(A_HI, v2); if (v2 !== 6) fail("T5 HI wrong after wrap");
        $display("T5 cycle counter exact, HI latch, clear");

        // ---------- T6 stamps ----------
        @(negedge clk); stamp_in = 1; v = dut.cnt[31:0]; @(negedge clk); stamp_in = 0;
        repeat (10) @(negedge clk);
        @(negedge clk); stamp_out = 1; v2 = dut.cnt[31:0]; @(negedge clk); stamp_out = 0;
        bus_read(A_TIN, k);  if (k !== v)  fail("T6 TIN wrong");
        bus_read(A_TOUT, k); if (k !== v2) fail("T6 TOUT wrong");
        $display("T6 time stamps");

        // ---------- T7 SYS ----------
        exits = 0;
        bus_write(A_EXIT, 32'h0000_002A);
        repeat (3) @(negedge clk);
        if (exits != 1) fail("T7 exit_valid not exactly one pulse");
        if (exit_code !== 32'h2A) fail("T7 exit_code");
        bus_read(A_EXIT, v); if (v !== 32'h2A) fail("T7 EXIT read back");
        if (exited !== 1'b1) fail("T7 exited not set");
        $display("T7 SYS_EXIT");

        // ---------- T8 writes that must do nothing ----------
        bus_write(A_ST, 32'hFFFF_FFFF);
        bus_write(A_ID, 32'h0);
        bus_write(A_RX, 32'h55);
        bus_write(32'hF000_0108, 32'h1234);
        bus_read(A_ST, v);  if (v !== 32'h4) fail("T8 STATUS changed by a write");
        bus_read(A_ID, v);  if (v !== 32'h48465433) fail("T8 ID changed by a write");
        bus_write(A_CID, 32'h0);
        bus_read(A_CID, v); if (v !== 32'd2) fail("T8 CORE_ID changed by a write");
        bus_read(32'hF000_0108, v); if (v !== 0) fail("T8 unmapped address kept a value");
        if (n_heard != 100) fail("T8 a write to RX/STATUS sent a byte");
        $display("T8 read-only / unmapped writes ignored");

        $display("%0d errors", errors);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
