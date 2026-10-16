`timescale 1ns/1ps
// ============================================================================
// fpu_sqrt.v — IEEE 754 Single-Precision Square Root
// Non-restoring digit-recurrence, 26 iterations for 24-bit precision + guard
// ============================================================================

module fpu_sqrt (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        start,
    input  wire [31:0] a,
    input  wire [2:0]  rm,
    output reg  [31:0] result,
    output reg         done,
    output reg  [4:0]  flags
);

    wire        a_sign = a[31];
    wire [7:0]  a_exp  = a[30:23];
    wire [22:0] a_mant = a[22:0];

    wire a_is_zero = (a_exp == 8'h0) && (a_mant == 23'h0);
    wire a_is_inf  = (a_exp == 8'hFF) && (a_mant == 23'h0);
    wire a_is_nan  = (a_exp == 8'hFF) && (a_mant != 23'h0);

    localparam S_IDLE = 2'd0;
    localparam S_SQRT = 2'd1;
    localparam S_DONE = 2'd2;

    reg [1:0]  state;
    reg [4:0]  iter;           // 0..25
    reg [8:0]  res_exp;        // 9-bit to avoid overflow
    reg        special;
    reg [31:0] special_val;
    reg [4:0]  special_flags;

    // Digit-recurrence state
    reg [51:0] D;              // radicand (shifted mantissa), 52 bits
    reg [25:0] Q;              // quotient (root), 26 bits
    reg [51:0] R;              // remainder, 52 bits

    // Temporaries
    reg [51:0] trial_sub;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state        <= S_IDLE;
            done         <= 1'b0;
            result       <= 32'h0;
            flags        <= 5'h0;
            iter         <= 5'h0;
            D            <= 52'h0;
            Q            <= 26'h0;
            R            <= 52'h0;
            res_exp      <= 9'h0;
            special      <= 1'b0;
            special_val  <= 32'h0;
            special_flags <= 5'h0;
        end else begin
            done <= 1'b0;

            case (state)
                S_IDLE: begin
                    if (start) begin
                        if (a_is_nan) begin
                            special <= 1'b1;
                            special_val <= 32'h7FC00000;
                            special_flags <= 5'b10000;
                            state <= S_DONE;
                        end else if (a_sign && !a_is_zero) begin
                            special <= 1'b1;
                            special_val <= 32'h7FC00000;
                            special_flags <= 5'b10000;
                            state <= S_DONE;
                        end else if (a_is_zero) begin
                            special <= 1'b1;
                            special_val <= {a_sign, 31'h0};
                            special_flags <= 5'b00000;
                            state <= S_DONE;
                        end else if (a_is_inf) begin
                            special <= 1'b1;
                            special_val <= {1'b0, 8'hFF, 23'h0};
                            special_flags <= 5'b00000;
                            state <= S_DONE;
                        end else begin
                            special <= 1'b0;
                            // Square root radicand setup:
                            // IEEE 754: a = 1.mant × 2^(exp-127)
                            // sqrt(a) = sqrt(1.mant) × 2^((exp-127)/2)
                            //
                            // If (exp-127) is even: radicand = 01.mant (range [1,2))
                            //   result_exp = (exp-127)/2 + 127 = (exp+127)/2
                            // If (exp-127) is odd: radicand = 1.mant0 (range [2,4))
                            //   result_exp = (exp-128)/2 + 127 = (exp+126)/2
                            //
                            // (exp-127) even ↔ exp is odd (since 127 is odd)
                            // (exp-127) odd  ↔ exp is even

                            if (a_exp[0] == 1'b1) begin
                                // exp odd → unbiased even → radicand = 01.mant
                                // D positions: bits [51:50] are the first 2 bits brought in
                                // We want 01.mant... so: bit51=0, bit50=1, bits[49:27]=mant, rest=0
                                D <= {2'b01, a_mant, 27'h0};
                            end else begin
                                // exp even → unbiased odd → radicand = 1.mant0
                                // We want 1.mant0... so: bit51=1, bits[50:28]=mant, bit27=0, rest=0
                                D <= {1'b1, a_mant, 28'h0};
                            end

                            // Result exponent (use 9-bit to avoid overflow)
                            if (a_exp[0] == 1'b1) begin
                                // (exp + 127) / 2 — both odd, sum even, division exact
                                res_exp <= ({1'b0, a_exp} + 9'd127) >> 1;
                            end else begin
                                // (exp + 126) / 2 — both even, sum even
                                res_exp <= ({1'b0, a_exp} + 9'd126) >> 1;
                            end

                            Q <= 26'h0;
                            R <= 52'h0;
                            iter <= 5'd0;
                            state <= S_SQRT;
                        end
                    end
                end

                S_SQRT: begin
                    if (iter <= 5'd25) begin
                        // Restoring square root: shift R left by 2, bring in 2 bits from D
                        trial_sub = {R[49:0], D[51:50]};
                        D <= {D[49:0], 2'b00};
                        
                        if (trial_sub >= {Q, 2'b01}) begin
                            R <= trial_sub - {Q, 2'b01};
                            Q <= {Q[24:0], 1'b1};
                        end else begin
                            R <= trial_sub;
                            Q <= {Q[24:0], 1'b0};
                        end
                        iter <= iter + 5'd1;
                    end else begin
                        // iter == 26: Q is now final (26 valid bits)
                        // Q[25] is implicit 1, Q[24:2] is mantissa, Q[1:0] guard
                        if (Q[25]) begin
                            result <= {1'b0, res_exp[7:0], Q[24:2]};
                        end else if (Q[24]) begin
                            result <= {1'b0, res_exp[7:0] - 8'd1, Q[23:1]};
                        end else begin
                            result <= {1'b0, res_exp[7:0] - 8'd2, Q[22:0]};
                        end
                        flags <= (|R || |Q[1:0]) ? 5'b00001 : 5'b00000;
                        state <= S_DONE;
                    end
                end

                S_DONE: begin
                    if (special) begin
                        result <= special_val;
                        flags  <= special_flags;
                    end
                    done  <= 1'b1;
                    state <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
