`timescale 1ns/1ps
// ============================================================================
// RISCV_CPU3.v - core H's 3-stage pipelined RV32IM core with one interrupt (Step 28)
//
// Built from our Lab 5B 3-stage design (pipeline.v + IF_ID.v + execute.v + wb.v):
//
//     FD (c3_fd.v)            EX (c3_ex.v)                  WB (c3_wb.v)
//     fetch + decode   ->     registers, ALU, branch,  ->   memory / MMIO access,
//     the interrupt is        mul / div (core3_md.v),       load formatting,
//     taken here              CSR / mret (core3_csr.v)      register write
//
// Same ports as the 5-stage RISCV_CPU.v (so hft_soc.v and tb_core.v can use either),
// plus irq (lane H's interrupt line). The rules the 5-stage core keeps are kept:
//   - no caches, no branch prediction: every instruction's timing is fixed
//   - the I-BRAM gets the NEXT PC one edge early (imem_raddr), so imem_rdata is the
//     instruction at the current PC; the D-BRAM gets the load address from EX and
//     answers in WB (while frozen it keeps the WB address)
//   - one freeze holds everything: MMIO read stall, a divide in EX, ext_freeze
//   - stores and MMIO writes never happen while frozen
// The timing model (docs/PHASE3_SPEC.md, model/rv32im_iss.py with core3 = True):
//   cycles = instructions + 1 x (taken branches + JAL + JALR + mret + interrupts taken)
//            + 1 x MMIO loads + 33 x divides + 2 (from reset to the SYS_EXIT store in WB)
// A taken branch costs 1 cycle here (2 in the 5-stage core): only the FD instruction
// is on the wrong path.
// ============================================================================
module RISCV_CPU3 #(
    parameter DIV_KIND = 0
) (
    input  wire        clk,
    input  wire        rst_n,
    // ----- Instruction BRAM (synchronous read, 1 cycle) -----
    output wire [31:0] imem_raddr,
    input  wire [31:0] imem_rdata,
    // ----- Data BRAM (synchronous read; write in WB) -----
    output wire [31:0] dmem_raddr,
    output wire [31:0] dmem_addr,
    output wire [31:0] dmem_wdata,
    output wire [3:0]  dmem_wstrb,
    output wire        dmem_we,
    output wire        dmem_re,
    input  wire [31:0] dmem_rdata,
    // ----- MMIO bus (same meaning as RISCV_CPU.v) -----
    output wire        mmio_en,
    output wire        mmio_wen,
    output wire        mmio_ren,
    output wire [31:0] mmio_addr,
    output wire [31:0] mmio_wdata,
    input  wire [31:0] mmio_rd_data,
    output wire        mmio_rd_strobe,
    output wire        mmio_req,
    input  wire        ext_freeze,
    output wire        freeze,
    // ----- the interrupt (Step 28) -----
    input  wire        irq
);
    // ---------------- freeze ----------------
    wire mmio_stall, div_stall;
    wire other_freeze = mmio_stall || ext_freeze;
    assign freeze = other_freeze || div_stall;

    // ---------------- PC ----------------
    reg  [31:0] pc;                                  // address of the instruction in FD
    wire        redirect, take_irq;
    wire [31:0] target, trap_target;
    wire [31:0] next_pc = freeze   ? pc          :
                          redirect ? target      :   // taken branch / jump / mret (EX)
                          take_irq ? trap_target :   // the interrupt (FD)
                                     pc + 32'd4;
    always @(posedge clk) begin
        if (!rst_n) pc <= 32'h0;
        else        pc <= next_pc;
    end
    assign imem_raddr = rst_n ? next_pc : 32'h0;

    // ---------------- FD ----------------
    wire        ex_valid, ex_sub, ex_alu_r, ex_alu_i, ex_lui, ex_auipc, ex_jal, ex_jalr, ex_branch;
    wire        ex_load, ex_store, ex_mul, ex_div, ex_csr, ex_mret, ex_reg_w;
    wire [31:0] ex_pc, ex_imm;
    wire [4:0]  ex_rs1, ex_rs2, ex_rd;
    wire [2:0]  ex_funct3;

    c3_fd u_fd (
        .clk(clk), .rst_n(rst_n), .freeze(freeze), .flush(redirect), .trap(take_irq),
        .fd_pc(pc), .instr(imem_rdata),
        .ex_valid(ex_valid), .ex_pc(ex_pc), .ex_imm(ex_imm), .ex_rs1(ex_rs1), .ex_rs2(ex_rs2),
        .ex_rd(ex_rd), .ex_funct3(ex_funct3), .ex_sub(ex_sub), .ex_alu_r(ex_alu_r), .ex_alu_i(ex_alu_i),
        .ex_lui(ex_lui), .ex_auipc(ex_auipc), .ex_jal(ex_jal), .ex_jalr(ex_jalr), .ex_branch(ex_branch),
        .ex_load(ex_load), .ex_store(ex_store), .ex_mul(ex_mul), .ex_div(ex_div), .ex_csr(ex_csr),
        .ex_mret(ex_mret), .ex_reg_w(ex_reg_w));

    // ---------------- registers (read in EX, written in WB) ----------------
    wire        wb_valid, wb_reg_w, wb_load, wb_store;
    wire [4:0]  wb_rd;
    wire [2:0]  wb_funct3;
    wire [31:0] wb_result, wb_addr, wb_wdata, wb_data;
    wire [3:0]  wb_wstrb;
    wire [31:0] rs1_val, rs2_val;

    core3_rf Register_File (
        .clk(clk), .rst_n(rst_n), .wb_w(wb_reg_w), .we(wb_reg_w && !freeze),
        .rd(wb_rd), .wdata(wb_data), .rs1(ex_rs1), .rs2(ex_rs2), .rdata1(rs1_val), .rdata2(rs2_val));

    // ---------------- EX ----------------
    wire [31:0] md_result, csr_rdata, mret_target, ex_addr;

    core3_md #(.DIV_KIND(DIV_KIND)) u_md (
        .clk(clk), .rst_n(rst_n), .is_mul(ex_valid && ex_mul), .is_div(ex_valid && ex_div),
        .funct3(ex_funct3), .a(rs1_val), .b(rs2_val), .other_freeze(other_freeze),
        .div_stall(div_stall), .result(md_result));

    core3_csr u_csr (
        .clk(clk), .rst_n(rst_n), .freeze(freeze),
        .csr_en(ex_valid && ex_csr), .csr_addr(ex_imm[11:0]), .funct3(ex_funct3),
        .csr_src(ex_funct3[2] ? {27'b0, ex_rs1} : rs1_val), .csr_src_zero(ex_rs1 == 5'd0),
        .csr_rdata(csr_rdata),
        .mret(ex_valid && ex_mret), .mret_target(mret_target),
        .irq(irq), .fd_ok(!redirect && !(ex_valid && ex_csr)), .fd_pc(pc),
        .take_irq(take_irq), .trap_target(trap_target),
        .retired(wb_reg_w && !freeze));

    c3_ex u_ex (
        .clk(clk), .rst_n(rst_n), .freeze(freeze),
        .valid(ex_valid), .pc(ex_pc), .imm(ex_imm), .rd(ex_rd), .funct3(ex_funct3), .sub(ex_sub),
        .alu_r(ex_alu_r), .alu_i(ex_alu_i), .lui(ex_lui), .auipc(ex_auipc), .jal(ex_jal), .jalr(ex_jalr),
        .branch(ex_branch), .load(ex_load), .store(ex_store), .mul(ex_mul), .div(ex_div), .csr(ex_csr),
        .mret(ex_mret), .reg_w(ex_reg_w),
        .rs1_val(rs1_val), .rs2_val(rs2_val), .md_result(md_result), .csr_rdata(csr_rdata),
        .mret_target(mret_target),
        .redirect(redirect), .target(target), .addr(ex_addr),
        .wb_valid(wb_valid), .wb_reg_w(wb_reg_w), .wb_rd(wb_rd), .wb_result(wb_result),
        .wb_load(wb_load), .wb_store(wb_store), .wb_funct3(wb_funct3), .wb_addr(wb_addr),
        .wb_wdata(wb_wdata), .wb_wstrb(wb_wstrb));

    // the D-BRAM reads the load address while the load is in EX; frozen: keep WB's
    assign dmem_raddr = freeze ? wb_addr : ex_addr;

    // ---------------- WB ----------------
    c3_wb u_wb (
        .clk(clk), .rst_n(rst_n), .freeze(freeze), .ext_freeze(ext_freeze), .div_stall(div_stall),
        .wb_result(wb_result), .wb_load(wb_load), .wb_store(wb_store), .wb_funct3(wb_funct3),
        .wb_addr(wb_addr), .wb_wdata(wb_wdata), .wb_wstrb(wb_wstrb),
        .dmem_rdata(dmem_rdata), .dmem_addr(dmem_addr), .dmem_wdata(dmem_wdata), .dmem_wstrb(dmem_wstrb),
        .dmem_we(dmem_we), .dmem_re(dmem_re),
        .mmio_en(mmio_en), .mmio_wen(mmio_wen), .mmio_ren(mmio_ren), .mmio_addr(mmio_addr),
        .mmio_wdata(mmio_wdata), .mmio_rd_data(mmio_rd_data), .mmio_rd_strobe(mmio_rd_strobe),
        .mmio_req(mmio_req), .mmio_stall(mmio_stall), .wb_data(wb_data));
endmodule
