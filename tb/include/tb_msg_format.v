// ============================================================================
// tb_msg_format.v - checks rtl/include/msg_format.vh against the Python model
//
// WHY: the parser, order books and Python model all depend on the message
// layout. If the Verilog macros and the Python code disagree on even one bit,
// every later test would compare against the wrong thing. This test reads
// vectors made by model/gen_msg_vectors.py and checks, for every message:
//   - each field macro (`MSG_TYPE, `MSG_SIDE, ...) gives Python's value
//   - `MSG_CHK_OK agrees with Python about good / bad checksums
// It also checks a few hand-written words so the test doesn't depend only on
// the Python side being right.
//
// Vector folder: +VECDIR=<path> (the runner and the Vivado project set it);
// without it the test looks in tb/vectors (works when run from the SI folder).
//
// Run:  python scripts/run_tests.py msg_format
//       or in Vivado: simulation set sim_msg_format -> Run Simulation
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps
`include "msg_format.vh"

module tb_msg_format;
    reg [63:0] w;
    reg [1:0]  e_type;
    reg        e_side;
    reg [4:0]  e_sym;
    reg [15:0] e_oid, e_price, e_qty;
    reg        e_ok;
    integer fd, n, errors, count, bad_count;
    reg [8*512-1:0] vec_dir, fname;

    task fail(input [8*24-1:0] what, input [63:0] got, input [63:0] want);
        begin
            errors = errors + 1;
            if (errors <= 10)
                $display("FAIL line %0d word %h: %0s got %h want %h", count, w, what, got, want);
        end
    endtask

    initial begin
        errors = 0; count = 0; bad_count = 0;

        // ---- hand-written checks (independent of Python) ----
        w = 64'h0000_0000_0000_0000;
        if (!`MSG_CHK_OK(w)) fail("all-zero chk", 0, 1);
        // type=cancel, side=ask, sym=5, oid=0x1234, price=0x61A8, qty=0x00C8
        w = {2'b01, 1'b1, 5'd5, 16'h1234, 16'h61A8, 16'h00C8, 8'h00};
        w[7:0] = w[63:56] ^ w[55:48] ^ w[47:40] ^ w[39:32] ^ w[31:24] ^ w[23:16] ^ w[15:8];
        if (`MSG_TYPE(w)  !== 2'b01)    fail("hand type", `MSG_TYPE(w), 1);
        if (`MSG_SIDE(w)  !== 1'b1)     fail("hand side", `MSG_SIDE(w), 1);
        if (`MSG_SYM(w)   !== 5'd5)     fail("hand sym", `MSG_SYM(w), 5);
        if (`MSG_OID(w)   !== 16'h1234) fail("hand oid", `MSG_OID(w), 16'h1234);
        if (`MSG_PRICE(w) !== 16'h61A8) fail("hand price", `MSG_PRICE(w), 16'h61A8);
        if (`MSG_QTY(w)   !== 16'h00C8) fail("hand qty", `MSG_QTY(w), 16'hC8);
        if (!`MSG_CHK_OK(w))            fail("hand chk ok", 0, 1);
        w[20] = ~w[20];
        if (`MSG_CHK_OK(w))             fail("hand chk bad", 1, 0);

        // ---- vectors from Python ----
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        $sformat(fname, "%0s/msg_vectors.txt", vec_dir);
        fd = $fopen(fname, "r");
        if (fd == 0) begin
            $display("FAIL cannot open %0s (run python model/gen_msg_vectors.py, check +VECDIR)", fname);
            $display("TEST FAILED");
            $finish;
        end
        while (!$feof(fd)) begin
            n = $fscanf(fd, "%h %h %h %h %h %h %h %h\n", w, e_type, e_side, e_sym, e_oid, e_price, e_qty, e_ok);
            if (n == 8) begin
                count = count + 1;
                if (!e_ok) bad_count = bad_count + 1;
                if (`MSG_TYPE(w)  !== e_type)  fail("type",  `MSG_TYPE(w),  e_type);
                if (`MSG_SIDE(w)  !== e_side)  fail("side",  `MSG_SIDE(w),  e_side);
                if (`MSG_SYM(w)   !== e_sym)   fail("symbol",`MSG_SYM(w),   e_sym);
                if (`MSG_OID(w)   !== e_oid)   fail("oid",   `MSG_OID(w),   e_oid);
                if (`MSG_PRICE(w) !== e_price) fail("price", `MSG_PRICE(w), e_price);
                if (`MSG_QTY(w)   !== e_qty)   fail("qty",   `MSG_QTY(w),   e_qty);
                if (`MSG_CHK_OK(w) !== e_ok)   fail("checksum_ok", `MSG_CHK_OK(w), e_ok);
            end
        end
        $fclose(fd);

        $display("checked %0d vectors (%0d with bad checksum), %0d errors", count, bad_count, errors);
        if (count < 2000) begin
            $display("FAIL too few vectors read (%0d)", count);
            errors = errors + 1;
        end
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
