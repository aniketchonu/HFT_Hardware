`timescale 1ns/1ps
// ============================================================================
// CSR.v - control and status registers (HFT Step 3: trimmed)
//
// What is here:
//   0x300 mstatus, 0x305 mtvec, 0x341 mepc, 0x342 mcause : plain read/write
//         registers (no traps are taken yet, software can still use them)
//   0xC00 cycle   / 0xB00 mcycle   : clock cycles since reset (read only)
//   0xC02 instret / 0xB02 minstret : instructions that wrote a register (read only)
//   anything else reads 0, writes are ignored
//
// CSRRW / CSRRS / CSRRC and their immediate forms. Writes happen when the CSR
// instruction is in EX and the pipeline is not frozen (so each write happens once).
// The caller gives the value to write: rs1's register value, or the 5-bit zimm
// for the immediate forms.
//
// Removed in Step 3: cache-miss, branch-miss and accelerator counters (bloom,
// AES, fuzzy), FPU flags (fflags/frm/fcsr).
//
// For timing measurements the software uses the MMIO cycle counter (Step 6),
// not these, because MMIO lets the hardware stamp message-in and decision-out.
// ============================================================================
`include "SYSTEM_DEF.vh"

module CSR (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        CSR_en,                    // CSR instruction in EX
    input  wire [11:0] CSR_Addr,
    input  wire [`DATA_WIDTH-1:0] CSR_W_Data,     // rs1 value or zimm
    input  wire [2:0]  Funct3,                    // [1:0]: 01 RW, 10 RS, 11 RC
    output reg  [`DATA_WIDTH-1:0] CSR_R_Data,     // old value -> rd
    input  wire        freeze,
    input  wire        instr_retired              // pulse: an instruction wrote a register in WB
);
    reg [31:0] mstatus, mtvec, mepc, mcause;
    reg [31:0] cycle_cnt, instret_cnt;
    reg        instr_retired_q;                   // registered to keep the adder off the WB path

    always @(*) begin
        case (CSR_Addr)
            `CSR_MSTATUS : CSR_R_Data = mstatus;
            `CSR_MTVEC   : CSR_R_Data = mtvec;
            `CSR_MEPC    : CSR_R_Data = mepc;
            `CSR_MCAUSE  : CSR_R_Data = mcause;
            `CSR_CYCLE, `CSR_MCYCLE     : CSR_R_Data = cycle_cnt;
            `CSR_INSTRET, `CSR_MINSTRET : CSR_R_Data = instret_cnt;
            default      : CSR_R_Data = 32'h0;
        endcase
    end

    function [31:0] csr_apply;
        input [31:0] current;
        input [31:0] wdata;
        input [1:0]  op;
        begin
            case (op)
                2'b01:   csr_apply = wdata;              // CSRRW(I)
                2'b10:   csr_apply = current | wdata;    // CSRRS(I)
                2'b11:   csr_apply = current & ~wdata;   // CSRRC(I)
                default: csr_apply = current;
            endcase
        end
    endfunction

    wire do_write = CSR_en && !freeze;

    always @(posedge clk) begin
        if (!rst_n) begin
            mstatus <= 0; mtvec <= 0; mepc <= 0; mcause <= 0;
            cycle_cnt <= 0; instret_cnt <= 0; instr_retired_q <= 1'b0;
        end else begin
            cycle_cnt       <= cycle_cnt + 32'd1;
            instr_retired_q <= instr_retired;
            instret_cnt     <= instret_cnt + {31'b0, instr_retired_q};
            if (do_write) begin
                case (CSR_Addr)
                    `CSR_MSTATUS: mstatus <= csr_apply(mstatus, CSR_W_Data, Funct3[1:0]);
                    `CSR_MTVEC:   mtvec   <= csr_apply(mtvec,   CSR_W_Data, Funct3[1:0]);
                    `CSR_MEPC:    mepc    <= csr_apply(mepc,    CSR_W_Data, Funct3[1:0]);
                    `CSR_MCAUSE:  mcause  <= csr_apply(mcause,  CSR_W_Data, Funct3[1:0]);
                    default: ;
                endcase
            end
        end
    end
endmodule
