`timescale 1ns/1ps
`include "SYSTEM_DEF.vh"

module ALU(
    input [31:0] Src1,
    input [31:0] Src2,
    input [4:0] ALU_Ctrl_op,
    output reg [31:0] ALU_Result
);
    // (HFT 6b: Zero_Flag removed; branches use their own comparator in BPU.v, see docs/TIMING_LOG.md T1)
    wire signed [31:0] Src1_Signed,Src2_Signed;
    reg signed [63:0] Mul_Result;
    assign Src1_Signed = Src1;
    assign Src2_Signed = Src2;

    always @(*) begin
        // FIX (HFT Step 3): Mul_Result was only assigned in the MUL cases, so
        // synthesis would build a latch for it. Give it a value on every path.
        Mul_Result = 64'h0;
        case(ALU_Ctrl_op)
            `ALU_CTRL_ADD   : ALU_Result = Src1 + Src2;
            `ALU_CTRL_SUB   : ALU_Result = Src1 - Src2;
            `ALU_CTRL_SLT   : ALU_Result = (Src1_Signed < Src2_Signed);
            `ALU_CTRL_SLTU  : ALU_Result = (Src1 < Src2);
            `ALU_CTRL_GE    : ALU_Result = (Src1_Signed >= Src2_Signed);
            `ALU_CTRL_GEU   : ALU_Result = (Src1 >= Src2);
            `ALU_CTRL_AND   : ALU_Result = Src1 & Src2;
            `ALU_CTRL_OR    : ALU_Result = Src1 | Src2;
            `ALU_CTRL_XOR   : ALU_Result = Src1 ^ Src2;
            `ALU_CTRL_SLL   : ALU_Result = Src1 << Src2[4:0];
            `ALU_CTRL_SRL   : ALU_Result = Src1 >> Src2[4:0];
            `ALU_CTRL_SRA   : ALU_Result = Src1_Signed >>> Src2[4:0];
            `ALU_CTRL_MUL   : begin
                Mul_Result = Src1_Signed * Src2_Signed;
                ALU_Result = Mul_Result[31:0];
            end
            `ALU_CTRL_DIV   : ALU_Result = 32'h0; // divides: result comes from div_unit (Div_Unit.v), not the ALU
            `ALU_CTRL_REM   : ALU_Result = 32'h0; // Removed combinatorial divider to meet timing
            `ALU_CTRL_MULH  : begin
                Mul_Result = Src1_Signed * Src2_Signed;
                ALU_Result = Mul_Result[63:32];                
            end
            `ALU_CTRL_MULHSU: begin
                // MULHSU: signed * unsigned. Note: unsigned * signed requires
                // prepending a 0-bit and using $signed() for correct sign extension.
                Mul_Result = Src1_Signed * $signed({1'b0, Src2});
                ALU_Result = Mul_Result[63:32];
            end
            `ALU_CTRL_MULHU : begin
                Mul_Result = Src1 * Src2;
                ALU_Result = Mul_Result[63:32];                  
            end
            `ALU_CTRL_DIVU  : ALU_Result = 32'h0; // Disabled combinatorial divider to meet timing
            `ALU_CTRL_REMU  : ALU_Result = 32'h0; // Disabled combinatorial divider to meet timing
            default: begin
                ALU_Result = 32'h0;
                Mul_Result = 64'h0;
            end
        endcase
    end
endmodule

