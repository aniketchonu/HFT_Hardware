// ============================================================================
// book_side.v - one side (bids or asks) of the order book (HFT Step 9)
//
// Keeps the best DEPTH price levels of one side, sorted best first:
//   IS_BID = 1: highest price first     IS_BID = 0: lowest price first
// Level i is px[16*i +: 16] (price) and qty[16*i +: 16] (total quantity there).
// Only levels 0 .. n-1 are in use; the others are kept at 0.
//
// One operation per clock, every operation takes exactly 1 cycle:
//   op_add : price already there -> qty += q (stops at 65535)
//            new price -> inserted at its place k (k = how many levels are better),
//            levels k.. move down one; a full side loses its worst level
//            (overflow); a full side and a price worse than all -> dropped (overflow)
//   op_sub : (cancel / trade) price there -> qty -= q; at 0 or below the level is
//            removed and the levels behind it move up one;
//            price not there -> nothing changes (missing)
// overflow / missing are high during the cycle of the operation they belong to,
// so the counters in order_book.v count them on the same edge.
// All levels are compared with the new price at the same time (DEPTH comparators),
// so the time doesn't depend on where the price lands.
//
// Python reference: model/book_model.py.  Used by: order_book.v
// ============================================================================
`timescale 1ns/1ps

module book_side #(
    parameter DEPTH  = 8,
    parameter CW     = 5,               // width of the level count (DEPTH < 2^CW)
    parameter IS_BID = 1
) (
    input  wire                clk,
    input  wire                rst,     // active high
    input  wire                clear,   // empty the side
    input  wire                op_add,
    input  wire                op_sub,
    input  wire [15:0]         price,
    input  wire [15:0]         qty_in,
    output reg  [16*DEPTH-1:0] px,
    output reg  [16*DEPTH-1:0] qty,
    output reg  [CW-1:0]       n,
    output wire                overflow,    // this operation overflowed (counted on this edge)
    output wire                missing      // this operation's price wasn't there
);
    localparam [CW-1:0] FULL = DEPTH;

    // ---- compare the new price with every level at once ----
    reg [DEPTH-1:0] match, better;
    reg [CW-1:0]    k, mi;
    reg             any_match;
    reg [15:0]      mq;                  // quantity at the matching level
    integer i;

    always @(*) begin
        for (i = 0; i < DEPTH; i = i + 1) begin
            match[i]  = (i < n) && (px[16*i +: 16] == price);
            better[i] = (i < n) && (IS_BID ? (px[16*i +: 16] > price) : (px[16*i +: 16] < price));
        end
        any_match = |match;
        // the levels are sorted, so the better ones are a prefix: k = first level that is not better
        k = FULL;
        for (i = DEPTH - 1; i >= 0; i = i - 1)
            if (!better[i]) k = i[CW-1:0];
        mi = 0;
        mq = 16'd0;
        for (i = 0; i < DEPTH; i = i + 1)
            if (match[i]) begin mi = i[CW-1:0]; mq = qty[16*i +: 16]; end
    end

    // ---- next state ----
    reg [16*DEPTH-1:0] px_n, qty_n;
    reg [CW-1:0]       n_n;
    reg                ovf_n, miss_n;
    reg [16:0]         sum;

    always @(*) begin
        px_n = px; qty_n = qty; n_n = n; ovf_n = 1'b0; miss_n = 1'b0;
        sum = {1'b0, mq} + {1'b0, qty_in};
        if (op_add) begin
            if (any_match) begin
                for (i = 0; i < DEPTH; i = i + 1)
                    if (match[i]) qty_n[16*i +: 16] = sum[16] ? 16'hFFFF : sum[15:0];
            end else if (k == FULL) begin
                ovf_n = 1'b1;                                   // full and worse than every level
            end else begin
                for (i = 0; i < DEPTH; i = i + 1) begin
                    if (i[CW-1:0] == k) begin
                        px_n[16*i +: 16]  = price;
                        qty_n[16*i +: 16] = qty_in;
                    end else if (i[CW-1:0] > k) begin                   // move down one place
                        px_n[16*i +: 16]  = px[16*(i-1) +: 16];
                        qty_n[16*i +: 16] = qty[16*(i-1) +: 16];
                    end
                end
                if (n == FULL) ovf_n = 1'b1;                    // the worst level fell out
                else           n_n = n + 1'b1;
            end
        end else if (op_sub) begin
            if (!any_match) begin
                miss_n = 1'b1;
            end else if (qty_in >= mq) begin                    // level emptied: remove it
                for (i = 0; i < DEPTH; i = i + 1) begin
                    if (i[CW-1:0] >= mi) begin
                        if (i == DEPTH - 1) begin
                            px_n[16*i +: 16]  = 16'd0;
                            qty_n[16*i +: 16] = 16'd0;
                        end else begin                          // move up one place
                            px_n[16*i +: 16]  = px[16*(i+1) +: 16];
                            qty_n[16*i +: 16] = qty[16*(i+1) +: 16];
                        end
                    end
                end
                n_n = n - 1'b1;
            end else begin
                for (i = 0; i < DEPTH; i = i + 1)
                    if (match[i]) qty_n[16*i +: 16] = mq - qty_in;
            end
        end
    end

    always @(posedge clk) begin
        if (rst || clear) begin
            px <= {16*DEPTH{1'b0}}; qty <= {16*DEPTH{1'b0}}; n <= {CW{1'b0}};
        end else begin
            px <= px_n; qty <= qty_n; n <= n_n;
        end
    end
    assign overflow = ovf_n && !clear;
    assign missing  = miss_n && !clear;
endmodule
