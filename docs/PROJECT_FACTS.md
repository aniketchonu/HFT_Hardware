# Project facts (single source of truth)

Read this before starting any step. If code, chat or another doc disagrees with this file,
this file wins until someone updates it on purpose. Update it at the end of every step, in
the same commits as the code.

Last updated: Step 27 done: Phase 3 cores L and M on the board. `p3_bench` and `lane_demo2` print exactly what the model says, 2 runs each; 50 MHz met (WNS +0.172 ns, WHS +0.028 ns). 56 tests pass. Phases 0-2 (Steps 0-24) and the required part of Phase 3 (Steps 25-27) are complete and ran on the board. Step 28 (3-stage core H with an interrupt, optional): done in simulation behind `CORE_H_KIND` (default 0 = the Step 27 system), 63 tests pass; Vivado build and board run still to do.

---

## 1. What we are building

A trading processor on the **Nexys A7-100T** (Artix-7, ~63,400 LUTs, 240 DSPs, 135 BRAM36).
Market messages come in, hardware order books track bids and asks, and RISC-V cores decide
to buy or sell. Every path has a fixed, known number of clock cycles.

- One clock: 100 MHz board clock ÷ 2 → **50 MHz** (20 ns). Reset: CPU_RESETN button → 2-FF synchroniser.
- Full design: `docs/DESIGN.md` (the Three-Lane Heterogeneous Design, written out for outside readers).

## 2. Phases (from the design PDF)

Each phase ends with a working system. If time runs out we present the last finished phase.

| Phase | What | Working result |
|---|---|---|
| **0. Base** (current, Steps 0-11 below) | one 5-stage core cleaned up, divider with freeze, parser, one 8-level order book | one core trading one stock |
| 1. Three lanes, same parts | classifier, dispatcher, 3 FIFOs (8 msgs each), order book x3, 3 copies of the core, 3-way arbiter, mailbox, output merger | three lanes in parallel |
| 2. Lane hardware | EMA + mean reversion (L), history buffer + MAC + momentum (M), jump detector + extended risk (H), book depths 16/8/4 | three hardware strategies |
| 3. Core specialisation | `ema` instructions in core L, `mac` instructions + radix-4 divider in core M, core H swapped to 3-stage with interrupts | three different cores |
| 4. Measure and demo | perf counters, per-lane latency, UART RX live feed (if time), final regression | numbers + live demo |

Fallback order if short on time: drop UART RX live feed → radix-4 divider → interrupts (core H polls).

## 3. The three lanes (Phases 1-3)

Stocks are split **by symbol, never by price** (an order book must hold all orders of one stock).
The class of each symbol is a 32 x 2-bit table written once at start-up: 00 L, 01 M, 10 H, 11 ignore.

| | Lane L (low volatility) | Lane M (mid volatility) | Lane H (high volatility) |
|---|---|---|---|
| Strategy | mean reversion: mid vs EMA ± margin | momentum: slope of last 16 mids vs threshold | trade only on wide spread; on a jump, cool down |
| Order book depth | **16** levels per side | **8** | **4** (since Step 18) |
| Special hardware | EMA unit: `avg += (mid - avg) >>> k`, 1 cycle | 16-entry history buffer + MAC unit (DSP48) + slope FSM (~16 cycles) | price-jump detector: \|mid - prev\| > T → IRQ + cooldown |
| Risk | basic (position limit) | basic (position limit) | extended, 5 rules in 1 cycle: position, max order size, price band, rate limit (token bucket), kill switch |
| Core | **5-stage** RV32IM (`HAS_EMA = 1`) | **5-stage** RV32IM (`HAS_MAC = 1`, `DIV_KIND = 1`) | **5-stage** RV32IM by default; **3-stage** with one interrupt when `CORE_H_KIND = 1` (Step 28, from our Lab 5B design, `rtl/core3/`) |
| Custom instructions | `ema.upd rd, rs1, rs2`, `ema.rd rd` (custom-0 0x0B, funct3 000/001), done Step 26 | `mac.clr`, `mac rs1, rs2`, `mac.rd rd` (custom-1 0x2B, funct3 000/001/010), done Step 26 | none; the 3-stage core has `mret` + CSRs mstatus (MIE, MPIE), mie, mip, mtvec, mscratch, mepc, mcause (Step 28) |
| Divider | standard radix-2, 34 cycles in EX (kept: removing it would change C code and save little) | **radix-4, 18 cycles in EX** (measured) | standard radix-2, 34 cycles in EX |
| Multiplier | MUL kept (1 cycle, DSP) | MUL kept | MUL kept |

Shared: 3-way arbiter (the core waiting longest first, then **H > L > M**; a losing core freezes 1 cycle
and asks again, at most 2 cycles in a row) in front of a small **shared RAM** (1 KB at 0xF000_1000, Step 14), mailbox with KILL broadcast, cycle + per-lane latency counters, output merger → UART TX,
LEDs per lane. Each core has its **own I-BRAM and its own D-BRAM** (decided at the start of Phase 1, see
section 8), so a core's normal loads and stores never wait for another core.

Why core H is 3-stage: its code is short and branch-heavy; at the same 50 MHz a shorter pipeline loses
fewer cycles per taken branch and per interrupt. Lanes L/M run mostly straight-line maths, where the
branch saving is small. Measured in simulation (Step 28): a taken branch costs 1 cycle instead of 2, a
program ends 1 cycle sooner; in `lane_demo3` lane H reacts to a price jump 12 cycles after it with the
interrupt, against 16-58 cycles (average 37) when it polls between blocks of work (3.08x). fmax: from
the Step 28 Vivado build (to do).

## 4. Phase 0 steps (where we are)

| Step | What | Status |
|---|---|---|
| 0 | folders, shared definitions, Python models, test runner, C build flow | done |
| 1 | core into `rtl/core`, accelerators out, core vs ISS tests (2 bugs fixed) | done |
| 2 | caches → block RAM (1-cycle fetch/load), one `freeze` signal | done |
| 3 | FPU, branch predictor, accelerator leftovers out; CSRs trimmed (3 bugs fixed) | done |
| 4 | hazard unit / load-use stall removed; exact cycle-count check (C8) | done |
| 5 | radix-2 divider connected: every divide sits in EX exactly **34 cycles** (+33); MMIO stall once per load (1 bug fixed) | done |
| 6 | MMIO devices (`rtl/mmio/mmio_devices.v`: UART + 16-byte TX queue, cycle counter, SYS), `rtl/top/hft_soc.v`, full-system test | done |
| 6b | **early board check**: `top_board.v` + pins + build/program scripts + `board_check` program + `scripts/board_check.py` (board output vs model, byte for byte) | done: 50 MHz met (fix T1), board output = model byte for byte |
| 7 | the 5 C benchmarks (add, sub, sort, fib, xor) + small C library (`memcpy`, `memset`, `memcmp`, `strlen`, tiny `printf`, link `-lgcc`) + `.data` reload at every start | done (21 tests); board run moved to Step 11 (no hardware changed) |
| 8 | feed BRAM (1024 x 64) + message parser | done (25 tests): `rtl/feed/` feed_bram, msg_parser, feed_unit; not on MMIO yet |
| 9 | order book `#(DEPTH)` (8 for Phase 0) | done (28 tests): `rtl/orderbook/` order_book + book_side, DEPTH 4/8/16 tested; not on MMIO yet |
| 10 | order book on MMIO + top level; synthesis, timing, BRAM inference check | done (31 tests): `market_regs.v`, cycle-exact market model in the ISS, `book_demo`; Vivado build done in Step 11 |
| 11 | on the board: Vivado build of the full system + book_demo, benchmarks, board_check | done: 50 MHz met (WNS +0.364 ns), 10 RAMB36, 0 latches; book_demo (726 bytes) and benchmarks (516 bytes) = model byte for byte, 2 runs each; board_check = model. **Phase 0 complete** |

**We do not reorder steps.** The radix-4 divider is a Phase 3 (lane M) item, not Step 5.

## 4b. Phase 1 steps (three lanes, same parts)

Step numbers carry on from Phase 0. The board is used at the end (Step 17) only.

| Step | What | Status |
|---|---|---|
| 12 | classifier (32 x 2-bit class table) + dispatcher + 3 queues (8 messages) + 3 order books, fed by the feed unit; no cores yet | done (35 tests): `rtl/feed/` classifier, dispatcher, market_lanes; cycle model `model/lanes_model.py` |
| 13 | lane M and H registers (0xF000_0200 / 0300) and the class table (0xF000_0060) on the bus; still one core, which can read all 3 books | done (36 tests): `market_regs.v` on `market_lanes`, per-lane TIN / TOUT, 3-lane cycle-exact model in the ISS, `lanes_check` |
| 14 | memory for 3 cores (own I-BRAM + own D-BRAM each, small shared RAM) + 3-way arbiter H > L > M; ISS runs 3 cores in lockstep | done (39 tests): `rtl/mem/arbiter3.v`, `rtl/mem/shared_ram.v`, core: `mmio_req`, loads wait for their turn; `model/multi_iss.py`; `tb_tri_core` (3 real cores, exact cycles) |
| 15 | 3 cores in `hft_soc`, CORE_ID, mailbox with KILL, output merger (whole lines, tagged by lane) | done (41 tests): `hft_soc` with 3 cores, `mmio_devices` per core, `uart_merger.v`, `mailbox3.v`, `market_regs` 3 ports (lane ownership, KILL), `tri_hello` (all three cores) |
| 16 | three-lane demo: each lane trades its own stock at the same time, byte for byte against the model | done (42 tests): `sw/programs/lane_demo` (L mean reversion with an EMA, M momentum with an 8-price slope, H wide spread + cool down after a jump; position limit 4), `model/lane_demo_ref.py`; in tb_soc, tb_top_board (twice) and the board_check self-test |
| 17 | Vivado build + board run (end of Phase 1) | done: 3 cores at 50 MHz (WNS +0.146 ns), 16,042 LUTs, 8,630 FFs, 22 RAMB36, 36 DSP48, 0 latches; `lane_demo` (1,056 bytes), `tri_hello` (429), `book_demo` (726) = model byte for byte, 2 runs each. **Phase 1 complete** |

## 4c. Phase 2 steps (lane hardware)

Step numbers carry on from Phase 1. The board is used at the end (Step 24) only.

| Step | What | Status |
|---|---|---|
| 18 | book depths per lane: L 16, M 8, H 4 | done (42 tests): `LANE_L/M/H_DEPTH` + `BOOK_MAX_DEPTH` in `mmio_map.vh` (market_lanes / market_regs defaults, models, C); LEVEL past a lane's depth reads 0; book_demo / lanes_check / lane_demo check 16 levels per side |
| 19 | lane L: EMA unit (`avg += (mid - avg) >> k`, 1 cycle per book change), read through IND (+0x10) | done (44 tests): `rtl/lanes/ema_unit.v` in `market_regs`, `model/ema_model.py` (in the market model, to the cycle), `tb_ema_unit`, market_regs M9, market_probe reads IND at every clock residue and with k changed on every edge |
| 20 | lane M: history of the last 16 middle prices + MAC (DSP48) + slope, ~16 cycles, read through IND | done (46 tests): `rtl/lanes/mom_unit.v` in `market_regs` (slope = sum (2i - 15) x price[i], 17 edges after a new price, a new price restarts it), `model/mom_model.py` (stepped edge by edge in the market model), `tb_mom_unit`, market_regs M3 / M9, market_probe reads lane M's IND while slopes run and restart |
| 21 | lane H: jump detector: flag in a register + cool-down in hardware (lane H ignores its decisions for N book changes after a jump) | done (48 tests): `rtl/lanes/jump_unit.v` in `market_regs` (step = \|bid + ask - previous\|, step > T = a jump, cool-down N book changes, SIGNAL of lane H ignored while cooling; T 40, N 0 after reset), `model/jump_model.py`, `tb_jump_unit`, market_regs M3 / M9 / M10, market_probe writes lane H decisions during and outside cool-downs |
| 22 | risk checks on decisions: position limit (L, M); H: position, order size, price band, rate limit, kill switch in 1 cycle; limits in RISK (+0x30); SIGNAL = side + qty + price | done (50 tests): `rtl/lanes/risk_check.v` per lane in `market_regs` (FULL on lane H), new lane registers REJ (+0x2C), RATE (+0x34), POS (+0x38), every limit 0 = off after reset; `model/risk_model.py` (exact token bucket timing), `tb_risk_check` (both versions), market_regs M11, market_probe orders breaking each rule |
| 23 | `lane_demo2`: the three strategies on the lane hardware, side by side with the software numbers | done (51 tests): `sw/programs/lane_demo2` plays the feed twice (round 1 software, round 2 the lane units + risk checks), `model/lane_demo2_ref.py`; in tb_soc, tb_top_board (twice) and the board_check self-test. Cycles per decision (average): L 63 -> 44, M 152 -> 48, H 66 -> 51 |
| 24 | Vivado build + board run (end of Phase 2) | done: three cores + all lane hardware at 50 MHz (WNS +0.144 ns, WHS +0.048 ns, 18,422 LUTs, 9,592 FFs, 22 RAMB36, 37 DSP48, 0 latches); `lane_demo2` (1,504 bytes), `lane_demo` (1,055) and `tri_hello` (429) PASSED on the board, 2 runs each; fixed a bug in `build_board.tcl` (a file handle reused) that stopped every build since the last change of Step 17. **Phase 2 complete** |

## 4d. Phase 3 steps (different cores)

Step numbers carry on from Phase 2. The exact rules for every new instruction: `docs/PHASE3_SPEC.md`.

| Step | What | Status |
|---|---|---|
| 25 | spec for `ema.*`, `mac.*` and the radix-4 divider (agreed by the team), ISS support (per-core options `ema`, `mac`, `div_penalty`), encoders, test programs | done: `docs/PHASE3_SPEC.md`, `model/rv32im_iss.py`, `model/rv32_asm.py`, `model/multi_iss.py` (per-core options), `test_iss.py` (25 cases), `gen_core_vectors.py` suites `custom_l` (15 programs), `custom_m` (14) |
| 26 | the cores: `RISCV_CPU` parameters `HAS_EMA`, `HAS_MAC`, `DIV_KIND` (all 0 = the Phase 2 core); `hft_soc` builds L with EMA, M with MAC + radix-4, H plain; `p3_bench` | done (56 tests): `rtl/core/RISCV_CPU.v`, `rtl/core/Div_R4.v` (2 quotient bits per cycle, 18 cycles in EX, measured), tests `div_r4`, `core_custom_l`, `core_custom_m`, `core_r4`, `core_custom_freeze`; `sw/lib/custom.h`, `sw/programs/p3_bench`; 5 deliberate bugs, each caught |
| 27 | Vivado build + board run (end of the required part of Phase 3) | done: 50 MHz met (WNS +0.172 ns, WHS +0.028 ns) for `p3_bench` and `lane_demo2`; both = model byte for byte, 2 runs each; reports in `docs/results/phase3/` |
| 28 | core H: 3-stage pipeline (from our Lab 5B design) + interrupts from the jump detector | done in simulation (63 tests): `rtl/core3/` (FD / EX / WB, forwarding from WB, 1 cycle per taken branch, CSRs + `mret`, interrupt taken in FD), `hft_soc` parameter `CORE_H_KIND` (0 = 5-stage, default), lane H's latch `IRQ` (+0x40) / `IRQ_T` (+0x44) set by `jump_unit`'s new `jumped`; ISS `core3=True` with its own timing, `model/irq_model.py`; tests `py_irq_model`, `core3`, `core3_freeze`, `core3_irq`, `soc_h3`; `sw/programs/lane_demo3`. Vivado build + board run to do |

Measured in `p3_bench` (simulation = board, same numbers): EMA over 64 samples 574 cycles in C, 447 with
`ema.upd`; 32 slopes of 16 prices 4,368 cycles in C, 3,880 with `mac`; 20 divides 806 cycles on cores L / H
(radix-2), 486 on core M (radix-4). The loops around the new instructions (loads, counters, branches) cost
more than the maths they replace, so the gains are modest.

Phase 3 decisions: the custom instructions are R-type and written in C with `.insn` (no compiler change);
on a core without the unit they stay NOPs; `mac` goes down the pipe as a MUL and is added to the
accumulator in MEM, so no adder sits behind the multiplier (the core's slowest path); the custom result
shares the divider's input of the EX result mux (no extra mux level on the multiplier path); core L keeps
its divider (the old plan removed it; nothing needs that space).

Step 28 decisions: the 3-stage core is a second core (`rtl/core3/`), not a mode of `RISCV_CPU`, chosen
by `CORE_H_KIND`, so the default system is exactly the one that ran on the board; one interrupt only
(machine external, direct mode, no nesting, no exceptions: `ecall` / `ebreak` are NOPs); it is taken in
FD and never right behind a CSR instruction or during a redirect, so its timing is a fixed rule the model
can follow; the latch lives in `market_regs` next to the detector, a jump on a clear's edge wins.

Phase 2 decisions (asked at the start of Phase 2): the cores read the new hardware through lane registers
(IND), custom instructions stay in Phase 3; core H has no interrupt in Phase 2, so the jump detector
sets a flag and runs the cool-down itself; a decision carries side, quantity and price (writing just 1 or
2 still works: quantity 1 at the best price); every new unit registers its output (one cycle more, no
longer path: the margin is 0.15 ns).

## 5. The base core today (after Step 11, end of Phase 0)

- 5-stage RV32IM (IF, ID, EX, MEM, WB), top module `RISCV_CPU` in `rtl/core/RISCV_CPU.v`.
- No caches, no branch prediction, no FPU, no load-use stall. Branches/jumps resolved in EX.
- Branch decision from its own comparator (`BPU.v`), addresses/jump targets from their own adder
  (`EX_Addr`), so the multiplier is not in the next-address paths (timing fix T1, `docs/TIMING_LOG.md`).
- I-BRAM 16 KB at 0x0000_0000, D-BRAM 16 KB at 0x0001_0000 (`rtl/mem/`), 1-cycle read.
- One freeze: `freeze = mmio_stall | ext_freeze | div_stall`. Stores and MMIO writes are blocked while frozen.
- Divider (`Div_Unit.v`): radix-2, fixed 34 cycles in EX for every DIV/DIVU/REM/REMU, all spec corner cases.
- An MMIO load freezes the pipeline for exactly 1 cycle (once), to register the device data; the core
  raises `mmio_rd_strobe` in that cycle (devices with read side effects act on it).
- **Step 14:** an MMIO load takes its data only in a cycle without `ext_freeze` (a load told to wait by the
  arbiter takes it when it gets its turn); `mmio_rd_strobe` = that cycle only; new output `mmio_req` = the
  MEM-stage MMIO access wants to happen now (a load not taken yet, or a store not held by a divide),
  independent of `ext_freeze`. With `ext_freeze` = 0 nothing changes.
- **Shared RAM (Step 14):** `rtl/mem/shared_ram.v`, 256 x 32 LUT RAM at 0xF000_1000 on every core's MMIO bus,
  **word accesses only** (lw / sw), read without a clock, written on the granted store's edge. Arbiter
  `rtl/mem/arbiter3.v`: one core per cycle, the one waiting longest first (2, 1, 0 cycles), then H > L > M;
  losers get `ext_freeze` for that cycle; at most 2 waiting cycles in a row. Yosys: ~280 LUTs + 128 RAM64M.
- **A store with a divide right behind it** waits in MEM until the divide is done (the divide freezes the
  whole pipeline): it happens 33 cycles after the formula's edge. The ISS knows this since Step 14
  (`store_delay()`, used for the cycle counter restart, the market registers and the shared RAM).
- `hft_soc` (since Step 15) = **3 cores** (L 0, M 1, H 2), each with its own I-BRAM + D-BRAM +
  `mmio_devices` (UART register, its own cycle counter, SYS with CORE_ID), plus `market_regs` (3 ports),
  `mailbox3`, `shared_ram` (arbiter) and `uart_merger` (one UART). A core's MMIO read data = OR of all.
  `core_on[i]` = 0 holds core i in reset (no program); it counts as finished; its devices (counter) still
  run. Phase 0 programs run with `core_on` = 001.
  UART STATUS bits: 0 my line buffer full, 1 RX waiting (core L only), 2 TX idle (all I wrote has left
  the pin), 3 RX overrun. Cycle counter: 64-bit, LO read latches HI, write LO restarts at 0 (per core).
- **Output merger** (`rtl/periph/uart_merger.v`): 64-byte line buffer per core; a piece goes out when its
  buffer holds a '\n', is full, or has been quiet IDLE_FLUSH (1024) cycles. Pin format: "L: " / "M: " /
  "H: " + text + '\n'; a piece that ends without its '\n' gets "\r\n" from the merger and the next piece
  of that core is "X+ ". Cores served in turn. `board_check.py` and the testbenches put each core's text
  back together and compare it with the model (each core's own order is exact; how cores interleave
  depends on the UART speed and is not compared).
- **Who may use which market register** (`market_regs.v`): core L the feed, the class table, lane L, and
  lane M / H while that core has finished (or is off); core M / H only their own lane and the feed STATUS.
  Not allowed: no hit, reads 0, writes ignored. So nothing on the market ever waits.
- **Mailbox** (`rtl/mmio/mailbox3.v`, 0xF000_0050): one slot per (sender, receiver); write +4k = send to
  core k, read +4k = last message from core k; +C STATUS: bit k news from core k (read clears, with
  strobe; a send on the same edge wins), bit3 KILL; write +C bit0 = KILL (until reset): every lane
  ignores SIGNAL writes (no TOUT stamp). Model: `model/mailbox_model.py`.
- `multi_iss.py` (Step 15): market, mailbox and SYS_EXIT accesses are processed in edge order (shared RAM
  grant first, then reads, then writes), so the shared models see what the hardware sees. Lane i's
  TIN / TOUT use core i's counter (`Market.bases`).
- The ISS answers cycle-counter reads with the timing model (+2 offset; +4 after a restart), so counter
  values match the core exactly.
- CSRs: mstatus, mtvec, mepc, mcause (RW); cycle/mcycle, instret/minstret (RO). No traps.
- Board: `rtl/top/top_board.v` = MMCM (100 -> 50 MHz) + reset (CPU_RESETN and MMCM locked, 2 FFs)
  + `hft_soc` + LEDs (0 heartbeat, 1 running, 2 all running cores finished, 3 and every exit code 0,
  7:5 core L / M / H finished, 15:8 core L's exit code). `CORES` parameter: which cores have a program
  (`build_board.tcl` sets it from the program folder: m/ and h/ subfolders = cores M and H).
  Pins: `constraints/nexys_a7.xdc`. Build: `scripts/build_board.tcl [program]` (defines `BOARD_BUILD`,
  writes `board_paths.vh` with the memory image paths). How to run: `docs/BOARD.md`.
- Board program `sw/programs/board_check`: banner, SYS ID, 5 timed pieces of work (cycle deltas),
  checks, echo until 0x04. Model numbers: 2 / 5012 / 6013 / 401 / 16507 cycles.
  Yosys trial synthesis: 8 RAMB36, 12 DSP48, ~3,400 LUTs, no latches (Vivado to confirm).
- Illegal instructions do nothing (no trap).
- **C software (Step 7).** `sw/lib/`: `crt0.S` (gp, sp, copy `.data` from its saved copy, clear
  `.bss`, call main, exit code to SYS_EXIT), `linker.ld` (D-BRAM in two 8 KB halves: DROM 0x0001_0000
  = `.rodata` + saved copy of `.data` at `__data_load`; DRAM 0x0001_2000 = `.data`, `.bss`, 4 KB stack
  at the top), `hal.h` (UART, counter, exit),
  `libc.h` + `string.c` + `printf.c` (`memcpy memset memcmp strlen putchar printf`; printf does
  `%d %i %u %x %X %c %s %%`, flags `-` `0`, width). `build_sw.py` links the library into every
  program with `--gc-sections`, adds `-fno-tree-loop-distribute-patterns` for GCC, and puts each
  part at its load address. Saved programs are built with RISC-V GCC 13.2.
- **Benchmarks** `sw/programs/benchmarks` (one file each, data + answers generated by
  `model/bench_ref.py`): add 1,547 / sub 2,062 / sort 8,703 / fib 386 / xor 8,205 cycles
  (model numbers, printed by the program; whole program 38,917 cycles in `tb_core`).
- **Feed unit (Step 8, `rtl/feed/`, not connected to the core yet).** `feed_bram` 1024 x 64, `INIT_FILE`,
  1-cycle read, `re` holds. `msg_parser`: drops bad checksum (counted, checked first) and type 11
  (counted), fields out 1 cycle later, valid/ready both sides, counters saturate (16 / 8 bits),
  `flush`, `clear`. `feed_unit`: START/COUNT/STATUS registers through `reg_wen/reg_addr/reg_wdata`
  (offsets 0/4/8), plays COUNT messages (cut to 1024) at 1 per cycle while `msg_ready`; book always
  ready: feed message i handed over on edge START + 3 + i, done after START + COUNT + 3 (COUNT 0: at
  once); stop drops messages in flight; `stamp_in` = hand-over. Outputs to the book: `msg_valid`,
  `msg_ready` (in), `msg_type/side/sym/oid/price/qty`. Reference: `model/feed_model.py`.
  Yosys trial: block RAM (3 x RAMB18 with this feed), 106 FFs, ~125 LUTs.
- **Order book (Step 9, `rtl/orderbook/`, not connected to the core yet).** `order_book #(DEPTH, CW)`
  follows one symbol (`sym_sel`), two `book_side`s (bids high->low, asks low->high), price levels
  (price + total qty), no order ids. add: same price adds (cap 65535), new price inserted in order,
  full side loses its worst level / ignores a worse price (`overflow_cnt`); cancel/trade: subtract,
  remove at <= 0, missing price ignored (`missing_cnt`); trade sets `last_trade`. Every message 1 cycle
  (all levels compared at once), `msg_ready` always 1; applied on the hand-over edge, `updated` high
  the cycle after. Outputs: best bid/ask price + qty, `bid_n`/`ask_n`, counters, read port
  (`rd_side`, `rd_idx` -> `rd_px`, `rd_qty`). `clear` empties book + counters.
  Reference: `model/book_model.py`. Yosys trial (no RAM, all registers): DEPTH 8 about 2,000 LUTs and
  570 FFs; DEPTH 16 about 3,900 LUTs and 1,080 FFs; DEPTH 4 about 1,100 LUTs.
- **On the bus (Step 10).** `rtl/mmio/market_regs.v` = feed_unit + order_book (DEPTH 8) + the FEED and
  lane L registers (section 6), inside `hft_soc` next to `mmio_devices` (read data ORed; each answers 0
  outside its addresses). START or a CFG write empties the book. Lane STATUS bit0 = "book changed since
  the last STATUS read" (set by `updated`; a change on the read's edge wins). `stamp_in` = book changed
  (-> TIN), `stamp_out` = SIGNAL 1/2 written (-> TOUT). Use word stores (a byte store repeats the byte).
- **ISS models the market hardware to the cycle (`model/market_model.py`).** Store edge = model cycles
  + 4, load sample edge = model cycles + 3 (same frame as the cycle counter); message i on edge
  START + 3 + i. Checked by `soc` (market_probe reads at every residue, book_demo prints latencies):
  shifting any of these by one cycle fails the test.
- **Three lanes (Step 12, not on the bus yet).** `rtl/feed/market_lanes.v` = feed_unit -> classifier
  (32 x 2 bits, reset all ignore) -> dispatcher -> 3 queues (`sync_fifo`, 8 x 56 bits, LUT RAM) -> 3
  order books (`DEPTH_L/M/H`, 8 each for now). A lane takes its queue's oldest message every edge unless
  `hold[lane]`; a full queue makes the dispatcher and the whole feed wait. No holds: message i in its
  book on edge START + 4 + i, done after START + COUNT + 3. STATUS bit0/bit1 count the queues (done =
  feed done and queues empty). START (start or stop) empties the queues; starting clears the dispatcher
  counters (ignored, per lane). Model: `model/lanes_model.py` (clock edge by clock edge).
  Yosys trial: about 6,300 LUTs, 2,000 FFs, 24 RAM32M (queues), feed memory in block RAM.
- **On the bus with three lanes (Step 13).** `market_regs.v` now holds `market_lanes`: class table at
  0xF000_0060, lanes L / M / H at 0x100 / 0x200 / 0x300 (same layout each, plus +24 TIN and +28 TOUT
  per lane, taken from the cycle counter). START empties all three books; a lane's CFG empties only its
  book. Lane L's stamps still drive the counter's TIN / TOUT. Message i reaches its book on edge
  START + 4 + i (one edge in the queue); a stop on edge W loses the message handed to the dispatcher on
  W. **The class table resets to "ignore": every program must set it** (`class_assign()`).
- **book_demo** (`sw/programs/book_demo`, demo feed `tb/vectors/feed/feed.hex`, stock 3 -> lane L):
  since Step 13: 33 book changes seen, 14 decisions (6 buy, 8 sell), book change -> decision 16..31
  cycles, total 316; final book = Python (7 bid / 7 ask levels). 726 bytes, 28,913 cycles in the model.
  (Phase 0 / Step 11 on the board: 34 changes, 13 decisions, 16..33, total 293: one edge earlier.)
- **lanes_check** (`sw/programs/lanes_check`, Step 13): stocks 3 / 6 / 9 -> lanes L / M / H, one core goes
  round the three lanes; 7 changes seen per lane (it misses many, it is one core for three lanes),
  latencies L 20..33, M 17..32, H 22..46; all three books, counters and IGN (726) = Python
  (`lanes_exp.h`, `model/lanes_check_ref.py`). 685 bytes, 26,005 cycles in the model.
- `hal.h`: `feed_start/stop/status`, `class_assign/class_ignored`, `lane_follow/status/bid/ask/depth/
  last/counters/level/signal/tin/tout(lane, ...)`, `book_*` (= lane L), `cycles_tin/tout` (= lane L).
- Yosys trial synthesis of the whole `hft_soc` (book_demo images): about 5,500 LUTs (9%), 2,900 FFs,
  8 RAMB36 + 3 RAMB18, 12 DSP48, no latches. **Vivado (Step 11): 4,939 LUTs, 2,871 FFs, 10 RAMB36
  (the feed memory became 2 RAMB36), 12 DSP48, 0 latches, WNS +0.364 ns, WHS +0.144 ns at 50 MHz.**
- The pretend UART in the ISS and `tb_core` reads STATUS = 4 (queue not full, TX idle), so
  `uart_flush()` finishes there too.
- C programs must return 0 (all self-checks passed); `gen_core_vectors.py` refuses them otherwise.
- **Timing formula** (checked to the cycle by `tb_core.v` C8):

      cycles = instructions + 2 x (taken branches + JAL + JALR) + 1 x (MMIO loads)
               + 33 x (DIV/DIVU/REM/REMU) + 3  [+ cycles waited for the shared RAM, Step 14]

  With three cores: `model/multi_iss.py` runs them in lockstep. A shared-RAM access asks on edge
  (model cycles before it, waits included) + 4 (+ 33 for a store with a divide behind it); the arbiter's
  rules decide; every lost cycle adds 1. Checked to the cycle by `tb_tri_core.v`.
- Bugs found and fixed so far: see `rtl/core/CHANGES.md` (6 so far).

## 6. Fixed formats (master copy: `rtl/include/`)

64-bit message: `[63:62]` type (00 add, 01 cancel, 10 trade, 11 reserved), `[61]` side (0 bid, 1 ask),
`[60:56]` symbol, `[55:40]` order id, `[39:24]` price (ticks), `[23:8]` quantity, `[7:0]` checksum = XOR of bytes 7..1.

Address map: MMIO when `addr[31:28] == F`; `addr[11:8]` group (0 global, 1/2/3 lane L/M/H, F perf).

| Address | What |
|---|---|
| 0xF000_1000 | shared RAM, 1 KB, word accesses only, through the 3-way arbiter (Step 14) |
| 0xF000_0000 | UART (per core, into the output merger): +0 TX, +4 STATUS (bit0 my buffer full, bit1 RX waiting, bit2 TX idle, bit3 RX overrun; RX: core L only), +8 RX |
| 0xF000_0040 | cycle counter (per core): +0 LO, +4 HI, +8 time in, +C time out (of the core's own lane) |
| 0xF000_0050 | mailbox: +0 / +4 / +8 W send to core L / M / H, R last message from it; +C R news bits [2:0] + KILL bit3, W bit0 = KILL |
| 0xF000_0060 | classifier: +0 CLS_LO (RW, symbols 0-15, 2 bits each: 0 L, 1 M, 2 H, 3 ignore), +4 CLS_HI (symbols 16-31), +8 IGN (R, messages dropped as ignore). After reset every stock is ignore. On the bus since Step 13. |
| 0xF000_0070 | feed control: +0 START (W bit0 1 start / 0 stop), +4 COUNT (RW, max 1024), +8 STATUS (R: bit0 running, bit1 done, [15:8] reserved-type drops, [31:16] bad-checksum drops) |
| 0xF000_00F0 | system (per core): +0 EXIT (W), +4 ID = 0x48465433, +8 CORE_ID (0 L, 1 M, 2 H) |
| 0xF000_0100 / 0200 / 0300 | lane L / M / H: +0 STATUS (bit0 changed, [15:8] bid levels, [23:16] ask levels), +4 BID, +8 ASK, +C DEPTH {ask qty, bid qty}, +10 IND (lane L since Step 19: R [24:0] EMA of (bid + ask) x 256, [28:25] k, [31] valid; W [3:0] k, 3 after reset; lane M since Step 20: R [24:0] slope (signed), [29:25] prices in the history, [30] busy, [31] valid; lane H since Step 21: R [15:0] last step, [19:16] cool-down left, [27:20] jumps, [31] cooling (SIGNAL ignored), W [15:0] T, [19:16] N, 40 / 0 after reset), +14 LAST trade, +18 LEVEL (W [8] side [4:0] level; R {qty, price}), +1C CNT {missing, overflow}, +20 CFG ([4:0] stock), +24 TIN, +28 TOUT, +2C REJ (rules the last rejected decision broke: bit0 position, 1 size, 2 band, 3 rate, 4 kill, 5 cooling), +30 RISK ([7:0] position limit; lane H also [15:8] max quantity, [31:16] price band), +34 RATE (lane H: [7:0] tokens, [31:16] cycles per token), +38 POS ([15:0] position, [31:16] rejects), +3C SIGNAL (W [1:0] 1 buy / 2 sell, [7:2] 0, [15:8] qty (0 = 1), [31:16] price (0 = best); through the risk checks; accepted -> stored + TOUT; R last accepted). All three lanes exist (Step 13). |
| 0xF000_0F00 | performance counters |

## 7. To do later (don't lose these)

- **Arbiter freezes (done in Step 14):** `tb_tri_core` checks exact cycles with real `ext_freeze` from the
  arbiter. The old open mutation (the divider handing over its result while another freeze is on) is now
  caught by tri_core. Random freezes in `core_freeze` still only check results, not cycles.
- **Step 11 results (Phase 0 done):** Vivado 2025.2, `build_board.tcl -tclargs book_demo`:
  **WNS +0.364 ns, WHS +0.144 ns, 50 MHz met**, 10 RAMB36 + 0 RAMB18, 12 DSP48, 4,939 LUTs,
  2,871 FFs, 0 latches. Worst path: D-BRAM read (`u_dmem/mem_reg_2`) -> ... ->
  `EX_MEM_inst/MEM_ALU_Result_reg[3]` (the same load -> multiplier path as in 6b, a bit more margin).
  The book did not make timing worse. Board: `book_demo` PASSED (726 bytes, 2 runs identical:
  34 changes, 13 decisions, latency 16..33 cycles, final book = Python), `benchmarks` PASSED
  (516 bytes, 5 of 5, 2 runs identical, so the `.data` reload works on the board), `board_check`
  printed the model's numbers (2 / 5012 / 6013 / 401 / 16507). No T2 needed.
- **Crossed books (fixed in Step 10):** `feed_gen.py` now trades away a crossing level instead of adding
  a crossing order, and puts broken checksums only on adds, so neither the full book nor the hardware
  book (a subset of it) ever crosses. Strategies may assume best bid < best ask when both sides exist.
- **Step 6b results:** first build WNS -1.949 ns; after fix T1: **WNS +0.269 ns, TNS 0, 50 MHz met**,
  8 RAMB36, 12 DSP48, 2,891 LUTs, 2,138 FFs, 0 latches. Worst path now load -> multiplier ->
  EX/MEM register (thin margin, watch it). Board run: `board_check.py` PASSED (all 265 bytes,
  including the 5 cycle counts, identical to the model).
- **Step 10/11:** timing at 50 MHz, BRAM inference, `INIT_FILE` loading: all checked in Step 11 (above).

- **Step 17 results (Phase 1 done):** Vivado 2025.2, `build_board.tcl`. Three cores (`lane_demo`,
  `tri_hello`): **WNS +0.146 ns, WHS +0.060 ns, 50 MHz met**, 22 RAMB36, 36 DSP48, 16,042 LUTs,
  8,630 FFs, 909 LUT-RAM cells, 0 latches. One core (`book_demo`): WNS +0.176 ns, 10 RAMB36, 12 DSP48,
  9,699 LUTs, 4,429 FFs (the other two cores are left out, but the 3-port market, mailbox, merger and
  shared RAM stay). Worst path in every build: core L's D-BRAM read (`c[0].u_dmem/mem_reg_1`) ->
  multiplier -> `EX_MEM_inst/MEM_ALU_Result_reg[25]`, the same path as in Phase 0: the three-core logic
  (arbiter, merger, mailbox) added no slower path, but the margin is thinner. Board: `lane_demo` PASSED
  (1,056 bytes, cores L/M/H, 2 runs identical), `tri_hello` PASSED (429 bytes, 2 runs), `book_demo`
  PASSED (726 bytes, the Step 13 numbers: 33 changes, 14 decisions, 16..31, total 316, 2 runs).
  `lanes_check` was not run on the board (`lane_demo` covers the three lanes, with a core each).
- **Shared program memories (Step 17):** when cores run the same image, Vivado puts two identical
  program memories (read-only, one port used) into the same 4 RAMB36, one core per port: 3 x 8 + 2 - 4 =
  22. `build_board.tcl` expects 4 fewer RAMB36 per such pair. Programs with a different image per core
  (Phase 3) will use 8 per core.
- **Model edge case (not used by programs):** a stop written on the very edge the feed would finish:
  the hardware does not set done, the model says done.
- **Step 24 results (Phase 2 done):** Vivado 2025.2, `build_board.tcl`, three cores with the lane hardware
  (`lane_demo2`, `lane_demo`, `tri_hello`, the same numbers for all three builds): **WNS +0.144 ns,
  WHS +0.048 ns, 50 MHz met**, 22 RAMB36, 37 DSP48, 18,422 LUTs, 9,592 FFs, 909 LUT-RAM cells, 0 latches.
  Worst path: core H's D-BRAM read (`c[2].u_dmem/mem_reg_3`) -> multiplier ->
  `EX_MEM_inst/MEM_ALU_Result_reg[21]`, the core's own path as in Phases 0 and 1; the risk checks and the
  lane units are not the slowest path. Board: `lane_demo2` PASSED (1,504 bytes, cores L/M/H, 2 runs
  identical, core L's software vs hardware table = the model), `lane_demo` PASSED (1,055 bytes),
  `tri_hello` PASSED (429 bytes). `book_demo` not run again (covered in simulation).
- **Board runs from Ubuntu (Step 24):** Windows Vivado is run from a copy of the repository on `C:`;
  `board_check.py` needs a Windows Python with pyserial and waits only 30 s for the reset button,
  so the build / program / check commands are run one at a time.
- **Phase 2:** nothing holds a lane yet (the `hold` input of `market_lanes` is 0). If lane hardware
  ever needs the book to stand still, it uses `hold`; the queue then fills and the feed waits.

## 8. Decisions (and why)

| Decision | Why |
|---|---|
| No floating point anywhere | prices are integer ticks; fixed-point is exact and fixed-latency; soft-float is slow and data-dependent |
| No caches, no branch prediction | they make latency depend on history; we want latency you can compute on paper |
| Load-use stall removed | D-BRAM read one stage early, forwarding covers it; no new timing path |
| No full C standard library | 16 KB I-BRAM; own small library instead (Step 7: `sw/lib/libc.h`) |
| `.data` copied from a saved copy at every start | the reset button doesn't reload the BRAMs; costs 2 x the size of `.data` in D-BRAM and 8 cycles per word at start |
| D-BRAM split 8 KB / 8 KB (DROM / DRAM) in the linker script | the standard load-address mechanism (`AT>`) then works the same in GNU ld and LLVM lld; limits: `.rodata` + `.data` copy <= 8 KB, `.data` + `.bss` <= 4 KB next to the 4 KB stack |
| Benchmark answers come from Python, not from the C code | a program can't mark its own homework (`model/bench_ref.py`) |
| Order book keeps price levels, not orders | the feed's cancels/trades name a price, not an order id; fewer registers, 1-cycle updates |
| Full side: worst level falls out | keeps the best prices, which are what a strategy looks at; counted in `overflow_cnt` |
| The ISS models the market hardware to the cycle | so the core's view of a running feed (and every latency number it prints) is predicted exactly, and the board can be checked byte for byte |
| Broken checksums only on adds in generated feeds | a dropped cancel/trade would leave a stale level that can cross the book |
| Split lanes by symbol, not price | one stock's book must stay in one place |
| Classes fixed at start-up | moving a live order book between lanes is slow and error-prone |
| Class table resets to "ignore" for every stock | nothing reaches a lane by accident before the program has set the table |
| One stock per lane (Phase 1) | one book per lane; a lane may get several stocks of its class, its book keeps the one it follows. Several books per lane would be up to 32 books |
| A full lane queue makes the feed wait (no drops) | a lost cancel or trade leaves a wrong book; a slow lane briefly holding up the others is the lesser problem. Ignored stocks never wait |
| Each core gets its own I-BRAM and D-BRAM; only a small shared RAM goes through the arbiter | with one shared D-BRAM every load and store would depend on the other cores (harder to model exactly, and the arbiter would sit in the core's slowest path). Each core can run its own program (Phase 3 needs it) |
| Output merger sends whole lines, tagged by lane | three cores print at once; lines never mix and the output can still be checked byte for byte |
| The lane queues reuse `rtl/periph/sync_fifo.v` | already tested; it was written for this |
| Shared RAM on the MMIO bus (0xF000_1000), 1 KB of LUT RAM, word accesses only | MMIO loads already take a cycle to register the data, so the arbiter sits outside the core's block-RAM load path (the slowest path); LUT RAM reads without a clock, so the data is there in the same cycle |
| Each core uses its own lane; core L also the feed + class table, and other lanes once their core has finished | two cores writing one register in the same cycle would lose a write; with fixed owners nothing on the market needs an arbiter or waits; one-core programs still use all lanes (Step 15 decision) |
| UART: whole pieces tagged "L: " / "M: " / "H: ", long lines continued with "+", the merger's own line break is "\r\n" | lines of different cores never mix, and each core's text can be checked byte for byte whatever the UART speed (Step 15 decision) |
| Mailbox: one slot per (sender, receiver); KILL blocks decisions until reset | no two cores ever write the same slot; KILL is the "stop trading" switch (Step 15 decision) |
| One cycle counter per core; lane i's stamps use core i's counter | one core restarting its counter doesn't disturb the others (Step 15 decision) |
| Lane book depths 16 / 8 / 4 (Step 18): one place, `LANE_*_DEPTH` in `mmio_map.vh` | lane L's mean reversion looks at the whole book, lane H only needs the top; LEVEL keeps one layout for all lanes and reads 0 past a lane's depth, so programs can read 16 levels of any lane. Yosys: a 16-level book is ~4,000 LUTs and 16 LUT levels deep (8 levels: ~2,000 and 13), shorter than the core's load -> multiplier path |
| Lane L's EMA (Step 19): of bid + ask (2 x the middle price), 8 fraction bits, `avg += (x - avg) >>> k`, first value = x; k in IND [3:0] (3 after reset), its own register so `lane_follow()` doesn't reset it | no division; 25 bits hold any value; a falling price rounds down like Python's `>>`; updated on the same edge as STATUS bit0 and TIN, so a program that saw "changed" reads the new average; registered output (one cycle, no long path) |
| Lane M's slope (Step 20): last 16 values of bid + ask, slope = sum (2i - 15) x price[i] (the least-squares slope x 680, no division), one product per clock through a register (DSP48), 17 edges; a new price restarts the run, the last finished slope stays readable | the trend needs every price of the window, so a running update (like the EMA) doesn't fit; one multiplier used 16 times is small, and the product register keeps the path short; restarting means the slope always belongs to one history (no half-old, half-new sums) |
| Lane H's jump detector (Step 21): step = \|bid + ask - the previous one\| on every book change, step > T is a jump and starts a cool-down of N book changes; while cooling, lane H ignores SIGNAL writes (like KILL); T 40 and N 0 after reset | the rule must hold even if core H is busy or wrong, so the hardware enforces it; counting book changes (not cycles) matches the software version of lane_demo; N 0 after reset keeps the programs written before Step 21 exactly as they were (Phase 2 decision: flag + hardware cool-down) |
| Risk checks (Step 22): one `risk_check` per lane, in the same cycle as the SIGNAL write; lane H all five rules (position, size, band, token-bucket rate, kill / cooling), lanes L / M position + kill; a reject isn't stored, doesn't stamp TOUT, is counted with its reasons; every limit 0 = off; START resets positions, rejects and tokens, not the limits | the rules can't be skipped by software; checking in the write's own cycle keeps "TOUT = when the decision counted"; all-off after reset keeps the older programs exactly as before; plain 1 / 2 still means 1 at the best price (Phase 2 decision) |
| lane_demo2 (Step 23): the same feed twice in one program, software then hardware; lane L's EMA k 5 in round 2 (3 in software) | one run gives the before / after on the board too; the EMA unit sees every book change (about 5 x as many as the core does), so k 5 averages over about the same stretch of time as k 3 in software |
| Phase 2 read-out through lane registers (IND), not custom instructions | works on today's cores, no change to the core in Phase 2; custom instructions stay in Phase 3 (Phase 2 decision) |
| Jump detector: flag + cool-down in hardware | core H has no interrupt before Phase 3; the hardware cool-down needs no polling to be safe (Phase 2 decision) |
| SIGNAL = side + quantity + price | the size and price-band risk rules need them; 1 / 2 alone still means quantity 1 at the best price (Phase 2 decision) |
| Step 16 strategies in software, on identical cores | gives the "before" numbers (decisions, cycles from book change to decision) that the lane hardware of the later phases (EMA unit, MAC, jump detector) is measured against (Step 16 decision) |
| No KILL in lane_demo; a position limit per lane instead | KILL is already tested by tri_hello; the full risk rules come in their own phase (Step 16 decision) |
| Arbiter: longest waiting first, then H > L > M | fixed priority alone (or "waited last cycle first") let H and L take turns for ever while M starved (found by tb_arbiter3); with this rule nobody waits more than 2 cycles in a row |

## 9. Working rules

- Verilog-2001 only. C89 style (variables at top of block, no `for (int ...)`, `__inline__`), build uses `-std=gnu99`.
- Every module gets a self-checking testbench (prints TEST PASSED / TEST FAILED), an entry in
  `scripts/run_tests.py`, and a mutation check (break it on purpose, a test must fail).
- Golden models in Python (`model/`); hardware is compared against them, never against "looks right".
- Tests run in Vivado XSim or Icarus (`python scripts/run_tests.py [--sim iverilog]`). All must pass before a push.
- Commits: 3-5 grouped commits per step (hardware, tests, docs), delivered as a zip + `commit_stepN.sh`.
- Repo: github.com/aniketchonu/HFT_Hardware, local copy `D:\SI_git\HFT_Hardware` (WSL: `/mnt/d/SI_git/HFT_Hardware`).
- Docs in plain, simple English. README written for an outside reader.
- Don't mention where the base core came from. No AI attribution lines in commits.
- Explain what will change before changing it.
- Update `docs/Implementation_Notes.pdf` and this file at the end of every step.
- Every timing failure (negative slack) and its fix goes into `docs/TIMING_LOG.md` (T1, T2, ...).
