// UART transmitter, 8N1. Pulse 'valid' for 1 clk while busy==0 to send 'data'.
`timescale 1ns/1ps
module uart_tx #(parameter CLKS_PER_BIT = 868)   // 100 MHz / 115200
(
    input  wire       clk,
    input  wire       rst,       // active high
    input  wire [7:0] data,
    input  wire       valid,
    output reg        busy,
    output reg        tx
);
    reg [9:0]  shifter;          // {stop, data[7:0], start}
    reg [3:0]  bit_idx;
    reg [15:0] cnt;

    always @(posedge clk) begin
        if (rst) begin
            tx <= 1'b1; busy <= 1'b0; cnt <= 0; bit_idx <= 0; shifter <= 10'h3FF;
        end else if (!busy) begin
            tx <= 1'b1;
            if (valid) begin
                shifter <= {1'b1, data, 1'b0};
                busy    <= 1'b1;
                bit_idx <= 0;
                cnt     <= 0;
                tx      <= 1'b0;             // start bit begins now
            end
        end else begin
            if (cnt == CLKS_PER_BIT-1) begin
                cnt <= 0;
                if (bit_idx == 9) begin
                    busy <= 1'b0;            // stop bit finished
                    tx   <= 1'b1;
                end else begin
                    bit_idx <= bit_idx + 1;
                    tx      <= shifter[bit_idx + 1];
                end
            end else cnt <= cnt + 1;
        end
    end
endmodule
