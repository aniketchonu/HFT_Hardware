`timescale 1ns/1ps
`include "SYSTEM_DEF.vh"

// Branch unit: branch target and taken/not-taken.
// HFT 6b timing fix (docs/TIMING_LOG.md T1): the decision comes from its own comparator on
// the forwarded register values, not from the ALU result. The ALU result mux also carries
// the multiplier, and with the old Zero_Flag/ALU_Result[0] inputs the multiplier ended up in
// the path to the next PC and the instruction BRAM address.
module BPU (
    input  [`DATA_WIDTH-1:0] Src1_Data,     // rs1 after forwarding
    input  [`DATA_WIDTH-1:0] Src2_Data,     // rs2 after forwarding
    input  [2:0] Funct3,
    input  EX_Branch,
    input  [`PC_WIDTH-1:0] EX_PC,
    input  [`DATA_WIDTH-1:0] EX_Imm,
    output [`PC_WIDTH-1:0] PC_Plus_Imm,
    output Branch_Taken
);
    reg Taken;
    wire eq  = (Src1_Data == Src2_Data);
    wire lt  = ($signed(Src1_Data) < $signed(Src2_Data));
    wire ltu = (Src1_Data < Src2_Data);

    assign PC_Plus_Imm  = EX_PC + EX_Imm;
    assign Branch_Taken = Taken && EX_Branch;

    always @(*) begin
        case (Funct3)
            3'b000: Taken = eq;          // BEQ
            3'b001: Taken = !eq;         // BNE
            3'b100: Taken = lt;          // BLT
            3'b101: Taken = !lt;         // BGE
            3'b110: Taken = ltu;         // BLTU
            3'b111: Taken = !ltu;        // BGEU
            default: Taken = 1'b0;
        endcase
    end
endmodule
