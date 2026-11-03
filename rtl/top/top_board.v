// ============================================================================
// top_board.v - hft_soc on the Nexys A7-100T board (HFT Step 6b, feed in Step 10,
//               three cores since Step 15)
//
//   CLK100MHZ --MMCM--> 50 MHz clk ---> hft_soc (3 cores + memories + devices)
//   CPU_RESETN (red button) + MMCM locked --2 flip-flops--> rst_n
//   UART_TXD_IN  (PC -> FPGA, pin C4) ---> uart_rxd
//   UART_RXD_OUT (FPGA -> PC, pin D4) <--- uart_txd
//   SW[2:0] ---> which page of the 8-digit display is shown; CA..CG, DP, AN[7:0] <--- the display
//                (seg7_pages.v; seg_demo fills the pages: C cycles, hardware cycles, speed-up)
//
// LEDs:
//   LED[0]     heartbeat, blinks about 1.5 times a second (the 50 MHz clock runs)
//   LED[1]     clock locked and reset released (the core is running)
//   LED[2]     every running core wrote SYS_EXIT (finished)
//   LED[3]     finished, and every exit code was 0 (all checks passed)
//   LED[4]     finished, and some exit code was not 0 (a check failed)
//   LED[7:5]   core L / M / H finished (or not used by this program)
//   LED[15:8]  core L's exit code, low 8 bits
// Pressing the red CPU RESET button restarts the program (memories keep their
// contents, see sw/programs/board_check/board_check.c).
//
// Clock: the board clock is 100 MHz; the design runs at 50 MHz (20 ns), the
// speed the cycle counts and UART settings assume. On the board an MMCM makes
// it (VCO = 100 MHz x 10 = 1000 MHz, / 20 = 50 MHz). In simulation there is no
// MMCM model, so a flip-flop divides by 2 and 'locked' comes after 16 cycles.
// The board build (scripts/build_board.tcl) defines BOARD_BUILD.
//
// Program: each core's memory images come from IMEM_INIT_x / DMEM_INIT_x, the
// market feed from FEED_INIT, and CORES says which cores run (bit 0 L, 1 M, 2 H).
// For the board build they're set in build/board/<program>/board_paths.vh, which
// the build script writes (absolute paths, so Vivado finds them from any folder).
// CORE_H_KIND (Step 28) picks core H: 0 the 5-stage core (default), 1 the 3-stage
// core with lane H's interrupt (hft_soc.v); the build script sets it for programs
// made for it (tb/vectors/core/<program>/h/core_h_kind.txt, e.g. lane_demo3).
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
`ifndef BOARD_IMEM_INIT_M
`define BOARD_IMEM_INIT_M ""
`endif
`ifndef BOARD_DMEM_INIT_M
`define BOARD_DMEM_INIT_M ""
`endif
`ifndef BOARD_IMEM_INIT_H
`define BOARD_IMEM_INIT_H ""
`endif
`ifndef BOARD_DMEM_INIT_H
`define BOARD_DMEM_INIT_H ""
`endif
`ifndef BOARD_CORES
`define BOARD_CORES 3'b001
`endif
`ifndef BOARD_FEED_INIT
`define BOARD_FEED_INIT ""
`endif
`ifndef BOARD_CORE_H_KIND
`define BOARD_CORE_H_KIND 0
`endif

module top_board #(
    parameter IMEM_INIT    = `BOARD_IMEM_INIT,      // core L
    parameter DMEM_INIT    = `BOARD_DMEM_INIT,
    parameter IMEM_INIT_M  = `BOARD_IMEM_INIT_M,
    parameter DMEM_INIT_M  = `BOARD_DMEM_INIT_M,
    parameter IMEM_INIT_H  = `BOARD_IMEM_INIT_H,
    parameter DMEM_INIT_H  = `BOARD_DMEM_INIT_H,
    parameter [2:0] CORES  = `BOARD_CORES,
    parameter FEED_INIT    = `BOARD_FEED_INIT,
    parameter CORE_H_KIND  = `BOARD_CORE_H_KIND,    // Step 28: 1 = core H is the 3-stage core
    parameter CLKS_PER_BIT = 434                // 50 MHz / 115200 baud
) (
    input  wire        CLK100MHZ,
    input  wire        CPU_RESETN,              // red button, 0 while pressed
    input  wire        UART_TXD_IN,             // from the PC
    output wire        UART_RXD_OUT,            // to the PC
    output wire [15:0] LED,
    input  wire [2:0]  SW,                      // display page (seg_demo: SW0 C / hardware, SW1 speed-up)
    output wire        CA, CB, CC, CD, CE, CF, CG, DP,   // the 8-digit display, active low
    output wire [7:0]  AN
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
    wire [2:0]  exited, exit_valid;
    wire [95:0] exit_code;
    wire [31:0] pc;
    wire [63:0] cycle_count;

    hft_soc #(.IMEM_INIT_L(IMEM_INIT), .DMEM_INIT_L(DMEM_INIT), .IMEM_INIT_M(IMEM_INIT_M),
              .DMEM_INIT_M(DMEM_INIT_M), .IMEM_INIT_H(IMEM_INIT_H), .DMEM_INIT_H(DMEM_INIT_H),
              .FEED_INIT(FEED_INIT), .CLKS_PER_BIT(CLKS_PER_BIT), .CORE_H_KIND(CORE_H_KIND)) u_soc (
        .clk(clk), .rst_n(rst_n), .core_on(CORES),
        .uart_txd(UART_RXD_OUT), .uart_rxd(UART_TXD_IN), .ext_freeze(1'b0),
        .exited(exited), .exit_valid(exit_valid), .exit_code(exit_code),
        .cycle_count(cycle_count), .pc(pc),
        .sw(SW), .seg_n({DP, CG, CF, CE, CD, CC, CB, CA}), .an_n(AN));

    // ---------------- LEDs ----------------
    reg [24:0] beat = 25'd0;                    // 2^25 / 50 MHz = 0.67 s per blink cycle
    reg        bad  = 1'b0;                     // some core ended with a non-zero code
    always @(posedge clk) begin
        beat <= beat + 25'd1;
        if (!rst_n) bad <= 1'b0;
        else if ((exit_valid[0] && exit_code[31:0]  != 0) || (exit_valid[1] && exit_code[63:32] != 0) ||
                 (exit_valid[2] && exit_code[95:64] != 0)) bad <= 1'b1;
    end
    wire done = rst_n && (&exited);

    assign LED[0]    = beat[24];
    assign LED[1]    = rst_n;
    assign LED[2]    = done;
    assign LED[3]    = done && !bad;
    assign LED[4]    = done && bad;              // FAIL: finished, and some exit code was not 0 (Phase 4 demo)
    assign LED[7:5]  = rst_n ? exited : 3'b000;
    assign LED[15:8] = exit_code[7:0];
endmodule
