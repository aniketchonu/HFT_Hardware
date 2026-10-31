// ============================================================================
// tb_core.v - runs RISC-V programs on the real core (rtl/core/RISCV_CPU.v) with
//             the real block-RAM memories (rtl/mem/), and checks every result
//             against the Python golden model (model/rv32im_iss.py)
//
// WHY: the core is the most complicated thing we have. Checking it by looking at
// waveforms would miss things. Instead the same program runs on the Python model
// first (model/gen_core_vectors.py), which writes down what the end state must be.
// This testbench runs the program on the Verilog core and compares:
//   - all 32 registers at the end
//   - all of D-BRAM (16 KB) at the end
//   - every MMIO write, in order (address + data): UART bytes and the exit code
// A wrong forward, a missed stall, a load returning the wrong byte, an extra or
// missing store: all of them change at least one of these.
//
// One run goes through a whole list of programs ("suite"). Between programs the
// core is reset and the memories are reloaded.
//
// What is real and what is pretend:
//   I-BRAM : rtl/mem/imem_bram.v, 16 KB at 0x0000_0000, 1-cycle synchronous read
//   D-BRAM : rtl/mem/dmem_bram.v, 16 KB at 0x0001_0000, 1-cycle read, byte writes
//   MMIO   : pretend devices, on purpose: UART TX logs the byte, UART STATUS is never
//            busy (reads 4: queue not full, TX idle, like the ISS), SYS_ID, CYCLE (+HI latch, write clears; same as the real counter),
//            SYS_EXIT ends the program. The rest reads 0. With a never-busy UART the
//            timing is exact, so this testbench checks the pipeline to the cycle.
//            The real devices are tested by tb_mmio_devices.v and tb_soc.v.
//   ext_freeze : driven by the testbench. With +FREEZE=<percent> it freezes the
//            pipeline at random moments for 1..4 cycles. The results must not
//            change at all; that proves the freeze path (used by the divider in
//            Step 5) holds every stage, the PC and the BRAM addresses correctly.
//
// Checks per program:
//   C1 reset: fetch address is 0 and nothing is written while reset is held
//   C2 the program reaches SYS_EXIT before its cycle limit
//   C3 no access outside I-BRAM / D-BRAM / MMIO
//   C4 MMIO writes match the model (same count, same order, same values)
//   C5 registers x1..x31 match
//   C6 D-BRAM matches word for word
//   C7 no D-BRAM or MMIO write is issued while the pipeline is frozen
//   C8 (only without +FREEZE) the program takes EXACTLY the number of cycles the
//      timing model predicts (exp_cycles.txt): instructions + 2 per taken branch
//      or jump + 1 per MMIO read + 33 per divide + 3. Any extra stall or missing cycle fails this.
//   C9 the core raises mmio_rd_strobe exactly once per MMIO load (devices with read
//      side effects, like UART RX, rely on it)
//
// Plusargs: +VECDIR=<folder with core/>   +SUITE=<name>  (reads core/<name>.lst)
//           +FREEZE=<0..90>  percent of cycles that start a random freeze (default 0)
//           +SEED=<n>        seed for the freeze pattern (default 1)
// Each line of the .lst file is "<program folder> <max cycles>".
//
// Run:  python scripts/run_tests.py core
//       or in Vivado: simulation set sim_core_random (etc.) -> Run Simulation
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_core;
    // Phase 3 core options (docs/PHASE3_SPEC.md), passed to RISCV_CPU; all 0 = Phase 2 core.
    // scripts/run_tests.py sets them with the test's "params" (e.g. custom_l needs HAS_EMA=1).
    parameter HAS_EMA  = 0;
    parameter HAS_MAC  = 0;
    parameter DIV_KIND = 0;
    parameter CORE_KIND = 0;            // Step 28: 1 = core H's 3-stage core (RISCV_CPU3)
    localparam T        = 10;
    localparam IWORDS   = 4096;            // 16 KB
    localparam DWORDS   = 4096;            // 16 KB
    localparam DBASE    = 32'h0001_0000;
    localparam A_UART_STATUS = 32'hF000_0004;
    localparam A_CYCLE       = 32'hF000_0040;
    localparam A_CYCLE_HI    = 32'hF000_0044;
    localparam A_SYS_EXIT    = 32'hF000_00F0;
    localparam A_SYS_ID      = 32'hF000_00F4;
    localparam A_IRQ         = 32'hF000_0340;  // lane H's IRQ register (Step 28, mmio_map.vh LANE_IRQ_OFF)
    localparam MAXIRQ        = 64;
    localparam SYS_ID_VALUE  = 32'h4846_5433;
    localparam MAXLOG   = 4096;            // MMIO writes per program

    reg clk = 0, rst_n = 0;
    always #(T/2) clk = ~clk;

    // ---------------- loading buffers + expected results ----------------
    reg [31:0] load_buf [0:DWORDS-1];
    reg [31:0] exp_dmem [0:DWORDS-1];
    reg [31:0] exp_regs [0:31];

    // ---------------- the core + real memories ----------------
    wire [31:0] imem_raddr, imem_rdata;
    wire [31:0] dmem_raddr, dmem_addr, dmem_wdata, dmem_rdata, mmio_addr, mmio_wdata;
    wire [3:0]  dmem_wstrb;
    wire        dmem_we, dmem_re, mmio_en, mmio_wen, mmio_ren, mmio_rd_strobe, freeze;
    reg  [31:0] mmio_rd;
    reg         ext_freeze = 0;
    reg         irq;                    // the 3-stage core's interrupt line (the pretend IRQ device below)

    // CORE_KIND 0: the 5-stage core (rtl/core/RISCV_CPU.v); 1: core H's 3-stage core
    // (rtl/core3/RISCV_CPU3.v, Step 28). Both have the same ports (the 3-stage core has
    // irq too) and both call their register array Register_File.GPR, so every check
    // below works for either. The program folders for the 3-stage core have their own
    // exp_cycles.txt (its timing model, gen_core_vectors.py "core3" suites).
    generate
        if (CORE_KIND == 1) begin : cpu
            RISCV_CPU3 #(.DIV_KIND(DIV_KIND)) dut (
                .clk(clk), .rst_n(rst_n),
                .imem_raddr(imem_raddr), .imem_rdata(imem_rdata),
                .dmem_raddr(dmem_raddr), .dmem_addr(dmem_addr), .dmem_wdata(dmem_wdata),
                .dmem_wstrb(dmem_wstrb), .dmem_we(dmem_we), .dmem_re(dmem_re), .dmem_rdata(dmem_rdata),
                .mmio_en(mmio_en), .mmio_wen(mmio_wen), .mmio_ren(mmio_ren),
                .mmio_addr(mmio_addr), .mmio_wdata(mmio_wdata), .mmio_rd_data(mmio_rd),
                .mmio_rd_strobe(mmio_rd_strobe),
                .ext_freeze(ext_freeze), .freeze(freeze), .irq(irq));
        end else begin : cpu
            RISCV_CPU #(.HAS_EMA(HAS_EMA), .HAS_MAC(HAS_MAC), .DIV_KIND(DIV_KIND)) dut (
                .clk(clk), .rst_n(rst_n),
                .imem_raddr(imem_raddr), .imem_rdata(imem_rdata),
                .dmem_raddr(dmem_raddr), .dmem_addr(dmem_addr), .dmem_wdata(dmem_wdata),
                .dmem_wstrb(dmem_wstrb), .dmem_we(dmem_we), .dmem_re(dmem_re), .dmem_rdata(dmem_rdata),
                .mmio_en(mmio_en), .mmio_wen(mmio_wen), .mmio_ren(mmio_ren),
                .mmio_addr(mmio_addr), .mmio_wdata(mmio_wdata), .mmio_rd_data(mmio_rd),
                .mmio_rd_strobe(mmio_rd_strobe),
                .ext_freeze(ext_freeze), .freeze(freeze));
        end
    endgenerate

    imem_bram #(.WORDS(IWORDS), .AW(12)) u_imem (.clk(clk), .raddr(imem_raddr), .rdata(imem_rdata));
    dmem_bram #(.WORDS(DWORDS), .AW(12)) u_dmem (.clk(clk), .raddr(dmem_raddr), .rdata(dmem_rdata),
        .we(dmem_we), .waddr(dmem_addr), .wdata(dmem_wdata), .wstrb(dmem_wstrb));

    // pretend MMIO devices
    reg [63:0] cycle_count;          // behaves like the real counter in rtl/mmio/mmio_devices.v
    reg [31:0] cycle_hi;
    always @(*) begin
        case (mmio_addr)
            A_UART_STATUS: mmio_rd = 32'h4;              // UART never busy here: queue not full, TX idle (bit2)
            A_SYS_ID:      mmio_rd = SYS_ID_VALUE;
            A_CYCLE:       mmio_rd = cycle_count[31:0];
            A_CYCLE_HI:    mmio_rd = cycle_hi;
            A_IRQ:         mmio_rd = {30'b0, irq_enable, irq_pending};
            default:       mmio_rd = 32'h0;
        endcase
    end

    // pretend interrupt device (Step 28; only the 3-stage core has an irq input). It is
    // lane H's interrupt latch of market_regs.v (model/irq_model.py), but its "jumps"
    // come at fixed clock edges listed in the program's irq_at.txt (one decimal edge
    // number per line, counted from reset release like the model's edges). Programs
    // without irq_at.txt get no jumps.
    //   IRQ register (0xF000_0340): R bit0 pending, bit1 enable; W bit1 enable, bit0 = 1
    //   clears pending; a jump on the same edge as a clear wins. irq = pending & enable.
    reg         irq_pending, irq_enable;
    integer     edge_n, irq_list [0:MAXIRQ-1], n_irq, irq_idx;
    always @(posedge clk) begin
        if (!rst_n) begin
            irq_pending <= 1'b0; irq_enable <= 1'b0; edge_n <= 0; irq_idx <= 0;
        end else begin
            edge_n <= edge_n + 1;                          // this edge is number edge_n + 1
            if (mmio_wen && mmio_addr == A_IRQ) begin
                irq_enable <= mmio_wdata[1];
                if (mmio_wdata[0]) irq_pending <= 1'b0;
            end
            if (irq_idx < n_irq && irq_list[irq_idx] == edge_n + 1) begin
                irq_pending <= 1'b1;                       // after the write: the jump wins
                irq_idx <= irq_idx + 1;
            end
        end
    end
    always @(*) irq = irq_pending && irq_enable;

    wire i_in   = (imem_raddr < IWORDS * 4);
    wire d_in   = (dmem_addr  >= DBASE) && (dmem_addr  < DBASE + DWORDS * 4);

    // ---------------- errors ----------------
    integer errors = 0, prog_errors = 0;
    reg [8*64-1:0] prog;
    task fail(input [8*64-1:0] msg);
        begin
            errors = errors + 1; prog_errors = prog_errors + 1;
            if (prog_errors <= 8) $display("FAIL [%0s] %0s (t=%0t)", prog, msg, $time);
        end
    endtask

    // ---------------- random freeze injection ----------------
    integer freeze_pct = 0, seed = 1, freeze_left = 0, freeze_cycles = 0;
    reg     running = 0;
    always @(negedge clk) begin
        if (running && !exited && freeze_pct > 0) begin
            if (freeze_left > 0) freeze_left = freeze_left - 1;
            else if (($random(seed) & 32'h7FFF_FFFF) % 100 < freeze_pct)
                freeze_left = 1 + (($random(seed) & 32'h7FFF_FFFF) % 4);
            ext_freeze = (freeze_left > 0);
            if (ext_freeze) freeze_cycles = freeze_cycles + 1;
        end else
            ext_freeze = 0;
    end

    // ---------------- bus activity ----------------
    reg        exited  = 0;
    integer    n_log = 0, n_strobe = 0;
    reg [31:0] log_addr [0:MAXLOG-1];
    reg [31:0] log_data [0:MAXLOG-1];
    reg        bad_access_reported = 0, frozen_write_reported = 0;

    always @(posedge clk) begin
        if (!rst_n) begin cycle_count <= 0; cycle_hi <= 0; end
        else begin
            cycle_count <= (mmio_wen && mmio_addr == A_CYCLE) ? 64'd0 : cycle_count + 64'd1;
            if (mmio_rd_strobe && mmio_addr == A_CYCLE) cycle_hi <= cycle_count[63:32];
        end

        if (running && rst_n && !exited) begin
            // C3: every access must land somewhere real
            if (((dmem_we || dmem_re) && !d_in) || !i_in) begin
                if (!bad_access_reported) begin
                    $display("  fetch=%h dmem_addr=%h we=%b re=%b", imem_raddr, dmem_addr, dmem_we, dmem_re);
                    fail("C3 access outside I-BRAM / D-BRAM");
                end
                bad_access_reported = 1;
            end
            // C7: writes must not repeat while frozen
            if ((dmem_we || mmio_wen) && freeze) begin
                if (!frozen_write_reported) fail("C7 write issued while the pipeline is frozen");
                frozen_write_reported = 1;
            end
            if (mmio_rd_strobe) n_strobe = n_strobe + 1;
            // MMIO write log (the core only raises mmio_wen on the edge the store really happens)
            if (mmio_wen) begin
                if (n_log < MAXLOG) begin
                    log_addr[n_log] = mmio_addr;
                    log_data[n_log] = mmio_wdata;
                end
                n_log = n_log + 1;
                if (mmio_addr == A_SYS_EXIT) exited = 1;
            end
        end
    end

    // ---------------- per-program checking ----------------
    reg [8*512-1:0] vec_dir, suite, fname;
    reg [8*64-1:0]  name_in;
    integer lst, efd, n, max_cycles, cyc, i, k, n_prog, n_exp, exp_cyc, exp_rd;
    reg [31:0] e_addr, e_size, e_data, mask, got;

    task run_program;
        begin
            prog_errors = 0;
            rst_n = 0;                          // hold the core still while memories reload
            running = 0; exited = 0; n_log = 0; n_strobe = 0; bad_access_reported = 0; frozen_write_reported = 0;
            // load the BRAMs (through the hierarchy: same as the bitstream would)
            for (i = 0; i < DWORDS; i = i + 1) load_buf[i] = 32'h0000_0013;
            $sformat(fname, "%0s/core/%0s/imem.hex", vec_dir, prog);     $readmemh(fname, load_buf);
            for (i = 0; i < IWORDS; i = i + 1) u_imem.mem[i] = load_buf[i];
            for (i = 0; i < DWORDS; i = i + 1) load_buf[i] = 32'h0;
            $sformat(fname, "%0s/core/%0s/dmem.hex", vec_dir, prog);     $readmemh(fname, load_buf);
            for (i = 0; i < DWORDS; i = i + 1) u_dmem.mem[i] = load_buf[i];
            for (i = 0; i < DWORDS; i = i + 1) exp_dmem[i] = 0;
            $sformat(fname, "%0s/core/%0s/exp_dmem.hex", vec_dir, prog); $readmemh(fname, exp_dmem);
            for (i = 0; i < 32; i = i + 1) exp_regs[i] = 0;
            $sformat(fname, "%0s/core/%0s/exp_regs.hex", vec_dir, prog); $readmemh(fname, exp_regs);
            // the pretend interrupt device's jump edges (Step 28), if the program has them
            n_irq = 0;
            $sformat(fname, "%0s/core/%0s/irq_at.txt", vec_dir, prog);
            efd = $fopen(fname, "r");
            if (efd != 0) begin
                while (!$feof(efd) && n_irq < MAXIRQ) begin
                    n = $fscanf(efd, "%d\n", e_addr);
                    if (n == 1) begin irq_list[n_irq] = e_addr; n_irq = n_irq + 1; end
                end
                $fclose(efd);
            end

            // C1 reset
            repeat (4) begin
                @(negedge clk);
                if (dmem_we || mmio_wen) fail("C1 write while in reset");
            end
            if (imem_raddr !== 32'h0) fail("C1 fetch address is not 0 in reset");
            running = 1;
            rst_n = 1;

            // C2 run until SYS_EXIT
            cyc = 0;
            while (!exited && cyc < max_cycles) begin @(negedge clk); cyc = cyc + 1; end
            if (!exited) fail("C2 never reached SYS_EXIT (hang, or wrong branch)");
            repeat (8) @(negedge clk);          // let older instructions finish write-back
            running = 0;

            // C4 MMIO writes
            $sformat(fname, "%0s/core/%0s/exp_mmio.txt", vec_dir, prog);
            efd = $fopen(fname, "r");
            if (efd == 0) fail("cannot open exp_mmio.txt");
            n_exp = 0;
            while (efd != 0 && !$feof(efd)) begin
                n = $fscanf(efd, "%h %h %h\n", e_addr, e_size, e_data);
                if (n == 3) begin
                    mask = (e_size == 1) ? 32'hFF : (e_size == 2) ? 32'hFFFF : 32'hFFFF_FFFF;
                    if (n_exp < n_log && n_exp < MAXLOG) begin
                        got = log_data[n_exp];
                        if (log_addr[n_exp] !== e_addr || (got & mask) !== (e_data & mask)) begin
                            $display("  mmio write #%0d: got [%h]=%h, want [%h]=%h",
                                     n_exp, log_addr[n_exp], got & mask, e_addr, e_data & mask);
                            fail("C4 MMIO write differs");
                        end
                    end
                    n_exp = n_exp + 1;
                end
            end
            if (efd != 0) $fclose(efd);
            if (n_exp != n_log) begin
                $display("  core made %0d MMIO writes, model made %0d", n_log, n_exp);
                fail("C4 wrong number of MMIO writes");
            end

            // C5 registers
            for (i = 1; i < 32; i = i + 1)
                if (cpu.dut.Register_File.GPR[i] !== exp_regs[i]) begin
                    $display("  x%0d = %h, want %h", i, cpu.dut.Register_File.GPR[i], exp_regs[i]);
                    fail("C5 register differs");
                end

            // C6 D-BRAM
            k = 0;
            for (i = 0; i < DWORDS; i = i + 1)
                if (u_dmem.mem[i] !== exp_dmem[i]) begin
                    k = k + 1;
                    if (k <= 4) $display("  dmem[%h] = %h, want %h", DBASE + 4 * i, u_dmem.mem[i], exp_dmem[i]);
                end
            if (k != 0) fail("C6 D-BRAM differs");

            // C8 exact cycle count
            if (freeze_pct == 0) begin
                $sformat(fname, "%0s/core/%0s/exp_cycles.txt", vec_dir, prog);
                efd = $fopen(fname, "r");
                if (efd == 0) fail("cannot open exp_cycles.txt");
                else begin
                    n = $fscanf(efd, "%d\n%d", exp_cyc, exp_rd);
                    $fclose(efd);
                    if (n != 2) fail("bad exp_cycles.txt");
                    else if (cyc != exp_cyc) begin
                        $display("  took %0d cycles, timing model says %0d", cyc, exp_cyc);
                        fail("C8 cycle count differs from the timing model");
                    end
                end
            end

            // C9 one read strobe per MMIO load (also under random freezes)
            $sformat(fname, "%0s/core/%0s/exp_cycles.txt", vec_dir, prog);
            efd = $fopen(fname, "r");
            if (efd != 0) begin
                n = $fscanf(efd, "%d\n%d", i, exp_rd);
                $fclose(efd);
                if (n == 2 && n_strobe != exp_rd) begin
                    $display("  %0d read strobes, %0d MMIO loads", n_strobe, exp_rd);
                    fail("C9 mmio_rd_strobe not exactly once per MMIO load");
                end
            end

            if (prog_errors == 0)
                $display("ok   %0s  (%0d cycles, %0d MMIO writes)", prog, cyc, n_log);
            else
                $display("BAD  %0s  (%0d errors)", prog, prog_errors);
        end
    endtask

    initial begin
        #(T * 50_000_000);
        $display("FAIL watchdog timeout");
        $display("TEST FAILED");
        $finish;
    end

    initial begin
        if (!$value$plusargs("VECDIR=%s", vec_dir)) vec_dir = "tb/vectors";
        if (!$value$plusargs("SUITE=%s", suite))    suite   = "random";
        if (!$value$plusargs("FREEZE=%d", freeze_pct)) freeze_pct = 0;
        if (!$value$plusargs("SEED=%d", seed))          seed = 1;
        if (freeze_pct > 90) freeze_pct = 90;
        $sformat(fname, "%0s/core/%0s.lst", vec_dir, suite);
        lst = $fopen(fname, "r");
        if (lst == 0) begin
            $display("FAIL cannot open %0s (run python model/gen_core_vectors.py, check +VECDIR)", fname);
            $display("TEST FAILED");
            $finish;
        end
        n_prog = 0;
        while (!$feof(lst)) begin
            n = $fscanf(lst, "%s %d\n", name_in, max_cycles);
            if (n == 2) begin
                prog = name_in;
                run_program;
                n_prog = n_prog + 1;
            end
        end
        $fclose(lst);

        $display("suite %0s: %0d programs, %0d errors, %0d cycles frozen on purpose (FREEZE=%0d%%)",
                 suite, n_prog, errors, freeze_cycles, freeze_pct);
        if (freeze_pct > 0 && freeze_cycles == 0) begin
            $display("FAIL freeze injection was asked for but never happened"); errors = errors + 1;
        end
        if (n_prog == 0) begin $display("FAIL no programs in the list"); errors = errors + 1; end
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
