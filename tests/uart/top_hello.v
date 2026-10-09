// TEST 1: sends "HELLO\r\n" forever. LED0 blinks on every byte sent.
module top_hello (
    input  wire       CLK100MHZ,
    input  wire       CPU_RESETN,    // active-low button
    output wire       UART_RXD_OUT,  // FPGA -> PC  (pin D4)
    output reg  [0:0] LED
);
    wire rst = ~CPU_RESETN;
    reg  [7:0] msg [0:6];
    initial begin
        msg[0]="H"; msg[1]="E"; msg[2]="L"; msg[3]="L"; msg[4]="O"; msg[5]=8'h0D; msg[6]=8'h0A;
    end
    reg [2:0]  i = 0;
    reg [23:0] gap = 0;              // short pause between messages
    reg        valid = 0;
    wire       busy;

    uart_tx #(.CLKS_PER_BIT(868)) u_tx (
        .clk(CLK100MHZ), .rst(rst), .data(msg[i]), .valid(valid),
        .busy(busy), .tx(UART_RXD_OUT));

    always @(posedge CLK100MHZ) begin
        valid <= 1'b0;
        if (rst) begin i <= 0; gap <= 0; end
        else if (valid) begin
            i <= i + 1;                            // byte was latched by uart_tx this cycle
            LED[0] <= ~LED[0];
        end else if (!busy) begin
            if (i == 7) begin                      // whole message sent: pause, then repeat
                gap <= gap + 1;
                if (&gap) begin i <= 0; gap <= 0; end
            end else valid <= 1'b1;
        end
    end
endmodule
