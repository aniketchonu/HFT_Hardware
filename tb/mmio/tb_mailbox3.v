// ============================================================================
// tb_mailbox3.v - tests rtl/mmio/mailbox3.v (messages between the cores, KILL)
//
// WHY: the cores tell each other things through the mailbox ("your turn", "stop").
// A message delivered to the wrong core, a "new" bit that clears too early or not
// at all, or a KILL that doesn't stick would make the three-core programs hang or
// trade after they were told to stop.
//
// A model inside this testbench (slots[from][to], fresh[from][to], kill) is
// compared with the hardware on every read.
//
// Tests:
//   X1 after reset: every read 0, no KILL
//   X2 each core sends to each other core: the receiver reads the value from the
//      right slot, its STATUS bit for that sender is set, reading clears it; a
//      core sending to itself changes nothing
//   X3 a read without rd_strobe (a frozen core) doesn't clear the bit; a send on
//      the same edge as the receiver's read: the read gets the old value, the bit
//      stays set
//   X4 20,000 random cycles: all three cores read and write at random, at the same
//      time; every read equals the model
//   X5 KILL from any core: STATUS bit3 for all cores, stays set, kill output high;
//      only reset clears it
//   X6 addresses outside 0xF000_0050..5F: no hit
//
// Run:  python scripts/run_tests.py mailbox3
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_mailbox3;
    localparam T = 10;
    localparam [31:0] MB = 32'hF000_0050;

    reg clk = 0, rst = 1;
    always #(T/2) clk = ~clk;

    reg  [2:0]  en = 0, wen = 0, ren = 0, stb = 0;
    reg  [95:0] addr = 0, wdata = 0;
    wire [95:0] rdata;
    wire [2:0]  hit;
    wire        kill;

    mailbox3 dut (.clk(clk), .rst(rst), .en(en), .wen(wen), .ren(ren), .rd_strobe(stb),
                  .addr(addr), .wdata(wdata), .rdata(rdata), .hit(hit), .kill(kill));

    integer errors = 0, i, j, c, q, s, r, cyc = 0, n_reads = 0, n_sends = 0;
    reg [31:0] m_msg [0:8];
    reg [8:0]  m_fresh;
    reg        m_kill;
    reg [31:0] want;

    task fail(input [8*64-1:0] msg);
        begin errors = errors + 1; if (errors <= 10) $display("FAIL %0s (cycle %0d)", msg, cyc); end
    endtask

    // compare every read that is driven this cycle with the model, then apply the edge
    always @(posedge clk) if (!rst) begin
        cyc = cyc + 1;
        if (kill !== m_kill) fail("X5 kill output differs");
        for (q = 0; q < 3; q = q + 1)
            if (en[q] && ren[q] && hit[q]) begin
                if (addr[32*q +: 4] == 4'hC) want = {28'b0, m_kill, m_fresh[6 + q], m_fresh[3 + q], m_fresh[q]};
                else if (addr[32*q +: 4] / 4 == q) want = 0;
                else want = m_msg[3 * (addr[32*q +: 4] / 4) + q];
                if (rdata[32*q +: 32] !== want) fail("X4 read differs from the model");
                n_reads = n_reads + 1;
            end
        // the edge: reads clear first, then sends set
        for (q = 0; q < 3; q = q + 1)
            if (en[q] && ren[q] && stb[q] && hit[q] && addr[32*q +: 4] != 4'hC && addr[32*q +: 4] / 4 != q)
                m_fresh[3 * (addr[32*q +: 4] / 4) + q] = 1'b0;
        for (q = 0; q < 3; q = q + 1)
            if (en[q] && wen[q] && hit[q]) begin
                if (addr[32*q +: 4] == 4'hC) begin if (wdata[32*q]) m_kill = 1'b1; end
                else if (addr[32*q +: 4] / 4 != q) begin
                    m_msg[3 * q + addr[32*q +: 4] / 4] = wdata[32*q +: 32];
                    m_fresh[3 * q + addr[32*q +: 4] / 4] = 1'b1;
                    n_sends = n_sends + 1;
                end
            end
    end

    task idle;
        begin en = 0; wen = 0; ren = 0; stb = 0; end
    endtask
    // core cc sends v to core to
    task send(input integer cc, input integer to, input [31:0] v);
        begin
            @(negedge clk); idle; en[cc] = 1; wen[cc] = 1; addr[32*cc +: 32] = MB + 4 * to; wdata[32*cc +: 32] = v;
            @(negedge clk); idle;
        end
    endtask
    // core cc reads offset o (with rd_strobe), returns the value
    task get(input integer cc, input [3:0] o, output [31:0] v);
        begin
            @(negedge clk); idle; en[cc] = 1; ren[cc] = 1; stb[cc] = 1; addr[32*cc +: 32] = MB + o;
            #1 v = rdata[32*cc +: 32];
            @(negedge clk); idle;
        end
    endtask

    reg [31:0] v;
    initial begin
        for (i = 0; i < 9; i = i + 1) m_msg[i] = 0;
        m_fresh = 0; m_kill = 0;
        repeat (2) @(negedge clk);
        rst = 0;
        // X1
        for (c = 0; c < 3; c = c + 1)
            for (i = 0; i < 16; i = i + 4) begin get(c, i, v); if (v !== 0) begin $display("  core %0d off %0d: %h", c, i, v); fail("X1 not 0 after reset"); end end
        // X2
        for (s = 0; s < 3; s = s + 1)
            for (r = 0; r < 3; r = r + 1) begin
                send(s, r, 32'hA000_0000 + 16 * s + r);
                if (s != r) begin
                    get(r, 4'hC, v); if (v[s] !== 1'b1) fail("X2 STATUS bit not set for the sender");
                    get(r, 4 * s, v); if (v !== 32'hA000_0000 + 16 * s + r) fail("X2 wrong value");
                    get(r, 4'hC, v); if (v[s] !== 1'b0) fail("X2 bit not cleared by the read");
                end else begin
                    get(r, 4'hC, v); if (v !== 0) fail("X2 a send to itself set something");
                end
            end
        // X3: a read without strobe; a send on the read's edge
        send(0, 1, 32'h1111);
        @(negedge clk); idle; en[1] = 1; ren[1] = 1; stb[1] = 0; addr[63:32] = MB;
        @(negedge clk); idle;
        get(1, 4'hC, v); if (v[0] !== 1'b1) fail("X3 bit cleared without rd_strobe");
        @(negedge clk); idle;
        en = 3'b011; ren[1] = 1; stb[1] = 1; addr[63:32] = MB;              // core M reads from L ...
        wen[0] = 1; addr[31:0] = MB + 4; wdata[31:0] = 32'h2222;           // ... while L sends again
        #1 if (rdata[63:32] !== 32'h1111) fail("X3 read on the send's edge should get the old value");
        @(negedge clk); idle;
        get(1, 4'hC, v); if (v[0] !== 1'b1) fail("X3 the send on the read's edge was lost");
        get(1, 0, v); if (v !== 32'h2222) fail("X3 new value not there");
        // X4 random
        for (i = 0; i < 20000; i = i + 1) begin
            @(negedge clk);
            for (c = 0; c < 3; c = c + 1) begin
                j = $random & 7;
                en[c] = (j != 0); wen[c] = (j >= 5); ren[c] = (j >= 1 && j < 5); stb[c] = ren[c] && ($random & 3) != 0;
                addr[32*c +: 32] = (($random & 15) == 0) ? 32'hF000_0060 : MB + 4 * ($random % 3 & 3);
                wdata[32*c +: 32] = $random;
                if (addr[32*c +: 4] == 4'hC) wdata[32*c] = 1'b0;                // no KILL yet
            end
        end
        @(negedge clk); idle;
        if (n_sends < 3000 || n_reads < 10000) fail("X4 random run too thin");
        // X5 KILL from core H
        send(2, 3, 1);
        for (c = 0; c < 3; c = c + 1) begin get(c, 4'hC, v); if (v[3] !== 1'b1) fail("X5 KILL bit not seen by every core"); end
        send(0, 3, 0);                                    // a STATUS write with bit0 = 0 doesn't clear it
        repeat (5) @(negedge clk);
        if (kill !== 1'b1) fail("X5 KILL did not stay set");
        @(negedge clk); rst = 1; @(negedge clk); rst = 0; m_kill = 0; m_fresh = 0;
        for (i = 0; i < 9; i = i + 1) m_msg[i] = 0;
        if (kill !== 1'b0) fail("X5 reset did not clear KILL");
        // X6
        @(negedge clk); en = 3'b111;
        addr = {32'hF000_0040, 32'hF000_0060, 32'hF000_0150};
        #1 if (hit !== 3'b000) fail("X6 hit outside the mailbox");
        addr = {32'hF000_005C, 32'hF000_0050, 32'hF000_0058};
        #1 if (hit !== 3'b111) fail("X6 no hit inside the mailbox");
        @(negedge clk); idle;

        if (errors == 0) $display("ok   mailbox3: %0d sends, %0d reads checked against the model, KILL", n_sends, n_reads);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
