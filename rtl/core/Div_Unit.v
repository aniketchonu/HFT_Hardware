`timescale 1ns/1ps
`include "SYSTEM_DEF.vh"

module div_unit (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        div_start,
    input  wire [1:0]  op,         
    input  wire [31:0] dividend,
    input  wire [31:0] divisor,
    output reg [31:0]  div_result,
    output reg [31:0]  div_rem,
    output reg         div_busy,
    output reg         div_done
);

    wire is_unsigned = op[1];
    
    localparam IDLE    = 2'b00;
    localparam COMPUTE = 2'b01;
    localparam DONE    = 2'b10;

    reg [1:0]  state;
    reg [5:0]  cnt;
    reg [31:0] D_reg;
    reg [31:0] Q_reg;
    reg [31:0] A_reg; // 32rd-bit partial remainder
    reg        s_q, s_r;

    // The partial remainder "A" combined with the shifted-in bit from "Q"
    // creates a 33-bit value for comparison.
    wire [32:0] p_shifted = {A_reg, Q_reg[31]};
    wire [32:0] p_sub     = p_shifted - {1'b0, D_reg};
    wire        p_can_sub = !p_sub[32]; // Subtraction is successful if result is non-negative

    always @(posedge clk) begin
        if (!rst_n) begin
            state <= IDLE;
            div_busy <= 1'b0;
            div_done <= 1'b0;
            div_result <= 0;
            div_rem <= 0;
            A_reg <= 0; Q_reg <= 0; D_reg <= 0; cnt <= 0; s_q <= 0; s_r <= 0;
        end else begin
            div_done <= 1'b0;
            case (state)
                IDLE: begin
                    if (div_start) begin
                        div_busy <= 1'b1;
                        if (divisor == 32'd0) begin
                            div_result <= 32'hFFFF_FFFF;
                            div_rem    <= dividend;
                            state      <= DONE;
                        end else if (!is_unsigned && (dividend == 32'h8000_0000) && (divisor == 32'hFFFF_FFFF)) begin
                            div_result <= 32'h8000_0000;
                            div_rem    <= 32'd0;
                            state      <= DONE;
                        end else begin
                            D_reg <= (!is_unsigned && divisor[31])  ? (~divisor  + 1) : divisor;
                            Q_reg <= (!is_unsigned && dividend[31]) ? (~dividend + 1) : dividend;
                            A_reg <= 32'd0;
                            s_q   <= !is_unsigned && (dividend[31] ^ divisor[31]);
                            s_r   <= !is_unsigned && dividend[31];
                            cnt   <= 6'd32;
                            state <= COMPUTE;
                        end
                    end
                end

                COMPUTE: begin
                    // One bit per clock cycle: Synthesis friendly (Timing safe)
                    if (cnt > 0) begin
                        if (p_can_sub) begin
                            A_reg <= p_sub[31:0];
                            Q_reg <= {Q_reg[30:0], 1'b1};
                        end else begin
                            A_reg <= p_shifted[31:0];
                            Q_reg <= {Q_reg[30:0], 1'b0};
                        end
                        cnt <= cnt - 6'd1;
                    end else begin
                        state <= DONE;
                    end
                end

                DONE: begin
                    div_result <= s_q ? (~Q_reg + 1) : Q_reg;
                    div_rem    <= s_r ? (~A_reg + 1) : A_reg;
                    div_done   <= 1'b1;
                    div_busy   <= 1'b0;
                    state      <= IDLE;
                end
            endcase
        end
    end

endmodule
