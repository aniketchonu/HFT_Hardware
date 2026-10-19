// ============================================================================
// shared_ram.v - 1 KB of RAM that the three cores share (HFT Step 14)
//
// Each core keeps its own I-BRAM and D-BRAM, so its normal loads and stores never
// wait for another core. This small RAM is the place to pass data between them.
// It sits on each core's MMIO bus at 0xF000_1000 - 0xF000_13FF (word accesses
// only: lw / sw), behind the 3-way arbiter (arbiter3.v):
//
//   core i asks when its MEM-stage MMIO access is in this range and wants to
//   happen now (mmio_req, from RISCV_CPU.v). If two or three ask in the same
//   cycle, one gets it (the one waiting longest, then H > L > M); the others get
//   freeze[i] = 1 for that cycle and ask again (a waiting load doesn't take its
//   data, a waiting store isn't written). Every waiting cycle costs that core
//   exactly one cycle; nobody waits more than 2 cycles in a row.
//
// Memory: WORDS x 32 bits in LUT RAM, read without a clock (each core has its own
// read address), written on the clock edge of the granted store. So a load sees
// every store granted on an earlier edge, and the order of the grants is the
// order of the accesses.
//
// rdata[32*i +: 32] is core i's read data (0 when core i's address is not in the
// RAM's range), to be ORed into that core's MMIO read data.
//
// Python reference: model/multi_iss.py.  Tests: tb/mem/tb_arbiter3.v,
// tb/top/tb_tri_core.v (three real cores)
// ============================================================================
`timescale 1ns/1ps
`include "mmio_map.vh"

module shared_ram #(
    parameter WORDS = 256,
    parameter AW    = 8                 // log2(WORDS)
) (
    input  wire        clk,
    input  wire        rst,             // active high (the arbiter; the RAM keeps its data)

    // the three cores' MMIO buses: [0] L, [1] M, [2] H
    input  wire [2:0]  en,              // mmio_en
    input  wire [2:0]  req,             // mmio_req
    input  wire [2:0]  wen,             // mmio_wen
    input  wire [95:0] addr,            // 32 bits per core
    input  wire [95:0] wdata,
    output wire [95:0] rdata,
    output wire [2:0]  hit,             // the address is in the shared RAM
    output wire [2:0]  freeze           // wait: another core has the RAM this cycle
);
    localparam [31:0] BASE = `ADDR_SHARED;

    reg [31:0] mem [0:WORDS-1];

    // which cores are in range, which of them ask now
    genvar g;
    generate
        for (g = 0; g < 3; g = g + 1) begin : dec
            assign hit[g] = en[g] && (addr[32*g + 31 : 32*g + AW + 2] == BASE[31:AW + 2]);
            assign rdata[32*g +: 32] = hit[g] ? mem[addr[32*g + 2 +: AW]] : 32'h0;
        end
    endgenerate

    wire [2:0] grant;
    arbiter3 u_arb (.clk(clk), .rst(rst), .req(req & hit), .grant(grant), .wait_o(freeze));

    // the granted core's store (a waiting core's mmio_wen is already 0)
    wire [2:0]  wr = grant & wen & hit;
    wire [31:0] w_addr = grant[2] ? addr[64 +: 32] : grant[1] ? addr[32 +: 32] : addr[0 +: 32];
    wire [31:0] w_data = grant[2] ? wdata[64 +: 32] : grant[1] ? wdata[32 +: 32] : wdata[0 +: 32];

    always @(posedge clk)
        if (|wr) mem[w_addr[AW + 1 : 2]] <= w_data;

    integer i;

    initial begin
        for (i = 0; i < WORDS; i = i + 1) mem[i] = 32'h0;
    end
endmodule
