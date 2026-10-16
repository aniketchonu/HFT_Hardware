`timescale 1ns/1ps
// ============================================================================
// fregfile.v — 32×32-bit Floating-Point Register File (f0–f31)
// 3 async read ports (rs1, rs2, rs3 for FMADD), 1 sync write port
// f0 is NOT hardwired to zero (unlike integer x0)
// ============================================================================

module fregfile (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        we,           // write enable
    input  wire [4:0]  rd_addr,      // write destination
    input  wire [31:0] rd_data,      // write data
    input  wire [4:0]  rs1_addr,     // read port 1
    input  wire [4:0]  rs2_addr,     // read port 2
    input  wire [4:0]  rs3_addr,     // read port 3 (FMADD)
    output wire [31:0] rs1_data,
    output wire [31:0] rs2_data,
    output wire [31:0] rs3_data
);

    reg [31:0] freg [0:31];
    integer i;

    // Negedge write (consistent with integer RF for same-cycle forwarding)
    always @(negedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (i = 0; i < 32; i = i + 1)
                freg[i] <= 32'h0;
        end else begin
            if (we) freg[rd_addr] <= rd_data;
        end
    end

    // Async reads
    assign rs1_data = freg[rs1_addr];
    assign rs2_data = freg[rs2_addr];
    assign rs3_data = freg[rs3_addr];

endmodule
