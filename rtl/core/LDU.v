`timescale 1ns/1ps
`include "SYSTEM_DEF.vh"

// ============================================================================
// LDU.v - Load Data Unit
// Uses Mem_Addr[1:0] to select the correct byte/halfword within a 32-bit word.
// This is required because D_BRAM returns a full 32-bit word for any byte
// address, and the CPU must extract the correct sub-word portion.
// ============================================================================
module LDU(
    input  [2:0]                  MEM_Funct3,
    input  [`DATA_WIDTH - 1:0]    Mem_R_Data,
    input  [1:0]                  Mem_Addr,    // addr[1:0] for byte-lane select
    output reg [`DATA_WIDTH - 1:0] LDU_Result
);
    // Byte and halfword selection muxes
    wire [7:0]  byte_out;
    wire [15:0] half_out;

    // Select the correct byte from the 32-bit word
    assign byte_out = Mem_Addr[1] ? (Mem_Addr[0] ? Mem_R_Data[31:24] : Mem_R_Data[23:16])
                                  : (Mem_Addr[0] ? Mem_R_Data[15: 8] : Mem_R_Data[ 7: 0]);

    // Select the correct halfword from the 32-bit word (must be halfword-aligned)
    assign half_out = Mem_Addr[1] ? Mem_R_Data[31:16] : Mem_R_Data[15:0];

    always @(*) begin
        case(MEM_Funct3)
            3'b000 : LDU_Result = {{24{byte_out[7]}}, byte_out};  // lb  (signed)
            3'b001 : LDU_Result = {{16{half_out[15]}}, half_out}; // lh  (signed)
            3'b010 : LDU_Result = Mem_R_Data;                     // lw
            3'b100 : LDU_Result = {24'b0, byte_out};              // lbu (unsigned)
            3'b101 : LDU_Result = {16'b0, half_out};              // lhu (unsigned)
            default: LDU_Result = Mem_R_Data;
        endcase
    end
endmodule

