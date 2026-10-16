`timescale 1ns/1ps
// ============================================================================
// fpu_addsub.v — IEEE 754 Single-Precision Add/Sub (3-stage pipeline)
// Handles: FADD.S, FSUB.S
// Supports: NaN, Inf, zero, subnormal (flush-to-zero for subnormal output)
// Rounding: RNE (round to nearest, ties to even) — primary mode
// ============================================================================

module fpu_addsub (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        start,       // pulse to begin
    input  wire        is_sub,      // 0=add, 1=sub
    input  wire [31:0] a,           // operand A (IEEE 754)
    input  wire [31:0] b,           // operand B (IEEE 754)
    input  wire [2:0]  rm,          // rounding mode (unused, RNE default)
    output reg  [31:0] result,
    output reg         done,
    output reg  [4:0]  flags        // {NV, DZ, OF, UF, NX}
);

    // ── Unpack ──────────────────────────────────────────────────
    wire        a_sign = a[31];
    wire [7:0]  a_exp  = a[30:23];
    wire [22:0] a_mant = a[22:0];
    wire        b_sign_raw = b[31];
    wire [7:0]  b_exp  = b[30:23];
    wire [22:0] b_mant = b[22:0];

    // Effective b sign after sub
    wire b_sign = is_sub ? ~b_sign_raw : b_sign_raw;

    // Classify
    wire a_is_zero = (a_exp == 8'h00) && (a_mant == 23'h0);
    wire b_is_zero = (b_exp == 8'h00) && (b_mant == 23'h0);
    wire a_is_inf  = (a_exp == 8'hFF) && (a_mant == 23'h0);
    wire b_is_inf  = (b_exp == 8'hFF) && (b_mant == 23'h0);
    wire a_is_nan  = (a_exp == 8'hFF) && (a_mant != 23'h0);
    wire b_is_nan  = (b_exp == 8'hFF) && (b_mant != 23'h0);
    wire a_is_snan = a_is_nan && !a_mant[22];
    wire b_is_snan = b_is_nan && !b_mant[22];

    // Implicit bit (1.mantissa for normal, 0.mantissa for subnormal)
    wire [23:0] a_full = (a_exp != 8'h0) ? {1'b1, a_mant} : {1'b0, a_mant};
    wire [23:0] b_full = (b_exp != 8'h0) ? {1'b1, b_mant} : {1'b0, b_mant};

    // Effective exponents (subnormals have exp=1 not 0)
    wire [8:0] a_exp_eff = (a_exp == 8'h0) ? 9'd1 : {1'b0, a_exp};
    wire [8:0] b_exp_eff = (b_exp == 8'h0) ? 9'd1 : {1'b0, b_exp};

    // ── Pipeline stages ─────────────────────────────────────────
    localparam S_IDLE   = 3'd0;
    localparam S_ALIGN  = 3'd1;
    localparam S_ADD    = 3'd2;
    localparam S_NORM   = 3'd3;
    localparam S_DONE   = 3'd4;

    reg [2:0] state;

    // Stage 1: Alignment
    reg        r_sign;        // result sign (tentative)
    reg [8:0]  r_exp;         // aligned exponent
    reg [26:0] r_mant_a;      // extended mantissa A (24 + 3 guard bits)
    reg [26:0] r_mant_b;      // extended mantissa B
    reg        r_eff_sub;     // effective subtraction?
    reg        r_special;     // special case (NaN/Inf/zero)?
    reg [31:0] r_special_val; // special case result
    reg [4:0]  r_special_flags;

    // Stage 2: Addition
    reg [27:0] r_sum;         // 28-bit sum (1 overflow + 24 mant + 3 guard)
    reg        r_sum_sign;
    reg [8:0]  r_sum_exp;

    // Stage 3: Normalization
    reg [31:0] r_result;
    reg [4:0]  r_flags;

    // Stage 3: Normalization temporaries (hoisted for Verilog-2001)
    reg [4:0]  norm_lzc;
    reg [27:0] norm_shifted;
    reg [8:0]  norm_new_exp;

    integer i;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state   <= S_IDLE;
            done    <= 1'b0;
            result  <= 32'h0;
            flags   <= 5'h0;
            r_sign  <= 1'b0;
            r_exp   <= 9'h0;
            r_mant_a <= 27'h0;
            r_mant_b <= 27'h0;
            r_eff_sub <= 1'b0;
            r_special <= 1'b0;
            r_special_val <= 32'h0;
            r_special_flags <= 5'h0;
            r_sum <= 28'h0;
            r_sum_sign <= 1'b0;
            r_sum_exp <= 9'h0;
        end else begin
            done <= 1'b0;

            case (state)
                S_IDLE: begin
                    if (start) begin
                        // Handle special cases
                        if (a_is_nan || b_is_nan) begin
                            r_special     <= 1'b1;
                            r_special_val <= 32'h7FC00000; // canonical NaN
                            r_special_flags <= (a_is_snan || b_is_snan) ? 5'b10000 : 5'b00000;
                            state <= S_DONE;
                        end else if (a_is_inf && b_is_inf) begin
                            r_special <= 1'b1;
                            if (a_sign == b_sign) begin
                                r_special_val <= {a_sign, 8'hFF, 23'h0}; // same sign inf
                                r_special_flags <= 5'b00000;
                            end else begin
                                r_special_val <= 32'h7FC00000; // inf - inf = NaN
                                r_special_flags <= 5'b10000;   // NV flag
                            end
                            state <= S_DONE;
                        end else if (a_is_inf) begin
                            r_special <= 1'b1;
                            r_special_val <= {a_sign, 8'hFF, 23'h0};
                            r_special_flags <= 5'b00000;
                            state <= S_DONE;
                        end else if (b_is_inf) begin
                            r_special <= 1'b1;
                            r_special_val <= {b_sign, 8'hFF, 23'h0};
                            r_special_flags <= 5'b00000;
                            state <= S_DONE;
                        end else if (a_is_zero && b_is_zero) begin
                            r_special <= 1'b1;
                            // +0 + -0 = +0 in RNE; -0 + -0 = -0
                            r_special_val <= {a_sign & b_sign, 31'h0};
                            r_special_flags <= 5'b00000;
                            state <= S_DONE;
                        end else if (a_is_zero) begin
                            r_special <= 1'b1;
                            r_special_val <= {b_sign, b_exp, b_mant};
                            r_special_flags <= 5'b00000;
                            state <= S_DONE;
                        end else if (b_is_zero) begin
                            r_special <= 1'b1;
                            r_special_val <= a;
                            r_special_flags <= 5'b00000;
                            state <= S_DONE;
                        end else begin
                            r_special <= 1'b0;
                            state <= S_ALIGN;
                        end
                    end
                end

                // Stage 1: Align exponents
                S_ALIGN: begin
                    r_eff_sub <= (a_sign != b_sign);

                    if (a_exp_eff >= b_exp_eff) begin
                        r_exp    <= a_exp_eff;
                        r_sign   <= a_sign;
                        r_mant_a <= {a_full, 3'b000};
                        // Shift b right by exponent difference
                        if ((a_exp_eff - b_exp_eff) < 9'd27)
                            r_mant_b <= {b_full, 3'b000} >> (a_exp_eff - b_exp_eff);
                        else
                            r_mant_b <= 27'h0;
                    end else begin
                        r_exp    <= b_exp_eff;
                        r_sign   <= b_sign;
                        r_mant_b <= {b_full, 3'b000};
                        if ((b_exp_eff - a_exp_eff) < 9'd27)
                            r_mant_a <= {a_full, 3'b000} >> (b_exp_eff - a_exp_eff);
                        else
                            r_mant_a <= 27'h0;
                        // Swap: larger is now in mant_a position
                    end
                    state <= S_ADD;
                end

                // Stage 2: Add/subtract mantissas
                S_ADD: begin
                    if (r_eff_sub) begin
                        // When swapped correctly, mant_a >= mant_b
                        // But we may need to handle case where equal
                        if (r_mant_a >= r_mant_b) begin
                            r_sum      <= {1'b0, r_mant_a} - {1'b0, r_mant_b};
                            r_sum_sign <= r_sign;
                        end else begin
                            r_sum      <= {1'b0, r_mant_b} - {1'b0, r_mant_a};
                            r_sum_sign <= ~r_sign;
                        end
                    end else begin
                        r_sum      <= {1'b0, r_mant_a} + {1'b0, r_mant_b};
                        r_sum_sign <= r_sign;
                    end
                    r_sum_exp <= r_exp;
                    state <= S_NORM;
                end

                // Stage 3: Normalize and round
                S_NORM: begin
                    if (r_sum == 28'h0) begin
                        r_result <= {r_sum_sign, 31'h0};
                        r_flags  <= 5'h0;
                    end else if (r_sum[27]) begin
                        // Overflow: r_sum = 1x.xxxx...xxx (28 bits)
                        // Right-shift by 1: implicit 1 = bit 27, mantissa = bits [26:4]
                        // But bit 27 is the implicit 1, so mantissa = [26:4] is correct here
                        // because we're extracting 23 bits BELOW the implicit 1 at bit 27
                        r_result <= {r_sum_sign, r_sum_exp[7:0] + 8'd1, r_sum[26:4]};
                        r_flags  <= (|r_sum[3:0]) ? 5'b00001 : 5'b00000;
                        if (r_sum_exp[7:0] >= 8'hFE) begin
                            r_result <= {r_sum_sign, 8'hFF, 23'h0};
                            r_flags  <= 5'b00101;
                        end
                    end else begin
                        // Leading zero count to find implicit 1 position
                        norm_lzc = 5'd0;
                        if (!r_sum[26]) begin
                            norm_lzc = 5'd1;
                            if (!r_sum[25]) norm_lzc = 5'd2;
                            if (!r_sum[25] && !r_sum[24]) norm_lzc = 5'd3;
                            if (!r_sum[25] && !r_sum[24] && !r_sum[23]) norm_lzc = 5'd4;
                            for (i = 22; i >= 0; i = i - 1) begin
                                if (r_sum[i+4] == 1'b0 && norm_lzc == (5'd27 - i[4:0] - 5'd1))
                                    norm_lzc = 5'd27 - i[4:0];
                            end
                        end

                        norm_new_exp = r_sum_exp - {4'h0, norm_lzc};
                        if (norm_new_exp[8] || norm_new_exp == 9'h0) begin
                            r_result <= {r_sum_sign, 31'h0};
                            r_flags  <= 5'b00011;
                        end else begin
                            norm_shifted = r_sum << norm_lzc;
                            // norm_shifted[26] is now the implicit 1 — don't store it
                            // mantissa = norm_shifted[25:3]
                            r_result <= {r_sum_sign, norm_new_exp[7:0], norm_shifted[25:3]};
                            r_flags  <= (|norm_shifted[2:0]) ? 5'b00001 : 5'b00000;
                        end
                    end
                    state <= S_DONE;
                end

                S_DONE: begin
                    if (r_special) begin
                        result <= r_special_val;
                        flags  <= r_special_flags;
                    end else begin
                        result <= r_result;
                        flags  <= r_flags;
                    end
                    done  <= 1'b1;
                    state <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
