`timescale 1ns/1ps
// ============================================================================
// core3_rf.v - register file of core H's 3-stage core (Step 28)
//
// 32 x 32 bits, x0 always reads 0. Two read ports without a clock, one write
// port on the clock edge. In our Lab 5B design the register file and its
// forwarding sat inside pipeline.v; here they are one module:
//   EX reads rs1 / rs2 in the same cycle the instruction ahead of it is in WB.
//   That instruction writes rd only at the end of the cycle (later, if the pipeline
//   is frozen), so if it writes the register EX reads, the read port gives the
//   value being written (the WB data) instead of the old one. So no instruction
//   ever waits for a result.
// The array is called GPR, like in the 5-stage core's RF.v: tb_core.v checks the
// registers through dut.Register_File.GPR[i] for both cores.
// ============================================================================
module core3_rf (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        wb_w,            // the instruction in WB writes rd (also while frozen)
    input  wire        we,              // ... and does so on this edge (wb_w and not frozen)
    input  wire [4:0]  rd,
    input  wire [31:0] wdata,
    input  wire [4:0]  rs1,
    input  wire [4:0]  rs2,
    output wire [31:0] rdata1,
    output wire [31:0] rdata2
);
    reg [31:0] GPR [0:31];
    integer i;

    always @(posedge clk) begin
        if (!rst_n) begin
            for (i = 0; i < 32; i = i + 1) GPR[i] <= 32'h0;
        end else if (we && rd != 5'd0) begin
            GPR[rd] <= wdata;
        end
    end

    // read with forwarding from WB (x0 is always 0). The forward uses wb_w, not we:
    // while the pipeline is frozen the write waits, but EX (e.g. a divide taking its
    // operands) must already see the value.
    assign rdata1 = (rs1 == 5'd0) ? 32'h0 : (wb_w && rd == rs1) ? wdata : GPR[rs1];
    assign rdata2 = (rs2 == 5'd0) ? 32'h0 : (wb_w && rd == rs2) ? wdata : GPR[rs2];
endmodule
