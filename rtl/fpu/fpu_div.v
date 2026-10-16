`timescale 1ns/1ps
// ============================================================================
// fpu_div.v — IEEE 754 Single-Precision Divider (24-cycle iterative)
// Non-restoring division algorithm for mantissa
// ============================================================================

module fpu_div (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        start,
    input  wire [31:0] a,           // dividend
    input  wire [31:0] b,           // divisor
    input  wire [2:0]  rm,
    output reg  [31:0] result,
    output reg         done,
    output reg  [4:0]  flags
);

    // Unpack
    wire        a_sign = a[31], b_sign = b[31];
    wire [7:0]  a_exp = a[30:23], b_exp = b[30:23];
    wire [22:0] a_mant = a[22:0], b_mant = b[22:0];
    wire        r_sign = a_sign ^ b_sign;

    // Classify
    wire a_is_zero = (a_exp == 8'h0) && (a_mant == 23'h0);
    wire b_is_zero = (b_exp == 8'h0) && (b_mant == 23'h0);
    wire a_is_inf  = (a_exp == 8'hFF) && (a_mant == 23'h0);
    wire b_is_inf  = (b_exp == 8'hFF) && (b_mant == 23'h0);
    wire a_is_nan  = (a_exp == 8'hFF) && (a_mant != 23'h0);
    wire b_is_nan  = (b_exp == 8'hFF) && (b_mant != 23'h0);

    wire [23:0] a_full = (a_exp != 8'h0) ? {1'b1, a_mant} : {1'b0, a_mant};
    wire [23:0] b_full = (b_exp != 8'h0) ? {1'b1, b_mant} : {1'b0, b_mant};

    // FSM
    localparam S_IDLE = 2'd0;
    localparam S_DIV  = 2'd1;
    localparam S_NORM = 2'd2;
    localparam S_DONE = 2'd3;

    reg [1:0]  state;
    reg [4:0]  iter;          // iteration counter (0..24)
    reg [24:0] remainder;     // 25-bit remainder
    reg [24:0] quotient;      // 25-bit quotient (24 mantissa + 1 guard)
    reg [23:0] divisor_reg;
    reg [9:0]  div_exp;
    reg        div_sign;
    reg        special;
    reg [31:0] special_val;
    reg [4:0]  special_flags;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state        <= S_IDLE;
            done         <= 1'b0;
            result       <= 32'h0;
            flags        <= 5'h0;
            iter         <= 5'h0;
            remainder    <= 25'h0;
            quotient     <= 25'h0;
            divisor_reg  <= 24'h0;
            div_exp      <= 10'h0;
            div_sign     <= 1'b0;
            special      <= 1'b0;
            special_val  <= 32'h0;
            special_flags <= 5'h0;
        end else begin
            done <= 1'b0;

            case (state)
                S_IDLE: begin
                    if (start) begin
                        div_sign <= r_sign;

                        if (a_is_nan || b_is_nan) begin
                            special <= 1'b1;
                            special_val <= 32'h7FC00000;
                            special_flags <= 5'b10000;
                            state <= S_DONE;
                        end else if (a_is_inf && b_is_inf) begin
                            special <= 1'b1;
                            special_val <= 32'h7FC00000;
                            special_flags <= 5'b10000;
                            state <= S_DONE;
                        end else if (a_is_inf) begin
                            special <= 1'b1;
                            special_val <= {r_sign, 8'hFF, 23'h0};
                            special_flags <= 5'b00000;
                            state <= S_DONE;
                        end else if (b_is_zero) begin
                            special <= 1'b1;
                            if (a_is_zero) begin
                                special_val <= 32'h7FC00000; // 0/0 = NaN
                                special_flags <= 5'b10000;
                            end else begin
                                special_val <= {r_sign, 8'hFF, 23'h0}; // x/0 = Inf
                                special_flags <= 5'b01000; // DZ
                            end
                            state <= S_DONE;
                        end else if (a_is_zero || b_is_inf) begin
                            special <= 1'b1;
                            special_val <= {r_sign, 31'h0};
                            special_flags <= 5'b00000;
                            state <= S_DONE;
                        end else begin
                            special     <= 1'b0;
                            divisor_reg <= b_full;
                            remainder   <= {1'b0, a_full};
                            quotient    <= 25'h0;
                            iter        <= 5'd0;
                            div_exp     <= {2'b0, a_exp} - {2'b0, b_exp} + 10'd127;
                            state       <= S_DIV;
                        end
                    end
                end

                S_DIV: begin
                    // Non-restoring division step
                    if (remainder >= {1'b0, divisor_reg}) begin
                        remainder <= (remainder - {1'b0, divisor_reg}) << 1;
                        quotient  <= {quotient[23:0], 1'b1};
                    end else begin
                        remainder <= remainder << 1;
                        quotient  <= {quotient[23:0], 1'b0};
                    end

                    if (iter == 5'd24) begin
                        state <= S_NORM;
                    end else begin
                        iter <= iter + 5'd1;
                    end
                end

                S_NORM: begin
                    // quotient[24:1] is the 24-bit result, quotient[0] is guard
                    if (quotient[24]) begin
                        // Already normalized (1.xxx)
                        if (div_exp >= 10'd255) begin
                            result <= {div_sign, 8'hFF, 23'h0};
                            flags  <= 5'b00101;
                        end else if (div_exp[9] || div_exp == 10'd0) begin
                            result <= {div_sign, 31'h0};
                            flags  <= 5'b00011;
                        end else begin
                            result <= {div_sign, div_exp[7:0], quotient[23:1]};
                            flags  <= (quotient[0] || |remainder) ? 5'b00001 : 5'b00000;
                        end
                    end else begin
                        // Shift left to normalize
                        if (div_exp <= 10'd1) begin
                            result <= {div_sign, 31'h0};
                            flags  <= 5'b00011;
                        end else begin
                            result <= {div_sign, div_exp[7:0] - 8'd1, quotient[22:0]};
                            flags  <= (|remainder) ? 5'b00001 : 5'b00000;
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
