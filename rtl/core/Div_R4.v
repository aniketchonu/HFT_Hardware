`timescale 1ns/1ps
// ============================================================================
// Div_R4.v - radix-4 divider for DIV / DIVU / REM / REMU (Phase 3, core M)
//
// Same ports and the same results as div_unit (Div_Unit.v), so the core can use
// either one (RISCV_CPU parameter DIV_KIND). Restoring division, TWO quotient bits
// per clock: each step compares the partial remainder (shifted by 2 bits) with
// 1, 2 and 3 times the divisor at once and takes the largest that fits. Every
// divide takes the same time, whatever the operands:
//
//   cycle 0        start = 1: operands loaded (absolute values for signed ops)
//   cycles 1..16   two quotient bits per cycle
//   cycle 17       done = 1, result valid; it stays valid until ack = 1
//
// So a divide sits in EX for 18 cycles: 1 like any instruction + 17 extra
// (div_unit: 34 = 1 + 33).
//
// Spec corner cases (RISC-V M extension), the same way as div_unit:
//   x / 0      -> quotient all ones (-1), remainder x
//   INT_MIN/-1 -> quotient INT_MIN, remainder 0
//
// op = funct3[1:0]:  00 DIV   01 DIVU   10 REM   11 REMU
// Test: tb/core/tb_div_unit.v with DIV_KIND = 1
// ============================================================================
`include "SYSTEM_DEF.vh"

module div_r4 (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        start,          // begin a divide (ignored while running)
    input  wire        ack,            // the core took the result; go idle
    input  wire [1:0]  op,             // funct3[1:0]
    input  wire [31:0] dividend,       // rs1
    input  wire [31:0] divisor,        // rs2
    output wire        running,        // a divide is in progress or its result is waiting
    output wire        done,           // result valid this cycle
    output wire [31:0] result          // quotient or remainder, picked by op[1]
);
    wire is_unsigned = op[0];
    wire want_rem    = op[1];

    reg        busy;
    reg [4:0]  cnt;          // steps left (16 .. 0)
    reg [31:0] A_reg;        // partial remainder (always < |divisor|)
    reg [31:0] Q_reg;        // dividend shifting out, quotient shifting in
    reg [31:0] D_reg;        // |divisor|
    reg [33:0] D3_reg;       // 3 x |divisor|
    reg        neg_q, neg_r; // sign fixes for the signed ops
    reg        rem_sel;

    // partial remainder with the next two dividend bits: < 4 x |divisor|
    wire [33:0] p    = {A_reg, Q_reg[31:30]};
    wire [34:0] p_d1 = {1'b0, p} - {3'b0, D_reg};
    wire [34:0] p_d2 = {1'b0, p} - {2'b0, D_reg, 1'b0};
    wire [34:0] p_d3 = {1'b0, p} - {1'b0, D3_reg};

    wire a_neg = !is_unsigned && dividend[31];
    wire b_neg = !is_unsigned && divisor[31];
    wire [31:0] b_abs = b_neg ? (~divisor + 32'd1) : divisor;

    always @(posedge clk) begin
        if (!rst_n) begin
            busy <= 1'b0; cnt <= 5'd0;
            A_reg <= 32'd0; Q_reg <= 32'd0; D_reg <= 32'd0; D3_reg <= 34'd0;
            neg_q <= 1'b0; neg_r <= 1'b0; rem_sel <= 1'b0;
        end else if (!busy) begin
            if (start) begin
                busy    <= 1'b1;
                cnt     <= 5'd16;
                A_reg   <= 32'd0;
                Q_reg   <= a_neg ? (~dividend + 32'd1) : dividend;
                D_reg   <= b_abs;
                D3_reg  <= {1'b0, b_abs, 1'b0} + {2'b0, b_abs};
                neg_q   <= (a_neg ^ b_neg) && (divisor != 32'd0);
                neg_r   <= a_neg;
                rem_sel <= want_rem;
            end
        end else if (cnt != 5'd0) begin
            // biggest multiple of the divisor that fits (a negative difference = does not fit)
            if (!p_d3[34]) begin
                A_reg <= p_d3[31:0];
                Q_reg <= {Q_reg[29:0], 2'd3};
            end else if (!p_d2[34]) begin
                A_reg <= p_d2[31:0];
                Q_reg <= {Q_reg[29:0], 2'd2};
            end else if (!p_d1[34]) begin
                A_reg <= p_d1[31:0];
                Q_reg <= {Q_reg[29:0], 2'd1};
            end else begin
                A_reg <= p[31:0];
                Q_reg <= {Q_reg[29:0], 2'd0};
            end
            cnt <= cnt - 5'd1;
        end else if (ack) begin
            busy <= 1'b0;
        end
    end

    assign running = busy;
    assign done    = busy && (cnt == 5'd0);
    assign result  = rem_sel ? (neg_r ? (~A_reg + 32'd1) : A_reg)
                             : (neg_q ? (~Q_reg + 32'd1) : Q_reg);
endmodule
