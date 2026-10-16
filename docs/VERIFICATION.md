# How we test this project

The rule: **nothing counts as done until a test proves it, and the test can actually fail.**

Run every test with one command:

```
python scripts/run_tests.py
```

Testbenches run in **Vivado's simulator (XSim)** when Vivado is found, otherwise in Icarus Verilog. The same files work in both, because they're plain Verilog-2001 (checked with Icarus in strict `-g2001` mode and linted with Verilator). To click through them in the Vivado GUI, see "Running the tests in Vivado" in the README.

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
- coming: order book model, lane models (EMA, momentum slope, jump detector, risk)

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
- **Pin assignments.** Checked on the board with the simple UART tests in `tests/board/`.

## Current tests

| Name | File | What it proves |
|---|---|---|
| `headers` | `scripts/gen_headers.py --check` | C/Python constants are up to date with `rtl/include/*.vh` |
| `vivado_tcl` | `scripts/run_tests.py --check-vivado-tcl` | The Vivado project script has a simulation set for every testbench |
| `py_msg` | `model/tests/test_msg.py` | Message packing, field limits, a known hex value, every 1-bit error caught by the checksum |
| `py_feed_gen` | `model/tests/test_feed_gen.py` | Repeatable feeds, the book never goes negative, all types/classes present, bad checksums exactly where asked |
| `py_iss` | `model/tests/test_iss.py` | ISS matches the RISC-V spec: M-extension corner cases, every ALU op, branches, loads/stores, x0, errors, MMIO, compiled smoke program |
| `msg_format` | `tb/include/tb_msg_format.v` | Verilog field macros + checksum agree with Python on 2,308 messages (270 with bad checksums) |
| `uart` | `tb/periph/tb_uart_loopback.v` | UART frame shape and exact timing, all 256 values, back-to-back, ±3% clock error, glitch rejection, reset mid-frame |

## Adding a test

1. Write `tb/<area>/tb_<module>.v` following the rules above (copy `tb_uart_loopback.v` as a template).
2. Add one entry to the `TESTS` list in `scripts/run_tests.py`.
3. Run `python scripts/run_tests.py --vivado-tcl` so the Vivado project gets a simulation set for it.
4. Run it, then break the module on purpose and check it fails.
5. Testbench files that read data take the folder from `+VECDIR=...` (the runner and the Vivado project set it). Never hard-code a path.
