// ============================================================================
// imem_bram.v - instruction memory, 16 KB, one block-RAM read port
//
// The core gives the address of the NEXT instruction (imem_raddr = next PC).
// This memory registers it on the same clock edge as the PC register, so the
// output always holds the instruction at the current PC. No stalls, no misses:
// every fetch takes exactly 1 cycle, which is what makes the timing predictable.
//
// Contents come from a $readmemh file (made by scripts/build_sw.py). On the FPGA
// they're baked into the bitstream.
//
// Vivado infers this as 4 x RAMB36 (4096 x 32 bit).
// Test: tb/mem/tb_imem_bram.v
// ============================================================================
`timescale 1ns/1ps

module imem_bram #(
    parameter WORDS     = 4096,                 // 16 KB
    parameter AW        = 12,                   // log2(WORDS)
    parameter INIT_FILE = ""
) (
    input  wire        clk,
    input  wire [31:0] raddr,                   // byte address, low 2 bits ignored
    output reg  [31:0] rdata
);
    reg [31:0] mem [0:WORDS-1];

    integer i;
    initial begin
        for (i = 0; i < WORDS; i = i + 1) mem[i] = 32'h0000_0013;   // nop
        if (INIT_FILE != "") $readmemh(INIT_FILE, mem);
        rdata = 32'h0000_0013;
    end

    always @(posedge clk)
        rdata <= mem[raddr[AW+1:2]];
endmodule
