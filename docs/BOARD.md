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
| 1 | the core is running (clock locked, reset button not pressed) |
| 2 | the program finished |
| 3 | it finished with exit code 0 (all checks passed) |
| 15-8 | exit code (number of failed checks) |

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
| "Nothing came from the board" | wrong COM port, another program has the port open, bitstream not loaded, or the button wasn't pressed in time |
| LED1 stays off | the clock didn't lock, or the reset button is stuck |
| text arrives but is garbage | wrong baud rate in a terminal program (must be 115200) |
| the cycle numbers differ by a little | the board does not match the timing model: keep the output, this is exactly what the check is for |
| `program_board.tcl` finds no board | cable drivers missing (re-run Vivado's installer and tick "Install Cable Drivers"), or the board is off |

## Notes

- Pressing reset restarts the program but does not reload the memories. Values the last run
  wrote to initialised variables (`.data`) stay. `board_check` only writes to `.bss` (cleared
  at start), so it gives the same output every time. Step 7 fixes this for all programs.
- The design only lives in the FPGA until the board is switched off.
- Files: `rtl/top/top_board.v` (board top level), `constraints/nexys_a7.xdc` (pins),
  `scripts/build_board.tcl`, `scripts/program_board.tcl`, `scripts/board_check.py`.
  Simulation test of the same top level: `tb/top/tb_top_board.v`.
