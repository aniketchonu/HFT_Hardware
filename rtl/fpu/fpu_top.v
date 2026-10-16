`timescale 1ns/1ps
// ============================================================================
// fpu_top.v — FPU Top-Level Mux
// Routes to correct sub-unit per fpu_op. Outputs:
//   fpu_result    → to fregfile (float result)
//   fpu_int_result → to RF (integer result for FMV/FCVT/FCMP)
//   fpu_done      → ready signal
//   fpu_flags[4:0] → {NV, DZ, OF, UF, NX}
// ============================================================================

module fpu_top (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        fpu_en,       // FPU operation enable
    input  wire [4:0]  fpu_op,       // operation select
    input  wire [2:0]  fpu_rm,       // rounding mode
    input  wire [31:0] fpu_rs1,      // operand 1 (from fregfile or RF)
    input  wire [31:0] fpu_rs2,      // operand 2
    input  wire [31:0] fpu_rs3,      // operand 3 (for FMADD — not implemented)
    output wire [31:0] fpu_result,   // float result → fregfile
    output wire [31:0] fpu_int_result, // int result → RF (for FMV.X.W, FCVT.W.S, FEQ etc.)
    output wire        fpu_done,     // operation complete
    output wire [4:0]  fpu_flags,    // exception flags
    output wire        fpu_to_int    // 1 = result goes to integer RF, not fregfile
);

    // ── Operation encoding ──────────────────────────────────────
    // Matches funct5 field of F-extension instructions
    localparam FPU_FADD   = 5'd0;
    localparam FPU_FSUB   = 5'd1;
    localparam FPU_FMUL   = 5'd2;
    localparam FPU_FDIV   = 5'd3;
    localparam FPU_FSQRT  = 5'd4;
    localparam FPU_FSGNJ  = 5'd5;  // FSGNJ/FSGNJN/FSGNJX (selected by rm)
    localparam FPU_FMIN   = 5'd6;  // FMIN/FMAX (selected by rm)
    localparam FPU_FCVTWS = 5'd7;  // FCVT.W.S / FCVT.WU.S (selected by rs2[0])
    localparam FPU_FCVTSW = 5'd8;  // FCVT.S.W / FCVT.S.WU (selected by rs2[0])
    localparam FPU_FMVXW  = 5'd9;  // FMV.X.W / FCLASS.S (selected by rm)
    localparam FPU_FMVWX  = 5'd10; // FMV.W.X
    localparam FPU_FEQ    = 5'd11; // FEQ/FLT/FLE (selected by rm)

    // ── Sub-unit start signals ──────────────────────────────────
    reg addsub_start, mul_start, div_start, sqrt_start;

    // ── Sub-unit outputs ────────────────────────────────────────
    wire [31:0] addsub_result, mul_result, div_result, sqrt_result;
    wire [31:0] cmp_result, cvt_result;
    wire        addsub_done, mul_done, div_done, sqrt_done;
    wire [4:0]  addsub_flags, mul_flags, div_flags, sqrt_flags;
    wire [4:0]  cmp_flags, cvt_flags;

    // ── Sign injection (combinational) ──────────────────────────
    reg [31:0] sgnj_result;
    always @(*) begin
        case (fpu_rm)
            3'b000: sgnj_result = {fpu_rs2[31], fpu_rs1[30:0]};           // FSGNJ
            3'b001: sgnj_result = {~fpu_rs2[31], fpu_rs1[30:0]};          // FSGNJN
            3'b010: sgnj_result = {fpu_rs1[31] ^ fpu_rs2[31], fpu_rs1[30:0]}; // FSGNJX
            default: sgnj_result = fpu_rs1;
        endcase
    end

    // ── CMP operation select ────────────────────────────────────
    wire [2:0] cmp_op;
    assign cmp_op = (fpu_op == FPU_FEQ) ?
                    ((fpu_rm == 3'b010) ? 3'd0 :  // FEQ
                     (fpu_rm == 3'b001) ? 3'd1 :  // FLT
                                          3'd2) : // FLE
                    (fpu_op == FPU_FMIN) ?
                    ((fpu_rm == 3'b000) ? 3'd3 :  // FMIN
                                          3'd4) : // FMAX
                    3'd0;

    // ── CVT operation select ────────────────────────────────────
    wire [2:0] cvt_op;
    assign cvt_op = (fpu_op == FPU_FCVTWS) ? (fpu_rs2[0] ? 3'd1 : 3'd0) : // W.S or WU.S
                    (fpu_op == FPU_FCVTSW) ? (fpu_rs2[0] ? 3'd3 : 3'd2) : // S.W or S.WU
                    (fpu_op == FPU_FMVXW)  ? ((fpu_rm == 3'b001) ? 3'd6 : 3'd4) : // FCLASS or FMV.X.W
                    (fpu_op == FPU_FMVWX)  ? 3'd5 :                        // FMV.W.X
                    3'd0;

    // ── Start logic ─────────────────────────────────────────────
    // Pulse starts on fpu_en rising edge (or when op dispatched in EX stage)
    reg fpu_en_prev;
    wire fpu_start = fpu_en && !fpu_en_prev;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fpu_en_prev  <= 1'b0;
            addsub_start <= 1'b0;
            mul_start    <= 1'b0;
            div_start    <= 1'b0;
            sqrt_start   <= 1'b0;
        end else begin
            fpu_en_prev  <= fpu_en;
            addsub_start <= 1'b0;
            mul_start    <= 1'b0;
            div_start    <= 1'b0;
            sqrt_start   <= 1'b0;

            if (fpu_start) begin
                case (fpu_op)
                    FPU_FADD, FPU_FSUB: addsub_start <= 1'b1;
                    FPU_FMUL:           mul_start    <= 1'b1;
                    FPU_FDIV:           div_start    <= 1'b1;
                    FPU_FSQRT:          sqrt_start   <= 1'b1;
                    default: ;  // Combinational ops don't need start
                endcase
            end
        end
    end

    // ── Sub-unit instantiations ─────────────────────────────────
    fpu_addsub u_addsub (
        .clk    (clk),
        .rst_n  (rst_n),
        .start  (addsub_start),
        .is_sub (fpu_op == FPU_FSUB),
        .a      (fpu_rs1),
        .b      (fpu_rs2),
        .rm     (fpu_rm),
        .result (addsub_result),
        .done   (addsub_done),
        .flags  (addsub_flags)
    );

    fpu_mul u_mul (
        .clk    (clk),
        .rst_n  (rst_n),
        .start  (mul_start),
        .a      (fpu_rs1),
        .b      (fpu_rs2),
        .rm     (fpu_rm),
        .result (mul_result),
        .done   (mul_done),
        .flags  (mul_flags)
    );

    fpu_div u_div (
        .clk    (clk),
        .rst_n  (rst_n),
        .start  (div_start),
        .a      (fpu_rs1),
        .b      (fpu_rs2),
        .rm     (fpu_rm),
        .result (div_result),
        .done   (div_done),
        .flags  (div_flags)
    );

    fpu_sqrt u_sqrt (
        .clk    (clk),
        .rst_n  (rst_n),
        .start  (sqrt_start),
        .a      (fpu_rs1),
        .rm     (fpu_rm),
        .result (sqrt_result),
        .done   (sqrt_done),
        .flags  (sqrt_flags)
    );

    fpu_cmp u_cmp (
        .a      (fpu_rs1),
        .b      (fpu_rs2),
        .op     (cmp_op),
        .result (cmp_result),
        .flags  (cmp_flags)
    );

    fpu_cvt u_cvt (
        .a      (fpu_rs1),
        .op     (cvt_op),
        .rm     (fpu_rm),
        .result (cvt_result),
        .flags  (cvt_flags)
    );

    // ── Output mux ──────────────────────────────────────────────
    reg [31:0] r_result;
    reg [31:0] r_int_result;
    reg        r_done;
    reg [4:0]  r_flags;
    reg        r_to_int;

    always @(*) begin
        r_result     = 32'h0;
        r_int_result = 32'h0;
        r_done       = 1'b0;
        r_flags      = 5'h0;
        r_to_int     = 1'b0;

        case (fpu_op)
            FPU_FADD, FPU_FSUB: begin
                r_result = addsub_result;
                r_done   = addsub_done;
                r_flags  = addsub_flags;
            end
            FPU_FMUL: begin
                r_result = mul_result;
                r_done   = mul_done;
                r_flags  = mul_flags;
            end
            FPU_FDIV: begin
                r_result = div_result;
                r_done   = div_done;
                r_flags  = div_flags;
            end
            FPU_FSQRT: begin
                r_result = sqrt_result;
                r_done   = sqrt_done;
                r_flags  = sqrt_flags;
            end
            FPU_FSGNJ: begin
                r_result = sgnj_result;
                r_done   = fpu_en;  // combinational, always ready
            end
            FPU_FMIN: begin
                r_result = cmp_result;
                r_done   = fpu_en;
                r_flags  = cmp_flags;
            end
            FPU_FEQ: begin
                r_int_result = cmp_result;
                r_done       = fpu_en;
                r_flags      = cmp_flags;
                r_to_int     = 1'b1;
            end
            FPU_FCVTWS: begin
                r_int_result = cvt_result;
                r_done       = fpu_en;
                r_flags      = cvt_flags;
                r_to_int     = 1'b1;
            end
            FPU_FCVTSW: begin
                r_result = cvt_result;
                r_done   = fpu_en;
                r_flags  = cvt_flags;
            end
            FPU_FMVXW: begin
                r_int_result = cvt_result;
                r_done       = fpu_en;
                r_flags      = cvt_flags;
                r_to_int     = 1'b1;
            end
            FPU_FMVWX: begin
                r_result = cvt_result;
                r_done   = fpu_en;
            end
            default: begin
                r_done = fpu_en;
            end
        endcase
    end

    assign fpu_result     = r_result;
    assign fpu_int_result = r_int_result;
    assign fpu_done       = r_done;
    assign fpu_flags      = r_flags;
    assign fpu_to_int     = r_to_int;

endmodule
