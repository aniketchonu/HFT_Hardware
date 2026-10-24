// ============================================================================
// tb_div_unit.v - tests rtl/core/Div_Unit.v (DIV / DIVU / REM / REMU), and with
// parameter DIV_KIND = 1 the radix-4 divider rtl/core/Div_R4.v (Phase 3)
//
// WHY: a divider that is right "most of the time" is the classic hidden bug: the
// corner cases (divide by zero, INT_MIN / -1, negative remainders) are exactly
// what random tests rarely hit. And for this project the TIME matters too: every
// divide must take exactly the same number of cycles, whatever the operands.
//
// The expected answer comes from a reference function written straight from the
// RISC-V spec table (using Verilog's own / and %), independent of the divider's
// shift-and-subtract design.
//
// Tests:
//   T1 reset: running = 0, done = 0
//   T2 spec corner cases, all 4 ops: x/0, INT_MIN/-1, INT_MIN/1, -1/-1, signs of
//      quotient and remainder, 0/x, x/x
//   T3 latency: done goes high EXACTLY 33 cycles (radix-4: 17) after start, for every divide in
//      every test (checked on all of them, not just a few)
//   T4 the result stays valid and done stays high until ack, for random waits,
//      and a start pulse while busy is ignored
//   T5 30,000 random divides (fixed seed): small numbers, edge values and fully
//      random 32-bit values, all 4 ops, random ack delays
//   T6 back to back: a new divide starts the cycle after the previous ack
//
// Run:  python scripts/run_tests.py div
//       or in Vivado: simulation set sim_div_unit -> Run Simulation
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_div_unit;
    // DIV_KIND 0: div_unit (radix-2, 33 cycles start -> done)
    //          1: div_r4   (radix-4, 17 cycles start -> done; Phase 3, core M)
    parameter DIV_KIND = 0;
    localparam T = 10, LAT = (DIV_KIND == 1) ? 17 : 33;

    reg clk = 0, rst_n = 0;
    always #(T/2) clk = ~clk;

    reg         start = 0, ack = 0;
    reg  [1:0]  op = 0;
    reg  [31:0] a = 0, b = 0;
    wire        running, done;
    wire [31:0] result;

    generate
        if (DIV_KIND == 1) begin : g_r4
            div_r4 dut (.clk(clk), .rst_n(rst_n), .start(start), .ack(ack), .op(op),
                        .dividend(a), .divisor(b), .running(running), .done(done), .result(result));
        end else begin : g_r2
            div_unit dut (.clk(clk), .rst_n(rst_n), .start(start), .ack(ack), .op(op),
                          .dividend(a), .divisor(b), .running(running), .done(done), .result(result));
        end
    endgenerate

    integer errors = 0, checks = 0, seed = 2024, i, k, wait_cycles;

    // ---- RISC-V spec reference ----
    function [31:0] ref_div;
        input [1:0] f;            // 00 DIV, 01 DIVU, 10 REM, 11 REMU
        input [31:0] x, y;
        integer sx, sy;           // signed 32-bit copies (Verilog "integer" is signed)
        begin
            sx = x; sy = y;
            case (f)
                2'b00: if (y == 0) ref_div = 32'hFFFF_FFFF;
                       else if (x == 32'h8000_0000 && y == 32'hFFFF_FFFF) ref_div = 32'h8000_0000;
                       else ref_div = sx / sy;
                2'b01: if (y == 0) ref_div = 32'hFFFF_FFFF;
                       else ref_div = x / y;
                2'b10: if (y == 0) ref_div = x;
                       else if (x == 32'h8000_0000 && y == 32'hFFFF_FFFF) ref_div = 32'h0;
                       else ref_div = sx % sy;
                default: if (y == 0) ref_div = x;
                         else ref_div = x % y;
            endcase
        end
    endfunction

    // ---- one divide: start, check latency, optional wait, check result, ack ----
    task do_div(input [1:0] f, input [31:0] x, input [31:0] y, input integer hold);
        integer c, h;
        reg [31:0] want;
        begin
            want = ref_div(f, x, y);
            @(negedge clk);
            op = f; a = x; b = y; start = 1;
            @(negedge clk);
            start = 0;
            a = $random(seed); b = $random(seed);           // operands may change after start
            c = 1;
            while (!done && c < 100) begin @(negedge clk); c = c + 1; end
            if (c != LAT) begin
                errors = errors + 1;
                if (errors <= 10) $display("FAIL T3 latency %0d, want %0d (op %0d, %h / %h)", c, LAT, f, x, y);
            end
            // T4: hold
            for (h = 0; h < hold; h = h + 1) begin
                if (h == 1) start = 1;                       // ignored while busy
                @(negedge clk);
                start = 0;
                if (!done || result !== want) begin
                    errors = errors + 1;
                    if (errors <= 10) $display("FAIL T4 result/done not held while waiting for ack");
                end
            end
            checks = checks + 1;
            if (result !== want) begin
                errors = errors + 1;
                if (errors <= 10) $display("FAIL op %0d: %h / %h = %h, want %h", f, x, y, result, want);
            end
            ack = 1;
            @(negedge clk);
            ack = 0;
            if (done || running) begin
                errors = errors + 1;
                if (errors <= 10) $display("FAIL divider did not go idle after ack");
            end
        end
    endtask

    function [31:0] pick;      // operand mix: edge values, small numbers, random
        input integer r;
        begin
            case (r % 8)
                0: pick = 32'h8000_0000;
                1: pick = 32'hFFFF_FFFF;
                2: pick = 0;
                3: pick = 1;
                4: pick = $random(seed) & 32'hFF;
                5: pick = -($random(seed) & 32'hFF);
                default: pick = $random(seed);
            endcase
        end
    endfunction

    reg [31:0] cx [0:15];
    reg [31:0] cy [0:15];

    initial begin
        #(T * 3_000_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    initial begin
        repeat (3) @(negedge clk);
        // T1
        if (running !== 1'b0 || done !== 1'b0) begin errors = errors + 1; $display("FAIL T1 not idle in reset"); end
        rst_n = 1;
        @(negedge clk);
        if (running !== 1'b0 || done !== 1'b0) begin errors = errors + 1; $display("FAIL T1 not idle after reset"); end
        $display("T1 idle after reset");

        // T2 corner cases
        cx[0] = 100;           cy[0] = 7;
        cx[1] = -100;          cy[1] = 7;
        cx[2] = 100;           cy[2] = -7;
        cx[3] = -100;          cy[3] = -7;
        cx[4] = 5;             cy[4] = 0;
        cx[5] = -5;            cy[5] = 0;
        cx[6] = 0;             cy[6] = 0;
        cx[7] = 32'h8000_0000; cy[7] = 32'hFFFF_FFFF;
        cx[8] = 32'h8000_0000; cy[8] = 1;
        cx[9] = 32'h8000_0000; cy[9] = 32'h8000_0000;
        cx[10] = 32'hFFFF_FFFF; cy[10] = 32'hFFFF_FFFF;
        cx[11] = 0;            cy[11] = 12345;
        cx[12] = 32'h7FFF_FFFF; cy[12] = 32'h7FFF_FFFF;
        cx[13] = 1;            cy[13] = 32'hFFFF_FFFF;
        cx[14] = 32'hDEAD_BEEF; cy[14] = 32'h0000_1234;
        cx[15] = 32'hFFFF_FFFF; cy[15] = 2;
        for (i = 0; i < 16; i = i + 1)
            for (k = 0; k < 4; k = k + 1) do_div(k, cx[i], cy[i], 0);
        $display("T2 corner cases: 64 divides");

        // T4 holds (T3 is checked inside every do_div)
        for (i = 0; i < 20; i = i + 1) do_div(i % 4, $random(seed), ($random(seed) & 255) + 1, 1 + i % 5);
        $display("T4 result held until ack, start ignored while busy");

        // T5 random
        for (i = 0; i < ((DIV_KIND == 1) ? 100000 : 30000); i = i + 1)
            do_div($random(seed) & 3, pick($random(seed) & 32'h7FFF_FFFF), pick($random(seed) & 32'h7FFF_FFFF),
                   (($random(seed) & 7) == 0) ? 1 : 0);
        $display("T5 %0d random divides", (DIV_KIND == 1) ? 100000 : 30000);

        // T6 back to back: do_div already starts on the cycle after the previous ack
        for (i = 0; i < 10; i = i + 1) do_div(i % 4, 1000 + i, 7, 0);
        $display("T6 back to back");
        $display("T3 every divide took exactly %0d cycles from start to done", LAT);

        $display("%0d divides checked, %0d errors", checks, errors);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
