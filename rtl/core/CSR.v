`timescale 1ns/1ps
// ============================================================================
// CSR.v - Control and Status Registers (Phase 0 Extended)
// Adds: minstret, branch_miss, icache_miss, dcache_miss,
//       bloom_reject, aes_ops, bloom_inserts, fuzzy_ops
// ============================================================================
`include "SYSTEM_DEF.vh"

module CSR (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        CSR_en,
    input  wire [11:0] CSR_Addr,
    input  wire [`DATA_WIDTH-1:0] CSR_W_Data,
    input  wire [2:0]  Funct3,
    output reg  [`DATA_WIDTH-1:0] CSR_R_Data,
    // Performance counter increment inputs
    input  wire        instr_retired,    // pulse: instruction completed WB
    input  wire        branch_miss,      // pulse: branch mispredicted
    input  wire        icache_miss,      // pulse: I-cache miss
    input  wire        dcache_miss,      // pulse: D-cache miss
    input  wire        bloom_reject,     // pulse: Bloom filter reject (Phase 1+, tie 0)
    input  wire        aes_op,           // pulse: AES operation (Phase 1+, tie 0)
    input  wire        bloom_insert,     // pulse: Bloom insert (Phase 1+, tie 0)
    input  wire        fuzzy_op          // pulse: Fuzzy search op (Phase 1+, tie 0)
    // F-Extension CSR inputs (Phase 8)
    ,input  wire [4:0]  fpu_flags_in      // FPU exception flags to accumulate
    ,input  wire        fpu_flags_valid    // pulse when FP op completes
);

    // -------------------------------------------------------------------------
    // CSR register declarations
    // -------------------------------------------------------------------------
    reg [31:0] mstatus;
    reg [31:0] mtvec;
    reg [31:0] mepc;
    reg [31:0] mcause;
    reg [31:0] rdcycle;     // Cycle counter (auto-increment every clock)
    reg [31:0] minstret;    // Instructions retired counter
    reg [31:0] branch_miss_cnt;
    reg [31:0] icache_miss_cnt;
    reg [31:0] dcache_miss_cnt;
    reg [31:0] bloom_reject_cnt;
    reg [31:0] aes_ops_cnt;
    reg [31:0] bloom_inserts_cnt;
    reg [31:0] fuzzy_ops_cnt;
    // F-Extension CSR registers
    reg [4:0]  fflags_reg;    // FP exception flags (NV, DZ, OF, UF, NX)
    reg [2:0]  frm_reg;       // FP rounding mode

    // -------------------------------------------------------------------------
    // CSR Read (combinational)
    // -------------------------------------------------------------------------
    always @(*) begin
        case (CSR_Addr)
            `CSR_MSTATUS    : CSR_R_Data = mstatus;
            `CSR_MTVEC      : CSR_R_Data = mtvec;
            `CSR_MEPC       : CSR_R_Data = mepc;
            `CSR_MCAUSE     : CSR_R_Data = mcause;
            `CSR_RDCYCLE    : CSR_R_Data = rdcycle;
            `CSR_MINSTRET   : CSR_R_Data = minstret;
            `CSR_BRANCH_MISS: CSR_R_Data = branch_miss_cnt;
            `CSR_ICACHE_MISS: CSR_R_Data = icache_miss_cnt;
            `CSR_DCACHE_MISS: CSR_R_Data = dcache_miss_cnt;
            `CSR_BLOOM_REJ  : CSR_R_Data = bloom_reject_cnt;
            `CSR_AES_OPS    : CSR_R_Data = aes_ops_cnt;
            `CSR_BLOOM_INS  : CSR_R_Data = bloom_inserts_cnt;
            `CSR_FUZZY_OPS  : CSR_R_Data = fuzzy_ops_cnt;
            `CSR_FFLAGS     : CSR_R_Data = {27'h0, fflags_reg};
            `CSR_FRM        : CSR_R_Data = {29'h0, frm_reg};
            `CSR_FCSR       : CSR_R_Data = {24'h0, frm_reg, fflags_reg};
            default         : CSR_R_Data = 32'h0;
        endcase
    end

    // -------------------------------------------------------------------------
    // Helper: apply CSRRW/CSRRS/CSRRC operation
    // -------------------------------------------------------------------------
    function [31:0] csr_apply;
        input [31:0] current;
        input [31:0] wdata;
        input [1:0]  op;
        begin
            case (op)
                2'b01: csr_apply = wdata;             // CSRRW
                2'b10: csr_apply = current | wdata;   // CSRRS
                2'b11: csr_apply = current & ~wdata;  // CSRRC
                default: csr_apply = current;
            endcase
        end
    endfunction

    // -------------------------------------------------------------------------
    // Register Performance Counter Pulses to break timing paths
    // -------------------------------------------------------------------------
    reg instr_retired_q, branch_miss_q, icache_miss_q, dcache_miss_q;
    reg bloom_reject_q, aes_op_q, bloom_insert_q, fuzzy_op_q;

    always @(posedge clk) begin
        if (!rst_n) begin
            instr_retired_q <= 1'b0;
            branch_miss_q   <= 1'b0;
            icache_miss_q   <= 1'b0;
            dcache_miss_q   <= 1'b0;
            bloom_reject_q  <= 1'b0;
            aes_op_q        <= 1'b0;
            bloom_insert_q  <= 1'b0;
            fuzzy_op_q      <= 1'b0;
        end else begin
            instr_retired_q <= instr_retired;
            branch_miss_q   <= branch_miss;
            icache_miss_q   <= icache_miss;
            dcache_miss_q   <= dcache_miss;
            bloom_reject_q  <= bloom_reject;
            aes_op_q        <= aes_op;
            bloom_insert_q  <= bloom_insert;
            fuzzy_op_q      <= fuzzy_op;
        end
    end

    // -------------------------------------------------------------------------
    // CSR Write + auto-increment counters (sequential)
    // -------------------------------------------------------------------------
    always @(posedge clk) begin
        if (!rst_n) begin
            mstatus           <= 32'h0;
            mtvec             <= 32'h0;
            mepc              <= 32'h0;
            mcause            <= 32'h0;
            rdcycle           <= 32'h0;
            minstret          <= 32'h0;
            branch_miss_cnt   <= 32'h0;
            icache_miss_cnt   <= 32'h0;
            dcache_miss_cnt   <= 32'h0;
            bloom_reject_cnt  <= 32'h0;
            aes_ops_cnt       <= 32'h0;
            bloom_inserts_cnt <= 32'h0;
            fuzzy_ops_cnt     <= 32'h0;
            fflags_reg        <= 5'h0;
            frm_reg           <= 3'h0;
        end else begin
            // ---- Cycle counter: always increments ----
            rdcycle <= rdcycle + 1;

            // ---- Performance counters: increment on pulse (pipelined) ----
            minstret          <= minstret          + {{31{1'b0}}, instr_retired_q};
            branch_miss_cnt   <= branch_miss_cnt   + {{31{1'b0}}, branch_miss_q};
            icache_miss_cnt   <= icache_miss_cnt   + {{31{1'b0}}, icache_miss_q};
            dcache_miss_cnt   <= dcache_miss_cnt   + {{31{1'b0}}, dcache_miss_q};
            bloom_reject_cnt  <= bloom_reject_cnt  + {{31{1'b0}}, bloom_reject_q};
            aes_ops_cnt       <= aes_ops_cnt       + {{31{1'b0}}, aes_op_q};
            bloom_inserts_cnt <= bloom_inserts_cnt + {{31{1'b0}}, bloom_insert_q};
            fuzzy_ops_cnt     <= fuzzy_ops_cnt     + {{31{1'b0}}, fuzzy_op_q};

            // F-Extension: accumulate FPU exception flags
            if (fpu_flags_valid)
                fflags_reg <= fflags_reg | fpu_flags_in;

            // ---- CPU-driven CSR writes ----
            if (CSR_en) begin
                case (CSR_Addr)
                    `CSR_MSTATUS:
                        mstatus <= csr_apply(mstatus, CSR_W_Data, Funct3[1:0]);
                    `CSR_MTVEC:
                        mtvec   <= csr_apply(mtvec,   CSR_W_Data, Funct3[1:0]);
                    `CSR_MEPC:
                        mepc    <= csr_apply(mepc,    CSR_W_Data, Funct3[1:0]);
                    `CSR_MCAUSE:
                        mcause  <= csr_apply(mcause,  CSR_W_Data, Funct3[1:0]);
                    `CSR_FFLAGS:
                        fflags_reg <= csr_apply({27'h0, fflags_reg}, CSR_W_Data, Funct3[1:0]);
                    `CSR_FRM:
                        frm_reg <= csr_apply({29'h0, frm_reg}, CSR_W_Data, Funct3[1:0]);
                    `CSR_FCSR: begin
                        frm_reg    <= csr_apply({29'h0, frm_reg}, {29'h0, CSR_W_Data[7:5]}, Funct3[1:0]);
                        fflags_reg <= csr_apply({27'h0, fflags_reg}, {27'h0, CSR_W_Data[4:0]}, Funct3[1:0]);
                    end
                    default: ;
                endcase
            end
        end
    end

endmodule


