// ============================================================================
// dispatcher.v - sends each parsed message to its lane's queue (HFT Step 12)
//
//   msg_parser --> dispatcher --> queue L / queue M / queue H
//                     ^ cls (from classifier.v, looked up on in_sym)
//
// For the message offered (in_valid):
//   cls = L, M or H  the message is pushed into that lane's queue, as soon as the
//                    queue can take it (lane_ready). If the queue is full, the
//                    message waits here, and so does the whole feed behind it:
//                    nothing is ever lost. (The other lanes keep emptying their
//                    queues meanwhile.)
//   cls = ignore     the message is taken and dropped at once, and counted.
//
// Handshake (valid/ready, like msg_parser): a message moves when in_valid && in_ready.
//   in_ready = (cls == ignore) || lane_ready[cls]
// There is no register in here: a message taken on edge k is in the queue after
// edge k.
//
// Queue data: {type[1:0], side, sym[4:0], oid[15:0], price[15:0], qty[15:0]} = 56 bits.
//
// flush: the feed is being started or stopped on this edge; whatever is taken on
//        this edge is thrown away (the queues are emptied on the same edge) and
//        not counted
// clear: counters back to 0 (a new feed starts)
// Counters (16 bits, stop at 65535): ign_cnt (dropped, class ignore) and
// lane_cnt (pushed into each lane: L [15:0], M [31:16], H [47:32]).
//
// Python reference: model/lanes_model.py.  Test: tb/feed/tb_dispatcher.v
// ============================================================================
`timescale 1ns/1ps
`include "mmio_map.vh"

module dispatcher (
    input  wire        clk,
    input  wire        rst,             // active high
    input  wire        flush,
    input  wire        clear,

    input  wire        in_valid,
    output wire        in_ready,
    input  wire [1:0]  in_type,
    input  wire        in_side,
    input  wire [4:0]  in_sym,
    input  wire [15:0] in_oid,
    input  wire [15:0] in_price,
    input  wire [15:0] in_qty,
    input  wire [1:0]  cls,             // class of in_sym

    input  wire [2:0]  lane_ready,      // [0] L, [1] M, [2] H: that queue can take a message now
    output wire [2:0]  push,            // one-hot: the message goes into that queue on this edge
    output wire [55:0] push_data,

    output reg  [15:0] ign_cnt,
    output reg  [47:0] lane_cnt
);
    localparam [1:0] C_IGN = `CLASS_IGNORE;

    wire ign = (cls == C_IGN);
    assign in_ready  = (cls == 2'd0) ? lane_ready[0] :
                       (cls == 2'd1) ? lane_ready[1] :
                       (cls == 2'd2) ? lane_ready[2] : 1'b1;
    wire   take      = in_valid && in_ready;

    assign push[0]   = take && (cls == 2'd0);
    assign push[1]   = take && (cls == 2'd1);
    assign push[2]   = take && (cls == 2'd2);
    assign push_data = {in_type, in_side, in_sym, in_oid, in_price, in_qty};

    integer l;
    always @(posedge clk) begin
        if (rst || clear) begin
            ign_cnt  <= 16'd0;
            lane_cnt <= 48'd0;
        end else if (take && !flush) begin
            if (ign && ign_cnt != 16'hFFFF) ign_cnt <= ign_cnt + 16'd1;
            for (l = 0; l < 3; l = l + 1)
                if (push[l] && lane_cnt[16*l +: 16] != 16'hFFFF)
                    lane_cnt[16*l +: 16] <= lane_cnt[16*l +: 16] + 16'd1;
        end
    end
endmodule
