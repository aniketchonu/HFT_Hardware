`timescale 1ns/1ps
`include "SYSTEM_DEF.vh"

module RF(
    input clk,
    input rst_n,
    input Reg_w,
    input [`ADDR_WIDTH - 1:0] Rs1_Addr,
    input [`ADDR_WIDTH - 1:0] Rs2_Addr,
    input [`ADDR_WIDTH - 1:0] Rd_Addr,
    input [`DATA_WIDTH - 1:0] Rd_Data,
    output [`DATA_WIDTH - 1:0] Rs1_Data,
    output [`DATA_WIDTH - 1:0] Rs2_Data
);

    reg [`DATA_WIDTH - 1:0] GPR[0:`GPR_SIZE - 1];
    integer i;

    // Standard Synchronous RISC-V Register File:
    // Write on positive edge. To allow same-cycle WB->ID data availability,
    // we use combinational internal forwarding (bypass).
    always @(posedge clk) begin
        if(!rst_n) begin
            for (i = 0; i < `GPR_SIZE; i = i + 1) GPR[i] <= 0;
        end else begin
            if(Reg_w && Rd_Addr != 0) GPR[Rd_Addr] <= Rd_Data;
        end
    end

    // Combinational read with WB-stage bypass
    assign Rs1_Data = (Rs1_Addr == 0) ? 32'b0 :
                      (Rs1_Addr == Rd_Addr && Reg_w) ? Rd_Data : GPR[Rs1_Addr];
    assign Rs2_Data = (Rs2_Addr == 0) ? 32'b0 :
                      (Rs2_Addr == Rd_Addr && Reg_w) ? Rd_Data : GPR[Rs2_Addr];

endmodule

