`timescale 1ns/1ps
// ============================================================================
// c3_ex.v - stage 2 of core H's 3-stage core: execute (Step 28)
//
// Started from our Lab 5B execute.v: the same operand selection, the same
// signed / unsigned subtractions for the compares, the same ALU cases, the same
// next-PC rules and the same EX -> WB register (c3_ex_wb_reg below). Changed for
// the project:
//   - registers are read here (core3_rf.v, with forwarding from WB), so a result
//     is usable by the very next instruction, loads included: no stall ever
//   - a taken branch, a jump or mret is resolved here and turns the one instruction
//     in FD into a bubble (redirect): exactly 1 cycle, never more, never less
//     (the lab version held fetch for 2 cycles after every branch)
//   - M extension (core3_md.v), AUIPC, CSR instructions (core3_csr.v), mret
//   - the load / store address has its own adder (as in the 5-stage core, TIMING_LOG
//     T1): it goes straight to the D-BRAM, which answers in WB
//   - store data and byte strobes are lined up here (they were in the lab's wb.v)
//     and written to memory in WB
//   - one freeze holds the EX -> WB register (MMIO read stall, divide, ext_freeze)
// ============================================================================
module c3_ex (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        freeze,

    // from the ID -> EX register (c3_fd.v)
    input  wire        valid,
    input  wire [31:0] pc,
    input  wire [31:0] imm,
    input  wire [4:0]  rd,
    input  wire [2:0]  funct3,
    input  wire        sub,
    input  wire        alu_r, alu_i, lui, auipc, jal, jalr, branch, load, store,
    input  wire        mul, div, csr, mret, reg_w,
    // register values (core3_rf.v, forwarded) and the other units' answers
    input  wire [31:0] rs1_val,
    input  wire [31:0] rs2_val,
    input  wire [31:0] md_result,       // core3_md.v
    input  wire [31:0] csr_rdata,       // core3_csr.v (old value of the CSR)
    input  wire [31:0] mret_target,     // core3_csr.v (mepc)

    // EX -> FD / PC
    output wire        redirect,        // taken branch / jump / mret: next fetch is target
    output reg  [31:0] target,
    output wire [31:0] addr,            // load / store address (to the D-BRAM read port)

    // EX -> WB register
    output wire        wb_valid,
    output wire        wb_reg_w,
    output wire [4:0]  wb_rd,
    output wire [31:0] wb_result,
    output wire        wb_load,
    output wire        wb_store,
    output wire [2:0]  wb_funct3,
    output wire [31:0] wb_addr,
    output wire [31:0] wb_wdata,
    output wire [3:0]  wb_wstrb
);
`include "c3_opcode.vh"

    // ---------------- operand selection (lab) ----------------
    wire [31:0] alu_operand1 = rs1_val;
    wire [31:0] alu_operand2 = alu_i ? imm : rs2_val;

    // ---------------- subtractions for the compares (lab) ----------------
    wire [32:0] ex_result_subs = {alu_operand1[31], alu_operand1} - {alu_operand2[31], alu_operand2};
    wire [32:0] ex_result_subu = {1'b0, alu_operand1} - {1'b0, alu_operand2};

    // ---------------- addresses ----------------
    assign addr = rs1_val + imm;                     // load / store / JALR (own adder, T1)
    wire [31:0] pc_imm = pc + imm;                   // branch / JAL target, AUIPC

    // ---------------- branch condition (lab, compares on rs1 / rs2) ----------------
    reg take;
    always @(*) begin
        case (funct3)
            F3_BEQ:  take = (ex_result_subs == 33'd0);
            F3_BNE:  take = (ex_result_subs != 33'd0);
            F3_BLT:  take =  ex_result_subs[32];
            F3_BGE:  take = !ex_result_subs[32];
            F3_BLTU: take =  ex_result_subu[32];
            F3_BGEU: take = !ex_result_subu[32];
            default: take = 1'b0;
        endcase
    end

    // ---------------- next PC (lab rules; mret added) ----------------
    assign redirect = valid && (jal || jalr || mret || (branch && take));
    always @(*) begin
        if (mret)      target = mret_target;
        else if (jalr) target = {addr[31:1], 1'b0};
        else           target = pc_imm;              // JAL, taken branch
    end

    // ---------------- ALU result (lab cases) ----------------
    // The arithmetic shift has its own wire: inside "sub ? $signed(a) >>> n : a >> n"
    // the unsigned other branch makes the whole expression unsigned, and >>> then
    // shifts in zeros (found by tb_core directed/forwarding: srai gave 1, not -1).
    wire signed [31:0] sra_result = $signed(alu_operand1) >>> alu_operand2[4:0];
    reg [31:0] alu_result;
    always @(*) begin
        case (funct3)
            F3_ADD : alu_result = (alu_r && sub) ? alu_operand1 - alu_operand2
                                                 : alu_operand1 + alu_operand2;
            F3_SLL : alu_result = alu_operand1 << alu_operand2[4:0];
            F3_SLT : alu_result = {31'b0, ex_result_subs[32]};
            F3_SLTU: alu_result = {31'b0, ex_result_subu[32]};
            F3_XOR : alu_result = alu_operand1 ^ alu_operand2;
            F3_SR  : alu_result = sub ? sra_result : alu_operand1 >> alu_operand2[4:0];
            F3_OR  : alu_result = alu_operand1 | alu_operand2;
            default: alu_result = alu_operand1 & alu_operand2;      // F3_AND
        endcase
    end

    reg [31:0] ex_result;
    always @(*) begin
        if (jal || jalr)      ex_result = pc + 32'd4;
        else if (lui)         ex_result = imm;
        else if (auipc)       ex_result = pc_imm;
        else if (mul || div)  ex_result = md_result;
        else if (csr)         ex_result = csr_rdata;
        else                  ex_result = alu_result;
    end

    // ---------------- store data and byte strobes (lab wb.v, moved here) ----------------
    reg [31:0] st_data;
    reg [3:0]  st_strb;
    always @(*) begin
        case (funct3)
            F3_SB: begin
                st_data = {4{rs2_val[7:0]}};
                case (addr[1:0])
                    2'b00:   st_strb = 4'b0001;
                    2'b01:   st_strb = 4'b0010;
                    2'b10:   st_strb = 4'b0100;
                    default: st_strb = 4'b1000;
                endcase
            end
            F3_SH: begin
                st_data = {2{rs2_val[15:0]}};
                st_strb = addr[1] ? 4'b1100 : 4'b0011;
            end
            default: begin                                   // F3_SW
                st_data = rs2_val;
                st_strb = 4'b1111;
            end
        endcase
    end

    // ---------------- EX -> WB register ----------------
    c3_ex_wb_reg u_ex_wb (
        .clk(clk), .rst_n(rst_n), .hold(freeze),
        .valid_i(valid), .reg_w_i(valid && reg_w), .rd_i(rd), .result_i(ex_result),
        .load_i(valid && load), .store_i(valid && store), .funct3_i(funct3),
        .addr_i(addr), .wdata_i(st_data), .wstrb_i(st_strb),
        .valid_o(wb_valid), .reg_w_o(wb_reg_w), .rd_o(wb_rd), .result_o(wb_result),
        .load_o(wb_load), .store_o(wb_store), .funct3_o(wb_funct3),
        .addr_o(wb_addr), .wdata_o(wb_wdata), .wstrb_o(wb_wstrb)
    );
endmodule


// ============================================================================
// c3_ex_wb_reg - the EX -> WB register (the lab's ex_mem_wb_reg, with the project's
// synchronous active-low reset and hold for the freeze; the lab's branch_nxt
// bookkeeping is gone because a branch now costs exactly one bubble)
// ============================================================================
module c3_ex_wb_reg (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        hold,
    input  wire        valid_i,
    input  wire        reg_w_i,
    input  wire [4:0]  rd_i,
    input  wire [31:0] result_i,
    input  wire        load_i,
    input  wire        store_i,
    input  wire [2:0]  funct3_i,
    input  wire [31:0] addr_i,
    input  wire [31:0] wdata_i,
    input  wire [3:0]  wstrb_i,
    output reg         valid_o,
    output reg         reg_w_o,
    output reg  [4:0]  rd_o,
    output reg  [31:0] result_o,
    output reg         load_o,
    output reg         store_o,
    output reg  [2:0]  funct3_o,
    output reg  [31:0] addr_o,
    output reg  [31:0] wdata_o,
    output reg  [3:0]  wstrb_o
);
    always @(posedge clk) begin
        if (!rst_n) begin
            valid_o <= 1'b0; reg_w_o <= 1'b0; rd_o <= 5'd0; result_o <= 32'h0;
            load_o <= 1'b0; store_o <= 1'b0; funct3_o <= 3'd0;
            addr_o <= 32'h0; wdata_o <= 32'h0; wstrb_o <= 4'h0;
        end else if (!hold) begin
            valid_o <= valid_i; reg_w_o <= reg_w_i; rd_o <= rd_i; result_o <= result_i;
            load_o <= load_i; store_o <= store_i; funct3_o <= funct3_i;
            addr_o <= addr_i; wdata_o <= wdata_i; wstrb_o <= wstrb_i;
        end
    end
endmodule
