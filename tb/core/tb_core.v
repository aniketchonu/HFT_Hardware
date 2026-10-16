// ============================================================================
// tb_core.v - runs RISC-V programs on the real core (rtl/core/RISCV_CPU.v) and
//             checks every result against the Python golden model (rv32im_iss.py)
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
// What the testbench pretends to be:
//   I-BRAM : 16 KB at 0x0000_0000, answers in the same cycle (like a cache hit)
//   D-BRAM : 16 KB at 0x0001_0000, byte write strobes, same-cycle read
//   MMIO   : UART TX (logs the byte), UART STATUS (never busy), SYS_ID, CYCLE,
//            SYS_EXIT (ends the program). Everything else reads 0.
//   Cache / UART stall inputs are tied to 0 (no caches in our design).
//
// Checks per program:
//   C1 reset: PC is 0 and nothing is written while reset is held
//   C2 the program reaches SYS_EXIT before its cycle limit
//   C3 no access outside I-BRAM / D-BRAM / MMIO
//   C4 MMIO writes match the model (same count, same order, same values)
//   C5 registers x1..x31 match
//   C6 D-BRAM matches word for word
//
// Plusargs: +VECDIR=<folder with core/>   +SUITE=<name>  (reads core/<name>.lst)
// Each line of the .lst file is "<program folder> <max cycles>".
//
// Run:  python scripts/run_tests.py core
//       or in Vivado: simulation set sim_core_random (etc.) -> Run Simulation
// Pass: prints "TEST PASSED"
// ============================================================================
`timescale 1ns/1ps

module tb_core;
    localparam T        = 10;
    localparam IWORDS   = 4096;            // 16 KB
    localparam DWORDS   = 4096;            // 16 KB
    localparam DBASE    = 32'h0001_0000;
    localparam A_UART_TX     = 32'hF000_0000;
    localparam A_UART_STATUS = 32'hF000_0004;
    localparam A_CYCLE       = 32'hF000_0040;
    localparam A_SYS_EXIT    = 32'hF000_00F0;
    localparam A_SYS_ID      = 32'hF000_00F4;
    localparam SYS_ID_VALUE  = 32'h4846_5433;
    localparam MAXLOG   = 4096;            // MMIO writes per program

    reg clk = 0, rst_n = 0;
    always #(T/2) clk = ~clk;

    // ---------------- memories ----------------
    reg [31:0] imem [0:IWORDS-1];
    reg [31:0] dmem [0:DWORDS-1];
    reg [31:0] exp_dmem [0:DWORDS-1];
    reg [31:0] exp_regs [0:31];

    wire [31:0] imem_addr, dmem_addr, dmem_wdata, mmio_addr, mmio_wdata;
    wire [3:0]  dmem_wstrb;
    wire        dmem_we, dmem_re, mmio_en, mmio_wen, mmio_ren;
    reg  [31:0] mmio_rd;

    wire        i_in  = (imem_addr < IWORDS * 4);
    wire        d_in  = (dmem_addr >= DBASE) && (dmem_addr < DBASE + DWORDS * 4);
    wire [11:0] d_idx = dmem_addr[13:2];
    wire [31:0] imem_rdata = i_in ? imem[imem_addr[13:2]] : 32'h0000_0013;
    wire [31:0] dmem_rdata = d_in ? dmem[d_idx] : 32'h0;

    reg [31:0] cycle_count;
    always @(*) begin
        case (mmio_addr)
            A_UART_STATUS: mmio_rd = 32'h0;              // UART never busy here
            A_SYS_ID:      mmio_rd = SYS_ID_VALUE;
            A_CYCLE:       mmio_rd = cycle_count;
            default:       mmio_rd = 32'h0;
        endcase
    end

    RISCV_CPU dut (
        .clk(clk), .rst_n(rst_n),
        .imem_addr(imem_addr), .imem_rdata(imem_rdata),
        .dmem_addr(dmem_addr), .dmem_wdata(dmem_wdata), .dmem_wstrb(dmem_wstrb),
        .dmem_we(dmem_we), .dmem_re(dmem_re), .dmem_rdata(dmem_rdata),
        .mmio_en(mmio_en), .mmio_wen(mmio_wen), .mmio_ren(mmio_ren),
        .mmio_addr(mmio_addr), .mmio_wdata(mmio_wdata), .mmio_rd_data(mmio_rd),
        .csr_bloom_reject(1'b0), .csr_aes_op(1'b0), .csr_bloom_insert(1'b0), .csr_fuzzy_op(1'b0),
        .uart_tx_stall(1'b0),
        .icache_miss_pulse(1'b0), .dcache_miss_pulse(1'b0),
        .icache_stall(1'b0), .dcache_stall(1'b0));

    // the core repeats a frozen MEM stage while it stalls; an access only "happens"
    // on a clock edge where the pipeline moves
    wire moving = !dut.cache_stall;

    // ---------------- errors ----------------
    integer errors = 0, prog_errors = 0;
    reg [8*64-1:0] prog;
    task fail(input [8*64-1:0] msg);
        begin
            errors = errors + 1; prog_errors = prog_errors + 1;
            if (prog_errors <= 8) $display("FAIL [%0s] %0s (t=%0t)", prog, msg, $time);
        end
    endtask

    // ---------------- bus activity (running flag set by the main loop) ----------------
    reg        running = 0;
    reg        exited  = 0;
    integer    n_log = 0;
    reg [31:0] log_addr [0:MAXLOG-1];
    reg [31:0] log_data [0:MAXLOG-1];
    reg        bad_access_reported = 0;

    always @(posedge clk) begin
        if (!rst_n) cycle_count <= 0; else cycle_count <= cycle_count + 1;

        // D-BRAM write with byte strobes
        if (rst_n && dmem_we && d_in) begin
            if (dmem_wstrb[0]) dmem[d_idx][7:0]   <= dmem_wdata[7:0];
            if (dmem_wstrb[1]) dmem[d_idx][15:8]  <= dmem_wdata[15:8];
            if (dmem_wstrb[2]) dmem[d_idx][23:16] <= dmem_wdata[23:16];
            if (dmem_wstrb[3]) dmem[d_idx][31:24] <= dmem_wdata[31:24];
        end

        if (running && rst_n && !exited) begin
            // C3: every access must land somewhere real
            if (((dmem_we || dmem_re) && !d_in) || !i_in) begin
                if (!bad_access_reported) begin
                    $display("  pc=%h dmem_addr=%h we=%b re=%b", imem_addr, dmem_addr, dmem_we, dmem_re);
                    fail("C3 access outside I-BRAM / D-BRAM");
                end
                bad_access_reported = 1;
            end
            // MMIO write log
            if (mmio_wen && moving) begin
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
    integer lst, efd, n, max_cycles, cyc, i, k, n_prog, n_exp;
    reg [31:0] e_addr, e_size, e_data, mask, got;

    task run_program;
        begin
            prog_errors = 0;
            running = 0; exited = 0; n_log = 0; bad_access_reported = 0;
            rst_n = 0;                          // hold the core still while memories reload
            // load memories + expected results
            for (i = 0; i < IWORDS; i = i + 1) imem[i] = 32'h0000_0013;
            for (i = 0; i < DWORDS; i = i + 1) begin dmem[i] = 0; exp_dmem[i] = 0; end
            $sformat(fname, "%0s/core/%0s/imem.hex", vec_dir, prog);     $readmemh(fname, imem);
            $sformat(fname, "%0s/core/%0s/dmem.hex", vec_dir, prog);     $readmemh(fname, dmem);
            $sformat(fname, "%0s/core/%0s/exp_dmem.hex", vec_dir, prog); $readmemh(fname, exp_dmem);
            $sformat(fname, "%0s/core/%0s/exp_regs.hex", vec_dir, prog); $readmemh(fname, exp_regs);

            // C1 reset
            repeat (4) begin
                @(negedge clk);
                if (dmem_we || mmio_wen) fail("C1 write while in reset");
            end
            if (imem_addr !== 32'h0) fail("C1 PC is not 0 in reset");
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
                if (dut.Register_File.GPR[i] !== exp_regs[i]) begin
                    $display("  x%0d = %h, want %h", i, dut.Register_File.GPR[i], exp_regs[i]);
                    fail("C5 register differs");
                end

            // C6 D-BRAM
            k = 0;
            for (i = 0; i < DWORDS; i = i + 1)
                if (dmem[i] !== exp_dmem[i]) begin
                    k = k + 1;
                    if (k <= 4) $display("  dmem[%h] = %h, want %h", DBASE + 4 * i, dmem[i], exp_dmem[i]);
                end
            if (k != 0) fail("C6 D-BRAM differs");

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

        $display("suite %0s: %0d programs, %0d errors", suite, n_prog, errors);
        if (n_prog == 0) begin $display("FAIL no programs in the list"); errors = errors + 1; end
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end
endmodule
