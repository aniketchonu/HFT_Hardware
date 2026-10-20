// ============================================================================
// feed_unit.v - plays a market feed from the feed memory into the order book
//               (HFT Step 8)
//
//   feed_bram (1024 x 64) --> msg_parser --> order book (Step 9)
//       ^ read address idx                   msg_* outputs, valid/ready
//
// Controlled by three registers (the FEED_CTRL block of rtl/include/mmio_map.vh;
// Step 10 connects them to the core's MMIO bus, until then the testbench drives
// reg_wen / reg_addr / reg_wdata itself):
//
//   +0 START  (W) bit0 = 1: start from message 0 (also restarts a running feed;
//                           clears done and the drop counters)
//                 bit0 = 0: stop now (messages in flight are dropped)
//   +4 COUNT  (W) how many messages to play; more than 1024 is cut to 1024
//      COUNT  (R) the COUNT in use
//   +8 STATUS (R) bit0 running, bit1 done, [15:8] reserved-type messages dropped,
//                 [31:16] bad checksums dropped
//
// Timing (order book always ready): START written on edge 0 -> feed message i
// is handed over on edge 3 + i (dropped messages leave a gap). The feed is done
// after edge COUNT + 3 (COUNT = 0: done at once). One message per cycle; when
// the order book isn't ready, everything waits, nothing is lost or repeated.
// stamp_in pulses on every hand-over (for the cycle counter's "time in").
//
// Python reference: model/feed_model.py.  Test: tb/feed/tb_feed_unit.v
// ============================================================================
`timescale 1ns/1ps
`include "mmio_map.vh"

module feed_unit #(
    parameter INIT_FILE = "",
    parameter DEPTH     = 1024,
    parameter AW        = 10
) (
    input  wire        clk,
    input  wire        rst,             // active high

    // registers
    input  wire        reg_wen,         // one-cycle write
    input  wire [3:0]  reg_addr,        // byte offset inside the block: 0, 4, 8
    input  wire [31:0] reg_wdata,
    output reg  [31:0] reg_rdata,       // combinational from reg_addr

    // to the order book
    output wire        msg_valid,
    input  wire        msg_ready,
    output wire [1:0]  msg_type,
    output wire        msg_side,
    output wire [4:0]  msg_sym,
    output wire [15:0] msg_oid,
    output wire [15:0] msg_price,
    output wire [15:0] msg_qty,

    output wire        stamp_in,
    output reg         running,
    output reg         done,
    output wire [31:0] status           // the STATUS register, whatever reg_addr says (Step 15)
);
    localparam [7:0] OFF_START  = `FEED_START_OFF;
    localparam [7:0] OFF_COUNT  = `FEED_COUNT_OFF;
    localparam [7:0] OFF_STATUS = `FEED_STATUS_OFF;
    localparam [3:0] R_START  = OFF_START[3:0];
    localparam [3:0] R_COUNT  = OFF_COUNT[3:0];
    localparam [3:0] R_STATUS = OFF_STATUS[3:0];
    localparam [AW:0] MAX_COUNT = DEPTH;

    wire wr_start = reg_wen && (reg_addr == R_START);
    wire wr_count = reg_wen && (reg_addr == R_COUNT);
    wire go       = wr_start &&  reg_wdata[0];
    wire stop     = wr_start && !reg_wdata[0];

    reg  [AW:0] count;                  // 0 .. DEPTH
    reg  [AW:0] idx;                    // next message to read
    reg         a_valid;                // feed_bram output holds a message for the parser

    wire        p_in_ready, p_out_valid;
    wire [15:0] bad_chk;
    wire [7:0]  bad_type;
    wire [63:0] word;

    // read the next message when there is one and the BRAM output is free
    wire issue = running && !wr_start && (idx < count) && (!a_valid || p_in_ready);

    feed_bram #(.DEPTH(DEPTH), .AW(AW), .INIT_FILE(INIT_FILE)) u_mem (
        .clk(clk), .re(issue), .raddr(idx[AW-1:0]), .rdata(word));

    msg_parser u_parse (
        .clk(clk), .rst(rst), .flush(wr_start), .clear(go),
        .in_valid(a_valid && !wr_start), .in_msg(word), .in_ready(p_in_ready),
        .out_valid(p_out_valid), .out_ready(msg_ready),
        .out_type(msg_type), .out_side(msg_side), .out_sym(msg_sym),
        .out_oid(msg_oid), .out_price(msg_price), .out_qty(msg_qty),
        .bad_chk(bad_chk), .bad_type(bad_type));

    assign msg_valid = p_out_valid;
    assign stamp_in  = p_out_valid && msg_ready;

    wire all_out = (idx == count) && !a_valid && !p_out_valid;

    always @(posedge clk) begin
        if (rst) begin
            count <= 0; idx <= 0; a_valid <= 1'b0; running <= 1'b0; done <= 1'b0;
        end else begin
            if (wr_count)
                count <= (reg_wdata > MAX_COUNT) ? MAX_COUNT : reg_wdata[AW:0];
            if (go) begin
                idx     <= 0;
                a_valid <= 1'b0;
                running <= (count != 0);
                done    <= (count == 0);
            end else if (stop) begin
                a_valid <= 1'b0;
                running <= 1'b0;
            end else begin
                if (issue) begin
                    idx     <= idx + 1'b1;
                    a_valid <= 1'b1;
                end else if (a_valid && p_in_ready) begin
                    a_valid <= 1'b0;
                end
                if (running && all_out) begin
                    running <= 1'b0;
                    done    <= 1'b1;
                end
            end
        end
    end

    assign status = {bad_chk, bad_type, 6'b0, done, running};

    always @(*) begin
        case (reg_addr)
            R_COUNT:  reg_rdata = {{(31 - AW){1'b0}}, count};
            R_STATUS: reg_rdata = status;
            default:  reg_rdata = 32'h0;
        endcase
    end
endmodule
