// ============================================================================
// c3_opcode.vh - opcode and field definitions for core H's 3-stage core (Step 28)
//
// Started from our Lab 5B opcode.vh (RV32I). Added for the project: AUIPC,
// MISC-MEM (fence), SYSTEM (CSR instructions, mret, ecall/ebreak), the M
// extension's funct7, the CSR numbers core3_csr.v knows, and the interrupt cause.
// Included inside a module (localparams), like in the lab.
// ============================================================================

`ifndef C3_OPCODE_FIELDS
`define C3_OPCODE_FIELDS
`define C3_OPCODE   6:0
`define C3_FUNC3    14:12
`define C3_SUBTYPE  30
`define C3_RD       11:7
`define C3_RS1      19:15
`define C3_RS2      24:20
`define C3_FUNC7    31:25
`define C3_CSR      31:20
`endif

localparam [31:0] C3_NOP  = 32'h0000_0013;      // addi x0, x0, 0
localparam [31:0] C3_MRET = 32'h3020_0073;

// OPCODE, INST[6:0]
localparam [6:0]  OP_LUI    = 7'b0110111,       // U-type
                  OP_AUIPC  = 7'b0010111,       // U-type
                  OP_JAL    = 7'b1101111,       // J-type
                  OP_JALR   = 7'b1100111,       // I-type
                  OP_BRANCH = 7'b1100011,       // B-type
                  OP_LOAD   = 7'b0000011,       // I-type
                  OP_STORE  = 7'b0100011,       // S-type
                  OP_ARITHI = 7'b0010011,       // I-type
                  OP_ARITHR = 7'b0110011,       // R-type (and M: funct7 = 1)
                  OP_FENCE  = 7'b0001111,       // MISC-MEM: nothing to do here
                  OP_SYSTEM = 7'b1110011;       // CSR*, mret, ecall, ebreak

// FUNC3 of branches
localparam [2:0]  F3_BEQ = 3'b000, F3_BNE = 3'b001, F3_BLT  = 3'b100,
                  F3_BGE = 3'b101, F3_BLTU = 3'b110, F3_BGEU = 3'b111;

// FUNC3 of loads / stores
localparam [2:0]  F3_LB = 3'b000, F3_LH = 3'b001, F3_LW = 3'b010, F3_LBU = 3'b100, F3_LHU = 3'b101;
localparam [2:0]  F3_SB = 3'b000, F3_SH = 3'b001, F3_SW = 3'b010;

// FUNC3 of arithmetic (inst[30] picks SUB / SRA)
localparam [2:0]  F3_ADD = 3'b000, F3_SLL = 3'b001, F3_SLT = 3'b010, F3_SLTU = 3'b011,
                  F3_XOR = 3'b100, F3_SR  = 3'b101, F3_OR  = 3'b110, F3_AND  = 3'b111;

// FUNC7 of the M extension (mul, mulh, mulhsu, mulhu, div, divu, rem, remu)
localparam [6:0]  F7_MULDIV = 7'b0000001;

// FUNC3 of SYSTEM: 0 = mret / ecall / ebreak, 1..3 CSRRW/S/C, 5..7 the immediate forms
localparam [2:0]  F3_PRIV = 3'b000;

// CSR numbers (core3_csr.v)
localparam [11:0] CSR_MSTATUS  = 12'h300,
                  CSR_MIE      = 12'h304,
                  CSR_MTVEC    = 12'h305,
                  CSR_MSCRATCH = 12'h340,
                  CSR_MEPC     = 12'h341,
                  CSR_MCAUSE   = 12'h342,
                  CSR_MIP      = 12'h344,
                  CSR_MCYCLE   = 12'hB00,
                  CSR_MINSTRET = 12'hB02,
                  CSR_CYCLE    = 12'hC00,
                  CSR_INSTRET  = 12'hC02;

// mcause of the one interrupt core H takes: machine external interrupt
localparam [31:0] CAUSE_MEI = 32'h8000_000B;
