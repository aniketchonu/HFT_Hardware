`timescale 1ns/1ps
// ============================================================================
// core3_md.v - the M extension for core H's 3-stage core (Step 28)
//
// Our Lab 5B core is RV32I only. The project needs RV32IM, so this unit adds
// multiply and divide by re-using the 5-stage core's parts (no new arithmetic):
//   MUL / MULH / MULHSU / MULHU : rtl/core/ALU.v (the DSP multiplier), 1 cycle
//   DIV / DIVU / REM / REMU     : rtl/core/Div_Unit.v (radix-2), or Div_R4.v
//                                 (radix-4) with DIV_KIND = 1
// The divide works exactly like in the 5-stage core: it sits in EX for 34 cycles
// (18 with radix-4); the divider starts only when nothing else freezes the
// pipeline, the whole pipeline freezes while it runs (div_stall), and on the
// last cycle the result leaves EX like any other result.
// ============================================================================
`include "SYSTEM_DEF.vh"

module core3_md #(
    parameter DIV_KIND = 0
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        is_mul,          // EX holds MUL / MULH / MULHSU / MULHU
    input  wire        is_div,          // EX holds DIV / DIVU / REM / REMU
    input  wire [2:0]  funct3,
    input  wire [31:0] a,               // rs1 (forwarded)
    input  wire [31:0] b,               // rs2 (forwarded)
    input  wire        other_freeze,    // MMIO stall or ext_freeze (not the divide itself)
    output wire        div_stall,       // the divide is still working: freeze the pipeline
    output wire [31:0] result
);
    // ---------------- multiply: the 5-stage core's ALU ----------------
    reg  [4:0]  mul_ctrl;
    always @(*) begin
        case (funct3[1:0])
            2'b00:   mul_ctrl = `ALU_CTRL_MUL;
            2'b01:   mul_ctrl = `ALU_CTRL_MULH;
            2'b10:   mul_ctrl = `ALU_CTRL_MULHSU;
            default: mul_ctrl = `ALU_CTRL_MULHU;
        endcase
    end
    wire [31:0] mul_result;
    ALU u_mul (.Src1(a), .Src2(b), .ALU_Ctrl_op(mul_ctrl), .ALU_Result(mul_result));

    // ---------------- divide: the 5-stage core's divider ----------------
    wire        div_running, div_done;
    wire [31:0] div_result;
    assign div_stall = is_div && !div_done;

    generate
        if (DIV_KIND == 1) begin : g_div_r4
            div_r4 u_div (
                .clk(clk), .rst_n(rst_n),
                .start(is_div && !div_running && !other_freeze),
                .ack(div_done && !other_freeze),
                .op(funct3[1:0]), .dividend(a), .divisor(b),
                .running(div_running), .done(div_done), .result(div_result));
        end else begin : g_div_r2
            div_unit u_div (
                .clk(clk), .rst_n(rst_n),
                .start(is_div && !div_running && !other_freeze),
                .ack(div_done && !other_freeze),
                .op(funct3[1:0]), .dividend(a), .divisor(b),
                .running(div_running), .done(div_done), .result(div_result));
        end
    endgenerate

    assign result = is_div ? div_result : mul_result;
endmodule
