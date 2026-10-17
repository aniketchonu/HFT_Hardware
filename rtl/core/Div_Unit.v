`timescale 1ns/1ps
// ============================================================================
// Div_Unit.v - 32-bit divider for DIV / DIVU / REM / REMU (HFT Step 5)
//
// Restoring division, one quotient bit per clock. EVERY divide takes exactly the
// same time, whatever the operands (divide by zero and INT_MIN / -1 included),
// because they all go through the same 32 steps:
//
//   cycle 0        start = 1: operands loaded (absolute values for signed ops)
//   cycles 1..32   one quotient bit per cycle
//   cycle 33       done = 1, result valid; it stays valid until ack = 1
//
// So a divide sits in EX for 34 cycles: 1 like any instruction + 33 extra.
// The core freezes the whole pipeline during the 33 extra cycles.
//
// Spec corner cases (RISC-V M extension) come out of the same datapath:
//   x / 0      -> quotient all ones (-1), remainder x   (the quotient sign fix
//                 is switched off when the divisor is 0)
//   INT_MIN/-1 -> quotient INT_MIN, remainder 0          (|INT_MIN| = 0x80000000
//                 unsigned, / 1, positive sign)
//
// op = funct3[1:0]:  00 DIV   01 DIVU   10 REM   11 REMU
// Test: tb/core/tb_div_unit.v
// ============================================================================
`include "SYSTEM_DEF.vh"

module div_unit (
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
    reg [5:0]  cnt;          // steps left
    reg [31:0] A_reg;        // partial remainder
    reg [31:0] Q_reg;        // dividend shifting out, quotient shifting in
    reg [31:0] D_reg;        // |divisor|
    reg        neg_q, neg_r; // sign fixes for the signed ops
    reg        rem_sel;

    wire [32:0] p_shifted = {A_reg, Q_reg[31]};
    wire [32:0] p_sub     = p_shifted - {1'b0, D_reg};
    wire        p_can_sub = !p_sub[32];

    wire a_neg = !is_unsigned && dividend[31];
    wire b_neg = !is_unsigned && divisor[31];

    always @(posedge clk) begin
        if (!rst_n) begin
            busy <= 1'b0; cnt <= 6'd0;
            A_reg <= 32'd0; Q_reg <= 32'd0; D_reg <= 32'd0;
            neg_q <= 1'b0; neg_r <= 1'b0; rem_sel <= 1'b0;
        end else if (!busy) begin
            if (start) begin
                busy    <= 1'b1;
                cnt     <= 6'd32;
                A_reg   <= 32'd0;
                Q_reg   <= a_neg ? (~dividend + 32'd1) : dividend;
                D_reg   <= b_neg ? (~divisor  + 32'd1) : divisor;
                neg_q   <= (a_neg ^ b_neg) && (divisor != 32'd0);
                neg_r   <= a_neg;
                rem_sel <= want_rem;
            end
        end else if (cnt != 6'd0) begin
            if (p_can_sub) begin
                A_reg <= p_sub[31:0];
                Q_reg <= {Q_reg[30:0], 1'b1};
            end else begin
                A_reg <= p_shifted[31:0];
                Q_reg <= {Q_reg[30:0], 1'b0};
            end
            cnt <= cnt - 6'd1;
        end else if (ack) begin
            busy <= 1'b0;
        end
    end

    assign running = busy;
    assign done    = busy && (cnt == 6'd0);
    assign result  = rem_sel ? (neg_r ? (~A_reg + 32'd1) : A_reg)
                             : (neg_q ? (~Q_reg + 32'd1) : Q_reg);
endmodule
