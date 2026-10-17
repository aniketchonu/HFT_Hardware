// ============================================================================
// sync_fifo.v - small first-in first-out buffer, one clock
//
// Used for the UART transmit queue (Step 6) and, later, the per-lane message
// FIFOs (Phase 1).
//
// "First word fall through": rd_data always shows the oldest entry while
// empty = 0, so the reader looks at rd_data and pulses rd_en to drop it.
// Writing when full or reading when empty does nothing (and changes nothing).
// Writing and reading on the same edge works, also when full (one leaves, one
// enters) and when empty (the read is ignored, the write goes in).
//
// DEPTH must be a power of 2. Uses LUT RAM (it's small).
// Test: tb/periph/tb_sync_fifo.v
// ============================================================================
`timescale 1ns/1ps

module sync_fifo #(
    parameter WIDTH = 8,
    parameter DEPTH = 16,
    parameter AW    = 4                 // log2(DEPTH)
) (
    input  wire             clk,
    input  wire             rst,        // active high, synchronous: empties the FIFO
    input  wire             wr_en,
    input  wire [WIDTH-1:0] wr_data,
    input  wire             rd_en,
    output wire [WIDTH-1:0] rd_data,
    output wire             empty,
    output wire             full,
    output wire [AW:0]      count
);
    reg [WIDTH-1:0] mem [0:DEPTH-1];
    reg [AW:0]      wr_ptr, rd_ptr;     // one extra bit tells full from empty

    wire do_rd = rd_en && !empty;
    wire do_wr = wr_en && (!full || do_rd);

    always @(posedge clk) begin
        if (rst) begin
            wr_ptr <= 0;
            rd_ptr <= 0;
        end else begin
            if (do_wr) begin
                mem[wr_ptr[AW-1:0]] <= wr_data;
                wr_ptr <= wr_ptr + 1'b1;
            end
            if (do_rd) rd_ptr <= rd_ptr + 1'b1;
        end
    end

    assign count   = wr_ptr - rd_ptr;
    assign empty   = (wr_ptr == rd_ptr);
    assign full    = (count == DEPTH);
    assign rd_data = mem[rd_ptr[AW-1:0]];
endmodule
