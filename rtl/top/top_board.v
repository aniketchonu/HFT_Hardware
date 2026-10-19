// ============================================================================
// top_board.v - hft_soc on the Nexys A7-100T board (HFT Step 6b, feed in Step 10)
//
//   CLK100MHZ --MMCM--> 50 MHz clk ---> hft_soc (core + memories + devices)
//   CPU_RESETN (red button) + MMCM locked --2 flip-flops--> rst_n
//   UART_TXD_IN  (PC -> FPGA, pin C4) ---> uart_rxd
//   UART_RXD_OUT (FPGA -> PC, pin D4) <--- uart_txd
//
// LEDs:
//   LED[0]     heartbeat, blinks about 1.5 times a second (the 50 MHz clock runs)
//   LED[1]     clock locked and reset released (the core is running)
//   LED[2]     the program wrote SYS_EXIT (finished)
//   LED[3]     finished with exit code 0 (all checks passed)
//   LED[7:4]   off
//   LED[15:8]  exit code, low 8 bits
// Pressing the red CPU RESET button restarts the program (memories keep their
// contents, see sw/programs/board_check/board_check.c).
//
// Clock: the board clock is 100 MHz; the design runs at 50 MHz (20 ns), the
// speed the cycle counts and UART settings assume. On the board an MMCM makes
// it (VCO = 100 MHz x 10 = 1000 MHz, / 20 = 50 MHz). In simulation there is no
// MMCM model, so a flip-flop divides by 2 and 'locked' comes after 16 cycles.
// The board build (scripts/build_board.tcl) defines BOARD_BUILD.
//
// Program: the memory images come from IMEM_INIT / DMEM_INIT, the market feed
// from FEED_INIT. For the board build they're set in build/board/<program>/
// board_paths.vh, which the build script writes (absolute paths, so Vivado finds
// them from any folder).
//
// Test: tb/top/tb_top_board.v
// ============================================================================
`timescale 1ns/1ps

`ifdef BOARD_BUILD
`include "board_paths.vh"
`endif
`ifndef BOARD_IMEM_INIT
`define BOARD_IMEM_INIT ""
`endif
`ifndef BOARD_DMEM_INIT
`define BOARD_DMEM_INIT ""
`endif
`ifndef BOARD_FEED_INIT
`define BOARD_FEED_INIT ""
`endif

module top_board #(
    parameter IMEM_INIT    = `BOARD_IMEM_INIT,
    parameter DMEM_INIT    = `BOARD_DMEM_INIT,
    parameter FEED_INIT    = `BOARD_FEED_INIT,
    parameter CLKS_PER_BIT = 434                // 50 MHz / 115200 baud
) (
    input  wire        CLK100MHZ,
    input  wire        CPU_RESETN,              // red button, 0 while pressed
    input  wire        UART_TXD_IN,             // from the PC
    output wire        UART_RXD_OUT,            // to the PC
    output wire [15:0] LED
);
    // ---------------- 100 MHz -> 50 MHz ----------------
    wire clk, locked;

`ifdef BOARD_BUILD
    wire clk_mmcm, clk_fb;
    MMCME2_BASE #(
        .CLKIN1_PERIOD   (10.0),                // 100 MHz in
        .CLKFBOUT_MULT_F (10.0),                // VCO 1000 MHz (allowed: 600-1200)
        .DIVCLK_DIVIDE   (1),
        .CLKOUT0_DIVIDE_F(20.0)                 // 50 MHz out
    ) u_mmcm (
        .CLKIN1(CLK100MHZ), .CLKFBIN(clk_fb), .CLKFBOUT(clk_fb),
        .CLKOUT0(clk_mmcm), .LOCKED(locked), .PWRDWN(1'b0), .RST(1'b0),
        .CLKOUT0B(), .CLKOUT1(), .CLKOUT1B(), .CLKOUT2(), .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(),
        .CLKOUT4(), .CLKOUT5(), .CLKOUT6(), .CLKFBOUTB());
    BUFG u_bufg (.I(clk_mmcm), .O(clk));
`else
    reg       clk_div = 1'b0;
    reg [4:0] lock_cnt = 5'd0;
    always @(posedge CLK100MHZ) begin
        clk_div <= ~clk_div;
        if (!lock_cnt[4]) lock_cnt <= lock_cnt + 5'd1;
    end
    assign clk    = clk_div;
    assign locked = lock_cnt[4];
`endif

    // ---------------- reset: button and lock, synchronised to clk ----------------
    // Both flip-flops start at 0 (the FPGA loads them that way), so the core is held
    // in reset after configuration until the clock is locked.
    reg rst_s1 = 1'b0, rst_s2 = 1'b0;
    always @(posedge clk) begin
        rst_s1 <= CPU_RESETN & locked;
        rst_s2 <= rst_s1;
    end
    wire rst_n = rst_s2;

    // ---------------- the system ----------------
    wire        exit_valid;
    wire [31:0] exit_code, pc;
    wire [63:0] cycle_count;

    hft_soc #(.IMEM_INIT(IMEM_INIT), .DMEM_INIT(DMEM_INIT), .FEED_INIT(FEED_INIT),
              .CLKS_PER_BIT(CLKS_PER_BIT)) u_soc (
        .clk(clk), .rst_n(rst_n),
        .uart_txd(UART_RXD_OUT), .uart_rxd(UART_TXD_IN),
        .ext_freeze(1'b0), .stamp_in(1'b0), .stamp_out(1'b0),
        .exit_valid(exit_valid), .exit_code(exit_code), .cycle_count(cycle_count), .pc(pc));

    // ---------------- LEDs ----------------
    reg [24:0] beat = 25'd0;                    // 2^25 / 50 MHz = 0.67 s per blink cycle
    reg        done = 1'b0;
    reg [7:0]  code = 8'd0;
    always @(posedge clk) begin
        beat <= beat + 25'd1;
        if (!rst_n) begin
            done <= 1'b0; code <= 8'd0;
        end else if (exit_valid) begin
            done <= 1'b1; code <= exit_code[7:0];
        end
    end

    assign LED[0]    = beat[24];
    assign LED[1]    = rst_n;
    assign LED[2]    = done;
    assign LED[3]    = done && (code == 8'd0);
    assign LED[7:4]  = 4'b0;
    assign LED[15:8] = code;
endmodule
