# Phase 4 mini demo: specification (draft for approval)

Status: **approved and implemented** on branch `phase4-mini-demo` (from `main` at `0c7c380`).
Decisions at approval: CPU RESET is the only reset (no BTNC); `lane_demo2` unchanged; live
latencies shown as measured; the kernel carries the pre-execution prediction. Results and
what was verified where: section 12.
This is a small demo for showing the project to the professor, not the whole Phase 4 plan
(no performance-counter block, no UART RX feed, no Step 28).
Each item is marked **[exists]** (in the repository and run on the board) or **[new]**.

## 1. What exists today

| Topic | What the repository has | Source |
|---|---|---|
| Workload | **[exists]** `lane_demo2`: the same program on 3 cores. Stock 3 goes to lane L, 6 to M, 9 to H. The 1,024-message feed is played twice: round 1 with the strategies in C, round 2 on the lane hardware + risk checks. Board output matched the model byte for byte, 2 runs (Step 27). | `sw/programs/lane_demo2/` |
| UART | **[exists]** 50 MHz (MMCM 100 x 10 / 20), `CLKS_PER_BIT = 434` (115200 8N1). `uart_merger` has a 64-byte line buffer per core and tags each piece `L: ` / `M: ` / `H: `; a piece longer than 64 bytes continues as `X+ `. **The merger adds `\r\n` only to pieces it breaks itself. Program lines end in LF only** (project rule). | `rtl/top/top_board.v:73`, `rtl/periph/uart_merger.v` |
| Prediction | **[exists]** `cycles = ins + 2 x (taken br + JAL + JALR) + MMIO loads + P x divides + 3 [+ shared-RAM waits]`. P = 33 on L/H, 17 on M (radix-4). The `+3` is the pipeline fill from reset to the exit store. `tb_core` C8 checks it to the cycle. The ISS (`model_cycles()`) and `multi_iss.py` use it to predict every counter value. | `PROJECT_FACTS.md:261`, `rv32im_iss.py:47-52,286` |
| Measurement | **[exists]** One 64-bit counter per core. A read returns model cycles + 2, so **the difference between two `cycles()` reads = the formula over the instructions in between** (the +3 and +2 cancel). Each lane has TIN (book changed) and TOUT (accepted decision). | `sw/lib/hal.h:72-82,131` |
| C vs HW | **[exists]** (1) `lane_demo2`: TOUT - TIN average per round (board: L 63->44, M 157->46, H 66->51). **The rounds do different work** (EMA k 3 vs 5, slope over 8 vs 16 prices, lane H's risk rules only in round 2). The decisions differ on purpose; only the books are checked. (2) `p3_bench`: equal work, C vs custom instructions, results checked equal, on made-up prices. | `lane_demo2.c`, `p3_bench.c` |
| LEDs | **[exists]** 0 heartbeat, 1 running, 2 all finished, 3 finished and all exit codes 0, **4 always off**, 7..5 core L/M/H finished, 15..8 core L's exit code. | `top_board.v:132-149` |
| Reset | **[exists]** Red **CPU RESET** (`CPU_RESETN`, C12) + MMCM lock -> 2 FFs -> `rst_n`. **There is no BTNC** in the RTL, XDC or docs. `crt0.S` reloads `.data` on every reset. | `top_board.v:108-116`, `nexys_a7.xdc:12` |
| Tools | **[exists]** `build_sw.py`, `gen_core_vectors.py`, `build_board.tcl -tclargs <prog>` (writes to `build/board/<prog>/`), `board_check.py --prog <prog> --runs 2`. xPack GCC 15.2 and Vivado 2025.2 are installed. | `scripts/` |
| Tests | **[exists]** 56 tests. **XSim fails before any simulation starts on this PC** (`results/phase4_baseline.log`: 20 Python tests pass, 36 Verilog tests fail at launch; known problem, `VERIFICATION.md:11`). Icarus 12.0 is in WSL Ubuntu -> `python3 scripts/run_tests.py --sim iverilog`. | |
| Timing | **[exists]** `lane_demo2` Phase 3: **WNS +0.172 ns, WHS +0.028 ns**, 19,107 LUT cells, 22 RAMB36, 37 DSP (checked in `docs/results/phase3/lane_demo2/summary.txt`). Worst path: core D-BRAM -> multiplier. | `TIMING_LOG.md` |

**Limit 1: the feed is too fast for live printing.** All 1,024 messages are played in about
**1,027 cycles (21 µs)**. One UART character takes 4,340 cycles. Printing while trading would
stall the core and change the result. So trade events are **recorded in RAM with their cycle
stamps as they happen, and printed straight after each round**. The terminal says so.

**Limit 2: a trading round has no closed-form prediction.** The core polls the lane, and the
number of polling loops depends on when messages land, so only the cycle-exact system model
predicts it. The formula applies exactly to code with no polling. So the before/after prediction
runs on a **fixed decision kernel** (section 4) fed with the lane's real book data.

## 2. The workload: new program `p4_demo` [new]

`sw/programs/p4_demo/`. **`lane_demo2` (source, vectors, build outputs) is not touched.**
`p4_demo` reuses its code: the same stocks, feed, strategies, risk settings, mailbox handshake
and book checks.

| Part | What runs | Status |
|---|---|---|
| A. Live trading | `lane_demo2` rounds 1 (C) and 2 (lane HW + risk), plus a few stores per decision into an event log | logic exists, logging new |
| B. Kernel | each core runs its lane's decision rule over the lane's real book sequence, in C and with its custom instruction; prediction printed first, then timed | new |
| C. Summary | core L collects the numbers through the shared RAM and prints the tables + one final PASS/FAIL | extends existing |

```
reset -> banner (L) -> identity line (each core) -> PREDICTION block (each core)
 -> round 1: trade, then print event log + summary -> round 2: the same
 -> "Starting kernel..." -> timed C kernel -> timed HW kernel
 -> measured, prediction check, decision equivalence -> core L: tables + RESULT
 -> exit(number of failed checks)  (LEDs, section 6)
```

## 3. UART output [new text, existing transport]

Each line is at most 63 characters, so the merger never splits a line. The merger adds the
core tag, so the program prints no tags itself. Since the formatting fix, the cores also print
one at a time (a turn passed L -> M -> H through the mailbox between rounds, each core emptying
its UART buffer first), so each block shows all of L's lines, then M's, then H's.

Example. **Illustrative**: the format is final, but `…` stands for values that only the model
and the board will give.

```
L: ===== HFT on RISC-V: Phase 4 mini demo (p4_demo) =====
L: Nexys A7-100T, 50 MHz, 3 RV32IM cores, feed 1024 msgs
L: core L: lane L, stock 3, mean reversion (ema.* instr)
M: core M: lane M, stock 6, momentum (mac.* instr, radix-4)
H: core H: lane H, stock 9, wide spread + jumps (plain)
L: PREDICTION kernel: N=… book changes of stock 3
L:  cyc = ins + 2*br + rd + 33*div + wait
L:  C : ins … br … rd … div 0 wait 0 -> … cyc
L:  HW: ins … br … rd … div 0 wait 0 -> … cyc
L: ROUND 1 (software), feed started (events logged live)
L: R1 #1 +…  bid … ask … SELL -> ACCEPT pos -1 lat …
H: R2 #3 +…  bid … ask … BUY  -> REJECT cool-down
L: R1 done: … changes, … orders, lat …..…, avg …
L: Starting kernel (timed)...
L: KERNEL C : measured … cyc, predicted … -> PASS
L: KERNEL HW: measured … cyc, predicted … -> PASS
L: decisions C = HW = Python (B … S … hold …) -> PASS
L: speedup C/HW: ….xx
L: lane round    changes taken rej  cyc/decision min..max, avg
L: kernel  C cyc  HW cyc  speedup  pred  equal
L:  H      …      n/a     n/a      PASS  n/a
L: P4 DEMO RESULT: PASS (books, predictions, decisions)
```

| Printed value | Source |
|---|---|
| bid, ask, BUY/SELL, ACCEPT/REJECT + reason, position | live lane registers + strategy result, as in `lane_demo2` |
| `+t` | TIN of this change - TIN of the round's first change (lane counter) |
| `lat` | TOUT - TIN (existing measure: book change -> accepted decision) |
| round summary / table | the same counters `lane_demo2` keeps, collected through the shared RAM |
| PREDICTION ins/br/rd/div/wait/cyc | generated `p4_pred.h` (ISS counts of this exact binary, section 4) |
| KERNEL measured | `cycles()` difference on the board |
| Python decision counts | generated `p4_data.h` (Python, independent of the C code) |

**Tera Term:** Serial, the board's COM port (the higher of the two FTDI ports; COM8 last time,
so check Device Manager), **115200, 8N1, no flow control**. Set **Setup -> Terminal -> New-line
Receive = LF** (or AUTO). The board sends LF only; with the default CR the lines step sideways.


## 4. Prediction and measurement [new; existing formula and model]

### 4.1 The kernel

Inputs: the lane's best bid / ask after every book change of the demo feed, worked out by
`model/lanes_model.py` (the same model `lane_demo2_ref.py` uses; it applies 101 / 99 / 78
messages to lanes L / M / H; changes with one side empty are skipped). They go into
`p4_data.h` as constant tables.

| Core | Rule (the same thresholds as `lane_demo2`) | C version | HW version |
|---|---|---|---|
| L | `avg += (mid2*256 - avg) >> 5` (arithmetic shift; k 5 = the EMA unit's k in round 2, which sees every update as the kernel does; k 3 gives no decision at all on this feed); SELL if dev > 768, BUY if < -768; warm-up 4 | plain C | `ema.upd` |
| M | slope = Σ (2i-15)·mid2[i] over the last 16; BUY > 680, SELL < -680 | C with `mul` | `mac.clr/mac/mac.rd` |
| H | spread ≥ 6 + jump \|Δmid2\| > 40 -> 3 changes cool-down | plain C | none: core H is the plain core (Step 28 not done). Its hardware help (jump detector + risk) shows in live round 2 |

For L and M, C and HW use **identical arithmetic**, so their decision sequences must be equal,
and their counts must equal Python's. The kernel uses the `p3_bench` / `ema.upd` arithmetic
shift, where `lane_demo2`'s round 1 rounds toward zero; this is commented in the code. Each
kernel is a `noinline` function between two `cycles()` reads, working only on D-BRAM: no
polling, no UART, no shared RAM, so **wait = 0**.

### 4.2 How the prediction is made (before anything runs on the board)

New `model/p4_demo_ref.py`:
1. writes `p4_data.h` (kernel inputs, Python decision counts, expected books);
2. compiles `p4_demo` and runs it in `multi_iss.TriCore` with the real core options (L `ema`,
   M `mac` + P = 17, H plain). At each `cycles()` read it records that core's running totals:
   instructions, taken branches/jumps, MMIO reads, divides, waits. **The ISS only counts
   instructions. Cycles come from the formula applied to the counts.**
3. writes `p4_pred.h`: for each window `ins, br, rd, div, P, wait` and
   `pred = ins + 2·br + rd + P·div + wait`;
4. compiles again and checks that the instruction image and the counts are unchanged. The
   predictions are `.rodata` constants of fixed size, so the code doesn't change. It stops with
   an error otherwise.

### 4.3 Measurement boundary (the same for prediction and measurement)

* Window = from the first `cycles()` load (included) to the second (not included), shown as
  `t1 - t0`. It includes the kernel call, loop and return. It does not include printing, setup,
  reset or pipeline fill (the +3 only applies from reset to exit and cancels in a difference).
* Check = `measured == predicted`, exactly. Any other value is FAIL.
* Live-round numbers (TOUT - TIN) **are labelled "measured" and are not predicted on screen**.
  Putting them in the binary would change the timing they depend on. As in every earlier step,
  the system model still predicts them, and `board_check.py --prog p4_demo` checks them byte for
  byte.

## 5. C/software baseline

1. **Equal-work kernel (main claim):** "C on the same RV32IM core, measured" vs "custom
   instruction, measured". The inputs are the same, the results must match, and both are
   predicted and measured. Speedup = C / HW with 2 decimals, worked out after timing. Core H: `n/a`.
2. **Live latency (existing `lane_demo2` measure):** average book change -> decision cycles,
   round 1 (C) vs round 2 (lane HW). Labelled **"different parameters; decisions differ by
   design; books equal"**. It is printed as a latency ratio, not as an equal-work speedup.

No cycle count comes from a host PC. Every "C" number is measured on the FPGA's RISC-V core and
predicted by the model.


## 6. LEDs

| LED | Meaning | Status |
|---|---|---|
| 0 | blinks: 50 MHz clock running | exists |
| 1 | out of reset: demo running or done | exists |
| 7 / 6 / 5 | core L / M / H **finished**. While LED1 is on, an unlit one = that lane is still working | exists |
| 2 | all three cores finished | exists |
| 3 | **PASS**: finished and every exit code 0 | exists |
| 4 | **FAIL**: finished and some exit code ≠ 0 | **new, one line** |
| 15..8 | core L's exit code = failed checks (all off on PASS) | exists |

PASS = LED2 + LED3 on, LED4 off. FAIL = LED2 + LED4 on, LED3 off. Hang = LED1 on, LED2 never on.
All three lanes trade at the same time, so there is no single "active lane"; what can be seen
is which lanes are still running. The whole run takes about 1 s, limited by the UART.
The change is `assign LED[4] = 1'b0;` -> `assign LED[4] = done && bad;` (one driver; LEDs are
already a false path). `tb_top_board` B4 gets one more check in its existing non-zero-exit run.

## 7. Reset

The **red CPU RESET button** (`CPU_RESETN`, C12) restarts the demo from the banner. (The PROG
button erases the FPGA, so the bitstream must be loaded again after it.)

**Decided (Q1):** CPU RESET stays the only reset. No BTNC is added (the repository never had one).

## 8. Files

| File | Change |
|---|---|
| `docs/PHASE4_MINI_DEMO_SPEC.md` | this file |
| `sw/programs/p4_demo/p4_demo.c` | new, based on `lane_demo2.c` |
| `sw/programs/p4_demo/p4_data.h`, `p4_pred.h` | new, generated |
| `model/p4_demo_ref.py` | new: inputs, Python decisions, ISS window counts, two-pass check, `--check` |
| `model/gen_core_vectors.py` | add `p4_demo` like `lane_demo2` (about 3 lines) |
| `scripts/run_tests.py` | add `py_p4_demo_ref`; `soc` / `top_board` get `p4_demo` through `soc.lst` |
| `tb/top/tb_top_board.v` | LED4 check; add `p4_demo` to its program list |
| `rtl/top/top_board.v` | LED4 (one line); BTNC only if Q1 = (b) |
| `constraints/nexys_a7.xdc` | only if Q1 = (b) |
| `tb/vectors/core/p4_demo/**` | generated |
| `docs/BOARD.md`, `README.md` | short demo section + LED4 |

Not touched: `lane_demo2` (source, header, vectors, `build/board/lane_demo2`), the cores, the MMIO
map, `uart_merger`, the lane hardware.

## 9. Acceptance criteria

1. `p4_demo` compiles; `p4_demo_ref.py` gives identical code and counts in both passes; `--check` passes.
2. The three-core model runs `p4_demo` to exit 0 on every core; model windows = `p4_pred.h`;
   model decisions = Python.
3. WSL Icarus regression: everything that passed at Step 27 still passes, plus `p4_demo` in
   `soc` and `top_board`.
4. Vivado `p4_demo`: WNS ≥ 0, WHS ≥ 0, 0 latches, 22 RAMB36; reported next to +0.172 / +0.028.
5. Board (you run it): `board_check.py --prog p4_demo --runs 2` passes. In Tera Term, the order is
   as in section 3, every prediction line and the final line say PASS, and LED2 + LED3 are on.
6. `git diff main -- sw/programs/lane_demo2 tb/vectors/core/lane_demo2` is empty.

## 10. Verification and board run (outline; exact steps in Stage 5)

```
python model/p4_demo_ref.py ; python model/gen_core_vectors.py      (Windows)
wsl: python3 scripts/run_tests.py --sim iverilog                    (regression)
vivado -mode batch -source scripts/build_board.tcl -tclargs p4_demo
vivado -mode batch -source scripts/program_board.tcl -tclargs p4_demo
python scripts/board_check.py --port COMx --prog p4_demo --runs 2   (byte check)
Tera Term (section 3), press CPU RESET                              (live demo)
```

## 11. Risks

* **Timing margin** of about 0.17 ns: only one LED gate is added, but placement can still move.
  If WNS < 0: `-tclargs p4_demo explore`, plus an entry in `TIMING_LOG.md`.
* **Live numbers will differ from `lane_demo2`'s**, because the logging adds instructions. The
  model gives the new values; nothing is copied over.
* **XSim does not run on this PC**, so testing uses WSL Icarus. If that fails too, I will report
  exactly what ran.
* **Shared RAM:** 1 KB for the event logs, at 64 words in use today. The logs stay in each core's
  own D-BRAM; only the summary words go to shared RAM, as in `lane_demo2`.

