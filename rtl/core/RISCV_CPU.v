`timescale 1ns/1ps
// ============================================================================
// RISCV_CPU.v - 5-stage pipelined RV32IM core (IF, ID, EX, MEM, WB)
//   - runs from two block RAMs (rtl/mem/), 1-cycle fetch and load (Step 2)
//   - no caches, no branch prediction, no FPU: every instruction's timing is
//     fixed and known (Step 3)
//   - one freeze signal holds the whole pipeline (MMIO read stall, ext_freeze)
//   - notes on every change: rtl/core/CHANGES.md
//   - Phase 3 options (docs/PHASE3_SPEC.md), all 0 by default = the Phase 2 core:
//       HAS_EMA  1: custom-0 ema.upd / ema.rd  (core L)
//       HAS_MAC  1: custom-1 mac.clr / mac / mac.rd  (core M)
//       DIV_KIND 0: div_unit (radix-2, 34 cycles in EX)  1: div_r4 (radix-4, 18 cycles in EX)
// ============================================================================
`include "SYSTEM_DEF.vh"

module RISCV_CPU #(
    parameter HAS_EMA  = 0,
    parameter HAS_MAC  = 0,
    parameter DIV_KIND = 0
) (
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
    output wire        mmio_rd_strobe, // the one cycle an MMIO load's data is taken (Step 6):
                                       // devices with read side effects (UART RX) act on it
    output wire        mmio_req,    // (Step 14) the MEM-stage MMIO access wants to happen in this
                                    // cycle: a load not yet taken, or a store that isn't held by a
                                    // divide. Independent of ext_freeze, so an arbiter can answer
                                    // with ext_freeze in the same cycle ("not this cycle").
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
    wire                    IF_ID_Flush;
    wire                    ID_EX_Flush, ID_EX_Flush_1;

    wire [`DATA_WIDTH-1:0]  ID_Imm, EX_Imm, MEM_Imm, WB_Imm;
    wire [`OPCODE_WIDTH-1:0] Opcode;
    wire [`DATA_WIDTH-1:0]  Src1_Data, Src2_Data;
    wire [`DATA_WIDTH-1:0]  Src1, Src2;
    wire [`DATA_WIDTH-1:0]  EX_Addr;
    wire [`DATA_WIDTH-1:0]  ALU_Result, EX_ALU_Result, MEM_ALU_Result, WB_ALU_Result;
    wire [4:0]              ALU_Ctrl_op;

    wire [`DATA_WIDTH-1:0]  EX_PC_Plus_4, MEM_PC_Plus_4, WB_PC_Plus_4;
    reg  [`DATA_WIDTH-1:0]  EX_Mem_W_Data;       // aligned store data (byte-replicated)
    wire [`DATA_WIDTH-1:0]  MEM_Mem_W_Data;
    wire [`DATA_WIDTH-1:0]  WB_Mem_R_Data;
    wire [`DATA_WIDTH-1:0]  WB_Data;
    wire [1:0]              Forward_A, Forward_B;
    reg  [3:0]              EX_Mem_W_Strb;       // aligned store strobe (addr-adjusted)
    wire [3:0]              MEM_Mem_W_Strb;
    wire [3:0]              alu_ctrl_strb_unused; // ALU_Control output (not used directly)

    wire                    ID_CSR_en, EX_CSR_en;
    wire [`DATA_WIDTH-1:0]  CSR_R_Data;

    // =========================================================================
    // Global pipeline freeze (HFT Step 2: the caches are gone; what is left is
    // the 1-cycle MMIO read stall and the outside freeze request)
    // =========================================================================
    wire mmio_stall;
    wire div_stall;                 // a divide is working in EX (Step 5)
    wire        EX_is_div, div_running, div_done;
    wire [31:0] div_result;
    wire other_freeze = mmio_stall || ext_freeze;
    assign freeze = other_freeze || div_stall;
    wire cache_stall = freeze;      // old name, kept so the rest of the file reads the same

    // =========================================================================
    // Instruction memory interface
    // =========================================================================
    assign IF_Instr   = imem_rdata;      // imem_raddr is assigned below, after Next_PC

    // Data memory interface
    assign dmem_raddr = cache_stall ? MEM_ALU_Result : EX_Addr;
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

    // Instruction decode fields
    assign Opcode      = ID_Instr[6:0];
    assign ID_Rs1_Addr = (Opcode == `U_TYPE_LUI) ? 5'b0 : ID_Instr[19:15];
    assign ID_Rs2_Addr = (Opcode == `U_TYPE_LUI) ? 5'b0 : ID_Instr[24:20];
    assign ID_Rd_Addr  = ID_Instr[11:7];
    assign ID_Funct7   = ID_Instr[31:25];
    assign ID_Funct3   = ID_Instr[14:12];

    // -----------------------------------------------------------------------
    // Phase 3 custom instructions (docs/PHASE3_SPEC.md). Decoded here, next to
    // Control: Control turns these opcodes into NOPs, and a core without the unit
    // keeps that. With the unit, the instruction writes rd like an R-type ALU op
    // (Reg_w = 1, WB_sel = ALU result, sources = registers, so forwarding works as
    // usual). mac is sent to EX as a MUL (ALU_op R-type, funct7 1, funct3 0): the
    // product goes down the pipeline in the ALU result and is added to acc in MEM,
    // so no adder sits behind the multiplier (the slowest path of the core).
    // -----------------------------------------------------------------------
    localparam CK_NONE = 3'd0, CK_EMA_UPD = 3'd1, CK_EMA_RD = 3'd2,
               CK_MAC_CLR = 3'd3, CK_MAC = 3'd4, CK_MAC_RD = 3'd5;
    wire id_c0 = (HAS_EMA != 0) && (Opcode == 7'b0001011) && (ID_Funct7 == 7'd0);
    wire id_c1 = (HAS_MAC != 0) && (Opcode == 7'b0101011) && (ID_Funct7 == 7'd0);
    reg  [2:0] id_ck;
    always @(*) begin
        id_ck = CK_NONE;
        if (id_c0 && ID_Funct3 == 3'd0) id_ck = CK_EMA_UPD;
        if (id_c0 && ID_Funct3 == 3'd1) id_ck = CK_EMA_RD;
        if (id_c1 && ID_Funct3 == 3'd0) id_ck = CK_MAC_CLR;
        if (id_c1 && ID_Funct3 == 3'd1) id_ck = CK_MAC;
        if (id_c1 && ID_Funct3 == 3'd2) id_ck = CK_MAC_RD;
    end
    wire       id_ck_wr  = (id_ck == CK_EMA_UPD) || (id_ck == CK_EMA_RD) || (id_ck == CK_MAC_RD);
    wire       id_ck_mul = (id_ck == CK_MAC);
    wire       ID_Reg_w_x  = ID_Reg_w || id_ck_wr;
    wire [1:0] ID_ALU_op_x = id_ck_mul ? `ALU_OP_R_TYPE : ID_ALU_op;
    wire [6:0] ID_Funct7_x = id_ck_mul ? 7'd1 : ID_Funct7;
    wire [2:0] ID_Funct3_x = id_ck_mul ? 3'd0 : ID_Funct3;

    // the kind follows the instruction: ID -> EX (same flush / freeze as ID_EX) -> MEM
    reg  [2:0] ex_ck, mem_ck;

    // -----------------------------------------------------------------------
    // Byte-lane aligned store data and strobe
    // For sb: replicate byte to all 4 lanes, select lane via addr[1:0]
    // For sh: replicate halfword to both lanes, select via addr[1]
    // D_BRAM / D-Cache use wstrb to pick the correct byte lane from wdata
    // -----------------------------------------------------------------------
    always @(*) begin
        case (EX_Funct3)
            3'b000: begin  // SB — store byte
                case (EX_Addr[1:0])
                    2'b00: EX_Mem_W_Strb = 4'b0001;
                    2'b01: EX_Mem_W_Strb = 4'b0010;
                    2'b10: EX_Mem_W_Strb = 4'b0100;
                    default: EX_Mem_W_Strb = 4'b1000;
                endcase
                EX_Mem_W_Data = {Src2_Data[7:0], Src2_Data[7:0],
                                 Src2_Data[7:0], Src2_Data[7:0]};
            end
            3'b001: begin  // SH — store halfword
                EX_Mem_W_Strb = EX_Addr[1] ? 4'b1100 : 4'b0011;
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
    wire [`PC_WIDTH-1:0] EX_Target = EX_Branch ? PC_Plus_Imm : {EX_Addr[`PC_WIDTH-1:1], 1'b0};

    // PC select (HFT Step 3: no branch prediction; Step 4: no load-use stall).
    // Every taken branch or jump is resolved in EX and costs exactly 2 cycles (the
    // 2 younger instructions are flushed). Nothing else ever holds the PC except
    // a freeze, so an instruction's timing never depends on its neighbours' data.
    wire [`PC_WIDTH-1:0] Next_PC;
    assign Next_PC = (~rst_n)                  ? 32'h0     :
                     (cache_stall)             ? IF_PC     :      // frozen
                     (Branch_Taken || EX_Jump) ? EX_Target :      // taken branch / jump
                                                 IF_PC + 32'd4;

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

    // Address adder (HFT Step 6b timing fix, docs/TIMING_LOG.md T1). Load/store address,
    // JALR target (rs1 + imm) and JAL target (PC + imm). The ALU computes the same sum, but
    // its result mux also carries the multiplier, which made the next-address paths into
    // both block RAMs too slow for 50 MHz. Same values, same cycles, shorter path.
    assign EX_Addr = Src1 + EX_Imm;

    // Phase 3 state and results. ema: avg is updated when ema.upd leaves EX.
    // mac: acc is updated when mac / mac.clr leaves MEM; mac.rd in EX sees acc plus
    // the mac / mac.clr that is in MEM at the same time (program order).
    reg  [31:0] ema_avg, mac_acc;
    wire [31:0] ema_step = $signed(Src1_Data - ema_avg) >>> Src2_Data[3:0];
    wire [31:0] ema_new  = ema_avg + ema_step;
    wire [31:0] mac_now  = (mem_ck == CK_MAC_CLR) ? 32'd0 :
                           (mem_ck == CK_MAC)     ? mac_acc + MEM_ALU_Result : mac_acc;
    wire        ex_ck_res = (ex_ck == CK_EMA_UPD) || (ex_ck == CK_EMA_RD) || (ex_ck == CK_MAC_RD);
    wire [31:0] ck_result = (ex_ck == CK_EMA_UPD) ? ema_new :
                            (ex_ck == CK_EMA_RD)  ? ema_avg : mac_now;

    always @(posedge clk) begin
        if (!rst_n) begin
            ex_ck <= CK_NONE; mem_ck <= CK_NONE; ema_avg <= 32'd0; mac_acc <= 32'd0;
        end else if (!cache_stall) begin
            ex_ck  <= ID_EX_Flush ? CK_NONE : id_ck;
            mem_ck <= ex_ck;
            if (HAS_EMA != 0 && ex_ck == CK_EMA_UPD) ema_avg <= ema_new;
            if (HAS_MAC != 0) mac_acc <= mac_now;
        end
    end

    // The custom result shares the divider's input of this mux, so the ALU result
    // (multiplier: the slowest path) goes through no more mux levels than before.
    wire [31:0] alt_result = ex_ck_res ? ck_result : div_result;
    assign EX_ALU_Result = (EX_Branch)              ? PC_Plus_Imm :
                           (EX_CSR_en)              ? CSR_R_Data  :
                           (EX_is_div || ex_ck_res) ? alt_result  : ALU_Result;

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

    IF_ID IF_ID_inst (
        .clk             (clk),
        .rst_n           (rst_n),
        .IF_ID_w         (!cache_stall),
        .IF_ID_Flush     (IF_ID_Flush && !cache_stall),
        .IF_PC           (IF_PC),
        .IF_Instr        (IF_Instr),
        .ID_PC           (ID_PC),
        .ID_Instr        (ID_Instr)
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

    ID_EX ID_EX_inst (
        .clk             (clk),
        .rst_n           (rst_n),
        .ID_EX_Flush     (cache_stall ? 1'b0 : ID_EX_Flush),
        .ID_EX_Freeze    (cache_stall),
        .ID_ALU_op       (ID_ALU_op_x),
        .ID_ALU_src1     (ID_ALU_src1),
        .ID_ALU_src2     (ID_ALU_src2),
        .ID_Branch       (ID_Branch),
        .ID_Jump         (ID_Jump),
        .ID_Mem_r        (ID_Mem_r),
        .ID_Mem_w        (ID_Mem_w),
        .ID_Reg_w        (ID_Reg_w_x),
        .ID_WB_sel       (ID_WB_sel),
        .ID_PC           (ID_PC),
        .ID_Rs1_Data     (ID_Rs1_Data),
        .ID_Rs2_Data     (ID_Rs2_Data),
        .ID_Imm          (ID_Imm),
        .ID_Rs1_Addr     (ID_Rs1_Addr),
        .ID_Rs2_Addr     (ID_Rs2_Addr),
        .ID_Rd_Addr      (ID_Rd_Addr),
        .ID_Funct7       (ID_Funct7_x),
        .ID_Funct3       (ID_Funct3_x),
        .ID_CSR_en       (ID_CSR_en),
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
        .EX_CSR_en       (EX_CSR_en)
    );

    CSR Control_State_Register (
        .clk          (clk),
        .rst_n        (rst_n),
        .CSR_en       (EX_CSR_en),
        .CSR_Addr     (EX_Imm[11:0]),
        // FIX (HFT Step 3): CSRRWI/CSRRSI/CSRRCI (funct3[2] = 1) use the 5-bit
        // rs1 field itself as the value (zimm), not the register it names.
        .CSR_W_Data   (EX_Funct3[2] ? {27'b0, EX_Rs1_Addr} : Src1_Data),
        .Funct3       (EX_Funct3),
        .CSR_R_Data   (CSR_R_Data),
        .freeze       (cache_stall),
        .instr_retired(instr_retired)
    );

    // =========================================================================
    // Divider (HFT Step 5). DIV/DIVU/REM/REMU sit in EX for exactly 34 cycles:
    // the divider starts on the first cycle (only once nothing else is freezing
    // the pipeline, so the costs simply add up), the whole pipeline freezes for
    // 33 cycles, and on the 34th the result goes out through EX_ALU_Result like
    // any ALU result (forwarding works as usual).
    // =========================================================================
    assign EX_is_div = (ALU_Ctrl_op == `ALU_CTRL_DIV)  || (ALU_Ctrl_op == `ALU_CTRL_DIVU) ||
                       (ALU_Ctrl_op == `ALU_CTRL_REM)  || (ALU_Ctrl_op == `ALU_CTRL_REMU);
    assign div_stall = EX_is_div && !div_done;

    generate
        if (DIV_KIND == 1) begin : g_div_r4
            div_r4 Divider (
                .clk      (clk),
                .rst_n    (rst_n),
                .start    (EX_is_div && !div_running && !other_freeze),
                .ack      (div_done && !other_freeze),
                .op       (EX_Funct3[1:0]),
                .dividend (Src1_Data),
                .divisor  (Src2_Data),
                .running  (div_running),
                .done     (div_done),
                .result   (div_result)
            );
        end else begin : g_div_r2
            div_unit Divider (
                .clk      (clk),
                .rst_n    (rst_n),
                .start    (EX_is_div && !div_running && !other_freeze),
                .ack      (div_done && !other_freeze),         // the divide leaves EX this cycle
                .op       (EX_Funct3[1:0]),
                .dividend (Src1_Data),
                .divisor  (Src2_Data),
                .running  (div_running),
                .done     (div_done),
                .result   (div_result)
            );
        end
    endgenerate

    ALU Arithmetic_Logic_Unit (
        .Src1        (Src1),
        .Src2        (Src2),
        .ALU_Ctrl_op (ALU_Ctrl_op),
        .ALU_Result  (ALU_Result)
    );

    ALU_Control ALU_Control_Unit (
        .ALU_op     (EX_ALU_op),
        .Funct3     (EX_Funct3),
        .Funct7     (EX_Funct7),
        .Mem_W_Strb (alu_ctrl_strb_unused),  // captured but overridden by aligned always-block
        .ALU_Ctrl_op(ALU_Ctrl_op)
    );

    BPU Branch_Processing_Unit (
        .Src1_Data   (Src1_Data),
        .Src2_Data   (Src2_Data),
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

    // MMIO read path (HFT Step 5: rewritten).
    // An MMIO load freezes the pipeline for exactly ONE cycle, once, to register the
    // device's data (keeps the device -> core path off the critical path):
    //   cycle 1: mmio_stall = 1, mmio_rd_data_r <= device data, mmio_got <= 1
    //   later  : mmio_got = 1, the load unit uses mmio_rd_data_r
    // mmio_got clears when the pipeline moves (a new instruction enters MEM).
    // The old version toggled a stall flag every cycle, so if something else (a
    // divide, ext_freeze) froze the pipeline while an MMIO load sat in MEM, the load
    // stalled again every other cycle and the exact cycle count came out 1 too high.
    // Found by tb_core check C8 (directed/div, random rand_005).
    // (This also covers the Step 1 fix: the registered data is only used by the
    // MMIO load it belongs to.)
    reg [31:0] mmio_rd_data_r;
    reg        mmio_got;

    always @(posedge clk) begin
        if (!rst_n) begin
            mmio_rd_data_r <= 32'h0;
            mmio_got       <= 1'b0;
        end else if (!cache_stall) begin
            mmio_got       <= 1'b0;                 // pipeline moves: next instruction in MEM
        end else if (mmio_ren && !mmio_got && !ext_freeze) begin
            mmio_rd_data_r <= mmio_rd_data;         // the one stall cycle: capture (Step 14: not
                                                    // while ext_freeze says "wait", e.g. the shared
                                                    // RAM's arbiter gave this cycle to another core)
            mmio_got       <= 1'b1;
        end
    end

    assign mmio_stall     = mmio_ren && !mmio_got;
    assign mmio_rd_strobe = mmio_stall && !ext_freeze;
    assign mmio_req       = mmio_en && (MEM_Mem_r ? !mmio_got : !div_stall);

    wire [31:0] ldu_mem_in = (mmio_en && mmio_got) ? mmio_rd_data_r : dmem_rdata;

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

endmodule
