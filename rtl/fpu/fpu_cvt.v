`timescale 1ns/1ps
// ============================================================================
// fpu_cvt.v — Float↔Int Conversions, FMV, FCLASS (combinational)
// All reg declarations at module scope for Verilog-2001 compliance
// ============================================================================

module fpu_cvt (
    input  wire [31:0] a,
    input  wire [2:0]  op,
    input  wire [2:0]  rm,
    output reg  [31:0] result,
    output reg  [4:0]  flags
);

    localparam OP_FCVT_W_S  = 3'd0;
    localparam OP_FCVT_WU_S = 3'd1;
    localparam OP_FCVT_S_W  = 3'd2;
    localparam OP_FCVT_S_WU = 3'd3;
    localparam OP_FMV_X_W   = 3'd4;
    localparam OP_FMV_W_X   = 3'd5;
    localparam OP_FCLASS    = 3'd6;

    wire        f_sign = a[31];
    wire [7:0]  f_exp  = a[30:23];
    wire [22:0] f_mant = a[22:0];

    wire f_is_zero    = (f_exp == 8'h0) && (f_mant == 23'h0);
    wire f_is_subnorm = (f_exp == 8'h0) && (f_mant != 23'h0);
    wire f_is_inf     = (f_exp == 8'hFF) && (f_mant == 23'h0);
    wire f_is_nan     = (f_exp == 8'hFF) && (f_mant != 23'h0);
    wire f_is_snan    = f_is_nan && !f_mant[22];
    wire f_is_qnan    = f_is_nan && f_mant[22];

    wire signed [8:0] shift_amt = {1'b0, f_exp} - 9'd127;
    wire [23:0] full_mant = (f_exp != 8'h0) ? {1'b1, f_mant} : {1'b0, f_mant};

    wire signed [31:0] int_val = a;
    wire [31:0] uint_val = a;

    // Hoisted temporaries
    reg [31:0] cvt_int_result;
    reg        cvt_sign;
    reg [31:0] cvt_abs_val;
    reg [7:0]  cvt_exp_val;
    reg [4:0]  cvt_lead_pos;
    reg [31:0] cvt_shifted_mant;
    reg [31:0] cvt_val;

    integer i;

    always @(*) begin
        result = 32'h0;
        flags  = 5'h0;
        cvt_int_result = 32'h0;
        cvt_sign = 1'b0;
        cvt_abs_val = 32'h0;
        cvt_exp_val = 8'h0;
        cvt_lead_pos = 5'h0;
        cvt_shifted_mant = 32'h0;
        cvt_val = 32'h0;

        case (op)
            OP_FCVT_W_S: begin
                if (f_is_nan || f_is_inf) begin
                    result = f_is_nan ? 32'h7FFFFFFF :
                             (f_sign ? 32'h80000000 : 32'h7FFFFFFF);
                    flags = 5'b10000;
                end else if (f_is_zero) begin
                    result = 32'h0;
                end else begin
                    if (shift_amt < 0) begin
                        result = 32'h0;
                        flags = 5'b00001;
                    end else if (shift_amt >= 31) begin
                        result = f_sign ? 32'h80000000 : 32'h7FFFFFFF;
                        flags = 5'b10000;
                    end else begin
                        if (shift_amt >= 23)
                            cvt_int_result = {8'h0, full_mant} << (shift_amt - 23);
                        else
                            cvt_int_result = {8'h0, full_mant} >> (23 - shift_amt);

                        if (shift_amt < 23 && (full_mant << (shift_amt + 9)) != 0)
                            flags = 5'b00001;

                        if (f_sign) begin
                            result = ~cvt_int_result + 32'd1;
                            if (cvt_int_result > 32'h80000000) begin
                                result = 32'h80000000;
                                flags = 5'b10000;
                            end
                        end else begin
                            result = cvt_int_result;
                        end
                    end
                end
            end

            OP_FCVT_WU_S: begin
                if (f_is_nan || (f_is_inf && !f_sign)) begin
                    result = 32'hFFFFFFFF;
                    flags = 5'b10000;
                end else if (f_sign && !f_is_zero) begin
                    result = 32'h0;
                    flags = 5'b10000;
                end else if (f_is_zero) begin
                    result = 32'h0;
                end else if (f_is_inf) begin
                    result = 32'h0;
                    flags = 5'b10000;
                end else begin
                    if (shift_amt < 0) begin
                        result = 32'h0;
                        flags = 5'b00001;
                    end else if (shift_amt >= 32) begin
                        result = 32'hFFFFFFFF;
                        flags = 5'b10000;
                    end else begin
                        if (shift_amt >= 23)
                            result = {8'h0, full_mant} << (shift_amt - 23);
                        else begin
                            result = {8'h0, full_mant} >> (23 - shift_amt);
                            if ((full_mant << (shift_amt + 9)) != 0)
                                flags = 5'b00001;
                        end
                    end
                end
            end

            OP_FCVT_S_W: begin
                if (int_val == 0) begin
                    result = 32'h0;
                end else begin
                    cvt_sign = int_val[31];
                    cvt_abs_val = cvt_sign ? (~int_val + 32'd1) : int_val;

                    cvt_lead_pos = 5'd0;
                    for (i = 31; i >= 0; i = i - 1) begin
                        if (cvt_abs_val[i] && cvt_lead_pos == 5'd0)
                            cvt_lead_pos = i[4:0];
                    end
                    if (cvt_abs_val == 32'd1) cvt_lead_pos = 5'd0;

                    cvt_exp_val = 8'd127 + {3'h0, cvt_lead_pos};

                    if (cvt_lead_pos >= 5'd23) begin
                        cvt_shifted_mant = cvt_abs_val >> (cvt_lead_pos - 5'd23);
                        result = {cvt_sign, cvt_exp_val, cvt_shifted_mant[22:0]};
                        if (cvt_lead_pos > 5'd23) begin
                            if ((cvt_abs_val << (6'd32 - {1'b0,cvt_lead_pos} + 6'd23)) != 32'h0)
                                flags = 5'b00001;
                        end
                    end else begin
                        cvt_shifted_mant = cvt_abs_val << (5'd23 - cvt_lead_pos);
                        result = {cvt_sign, cvt_exp_val, cvt_shifted_mant[22:0]};
                    end
                end
            end

            OP_FCVT_S_WU: begin
                if (uint_val == 0) begin
                    result = 32'h0;
                end else begin
                    cvt_val = uint_val;
                    cvt_lead_pos = 5'd0;
                    for (i = 31; i >= 0; i = i - 1) begin
                        if (cvt_val[i] && cvt_lead_pos == 5'd0)
                            cvt_lead_pos = i[4:0];
                    end
                    if (cvt_val == 32'd1) cvt_lead_pos = 5'd0;

                    cvt_exp_val = 8'd127 + {3'h0, cvt_lead_pos};

                    if (cvt_lead_pos >= 5'd23) begin
                        cvt_shifted_mant = cvt_val >> (cvt_lead_pos - 5'd23);
                        result = {1'b0, cvt_exp_val, cvt_shifted_mant[22:0]};
                        if (cvt_lead_pos > 5'd23) begin
                            if ((cvt_val << (6'd32 - {1'b0,cvt_lead_pos} + 6'd23)) != 32'h0)
                                flags = 5'b00001;
                        end
                    end else begin
                        cvt_shifted_mant = cvt_val << (5'd23 - cvt_lead_pos);
                        result = {1'b0, cvt_exp_val, cvt_shifted_mant[22:0]};
                    end
                end
            end

            OP_FMV_X_W: result = a;
            OP_FMV_W_X: result = a;

            OP_FCLASS: begin
                result = 32'h0;
                if (f_sign && f_is_inf)            result[0] = 1'b1;
                else if (f_sign && !f_is_zero && !f_is_subnorm && !f_is_inf && !f_is_nan)
                                                   result[1] = 1'b1;
                else if (f_sign && f_is_subnorm)   result[2] = 1'b1;
                else if (f_sign && f_is_zero)      result[3] = 1'b1;
                else if (!f_sign && f_is_zero)     result[4] = 1'b1;
                else if (!f_sign && f_is_subnorm)  result[5] = 1'b1;
                else if (!f_sign && !f_is_zero && !f_is_inf && !f_is_nan)
                                                   result[6] = 1'b1;
                else if (!f_sign && f_is_inf)      result[7] = 1'b1;
                else if (f_is_snan)                result[8] = 1'b1;
                else if (f_is_qnan)                result[9] = 1'b1;
            end

            default: begin
                result = 32'h0;
                flags  = 5'h0;
            end
        endcase
    end

endmodule
