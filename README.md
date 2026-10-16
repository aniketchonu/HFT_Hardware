# HFT on RISC-V: Group 2

Three-lane trading processor on the Nexys A7-100T: RISC-V cores plus hardware order books that turn market messages into buy/sell decisions in a fixed number of clock cycles.

The design is in the design PDF. How we test everything is in `docs/VERIFICATION.md`.

## Where things are

```
rtl/include/   message format + address map (the ONE place they're defined)
rtl/core/      the processor (5-stage RV32IM pipeline)
rtl/periph/    UART
rtl/feed/      feed BRAM, parser (later: classifier, dispatcher)
rtl/orderbook/ order book
rtl/lane/      per-lane hardware (EMA, MAC, jump detector), Phase 2
rtl/risk/      risk checks
rtl/mem/       instruction / data memory, arbiter
rtl/mmio/      address decoder, cycle counter, mailbox
rtl/top/       top-level designs for the board
tb/            testbenches, same folders as rtl/
tb/vectors/    test data made by the Python scripts
model/         Python golden models + their tests
sw/lib/        startup code, linker script, C helpers
sw/programs/   C programs (one folder each)
scripts/       build + test scripts
tests/board/   tiny designs for checking the board itself (UART hello / echo)
constraints/   pin files (.xdc)
docs/          report, diagrams, verification plan
build/         generated stuff, safe to delete
results/       test logs and summaries
```

## One-time setup (Windows)

1. **Python 3**: you already have it (Anaconda works).
2. **Vivado**: already installed. The test script looks in the usual places (`C:\Xilinx\Vivado\<version>\bin`, `D:\Vivado\<version>\Vivado\bin`, ...). If yours is somewhere else, set `VIVADO_BIN` to the folder that has `xvlog.bat` in it.
3. **RISC-V compiler**: only needed to compile C for our cores. Your normal C compiler can't do this, because it makes PC programs, not RISC-V ones. Download xPack RISC-V GCC (https://github.com/xpack-dev-tools/riscv-none-elf-gcc-xpack/releases), unzip it anywhere, and add its `bin` folder to PATH. Check with `riscv-none-elf-gcc --version`. Without it, everything else still works; only the C test gets skipped.

Our C code is written in old-school C89 style (variables declared at the top of a block, no `for (int i...)`), so older GCC versions are fine too.

## Running the tests in Vivado

Two ways, both use Vivado's own simulator (XSim):

**A. One command for everything (fastest):**
```
python scripts/run_tests.py
```
It prints `Verilog simulator: xsim (...)` at the top, so you know Vivado is being used.

**B. In the Vivado GUI (to look at waveforms):**
1. In Vivado's Tcl console: `source C:/path/to/SI/scripts/create_vivado_project.tcl`
2. This creates `SI/vivado/hft_sim` with one simulation set per testbench (`sim_uart`, `sim_msg_format`, ...).
3. In the Sources window, right-click a `sim_...` set, choose **Make Active**, then **Run Simulation**.
4. The Tcl console shows `TEST PASSED` or `TEST FAILED` at the end.

After adding a new testbench to `scripts/run_tests.py`, run `python scripts/run_tests.py --vivado-tcl` and source the Tcl again.

## Everyday commands

```
python scripts/run_tests.py              # run every test (do this before every push)
python scripts/run_tests.py --sim iverilog   # use Icarus instead of Vivado, if you have it
python scripts/run_tests.py uart         # just the tests with "uart" in the name
python scripts/run_tests.py --list       # what each test checks

python scripts/build_sw.py smoke         # compile sw/programs/smoke -> build/smoke/imem.hex, dmem.hex
python model/rv32im_iss.py build/smoke/imem.hex build/smoke/dmem.hex   # run it on the Python CPU model

python model/feed_gen.py --n 200 --seed 3    # make a test market feed in tb/vectors/feed/
python model/gen_core_vectors.py         # remake the core test programs + expected answers
python scripts/gen_headers.py            # after editing anything in rtl/include/
```

## Rules we stick to

- Change the message format or an address only in `rtl/include/*.vh`, then run `python scripts/gen_headers.py`.
- Every new module gets a self-checking testbench and an entry in `scripts/run_tests.py`.
- Verilog is plain Verilog-2001 (works in every Vivado version). C is C89 style.
- `python scripts/run_tests.py` must say `0 failed` before anything gets merged.
- Constants and strings in C go to D-BRAM (the linker script handles this). The core can't read data out of I-BRAM.

## Progress

- [x] Step 0: folders, shared definitions, Python models, test runner, C build flow
- [x] Step 1: core in place, unrelated accelerators removed, core tests added (+ 2 core bugs fixed, see `rtl/core/CHANGES.md`)
- [ ] Step 2: caches → direct BRAM, keep the stall path as `freeze`
- [ ] Step 3: remove FPU / Zbb / branch predictor
- [ ] Step 4: fix the hazard unit's false stalls
- [ ] Step 5: connect the 34-cycle divider with freeze
- [ ] Step 6: MMIO decoder + cycle counter
- [ ] Step 7: the 5 C benchmarks
- [ ] Step 8: feed BRAM + parser
- [ ] Step 9: order book (DEPTH parameter)
- [ ] Step 10: order book on MMIO + top level
- [ ] Step 11: on the board
