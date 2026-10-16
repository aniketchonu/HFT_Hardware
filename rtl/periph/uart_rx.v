// UART receiver, 8N1. 'got' pulses 1 clk when 'data' holds a new byte.
`timescale 1ns/1ps
module uart_rx #(parameter CLKS_PER_BIT = 868)
(
    input  wire       clk,
    input  wire       rst,
    input  wire       rx,
    output reg  [7:0] data,
    output reg        got
);
    reg rx_s1, rx_s2;                        // 2-FF synchronizer (rx is asynchronous)
    always @(posedge clk) begin rx_s1 <= rx; rx_s2 <= rx_s1; end

    localparam IDLE=0, START=1, BITS=2, STOP=3;
    reg [1:0]  st;
    reg [15:0] cnt;
    reg [2:0]  idx;

    always @(posedge clk) begin
        got <= 1'b0;
        if (rst) begin st <= IDLE; cnt <= 0; idx <= 0; end
        else case (st)
            IDLE:  if (!rx_s2) begin st <= START; cnt <= 0; end
            START: if (cnt == CLKS_PER_BIT/2) begin       // middle of start bit
                       if (!rx_s2) begin st <= BITS; cnt <= 0; idx <= 0; end
                       else st <= IDLE;                    // glitch
                   end else cnt <= cnt + 1;
            BITS:  if (cnt == CLKS_PER_BIT-1) begin        // middle of each data bit
                       cnt <= 0;
                       data[idx] <= rx_s2;
                       if (idx == 7) st <= STOP; else idx <= idx + 1;
                   end else cnt <= cnt + 1;
            STOP:  if (cnt == CLKS_PER_BIT-1) begin
                       got <= 1'b1; st <= IDLE; cnt <= 0;
                   end else cnt <= cnt + 1;
        endcase
    end
endmodule
