// ============================================================================
// hft_soc.v - the core with its memories and MMIO devices (HFT Steps 6, 10, 13)
//
//   RISCV_CPU  --imem-->  imem_bram (16 KB program)
//              --dmem-->  dmem_bram (16 KB data)
//              --mmio-->  mmio_devices (UART, cycle counter, SYS)
//                    \-->  market_regs  (feed unit, class table, lanes L / M / H with
//                                        their order books; Steps 10, 13)
//
// The MMIO read data is the OR of both: each one answers 0 for addresses it
// doesn't own. Lane L's time stamps (book updated / decision) go to the cycle
// counter's TIN / TOUT registers; each lane also keeps its own TIN / TOUT, taken
// from the cycle counter.
//
// This is everything except the board-specific parts (clock divider, reset
// button synchroniser, pins), which live in the board top level. Simulation
// testbenches instantiate this module directly.
//
// Parameters: IMEM_INIT / DMEM_INIT  $readmemh files for the two memories
//             FEED_INIT              $readmemh file for the feed memory (market messages)
//             CLKS_PER_BIT           UART speed (434 = 115200 baud at 50 MHz)
// Test: tb/top/tb_soc.v
// ============================================================================
`timescale 1ns/1ps

module hft_soc #(
    parameter IMEM_INIT    = "",
    parameter DMEM_INIT    = "",
    parameter FEED_INIT    = "",
    parameter CLKS_PER_BIT = 434
) (
    input  wire        clk,
    input  wire        rst_n,           // active low, synchronous to clk
    output wire        uart_txd,
    input  wire        uart_rxd,
    input  wire        ext_freeze,      // tied 0 on the board (Phase 1: arbiter)
    input  wire        stamp_in,        // extra time stamps from outside (tied 0 on the board)
    input  wire        stamp_out,
    output wire        exit_valid,
    output wire [31:0] exit_code,
    output wire [63:0] cycle_count,
    output wire [31:0] pc               // fetch address, for LEDs / debugging
);
    wire [31:0] imem_raddr, imem_rdata;
    wire [31:0] dmem_raddr, dmem_addr, dmem_wdata, dmem_rdata;
    wire [3:0]  dmem_wstrb;
    wire        dmem_we, dmem_re;
    wire        mmio_en, mmio_wen, mmio_ren, mmio_rd_strobe;
    wire [31:0] mmio_addr, mmio_wdata, mmio_rdata, dev_rdata, mkt_rdata;
    wire        mkt_hit, mkt_stamp_in, mkt_stamp_out;
    wire        freeze;

    RISCV_CPU cpu (
        .clk(clk), .rst_n(rst_n),
        .imem_raddr(imem_raddr), .imem_rdata(imem_rdata),
        .dmem_raddr(dmem_raddr), .dmem_addr(dmem_addr), .dmem_wdata(dmem_wdata),
        .dmem_wstrb(dmem_wstrb), .dmem_we(dmem_we), .dmem_re(dmem_re), .dmem_rdata(dmem_rdata),
        .mmio_en(mmio_en), .mmio_wen(mmio_wen), .mmio_ren(mmio_ren),
        .mmio_addr(mmio_addr), .mmio_wdata(mmio_wdata), .mmio_rd_data(mmio_rdata),
        .mmio_rd_strobe(mmio_rd_strobe),
        .ext_freeze(ext_freeze), .freeze(freeze));

    imem_bram #(.INIT_FILE(IMEM_INIT)) u_imem (.clk(clk), .raddr(imem_raddr), .rdata(imem_rdata));

    dmem_bram #(.INIT_FILE(DMEM_INIT)) u_dmem (.clk(clk), .raddr(dmem_raddr), .rdata(dmem_rdata),
        .we(dmem_we), .waddr(dmem_addr), .wdata(dmem_wdata), .wstrb(dmem_wstrb));

    mmio_devices #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_mmio (
        .clk(clk), .rst(!rst_n),
        .en(mmio_en), .wen(mmio_wen), .ren(mmio_ren), .rd_strobe(mmio_rd_strobe),
        .addr(mmio_addr), .wdata(mmio_wdata), .rdata(dev_rdata),
        .uart_txd(uart_txd), .uart_rxd(uart_rxd),
        .stamp_in(stamp_in || mkt_stamp_in), .stamp_out(stamp_out || mkt_stamp_out),
        .exit_valid(exit_valid), .exit_code(exit_code), .cycle_count(cycle_count));

    market_regs #(.FEED_INIT(FEED_INIT)) u_market (
        .clk(clk), .rst(!rst_n),
        .en(mmio_en), .wen(mmio_wen), .ren(mmio_ren), .rd_strobe(mmio_rd_strobe),
        .addr(mmio_addr), .wdata(mmio_wdata), .rdata(mkt_rdata), .hit(mkt_hit),
        .cycle(cycle_count[31:0]), .stamp_in(mkt_stamp_in), .stamp_out(mkt_stamp_out));

    assign mmio_rdata = dev_rdata | mkt_rdata;
    assign pc = imem_raddr;
endmodule
