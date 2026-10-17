`timescale 1ns/1ps
// ============================================================================
// RISCV_CPU.v  - Five-Stage Pipelined RV32IM CPU  (Phase 0 + Phase 1 + Phase 2)
// UPDATED: Cache miss CSR pulse inputs now come from external cache modules.
//          Cache stalls integrated into pipeline freeze logic.
// ============================================================================
`include "SYSTEM_DEF.vh"

module RISCV_CPU (
    input  wire        clk,
    input  wire        rst_n,
    // ----- Instruction BRAM (synchronous read, 1 cycle) -----
    // imem_raddr is the address of the NEXT instruction (the PC after this clock
    // edge). The BRAM registers it on the same edge as the PC, so imem_rdata is
    // always the instruction at the current PC.
    output wire [31:0] imem_raddr,
    input  wire [31:0] imem_rdata,
    // ----- Data BRAM (synchronous read, write in MEM) -----
    // Reads: dmem_raddr is given one cycle early (the load is in EX), so the data
    // is there when the load reaches MEM. While frozen it repeats the MEM address.
    // Writes: dmem_addr/wdata/wstrb/we belong to the store in MEM; we is never 1
    // while the pipeline is frozen, so every store is written exactly once.
    output wire [31:0] dmem_raddr,
    output wire [31:0] dmem_addr,
    output wire [31:0] dmem_wdata,
    output wire [3:0]  dmem_wstrb,
    output wire        dmem_we,
    output wire        dmem_re,     // a load is in MEM (not used by the BRAM, handy for checks)
    input  wire [31:0] dmem_rdata,
    // -- MMIO bus (Phase 1) --------------------------------------
    output wire        mmio_en,     // 1 when MEM address bit[31]=1
    output wire        mmio_wen,    // MMIO write enable
    output wire        mmio_ren,    // MMIO read enable
    output wire [31:0] mmio_addr,   // full byte address to MMIO
    output wire [31:0] mmio_wdata,  // write data to MMIO
    input  wire [31:0] mmio_rd_data, // read data from MMIO (combinational, sampled by the core)
    // -- Phase 2: Coprocessor CSR pulse inputs --------------------
    input  wire        csr_bloom_reject,
    input  wire        csr_aes_op,
    input  wire        csr_bloom_insert,
    // -- Phase 5: Fuzzy search CSR pulse
    input  wire        csr_fuzzy_op,
    // -- Freeze request from outside (later: multi-cycle divider). While 1, every
    //    pipeline register, the PC and the BRAM read addresses hold still.
    input  wire        ext_freeze,
    // -- 1 when the pipeline is frozen this cycle (outside logic must not act on
    //    the MEM-stage request twice; writes are already gated)
    output wire        freeze
);

    // =========================================================================
    // Internal wires
    // =========================================================================
    wire [`PC_WIDTH-1:0]    IF_PC;
    wire [`PC_WIDTH-1:0]    ID_PC, EX_PC, PC_Plus_Imm;
    wire                    IF_ID_w;
    wire [`INSTR_WIDTH-1:0] IF_Instr;
    wire [`INSTR_WIDTH-1:0] ID_Instr;

    wire [`DATA_WIDTH-1:0]  ID_Rs1_Data, EX_Rs1_Data;
    wire [`DATA_WIDTH-1:0]  ID_Rs2_Data, EX_Rs2_Data;
    wire [`ADDR_WIDTH-1:0]  ID_Rs1_Addr, EX_Rs1_Addr;
    wire [`ADDR_WIDTH-1:0]  ID_Rs2_Addr, EX_Rs2_Addr;
    wire [`ADDR_WIDTH-1:0]  ID_Rd_Addr, EX_Rd_Addr, MEM_Rd_Addr, WB_Rd_Addr;
    wire [6:0]              ID_Funct7, EX_Funct7;
    wire [2:0]              ID_Funct3, EX_Funct3, MEM_Funct3;

    wire                    Branch_Taken;
    wire [2:0]              Imm_Type;
    wire [1:0]              ID_ALU_op, EX_ALU_op;
    wire [1:0]              ID_WB_sel, EX_WB_sel, MEM_WB_sel, WB_WB_sel;
    wire                    ID_Reg_w, EX_Reg_w, MEM_Reg_w, WB_Reg_w;
    wire                    ID_ALU_src1, EX_ALU_src1;
    wire                    ID_ALU_src2, EX_ALU_src2;
    wire                    ID_Mem_w, EX_Mem_w, MEM_Mem_w;
    wire                    ID_Mem_r, EX_Mem_r, MEM_Mem_r;
    wire                    ID_Branch, EX_Branch;
    wire                    ID_Jump, EX_Jump;
    wire [1:0]              PC_sel;
    wire                    IF_ID_Flush;
    wire                    ID_EX_Flush, ID_EX_Flush_0, ID_EX_Flush_1;

    wire [`DATA_WIDTH-1:0]  ID_Imm, EX_Imm, MEM_Imm, WB_Imm;
    wire [`OPCODE_WIDTH-1:0] Opcode;
    wire [`DATA_WIDTH-1:0]  Src1_Data, Src2_Data;
    wire [`DATA_WIDTH-1:0]  Src1, Src2;
    wire [`DATA_WIDTH-1:0]  ALU_Result, EX_ALU_Result, MEM_ALU_Result, WB_ALU_Result;
    wire [4:0]              ALU_Ctrl_op;
    wire                    Zero_Flag;

    wire [`DATA_WIDTH-1:0]  EX_PC_Plus_4, MEM_PC_Plus_4, WB_PC_Plus_4;
    reg  [`DATA_WIDTH-1:0]  EX_Mem_W_Data;       // aligned store data (byte-replicated)
    wire [`DATA_WIDTH-1:0]  MEM_Mem_W_Data;
    wire [`DATA_WIDTH-1:0]  MEM_Mem_R_Data, WB_Mem_R_Data;
    wire [`DATA_WIDTH-1:0]  WB_Data;
    wire [1:0]              Forward_A, Forward_B;
    reg  [3:0]              EX_Mem_W_Strb;       // aligned store strobe (addr-adjusted)
    wire [3:0]              MEM_Mem_W_Strb;
    wire [3:0]              alu_ctrl_strb_unused; // ALU_Control output (not used directly)

    wire                    ID_CSR_en, EX_CSR_en;
    wire [`DATA_WIDTH-1:0]  CSR_R_Data;

    wire                    Predict;
    wire [`PC_WIDTH-1:0]    BTB_PC;
    wire                    BTB_Valid;
    wire                    Predict_Taken, ID_Predict_Taken, EX_Predict_Taken;

    // =========================================================================
    // Global pipeline freeze (HFT Step 2: the caches are gone; what is left is
    // the 1-cycle MMIO read stall and the outside freeze request)
    // =========================================================================
    wire mmio_stall;
    assign freeze = mmio_stall || ext_freeze;
    wire cache_stall = freeze;      // old name, kept so the rest of the file reads the same

    // =========================================================================
    // F-Extension (Phase 8): FPU signals
    // =========================================================================
`ifdef ENABLE_FPU
    wire        is_fp_op  = (Opcode == `FP_OP);
    wire        is_flw    = (Opcode == `FP_LOAD);
    wire        is_fsw    = (Opcode == `FP_STORE);

    // FPU sub-unit signals
    wire [31:0] fpu_rs1_data, fpu_rs2_data, fpu_rs3_data;
    wire [31:0] fpu_result_w, fpu_int_result_w;
    wire        fpu_done_w, fpu_to_int_w;
    wire [4:0]  fpu_flags_w;

    // FPU enable (in EX stage when FP_OP opcode reaches EX)
    wire        ex_is_fp_op = (EX_Funct7 != 7'h0 || EX_Funct3 != 3'h0) ? 1'b0 : 1'b0; // placeholder
    // We decode FPU enable from the EX-stage opcode (passed through pipeline)
    // For now, FPU is started when fpu_en is asserted
    reg         fpu_en_r;
    wire [4:0]  fpu_op_w  = EX_Funct7[6:2]; // funct5 for FP operations
    wire [2:0]  fpu_rm_w  = EX_Funct3;

    // FPU busy: stall pipeline during FDIV (op=3) or FSQRT (op=4)
    wire        fpu_busy = fpu_en_r && !fpu_done_w &&
                           (fpu_op_w == 5'd3 || fpu_op_w == 5'd4);
`else
    wire        fpu_busy = 1'b0;
`endif

    // =========================================================================
    // Instruction memory interface
    // =========================================================================
    assign IF_Instr   = imem_rdata;      // imem_raddr is assigned below, after Next_PC

    // Data memory interface
    assign dmem_raddr = cache_stall ? MEM_ALU_Result : EX_ALU_Result;
    assign dmem_addr  = MEM_ALU_Result;
    assign dmem_wdata = MEM_Mem_W_Data;
    assign dmem_wstrb = MEM_Mem_W_Strb;
    assign dmem_we    = MEM_Mem_w && !mmio_en && !cache_stall;
    assign dmem_re    = MEM_Mem_r && !mmio_en;
    // MMIO decode
    assign mmio_en    = (MEM_ALU_Result[31:28] == 4'hF) && (MEM_Mem_r || MEM_Mem_w);
    assign mmio_wen   = MEM_Mem_w && mmio_en && !cache_stall;
    assign mmio_ren   = MEM_Mem_r && mmio_en;
    assign mmio_addr  = MEM_ALU_Result;
    assign mmio_wdata = MEM_Mem_W_Data;

    // Load data unit
    wire [`DATA_WIDTH-1:0] ldu_out;

    // Branch prediction glue
    // Disabled: BTB/BHT prediction causes wrong PC redirections in the
    // firmware's small 32-word loop due to aliasing and stale predictions.
    // With BTB disabled, all branches/jumps simply pay a 2-cycle penalty.
    assign Predict_Taken = 1'b0;

    // Instruction decode fields
    assign Opcode      = ID_Instr[6:0];
    assign ID_Rs1_Addr = (Opcode == `U_TYPE_LUI) ? 5'b0 : ID_Instr[19:15];
    assign ID_Rs2_Addr = (Opcode == `U_TYPE_LUI) ? 5'b0 : ID_Instr[24:20];
    assign ID_Rd_Addr  = ID_Instr[11:7];
    assign ID_Funct7   = ID_Instr[31:25];
    assign ID_Funct3   = ID_Instr[14:12];

    // -----------------------------------------------------------------------
    // Byte-lane aligned store data and strobe
    // For sb: replicate byte to all 4 lanes, select lane via addr[1:0]
    // For sh: replicate halfword to both lanes, select via addr[1]
    // D_BRAM / D-Cache use wstrb to pick the correct byte lane from wdata
    // -----------------------------------------------------------------------
    always @(*) begin
        case (EX_Funct3)
            3'b000: begin  // SB — store byte
                case (EX_ALU_Result[1:0])
                    2'b00: EX_Mem_W_Strb = 4'b0001;
                    2'b01: EX_Mem_W_Strb = 4'b0010;
                    2'b10: EX_Mem_W_Strb = 4'b0100;
                    default: EX_Mem_W_Strb = 4'b1000;
                endcase
                EX_Mem_W_Data = {Src2_Data[7:0], Src2_Data[7:0],
                                 Src2_Data[7:0], Src2_Data[7:0]};
            end
            3'b001: begin  // SH — store halfword
                EX_Mem_W_Strb = EX_ALU_Result[1] ? 4'b1100 : 4'b0011;
                EX_Mem_W_Data = {Src2_Data[15:0], Src2_Data[15:0]};
            end
            default: begin // SW (3'b010) — store word; also covers non-store funct3
                EX_Mem_W_Strb = 4'b1111;
                EX_Mem_W_Data = Src2_Data;
            end
        endcase
    end

    // FIX (HFT Step 1): the RISC-V spec says JALR clears bit 0 of its target
    // (rs1 + imm). The old code used the raw sum, so an odd target left the PC odd and every
    // later link value (ra) came out 1 too big. Found by tb_core directed/jal_jalr.
    wire [`PC_WIDTH-1:0] EX_Target = {EX_ALU_Result[`PC_WIDTH-1:1], 1'b0};

    // Branch prediction wrong target check
    wire Wrong_Target = EX_Predict_Taken && (Branch_Taken || EX_Jump) && (EX_Target != ID_PC);

    // PC select mux — cache_stall freezes PC
    wire [`PC_WIDTH-1:0] Next_PC;
    assign Next_PC = (~rst_n) ? 32'h0 :
                     (cache_stall)                                      ? IF_PC        :
                     ((Branch_Taken || EX_Jump) && (~EX_Predict_Taken || Wrong_Target)) ? EX_Target     :
                     (EX_Predict_Taken && ~(Branch_Taken || EX_Jump))  ? EX_PC_Plus_4  :
                     (Predict_Taken)                                    ? BTB_PC        :
                     (IF_ID_w)                                          ? IF_PC + 32'd4 : IF_PC;

    // the instruction BRAM reads the address the PC is about to take
    assign imem_raddr = Next_PC;

    assign EX_PC_Plus_4 = EX_PC + 32'd4;

    // MEM-stage forwarding data
    wire [31:0] MEM_Data = (MEM_WB_sel == 2'b00) ? MEM_ALU_Result :
                           (MEM_WB_sel == 2'b01) ? MEM_PC_Plus_4 :
                           (MEM_WB_sel == 2'b10) ? ldu_out        : MEM_Imm;

    // ALU source muxes with forwarding
    assign Src1_Data = (Forward_A == 2'b00) ? EX_Rs1_Data :
                       (Forward_A == 2'b01) ? WB_Data : MEM_Data;
    assign Src1 = (EX_ALU_src1) ? EX_PC : Src1_Data;

    assign Src2_Data = (Forward_B == 2'b00) ? EX_Rs2_Data :
                       (Forward_B == 2'b01) ? WB_Data : MEM_Data;
    assign Src2 = (EX_ALU_src2) ? EX_Imm : Src2_Data;

    assign EX_ALU_Result = (EX_Branch)  ? PC_Plus_Imm :
                           (EX_CSR_en)  ? CSR_R_Data  : ALU_Result;

    // WB mux
    assign WB_Data = (WB_WB_sel == 2'b00) ? WB_ALU_Result  :
                     (WB_WB_sel == 2'b01) ? WB_PC_Plus_4  :
                     (WB_WB_sel == 2'b10) ? WB_Mem_R_Data : WB_Imm;

    assign ID_EX_Flush = ID_EX_Flush_1;

    // =========================================================================
    // Performance counter pulses
    // =========================================================================
    wire instr_retired = WB_Reg_w && !cache_stall;

    // =========================================================================
    // Module instantiations
    // =========================================================================

    PC Program_Counter (
        .clk          (clk),
        .rst_n        (rst_n),
        .Next_PC      (Next_PC),
        .IF_PC        (IF_PC)
    );

    BHT Branch_History_Table (
        .clk       (clk),
        .rst_n     (rst_n),
        .PC_Tag    (IF_PC[`BHT_PC_WIDTH+1:2]),
        .Branch_Taken(Branch_Taken),
        .EX_PC_Tag (EX_PC[`BHT_PC_WIDTH+1:2]),
        .EX_Branch (EX_Branch),
        .Predict   (Predict)
    );

    BTB Branch_Tag_Buffer (
        .clk       (clk),
        .rst_n     (rst_n),
        .PC_Tag    (IF_PC[`BTB_PC_WIDTH+1:2]),
        .BTB_PC    (BTB_PC),
        .BTB_Valid (BTB_Valid),
        .EX_PC_Tag (EX_PC[`BTB_PC_WIDTH+1:2]),
        .Branch_PC (EX_Target),
        .Branch_Taken(Branch_Taken)
    );

    IF_ID IF_ID_inst (
        .clk             (clk),
        .rst_n           (rst_n),
        .IF_ID_w         (IF_ID_w && !cache_stall),
        .IF_ID_Flush     (IF_ID_Flush && !cache_stall),
        .IF_PC           (IF_PC),
        .IF_Instr        (IF_Instr),
        .IF_Predict_Taken(Predict_Taken),
        .ID_PC           (ID_PC),
        .ID_Instr        (ID_Instr),
        .ID_Predict_Taken(ID_Predict_Taken)
    );

    RF Register_File (
        .clk     (clk),
        .rst_n   (rst_n),
        .Reg_w   (WB_Reg_w),
        .Rs1_Addr(ID_Rs1_Addr),
        .Rs2_Addr(ID_Rs2_Addr),
        .Rd_Addr (WB_Rd_Addr),
        .Rd_Data (WB_Data),
        .Rs1_Data(ID_Rs1_Data),
        .Rs2_Data(ID_Rs2_Data)
    );

    Control Control_Unit (
        .Opcode         (Opcode),
        .Branch_Taken   (Branch_Taken),
        .ID_EX_Jump     (EX_Jump),
        .EX_Predict_Taken(EX_Predict_Taken),
        .ID_PC          (ID_PC),
        .Branch_PC      (EX_Target),
        .Imm_Type       (Imm_Type),
        .ALU_op         (ID_ALU_op),
        .WB_sel         (ID_WB_sel),
        .Reg_w          (ID_Reg_w),
        .ALU_src1       (ID_ALU_src1),
        .ALU_src2       (ID_ALU_src2),
        .Mem_w          (ID_Mem_w),
        .Mem_r          (ID_Mem_r),
        .Branch         (ID_Branch),
        .Jump           (ID_Jump),
        .CSR_en         (ID_CSR_en),
        .IF_ID_Flush    (IF_ID_Flush),
        .ID_EX_Flush_1  (ID_EX_Flush_1)
    );

    ImmGen Immediate_Generator (
        .Instr   (ID_Instr),
        .Imm_Type(Imm_Type),
        .Imm     (ID_Imm)
    );

    Hazard_Unit Hazard_Unit_inst (
        .Rs1Addr      (ID_Rs1_Addr),
        .Rs2Addr      (ID_Rs2_Addr),
        .RdAddr       (EX_Rd_Addr),
        .EX_Mem_r     (EX_Mem_r),
        .uart_tx_stall(1'b0),           // UART waits are done in software (status poll)
        .ID_Mem_w     (ID_Mem_w),
        .fpu_busy     (fpu_busy),       // Phase 8: FPU stall
        .IF_ID_w      (IF_ID_w),
        .ID_EX_Flush_0(ID_EX_Flush_0)
    );

    ID_EX ID_EX_inst (
        .clk             (clk),
        .rst_n           (rst_n),
        .ID_EX_Flush     (cache_stall ? 1'b0 : ID_EX_Flush),
        .ID_EX_Stall     (cache_stall ? 1'b1 : ID_EX_Flush_0),
        .ID_EX_Freeze    (cache_stall),
        .ID_ALU_op       (ID_ALU_op),
        .ID_ALU_src1     (ID_ALU_src1),
        .ID_ALU_src2     (ID_ALU_src2),
        .ID_Branch       (ID_Branch),
        .ID_Jump         (ID_Jump),
        .ID_Mem_r        (ID_Mem_r),
        .ID_Mem_w        (ID_Mem_w),
        .ID_Reg_w        (ID_Reg_w),
        .ID_WB_sel       (ID_WB_sel),
        .ID_PC           (ID_PC),
        .ID_Rs1_Data     (ID_Rs1_Data),
        .ID_Rs2_Data     (ID_Rs2_Data),
        .ID_Imm          (ID_Imm),
        .ID_Rs1_Addr     (ID_Rs1_Addr),
        .ID_Rs2_Addr     (ID_Rs2_Addr),
        .ID_Rd_Addr      (ID_Rd_Addr),
        .ID_Funct7       (ID_Funct7),
        .ID_Funct3       (ID_Funct3),
        .ID_CSR_en       (ID_CSR_en),
        .ID_Predict_Taken(ID_Predict_Taken),
        .EX_ALU_op       (EX_ALU_op),
        .EX_ALU_src1     (EX_ALU_src1),
        .EX_ALU_src2     (EX_ALU_src2),
        .EX_Branch       (EX_Branch),
        .EX_Jump         (EX_Jump),
        .EX_Mem_r        (EX_Mem_r),
        .EX_Mem_w        (EX_Mem_w),
        .EX_Reg_w        (EX_Reg_w),
        .EX_WB_sel       (EX_WB_sel),
        .EX_PC           (EX_PC),
        .EX_Rs1_Data     (EX_Rs1_Data),
        .EX_Rs2_Data     (EX_Rs2_Data),
        .EX_Imm          (EX_Imm),
        .EX_Rs1_Addr     (EX_Rs1_Addr),
        .EX_Rs2_Addr     (EX_Rs2_Addr),
        .EX_Rd_Addr      (EX_Rd_Addr),
        .EX_Funct7       (EX_Funct7),
        .EX_Funct3       (EX_Funct3),
        .EX_CSR_en       (EX_CSR_en),
        .EX_Predict_Taken(EX_Predict_Taken)
    );

    CSR Control_State_Register (
        .clk          (clk),
        .rst_n        (rst_n),
        .CSR_en       (EX_CSR_en),
        .CSR_Addr     (EX_Imm[11:0]),
        .CSR_W_Data   (Src1_Data),
        .Funct3       (EX_Funct3),
        .CSR_R_Data   (CSR_R_Data),
        .instr_retired(instr_retired),
        .branch_miss  (Branch_Taken && !cache_stall),
        .icache_miss  (1'b0),           // no caches any more
        .dcache_miss  (1'b0),
        .bloom_reject (csr_bloom_reject),
        .aes_op       (csr_aes_op),
        .bloom_insert (csr_bloom_insert),
        .fuzzy_op     (csr_fuzzy_op),
`ifdef ENABLE_FPU
        .fpu_flags_in   (fpu_flags_w),      // Phase 8
        .fpu_flags_valid (fpu_done_w && fpu_en_r)  // Phase 8
`else
        .fpu_flags_in   (5'b0),
        .fpu_flags_valid (1'b0)
`endif
    );

    ALU Arithmetic_Logic_Unit (
        .Src1        (Src1),
        .Src2        (Src2),
        .ALU_Ctrl_op (ALU_Ctrl_op),
        .ALU_Result  (ALU_Result),
        .Zero_Flag   (Zero_Flag)
    );

    ALU_Control ALU_Control_Unit (
        .ALU_op     (EX_ALU_op),
        .Funct3     (EX_Funct3),
        .Funct7     (EX_Funct7),
        .Mem_W_Strb (alu_ctrl_strb_unused),  // captured but overridden by aligned always-block
        .ALU_Ctrl_op(ALU_Ctrl_op)
    );

    BPU Branch_Processing_Unit (
        .ALU_Result0 (ALU_Result[0]),
        .Zero_Flag   (Zero_Flag),
        .Funct3      (EX_Funct3),
        .EX_Branch   (EX_Branch),
        .EX_PC       (EX_PC),
        .EX_Imm      (EX_Imm),
        .PC_Plus_Imm (PC_Plus_Imm),
        .Branch_Taken(Branch_Taken)
    );

    Forwarding_Unit Forwarding_Unit_inst (
        .MEM_Rd_Addr(MEM_Rd_Addr),
        .MEM_Reg_w  (MEM_Reg_w),
        .WB_Rd_Addr (WB_Rd_Addr),
        .WB_Reg_w   (WB_Reg_w),
        .EX_Rs1_Addr(EX_Rs1_Addr),
        .EX_Rs2_Addr(EX_Rs2_Addr),
        .Forward_A  (Forward_A),
        .Forward_B  (Forward_B)
    );

    EX_MEM EX_MEM_inst (
        .clk          (clk),
        .rst_n        (rst_n),
        .EX_MEM_Freeze(cache_stall),
        .EX_Mem_r     (EX_Mem_r),
        .EX_Mem_w     (EX_Mem_w),
        .EX_Reg_w     (EX_Reg_w),
        .EX_WB_sel    (EX_WB_sel),
        .EX_Imm       (EX_Imm),
        .EX_PC_Plus_4 (EX_PC_Plus_4),
        .EX_ALU_Result(EX_ALU_Result),
        .EX_Mem_W_Data(EX_Mem_W_Data),
        .EX_Rd_Addr   (EX_Rd_Addr),
        .EX_Mem_W_Strb(EX_Mem_W_Strb),
        .EX_Funct3    (EX_Funct3),
        .MEM_Mem_r    (MEM_Mem_r),
        .MEM_Mem_w    (MEM_Mem_w),
        .MEM_Reg_w    (MEM_Reg_w),
        .MEM_WB_sel   (MEM_WB_sel),
        .MEM_Imm      (MEM_Imm),
        .MEM_PC_Plus_4(MEM_PC_Plus_4),
        .MEM_ALU_Result(MEM_ALU_Result),
        .MEM_Mem_W_Data(MEM_Mem_W_Data),
        .MEM_Rd_Addr  (MEM_Rd_Addr),
        .MEM_Mem_W_Strb(MEM_Mem_W_Strb),
        .MEM_Funct3   (MEM_Funct3)
    );

    // MMIO read-path mux (Registered for timing and load-delay)
    reg [31:0] mmio_rd_data_r;
    reg        mmio_en_r;
    reg        mmio_stall_r;

    always @(posedge clk) begin
        if (!rst_n) begin
            mmio_rd_data_r <= 32'h0;
            mmio_en_r      <= 1'b0;
            mmio_stall_r   <= 1'b0;
        end else begin
            mmio_rd_data_r <= mmio_rd_data;
            // FIX (HFT Step 1): this used to be "mmio_en_r <= mmio_en". An MMIO load sits in
            // MEM for 2 cycles, so mmio_en_r was still 1 in the cycle AFTER it, and a
            // D-BRAM load right behind an MMIO access got the MMIO data instead of its
            // own (same after an MMIO store). The registered MMIO data belongs to the
            // load in MEM only in the cycle right after its stall cycle.
            // Found by tb_core directed/mmio (x6, x9).
            mmio_en_r      <= mmio_stall;
            // Unconditional toggle prevents stall mis-ordering
            // with respect to cache-miss pipeline freezes.
            mmio_stall_r <= mmio_ren && !mmio_stall_r;
        end
    end

    assign mmio_stall = mmio_ren && !mmio_stall_r;

    wire [31:0] ldu_mem_in = mmio_en_r ? mmio_rd_data_r : dmem_rdata;

    LDU Load_Data_Unit (
        .MEM_Funct3(MEM_Funct3),
        .Mem_R_Data(ldu_mem_in),
        .Mem_Addr  (MEM_ALU_Result[1:0]),   // byte-lane select for lb/lbu/lh/lhu
        .LDU_Result(ldu_out)
    );

    MEM_WB MEM_WB_inst (
        .clk          (clk),
        .rst_n        (rst_n),
        .MEM_WB_Freeze(cache_stall),
        .MEM_Reg_w    (MEM_Reg_w),
        .MEM_WB_sel   (MEM_WB_sel),
        .MEM_Imm      (MEM_Imm),
        .MEM_PC_Plus_4(MEM_PC_Plus_4),
        .MEM_Mem_R_Data(ldu_out),
        .MEM_ALU_Result(MEM_ALU_Result),
        .MEM_Rd_Addr  (MEM_Rd_Addr),
        .WB_Reg_w     (WB_Reg_w),
        .WB_WB_sel    (WB_WB_sel),
        .WB_Imm       (WB_Imm),
        .WB_PC_Plus_4 (WB_PC_Plus_4),
        .WB_Mem_R_Data(WB_Mem_R_Data),
        .WB_ALU_Result(WB_ALU_Result),
        .WB_Rd_Addr   (WB_Rd_Addr)
    );

    // =========================================================================
    // F-Extension (Phase 8): FPU Register File and Processing Unit
    // =========================================================================

`ifdef ENABLE_FPU
    // FPU enable register — tracks when we're in an FP_OP
    always @(posedge clk) begin
        if (!rst_n)
            fpu_en_r <= 1'b0;
        else if (cache_stall)
            fpu_en_r <= fpu_en_r;
        else
            fpu_en_r <= is_fp_op;  // set when FP_OP is in ID stage
    end

    // Floating-point register file
    wire        freg_we = (fpu_done_w && fpu_en_r && !fpu_to_int_w) ? 1'b1 : 1'b0;
    wire [4:0]  freg_rd_addr = WB_Rd_Addr; 
    wire [31:0] freg_rd_data = fpu_result_w;

    fregfile Float_Register_File (
        .clk      (clk),
        .rst_n    (rst_n),
        .we       (freg_we),
        .rd_addr  (freg_rd_addr),
        .rd_data  (freg_rd_data),
        .rs1_addr (ID_Rs1_Addr),
        .rs2_addr (ID_Rs2_Addr),
        .rs3_addr (ID_Instr[31:27]),  // rs3 for FMADD (bits 31:27)
        .rs1_data (fpu_rs1_data),
        .rs2_data (fpu_rs2_data),
        .rs3_data (fpu_rs3_data)
    );

    // FPU Top-Level Unit
    fpu_top FPU_Unit (
        .clk           (clk),
        .rst_n         (rst_n),
        .fpu_en        (fpu_en_r),
        .fpu_op        (fpu_op_w),
        .fpu_rm        (fpu_rm_w),
        .fpu_rs1       (fpu_rs1_data),
        .fpu_rs2       (fpu_rs2_data),
        .fpu_rs3       (fpu_rs3_data),
        .fpu_result    (fpu_result_w),
        .fpu_int_result(fpu_int_result_w),
        .fpu_done      (fpu_done_w),
        .fpu_flags     (fpu_flags_w),
        .fpu_to_int    (fpu_to_int_w)
    );
`endif

endmodule
