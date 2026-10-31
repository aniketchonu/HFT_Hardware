`timescale 1ns/1ps
// ============================================================================
// c3_wb.v - stage 3 of core H's 3-stage core: memory + write back (Step 28)
//
// Started from our Lab 5B wb.v: the same load formatting (byte / halfword select,
// sign or zero extension). In the lab, WB also moved the fetch PC and made the
// 2-cycle branch stall; here the PC lives in RISCV_CPU3.v and a branch costs one
// bubble (c3_ex.v), so that part is gone. What WB does now:
//   - stores: the D-BRAM write (or MMIO write) happens here, in the edge the
//     store leaves WB; never while frozen, so every store happens exactly once
//   - loads: the D-BRAM gives the word asked for in EX; it is formatted and written
//     to rd (and forwarded to EX the same cycle, core3_rf.v)
//   - MMIO (address 0xFxxx_xxxx): the same rules as the 5-stage core's MEM stage
//     (RISCV_CPU.v), so the devices, the shared RAM's arbiter and market_regs.v
//     see the same bus: an MMIO load freezes the pipeline for exactly one cycle,
//     once, to register the device's data; mmio_rd_strobe marks that cycle;
//     mmio_req says "this access wants to happen now"
// ============================================================================
module c3_wb (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        freeze,          // the whole pipeline is frozen this cycle
    input  wire        ext_freeze,      // ... because of the outside (e.g. the arbiter said wait)
    input  wire        div_stall,       // ... because a divide works in EX

    // from the EX -> WB register (c3_ex.v)
    input  wire [31:0] wb_result,
    input  wire        wb_load,
    input  wire        wb_store,
    input  wire [2:0]  wb_funct3,
    input  wire [31:0] wb_addr,
    input  wire [31:0] wb_wdata,
    input  wire [3:0]  wb_wstrb,

    // D-BRAM
    input  wire [31:0] dmem_rdata,
    output wire [31:0] dmem_addr,
    output wire [31:0] dmem_wdata,
    output wire [3:0]  dmem_wstrb,
    output wire        dmem_we,
    output wire        dmem_re,

    // MMIO bus
    output wire        mmio_en,
    output wire        mmio_wen,
    output wire        mmio_ren,
    output wire [31:0] mmio_addr,
    output wire [31:0] mmio_wdata,
    input  wire [31:0] mmio_rd_data,
    output wire        mmio_rd_strobe,
    output wire        mmio_req,
    output wire        mmio_stall,      // the one MMIO read cycle: freeze the pipeline

    // to the register file
    output wire [31:0] wb_data
);
`include "c3_opcode.vh"

    // ---------------- D-BRAM ----------------
    assign mmio_en    = (wb_addr[31:28] == 4'hF) && (wb_load || wb_store);
    assign dmem_addr  = wb_addr;
    assign dmem_wdata = wb_wdata;
    assign dmem_wstrb = wb_wstrb;
    assign dmem_we    = wb_store && !mmio_en && !freeze;
    assign dmem_re    = wb_load && !mmio_en;

    // ---------------- MMIO (same as RISCV_CPU.v's MEM stage) ----------------
    assign mmio_wen   = wb_store && mmio_en && !freeze;
    assign mmio_ren   = wb_load && mmio_en;
    assign mmio_addr  = wb_addr;
    assign mmio_wdata = wb_wdata;

    reg [31:0] mmio_rd_data_r;
    reg        mmio_got;
    always @(posedge clk) begin
        if (!rst_n) begin
            mmio_rd_data_r <= 32'h0;
            mmio_got       <= 1'b0;
        end else if (!freeze) begin
            mmio_got       <= 1'b0;                 // pipeline moves: the next instruction in WB
        end else if (mmio_ren && !mmio_got && !ext_freeze) begin
            mmio_rd_data_r <= mmio_rd_data;         // the one stall cycle: capture
            mmio_got       <= 1'b1;
        end
    end

    assign mmio_stall     = mmio_ren && !mmio_got;
    assign mmio_rd_strobe = mmio_stall && !ext_freeze;
    assign mmio_req       = mmio_en && (wb_load ? !mmio_got : !div_stall);

    // ---------------- load formatting (lab) ----------------
    wire [31:0] mem_word = (mmio_en && mmio_got) ? mmio_rd_data_r : dmem_rdata;
    wire [1:0]  a        = wb_addr[1:0];
    reg  [31:0] load_data;
    always @(*) begin
        case (wb_funct3)
            F3_LB: case (a)
                2'b00:   load_data = {{24{mem_word[7]}},  mem_word[7:0]};
                2'b01:   load_data = {{24{mem_word[15]}}, mem_word[15:8]};
                2'b10:   load_data = {{24{mem_word[23]}}, mem_word[23:16]};
                default: load_data = {{24{mem_word[31]}}, mem_word[31:24]};
            endcase
            F3_LH:  load_data = a[1] ? {{16{mem_word[31]}}, mem_word[31:16]}
                                     : {{16{mem_word[15]}}, mem_word[15:0]};
            F3_LBU: case (a)
                2'b00:   load_data = {24'h0, mem_word[7:0]};
                2'b01:   load_data = {24'h0, mem_word[15:8]};
                2'b10:   load_data = {24'h0, mem_word[23:16]};
                default: load_data = {24'h0, mem_word[31:24]};
            endcase
            F3_LHU: load_data = a[1] ? {16'h0, mem_word[31:16]} : {16'h0, mem_word[15:0]};
            default: load_data = mem_word;                      // F3_LW
        endcase
    end

    assign wb_data = wb_load ? load_data : wb_result;
endmodule
