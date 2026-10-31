`timescale 1ns/1ps
// ============================================================================
// core3_csr.v - CSRs, the interrupt and mret for core H's 3-stage core (Step 28)
//
// The rules are in docs/PHASE3_SPEC.md (core H section). In short:
//
// CSRs (CSRRW / CSRRS / CSRRC and the immediate forms; the write happens when the
// CSR instruction is in EX and the pipeline is not frozen, so exactly once):
//   0x300 mstatus   plain 32-bit register; bit 3 = MIE (interrupts on),
//                   bit 7 = MPIE (MIE before the interrupt)
//   0x304 mie       plain 32-bit register; bit 11 = MEIE (the external interrupt on)
//   0x305 mtvec     plain; the handler is at mtvec with bits 1:0 cleared (direct mode)
//   0x340 mscratch  plain (free for the handler)
//   0x341 mepc      plain; mret goes to mepc with bits 1:0 cleared
//   0x342 mcause    plain; 0x8000_000B after an interrupt
//   0x344 mip       read only: bit 11 = MEIP, the interrupt line right now
//   0xC00 / 0xB00 cycle, 0xC02 / 0xB02 instret: counters, read only
//   anything else reads 0, writes are ignored
//
// The interrupt (one source: lane H's jump detector, through market_regs.v):
//   taken in front of the instruction in FD when, in a cycle that is not frozen,
//     irq = 1, mstatus.MIE = 1, mie.MEIE = 1,
//     and EX holds neither a CSR instruction (it may be changing these registers)
//     nor a taken branch / jump / mret (then the FD instruction is on the wrong path)
//   On that edge: mepc = the FD instruction's address, mcause = 0x8000_000B,
//     MPIE = MIE, MIE = 0; the FD instruction becomes a bubble and the next fetch
//     is mtvec. So entering the handler costs 1 cycle, like a taken branch.
// mret (in EX, not frozen): MIE = MPIE, MPIE = 1; the core jumps to mepc.
// ecall / ebreak stay NOPs (no exception traps on core H).
// ============================================================================
module core3_csr (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        freeze,
    // CSR instruction in EX
    input  wire        csr_en,          // EX holds a CSR instruction
    input  wire [11:0] csr_addr,
    input  wire [2:0]  funct3,          // [1:0]: 01 RW, 10 RS, 11 RC; [2]: immediate form
    input  wire [31:0] csr_src,         // rs1's value, or the 5-bit zimm for the immediate forms
    input  wire        csr_src_zero,    // the rs1 field is 0 (x0 / zimm 0): CSRRS / CSRRC don't write
    output reg  [31:0] csr_rdata,       // the old value -> rd
    // mret in EX
    input  wire        mret,            // EX holds mret (it redirects to mret_target)
    output wire [31:0] mret_target,
    // the interrupt
    input  wire        irq,             // lane H's interrupt line
    input  wire        fd_ok,           // FD holds an instruction that is really next
    input  wire [31:0] fd_pc,
    output wire        take_irq,        // take the interrupt in front of the FD instruction
    output wire [31:0] trap_target,     // mtvec, bits 1:0 cleared
    // counters
    input  wire        retired          // an instruction wrote a register in WB this cycle
);
`include "c3_opcode.vh"

    reg [31:0] mstatus, mie, mtvec, mscratch, mepc, mcause;
    reg [31:0] cycle_cnt, instret_cnt;

    wire mstatus_mie  = mstatus[3];
    wire mstatus_mpie = mstatus[7];

    always @(*) begin
        case (csr_addr)
            CSR_MSTATUS:              csr_rdata = mstatus;
            CSR_MIE:                  csr_rdata = mie;
            CSR_MTVEC:                csr_rdata = mtvec;
            CSR_MSCRATCH:             csr_rdata = mscratch;
            CSR_MEPC:                 csr_rdata = mepc;
            CSR_MCAUSE:               csr_rdata = mcause;
            CSR_MIP:                  csr_rdata = {20'b0, irq, 11'b0};
            CSR_CYCLE, CSR_MCYCLE:     csr_rdata = cycle_cnt;
            CSR_INSTRET, CSR_MINSTRET: csr_rdata = instret_cnt;
            default:                  csr_rdata = 32'h0;
        endcase
    end

    // the new value of a CSR instruction (RS / RC with rs1 = x0 / zimm = 0 don't write)
    function [31:0] csr_apply;
        input [31:0] current;
        input [31:0] src;
        input [1:0]  op;
        begin
            case (op)
                2'b01:   csr_apply = src;                // CSRRW(I)
                2'b10:   csr_apply = current | src;      // CSRRS(I)
                2'b11:   csr_apply = current & ~src;     // CSRRC(I)
                default: csr_apply = current;
            endcase
        end
    endfunction

    wire csr_write = csr_en && !freeze && !(funct3[1] && csr_src_zero);

    assign take_irq    = irq && mstatus_mie && mie[11] && fd_ok && !freeze;
    assign trap_target = {mtvec[31:2], 2'b00};
    assign mret_target = {mepc[31:2], 2'b00};

    always @(posedge clk) begin
        if (!rst_n) begin
            mstatus <= 32'h0; mie <= 32'h0; mtvec <= 32'h0; mscratch <= 32'h0;
            mepc <= 32'h0; mcause <= 32'h0; cycle_cnt <= 32'h0; instret_cnt <= 32'h0;
        end else begin
            cycle_cnt <= cycle_cnt + 32'd1;
            if (retired) instret_cnt <= instret_cnt + 32'd1;
            if (take_irq) begin                                  // enter the handler
                mepc    <= fd_pc;
                mcause  <= CAUSE_MEI;
                mstatus <= {mstatus[31:8], mstatus_mie, mstatus[6:4], 1'b0, mstatus[2:0]};
            end else if (mret && !freeze) begin                  // leave it
                mstatus <= {mstatus[31:8], 1'b1, mstatus[6:4], mstatus_mpie, mstatus[2:0]};
            end else if (csr_write) begin
                case (csr_addr)
                    CSR_MSTATUS:  mstatus  <= csr_apply(mstatus,  csr_src, funct3[1:0]);
                    CSR_MIE:      mie      <= csr_apply(mie,      csr_src, funct3[1:0]);
                    CSR_MTVEC:    mtvec    <= csr_apply(mtvec,    csr_src, funct3[1:0]);
                    CSR_MSCRATCH: mscratch <= csr_apply(mscratch, csr_src, funct3[1:0]);
                    CSR_MEPC:     mepc     <= csr_apply(mepc,     csr_src, funct3[1:0]);
                    CSR_MCAUSE:   mcause   <= csr_apply(mcause,   csr_src, funct3[1:0]);
                    default: ;
                endcase
            end
        end
    end
endmodule
