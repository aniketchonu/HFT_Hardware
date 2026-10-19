// ============================================================================
// tb_tri_core.v - three real cores (rtl/core/RISCV_CPU.v), each with its own
//                 I-BRAM and D-BRAM, sharing rtl/mem/shared_ram.v through the
//                 3-way arbiter (HFT Step 14)
//
// WHY: with three cores, a core's timing depends on the others: when two want the
// shared RAM in the same cycle, one waits. That has to be exactly what the model
// says (model/multi_iss.py), or the latency numbers of Phase 1 can't be trusted.
// And no access may be lost, doubled or reordered.
//
// For every case of tb/vectors/tri/cases.lst (model/gen_tri_vectors.py): all memories
// are loaded, the three cores start from the same reset, and each runs until its
// SYS_EXIT store (the only other MMIO address). Then:
//   T1 each core reaches SYS_EXIT, with the model's exit code
//   T2 each core exits on EXACTLY the model's cycle (counted from reset release),
//      waits included: one cycle more or less anywhere fails
//   T3 each core waited (freeze from the arbiter) exactly as many cycles as the model
//   T4 registers x1..x31 of each core = model
//   T5 each core's D-BRAM = model (16 KB each)
//   T6 the shared RAM = model at the end (the order of the accesses was right)
//   T7 at most one core gets the RAM per cycle; a frozen core never writes (D-BRAM,
//      MMIO); only granted stores write the shared RAM
//   T8 each MMIO load raises mmio_rd_strobe exactly once (also when it had to wait)
//   T9 no core waits more than 2 cycles in a row
//
// Run:  python scripts/run_tests.py tri_core
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_tri_core;
    localparam T = 10, IWORDS = 4096, DWORDS = 4096, SWORDS = 256;
    localparam [31:0] A_SYS_EXIT = 32'hF000_00F0;

    reg clk = 0, rst_n = 0;
    always #(T/2) clk = ~clk;

    // ---------------- three cores ----------------
    wire [95:0] imem_raddr, imem_rdata, dmem_raddr, dmem_addr, dmem_wdata, dmem_rdata;
    wire [95:0] mmio_addr, mmio_wdata, sh_rdata;
    wire [11:0] dmem_wstrb;
    wire [2:0]  dmem_we, dmem_re, mmio_en, mmio_wen, mmio_ren, mmio_strobe, mmio_req, freeze, sh_hit, sh_wait;

    genvar g;
    generate
        for (g = 0; g < 3; g = g + 1) begin : c
            RISCV_CPU cpu (
                .clk(clk), .rst_n(rst_n),
                .imem_raddr(imem_raddr[32*g +: 32]), .imem_rdata(imem_rdata[32*g +: 32]),
                .dmem_raddr(dmem_raddr[32*g +: 32]), .dmem_addr(dmem_addr[32*g +: 32]),
                .dmem_wdata(dmem_wdata[32*g +: 32]), .dmem_wstrb(dmem_wstrb[4*g +: 4]),
                .dmem_we(dmem_we[g]), .dmem_re(dmem_re[g]), .dmem_rdata(dmem_rdata[32*g +: 32]),
                .mmio_en(mmio_en[g]), .mmio_wen(mmio_wen[g]), .mmio_ren(mmio_ren[g]),
                .mmio_addr(mmio_addr[32*g +: 32]), .mmio_wdata(mmio_wdata[32*g +: 32]),
                .mmio_rd_data(sh_rdata[32*g +: 32]), .mmio_rd_strobe(mmio_strobe[g]), .mmio_req(mmio_req[g]),
                .ext_freeze(sh_wait[g]), .freeze(freeze[g]));
            imem_bram #(.WORDS(IWORDS), .AW(12)) u_imem (.clk(clk), .raddr(imem_raddr[32*g +: 32]),
                .rdata(imem_rdata[32*g +: 32]));
            dmem_bram #(.WORDS(DWORDS), .AW(12)) u_dmem (.clk(clk), .raddr(dmem_raddr[32*g +: 32]),
                .rdata(dmem_rdata[32*g +: 32]), .we(dmem_we[g]), .waddr(dmem_addr[32*g +: 32]),
                .wdata(dmem_wdata[32*g +: 32]), .wstrb(dmem_wstrb[4*g +: 4]));
        end
    endgenerate

    shared_ram u_sh (.clk(clk), .rst(!rst_n), .en(mmio_en), .req(mmio_req), .wen(mmio_wen),
        .addr(mmio_addr), .wdata(mmio_wdata), .rdata(sh_rdata), .hit(sh_hit), .freeze(sh_wait));

    // ---------------- watchers ----------------
    integer errors = 0, case_err = 0, cyc = 0, i, k, l, n, lst, efd, limit, n_cases = 0;
    integer exit_cyc [0:2], waits [0:2], loads [0:2], strobes [0:2], run_w [0:2], exp_c, exp_w;
    reg     running = 0;
    reg [2:0]  exited;
    reg [31:0] exit_code [0:2];
    reg [31:0] buf_i [0:DWORDS-1];
    reg [31:0] exp_regs [0:31];
    reg [31:0] exp_sh [0:SWORDS-1];
    reg [8*64-1:0]  cname;
    reg [8*512-1:0] vec_dir, fname;

    task fail(input [8*72-1:0] msg);
        begin
            errors = errors + 1; case_err = case_err + 1;
            if (case_err <= 6) $display("FAIL [%0s] %0s (cycle %0d)", cname, msg, cyc);
        end
    endtask

    always @(posedge clk) if (running) begin
        if ((u_sh.grant & (u_sh.grant - 3'd1)) != 3'b000) fail("T7 two cores granted in one cycle");
        for (l = 0; l < 3; l = l + 1) begin
            if (sh_wait[l]) waits[l] = waits[l] + 1;
            run_w[l] = sh_wait[l] ? run_w[l] + 1 : 0;
            if (run_w[l] > 2) fail("T9 a core waited more than 2 cycles in a row");
            if (mmio_strobe[l]) strobes[l] = strobes[l] + 1;
            // a load leaves MEM: count it when the core moves on (freeze low) with a load there
            if (mmio_ren[l] && !freeze[l]) loads[l] = loads[l] + 1;
            if ((dmem_we[l] || mmio_wen[l]) && freeze[l]) fail("T7 a write while frozen");
            if (mmio_wen[l] && sh_hit[l] && !u_sh.grant[l]) fail("T7 shared store without grant");
            if (mmio_wen[l] && mmio_addr[32*l +: 32] == A_SYS_EXIT && !exited[l]) begin
                exited[l] = 1'b1; exit_code[l] = mmio_wdata[32*l +: 32];
            end
        end
    end

    initial begin
        #(T * 3_000_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        $sformat(fname, "%0s/tri/cases.lst", vec_dir);
        lst = $fopen(fname, "r");
        if (lst == 0) begin
            $display("FAIL cannot open %0s (run python model/gen_tri_vectors.py)", fname);
            $display("TEST FAILED");
            $finish;
        end
        while (!$feof(lst)) begin
            n = $fscanf(lst, "%s %d\n", cname, limit);
            if (n == 2) begin
                case_err = 0;
                rst_n = 0;
                @(negedge clk);
                // load the memories (through the hierarchy, as the bitstream would)
                for (l = 0; l < 3; l = l + 1) begin
                    for (i = 0; i < IWORDS; i = i + 1) buf_i[i] = 32'h0000_0013;
                    $sformat(fname, "%0s/tri/%0s/c%0d/imem.hex", vec_dir, cname, l); $readmemh(fname, buf_i);
                    for (i = 0; i < IWORDS; i = i + 1)
                        case (l) 0: c[0].u_imem.mem[i] = buf_i[i]; 1: c[1].u_imem.mem[i] = buf_i[i];
                                 default: c[2].u_imem.mem[i] = buf_i[i]; endcase
                    for (i = 0; i < DWORDS; i = i + 1) buf_i[i] = 32'h0;
                    $sformat(fname, "%0s/tri/%0s/c%0d/dmem.hex", vec_dir, cname, l); $readmemh(fname, buf_i);
                    for (i = 0; i < DWORDS; i = i + 1)
                        case (l) 0: c[0].u_dmem.mem[i] = buf_i[i]; 1: c[1].u_dmem.mem[i] = buf_i[i];
                                 default: c[2].u_dmem.mem[i] = buf_i[i]; endcase
                    exit_cyc[l] = -1; waits[l] = 0; loads[l] = 0; strobes[l] = 0; exit_code[l] = 0; run_w[l] = 0;
                end
                for (i = 0; i < SWORDS; i = i + 1) u_sh.mem[i] = 32'h0;
                exited = 3'b000;
                repeat (4) @(negedge clk);
                running = 1; rst_n = 1; cyc = 0;
                while (exited != 3'b111 && cyc < limit) begin
                    @(negedge clk); cyc = cyc + 1;
                    for (l = 0; l < 3; l = l + 1)
                        if (exited[l] && exit_cyc[l] < 0) exit_cyc[l] = cyc;
                end
                repeat (8) @(negedge clk);              // older instructions finish write-back
                running = 0;
                // T1 - T5 per core
                for (l = 0; l < 3; l = l + 1) begin
                    $sformat(fname, "%0s/tri/%0s/c%0d/exp_cycles.txt", vec_dir, cname, l);
                    efd = $fopen(fname, "r"); n = $fscanf(efd, "%d %d", exp_c, exp_w); $fclose(efd);
                    for (i = 0; i < 32; i = i + 1) exp_regs[i] = 32'h0;
                    $sformat(fname, "%0s/tri/%0s/c%0d/exp_regs.hex", vec_dir, cname, l); $readmemh(fname, exp_regs);
                    if (!exited[l]) fail("T1 a core never reached SYS_EXIT");
                    else if (exit_code[l] !== exp_regs[10]) fail("T1 exit code differs");
                    if (exit_cyc[l] != exp_c) begin
                        $display("  core %0d: exit on cycle %0d, model %0d", l, exit_cyc[l], exp_c);
                        fail("T2 exit cycle differs from the model");
                    end
                    if (waits[l] != exp_w) begin
                        $display("  core %0d: waited %0d cycles, model %0d", l, waits[l], exp_w);
                        fail("T3 waiting differs from the model");
                    end
                    if (strobes[l] != loads[l]) fail("T8 not one rd_strobe per MMIO load");
                    for (i = 1; i < 32; i = i + 1) begin
                        case (l) 0: buf_i[0] = c[0].cpu.Register_File.GPR[i]; 1: buf_i[0] = c[1].cpu.Register_File.GPR[i];
                                 default: buf_i[0] = c[2].cpu.Register_File.GPR[i]; endcase
                        if (buf_i[0] !== exp_regs[i]) begin
                            if (case_err < 3) $display("  core %0d x%0d = %h, want %h", l, i, buf_i[0], exp_regs[i]);
                            fail("T4 register differs");
                        end
                    end
                    for (i = 0; i < DWORDS; i = i + 1) buf_i[i] = 32'h0;
                    $sformat(fname, "%0s/tri/%0s/c%0d/exp_dmem.hex", vec_dir, cname, l); $readmemh(fname, buf_i);
                    k = 0;
                    for (i = 0; i < DWORDS; i = i + 1)
                        case (l) 0: if (c[0].u_dmem.mem[i] !== buf_i[i]) k = k + 1;
                                 1: if (c[1].u_dmem.mem[i] !== buf_i[i]) k = k + 1;
                                 default: if (c[2].u_dmem.mem[i] !== buf_i[i]) k = k + 1; endcase
                    if (k != 0) fail("T5 D-BRAM differs");
                end
                // T6 shared RAM
                for (i = 0; i < SWORDS; i = i + 1) exp_sh[i] = 32'h0;
                $sformat(fname, "%0s/tri/%0s/exp_shared.hex", vec_dir, cname); $readmemh(fname, exp_sh);
                k = 0;
                for (i = 0; i < SWORDS; i = i + 1) if (u_sh.mem[i] !== exp_sh[i]) begin k = k + 1; if (k < 3) $display("  shared[%0d] = %h, want %h", i, u_sh.mem[i], exp_sh[i]); end
                if (k != 0) fail("T6 shared RAM differs");
                if (case_err == 0)
                    $display("ok   %0s: exit on cycles %0d / %0d / %0d, waited %0d / %0d / %0d (= model)",
                             cname, exit_cyc[0], exit_cyc[1], exit_cyc[2], waits[0], waits[1], waits[2]);
                n_cases = n_cases + 1;
            end
        end
        $fclose(lst);
        if (n_cases < 13) begin cname = "cases"; fail("too few cases"); end
        $display("%0d cases, %0d errors", n_cases, errors);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
