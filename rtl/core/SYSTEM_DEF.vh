// ============================================================================
// RISC-V Five-Stage Pipelined CPU - System Definitions
// Phase 0 - BRAM-only, no AXI, no IP cores
// Supports RV32I + RV32M Extension
// ============================================================================

`ifndef SYSTEM_DEF_VH
    `define SYSTEM_DEF_VH

    // ============================================================================
    // Memory Configuration
    // ============================================================================
    // Instruction Memory - 4096 words = 16KB
    `define INSTR_MEM_SIZE      4096
    `define INSTR_WIDTH         32
    `define INSTR_ADDR_WIDTH    32
    `define BRAM_ADDR_W         12      // 2^12 = 4096

    // Data Memory - 16384 words = 64KB
    `define DATA_MEM_SIZE       16384
    `define DATA_MEM_WIDTH      32
    `define DATA_MEM_ADDR_WIDTH 32
    `define DATA_BRAM_ADDR_W    14      // 2^14 = 16384

    // ============================================================================
    // Register File Configuration
    // ============================================================================
    `define GPR_SIZE    32          // 32 General Purpose Registers (x0-x31)
    `define PC_WIDTH    32
    `define DATA_WIDTH  32
    `define ADDR_WIDTH  5

    // ============================================================================
    // Immediate Generator Types
    // ============================================================================
    `define I_TYPE_IMM  3'b000
    `define S_TYPE_IMM  3'b001
    `define B_TYPE_IMM  3'b010
    `define U_TYPE_IMM  3'b011
    `define J_TYPE_IMM  3'b100

    // ============================================================================
    // Instruction Opcodes
    // ============================================================================
    `define OPCODE_WIDTH    7

    // R-Type
    `define R_TYPE          7'b0110011

    // I-Type
    `define I_TYPE_ALU      7'b0010011
    `define I_TYPE_LOAD     7'b0000011
    `define I_TYPE_JALR     7'b1100111
    `define I_TYPE_CSR      7'b1110011

    // S-Type
    `define S_TYPE          7'b0100011

    // B-Type
    `define B_TYPE          7'b1100011

    // U-Type
    `define U_TYPE_LUI      7'b0110111
    `define U_TYPE_AUIPC    7'b0010111

    // J-Type
    `define J_TYPE_JAL      7'b1101111

    // F-Extension (RV32F) Opcodes
    `define FP_LOAD         7'b0000111   // FLW
    `define FP_STORE        7'b0100111   // FSW
    `define FP_OP           7'b1010011   // FADD.S, FSUB.S, FMUL.S, etc.
    `define FMADD           7'b1000011   // FMADD.S
    `define FMSUB           7'b1000111   // FMSUB.S
    `define FNMSUB          7'b1001011   // FNMSUB.S
    `define FNMADD          7'b1001111   // FNMADD.S

    // ============================================================================
    // ALU Operation Types (used by Control Unit)
    // ============================================================================
    `define ALU_OP_ADD      2'b00
    `define ALU_OP_BRANCH   2'b01
    `define ALU_OP_R_TYPE   2'b10
    `define ALU_OP_I_TYPE   2'b11

    // ============================================================================
    // ALU Control Signals (5-bit)
    // ============================================================================
    // RV32I Base Instructions
    `define ALU_CTRL_ADD    5'b00000
    `define ALU_CTRL_SUB    5'b00001
    `define ALU_CTRL_SLL    5'b00010
    `define ALU_CTRL_SLT    5'b00011
    `define ALU_CTRL_SLTU   5'b00100
    `define ALU_CTRL_XOR    5'b00101
    `define ALU_CTRL_SRL    5'b00110
    `define ALU_CTRL_SRA    5'b00111
    `define ALU_CTRL_OR     5'b01000
    `define ALU_CTRL_AND    5'b01001

    // Branch Comparison Operations
    `define ALU_CTRL_GE     5'b01011
    `define ALU_CTRL_GEU    5'b01010

    // RV32M Extension (Multiply/Divide)
    `define ALU_CTRL_MUL    5'b01100   // Multiply (lower 32 bits)
    `define ALU_CTRL_MULH   5'b01111   // Multiply High (signed x signed)
    `define ALU_CTRL_MULHSU 5'b10000   // Multiply High (signed x unsigned)
    `define ALU_CTRL_MULHU  5'b10001   // Multiply High (unsigned x unsigned)
    `define ALU_CTRL_DIV    5'b01101   // Divide (signed)
    `define ALU_CTRL_DIVU   5'b10010   // Divide (unsigned)
    `define ALU_CTRL_REM    5'b01110   // Remainder (signed)
    `define ALU_CTRL_REMU   5'b10011   // Remainder (unsigned)

    // ============================================================================
    // Miscellaneous
    // ============================================================================
    `define NOP 32'h00000013           // ADDI x0, x0, 0

    // ============================================================================
    // Branch Prediction Unit (BPU) Configuration
    // ============================================================================
    `define BHT_PC_WIDTH    6
    `define BTB_PC_WIDTH    6
    `define BHT_SIZE        64
    `define BTB_SIZE        64

    // ============================================================================
    // CSR Addresses - Phase 0 Extended Set
    // ============================================================================
    `define CSR_MSTATUS     12'h300
    `define CSR_MTVEC       12'h305
    `define CSR_MEPC        12'h341
    `define CSR_MCAUSE      12'h342
    `define CSR_RDCYCLE     12'hC00
    `define CSR_MINSTRET    12'hC02
    `define CSR_BRANCH_MISS 12'hB00
    `define CSR_ICACHE_MISS 12'hB01
    `define CSR_DCACHE_MISS 12'hB02
    `define CSR_BLOOM_REJ   12'hB03
    `define CSR_AES_OPS     12'hB04
    `define CSR_BLOOM_INS   12'hB05
    `define CSR_FUZZY_OPS   12'hB06

    // F-Extension CSR Addresses
    `define CSR_FFLAGS      12'h001
    `define CSR_FRM         12'h002
    `define CSR_FCSR        12'h003

// `define ENABLE_FPU   // Uncomment to enable Phase 8 FPU extension (uses ~4K LUTs)
`endif // SYSTEM_DEF_VH
