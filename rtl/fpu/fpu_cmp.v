`timescale 1ns/1ps
// ============================================================================
// fpu_cmp.v — IEEE 754 Comparisons (combinational)
// Handles: FEQ.S, FLT.S, FLE.S, FMIN.S, FMAX.S
// NaN handling per RISC-V spec
// ============================================================================

module fpu_cmp (
    input  wire [31:0] a,
    input  wire [31:0] b,
    input  wire [2:0]  op,          // 0=FEQ, 1=FLT, 2=FLE, 3=FMIN, 4=FMAX
    output reg  [31:0] result,      // for FMIN/FMAX: float result; for FEQ/FLT/FLE: {31'h0, cmp}
    output reg  [4:0]  flags        // NV flag for signaling NaN
);

    wire        a_sign = a[31], b_sign = b[31];
    wire [7:0]  a_exp = a[30:23], b_exp = b[30:23];
    wire [22:0] a_mant = a[22:0], b_mant = b[22:0];

    wire a_is_nan  = (a_exp == 8'hFF) && (a_mant != 23'h0);
    wire b_is_nan  = (b_exp == 8'hFF) && (b_mant != 23'h0);
    wire a_is_snan = a_is_nan && !a_mant[22];
    wire b_is_snan = b_is_nan && !b_mant[22];
    wire either_nan = a_is_nan || b_is_nan;

    wire a_is_zero = (a_exp == 8'h0) && (a_mant == 23'h0);
    wire b_is_zero = (b_exp == 8'h0) && (b_mant == 23'h0);

    // Magnitude comparison (treat as unsigned, ignoring sign)
    wire a_mag_gt = ({a_exp, a_mant} > {b_exp, b_mant});
    wire a_mag_eq = ({a_exp, a_mant} == {b_exp, b_mant});

    // Full comparison accounting for sign
    // Both +0 and -0 are equal
    wire equal = (a_is_zero && b_is_zero) || (a == b);

    // a < b
    wire less_than;
    assign less_than = (a_sign && !b_sign) ? 1'b1 :       // neg < pos
                       (!a_sign && b_sign) ? 1'b0 :       // pos > neg
                       (a_sign && b_sign)  ? a_mag_gt :   // both neg: larger mag = smaller
                       /* both pos */        !a_mag_eq && !a_mag_gt;

    always @(*) begin
        result = 32'h0;
        flags  = 5'h0;

        case (op)
            3'd0: begin // FEQ.S
                if (either_nan) begin
                    result = 32'h0;  // NaN ≠ anything
                    flags  = (a_is_snan || b_is_snan) ? 5'b10000 : 5'b00000;
                end else begin
                    result = {31'h0, equal};
                end
            end

            3'd1: begin // FLT.S
                if (either_nan) begin
                    result = 32'h0;
                    flags  = 5'b10000; // NV for any NaN in FLT
                end else begin
                    result = {31'h0, less_than && !equal};
                end
            end

            3'd2: begin // FLE.S
                if (either_nan) begin
                    result = 32'h0;
                    flags  = 5'b10000; // NV for any NaN in FLE
                end else begin
                    result = {31'h0, less_than || equal};
                end
            end

            3'd3: begin // FMIN.S
                if (a_is_nan && b_is_nan) begin
                    result = 32'h7FC00000;
                    flags  = (a_is_snan || b_is_snan) ? 5'b10000 : 5'b00000;
                end else if (a_is_nan) begin
                    result = b;
                    flags  = a_is_snan ? 5'b10000 : 5'b00000;
                end else if (b_is_nan) begin
                    result = a;
                    flags  = b_is_snan ? 5'b10000 : 5'b00000;
                end else if (equal) begin
                    // -0 < +0 for min
                    result = (a_sign) ? a : b;
                end else begin
                    result = less_than ? a : b;
                end
            end

            3'd4: begin // FMAX.S
                if (a_is_nan && b_is_nan) begin
                    result = 32'h7FC00000;
                    flags  = (a_is_snan || b_is_snan) ? 5'b10000 : 5'b00000;
                end else if (a_is_nan) begin
                    result = b;
                    flags  = a_is_snan ? 5'b10000 : 5'b00000;
                end else if (b_is_nan) begin
                    result = a;
                    flags  = b_is_snan ? 5'b10000 : 5'b00000;
                end else if (equal) begin
                    // +0 > -0 for max
                    result = (a_sign) ? b : a;
                end else begin
                    result = less_than ? b : a;
                end
            end

            default: begin
                result = 32'h0;
                flags  = 5'h0;
            end
        endcase
    end

endmodule
