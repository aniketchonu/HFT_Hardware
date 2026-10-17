// ============================================================================
// tb_imem_bram.v - tests rtl/mem/imem_bram.v (instruction memory)
//
// WHY: the core's fetch timing depends on this memory answering exactly one
// cycle after it gets an address. One cycle early or late and every program
// runs the wrong instructions.
//
// Tests:
//   T1 before anything is loaded every word is a nop (0x00000013)
//   T2 read latency is exactly 1 cycle
//   T3 holding the address keeps the output steady (this is what a stalled PC does)
//   T4 the low 2 address bits are ignored
//   T5 5,000 random addresses (fixed seed) against a copy of the contents
//
// Run:  python scripts/run_tests.py imem
//       or in Vivado: simulation set sim_imem_bram -> Run Simulation
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_imem_bram;
    localparam T = 10, WORDS = 256, AW = 8;

    reg clk = 0;
    always #(T/2) clk = ~clk;

    reg  [31:0] raddr = 0;
    wire [31:0] rdata;
    imem_bram #(.WORDS(WORDS), .AW(AW)) dut (.clk(clk), .raddr(raddr), .rdata(rdata));

    reg [31:0] copy [0:WORDS-1];
    reg [31:0] want;
    integer errors = 0, i, k, seed = 777;

    task fail(input [8*40-1:0] msg);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("FAIL %0s: raddr=%h got %h want %h", msg, raddr, rdata, want);
        end
    endtask

    initial begin
        #(T * 100_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    initial begin
        // T1
        @(negedge clk);
        want = 32'h0000_0013;
        for (i = 0; i < WORDS; i = i + 1) begin
            raddr = 4 * i; @(negedge clk);
            if (rdata !== want) fail("T1 not a nop");
        end
        $display("T1 empty memory reads nop");

        // load known contents (the same way the core testbench does)
        for (i = 0; i < WORDS; i = i + 1) begin
            copy[i] = {i[15:0], ~i[15:0]};
            dut.mem[i] = copy[i];
        end

        // T2
        raddr = 4 * 10; @(negedge clk);
        raddr = 4 * 20; #1;
        want = copy[10];
        if (rdata !== want) fail("T2 output changed before the edge");
        @(negedge clk);
        want = copy[20];
        if (rdata !== want) fail("T2 not ready 1 cycle later");
        $display("T2 read latency is exactly 1 cycle");

        // T3
        for (k = 0; k < 5; k = k + 1) begin
            @(negedge clk);
            if (rdata !== want) fail("T3 output moved while address held");
        end
        $display("T3 output steady while the address is held");

        // T4
        for (k = 0; k < 4; k = k + 1) begin
            raddr = 4 * 33 + k; @(negedge clk);
            want = copy[33];
            if (rdata !== want) fail("T4 low address bits not ignored");
        end
        $display("T4 low 2 address bits ignored");

        // T5
        for (k = 0; k < 5000; k = k + 1) begin
            i = $random(seed) & (WORDS - 1);
            raddr = 4 * i; @(negedge clk);
            want = copy[i];
            if (rdata !== want) fail("T5 random read");
        end
        $display("T5 5000 random reads");

        $display("%0d errors", errors);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
