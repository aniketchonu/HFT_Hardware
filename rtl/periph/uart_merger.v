// ============================================================================
// uart_merger.v - three cores, one UART: whole lines, tagged with the lane
//                 (HFT Step 15)
//
// Each core writes its text byte by byte (its UART TX register, mmio_devices.v).
// The bytes go into that core's line buffer (LINE_BYTES). The merger sends one
// buffered piece at a time over the single UART, starting with a tag:
//
//     "L: " text up to and including '\n'          a line (or the start of one)
//     "M+ " more text of the same line ...         a continuation
//
// A piece is sent when its buffer holds a whole line ('\n'), or is full, or nothing
// new has come for IDLE_FLUSH cycles (so text without '\n', like an echo, still
// gets out). A piece that ends without the line's '\n' gets "\r\n" added by the
// merger (so it shows as a line break), and the next piece of that lane is tagged
// "+". A piece is at most LINE_BYTES of text. So lines of different cores never
// mix, and the receiver (scripts/board_check.py) gets each core's exact text back:
// drop the tags and the "\r\n" the merger added. (Programs don't print "\r\n".)
//
// Lanes are served in turn (after lane k, look at k+1 first), so one busy core
// can't keep the others out.
//
// Per core: tx_full = its buffer is full (the core waits), tx_idle = everything
// it wrote has left the pin (its buffer is empty, none of its text is being
// sent, and the UART is idle).
// The receiver (RX pin) is here too; received bytes go to core L.
//
// Test: tb/periph/tb_uart_merger.v (and tb/top/tb_soc.v with three cores)
// ============================================================================
`timescale 1ns/1ps

module uart_merger #(
    parameter CLKS_PER_BIT = 434,
    parameter LINE_BYTES   = 64,
    parameter LAW          = 6,         // log2(LINE_BYTES)
    parameter IDLE_FLUSH   = 1024       // cycles without a new byte before a partial line goes out
) (
    input  wire        clk,
    input  wire        rst,             // active high

    input  wire [2:0]  tx_valid,        // [0] L, [1] M, [2] H
    input  wire [23:0] tx_byte,
    output wire [2:0]  tx_full,
    output wire [2:0]  tx_idle,

    output wire        uart_txd,
    input  wire        uart_rxd,
    output wire        rx_got,
    output wire [7:0]  rx_data
);
    localparam [2:0] S_IDLE = 3'd0, S_TAG0 = 3'd1, S_TAG1 = 3'd2, S_TAG2 = 3'd3, S_BODY = 3'd4, S_CR = 3'd5,
                     S_NL = 3'd6;
    localparam [7:0] NL = 8'h0A, CR = 8'h0D;

    reg  [2:0]  state;
    reg  [1:0]  sel;                    // the lane being sent
    reg  [LAW:0] n_body;                // text bytes of this piece so far
    reg  [2:0]  cont;                   // the lane's next piece continues a line

    // ---------------- the line buffers ----------------
    wire [2:0]  l_empty, l_full;
    wire [23:0] l_data;
    reg  [2:0]  l_pop;
    reg  [LAW:0] nl_cnt [0:2];          // '\n' bytes in each buffer
    reg  [15:0] quiet [0:2];            // cycles since the last byte came in
    wire [2:0]  ready;
    wire [20:0] l_cnt;                  // (unused) bytes in each buffer

    genvar g;
    generate
        for (g = 0; g < 3; g = g + 1) begin : lane
            sync_fifo #(.WIDTH(8), .DEPTH(LINE_BYTES), .AW(LAW)) u_buf (
                .clk(clk), .rst(rst), .wr_en(tx_valid[g]), .wr_data(tx_byte[8*g +: 8]),
                .rd_en(l_pop[g]), .rd_data(l_data[8*g +: 8]), .empty(l_empty[g]), .full(l_full[g]), .count(l_cnt[7*g +: 7]));
            assign ready[g] = !l_empty[g] && (nl_cnt[g] != 0 || l_full[g] || quiet[g] >= IDLE_FLUSH);
        end
    endgenerate
    assign tx_full = l_full;

    // ---------------- the UART: a small queue in front of the transmitter ----------------
    reg         q_wr;
    reg  [7:0]  q_byte;
    wire        q_empty, q_full, tx_busy;
    wire [7:0]  q_data;
    wire        tx_start = !q_empty && !tx_busy;
    wire [4:0]  q_cnt;                  // (unused)

    sync_fifo #(.WIDTH(8), .DEPTH(16), .AW(4)) u_q (
        .clk(clk), .rst(rst), .wr_en(q_wr), .wr_data(q_byte),
        .rd_en(tx_start), .rd_data(q_data), .empty(q_empty), .full(q_full), .count(q_cnt));
    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_tx (
        .clk(clk), .rst(rst), .data(q_data), .valid(tx_start), .busy(tx_busy), .tx(uart_txd));
    uart_rx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_rx (
        .clk(clk), .rst(rst), .rx(uart_rxd), .data(rx_data), .got(rx_got));

    wire uart_idle = q_empty && !tx_busy;
    generate
        for (g = 0; g < 3; g = g + 1) begin : idl
            assign tx_idle[g] = l_empty[g] && !(state != S_IDLE && sel == g) && uart_idle;
        end
    endgenerate

    // ---------------- which lane next: the first ready one after the last served ----------------
    reg  [1:0] last;
    reg  [1:0] pick;
    reg        any;
    always @(*) begin
        any = 1'b1;
        case (last)
            2'd0:    pick = ready[1] ? 2'd1 : ready[2] ? 2'd2 : 2'd0;
            2'd1:    pick = ready[2] ? 2'd2 : ready[0] ? 2'd0 : 2'd1;
            default: pick = ready[0] ? 2'd0 : ready[1] ? 2'd1 : 2'd2;
        endcase
        if (!ready[pick]) any = 1'b0;
    end

    // ---------------- what goes into the UART queue this cycle ----------------
    wire [7:0] cur = l_data[8*sel +: 8];
    always @(*) begin
        q_wr = 1'b0; q_byte = 8'h00; l_pop = 3'b000;
        if (!q_full) begin
            case (state)
                S_TAG0: begin q_wr = 1'b1; q_byte = (sel == 2'd0) ? "L" : (sel == 2'd1) ? "M" : "H"; end
                S_TAG1: begin q_wr = 1'b1; q_byte = cont[sel] ? "+" : ":"; end
                S_TAG2: begin q_wr = 1'b1; q_byte = " "; end
                S_BODY: if (!l_empty[sel]) begin q_wr = 1'b1; q_byte = cur; l_pop[sel] = 1'b1; end
                S_CR:   begin q_wr = 1'b1; q_byte = CR; end
                S_NL:   begin q_wr = 1'b1; q_byte = NL; end
                default: ;
            endcase
        end
    end

    integer i;
    always @(posedge clk) begin
        if (rst) begin
            state <= S_IDLE; sel <= 2'd0; last <= 2'd2; n_body <= 0; cont <= 3'b000;
            for (i = 0; i < 3; i = i + 1) begin nl_cnt[i] <= 0; quiet[i] <= 16'd0; end
        end else begin
            for (i = 0; i < 3; i = i + 1) begin
                case ({tx_valid[i] && tx_byte[8*i +: 8] == NL, l_pop[i] && l_data[8*i +: 8] == NL})
                    2'b10:   nl_cnt[i] <= nl_cnt[i] + 1'b1;
                    2'b01:   nl_cnt[i] <= nl_cnt[i] - 1'b1;
                    default: ;
                endcase
                if (tx_valid[i])                quiet[i] <= 16'd0;
                else if (quiet[i] != 16'hFFFF)  quiet[i] <= quiet[i] + 16'd1;
            end
            case (state)
                S_IDLE: if (any) begin sel <= pick; last <= pick; n_body <= 0; state <= S_TAG0; end
                S_TAG0: if (!q_full) state <= S_TAG1;
                S_TAG1: if (!q_full) state <= S_TAG2;
                S_TAG2: if (!q_full) state <= S_BODY;
                S_BODY: if (!q_full) begin
                    if (l_empty[sel]) state <= S_CR;                        // ran out mid-line
                    else if (cur == NL) begin cont[sel] <= 1'b0; state <= S_IDLE; end
                    else begin
                        n_body <= n_body + 1'b1;
                        if (n_body + 1'b1 == LINE_BYTES) state <= S_CR;     // piece at its longest
                    end
                end
                S_CR: if (!q_full) state <= S_NL;
                S_NL: if (!q_full) begin cont[sel] <= 1'b1; state <= S_IDLE; end
                default: state <= S_IDLE;
            endcase
        end
    end
endmodule
