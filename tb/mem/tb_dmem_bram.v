// ============================================================================
// tb_dmem_bram.v - tests rtl/mem/dmem_bram.v (data memory)
//
// WHY: every load and store of the core goes through this. If a byte lane is
// wrong, or a load right after a store sees the old value, programs break in
// ways that are very hard to trace back from the core tests.
//
// A reference model (a plain array inside this testbench) is updated on every
// write. After each clock edge the read port must show what the model holds at
// the address that was given BEFORE the edge (1-cycle read), including the bytes
// written on that same edge.
//
// Tests:
//   T1 starts empty: every word reads 0
//   T2 read latency is exactly 1 cycle (output changes on the edge after the address)
//   T3 all 16 byte-strobe patterns on one word, each followed by a read
//   T4 write + read of the SAME word on the same edge, all 16 strobe patterns:
//      the read must already see the new bytes (the "collision" case)
//   T5 we = 0 never changes memory, whatever the other inputs do
//   T6 20,000 random cycles (fixed seed) over 8 words, so collisions happen often,
//      checked against the model every cycle
//
// Run:  python scripts/run_tests.py dmem
//       or in Vivado: simulation set sim_dmem_bram -> Run Simulation
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_dmem_bram;
    localparam T = 10, WORDS = 256, AW = 8;

    reg clk = 0;
    always #(T/2) clk = ~clk;

    reg  [31:0] raddr = 0, waddr = 0, wdata = 0;
    reg  [3:0]  wstrb = 0;
    reg         we = 0;
    wire [31:0] rdata;

    dmem_bram #(.WORDS(WORDS), .AW(AW)) dut (.clk(clk), .raddr(raddr), .rdata(rdata),
        .we(we), .waddr(waddr), .wdata(wdata), .wstrb(wstrb));

    reg [31:0] model [0:WORDS-1];
    reg [31:0] want;
    integer errors = 0, i, k, seed = 12345, checks = 0;

    task fail(input [8*48-1:0] msg);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("FAIL %0s: raddr=%h got %h want %h (t=%0t)", msg, raddr, rdata, want, $time);
        end
    endtask

    // apply this cycle's inputs on the next rising edge, update the model the same way,
    // then check the read port against the model
    task tick(input [8*48-1:0] name);
        reg [31:0] w;
        begin
            if (we) begin
                w = model[waddr[AW+1:2]];
                if (wstrb[0]) w[7:0]   = wdata[7:0];
                if (wstrb[1]) w[15:8]  = wdata[15:8];
                if (wstrb[2]) w[23:16] = wdata[23:16];
                if (wstrb[3]) w[31:24] = wdata[31:24];
            end
            want = model[raddr[AW+1:2]];
            if (we && waddr[AW+1:2] == raddr[AW+1:2]) want = w;    // newest data
            @(posedge clk);
            if (we) model[waddr[AW+1:2]] = w;
            @(negedge clk);
            checks = checks + 1;
            if (rdata !== want) fail(name);
        end
    endtask

    initial begin
        #(T * 100_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    initial begin
        for (i = 0; i < WORDS; i = i + 1) model[i] = 0;
        @(negedge clk);

        // T1
        for (i = 0; i < WORDS; i = i + 1) begin raddr = 4 * i; tick("T1 not empty at start"); end
        $display("T1 all %0d words read 0", WORDS);

        // T2: latency. Write a value, then move the address and look BEFORE the edge
        we = 1; waddr = 32'h40; wdata = 32'hCAFE_BABE; wstrb = 4'hF; raddr = 0; tick("T2 setup");
        we = 0; raddr = 32'h40;
        #1;
        want = 0;
        if (rdata !== 32'h0) fail("T2 output changed before the clock edge");
        tick("T2 value not there 1 cycle later");
        $display("T2 read latency is exactly 1 cycle");

        // T3: every strobe pattern
        for (k = 0; k < 16; k = k + 1) begin
            we = 1; waddr = 32'h80; wdata = 32'h11223344 * (k + 1); wstrb = k; raddr = 0;
            tick("T3 write");
            we = 0; raddr = 32'h80;
            tick("T3 byte strobes");
        end
        $display("T3 all 16 byte-strobe patterns");

        // T4: write and read the same word on the same edge
        for (k = 0; k < 16; k = k + 1) begin
            we = 1; waddr = 32'hC0; raddr = 32'hC0; wdata = 32'hA5A5_0000 ^ (k * 32'h0101_0101); wstrb = k;
            tick("T4 collision: read did not see the write");
        end
        we = 0;
        $display("T4 same-edge write + read sees the new bytes");

        // T5: we = 0 with everything else wiggling
        for (k = 0; k < 200; k = k + 1) begin
            we = 0; waddr = 4 * ($random(seed) & 7); wdata = $random(seed); wstrb = $random(seed);
            raddr = 4 * ($random(seed) & 7);
            tick("T5 memory changed with we = 0");
        end
        $display("T5 we = 0 never writes");

        // T6: random
        for (k = 0; k < 20000; k = k + 1) begin
            we    = $random(seed);
            waddr = 4 * ($random(seed) & 7) + ($random(seed) & 3);     // low bits must be ignored
            raddr = 4 * ($random(seed) & 7) + ($random(seed) & 3);
            wdata = $random(seed);
            wstrb = $random(seed);
            tick("T6 random");
        end
        we = 0;
        $display("T6 20000 random cycles");

        $display("%0d checks, %0d errors", checks, errors);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
