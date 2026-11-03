# Running it on the board (Nexys A7-100T)

This puts the processor on the real board and checks it against the Python model.
The board runs `sw/programs/board_check`, which prints a few lines over the USB cable,
times some small pieces of work with the cycle counter, and then echoes back whatever
you send it. A script on the PC compares every byte with what the model printed.

The numbers it prints are clock cycles at 50 MHz. The model works them out on paper
(the timing formula in `docs/PROJECT_FACTS.md`), so if the board and the model agree
byte for byte, the hardware takes exactly as long as we say it does.

## What you need

- Vivado (any recent version; 2020.x or newer is fine) with Artix-7 support and the cable drivers
- Python 3 with pyserial: `pip install pyserial`
- the board, and a micro-USB cable in the port marked PROG/UART

## Steps

All commands are run from the repository folder.

**1. Build the bitstream** (5-10 minutes):

```
vivado -mode batch -source scripts/build_board.tcl
```

At the end it prints a summary, also saved in `build/board/board_check/summary.txt`:

```
timing  OK     WNS = ... ns     <- must not be negative
hold    OK     WHS = ... ns
BRAM    OK     8 x RAMB36       <- the two memories are real block RAM
latches OK     0
DSP48          ...
```

If `timing` says FAIL, the design is too slow for 50 MHz; `build/board/board_check/timing.rpt`
shows the slowest paths. Send that file along.

**2. Find the serial port:**

```
python scripts/board_check.py --list
```

On Windows it's a COM port (Device Manager -> Ports). The board shows up as two USB
devices; the UART is usually the higher number.

**3. Load the bitstream:**

```
vivado -mode batch -source scripts/program_board.tcl
```

(or open the Hardware Manager in Vivado and program `build/board/board_check/top_board.bit`).
LED1 comes on when the core is running, LED0 blinks.

**4. Run the check:**

```
python scripts/board_check.py --port COM5
```

When it says so, press the red **CPU RESET** button. You should see:

```
HFT board check
id: 48465433
counter read to read: 2 cycles
sum of 1000 numbers: 5012 cycles
1000 multiply-adds:  6013 cycles
10 divides in a row: 401 cycles
fib(15), recursive:  16507 cycles
checks: PASS
echo on (Ctrl-D ends)
hello from the PC 0123456789 !?#
bye
BOARD CHECK PASSED: 265 bytes from the board, all exactly as the model says (board_check)
```

`python scripts/board_check.py --dry-run` prints what the board should say without a board.

You can also just open a terminal (PuTTY, Tera Term: 115200 baud, 8N1, no flow control),
press reset, type something, and press Ctrl-D to end.

## The LEDs

| LED | Meaning |
|---|---|
| 0 | blinks: the 50 MHz clock runs |
| 1 | the cores are running (clock locked, reset button not pressed) |
| 2 | every core the program uses has finished |
| 3 | ... and every exit code was 0 (all checks passed) |
| 4 | ... and some exit code was not 0 (a check failed); since the Phase 4 mini demo, off before that |
| 7-5 | core L / M / H finished (a core the program doesn't use counts as finished) |
| 15-8 | core L's exit code (number of failed checks) |

## Three cores, one UART (Step 15)

Since Step 15 the chip has three cores and they share the one UART. Every piece of
text arrives with the core's letter in front: `L: ` (or `M: `, `H: `). A line longer
than 64 characters, or text that waited a while without a line end (like an echo),
comes in more than one piece; the next piece starts with `L+ `, and the merger ends
the earlier piece with `
` so a terminal shows it on its own line.
`board_check.py` takes the pieces apart, puts each core's text back together and
compares each one with the model. In a terminal (PuTTY) you see the tags; the sample
outputs below show the text without them. Programs from Phase 0 run on core L alone
(cores M and H don't run), so all their lines start with `L: `.

## The C benchmarks (Step 7)

`sw/programs/benchmarks` runs five small C programs (add, sub, sort, fib, xor), checks
each answer against the one worked out in Python (`model/bench_ref.py`) and prints the
cycles each one took. Build and load it the same way, with the program name:

```
vivado -mode batch -source scripts/build_board.tcl -tclargs benchmarks
vivado -mode batch -source scripts/program_board.tcl -tclargs benchmarks
python scripts/board_check.py --port COM5 --prog benchmarks --runs 2
```

`--runs 2` asks you to press the reset button twice and checks both runs. You should see:

```
HFT benchmarks (cycles at 50 MHz)
lib: memset memcpy memcmp strlen PASS
printf: [-123] [4294967173] [ff85] [0000BEEF] [   42] [42   ] [-0042] [x] [hi  ] [abcd] [%]
add   sum of 256 numbers          0xEF9FC207   1547 cycles  PASS
sub   128 differences, summed     0x4D0E071D   2062 cycles  PASS
sort  insertion sort, 64 numbers  0xA9C72634   8703 cycles  PASS
fib   fib(0..47) in a loop        0xB11924E1    386 cycles  PASS
xor   512 xorshift values, xor-ed 0xEA7D2ADC   8205 cycles  PASS
benchmarks: 5 of 5 passed
BOARD CHECK PASSED: 516 bytes from the board, all exactly as the model says (benchmarks, 2 runs, identical)
```

LED3 on (exit code 0) means every check passed.

Why two runs: the reset button restarts the program but doesn't reload the block RAMs.
`sort` sorts its array in place, in `.data`. Since Step 7 the start-up code puts the
starting values of `.data` back every time, so the second run sorts the same unsorted
array and prints exactly the same numbers. Without that, the second run would find the
array already sorted and print a much smaller cycle count for `sort`.

## The trading demo (Step 10)

`sw/programs/book_demo` is the whole Phase 0 path: the feed memory plays 1024 market
messages into the order book (one per cycle), and the core follows one stock, reacts
to every book change it sees with a buy or sell decision, measures how many cycles
each decision took, and at the end reads the whole book back and checks it against
the Python model.

```
vivado -mode batch -source scripts/build_board.tcl -tclargs book_demo
vivado -mode batch -source scripts/program_board.tcl -tclargs book_demo
python scripts/board_check.py --port COM5 --prog book_demo --runs 2
```

The build also bakes the demo feed (`tb/vectors/core/book_demo/feed.hex`) into the feed
memory; the summary's BRAM line must say OK (8 x RAMB36 for the core's memories plus
the feed memory). It should print (1,030 bytes since Step 18, when lane L's book became 16 levels
deep and the table got 16 rows; 726 bytes before; the same in both runs):

```
HFT book demo: stock 3, 1024 messages from the feed memory
feed done: 20 bad checksums dropped, 0 reserved dropped
while it ran: saw 33 book changes, made 14 decisions (6 buy, 8 sell)
book change -> decision: min 16, max 31, total 316 cycles
book of stock 3: 7 bid levels, 7 ask levels
  ...
book demo: PASS (book = Python model)
```

The decision counts and latencies only come out the same as the model if the board's
timing is exactly what the design says, cycle for cycle.

## Results on our board (Step 11)

Vivado 2025.2, Nexys A7-100T, 50 MHz:

| Program | Board output | Bytes |
|---|---|---|
| `board_check` | same as the model, including the 5 cycle counts | 265 |
| `benchmarks` | same as the model, 5 of 5 passed, both runs identical | 516 |
| `book_demo` | same as the model, book = Python, both runs identical | 726 |

Build of the full system (`book_demo`): WNS +0.364 ns, WHS +0.144 ns, 10 RAMB36, 12 DSP48,
4,939 LUTs, 2,871 flip-flops, 0 latches.

## Results on our board (Step 17, end of Phase 1)

Vivado 2025.2, Nexys A7-100T, 50 MHz, three cores:

| Program | Cores | Board output | Bytes |
|---|---|---|---|
| `lane_demo` | L, M, H | each core's text same as the model, both runs identical | 1,056 |
| `tri_hello` | L, M, H | each core's text same as the model, both runs identical | 429 |
| `book_demo` | L | same as the model (the Step 13 numbers), both runs identical | 726 |

| Build | WNS | WHS | LUTs | FFs | RAMB36 | DSP48 |
|---|---|---|---|---|---|---|
| 3 cores (`lane_demo`, `tri_hello`) | +0.146 ns | +0.060 ns | 16,042 | 8,630 | 22 | 36 |
| 1 core (`book_demo`) | +0.176 ns | +0.078 ns | 9,699 | 4,429 | 10 | 12 |

0 latches in every build. 22 block RAMs, not 26: all three cores run the same program, and Vivado
put two of the identical program memories into the same block RAMs (one core on each port). The
build summary knows about this and says `BRAM OK`.

## Results on our board (Step 24, end of Phase 2)

Vivado 2025.2, Nexys A7-100T, 50 MHz, three cores, with all the Phase 2 hardware (book depths
16 / 8 / 4, EMA unit, slope unit, jump detector, risk checks on every lane):

| Program | Cores | Board output | Bytes |
|---|---|---|---|
| `lane_demo2` | L, M, H | each core's text same as the model, both rounds, both runs identical | 1,504 |
| `lane_demo` | L, M, H | each core's text same as the model (the Step 18 numbers), both runs identical | 1,055 |
| `tri_hello` | L, M, H | each core's text same as the model, both runs identical | 429 |

| Build | WNS | WHS | LUTs | FFs | RAMB36 | DSP48 |
|---|---|---|---|---|---|---|
| 3 cores, Phase 2 (`lane_demo2`, `lane_demo`, `tri_hello`) | +0.144 ns | +0.048 ns | 18,422 | 9,592 | 22 | 37 |
| 3 cores, Phase 1 (Step 17, for comparison) | +0.146 ns | +0.060 ns | 16,042 | 8,630 | 22 | 36 |

0 latches. The three builds came out the same: only the program in the block RAMs differs.
The worst path is still a core's own load -> multiplier -> EX/MEM register (now core H's), so
none of the new lane hardware is the slowest path; the risk checks, the longest new logic,
have more slack than that. The new DSP is lane M's slope unit.

What `lane_demo2` printed on the board (core L's table, the same as the model to the cycle):

```
lane  round     changes  taken  rejected  cycles/decision (min..max, average)
  L   software       16      4         0  58..71, 63
  L   hardware       20      2         0  42..46, 44
  M   software       15      4         0  143..168, 152
  M   hardware       20      4         4  41..54, 48
  H   software       14      6         0  57..78, 66
  H   hardware       17      4         5  35..70, 51
```

`book_demo` (one core) was not run again: `lane_demo` and `lane_demo2` cover the same feed and
books on all three lanes, and `book_demo` runs on the Phase 2 system in simulation (soc, top_board).

## Results on our board (Step 27, Phase 3 cores)

Vivado 2025.2, Nexys A7-100T, 50 MHz. Core L has `ema.upd` / `ema.rd`, core M has `mac.*` and
the radix-4 divider, core H is the plain core (see `docs/PHASE3_SPEC.md`).

| Program | Cores | Board output |
|---|---|---|
| `p3_bench` | L, M, H | each core's text same as the model, both runs identical |
| `lane_demo2` | L, M, H | each core's text same as the model, both rounds, both runs identical |

| Build | WNS | WHS |
|---|---|---|
| Phase 3 cores (`p3_bench`, `lane_demo2`) | +0.172 ns | +0.028 ns |
| Phase 2 (Step 24, for comparison) | +0.144 ns | +0.048 ns |

The full reports (timing, utilisation) and the board output are in `docs/results/phase3/`.

What `p3_bench` printed (the same in simulation and on the board):

```
L: EMA 64 samples: avg 2057, C 574 cycles, ema.upd 447 cycles
L: core L: 20 divides took 806 cycles
M: slope x32: first 336, last -272, C 4368 cycles, mac 3880 cycles
M: core M: 20 divides took 486 cycles
H: core H: 20 divides took 806 cycles
```

`lane_demo2`'s lane M numbers are not the same as in Step 24 (software round 143..168, average 152
then; 145..183, average 157 now; hardware round 20 book changes then, 21 now). Core M's divides
got faster, so it reaches its next look at the book at different times and sees a slightly
different series of book changes. Lanes L and H print the same numbers as before. For a
like-for-like comparison of the new hardware, use `p3_bench`.

## Running from Ubuntu (WSL) on Windows

Windows Vivado has no `vivado.exe` on the WSL path; its launcher is `vivado.bat`, which has to
be started through `cmd.exe`. Find it once (recent versions install to `C:\AMDDesignTools`,
older ones to `C:\Xilinx`), then use it for every build and programming run:

```
V=$(ls /mnt/c/AMDDesignTools/*/Vivado/bin/vivado.bat /mnt/c/Xilinx/Vivado/*/bin/vivado.bat 2>/dev/null | head -1)
cmd.exe /c "$(wslpath -w "$V") -mode batch -source scripts/build_board.tcl -tclargs book_demo"
cmd.exe /c "$(wslpath -w "$V") -mode batch -source scripts/program_board.tcl -tclargs book_demo"
python.exe scripts/board_check.py --port COM10 --prog book_demo --runs 2
```

Use `python.exe` (Windows Python) for `board_check.py`: the COM ports belong to Windows.
Run everything from the repository folder, so `cmd.exe` starts in the same folder. Windows Vivado
works best on a normal Windows drive: if the repository lives inside Ubuntu (`~/...`), copy it to
`C:` for the board runs and keep using git in the Ubuntu copy:

```
mkdir -p /mnt/c/Users/<you>/SI_git && rm -rf /mnt/c/Users/<you>/SI_git/HFT_Hardware
cp -r ~/HFT_Hardware /mnt/c/Users/<you>/SI_git/ && cd /mnt/c/Users/<you>/SI_git/HFT_Hardware
```

If `python.exe` isn't found, give the full path of a Windows Python with `pyserial` (for Anaconda:
`/mnt/c/Users/<you>/anaconda3/python.exe`). Run the three commands one at a time:
`board_check.py` waits only 30 seconds for the reset button.

**Always give the program name to `program_board.tcl`.** Without it, it loads `board_check`'s
bitstream, and `board_check.py --prog book_demo` then fails with "HFT board check" on the board's
side of the diff.

(These are the numbers since Step 13, where every message spends one cycle in its lane's
queue. The Step 11 board run, before that, printed 34 changes and 13 decisions, 16 to 33 cycles.)

## Phase 1 on the board (Step 17)

The end-of-phase run: three programs, each built, loaded and checked twice.

| Program | Cores | What it shows |
|---|---|---|
| `tri_hello` | L, M, H | mailbox, shared RAM, a lane each, KILL |
| `lane_demo` | L, M, H | each core trading its own lane at the same time |
| `book_demo` | L only | the Phase 0 demo still right on the three-core chip |

For each one: `build_board.tcl`, `program_board.tcl`, then `board_check.py --runs 2` (see
"Running from Ubuntu" above). If a build's summary says `timing FAIL`, build it again with
`explore` after the program name (`-tclargs lane_demo explore`): Vivado then tries harder
to place and route the same design (same chip, same cycle counts; it takes longer).

## All three cores (Step 15)

`sw/programs/tri_hello` runs on all three cores (the same program; each core reads its
own number): a message goes round L -> M -> H -> L through the mailbox, each core counts
in the shared RAM, each makes a decision in its own lane, core L tries (and fails) to
change lane M, and core H sets KILL, after which no lane takes a decision. Each core
checks itself; LED3 on = all three passed.

```
cmd.exe /c "$(wslpath -w "$V") -mode batch -source scripts/build_board.tcl -tclargs tri_hello"
cmd.exe /c "$(wslpath -w "$V") -mode batch -source scripts/program_board.tcl -tclargs tri_hello"
python.exe scripts/board_check.py --port COM10 --prog tri_hello --runs 2
```

The build sees the `m/` and `h/` folders in `tb/vectors/core/tri_hello/` and puts all three
cores in the chip (8 block RAMs each). Each core's text is compared on its own; the order
the cores' lines come out in depends on the UART speed, so that is not compared.

## Three lanes trading (Step 16)

`sw/programs/lane_demo` runs on all three cores, each trading its own lane at the same
time: stock 3 in lane L (mean reversion), 6 in lane M (momentum), 9 in lane H (wide
spread, cool down after a jump). Cores M and H tell core L they're ready, core L starts
the feed, and at the end each core checks its own book against Python and core L prints
the totals. What the model says the board prints since Step 18 (lane H's book is 4 levels deep now, so
its numbers changed; each core's text, without the tags):

```
L: core L: lane L, stock 3, mean reversion (EMA)
L: saw 19 book changes, made 4 decisions (4 buy, 0 sell), position 4
L: book change -> decision: min 44, max 64, total 210 cycles
L: book: 7 bid / 7 ask levels, best 17473 x 88 / 17474 x 307, last trade 17472
L: feed done: 1024 messages, 726 of other stocks ignored, 20 bad checksums dropped
L: all lanes: 13 decisions (11 buy, 2 sell); positions L 4, M 4, H 1
L: all lanes: book change -> decision 44..134 cycles, total 991
L: lane demo: PASS (3 books = Python model)
L: core L: PASS
M: core M: lane M, stock 6, momentum (slope of 8)
M: saw 16 book changes, made 4 decisions (4 buy, 0 sell), position 4
M: book change -> decision: min 128, max 134, total 524 cycles
M: book: 8 bid / 7 ask levels, best 3011 x 187 / 3024 x 394, last trade 3014
M: core M: PASS
H: core H: lane H, stock 9, wide spread, cool down after a jump
H: saw 22 book changes, made 5 decisions (3 buy, 2 sell), position 1
H: jumps seen: 3
H: book change -> decision: min 45, max 62, total 257 cycles
H: book: 4 bid / 4 ask levels, best 10400 x 213 / 10710 x 65, last trade 10710
H: core H: PASS
```

```
cmd.exe /c "$(wslpath -w "$V") -mode batch -source scripts/build_board.tcl -tclargs lane_demo"
cmd.exe /c "$(wslpath -w "$V") -mode batch -source scripts/program_board.tcl -tclargs lane_demo"
python.exe scripts/board_check.py --port COM10 --prog lane_demo --runs 2
```

With its own core, each lane now sees 16 to 19 of its book's changes (one core going
round three lanes saw 7 each, `lanes_check`). Lane M's slope costs about 130 cycles
per decision in software; that is what the MAC unit of a later phase is for.

## Software vs lane hardware (Step 23)

`sw/programs/lane_demo2` plays the demo feed twice on all three cores: round 1 with the
strategies in software (like lane_demo), round 2 on the lane hardware (EMA unit, slope
unit, jump detector) with the risk checks on. Core L prints both rounds side by side.
What the model says core L prints at the end:

```
lane  round     changes  taken  rejected  cycles/decision (min..max, average)
  L   software       16      4         0  58..71, 63
  L   hardware       20      2         0  42..46, 44
  M   software       15      4         0  143..168, 152
  M   hardware       20      4         4  41..54, 48
  H   software       14      6         0  57..78, 66
  H   hardware       17      4         5  35..70, 51
lane demo 2: PASS (6 books = Python model)
```

"rejected" are orders the lane's risk checks turned down (position limit 4 on every
lane; lane H also size 1, a price band, 2 orders then one every 200 cycles, and its
cool-down after a jump). Same commands as lane_demo, with `lane_demo2`.

## Phase 4 mini demo (`p4_demo`)

`sw/programs/p4_demo` is the program for showing the project live on a terminal. Full
description: [`PHASE4_MINI_DEMO_SPEC.md`](PHASE4_MINI_DEMO_SPEC.md). `lane_demo2` is unchanged.

1. Banner and one line per core (lane, stock, strategy, core type).
2. **PREDICTION** per core, printed before anything is timed: the instruction counts of each
   timed kernel window (from `p4_pred.h`, counted on the model from this exact binary) and the
   cycles the formula gives: `ins + 2 x br + rd + P x div + wait` (P = 33 on L / H, 17 on M).
3. **ROUND 1** (strategies in C) and **ROUND 2** (lane hardware + risk checks): lane_demo2's
   trading. Every decision is logged while the round runs and printed straight after it: book
   change number, cycles since the round's first change, bid/ask, BUY/SELL, ACCEPT (position,
   measured cycles from book change to decision) or REJECT (the risk rule). The feed takes about
   1,000 cycles; one character on the UART takes 4,340, so live printing would change the round.
4. **KERNEL**: each core runs its decision rule over its stock's real best-price sequence in plain
   C, and (L, M) with its own instructions (`ema.*`, `mac.*`), timed right after round 2 and
   printed with that core's round 2 block; measured cycles = predicted (exact), decisions
   C = custom = Python, speedup C / custom on the same work.
5. Core L: the live-round table, then the kernel table (`Core  C cycles  HW cycles  Speedup
   Prediction check`, predicted cycles in brackets), then `P4 DEMO RESULT: PASS` (or FAIL with
   the number of failed checks).

**One core prints at a time.** The three cores pass a turn L -> M -> H through the mailbox, and
each core empties its UART buffer before handing on, so every block (banner + prediction, round
1, round 2 + kernel) comes out as L's lines, then M's, then H's, never mixed. The turn is only
passed between rounds, never during trading or a timed kernel.

Model numbers for the kernel (simulation; the board must print the same):

| core | C cycles | custom cycles | speedup | decisions (buy / sell / hold) |
|---|---|---|---|---|
| L | 1,798 | 1,603 (`ema.upd`) | 1.12x | 18 / 0 / 82 |
| M | 9,839 | 8,804 (`mac`) | 1.12x | 53 / 0 / 31 |
| H | 1,988 | n/a (plain core) | n/a | 4 / 4 / 68 |

LEDs: PASS = LED2 + LED3 on, LED4 off. FAIL = LED2 + LED4 on, LED3 off, the number of
failed checks of core L on LED15-8. LED7-5 light as each core finishes. Restart with the red
**CPU RESET** button.

```
python model/p4_demo_ref.py            # only after changing p4_demo.c (2-pass build, predictions)
python model/gen_core_vectors.py       # image + model answers in tb/vectors/core/p4_demo
vivado -mode batch -source scripts/build_board.tcl -tclargs p4_demo
vivado -mode batch -source scripts/program_board.tcl -tclargs p4_demo
python scripts/board_check.py --port COM8 --prog p4_demo --runs 2
```

Tera Term: Serial, the board's COM port, 115200, 8N1, no flow control, and
**Setup -> Terminal -> New-line, Receive: LF** (the board ends lines with LF only). With
Receive: CR (Tera Term's default) every line starts where the last one ended, so the text runs
diagonally across the screen and wraps.

## Hardware vs C speed (`p4_speed`, mini demo)

`sw/programs/p4_speed` runs on core L alone and times two pieces of work, once in our
hardware and once in C on the core, on exactly the same data. Both results are compared
value by value, so the screen shows they did the same work.

| Work | Hardware | C on core L | Speed-up |
|---|---|---|---|
| 512 feed messages: checksum + type check, route by stock, update 3 order books (16 / 8 / 4 levels) | 529 cycles (feed + book units, 1 per message) | 31,632 cycles (61.8 per message) | 59.8x |
| slope of the last 16 prices of lane M (16 multiply-adds) | 2 cycles (one load from the slope unit, which works it out in 17 cycles in parallel) | 132 cycles | 66.0x |

These are model numbers (simulation); the board must print the same. They compare the
pieces of work that our hardware takes over, not a whole decision: from book change to
decision, the lanes are 1.1x to 2.7x faster (`p4_demo`, `lane_demo2`).
The C messages come from `p4s_feed.h` (`python model/p4_speed_data.py`, the first 512
messages of the demo feed). Commands: as for `p4_demo`, with `p4_speed`.

### Second feed (`p4_speed2`)

`sw/programs/p4_speed2` is `p4_speed` again: the same code, the same text on the terminal,
the same checks (exit code = failed checks, LED3 = all equal). Only the market feed is
different: 512 new messages from `feed_gen.py` with seed 7 (`--n 512 --seed 7 --symbols 12
--bad-every 64`), so other prices, another mix of add / cancel / trade (298 / 90 / 124, the
demo feed's first 512 have 253 / 97 / 162) and 7 messages with a broken checksum, which the
hardware and the C code must both drop. The feed files are in `tb/vectors/feed_p4_speed2/`
(this program's `feed.hex` is loaded into the feed memory by the board build and by `tb_soc`),
the C tables in `sw/programs/p4_speed2/p4s_feed.h`; both come from
`python model/p4_speed2_data.py` (`--check` is the test `py_p4_speed2_data`).

Model numbers (simulation; the board must print the same):

| Work | Hardware | C on core L | Speed-up |
|---|---|---|---|
| 512 feed messages (7 dropped, bad checksum) | 529 cycles | 31,674 cycles (61.9 per message) | 59.9x |
| slope of the last 16 prices of lane M (slope 897) | 2 cycles | 132 cycles | 66.0x |

```
python model/p4_speed2_data.py         # only after changing the feed (seed, length, ...)
python model/gen_core_vectors.py       # image + model answers in tb/vectors/core/p4_speed2
vivado -mode batch -source scripts/build_board.tcl -tclargs p4_speed2
vivado -mode batch -source scripts/program_board.tcl -tclargs p4_speed2
python scripts/board_check.py --port COM8 --prog p4_speed2 --runs 2
```

## C cycles vs hardware cycles on the 8-digit display (`seg_demo`)

`sw/programs/seg_demo` (core L alone) does the order-book work of `p4_speed` twice: the
feed unit plays 512 messages into the three lane books (hardware), then core L does the
same checks, routing and book updates in C on the same messages. Both are timed with the
cycle counter and compared level by level. Then core L writes the results to the board's
8-digit display and finishes. The display keeps them (`rtl/periph/seg7_pages.v`, 8 pages);
**flip the switches to choose what it shows**:

| SW2 | SW1 | SW0 | Display | Meaning |
|---|---|---|---|---|
| down | down | down | `C   28400` | C on core L: 28,400 cycles for the 512 messages |
| down | down | **up** | `H     529` | the hardware: 529 cycles |
| down | **up** | any | `SP   53.7` | speed-up, C / hardware (`5P` is how S looks on 7 segments) |
| **up** | down | down | `C.   55.5` | per message: C |
| **up** | down | **up** | `H.    1.0` | per message: hardware (one message per clock) |
| **up** | **up** | any | `SP   53.7` | speed-up |

If C and the hardware ever disagree, every page shows `FAIL` and the number of failed
checks (and LED4 lights, as in every program). These are the model's numbers; the board must
show the same, and prints them on the UART too, so `board_check` compares them byte for
byte. The speed-up is a bit lower than `p4_speed`'s 59.8x because the C code here does only
the book work (`p4_speed`'s C loop also keeps lane M's price history for its second test).

```
vivado -mode batch -source scripts/build_board.tcl -tclargs seg_demo
vivado -mode batch -source scripts/program_board.tcl -tclargs seg_demo
python scripts/board_check.py --port COM8 --prog seg_demo --runs 2
```

(from Ubuntu: the `cmd.exe /c "$(wslpath -w "$V") ..."` form, see "Running from Ubuntu (WSL) on
Windows".) The red reset button runs the program again; the display is blank for the
fraction of a millisecond before the new numbers are written. The display pins and SW0-2 are in `constraints/nexys_a7.xdc`; every
other program leaves the display blank.

## The visual demo: Market Replay (`tools/viz/hft_replay.html`)

A web page that draws what the board does while `p4_demo` runs (and shows `seg_demo`'s numbers).
**Double-click `tools/viz/hft_replay.html`** (Chrome or Edge), program the board with `p4_demo`
as usual, then:

1. **Connect board**: pick the board's COM port (the one `board_check --list` shows). Close
   `board_check` / PuTTY first: only one program can have the port open.
2. Press the red **CPU RESET** button. The board prints its text as always; the page reads it
   and plays it back at a pace you can follow (the board does the whole run in about 1 ms and
   prints it in under a second). The **pace** slider changes the speed.

What it shows:
- one row per lane (stock 3 / 6 / 9), two charts each: round 1 (the strategy in C) and round 2
  (the lane hardware + risk checks). The green / red lines are the best bid / ask after every
  book change of the feed; blue dots are the changes the core noticed; ▲ BUY / ▼ SELL markers
  are its decisions (✕ = rejected by the risk checks, hover for the reason), and the dotted
  line after a marker is the reaction time. The x axis is cycles from the first change the
  core noticed (50 cycles = 1 µs), the same numbers the board prints.
- software vs hardware reaction time per lane (bars), the kernel's C vs custom-instruction
  cycles with predicted vs measured ("EXACT" when they are equal), the overall verdict;
- `seg_demo`: C vs hardware cycles and the 8-digit display, with clickable switches.
- the board's text at the bottom, as it arrives.

**Replay p4_demo / Replay seg_demo** play the same show without a board, from the model's
text (what the board must print). **Load log** plays a saved board output (for example
`board_check ... | tee log.txt`). Listening costs the board nothing: it prints the same text
whether the page is connected or not.

The price lines are not sent by the board (it only prints the moments it acted): they come from
`model/viz_data.py`, which runs `p4_demo` on the three-core model, records every book change,
and checks that every event the model prints sits exactly on one of them (test `py_viz_data`).
After changing `p4_demo` or the feed: `python model/viz_data.py` (rewrites the data in the page).

## One core, three lanes (Step 13)

`sw/programs/lanes_check` sends stock 3 to lane L, 6 to lane M and 9 to lane H, plays the
demo feed, goes round the three lanes making decisions, and checks all three books
against Python at the end (685 bytes). Same commands, with `lanes_check`.

## Running another program

Any program folder in `tb/vectors/core/` works, for example the C smoke test:

```
vivado -mode batch -source scripts/build_board.tcl -tclargs smoke
vivado -mode batch -source scripts/program_board.tcl -tclargs smoke
python scripts/board_check.py --port COM5 --prog smoke
```

## If something goes wrong

| What you see | Likely reason |
|---|---|
| "Nothing came from the board" | wrong COM port, another program has the port open, bitstream not loaded, or the button wasn't pressed in time (30 seconds; just run `board_check.py` again, no need to build or program again) |
| LED1 stays off | the clock didn't lock, or the reset button is stuck |
| text arrives but is garbage | wrong baud rate in a terminal program (must be 115200) |
| the board prints "HFT board check" when you checked another program | `program_board.tcl` was run without the program name, so it loaded `board_check` |
| the cycle numbers differ by a little | the board does not match the timing model: keep the output, this is exactly what the check is for |
| `program_board.tcl` finds no board | cable drivers missing (re-run Vivado's installer and tick "Install Cable Drivers"), or the board is off |
| `build_board.tcl` stops with `can not find channel named "file..."` | an old `build_board.tcl` (Steps 17-23 had this bug); fixed in Step 24 |

## Notes

- Pressing reset restarts the program but does not reload the memories. The start-up code
  (`sw/lib/crt0.S`) handles that: it copies the starting values of `.data` back from a saved
  copy and clears `.bss`, so every run starts the same way (Step 7).
- The design only lives in the FPGA until the board is switched off.
- Every program needs its own bitstream (the program is baked into the block RAMs), so
  switching programs means running `build_board.tcl` again with the new name.
- Files: `rtl/top/top_board.v` (board top level), `constraints/nexys_a7.xdc` (pins),
  `scripts/build_board.tcl`, `scripts/program_board.tcl`, `scripts/board_check.py`.
  Simulation test of the same top level: `tb/top/tb_top_board.v`.
