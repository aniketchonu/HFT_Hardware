// ============================================================================
// dmem_bram.v - data memory, 16 KB, block RAM with one write port and one read port
//
// Read : synchronous. The core gives the load address one cycle early (load in
//        EX), so rdata is ready when the load is in MEM. 1 cycle, always.
// Write: byte strobes (sb / sh / sw), written at the clock edge.
//
// Same address read and written on the same edge (a store in MEM, the very next
// instruction loads the same word in EX): block RAM doesn't promise which value
// the read port sees in that case ("collision"). So this module remembers the
// write and patches the written bytes into rdata itself. The load always sees
// the newest data, on every FPGA and every simulator.
//
// Only the low bits of the address are used (the core only sends D-BRAM
// addresses here; MMIO goes elsewhere).
//
// Vivado infers 4 x RAMB36 with byte write enables, plus a small mux.
// Test: tb/mem/tb_dmem_bram.v
// ============================================================================
`timescale 1ns/1ps

module dmem_bram #(
    parameter WORDS     = 4096,                 // 16 KB
    parameter AW        = 12,
    parameter INIT_FILE = ""
) (
    input  wire        clk,
    // read port
    input  wire [31:0] raddr,
    output wire [31:0] rdata,
    // write port
    input  wire        we,
    input  wire [31:0] waddr,
    input  wire [31:0] wdata,
    input  wire [3:0]  wstrb
);
    reg [31:0] mem [0:WORDS-1];
    reg [31:0] ram_q;                       // what the block RAM itself returns

    integer i;
    initial begin
        for (i = 0; i < WORDS; i = i + 1) mem[i] = 32'h0;
        if (INIT_FILE != "") $readmemh(INIT_FILE, mem);
        ram_q = 32'h0;
    end

    wire [AW-1:0] ri = raddr[AW+1:2];
    wire [AW-1:0] wi = waddr[AW+1:2];

    // the block RAM
    always @(posedge clk) begin
        if (we) begin
            if (wstrb[0]) mem[wi][7:0]   <= wdata[7:0];
            if (wstrb[1]) mem[wi][15:8]  <= wdata[15:8];
            if (wstrb[2]) mem[wi][23:16] <= wdata[23:16];
            if (wstrb[3]) mem[wi][31:24] <= wdata[31:24];
        end
        ram_q <= mem[ri];
    end

    // collision patch: remember which bytes were written to the word being read
    reg  [3:0]  hit_strb = 4'b0;
    reg  [31:0] hit_data = 32'h0;
    always @(posedge clk) begin
        hit_strb <= (we && (wi == ri)) ? wstrb : 4'b0;
        hit_data <= wdata;
    end

    assign rdata = { hit_strb[3] ? hit_data[31:24] : ram_q[31:24],
                     hit_strb[2] ? hit_data[23:16] : ram_q[23:16],
                     hit_strb[1] ? hit_data[15:8]  : ram_q[15:8],
                     hit_strb[0] ? hit_data[7:0]   : ram_q[7:0] };
endmodule
