// ============================================================================
// mmio_devices.v - the devices behind the core's MMIO bus (HFT Step 6)
//
// The core sends every load/store whose address starts with F here. This module
// decodes the address and holds the devices of the global group:
//
//   0xF000_0000 UART     +0 TX (W)     byte into a 16-byte transmit queue
//                        +4 STATUS (R) bit0 TX queue full   (software waits while 1)
//                                      bit1 a received byte is waiting
//                                      bit2 TX idle (queue empty and nothing being sent)
//                                      bit3 receive overrun (a byte arrived before the last was read)
//                        +8 RX (R)     received byte; reading it clears bit1 and bit3
//   0xF000_0040 CYCLE    +0 LO (R)     cycles since reset [31:0]; reading also latches [63:32]
//                        +0 LO (W)     any value: counter back to 0
//                        +4 HI (R)     [63:32] latched by the last LO read
//                        +8 TIN (R)    counter[31:0] when stamp_in last pulsed (message in)
//                        +C TOUT (R)   counter[31:0] when stamp_out last pulsed (decision out)
//   0xF000_00F0 SYS      +0 EXIT (W)   exit code; pulses exit_valid (simulation stops on it)
//                        +0 EXIT (R)   last exit code
//                        +4 ID (R)     0x48465433 ("HFT3")
//   anything else        reads 0, writes are ignored (feed and lane L: rtl/mmio/market_regs.v)
//
// Bus timing (matches RISCV_CPU):
//   writes : wen is high for exactly one cycle per store (the core blocks it while frozen)
//   reads  : rdata is combinational from addr. The core freezes for one cycle and takes
//            rdata at the end of it. rd_strobe is high in exactly that cycle, once per
//            load, so reads with a side effect (RX, LO) happen exactly once.
//
// Why a transmit queue: at 115200 baud one byte takes ~87 us = ~4,300 cycles at 50 MHz.
// With a 16-byte queue the core drops a short message in and goes on working; it only
// waits if the queue is full.
//
// Test: tb/mmio/tb_mmio_devices.v
// ============================================================================
`timescale 1ns/1ps
`include "mmio_map.vh"

module mmio_devices #(
    parameter CLKS_PER_BIT = 434,           // 50 MHz / 115200
    parameter TXQ_DEPTH    = 16,
    parameter TXQ_AW       = 4
) (
    input  wire        clk,
    input  wire        rst,                 // active high

    // MMIO bus from the core
    input  wire        en,                  // address starts with F (load or store)
    input  wire        wen,
    input  wire        ren,
    input  wire        rd_strobe,           // the one cycle a load's data is taken
    input  wire [31:0] addr,
    input  wire [31:0] wdata,
    output reg  [31:0] rdata,

    // pins
    output wire        uart_txd,
    input  wire        uart_rxd,

    // time stamps from the trading hardware (tied to 0 until Steps 8-10)
    input  wire        stamp_in,
    input  wire        stamp_out,

    // system
    output reg         exit_valid,          // 1-cycle pulse on a SYS_EXIT write
    output reg  [31:0] exit_code,
    output wire [63:0] cycle_count
);
    // ---------------- address decode ----------------
    localparam [31:0] A_TX     = `ADDR_UART  + {24'b0, `UART_TX_OFF};
    localparam [31:0] A_STATUS = `ADDR_UART  + {24'b0, `UART_STATUS_OFF};
    localparam [31:0] A_RX     = `ADDR_UART  + {24'b0, `UART_RX_OFF};
    localparam [31:0] A_LO     = `ADDR_CYCLE + {24'b0, `CYCLE_LO_OFF};
    localparam [31:0] A_HI     = `ADDR_CYCLE + {24'b0, `CYCLE_HI_OFF};
    localparam [31:0] A_TIN    = `ADDR_CYCLE + {24'b0, `CYCLE_TIN_OFF};
    localparam [31:0] A_TOUT   = `ADDR_CYCLE + {24'b0, `CYCLE_TOUT_OFF};
    localparam [31:0] A_EXIT   = `ADDR_SYS   + {24'b0, `SYS_EXIT_OFF};
    localparam [31:0] A_ID     = `ADDR_SYS   + {24'b0, `SYS_ID_OFF};

    wire wr_tx   = en && wen && (addr == A_TX);
    wire wr_lo   = en && wen && (addr == A_LO);
    wire wr_exit = en && wen && (addr == A_EXIT);
    wire rd_rx   = en && ren && rd_strobe && (addr == A_RX);
    wire rd_lo   = en && ren && rd_strobe && (addr == A_LO);

    // ---------------- UART transmit: queue -> uart_tx ----------------
    wire       txq_empty, txq_full;
    wire [7:0] txq_data;
    wire       tx_busy;
    wire       tx_start = !txq_empty && !tx_busy;

    sync_fifo #(.WIDTH(8), .DEPTH(TXQ_DEPTH), .AW(TXQ_AW)) u_txq (
        .clk(clk), .rst(rst),
        .wr_en(wr_tx), .wr_data(wdata[7:0]),
        .rd_en(tx_start), .rd_data(txq_data),
        .empty(txq_empty), .full(txq_full), .count());

    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_tx (
        .clk(clk), .rst(rst), .data(txq_data), .valid(tx_start), .busy(tx_busy), .tx(uart_txd));

    // ---------------- UART receive: one-byte holding register ----------------
    wire [7:0] rx_data;
    wire       rx_got;
    reg  [7:0] rx_byte;
    reg        rx_valid, rx_overrun;

    uart_rx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_rx (
        .clk(clk), .rst(rst), .rx(uart_rxd), .data(rx_data), .got(rx_got));

    always @(posedge clk) begin
        if (rst) begin
            rx_byte <= 8'h0; rx_valid <= 1'b0; rx_overrun <= 1'b0;
        end else if (rx_got) begin                  // a new byte wins over a read in the same cycle
            rx_byte    <= rx_data;
            rx_overrun <= rx_valid && !rd_rx;
            rx_valid   <= 1'b1;
        end else if (rd_rx) begin
            rx_valid   <= 1'b0;
            rx_overrun <= 1'b0;
        end
    end

    wire [31:0] status = {28'b0, rx_overrun, (txq_empty && !tx_busy), rx_valid, txq_full};

    // ---------------- cycle counter + time stamps ----------------
    reg [63:0] cnt;
    reg [31:0] hi_latch, t_in, t_out;

    always @(posedge clk) begin
        if (rst) begin
            cnt <= 64'd0; hi_latch <= 32'd0; t_in <= 32'd0; t_out <= 32'd0;
        end else begin
            cnt <= wr_lo ? 64'd0 : cnt + 64'd1;
            if (rd_lo)     hi_latch <= cnt[63:32];
            if (stamp_in)  t_in     <= cnt[31:0];
            if (stamp_out) t_out    <= cnt[31:0];
        end
    end
    assign cycle_count = cnt;

    // ---------------- system ----------------
    always @(posedge clk) begin
        if (rst) begin
            exit_valid <= 1'b0; exit_code <= 32'd0;
        end else begin
            exit_valid <= wr_exit;
            if (wr_exit) exit_code <= wdata;
        end
    end

    // ---------------- read mux ----------------
    always @(*) begin
        case (addr)
            A_STATUS: rdata = status;
            A_RX:     rdata = {24'b0, rx_byte};
            A_LO:     rdata = cnt[31:0];
            A_HI:     rdata = hi_latch;
            A_TIN:    rdata = t_in;
            A_TOUT:   rdata = t_out;
            A_EXIT:   rdata = exit_code;
            A_ID:     rdata = `SYS_ID_VALUE;
            default:  rdata = 32'h0;
        endcase
    end
endmodule
