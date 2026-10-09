// TEST 2: echoes every byte typed in the PC terminal back to the PC.
module top_echo (
    input  wire CLK100MHZ,
    input  wire CPU_RESETN,
    input  wire UART_TXD_IN,     // PC -> FPGA  (pin C4)
    output wire UART_RXD_OUT,    // FPGA -> PC  (pin D4)
    output reg  [7:0] LED        // shows last received byte
);
    wire rst = ~CPU_RESETN;
    wire [7:0] rdata; wire got, busy;
    uart_rx #(.CLKS_PER_BIT(868)) u_rx (.clk(CLK100MHZ), .rst(rst), .rx(UART_TXD_IN), .data(rdata), .got(got));
    uart_tx #(.CLKS_PER_BIT(868)) u_tx (.clk(CLK100MHZ), .rst(rst), .data(rdata), .valid(got), .busy(busy), .tx(UART_RXD_OUT));
    always @(posedge CLK100MHZ) if (got) LED <= rdata;
endmodule
