`timescale 1ns/1ps
// ============================================================================
// c3_fd.v - stage 1 of core H's 3-stage core: fetch + decode (Step 28)
//
// Started from our Lab 5B IF_ID.v: the same immediate generator and the same
// ID -> EX register (c3_id_ex_reg below), with the project's rules added:
//   - the instruction comes straight from the I-BRAM (RISCV_CPU3 gives the BRAM the
//     next PC one edge early, so imem_rdata is always the instruction at fd_pc)
//   - one freeze holds the register (MMIO read stall, divide, ext_freeze)
//   - flush: the instruction here is on the wrong path (EX took a branch, a jump or
//     mret) -> a bubble goes to EX instead
//   - trap: an interrupt is taken in front of this instruction (core3_csr.v decides)
//     -> a bubble goes to EX; the instruction runs later, after mret (mepc = fd_pc)
//   - decodes RV32IM + AUIPC, fence (a NOP here), CSR*, mret; ecall / ebreak and
//     anything unknown (e.g. the Phase 3 custom opcodes of cores L / M) become NOPs
// The lab's exception output (illegal instruction / misaligned fetch) is gone:
// core H has no exception traps, only the one interrupt (docs/PHASE3_SPEC.md).
// ============================================================================
module c3_fd (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        freeze,
    input  wire        flush,           // EX redirects: this instruction is not executed
    input  wire        trap,            // interrupt taken in front of this instruction
    input  wire [31:0] fd_pc,           // address of the instruction in this stage
    input  wire [31:0] instr,           // the instruction itself (I-BRAM output)

    // ID -> EX register outputs
    output wire        ex_valid,
    output wire [31:0] ex_pc,
    output wire [31:0] ex_imm,
    output wire [4:0]  ex_rs1,
    output wire [4:0]  ex_rs2,
    output wire [4:0]  ex_rd,
    output wire [2:0]  ex_funct3,
    output wire        ex_sub,          // inst[30]: SUB / SRA
    output wire        ex_alu_r,        // R-type RV32I
    output wire        ex_alu_i,        // I-type arithmetic
    output wire        ex_lui,
    output wire        ex_auipc,
    output wire        ex_jal,
    output wire        ex_jalr,
    output wire        ex_branch,
    output wire        ex_load,
    output wire        ex_store,
    output wire        ex_mul,          // MUL / MULH / MULHSU / MULHU
    output wire        ex_div,          // DIV / DIVU / REM / REMU
    output wire        ex_csr,          // CSRRW/S/C (+I)
    output wire        ex_mret,
    output wire        ex_reg_w         // writes rd
);
`include "c3_opcode.vh"

    wire [6:0] op = instr[`C3_OPCODE];
    wire [2:0] f3 = instr[`C3_FUNC3];
    wire [6:0] f7 = instr[`C3_FUNC7];

    // ---------------- immediate generation (as in the lab) ----------------
    reg [31:0] immediate;
    always @(*) begin
        case (op)
            OP_JALR, OP_LOAD:
                immediate = {{20{instr[31]}}, instr[31:20]};
            OP_BRANCH:
                immediate = {{19{instr[31]}}, instr[31], instr[7], instr[30:25], instr[11:8], 1'b0};
            OP_STORE:
                immediate = {{20{instr[31]}}, instr[31:25], instr[11:7]};
            OP_ARITHI:
                immediate = (f3 == F3_SLL || f3 == F3_SR) ? {27'b0, instr[24:20]}
                                                          : {{20{instr[31]}}, instr[31:20]};
            OP_LUI, OP_AUIPC:
                immediate = {instr[31:12], 12'b0};
            OP_JAL:
                immediate = {{12{instr[31]}}, instr[19:12], instr[20], instr[30:21], 1'b0};
            OP_SYSTEM:
                immediate = {20'b0, instr[`C3_CSR]};          // the CSR number
            default:
                immediate = 32'h0;
        endcase
    end

    // ---------------- control ----------------
    wire is_arithr = (op == OP_ARITHR) && (f7 == 7'b0000000 || f7 == 7'b0100000);
    wire is_muldiv = (op == OP_ARITHR) && (f7 == F7_MULDIV);
    wire is_csr    = (op == OP_SYSTEM) && (f3 != F3_PRIV) && (f3 != 3'b100);
    wire is_mret   = (instr == C3_MRET);
    wire d_alu_r   = is_arithr;
    wire d_alu_i   = (op == OP_ARITHI);
    wire d_lui     = (op == OP_LUI);
    wire d_auipc   = (op == OP_AUIPC);
    wire d_jal     = (op == OP_JAL);
    wire d_jalr    = (op == OP_JALR) && (f3 == 3'b000);
    wire d_branch  = (op == OP_BRANCH);
    wire d_load    = (op == OP_LOAD);
    wire d_store   = (op == OP_STORE);
    wire d_mul     = is_muldiv && !f3[2];
    wire d_div     = is_muldiv &&  f3[2];
    wire d_reg_w   = d_alu_r || d_alu_i || d_lui || d_auipc || d_jal || d_jalr || d_load
                  || is_muldiv || is_csr;
    wire bubble    = flush || trap;

    // ---------------- ID -> EX register ----------------
    c3_id_ex_reg u_id_ex (
        .clk(clk), .rst_n(rst_n), .hold(freeze), .bubble(bubble),
        .valid_i(1'b1), .pc_i(fd_pc), .imm_i(immediate),
        .rs1_i(instr[`C3_RS1]), .rs2_i(instr[`C3_RS2]), .rd_i(instr[`C3_RD]),
        .funct3_i(f3), .sub_i(instr[`C3_SUBTYPE]),
        .alu_r_i(d_alu_r), .alu_i_i(d_alu_i), .lui_i(d_lui), .auipc_i(d_auipc),
        .jal_i(d_jal), .jalr_i(d_jalr), .branch_i(d_branch), .load_i(d_load), .store_i(d_store),
        .mul_i(d_mul), .div_i(d_div), .csr_i(is_csr), .mret_i(is_mret), .reg_w_i(d_reg_w),
        .valid_o(ex_valid), .pc_o(ex_pc), .imm_o(ex_imm),
        .rs1_o(ex_rs1), .rs2_o(ex_rs2), .rd_o(ex_rd), .funct3_o(ex_funct3), .sub_o(ex_sub),
        .alu_r_o(ex_alu_r), .alu_i_o(ex_alu_i), .lui_o(ex_lui), .auipc_o(ex_auipc),
        .jal_o(ex_jal), .jalr_o(ex_jalr), .branch_o(ex_branch), .load_o(ex_load), .store_o(ex_store),
        .mul_o(ex_mul), .div_o(ex_div), .csr_o(ex_csr), .mret_o(ex_mret), .reg_w_o(ex_reg_w)
    );
endmodule


// ============================================================================
// c3_id_ex_reg - the ID -> EX register (the lab's id_ex_reg, with the project's
// synchronous active-low reset, hold for the freeze, and a bubble input)
// ============================================================================
module c3_id_ex_reg (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        hold,            // freeze: keep everything
    input  wire        bubble,          // load a NOP instead of the decoded instruction
    input  wire        valid_i,
    input  wire [31:0] pc_i,
    input  wire [31:0] imm_i,
    input  wire [4:0]  rs1_i, rs2_i, rd_i,
    input  wire [2:0]  funct3_i,
    input  wire        sub_i, alu_r_i, alu_i_i, lui_i, auipc_i, jal_i, jalr_i, branch_i,
    input  wire        load_i, store_i, mul_i, div_i, csr_i, mret_i, reg_w_i,
    output reg         valid_o,
    output reg  [31:0] pc_o,
    output reg  [31:0] imm_o,
    output reg  [4:0]  rs1_o, rs2_o, rd_o,
    output reg  [2:0]  funct3_o,
    output reg         sub_o, alu_r_o, alu_i_o, lui_o, auipc_o, jal_o, jalr_o, branch_o,
    output reg         load_o, store_o, mul_o, div_o, csr_o, mret_o, reg_w_o
);
    always @(posedge clk) begin
        if (!rst_n || (!hold && bubble)) begin
            valid_o <= 1'b0; pc_o <= 32'h0; imm_o <= 32'h0;
            rs1_o <= 5'd0; rs2_o <= 5'd0; rd_o <= 5'd0; funct3_o <= 3'd0; sub_o <= 1'b0;
            alu_r_o <= 1'b0; alu_i_o <= 1'b0; lui_o <= 1'b0; auipc_o <= 1'b0;
            jal_o <= 1'b0; jalr_o <= 1'b0; branch_o <= 1'b0; load_o <= 1'b0; store_o <= 1'b0;
            mul_o <= 1'b0; div_o <= 1'b0; csr_o <= 1'b0; mret_o <= 1'b0; reg_w_o <= 1'b0;
        end else if (!hold) begin
            valid_o <= valid_i; pc_o <= pc_i; imm_o <= imm_i;
            rs1_o <= rs1_i; rs2_o <= rs2_i; rd_o <= rd_i; funct3_o <= funct3_i; sub_o <= sub_i;
            alu_r_o <= alu_r_i; alu_i_o <= alu_i_i; lui_o <= lui_i; auipc_o <= auipc_i;
            jal_o <= jal_i; jalr_o <= jalr_i; branch_o <= branch_i; load_o <= load_i; store_o <= store_i;
            mul_o <= mul_i; div_o <= div_i; csr_o <= csr_i; mret_o <= mret_i; reg_w_o <= reg_w_i;
        end
    end
endmodule
