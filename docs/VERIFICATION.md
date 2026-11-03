# How we test this project

The rule: **nothing counts as done until a test proves it, and the test can actually fail.**

Run every test with one command:

```
python scripts/run_tests.py
```

Testbenches run in **Vivado's simulator (XSim)** when Vivado is found, otherwise in Icarus Verilog. **Note:** on Windows, XSim currently fails before the simulation starts (Vivado's `xsim.bat` breaks up the `-testplusarg VECDIR=...` argument), so use Icarus for now: in Ubuntu/WSL `sudo apt install iverilog`, then `python3 scripts/run_tests.py --sim iverilog`. The same files work in both, because they're plain Verilog-2001 (checked with Icarus in strict `-g2001` mode and linted with Verilator). To click through them in the Vivado GUI, see "Running the tests in Vivado" in the README.

## The layers

We test from the bottom up, so when something breaks we know which layer it's in.

| Layer | What gets checked | How |
|---|---|---|
| 0. Shared definitions | Verilog, C and Python agree on the message format and addresses | `gen_headers.py --check` + `tb_msg_format.v` reading Python-made vectors |
| 1. Golden models | The Python models themselves are right | Python tests against the RISC-V spec and hand-worked examples |
| 2. Each hardware module | One module on its own | A self-checking testbench per module, compared against the Python model |
| 3. The core | The whole processor | Same C program on the Verilog core and on the Python ISS, compare registers, memory, UART text and MMIO writes |
| 4. Full system | Core + order book + lanes together | Python generates the feed, Python predicts every decision, the simulation must match line by line |
| 5. The board | Real hardware | UART output compared with the ISS / Python output, ILA for debugging, cycle counts |

## Golden models (in `model/`)

The golden model says what the answer should be. Hardware is compared against it, never against what "looks right" in a waveform.

- `msg.py`: the 64-bit message (pack, unpack, checksum)
- `feed_gen.py`: realistic test feeds, where every cancel and trade matches something resting in the book
- `rv32im_iss.py`: an RV32IM instruction simulator, the reference for the core
- `bench_ref.py`: the inputs and right answers for the 5 C benchmarks (Step 7), worked out in plain Python
- `feed_model.py`: what the feed unit must hand to the order book, in order, and its drop counters (Step 8)
- `book_model.py`: the order book after every message: levels, counts, counters, last trade (Step 9)
- `market_model.py`: the feed unit + book as the core sees them through MMIO, to the clock cycle; the ISS uses it (Step 10)
- `lanes_model.py`: the feed split into three lanes (class table, queues, three books), clock edge by clock edge, also when lanes are held and queues fill up (Step 12)
- `multi_iss.py`: three ISS cores in lockstep sharing one RAM through the arbiter: which core gets it on which cycle, how long each waits (Step 14); since Step 15 also the market, the mailbox and each core's exit, in edge order
- `mailbox_model.py`: the mailbox and KILL (Step 15)
- coming: lane models (EMA, momentum slope, jump detector, risk)

The golden models have their own tests too, because a wrong model would make us "fix" correct hardware.

## Rules every testbench follows

1. **Self-checking.** It prints `TEST PASSED` or `TEST FAILED` by itself. Nobody has to stare at waveforms to know if it passed.
2. **A watchdog.** If something hangs, the test fails after a time limit instead of running forever.
3. **No races.** The testbench changes inputs on the falling clock edge; the hardware samples on the rising edge.
4. **Check reset first.** Every test starts by checking that the outputs are correct right after reset.
5. **Directed tests, then random.** Hand-picked edge cases first (zero, max, full, empty, back-to-back), then lots of random inputs with a fixed seed so failures can be repeated.
6. **A scoreboard.** Outputs get logged and compared in order, so lost, extra or reordered results are caught, not just wrong values.
7. **Mutation check before calling it done.** Break the module on purpose (for example, flip a condition) and confirm the test fails. A test that can't fail is useless. We do this by hand for every new module.
8. **Python and Verilog check each other.** Vectors come from Python, but a few hand-written checks in the testbench don't depend on Python. This already caught a real problem once: a stale cached Python file was producing wrong checksums, and the Verilog side flagged it.

## What simulation can NOT catch

- **Clock-domain / metastability problems.** Example: if `uart_rx` used the raw `rx` pin instead of its synchronised copy, every simulation would still pass. We confirmed this with a mutation. These need design review: every signal from outside the FPGA (UART RX pin, buttons) must go through a 2-flip-flop synchroniser.
- **Timing closure.** A design can simulate perfectly and still fail at 50 MHz. Check Vivado's timing report after every synthesis: WNS must be ≥ 0.
- **Pin assignments.** Checked on the board: `scripts/board_check.py` (Step 6b, see [`BOARD.md`](BOARD.md)).
- **Board results (Step 11).** `board_check`, `benchmarks` and `book_demo` all print on the board exactly what the model prints, byte for byte (`benchmarks` and `book_demo` twice, with the reset button in between). See [`BOARD.md`](BOARD.md).
- **Board results (Step 17).** The three-core system: `lane_demo` and `tri_hello` (all three cores) and `book_demo` (core L) print exactly what the model prints for each core, byte for byte, twice each with the reset button in between.
- **Board results (Step 24).** The three-core system with all the Phase 2 lane hardware: `lane_demo2` (software round and hardware round, with the risk checks), `lane_demo` and `tri_hello` print exactly what the model prints for each core, byte for byte, twice each with the reset button in between.
- **Board results (Step 27).** Phase 3 cores (L with `ema.*`, M with `mac.*` and the radix-4 divider): `p3_bench` and `lane_demo2` print exactly what the model prints for each core, byte for byte, twice each with the reset button in between.
- **The real clock (MMCM).** In simulation `top_board` divides the clock with a flip-flop; on the board an MMCM does it. The board check is what proves the MMCM setup.

## Current tests

| Name | File | What it proves |
|---|---|---|
| `headers` | `scripts/gen_headers.py --check` | C/Python constants are up to date with `rtl/include/*.vh` |
| `vivado_tcl` | `scripts/run_tests.py --check-vivado-tcl` | The Vivado project script has a simulation set for every testbench |
| `py_msg` | `model/tests/test_msg.py` | Message packing, field limits, a known hex value, every 1-bit error caught by the checksum |
| `py_feed_gen` | `model/tests/test_feed_gen.py` | Repeatable feeds, the book never goes negative, all types/classes present, bad checksums exactly where asked |
| `py_iss` | `model/tests/test_iss.py` | ISS matches the RISC-V spec: M-extension corner cases, every ALU op, branches, loads/stores, x0, errors, MMIO (UART STATUS reads "TX idle"), smoke program freshly compiled from its source |
| `msg_format` | `tb/include/tb_msg_format.v` | Verilog field macros + checksum agree with Python on 2,308 messages (270 with bad checksums) |
| `uart` | `tb/periph/tb_uart_loopback.v` | UART frame shape and exact timing, all 256 values, back-to-back, ±3% clock error, glitch rejection, reset mid-frame |
| `imem_bram` | `tb/mem/tb_imem_bram.v` | Instruction BRAM: starts as nops, read takes exactly 1 cycle, output steady while the address is held, low address bits ignored, 5,000 random reads |
| `dmem_bram` | `tb/mem/tb_dmem_bram.v` | Data BRAM against a model: starts empty, 1-cycle read, all 16 byte-strobe patterns, write + read of the same word on the same edge sees the new data, `we = 0` never writes, 20,000 random cycles |
| `sync_fifo` | `tb/periph/tb_sync_fifo.v` | FIFO against a model every cycle: full/empty edges, write when full and read when empty ignored, same-edge read+write when full and when empty, reset, 30,000 random cycles |
| `mmio_devices` | `tb/mmio/tb_mmio_devices.v` | One core's devices (Step 15: one set per core): TX bytes handed to the merger, dropped while its buffer is full, STATUS bits from the merger, 100 bytes the software way while the buffer fills and empties; RX (read clears, not without rd_strobe, overrun); exact cycle counter, HI latch, restart; TIN / TOUT stamps; SYS_EXIT + exited; CORE_ID; read-only and unmapped addresses |
| `uart_merger` | `tb/periph/tb_uart_merger.v` | Three writers (software-style, waiting while full) with whole lines, lines longer than a buffer, text without '\n' then a pause, empty lines; the pin is decoded: every piece well formed, at most 64 text bytes, '+' exactly after a merger-added break, cores take turns when all are busy, text without '\n' still comes out, each core's text back exactly; RX passes through |
| `seg7` | `tb/periph/tb_seg7_pages.v` | The 8-digit display (`seg_demo`): after reset every page 0 and blank; all 16 words written and read back, writes with `en` / `wen` low or just outside the range change nothing; for every switch setting the pins show that page, digit 0 (AN0) to digit 7 in their places, active low, one digit at a time in order 0..7, each for exactly 2^SCAN_BITS clocks; a new switch setting shows 3 clocks later (2 sync flip-flops + the output register), not sooner; reset blanks it again |
| `mailbox3` | `tb/mmio/tb_mailbox3.v` | Every read against a model: each core to each other core (right slot, news bit set, read clears it, sending to yourself does nothing), no clear without rd_strobe, a send on the read's edge wins, 20,000 random cycles with all three cores at once, KILL from any core seen by all and kept until reset, address decode |
| `py_feed_model` | `model/tests/test_feed_model.py` | Feed model rules on hand-worked words (good, bad checksum, reserved type, both, all zeros), order and counters of a run, COUNT cut to 1024, saturating counters, 2,000 random words agree with `msg.py`, the generated vectors agree with the model |
| `feed_bram` | `tb/feed/tb_feed_bram.v` | Feed memory: 0 at power-up, exactly 1-cycle read, all 1024 words, `re` = 0 holds the output, 5,000 random cycles |
| `msg_parser` | `tb/feed/tb_msg_parser.v` | Parser: reset, hand-written words without Python, busy book (output holds, nothing taken), flush and clear, 4,000 Python words (good / bad checksum / reserved / junk) with random gaps and a random book against a scoreboard, 1 per cycle with 1-cycle latency, counters stop at 255 / 65,535 |
| `feed_unit` | `tb/feed/tb_feed_unit.v` | Feed memory + parser + registers against `feed_model.py`: 7 runs (COUNT 0, 1, 5, 100, 1024, 1024 with a slow book, 2000 -> 1024) with a scoreboard; with the book always ready the timing is exact (message i on edge START + 3 + i, done after START + COUNT + 3); offered message steady while the book is busy; `stamp_in` exactly on hand-overs; STATUS / COUNT read-back; stop while a message waits (nothing more comes out); restart in the middle |
| `py_book_model` | `model/tests/test_book_model.py` | Book model rules one by one on hand-worked cases (sorting, same price, partial cancel, removal, missing price, full side, caps, other symbols, last trade, clear, line format), and sorted / unique / at most DEPTH levels over 9,000 random messages |
| `order_book` | `tb/orderbook/tb_order_book.v` | Three books (DEPTH 4, 8, 16) on the same 3,000 operations from Python (narrow price band so every depth overflows, missing prices, 65535 caps, other symbols, two clears) with random idle cycles carrying junk: the whole state of every book after every operation, best_* = level 0, the read port, `updated` exactly after our symbol's messages, `msg_ready` always 1; plus a hand-written sequence without Python |
| `feed_book` | `tb/orderbook/tb_feed_book.v` | Feed unit + order book (DEPTH 8): the 1024-message feed played for 4 symbols; the whole book equals the model after every hand-over, `updated` after exactly our symbol's hand-overs, the book never makes the feed wait (done at START + 1024 + 3) |
| `py_ema_model` | `model/tests/test_ema_model.py` | Lane L's EMA model with hand-worked steps: the first value, a rise, a fall (rounds down like Verilog `>>>`), an empty side, k 0 and 15, the widest x; the IND layout; in the market model: the edge the average changes on, k written in the middle, emptied by CFG, lanes M / H read 0 |
| `ema_unit` | `tb/lanes/tb_ema_unit.v` | `rtl/lanes/ema_unit.v` against Python on 20,000 edges (`gen_ema_vectors.py`): reset, the first value after a clear, rises and falls, every k 0-15, k changed mid-run, empty sides, 65535 + 65535, a clear on an update's edge (the clear wins) |
| `py_mom_model` | `model/tests/test_mom_model.py` | Lane M's history + slope model by hand: the weights, straight lines up / down / flat (680 x the step), the biggest step, filling up (no run before 16 prices), the run finishing exactly 17 edges after the price, a restart, an empty side, a clear winning; IND layout; in the market model: the edge prices go in, busy, the slope of exactly those 16 prices, CFG empties it, lane H reads 0 |
| `mom_unit` | `tb/lanes/tb_mom_unit.v` | `rtl/lanes/mom_unit.v` against Python on 30,000 edges (`gen_mom_vectors.py`): slope, count, busy and valid after every edge; filling up, steady rise and fall (sign), flat, 65535 + 65535, a new price every edge (every run restarted), quiet stretches, empty sides, clears (also on a new price's edge) |
| `py_jump_model` | `model/tests/test_jump_model.py` | Lane H's jump detector by hand: reset values (also in `mmio_map.vh`), the first price only remembered, a step of exactly T (no jump) and T + 1 (a jump), the cool-down counting down, restarted by a jump, never below 0, an empty side, the widest step shown as 65535, count stopping at 255, N 0 blocking nothing; IND layout; in the market model: the edge a jump shows, a SIGNAL on the jump's own edge taken and one edge later ignored, CFG ends it |
| `jump_unit` | `tb/lanes/tb_jump_unit.v` | `rtl/lanes/jump_unit.v` against Python on 30,000 edges (`gen_jump_vectors.py`): T, N, step, cool-down, count and cooling after every edge; jumps up and down, T exactly and T + 1, a jump during a cool-down, T and N written on an update's edge (old ones used), N 0 and 15, the widest step, count at 255, empty sides, clears |
| `py_risk_model` | `model/tests/test_risk_model.py` | The risk model by hand: the decision format (plain 1 / 2, quantity, price, non-decisions), the position limit both ways, lanes L / M keep only RISK [7:0], lane H's size, band (inside, outside, below the middle, an empty side), several reasons at once, the token bucket's exact accepted edges and refill to the top, START on a decision's edge, the position held at 32767; in the market model: the band uses the book after the edge before, rejects counted with reasons, RISK reads back, START resets, lane L has no RATE |
| `risk_check` | `tb/lanes/tb_risk_check.v` | `rtl/lanes/risk_check.v` against Python on 30,000 edges (`gen_risk_vectors.py`), two copies at once (FULL 1 for lane H, FULL 0 for lanes L / M): is_order, accept and reasons in the write's cycle, position, rejects, reasons, RISK and RATE after every edge; every rule alone and together, the bucket emptied and refilled with periods 0, 1 and longer, KILL, cooling, START, the position held at +-32767 |
| `py_market_model` | `model/tests/test_market_model.py` | The cycle-exact market model on hand-worked timing (three lanes since Step 13): when a message shows in its lane's book (START + 4 + i), each lane gets its stocks, ignored stocks counted, the class looked up at the hand-over, done and drop counts, STATUS bit0 per lane (a change on the read's edge wins), TIN per lane with a counter restart, TOUT, stop (the hand-over on the stop edge is lost), restart, CFG empties one lane only, COUNT 0 |
| `py_book_demo_ref` | `model/book_demo_ref.py --check` | book_demo's expected book (`book_exp.h`) is up to date with the demo feed and the Python models |
| `py_lanes_check_ref` | `model/lanes_check_ref.py --check` | lanes_check's expected books (`lanes_exp.h`) are up to date with the demo feed and the lanes model |
| `py_lane_demo_ref` | `model/lane_demo_ref.py --check` | lane_demo's expected books (`lane_exp.h`) are up to date with the demo feed and the lanes model |
| `py_lane_demo2_ref` | `model/lane_demo2_ref.py --check` | lane_demo2's expected books (`lane2_exp.h`) are up to date with the demo feed and the lanes model |
| `py_multi_iss` | `model/tests/test_multi_iss.py` | The three-core model on hand-worked programs: no shared access = same as one core, two at once (H first, L one cycle later), all three every cycle (H, L, M, ... one access per cycle), a load sees an earlier store, a store with a divide behind it asks 33 cycles later, cycles = alone + cycles waited |
| `arbiter3` | `tb/mem/tb_arbiter3.v` | The arbiter against a model every cycle: every request pattern, two and three cores asking every cycle (they take turns), 60,000 random cycles, one grant per cycle, never more than 2 waiting cycles in a row, reset |
| `tri_core` | `tb/top/tb_tri_core.v` | Three real cores, each with its own I-BRAM and D-BRAM, sharing `shared_ram.v`: 13 cases (all three on one word, back-to-back stores from all three, message passing by polling, stores with divides behind them, 8 random) against `multi_iss.py`: each core's exit cycle and number of waiting cycles exact, registers, all three D-BRAMs, the shared RAM; one grant per cycle, no write while frozen, one read strobe per load, never more than 2 waiting cycles |
| `market_regs` | `tb/mmio/tb_market_regs.v` | Feed, class table and three lanes through the MMIO bus: address decode (feed, classifier, lanes L / M / H are ours, nothing else), per lane CFG / LEVEL / SIGNAL (1/2 kept, TOUT = the cycle of the write, others ignored; only lane L pulses stamp_out), a whole run with stocks 3 / 6 / 9 in lanes L / M / H: every register and level of each lane equal to Python, IGN, one book change per message of the lane's stock, TIN = cycle of the last change; STATUS bit0 per lane (another lane's change or read doesn't touch it, only a strobed read clears it, a change on the read's edge wins); START empties all books, CFG one; class table read / write; since Step 15: three ports - core M / H only their own lane and the feed STATUS, core L can't use a running core's lane but can once it has finished, read data only to the asking core, lane i's stamps on core i's counter, KILL blocks decisions; since Step 18 the whole-run check uses each lane's own depth (`lane_exp_<lane>.txt`) and reads 16 levels of every lane; since Step 19 (M9): lane L's IND after a whole run equals the Python EMA, writing k keeps the average and the book, START and CFG empty it, lanes M / H ignore IND writes and read 0; since Step 20: lane M's IND after a whole run (and a second one) = the Python count and slope, an IND write doesn't change it, CFG empties it; since Step 21: lane H's IND after a whole run = the Python jump state (M3, and again in M9); M10: a run with T 0, N 15 ends cooling with the Python state, a decision then is ignored, a new N doesn't end the cool-down, CFG does and decisions are taken again; since Step 22 (M11): on real books, lane L's position limit both ways (a reject isn't stored, is counted, gives its reason; lane L keeps only RISK [7:0]), lane H's size, band (from its BID / ASK) and rate rules, lane M has no RATE, START resets positions and rejects but not the limits; M2: a value with [7:2] set isn't a decision |
| `py_lanes_model` | `model/tests/test_lanes_model.py` | The three-lane model on hand-worked feeds: lane and edge of every message (START + 4 + i), dropped words leave gaps, a full queue makes the feed wait and nothing is lost, a held lane doesn't stop the others until its queue is full, ignored stocks never wait, table bit layout |
| `classifier` | `tb/feed/tb_classifier.v` | Class table: reset = all ignore, each symbol set alone to L / M / H, 2,000 random writes with read-back and all 32 lookups after each, a write to one word leaves the other alone, reset |
| `dispatcher` | `tb/feed/tb_dispatcher.v` | Every cycle against a model: each class goes to exactly its queue, waits while that queue is full (the others don't matter), ignore never waits, push data, flush (nothing counted) and clear, 30,000 random cycles, counters stop at 65535 |
| `market_lanes` | `tb/feed/tb_market_lanes.v` | Feed -> classifier -> dispatcher -> 3 queues -> 3 books against `lanes_model.py`: 7 runs (different tables, stocks, COUNT, hold patterns that fill the queues), every book after every message on the model's edge and in the model's lane, `updated` per lane, done edge, counters, edges the feed waited; STATUS waits for the queues; START / stop empty full queues; since Step 18 the books are 16 / 8 / 4 deep and every check reads 16 levels per side (0 past a lane's depth); lane L really fills 16 levels in these runs |
| `div_unit` | `tb/core/tb_div_unit.v` | Divider alone, against a reference written from the RISC-V spec table: every corner case (x/0, INT_MIN/-1, signs) for all 4 ops, exactly 33 cycles from start to done on every divide, result held until ack, 30,000 random divides |
| `core_directed` | `tb/core/tb_core.v` + `SUITE=directed` | 13 hand-written programs, one per pipeline danger: load-use, forwarding at distance 1/2/3, branch/jump flushes, branch/jump to the very next instruction, JAL/JALR, x0, byte/half loads and stores, MUL, MMIO stall, store→load, CSR instructions, divides (corner cases, back to back, next to MMIO reads/writes and branches) |
| `core_random` | `tb/core/tb_core.v` + `SUITE=random` | 40 random programs (seed 1, ~250 instructions each, sources biased toward the last 3 results; includes CSR instructions, divides, and branches/jumps to the next instruction) |
| `core_smoke` | `tb/core/tb_core.v` + `SUITE=smoke` | the compiled C smoke program, including every DIV/REM corner case |
| `core_bench` | `tb/core/tb_core.v` + `SUITE=bench` | the 5 C benchmarks (add, sub, sort, fib, xor) and the C library on the core: registers, all of D-BRAM, every UART byte (including the printed cycle counts) and the exact total cycle count (C8) |
| `py_bench_ref` | `model/tests/test_bench_ref.py` | the Python reference on hand-worked cases; `bench_data.c/.h` up to date; the benchmark program's output (saved program, and a fresh build from the C source if a compiler is there) has exactly Python's answers, all PASS, and a `printf` line identical to Python's `%` formatting |
| `soc` | `tb/top/tb_soc.v` | Full system (`hft_soc`: three cores + BRAMs + real UART merger, counters, SYS, market, mailbox, shared RAM), watching only the pins: every piece on the TX pin well formed, each core's text put back together matches its model byte for byte; `tri_hello` on all three cores (mailbox ring, shared RAM, a lane each, KILL); `lane_demo` on all three cores (each core trades its own lane, every count and latency printed must match); `lane_demo2` on all three cores (two rounds, software then lane hardware: every count, reject and latency printed must match); the rest on core L alone: 40 bytes sent into RX echoed back +1 (with the status bits, like real software), cycle-counter program, smoke, board_check (timings + echo, RX sent after its prompt), benchmarks, exit codes; `market_probe` (feed and book registers read at every clock residue while the feed runs, stop, restart, symbol change; all of D-BRAM compared with the cycle-exact model) `book_demo` (the trading demo: decisions and latencies printed must match the model) and `lanes_check` (one core, three lanes: everything printed must match); since Step 13 `market_probe` also reads the class table, lanes M and H, IGN and every lane's TIN / TOUT; since Step 19 `market_probe` also reads lane L's IND back to back from START at every clock residue and writes k on every edge for a while (an update on a k write's edge uses the old k); since Step 20 also lane M's IND: at every clock residue from START, while slopes are worked out and restarted in a 1024-message run, and after lane M's stock changes; since Step 21 also lane H's IND at every clock residue from START, and decisions written to lane H with T 0, N 4 during the 1024-message run, some during a cool-down (ignored) and some not; since Step 22 also orders on lanes L and H that break each risk rule, written a few cycles apart so lane H's token bucket empties and refills, with POS and REJ read after them |; `seg_demo` (core L: C vs hardware on the order-book work) also checks the 8-digit display (S6): its 8 pages equal the model's, and with the switches set to each page the digit and segment pins show it
| `top_board` | `tb/top/tb_top_board.v` | The board top level through its pins only: core clock is board clock / 2, reset button and clock lock hold the core in reset, which UART pin is which, LEDs (running, finished, exit 0, exit code). Runs `board_check` and `benchmarks` (the programs that go on the board) twice each, memories loaded once, pressing the reset button in between; every run must print exactly what the model printed. For `benchmarks` this is the test of the `.data` reload: `sort` changes `.data`. Also runs `book_demo` twice (feed memory loaded once), and `tri_hello`, `lane_demo` and `lane_demo2` twice on all three cores |; the display pins: blank on every page for programs that don't write it, one digit on at a time
| `py_board_check` | `scripts/board_check.py --selftest` | The board-check script against a pretend board: passes the right output (also with junk before the reset), fails when one byte of the timings or the echo is wrong; for `benchmarks` with `--runs 2`, fails when a cycle count is wrong in run 1 or only in run 2; for `tri_hello`, fails when one core's text is wrong or missing; for `lane_demo` and `lane_demo2` with `--runs 2`, fails when one core's numbers are wrong in either run |
| `div_r4` | `tb/core/tb_div_unit.v` + `DIV_KIND=1` | The radix-4 divider `rtl/core/Div_R4.v` with the same checks as `div_unit`: spec corner cases (x/0, INT_MIN / -1, signs), done exactly 17 cycles after start for every divide, result held until ack, start ignored while busy, back to back, 100,000 random divides |
| `core_custom_l` | `tb/core/tb_core.v` + `SUITE=custom_l`, `HAS_EMA=1` | Core L against the ISS (with `ema=True`): 5 directed programs (first sample, k = 0 / 1 / 15, negative steps, k from rs2[3:0] only, the result used 1-3 instructions later, inputs loaded just before, `ema.upd` in the slots flushed by `beq` / `jal` / `jalr`, next to divides and MMIO loads, rd = x0) and 10 random programs (about 90 EMA instructions each); every step stored to D-BRAM; exact cycle count |
| `core_custom_m` | `tb/core/tb_core.v` + `SUITE=custom_m`, `HAS_MAC=1 DIV_KIND=1` | Core M against the ISS (with `mac=True` and the radix-4 divide cost): 4 directed programs (clear, three `mac` in a row, INT_MIN x -1, wrap, `mac.rd` right after `mac`, flushed `mac` / `mac.clr`, next to divides and MMIO loads, rd = x0) and 10 random programs; exact cycle count |
| `core_r4` | `tb/core/tb_core.v` + `SUITE=r4`, `HAS_MAC=1 DIV_KIND=1` | Core M with the radix-4 divider on the programs that divide (directed `div` and `cycle_read`, smoke, 10 random): results and the exact cycle count with 17 extra cycles per divide |
| `core_custom_freeze` | `tb/core/tb_core.v` + `SUITE=custom_lm FREEZE=30` | All custom_l and custom_m programs again on a core with both units, with random pipeline freezes; results must not change (each custom instruction acts exactly once) |
| `core_freeze` | `tb/core/tb_core.v` + `SUITE=all FREEZE=30` | all 53 directed + random programs (except `cycle_read`) again, with the pipeline frozen at random moments (30% of cycles start a 1-4 cycle freeze). The results must be identical |
| `py_irq_model` | `model/tests/test_irq_model.py` | (Step 28) lane H's interrupt latch model by hand: reset, set / enable / clear, a jump on the clear's own edge wins, bit0 = 0 keeps pending, a load sees the edge before; inside the market model: a real jump sets it, `IRQ_T` = lane H's TIN, START keeps it, a jump on a book clear is lost |
| `core3` | `tb/core/tb_core.v` + `SUITE=core3`, `CORE_KIND=1` | (Step 28) core H's 3-stage core `rtl/core3/RISCV_CPU3.v` against the ISS with `core3=True`: 25 programs (all 14 directed ones, 10 random, smoke): registers, D-BRAM, MMIO writes and the exact cycle count of its own timing model (1 cycle per taken branch, + 2) |
| `core3_freeze` | `tb/core/tb_core.v` + `SUITE=core3_all FREEZE=30`, `CORE_KIND=1` | the same programs except `h3_cycle_read` with random pipeline freezes (30%); results must not change |
| `core3_irq` | `tb/core/tb_core.v` + `SUITE=irq`, `CORE_KIND=1` | (Step 28) the interrupt: 8 programs with a handler, the testbench's pretend `IRQ` device raising the line on edges picked from the model (`irq_at.txt`): a taken branch, the wrong-path instruction behind it, a branch target, during a divide, during an MMIO stall, MIE = 0, MEIE = 0, MPIE cleared before `mret`, a jump on the handler's clear (taken again), a jump before a clear (wiped), next to CSR instructions; registers, memory (each interrupt's `mepc` and `mcause`), exact cycles |
| `soc_h3` | `tb/top/tb_soc.v` + `SOCLIST=soc_h3`, `CORE_H_KIND=1` | (Step 28) the whole system with core H = the 3-stage core: `lane_demo3` (lane H's reaction to jumps, polling then the interrupt) on all three cores, every core's text = the three-core model byte for byte |

### How the core tests work

Since Step 2 the core runs from the real memory modules (`rtl/mem/imem_bram.v`,
`rtl/mem/dmem_bram.v`), not from a pretend memory in the testbench.

`model/gen_core_vectors.py` builds each program, runs it on the Python ISS, and saves
the program plus the answer (final registers, final D-BRAM, every MMIO write in order)
under `tb/vectors/core/<program>/`. `tb_core.v` runs the program on the real core and
checks all of it. For each program it checks:

- C1 reset: PC is 0, nothing written while in reset
- C2 the program reaches SYS_EXIT within its cycle limit
- C3 no memory access outside I-BRAM / D-BRAM / MMIO
- C4 MMIO writes: same count, same order, same address and data
- C5 registers x1..x31
- C6 all 16 KB of D-BRAM
- C7 no D-BRAM or MMIO write is issued while the pipeline is frozen
- C8 (without random freezes) the program takes **exactly** the number of cycles the timing
  model predicts: instructions + 2 per taken branch/jump + 1 per MMIO read + 33 per divide + 3. The Python
  side writes the number to `exp_cycles.txt`. One stray stall cycle anywhere fails the test,
  so this is what backs up the claim that the core's timing is fixed and predictable.
- C9 the core raises `mmio_rd_strobe` exactly once per MMIO load (devices like UART RX rely on it)

The ISS answers cycle-counter reads with the same timing model (`model_cycles()` plus a fixed
offset measured once on the core), so a program that reads the counter gets the same value from
the ISS as from the core, and `directed/cycle_read` checks those values register for register.

`tb_core.v` uses pretend devices on purpose (the UART is never busy: STATUS reads 4, "queue not
full, TX idle", the same as the ISS), so the timing stays exact.
The real devices are checked by `mmio_devices` and, together with the core, by `soc`.

The vectors are committed, so no RISC-V compiler is needed. The C programs themselves
(`smoke`, `board_check`, `benchmarks`: `imem.hex`, `dmem.hex`) are kept as they are; their
expected answers are re-made by the ISS on every run, so they follow changes to the ISS or
the timing model without recompiling. To recompile the C sources, run
`python model/gen_core_vectors.py --rebuild-c` (needs a RISC-V compiler). The saved
programs were built with RISC-V GCC 13.2 (`riscv64-unknown-elf-gcc`); a different GCC
version gives different code and so different cycle counts, which is fine as long as the
saved program and its answers are remade together.

Two rules protect the C programs (Step 7):
- Every C program checks itself and returns the number of failed checks.
  `gen_core_vectors.py` stops with an error if one ends with a non-zero code on the ISS, so a
  broken program can never become the "expected" answer the hardware is compared with.
  If a compiler is installed but a program doesn't compile, it stops too (before Step 7 it
  quietly kept the old saved program).
- `py_iss` (smoke) and `py_bench_ref` (benchmarks) also compile the C source fresh and run it
  on the ISS, so a change to a C file or to `sw/lib/` that breaks something fails a test even
  before the saved program is remade.

What these tests found in the core (both fixed, see `rtl/core/CHANGES.md`): a D-BRAM load
right after an MMIO access got the MMIO data, and JALR didn't clear bit 0 of its target.

Mutation check (Step 1): undoing either fix fails the tests; breaking MEM→EX
forwarding on rs2, forwarding x0, or making `lhu` sign-extend all fail. A one-off
sweep of 400 random programs × 400 instructions (seed 9) also passed.

Mutation check (Step 2), each one must fail at least one test, and does:

| Broken on purpose | Caught by |
|---|---|
| load address not held during a freeze | core_freeze |
| store / MMIO write not blocked during a freeze | core_freeze (C7) |
| `ext_freeze` ignored by the pipeline | core_freeze |
| fetch uses the current PC instead of the next one | every core test |
| no same-edge write/read patch in `dmem_bram` | dmem_bram, core_directed, core_random, core_freeze |
| byte lane 2 written with strobe 1 | dmem_bram, core_directed, core_random, core_freeze |

Mutation check (Step 3), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| CSR immediate forms use the register instead of zimm | core_directed, core_random, core_freeze |
| CSRRS behaves like CSRRW | core_directed, core_random, core_freeze |
| CSRRC keeps bits instead of clearing them | core_directed, core_random, core_freeze |
| a jump doesn't flush IF/ID | every core test |
| a jump doesn't redirect the PC | every core test |

Mutation check (Step 4): putting the load-use stall back makes C8 fail in core_directed,
core_random and core_smoke (the results are still right, but the cycle counts are not).

Mutation check (Step 5), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| signed x/0 gets its sign flipped | div_unit, core_directed, core_random, core_freeze |
| divider says done one cycle early | div_unit and every core test |
| divider takes one step too many (34 cycles) | div_unit and every core test (C8) |
| divide starts during an MMIO stall (costs overlap) | core_directed, core_random (C8), core_freeze |
| divide result not sent to the register file | every core test |
| MMIO load behind a divide skips its stall cycle | core_directed, core_random (C8) |

Not caught: if the divider took its result away while an outside freeze is still on, it
would quietly divide again (same operands, same answer, only slower). Only the random freeze
test can produce that situation, and it doesn't check cycle counts.

Mutation check (Step 6), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| RX byte consumed on every cycle `ren` is high (not just the strobe) | mmio_devices |
| TX queue popped while the UART is still sending | mmio_devices, soc |
| counter restarts at 1 instead of 0 | mmio_devices, soc |
| HI not latched by the LO read | mmio_devices |
| "TX queue full" status bit stuck at 0 | mmio_devices |
| core raises the read strobe on every cycle of an MMIO load | core_directed (C9) |
| FIFO refuses a write when full even though a read frees a slot | sync_fifo |

Known gaps:
- Inside the full system, consuming the RX byte twice or latching HI twice would do no harm
  (one-byte holding register, same value), so `soc` can't see those; the unit test and C9 do.
- CSRs: only mstatus/mtvec/mepc/mcause are compared. Counter CSRs (cycle, instret) are read
  in the tests but their values aren't compared, because the ISS counts instructions, not clock
  cycles. Unknown CSR addresses read 0 in the core but keep their value in the ISS, so tests
  don't use them.
- Illegal instructions are nops in the core (no traps); the ISS raises an error. Tests only
  use legal instructions.
- Simulation says nothing about how Vivado maps `imem_bram` / `dmem_bram`.
  `scripts/build_board.tcl` counts the RAMB36 cells after synthesis (8 expected) and prints it
  in its summary. (A trial synthesis with the open-source Yosys tool gave 8 x RAMB36, 12 DSP48,
  about 3,400 LUTs and no latches; Vivado's numbers will be a little different.)

Mutation check (Step 6b), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| UART RX pin not connected to the system | top_board |
| reset button ignored (only the clock lock resets) | top_board (B5) |
| clock not divided | top_board (B2) |
| LED3 on whenever finished (ignores the exit code) | top_board (B4) |
| wrong exit-code bits on LED[15:8] | top_board (B4) |
| LED1 always on | top_board (B1) |
| `tb_soc` sends the RX bytes without waiting for the prompt | soc (board_check loses bytes) |
| one byte of the board's output wrong | py_board_check |
| timing fix T1: BGE taken on `lt`, BNE taken on `eq`, signed branch compare made unsigned, JAL target from rs1 | core_directed, core_random |

Mutation check (Step 7), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| crt0 doesn't copy `.data` (no copy loop) | py_iss (smoke fails its `.data` checks), py_bench_ref; `gen_core_vectors.py --rebuild-c` refuses |
| the old layout: `.data` stored at its run address, no copy at start | top_board (second `benchmarks` run: `sort` sees a sorted array, prints a different cycle count) |
| `printf` ignores the `0` flag | py_bench_ref (printf line) |
| `printf` drops the minus sign | py_bench_ref (printf line) |
| `memcpy` copies one byte too few | py_bench_ref (library check fails) |
| sort in the wrong direction | py_bench_ref |
| xorshift uses `>> 16` instead of `>> 17` | py_bench_ref |
| fib table starts 1, 1 | py_bench_ref |
| an expected answer in `bench_data.h` changed by hand | py_bench_ref (file out of date) |
| `tb_core`'s pretend STATUS reads 0 again (not the ISS's value) | core_directed, core_random, core_bench |
| the board's second run differs from the first | py_board_check |

Mutation check (Step 8), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| checksum leaves out one byte | msg_parser, feed_unit |
| reserved type let through | msg_parser, feed_unit |
| parser takes a word while its output is still waiting | msg_parser, feed_unit |
| bad-checksum counter wraps instead of stopping | msg_parser |
| price field one bit off | msg_parser, feed_unit |
| feed starts at message 1 | feed_unit |
| COUNT cut to 1023 | feed_unit |
| feed memory read again while the parser is busy (message overwritten) | feed_unit |
| done before the last message has left | feed_unit |
| stop doesn't drop the message waiting for the book | feed_unit (F4) |
| feed memory ignores `re` | feed_bram, feed_unit |
| `stamp_in` on every offer instead of every hand-over | feed_unit |

Mutation check (Step 9), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| asks sorted the wrong way | order_book, feed_book |
| quantity wraps instead of stopping at 65535 | order_book |
| level kept when its quantity reaches exactly 0 | order_book, feed_book |
| full side keeps counting levels up | order_book, feed_book |
| insert overwrites instead of moving the rest down | order_book, feed_book |
| last slot not cleared after a removal | order_book, feed_book |
| worst level falling out of a full side not counted | order_book, feed_book |
| a cancel at a price that is there counted as missing | order_book, feed_book |
| last trade price also set by cancels | order_book, feed_book |
| messages of other symbols applied | order_book, feed_book |
| `updated` on every message | order_book, feed_book |
| clear keeps the counters | order_book, feed_book |
| cancel always hits level 0 instead of the matching level | order_book, feed_book |

Mutation check (Step 10), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| lane STATUS bit0 cleared by any load cycle, not only the strobed one | market_regs, soc |
| a STATUS read wins over a book change on the same edge | market_regs, soc |
| CFG write doesn't empty the book | market_regs, soc |
| feed START doesn't empty the book | market_regs |
| SIGNAL takes any value | market_regs, soc |
| TIN stamped on every hand-over instead of every book change | market_regs, soc |
| LEVEL ignores the side bit | market_regs, soc |
| DEPTH register halves swapped | market_regs, soc |
| feed address decode too wide | market_regs |
| market read data not on the core's bus | soc |
| model: done visible one cycle early / messages one cycle late / TIN one cycle off | soc (market_probe) |
| model: load or store edge off by one cycle | soc (market_probe) |
| feed_gen puts broken checksums on cancels/trades too | py_feed_gen |

Mutation check (Step 12), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| ignored stocks wait instead of being dropped | dispatcher, market_lanes |
| lane M's messages go to lane H's queue | dispatcher, market_lanes |
| messages counted on a flush edge | dispatcher |
| a full queue can't take a message on the edge it gives one up | market_lanes |
| done while a queue still holds messages | market_lanes |
| START doesn't empty the queues | market_lanes |
| hold ignored | market_lanes |
| START doesn't clear the counters | market_lanes |
| class table words swapped on write | classifier, market_lanes |
| class table resets to all L | classifier, market_lanes |
| the 2 class bits swapped | classifier, market_lanes |
| model: a full queue can't take a message on the edge it gives one up | market_lanes |
| model: queues hold 9 | py_lanes_model, market_lanes |
| model: books one edge early | py_lanes_model, market_lanes |

Mutation check (Step 13), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| lane address decode off by one | market_regs, soc |
| SIGNAL / TOUT take any value | market_regs, soc |
| every lane's decision pulses the counter's TOUT | market_regs, soc |
| every lane's book change pulses the counter's TIN | market_regs |
| lane L's CFG empties every book | market_regs, soc |
| START doesn't empty the books | market_regs, soc |
| a STATUS read clears every lane's bit | market_regs, soc |
| TIN stamped by any lane's change | market_regs, soc |
| IGN shows lane L's count instead | market_regs, soc |
| CLS_HI writes go to CLS_LO | market_regs, soc |
| one LEVEL select shared by the lanes | market_regs |
| model: no edge in the queue (Phase 0 timing) | py_market_model, soc |
| model: class looked up one edge late | py_market_model |
| model: CFG empties every book | py_market_model, soc |
| model: TOUT one cycle late | soc |
| model: IGN counts every message | soc |

Also fixed in Step 13: `run_tests.py` reported a failing Python test as SKIP when its number of
passing cases ended in 0 ("10 passed" contains "0 passed"). A file now counts as SKIP only when all
of its cases were skipped and nothing failed.

Mutation check (Step 14), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| core: a load takes its data while told to wait | tri_core |
| core: read strobe also while waiting | tri_core |
| core: a store asks while a divide holds it | tri_core |
| core: a load keeps asking after taking its data | tri_core |
| core: the divider hands over its result while another freeze is on (open since Step 5) | tri_core |
| arbiter: fixed priority only | arbiter3, tri_core |
| arbiter: only "waited last cycle" first (the first version: M starves) | arbiter3, tri_core |
| arbiter: L before H | arbiter3, tri_core |
| shared RAM: always writes at core L's address | tri_core |
| shared RAM: losers not frozen | tri_core |
| model: a store with a divide behind asks at once | py_multi_iss, tri_core |
| model: ask edge one cycle early | py_multi_iss |
| ISS: counter restart ignores a divide right behind the store | core_directed |
| ISS: market store ignores a divide right behind it | soc |

Mutation check (Step 15), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| merger: '+' never used | uart_merger |
| merger: no flush of a quiet partial line | uart_merger, soc |
| merger: always core L first | uart_merger |
| merger: idle while its piece is still being sent | uart_merger, soc |
| merger: '\r' not added | uart_merger |
| mailbox: a load without rd_strobe clears | mailbox3 |
| mailbox: the read's clear wins over a send | mailbox3 |
| mailbox: KILL not kept | mailbox3 |
| market: core L uses a running core's lane | market_regs, soc |
| market: cores M/H can't read the feed STATUS | market_regs |
| market: KILL ignored | market_regs, soc |
| market: every lane stamps core L's counter | market_regs |
| devices: CORE_ID always 0 | mmio_devices, soc |
| devices: a write while full still goes out | mmio_devices |
| soc: an off core's counter held in reset | soc |
| model: writes of an edge before its reads | py_multi_iss |
| model: anybody may use any market register | py_market_model |
| model: mailbox send to itself kept | py_multi_iss |

Mutation check (Step 16), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| lane_exp.h out of date | py_lane_demo_ref |
| shared RAM: core H's stores lost | soc |
| market: a SELL decision ignored | market_regs, soc |
| board_check: only core L's text compared | py_board_check |
| model: news from core H not shown in STATUS | soc |

Mutation check (Step 18), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| lanes: lane L's book only 8 deep | market_lanes |
| lanes: lane H's book 8 deep | market_regs, soc |
| book: a level read ignores index bit 3 | market_lanes, market_regs |
| model: every lane 8 deep | soc |
| lanes model: lane H 8 deep | market_lanes, py_lane_demo_ref |

Mutation check (Step 19), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| ema: logical shift instead of arithmetic | ema_unit, market_regs, soc |
| ema: an update wins over a clear | ema_unit |
| ema: updates with an empty side | ema_unit, market_regs |
| market: any lane's IND write sets k | market_regs |
| market: a CFG write keeps the EMA | market_regs |
| market: a k write counts on its own edge | soc |
| model: IND writes ignored | py_ema_model, soc |
| model: EMA shows one edge early | py_ema_model, soc |

Mutation check (Step 20), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| mom: weights the wrong way round | mom_unit, market_regs, soc |
| mom: slope taken before the last product | mom_unit, soc |
| mom: a restart keeps the old sum | mom_unit |
| mom: history doesn't move | mom_unit, market_regs |
| mom: a run starts at 15 prices | mom_unit |
| market: lane M's unit gets lane L's prices | market_regs, soc |
| model: slope ready after 16 edges | mom_unit, soc |
| model: lane M not emptied with its book | py_mom_model, soc |

Mutation check (Step 21), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| jump: a step of exactly T is a jump | jump_unit |
| jump: a jump during a cool-down doesn't restart it | jump_unit |
| jump: step measured only upwards | jump_unit, market_regs |
| jump: the first price after a clear counts as a jump | jump_unit, market_regs |
| jump: a new T used on its own write's edge | jump_unit |
| market: lane H's decisions not blocked while cooling | market_regs, soc |
| market: the block on the wrong lane | market_regs, soc |
| model: SIGNAL block one edge late | soc |
| model: cool-down never counts down | py_jump_model, jump_unit, soc |

Mutation check (Step 22), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| risk: position limit only on the buy side | risk_check, market_regs |
| risk: a quantity equal to the maximum rejected | risk_check |
| risk: band measured from the ask only | risk_check |
| risk: rate rule never rejects | risk_check, market_regs, soc |
| risk: bucket refills a cycle early | risk_check, soc |
| risk: a decision wins over START | risk_check |
| risk: position wraps instead of stopping at 32767 | risk_check |
| market: rejected decisions still taken | market_regs, soc |
| market: lane H built with lanes L / M's rules | market_regs, soc |
| model: a rejected order still moves the position | py_risk_model, risk_check, soc |

Mutation check (Step 23), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| lane2_exp.h out of date | py_lane_demo2_ref |
| market: lane L's EMA fed lane M's prices | market_regs, soc |
| market: lane H's T / N writes lost | market_regs, soc |
| model: lane M's slope one edge late | mom_unit |

Mutation check (Step 26), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| core M: `mac.rd` does not see a `mac` still in MEM | core_custom_m |
| core L: `avg` updated while the pipeline is frozen | core_custom_l, core_custom_freeze |
| cores L / M: a flushed custom instruction still changes the state | core_custom_l, core_custom_m |
| core L: logical instead of arithmetic shift in `ema.upd` | core_custom_l |
| custom_l programs run on the plain core | core_custom_l |

Since Step 26 `soc` also runs `p3_bench` on all three cores (plain C against the new instructions;
every result and cycle count printed must match the three-core model, which now uses each core's
options: `model/gen_core_vectors.py`, `CORE_OPTS`).

Step 28 (core H's 3-stage core and the interrupt): `jump_unit` also checks the new
`jumped` pulse on every edge (J4: a 14th column in `jump_vec.txt`; the other 13 columns
did not change), `market_regs` checks the latch through the bus (M12), `py_iss` has a
section for the 3-stage core's timing, `mret` and the interrupt.

Mutation check (Step 28), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| interrupt taken right behind a CSR instruction / on a redirect | core3_irq |
| `mstatus.MIE` ignored | core3_irq |
| `mie.MEIE` ignored | core3_irq (irq_bits, added for this one) |
| `mepc` = the next instruction instead of the interrupted one | core3_irq |
| `mret` sets MIE to 1 instead of MPIE | core3_irq (irq_bits, added for this one) |
| CSR written while frozen | core3_freeze |
| no forwarding from WB to rs1 | core3, core3_irq, core3_freeze |
| the interrupt does not turn the FD instruction into a bubble | core3_irq |
| the ID -> EX register takes a bubble while frozen | core3, core3_freeze |
| D-BRAM read address not held during a freeze | core3, core3_freeze |
| store written while frozen | core3, core3_irq, core3_freeze |
| `mret` does not jump | core3_irq |
| `bgeu` compares signed | core3, core3_freeze |
| latch: disabling clears pending | market_regs |
| latch: `IRQ_T` from core L's counter instead of core H's | market_regs |
| latch: the clear wins over a jump on the same edge | market_regs |
| latch: the line ignores enable | market_regs |
| `jumped` still 1 on a clear's edge | jump_unit |

Three changes made no difference, and can't: the interrupt put ahead of a redirect in
the next-PC mux (it is never taken during a redirect anyway); `csrrs / csrrc` with
`rs1 = x0` allowed to "write" (OR / AND-NOT with 0 leaves the value as it is); the
latch write enable on every lane, not just lane H (only lane H's is used).

Mutation check (`seg_demo` display), each one fails at least one test:

| Broken on purpose | Caught by |
|---|---|
| segment pins active high instead of low | seg7, soc (S6) |
| digit pins active high instead of low | seg7, soc (S6) |
| digits in reverse order (digit 0 on the left) | seg7, soc (S6) |
| the two halves of a page swapped | seg7, soc (S6) |
| the switches ignored (always page 0) | seg7, soc (S6) |
| the switches used without the 2 sync flip-flops | seg7 (G4: shows too soon) |
| a read also writes | seg7 |
| address decode 128 bytes wide instead of 64 (catches SYS at 0xF0) | seg7, soc |
| each digit lit for half the time (scan too fast) | seg7 |
| reset leaves one word of the pages as it was | seg7 |

## Adding a test

1. Write `tb/<area>/tb_<module>.v` following the rules above (copy `tb_uart_loopback.v` as a template).
2. Add one entry to the `TESTS` list in `scripts/run_tests.py`.
3. Run `python scripts/run_tests.py --vivado-tcl` so the Vivado project gets a simulation set for it.
4. Run it, then break the module on purpose and check it fails.
5. Testbench files that read data take the folder from `+VECDIR=...` (the runner and the Vivado project set it). Never hard-code a path.
