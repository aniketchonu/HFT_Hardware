`timescale 1ns/1ps
`include "SYSTEM_DEF.vh"

module PC(
    input clk,
    input rst_n,
    input [`PC_WIDTH-1:0] Next_PC,
    output reg [`PC_WIDTH-1:0] IF_PC
    );

    always @(posedge clk) begin
        if(!rst_n) IF_PC <= 0;
        else IF_PC <= Next_PC;
    end

endmodule

