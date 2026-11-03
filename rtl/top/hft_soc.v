// ============================================================================
// hft_soc.v - the whole system: three cores, their memories, devices and the
//             trading hardware (HFT Steps 6, 10, 13; three cores since Step 15)
//
//   core L (0) --imem/dmem--> own I-BRAM + D-BRAM (16 KB each)
//   core M (1)    "                  "
//   core H (2)    "                  "
//   each core's MMIO bus --> its own mmio_devices (UART register, cycle counter, SYS)
//                       \--> market_regs  (feed, class table, lanes; core i uses lane i)
//                       \--> mailbox3     (messages between cores, KILL)
//                       \--> shared_ram   (1 KB, through the 3-way arbiter)
//   the three UART registers --> uart_merger --> one UART (whole lines, "L: " / "M: " / "H: ")
//   core L's MMIO bus --> seg7_pages (the 8-digit display: 8 pages core L fills, sw picks one)
//
// Each core's MMIO read data is the OR of all of these (each answers 0 for
// addresses it doesn't own). A core waits (ext_freeze) only when the shared RAM's
// arbiter gives the cycle to another core, or when ext_freeze (outside) says so.
//
// core_on[i] = 0 holds core i in reset (no program for it): it counts as finished,
// so core L may use its lane (one-core programs). Phase 0 programs run on core L
// alone this way. Its devices still run (its counter counts from reset).
//
// Lane i's time stamps (book changed / decision) go to core i's cycle counter
// (TIN / TOUT), and the lane's own TIN / TOUT registers use core i's counter too.
//
// Parameters: IMEM_INIT_L/M/H, DMEM_INIT_L/M/H  $readmemh files for each core's memories
//             FEED_INIT     the feed memory (market messages)
//             CLKS_PER_BIT  UART speed (434 = 115200 baud at 50 MHz)
//             IDLE_FLUSH    cycles before a line without '\n' is sent anyway
//             CORE_H_KIND   (Step 28) 0: core H is the 5-stage core (as in Phase 2/3);
//                           1: core H is the 3-stage core rtl/core3/RISCV_CPU3.v with the
//                           interrupt from lane H's jump detector (market_regs.v irq_h)
// Test: tb/top/tb_soc.v
// ============================================================================
`timescale 1ns/1ps

module hft_soc #(
    parameter IMEM_INIT_L  = "",
    parameter DMEM_INIT_L  = "",
    parameter IMEM_INIT_M  = "",
    parameter DMEM_INIT_M  = "",
    parameter IMEM_INIT_H  = "",
    parameter DMEM_INIT_H  = "",
    parameter FEED_INIT    = "",
    parameter CLKS_PER_BIT = 434,
    parameter IDLE_FLUSH   = 1024,
    parameter CORE_H_KIND  = 0
) (
    input  wire        clk,
    input  wire        rst_n,           // active low, synchronous to clk
    input  wire [2:0]  core_on,         // which cores run (the others are held in reset)
    output wire        uart_txd,
    input  wire        uart_rxd,
    input  wire        ext_freeze,      // extra freeze for all cores (tied 0 on the board)
    output wire [2:0]  exited,          // core i wrote SYS_EXIT (or is off)
    output wire [2:0]  exit_valid,      // 1-cycle pulse per core on SYS_EXIT
    output wire [95:0] exit_code,       // 32 bits per core
    output wire [63:0] cycle_count,     // core L's counter
    output wire [31:0] pc,              // core L's fetch address
    // the 8-digit display (seg7_pages.v): page sw[2:0] is shown
    input  wire [2:0]  sw,
    output wire [7:0]  seg_n,           // {DP, CG .. CA}, active low
    output wire [7:0]  an_n             // digit 7 .. 0, active low
);
    // ---------------- per-core buses ----------------
    wire [95:0] imem_raddr, imem_rdata, dmem_raddr, dmem_addr, dmem_wdata, dmem_rdata;
    wire [95:0] mmio_addr, mmio_wdata, mmio_rdata;
    wire [11:0] dmem_wstrb;
    wire [2:0]  dmem_we, dmem_re, mmio_en, mmio_wen, mmio_ren, mmio_strobe, mmio_req, freeze;
    wire [95:0] dev_rdata, mkt_rdata, mb_rdata, sh_rdata, cycle_lo;
    wire [31:0] seg_rdata;
    wire [2:0]  mkt_hit, mb_hit, sh_hit, sh_wait, st_in, st_out, dev_exited;
    wire [2:0]  tx_valid, tx_full, tx_idle;
    wire [23:0] tx_byte;
    wire [191:0] cycles;
    wire        rx_got, kill, irq_h;
    wire [7:0]  rx_data;

    assign exited = dev_exited | ~core_on;

    genvar g;
    generate
        for (g = 0; g < 3; g = g + 1) begin : c
            wire core_rst_n = rst_n && core_on[g];

            // Phase 3 (docs/PHASE3_SPEC.md): three different cores.
            //   core L (g = 0): ema.upd / ema.rd     core M (g = 1): mac.* + radix-4 divider
            //   core H (g = 2): the plain RV32IM core
            //   Step 28: with CORE_H_KIND = 1, core H is the 3-stage core with the interrupt
            if (g == 2 && CORE_H_KIND == 1) begin : k3
                RISCV_CPU3 #(.DIV_KIND(0)) cpu (
                    .clk(clk), .rst_n(core_rst_n),
                    .imem_raddr(imem_raddr[32*g +: 32]), .imem_rdata(imem_rdata[32*g +: 32]),
                    .dmem_raddr(dmem_raddr[32*g +: 32]), .dmem_addr(dmem_addr[32*g +: 32]),
                    .dmem_wdata(dmem_wdata[32*g +: 32]), .dmem_wstrb(dmem_wstrb[4*g +: 4]),
                    .dmem_we(dmem_we[g]), .dmem_re(dmem_re[g]), .dmem_rdata(dmem_rdata[32*g +: 32]),
                    .mmio_en(mmio_en[g]), .mmio_wen(mmio_wen[g]), .mmio_ren(mmio_ren[g]),
                    .mmio_addr(mmio_addr[32*g +: 32]), .mmio_wdata(mmio_wdata[32*g +: 32]),
                    .mmio_rd_data(mmio_rdata[32*g +: 32]), .mmio_rd_strobe(mmio_strobe[g]), .mmio_req(mmio_req[g]),
                    .ext_freeze(sh_wait[g] || ext_freeze), .freeze(freeze[g]), .irq(irq_h));
            end else begin : k5
                RISCV_CPU #(.HAS_EMA(g == 0 ? 1 : 0), .HAS_MAC(g == 1 ? 1 : 0), .DIV_KIND(g == 1 ? 1 : 0)) cpu (
                    .clk(clk), .rst_n(core_rst_n),
                    .imem_raddr(imem_raddr[32*g +: 32]), .imem_rdata(imem_rdata[32*g +: 32]),
                    .dmem_raddr(dmem_raddr[32*g +: 32]), .dmem_addr(dmem_addr[32*g +: 32]),
                    .dmem_wdata(dmem_wdata[32*g +: 32]), .dmem_wstrb(dmem_wstrb[4*g +: 4]),
                    .dmem_we(dmem_we[g]), .dmem_re(dmem_re[g]), .dmem_rdata(dmem_rdata[32*g +: 32]),
                    .mmio_en(mmio_en[g]), .mmio_wen(mmio_wen[g]), .mmio_ren(mmio_ren[g]),
                    .mmio_addr(mmio_addr[32*g +: 32]), .mmio_wdata(mmio_wdata[32*g +: 32]),
                    .mmio_rd_data(mmio_rdata[32*g +: 32]), .mmio_rd_strobe(mmio_strobe[g]), .mmio_req(mmio_req[g]),
                    .ext_freeze(sh_wait[g] || ext_freeze), .freeze(freeze[g]));
            end

            imem_bram #(.INIT_FILE(g == 0 ? IMEM_INIT_L : g == 1 ? IMEM_INIT_M : IMEM_INIT_H)) u_imem (
                .clk(clk), .raddr(imem_raddr[32*g +: 32]), .rdata(imem_rdata[32*g +: 32]));
            dmem_bram #(.INIT_FILE(g == 0 ? DMEM_INIT_L : g == 1 ? DMEM_INIT_M : DMEM_INIT_H)) u_dmem (
                .clk(clk), .raddr(dmem_raddr[32*g +: 32]), .rdata(dmem_rdata[32*g +: 32]),
                .we(dmem_we[g]), .waddr(dmem_addr[32*g +: 32]), .wdata(dmem_wdata[32*g +: 32]),
                .wstrb(dmem_wstrb[4*g +: 4]));

            // the devices run even when the core is off: its cycle counter keeps
            // counting, so its lane's time stamps stay useful to core L
            mmio_devices #(.CORE_ID(g)) u_dev (
                .clk(clk), .rst(!rst_n),
                .en(mmio_en[g]), .wen(mmio_wen[g]), .ren(mmio_ren[g]), .rd_strobe(mmio_strobe[g]),
                .addr(mmio_addr[32*g +: 32]), .wdata(mmio_wdata[32*g +: 32]), .rdata(dev_rdata[32*g +: 32]),
                .tx_valid(tx_valid[g]), .tx_byte(tx_byte[8*g +: 8]), .tx_full(tx_full[g]), .tx_idle(tx_idle[g]),
                .rx_got(g == 0 ? rx_got : 1'b0), .rx_data(rx_data),
                .stamp_in(st_in[g]), .stamp_out(st_out[g]),
                .exit_valid(exit_valid[g]), .exit_code(exit_code[32*g +: 32]), .exited(dev_exited[g]),
                .cycle_count(cycles[64*g +: 64]));

            assign cycle_lo[32*g +: 32] = cycles[64*g +: 32];
            assign mmio_rdata[32*g +: 32] = dev_rdata[32*g +: 32] | mkt_rdata[32*g +: 32]
                                          | mb_rdata[32*g +: 32] | sh_rdata[32*g +: 32]
                                          | (g == 0 ? seg_rdata : 32'h0);
        end
    endgenerate

    market_regs #(.FEED_INIT(FEED_INIT)) u_market (
        .clk(clk), .rst(!rst_n),
        .en(mmio_en), .wen(mmio_wen), .ren(mmio_ren), .rd_strobe(mmio_strobe),
        .addr(mmio_addr), .wdata(mmio_wdata), .rdata(mkt_rdata), .hit(mkt_hit),
        .owner_done(exited), .kill(kill), .cycle(cycle_lo), .stamp_in(st_in), .stamp_out(st_out),
        .irq_h(irq_h));

    mailbox3 u_mbox (
        .clk(clk), .rst(!rst_n),
        .en(mmio_en), .wen(mmio_wen), .ren(mmio_ren), .rd_strobe(mmio_strobe),
        .addr(mmio_addr), .wdata(mmio_wdata), .rdata(mb_rdata), .hit(mb_hit), .kill(kill));

    shared_ram u_shared (
        .clk(clk), .rst(!rst_n),
        .en(mmio_en), .req(mmio_req), .wen(mmio_wen), .addr(mmio_addr), .wdata(mmio_wdata),
        .rdata(sh_rdata), .hit(sh_hit), .freeze(sh_wait));

    uart_merger #(.CLKS_PER_BIT(CLKS_PER_BIT), .IDLE_FLUSH(IDLE_FLUSH)) u_uart (
        .clk(clk), .rst(!rst_n),
        .tx_valid(tx_valid), .tx_byte(tx_byte), .tx_full(tx_full), .tx_idle(tx_idle),
        .uart_txd(uart_txd), .uart_rxd(uart_rxd), .rx_got(rx_got), .rx_data(rx_data));

    // the display, on core L's bus only
    seg7_pages u_seg (
        .clk(clk), .rst(!rst_n),
        .en(mmio_en[0]), .wen(mmio_wen[0]), .addr(mmio_addr[31:0]), .wdata(mmio_wdata[31:0]),
        .rdata(seg_rdata), .sw(sw), .seg_n(seg_n), .an_n(an_n));

    assign cycle_count = cycles[63:0];
    assign pc = imem_raddr[31:0];
endmodule
