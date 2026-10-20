// ============================================================================
// mailbox3.v - messages between the three cores, and the KILL switch (HFT Step 15)
//
// On every core's MMIO bus at 0xF000_0050 (rtl/include/mmio_map.vh, MB_*):
//   +0 / +4 / +8   W: send a 32-bit message to core L / M / H
//                  R: the last message core L / M / H sent to me
//   +C STATUS      R: bit k = a new message from core k is waiting (k = 0 L, 1 M, 2 H);
//                     reading it from +4k clears the bit. bit3 = KILL
//                  W: bit0 = 1 sets KILL
// There is one slot for every (sender, receiver) pair, so two cores can never
// write the same slot: no arbitration, nothing waits. A second message before the
// first was read replaces it (the bit stays set). A message sent on the same edge
// as the receiver's read: the read gets the old value, the bit stays set.
// A core sending to itself, or reading from itself: ignored / 0.
//
// KILL stays set until reset. While it is set, every lane ignores SIGNAL writes
// (market_regs.v): no more decisions leave the chip.
//
// Bus timing as everywhere: one-cycle wen per store; rdata combinational; a read
// with a side effect acts only with rd_strobe.
//
// Python reference: model/multi_iss.py (Mailbox).  Test: tb/mmio/tb_mailbox3.v
// ============================================================================
`timescale 1ns/1ps
`include "mmio_map.vh"

module mailbox3 (
    input  wire        clk,
    input  wire        rst,             // active high

    // the three cores' MMIO buses: [0] L, [1] M, [2] H
    input  wire [2:0]  en,
    input  wire [2:0]  wen,
    input  wire [2:0]  ren,
    input  wire [2:0]  rd_strobe,
    input  wire [95:0] addr,
    input  wire [95:0] wdata,
    output reg  [95:0] rdata,
    output wire [2:0]  hit,
    output reg         kill
);
    localparam [31:0] BASE = `ADDR_MAILBOX;
    localparam [7:0]  O_ST = `MB_STATUS_OFF;

    reg [287:0] msg;                    // slot 3*from + to at [32*slot +: 32]
    reg [8:0]  fresh;                   // fresh[3*from + to]

    wire [11:0] offs;                   // addr[3:0] of each core
    genvar g;
    generate
        for (g = 0; g < 3; g = g + 1) begin : dec
            assign hit[g] = en[g] && (addr[32*g + 4 +: 28] == BASE[31:4]);
            assign offs[4*g +: 4] = addr[32*g +: 4];
        end
    endgenerate

    integer s, r;
    always @(posedge clk) begin
        if (rst) begin
            fresh <= 9'd0; kill <= 1'b0;
            msg <= 288'd0;
        end else begin
            for (r = 0; r < 3; r = r + 1)            // reads first: a send on the same edge wins
                for (s = 0; s < 3; s = s + 1)
                    if (hit[r] && ren[r] && rd_strobe[r] && {28'd0, offs[4*r +: 4]} == 4*s && s != r) fresh[3*s + r] <= 1'b0;
            for (s = 0; s < 3; s = s + 1) begin
                for (r = 0; r < 3; r = r + 1)
                    if (hit[s] && wen[s] && {28'd0, offs[4*s +: 4]} == 4*r && s != r) begin
                        msg[32*(3*s + r) +: 32] <= wdata[32*s +: 32];
                        fresh[3*s + r] <= 1'b1;
                    end
                if (hit[s] && wen[s] && offs[4*s +: 4] == O_ST[3:0] && wdata[32*s]) kill <= 1'b1;
            end
        end
    end

    always @(*) begin
        for (r = 0; r < 3; r = r + 1) begin
            rdata[32*r +: 32] = 32'h0;
            if (hit[r]) begin
                if (offs[4*r +: 4] == O_ST[3:0])
                    rdata[32*r +: 32] = {28'b0, kill, fresh[3*2 + r], fresh[3*1 + r], fresh[3*0 + r]};
                else
                    for (s = 0; s < 3; s = s + 1)
                        if ({28'd0, offs[4*r +: 4]} == 4*s && s != r) rdata[32*r +: 32] = msg[32*(3*s + r) +: 32];
            end
        end
    end
endmodule
