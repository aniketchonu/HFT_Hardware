# HFT on RISC-V

A trading processor for the Digilent Nexys A7-100T FPGA board. Market messages come in, hardware order books keep track of the bids and asks, and RISC-V cores decide whether to buy or sell. Every step takes a fixed, known number of clock cycles, so the time from message to decision is the same every time.

There are three RISC-V cores, one per lane, all 5-stage RV32IM pipelines written in plain Verilog-2001. Since Phase 3 they are not identical: core L has two extra instructions for a running average (`ema.upd`, `ema.rd`), core M has multiply-accumulate instructions (`mac.clr`, `mac`, `mac.rd`) and a faster divider, and core H is the plain core. Optionally (Step 28, `CORE_H_KIND = 1`) core H is a 3-stage pipeline instead, with an interrupt that lane H's jump detector raises. They run C programs compiled with a standard RISC-V GCC, with a small C library of our own (`printf`, `memcpy` and friends).

The whole design and the plan: [`docs/DESIGN.md`](docs/DESIGN.md). What's built so far, step by step: `docs/Implementation_Notes.pdf` (Steps 0-24) and the Progress list below. The Phase 3 instructions and divider, and core H's 3-stage core: [`docs/PHASE3_SPEC.md`](docs/PHASE3_SPEC.md). How everything is tested: [`docs/VERIFICATION.md`](docs/VERIFICATION.md). Putting it on the board: [`docs/BOARD.md`](docs/BOARD.md). Saved build and board results: `docs/results/`.

## Repository layout

```
rtl/include/   message format + address map (the only place they're defined)
rtl/core/      the processor (5-stage RV32IM pipeline, Phase 3 options HAS_EMA / HAS_MAC / DIV_KIND),
               dividers Div_Unit.v (radix-2) and Div_R4.v (radix-4); see rtl/core/CHANGES.md
rtl/core3/     core H's 3-stage RV32IM pipeline with one interrupt (Step 28, from our Lab 5B design);
               see rtl/core3/NOTES.md
rtl/mem/       instruction and data memory (block RAM), shared RAM + 3-way arbiter
rtl/periph/    UART, output merger (three cores, one UART), the 8-digit display (seg7_pages.v)
rtl/feed/      feed memory, message parser, feed unit, classifier, dispatcher, market_lanes (the 3 lanes)
rtl/orderbook/ order book
rtl/lanes/     each lane's own hardware (Phase 2): ema_unit.v (lane L), mom_unit.v (lane M), jump_unit.v (lane H), risk_check.v (every lane)
rtl/mmio/      MMIO devices: per core UART register, cycle counter, SYS; market_regs.v (feed, class table, lanes); mailbox3.v
rtl/top/       hft_soc.v (core + memories + devices); top_board.v (the Nexys A7 wrapper)
tb/            testbenches, same folders as rtl/
tb/vectors/    test data made by the Python scripts
model/         Python reference models + their tests
sw/lib/        startup code, linker script, hardware helpers (hal.h), small C library (libc.h),
               the Phase 3 instructions for C (custom.h)
sw/programs/   C programs, one folder each: smoke, board_check, benchmarks, book_demo, lanes_check, tri_hello, lane_demo, lane_demo2, p3_bench,
               p4_demo, p4_speed, p4_speed2, lane_demo3, seg_demo
scripts/       build and test scripts
tools/viz/     hft_replay.html: the visual demo (open in Chrome / Edge, reads the board live), see docs/BOARD.md
tests/board/   small designs for checking the board itself (UART hello / echo)
constraints/   pin files (.xdc); nexys_a7.xdc goes with top_board.v
docs/          report, diagrams, verification plan
build/         generated files, safe to delete
results/       test logs and summaries
```

## Setup (Windows)

1. **Python 3.8 or newer.** Anaconda is fine.
2. **A Verilog simulator**, either one:
   - **Vivado** (its simulator, XSim, is used when found). The test script looks in the usual install folders (`C:\Xilinx\Vivado\<version>\bin`, `D:\Vivado\<version>\Vivado\bin`, ...). If Vivado is somewhere else, set `VIVADO_BIN` to the folder that contains `xvlog.bat`.
   - **Icarus Verilog** (`iverilog`). Smaller and quicker to install. Use it with `--sim iverilog`.
3. **A RISC-V compiler** (optional). Only needed to compile the C programs yourself. A normal PC compiler can't do this, because it makes programs for your PC, not for RISC-V. Get xPack RISC-V GCC from https://github.com/xpack-dev-tools/riscv-none-elf-gcc-xpack/releases, unzip it anywhere and add its `bin` folder to PATH. Check with `riscv-none-elf-gcc --version`. The compiled test programs are already in the repo, so all tests run without it.

The C code is written in C89 style (variables at the top of a block, no `for (int i...)`), so older GCC versions work too.

## Running the tests

```
python scripts/run_tests.py                  # everything (uses Vivado if it finds it)
python scripts/run_tests.py --sim iverilog   # everything, with Icarus Verilog
python scripts/run_tests.py core             # only tests with "core" in the name
python scripts/run_tests.py --list           # every test and what it checks
```

Each test prints PASS or FAIL. Logs are written to `results/logs/` and a summary to `results/test_summary.txt`. Everything should pass before a change is merged.

### Looking at waveforms in the Vivado GUI

1. In Vivado's Tcl console: `source C:/path/to/repo/scripts/create_vivado_project.tcl`
2. This creates `vivado/hft_sim` with one simulation set per testbench (`sim_uart`, `sim_core_random`, ...).
3. In the Sources window, right-click a `sim_...` set, choose **Make Active**, then **Run Simulation**.
4. The Tcl console shows `TEST PASSED` or `TEST FAILED` at the end.

After adding a testbench to `scripts/run_tests.py`, run `python scripts/run_tests.py --vivado-tcl` and source the Tcl file again.

## Other useful commands

```
python scripts/build_sw.py smoke         # compile sw/programs/smoke -> build/smoke/imem.hex, dmem.hex
python model/rv32im_iss.py build/smoke/imem.hex build/smoke/dmem.hex   # run it on the Python CPU model

python model/bench_ref.py                # remake the benchmark data + answers (sw/programs/benchmarks/bench_data.*)

python model/feed_gen.py --n 200 --seed 3    # make a test market feed in tb/vectors/feed/
python model/gen_feed_vectors.py         # remake the feed unit test data + answers (tb/vectors/feed_test/)
python model/gen_book_vectors.py         # remake the order book test data + answers (tb/vectors/book/)
python model/feed_gen.py --bad-every 50  # remake the demo feed (tb/vectors/feed/), then:
python model/book_demo_ref.py            # remake book_demo's expected book
python model/gen_core_vectors.py         # remake the core test programs + expected answers
python model/gen_core_vectors.py --rebuild-c   # also recompile the C programs (needs RISC-V GCC)
                                               # and save them; do this after changing any C file
python scripts/gen_headers.py            # after editing anything in rtl/include/

vivado -mode batch -source scripts/build_board.tcl     # bitstream for the board (docs/BOARD.md)
vivado -mode batch -source scripts/program_board.tcl   # load it over USB
python scripts/board_check.py --port COM5               # compare the board's output with the model
# the same three with "-tclargs benchmarks" / "--prog benchmarks --runs 2" for the C benchmarks,
# and "-tclargs book_demo" / "--prog book_demo --runs 2" for the trading demo
```

## Contributing

- The message format and the address map are defined only in `rtl/include/*.vh`. After changing them, run `python scripts/gen_headers.py` to update the C and Python copies.
- Every new module needs a self-checking testbench and an entry in `scripts/run_tests.py`. The rules for testbenches are in `docs/VERIFICATION.md`.
- Verilog is plain Verilog-2001 (works in every Vivado version). C is C89 style.
- Constants and strings in C go to data memory (the linker script does this). The core can't read data out of instruction memory.
- C programs get `sw/lib/libc.h` (`printf`, `putchar`, `memcpy`, `memset`, `memcmp`, `strlen`) and `sw/lib/hal.h` (UART, cycle counter, exit). There is no heap and no floating point.
- After changing a C program or anything in `sw/lib/`, run `python model/gen_core_vectors.py --rebuild-c` so the saved program and its expected output are remade. A C program must check itself and return 0; the script stops if it doesn't.

## Progress

- [x] Step 0: folders, shared definitions, Python models, test runner, C build flow
- [x] Step 1: core in place, unrelated accelerators removed, core tests added (2 core bugs fixed, see `rtl/core/CHANGES.md`)
- [x] Step 2: caches replaced by block RAM (fixed 1-cycle fetch and load), one `freeze` signal for stalls
- [x] Step 3: FPU, branch predictor and accelerator leftovers removed; CSRs trimmed (1 more core bug fixed)
- [x] Step 4: hazard unit removed (no load-use stall); exact cycle-count check against a timing model
- [x] Step 5: divider connected (every divide takes exactly 34 cycles in EX); MMIO stall made once-per-load
- [x] Step 6: MMIO devices (UART with 16-byte TX queue, cycle counter, SYS) + full-system test
- [x] Step 6b: early board check: runs on the real board at 50 MHz, output identical to the model byte for byte (see `docs/BOARD.md`; timing fixes in `docs/TIMING_LOG.md`)
- [x] Step 7: the 5 C benchmarks (add, sub, sort, fib, xor), small C library, reset button reloads `.data` (run on the board in Step 11)
- [x] Step 8: feed memory (1024 messages) + message parser: bad messages dropped, 1 message per cycle, fixed latency (`rtl/feed/`)
- [x] Step 9: order book for one stock: best DEPTH price levels per side (DEPTH 4/8/16 tested), every message in 1 cycle (`rtl/orderbook/`)
- [x] Step 10: feed unit + order book on the core's MMIO bus, `book_demo` (the core trading one stock, book change -> decision in 16-33 cycles), cycle-exact model of it all
- [x] Step 11: on the board: `book_demo` and `benchmarks` print exactly what the model says, byte for byte, 2 runs each; the full system meets 50 MHz (WNS +0.364 ns, 4,939 LUTs, 10 block RAMs)

**Phase 0 is done.**

Phase 1 (three lanes, each with its own queue, order book and core):

- [x] Step 12: the feed splits into three lanes: a class table sends each stock to lane L, M or H (or ignores it), each lane has a queue of 8 messages and its own order book; a full queue makes the feed wait, nothing is lost (`rtl/feed/market_lanes.v`)
- [x] Step 13: the class table and all three lanes on the core's bus (each lane: its book's registers, its own time stamps); `lanes_check`: one core watching three lanes, all three books checked against Python
- [x] Step 14: memory for three cores (each its own program and data memory) and a 1 KB shared RAM behind a 3-way arbiter; three real cores checked against a lockstep model, to the exact cycle
- [x] Step 15: three cores in the system, each with its own memories, devices and lane; mailbox with KILL; the output merger puts their text on one UART in whole lines tagged "L: ", "M: ", "H: "; `tri_hello` runs on all three
- [x] Step 16: three-lane trading demo: `lane_demo`, each core trades its own lane with its own strategy (mean reversion, momentum, wide spread), all at once; every number printed matches the model
- [x] Step 17: on the board: `lane_demo`, `tri_hello` and `book_demo` print exactly what the model says, byte for byte, 2 runs each; the three-core system meets 50 MHz (WNS +0.146 ns, 16,042 LUTs, 22 block RAMs). **Phase 1 complete**

Phase 2 (each lane gets hardware for its own strategy):
- [x] Step 18: book depths per lane: L 16 levels, M 8, H 4
- [x] Step 19: lane L: EMA unit, the running average of the price in hardware, updated in one cycle on every book change; core L reads it from IND
- [x] Step 20: lane M: history of the last 16 prices and their slope, worked out by a multiply-accumulate unit in 17 cycles after every new price; core M reads it from IND
- [x] Step 21: lane H: jump detector; after a jump, lane H ignores its decisions for a few book changes (cool-down in hardware); core H reads and sets it through IND
- [x] Step 22: risk checks on every decision, in the same clock cycle: position limit on every lane; on lane H also order size, price band, rate limit and the kill switch; a decision now carries side, quantity and price
- [x] Step 23: `lane_demo2`: the same feed twice, first with the strategies in software, then on the lane hardware with the risk checks; cycles per decision: lane L 63 -> 44, lane M 152 -> 48, lane H 66 -> 51
- [x] Step 24: on the board: `lane_demo2`, `lane_demo` and `tri_hello` print exactly what the model says, byte for byte, 2 runs each; three cores with all the lane hardware meet 50 MHz (WNS +0.144 ns, 18,422 LUTs, 37 DSPs). **Phase 2 complete**

Phase 3 (three different cores; details in `docs/PHASE3_SPEC.md`):
- [x] Step 25: the spec for the new instructions and the faster divider, agreed by the team; the Python CPU model runs them; 29 test programs with their expected answers
- [x] Step 26: the cores: core L gets `ema.upd` / `ema.rd`, core M gets `mac.clr` / `mac` / `mac.rd` and a radix-4 divider (a divide takes 18 cycles instead of 34), core H stays the plain core; all three checked against the model to the exact cycle (56 tests); `p3_bench` compares plain C with the new instructions
- [x] Step 27: on the board: `p3_bench` and `lane_demo2` print exactly what the model says, byte for byte, 2 runs each; 50 MHz met (WNS +0.172 ns, WHS +0.028 ns). Reports in `docs/results/phase3/`
- [ ] Phase 4 mini demo (`p4_demo`, `docs/PHASE4_MINI_DEMO_SPEC.md`): live trade events on the UART, predicted vs measured cycles of a fixed decision kernel, C vs custom instructions on the same work, LED4 = fail. Simulation and build done; board run pending
- [ ] Step 28: core H becomes a 3-stage pipeline (based on our Lab 5B design) with an interrupt from the jump detector, behind `CORE_H_KIND` (default 0 = the system above). Done in simulation (63 tests): exact cycles against its own timing model (1 cycle per taken branch instead of 2), 8 interrupt programs, `lane_demo3` in the full system: lane H reacts to a jump in 12 cycles with the interrupt, 16-58 (average 37) by polling. Vivado build and board run still to do
- [ ] `seg_demo`: C cycles vs hardware cycles on the board's 8-digit display. Core L times the same 512-message order-book work in C (28,400 cycles) and in hardware (529), writes the results to the display and finishes; flip SW0 for C / hardware, SW1 for the speed-up (53.7x), SW2 for per message (`rtl/periph/seg7_pages.v`, see `docs/BOARD.md`). Simulation done; board run pending
- [ ] Visual demo `tools/viz/hft_replay.html`: open in Chrome / Edge, connect to the board, press reset, and watch `p4_demo` trade: bid / ask of the three stocks, every decision, software vs hardware reaction, predicted vs measured cycles; Replay without a board (`docs/BOARD.md`). Board run pending
