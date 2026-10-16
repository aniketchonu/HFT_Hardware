`timescale 1ns/1ps
// ============================================================================
// fpu_mul.v — IEEE 754 Single-Precision Multiplier (3-stage pipeline)
// Handles: FMUL.S
// Uses DSP48E1 for 24×24 mantissa multiply
// ============================================================================

module fpu_mul (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        start,
    input  wire [31:0] a,
    input  wire [31:0] b,
    input  wire [2:0]  rm,
    output reg  [31:0] result,
    output reg         done,
    output reg  [4:0]  flags
);

    // Unpack
    wire        a_sign = a[31];
    wire [7:0]  a_exp  = a[30:23];
    wire [22:0] a_mant = a[22:0];
    wire        b_sign = b[31];
    wire [7:0]  b_exp  = b[30:23];
    wire [22:0] b_mant = b[22:0];

    wire r_sign = a_sign ^ b_sign;

    // Classify
    wire a_is_zero = (a_exp == 8'h0) && (a_mant == 23'h0);
    wire b_is_zero = (b_exp == 8'h0) && (b_mant == 23'h0);
    wire a_is_inf  = (a_exp == 8'hFF) && (a_mant == 23'h0);
    wire b_is_inf  = (b_exp == 8'hFF) && (b_mant == 23'h0);
    wire a_is_nan  = (a_exp == 8'hFF) && (a_mant != 23'h0);
    wire b_is_nan  = (b_exp == 8'hFF) && (b_mant != 23'h0);
    wire a_is_snan = a_is_nan && !a_mant[22];
    wire b_is_snan = b_is_nan && !b_mant[22];

    // Implicit bits
    wire [23:0] a_full = (a_exp != 8'h0) ? {1'b1, a_mant} : {1'b0, a_mant};
    wire [23:0] b_full = (b_exp != 8'h0) ? {1'b1, b_mant} : {1'b0, b_mant};

    // FSM
    localparam S_IDLE = 2'd0;
    localparam S_MUL  = 2'd1;
    localparam S_NORM = 2'd2;
    localparam S_DONE = 2'd3;

    reg [1:0]  state;
    reg [47:0] product;     // 24×24 = 48 bits
    reg [9:0]  prod_exp;    // biased exponent sum (can overflow)
    reg        prod_sign;
    reg        special;
    reg [31:0] special_val;
    reg [4:0]  special_flags;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state        <= S_IDLE;
            done         <= 1'b0;
            result       <= 32'h0;
            flags        <= 5'h0;
            product      <= 48'h0;
            prod_exp     <= 10'h0;
            prod_sign    <= 1'b0;
            special      <= 1'b0;
            special_val  <= 32'h0;
            special_flags <= 5'h0;
        end else begin
            done <= 1'b0;

            case (state)
                S_IDLE: begin
                    if (start) begin
                        prod_sign <= r_sign;

                        // Special cases
                        if (a_is_nan || b_is_nan) begin
                            special      <= 1'b1;
                            special_val  <= 32'h7FC00000;
                            special_flags <= (a_is_snan || b_is_snan) ? 5'b10000 : 5'b00000;
                            state <= S_DONE;
                        end else if ((a_is_inf && b_is_zero) || (b_is_inf && a_is_zero)) begin
                            special      <= 1'b1;
                            special_val  <= 32'h7FC00000; // 0 × inf = NaN
                            special_flags <= 5'b10000;     // NV
                            state <= S_DONE;
                        end else if (a_is_inf || b_is_inf) begin
                            special      <= 1'b1;
                            special_val  <= {r_sign, 8'hFF, 23'h0};
                            special_flags <= 5'b00000;
                            state <= S_DONE;
                        end else if (a_is_zero || b_is_zero) begin
                            special      <= 1'b1;
                            special_val  <= {r_sign, 31'h0};
                            special_flags <= 5'b00000;
                            state <= S_DONE;
                        end else begin
                            special <= 1'b0;
                            state   <= S_MUL;
                        end
                    end
                end

                S_MUL: begin
                    // 24×24 multiply (synthesizes to DSP48E1)
                    product  <= a_full * b_full;
                    // Exponent: ea + eb - bias(127)
                    prod_exp <= {2'b0, a_exp} + {2'b0, b_exp} - 10'd127;
                    state    <= S_NORM;
                end

                S_NORM: begin
                    // product is 48 bits: bit47 = overflow (1.x × 1.x can be 1x.xxx)
                    // Normal product: product[47] set means 1x.xxx (shift right 1)
                    //                 product[46] set means 01.xxx (no shift)
                    if (product[47]) begin
                        // Normalize: shift right 1, increment exponent
                        if (prod_exp + 10'd1 >= 10'd255) begin
                            // Overflow → infinity
                            result <= {prod_sign, 8'hFF, 23'h0};
                            flags  <= 5'b00101; // OF + NX
                        end else begin
                            result <= {prod_sign, prod_exp[7:0] + 8'd1, product[46:24]};
                            flags  <= (|product[23:0]) ? 5'b00001 : 5'b00000;
                        end
                    end else begin
                        if (prod_exp[9] || prod_exp == 10'd0) begin
                            // Underflow → zero
                            result <= {prod_sign, 31'h0};
                            flags  <= 5'b00011; // UF + NX
                        end else if (prod_exp >= 10'd255) begin
                            result <= {prod_sign, 8'hFF, 23'h0};
                            flags  <= 5'b00101;
                        end else begin
                            result <= {prod_sign, prod_exp[7:0], product[45:23]};
                            flags  <= (|product[22:0]) ? 5'b00001 : 5'b00000;
                        end
                    end
                    state <= S_DONE;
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
