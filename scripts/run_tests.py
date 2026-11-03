#!/usr/bin/env python3
"""
run_tests.py - run every test in the project with one command.

    python scripts/run_tests.py            # run everything
    python scripts/run_tests.py uart       # only tests whose name contains "uart"
    python scripts/run_tests.py --list     # show all tests and what they check
    python scripts/run_tests.py -v         # also print each test's full output
    python scripts/run_tests.py --sim xsim      # force Vivado's simulator
    python scripts/run_tests.py --sim iverilog  # force Icarus Verilog
    python scripts/run_tests.py --vivado-tcl    # (re)write scripts/create_vivado_project.tcl

Works the same on Windows and Linux. Needs:
    Python 3.8+                         (everything)
    Vivado (xvlog/xelab/xsim) OR Icarus (the Verilog testbenches; Vivado is used if found)
    a RISC-V GCC or clang               (only for tests that compile C; skipped if missing)

Vivado is found on PATH, or in the usual install folders (C:/Xilinx/Vivado/<ver>/bin,
/tools/Xilinx/..., /opt/Xilinx/...). Set VIVADO_BIN to its bin folder to choose one.

A test PASSES only if: it exits with code 0, its output contains "TEST PASSED",
and it never prints "TEST FAILED". Logs go to results/logs/<name>.log and a
summary to results/test_summary.txt.

To add a test: add one entry to TESTS below.
"""
import argparse
import glob
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PY = sys.executable
SIM_DIR = ROOT / "build/sim"
LOG_DIR = ROOT / "results/logs"

# Each test: name, what it checks, and either
#   "cmd": a command to run, or
#   "tb": top testbench file + "src": RTL files  (run in XSim or Icarus)
#         optional "inc": extra include folders, "plusargs": extra +ARG=value for the run
# "pre": commands to run first (e.g. make test vectors)

# the processor: every file in rtl/core, plus the two block-RAM memories it runs from;
# since Step 28 also core H's 3-stage core (rtl/core3), which hft_soc.v / tb_core.v can pick
CORE_SRC = sorted(str(p.relative_to(ROOT)).replace("\\", "/") for p in (ROOT / "rtl/core").glob("*.v")) \
    + sorted(str(p.relative_to(ROOT)).replace("\\", "/") for p in (ROOT / "rtl/core3").glob("*.v")) \
    + ["rtl/mem/imem_bram.v", "rtl/mem/dmem_bram.v"]
CORE_INC = ["rtl/core", "rtl/core3"]
CORE_VECTORS = [PY, "model/gen_core_vectors.py"]
# the full system: core + memories + MMIO devices + feed unit + order book (Step 10)
SOC_SRC = ["rtl/top/hft_soc.v", "rtl/mmio/mmio_devices.v", "rtl/mmio/market_regs.v", "rtl/periph/sync_fifo.v",
           "rtl/periph/uart_merger.v", "rtl/mmio/mailbox3.v", "rtl/mem/shared_ram.v", "rtl/mem/arbiter3.v",
           "rtl/periph/uart_tx.v", "rtl/periph/uart_rx.v", "rtl/feed/feed_unit.v", "rtl/feed/feed_bram.v",
           "rtl/feed/msg_parser.v", "rtl/orderbook/order_book.v", "rtl/orderbook/book_side.v",
           "rtl/feed/classifier.v", "rtl/feed/dispatcher.v", "rtl/feed/market_lanes.v", "rtl/lanes/ema_unit.v", "rtl/lanes/mom_unit.v",
           "rtl/lanes/jump_unit.v", "rtl/lanes/risk_check.v", "rtl/periph/seg7_pages.v"]
FEED_VECTORS = [PY, "model/gen_feed_vectors.py"]
BOOK_VECTORS = [PY, "model/gen_book_vectors.py"]
LANES_VECTORS = [PY, "model/gen_lanes_vectors.py"]
EMA_VECTORS = [PY, "model/gen_ema_vectors.py"]
MOM_VECTORS = [PY, "model/gen_mom_vectors.py"]
JUMP_VECTORS = [PY, "model/gen_jump_vectors.py"]
RISK_VECTORS = [PY, "model/gen_risk_vectors.py"]
TRI_VECTORS = [PY, "model/gen_tri_vectors.py"]

TESTS = [
    {"name": "headers",
     "about": "C and Python constants match rtl/include/*.vh (no stale generated files)",
     "cmd": [PY, "scripts/gen_headers.py", "--check"]},
    {"name": "vivado_tcl",
     "about": "scripts/create_vivado_project.tcl lists every testbench below (rerun --vivado-tcl if not)",
     "cmd": [PY, "scripts/run_tests.py", "--check-vivado-tcl"]},
    {"name": "py_msg",
     "about": "Python message pack/unpack, checksum catches every 1-bit error",
     "cmd": [PY, "model/tests/test_msg.py"]},
    {"name": "py_feed_gen",
     "about": "feed generator: repeatable, never cancels more than rests, classes behave",
     "cmd": [PY, "model/tests/test_feed_gen.py"]},
    {"name": "py_iss",
     "about": "golden RV32IM simulator: spec corner cases, ALU, branches, memory, MMIO, smoke program",
     "cmd": [PY, "model/tests/test_iss.py"]},
    {"name": "msg_format",
     "about": "Verilog msg_format.vh macros agree with Python on 2300 messages",
     "pre": [[PY, "model/gen_msg_vectors.py"]],
     "tb": "tb/include/tb_msg_format.v", "src": []},
    {"name": "uart",
     "about": "uart_tx/uart_rx: frame shape, 256-byte loopback, back-to-back, 3% clock error, glitch, reset",
     "tb": "tb/periph/tb_uart_loopback.v", "src": ["rtl/periph/uart_tx.v", "rtl/periph/uart_rx.v"]},
    {"name": "imem_bram",
     "about": "instruction BRAM: starts as nops, exactly 1-cycle read, steady while held, 5000 random reads",
     "tb": "tb/mem/tb_imem_bram.v", "src": ["rtl/mem/imem_bram.v"]},
    {"name": "dmem_bram",
     "about": "data BRAM: 1-cycle read, all byte strobes, same-edge write+read sees new data, 20000 random cycles",
     "tb": "tb/mem/tb_dmem_bram.v", "src": ["rtl/mem/dmem_bram.v"]},
    {"name": "uart_merger",
     "about": "three cores' text on one UART: tagged pieces, long lines split with '+', partial lines flushed, cores take turns, text back exactly",
     "tb": "tb/periph/tb_uart_merger.v",
     "src": ["rtl/periph/uart_merger.v", "rtl/periph/sync_fifo.v", "rtl/periph/uart_tx.v", "rtl/periph/uart_rx.v"]},
    {"name": "seg7",
     "about": "the 8-digit display (seg_demo): 8 pages written / read back, nothing else written, the switches pick the page, each digit in its place, active low, scan order and timing, switch delay, reset",
     "tb": "tb/periph/tb_seg7_pages.v", "src": ["rtl/periph/seg7_pages.v"]},
    {"name": "mailbox3",
     "about": "mailbox vs a model: right slot, news bits, read clears (strobe only), send on the read's edge wins, 20000 random cycles, KILL",
     "tb": "tb/mmio/tb_mailbox3.v", "src": ["rtl/mmio/mailbox3.v"]},
    {"name": "sync_fifo",
     "about": "FIFO vs a model every cycle: full/empty edges, same-edge read+write, reset, 30000 random cycles",
     "tb": "tb/periph/tb_sync_fifo.v", "src": ["rtl/periph/sync_fifo.v"]},
    {"name": "mmio_devices",
     "about": "one core's devices: TX to the merger (dropped while full), RX/status bits, exact counter + HI latch + clear, stamps, SYS, CORE_ID",
     "tb": "tb/mmio/tb_mmio_devices.v", "src": ["rtl/mmio/mmio_devices.v"]},
    {"name": "py_feed_model",
     "about": "feed model: checksum/reserved rules, counters, COUNT cut, hand-worked cases, agrees with msg.py",
     "cmd": [PY, "model/tests/test_feed_model.py"]},
    {"name": "feed_bram",
     "about": "feed memory 1024 x 64: exactly 1-cycle read, all 1024 words, re = 0 holds, 5000 random cycles",
     "pre": [FEED_VECTORS],
     "tb": "tb/feed/tb_feed_bram.v", "src": ["rtl/feed/feed_bram.v"]},
    {"name": "msg_parser",
     "about": "parser vs Python on 4000 words (bad checksums, reserved, junk), busy book, flush/clear, 1-cycle latency, counters saturate",
     "pre": [FEED_VECTORS],
     "tb": "tb/feed/tb_msg_parser.v", "src": ["rtl/feed/msg_parser.v"]},
    {"name": "feed_unit",
     "about": "feed unit vs Python: 7 runs (COUNT 0..2000, busy book), exact timing START+3+i, STATUS, stop, restart",
     "pre": [FEED_VECTORS],
     "tb": "tb/feed/tb_feed_unit.v",
     "src": ["rtl/feed/feed_unit.v", "rtl/feed/feed_bram.v", "rtl/feed/msg_parser.v"]},
    {"name": "py_book_model",
     "about": "order book model: sorting, same-price add, removal at 0, full-side overflow, missing prices, caps, clear",
     "cmd": [PY, "model/tests/test_book_model.py"]},
    {"name": "order_book",
     "about": "order book DEPTH 4/8/16 vs Python after each of 3000 ops (overflow, missing, caps, clear), hand-written checks",
     "pre": [FEED_VECTORS, BOOK_VECTORS],
     "tb": "tb/orderbook/tb_order_book.v", "src": ["rtl/orderbook/order_book.v", "rtl/orderbook/book_side.v"]},
    {"name": "feed_book",
     "about": "feed unit + order book: book vs Python after every hand-over for 4 symbols, updated pulses, feed timing unchanged",
     "pre": [FEED_VECTORS, BOOK_VECTORS],
     "tb": "tb/orderbook/tb_feed_book.v",
     "src": ["rtl/feed/feed_unit.v", "rtl/feed/feed_bram.v", "rtl/feed/msg_parser.v",
             "rtl/orderbook/order_book.v", "rtl/orderbook/book_side.v"]},
    {"name": "py_lanes_model",
     "about": "three-lane model: lane and edge of every message, queues fill -> feed waits, ignore, restart, table layout",
     "cmd": [PY, "model/tests/test_lanes_model.py"]},
    {"name": "classifier",
     "about": "class table: reset = all ignore, each symbol alone, 2000 random writes, all 32 lookups after each",
     "tb": "tb/feed/tb_classifier.v", "src": ["rtl/feed/classifier.v"]},
    {"name": "dispatcher",
     "about": "dispatcher vs a model every cycle: right queue, waits when full, ignore never waits, flush/clear, counters saturate",
     "tb": "tb/feed/tb_dispatcher.v", "src": ["rtl/feed/dispatcher.v"]},
    {"name": "market_lanes",
     "about": "feed -> 3 lanes vs the cycle model: 7 runs with held lanes, every book after every message on the model's edge",
     "pre": [FEED_VECTORS, LANES_VECTORS],
     "tb": "tb/feed/tb_market_lanes.v",
     "src": ["rtl/feed/market_lanes.v", "rtl/feed/classifier.v", "rtl/feed/dispatcher.v", "rtl/periph/sync_fifo.v",
             "rtl/feed/feed_unit.v", "rtl/feed/feed_bram.v", "rtl/feed/msg_parser.v",
             "rtl/orderbook/order_book.v", "rtl/orderbook/book_side.v"]},
    {"name": "py_ema_model",
     "about": "lane L's EMA model: hand-worked steps (rise, fall rounds down, empty side, k 0 / 15, widest x), IND layout, timing in the market model",
     "cmd": [PY, "model/tests/test_ema_model.py"]},
    {"name": "ema_unit",
     "about": "lane L's EMA unit vs Python on 20000 edges: first value, rises and falls, every k, empty sides, clear wins",
     "pre": [EMA_VECTORS],
     "tb": "tb/lanes/tb_ema_unit.v", "src": ["rtl/lanes/ema_unit.v"]},
    {"name": "py_mom_model",
     "about": "lane M's history + slope model: weights, straight lines, filling up, 17-edge latency, restart, clear, IND layout, timing in the market model",
     "cmd": [PY, "model/tests/test_mom_model.py"]},
    {"name": "mom_unit",
     "about": "lane M's history + slope unit vs Python on 30000 edges: filling up, rise / fall / flat, widest prices, restarts, clears",
     "pre": [MOM_VECTORS],
     "tb": "tb/lanes/tb_mom_unit.v", "src": ["rtl/lanes/mom_unit.v"]},
    {"name": "py_jump_model",
     "about": "lane H's jump detector model: first price, step T / T + 1, cool-down count-down and restart, widest step, count at 255, IND layout, the SIGNAL block in the market model",
     "cmd": [PY, "model/tests/test_jump_model.py"]},
    {"name": "jump_unit",
     "about": "lane H's jump detector vs Python on 30000 edges: jumps, cool-downs, T / N writes, widest step, count at 255, clears",
     "pre": [JUMP_VECTORS],
     "tb": "tb/lanes/tb_jump_unit.v", "src": ["rtl/lanes/jump_unit.v"]},
    {"name": "py_risk_model",
     "about": "risk checks model: decision format, position limit both ways, size, band (also with an empty side), token bucket timing, START, position held, in the market model",
     "cmd": [PY, "model/tests/test_risk_model.py"]},
    {"name": "risk_check",
     "about": "risk checks (lane H's five rules and lanes L / M's two) vs Python on 30000 edges: every rule, the bucket, KILL, cooling, START",
     "pre": [RISK_VECTORS],
     "tb": "tb/lanes/tb_risk_check.v", "src": ["rtl/lanes/risk_check.v"]},
    {"name": "py_market_model",
     "about": "cycle-exact market model (used by the ISS): 3 lanes, class table, when books/STATUS/done/drops/TIN appear; stop, restart, CFG",
     "cmd": [PY, "model/tests/test_market_model.py"]},
    {"name": "py_book_demo_ref",
     "about": "book_demo's expected book (sw/programs/book_demo/book_exp.h) is up to date with the Python models",
     "cmd": [PY, "model/book_demo_ref.py", "--check"]},
    {"name": "py_lanes_check_ref",
     "about": "lanes_check's expected books (sw/programs/lanes_check/lanes_exp.h) are up to date with the Python models",
     "cmd": [PY, "model/lanes_check_ref.py", "--check"]},
    {"name": "py_lane_demo_ref",
     "about": "lane_demo's expected books (sw/programs/lane_demo/lane_exp.h) are up to date with the Python models",
     "cmd": [PY, "model/lane_demo_ref.py", "--check"]},
    {"name": "py_lane_demo2_ref",
     "about": "lane_demo2's expected books (sw/programs/lane_demo2/lane2_exp.h) are up to date with the Python models",
     "cmd": [PY, "model/lane_demo2_ref.py", "--check"]},
    {"name": "py_p4_demo_ref",
     "about": "p4_demo (Phase 4 mini demo): kernel inputs up to date with the feed model; the predicted cycles "
              "(p4_pred.h) re-counted on the saved image with the timing formula and the per-core divide cost; "
              "source still compiles to that image",
     "pre": [CORE_VECTORS],
     "cmd": [PY, "model/p4_demo_ref.py", "--check"]},
    {"name": "py_viz_data",
     "about": "the visual demo tools/viz/hft_replay.html: its price data is up to date with p4_demo on the three-core model, every event p4_demo prints sits on a recorded book change, its Replay text = the model's text",
     "pre": [CORE_VECTORS],
     "cmd": [PY, "model/viz_data.py", "--check"]},
    {"name": "py_p4_speed2_data",
     "about": "p4_speed2 (second speed demo): its feed (tb/vectors/feed_p4_speed2: 512 messages, seed 7, a few "
              "corrupted) and the C tables in sw/programs/p4_speed2/p4s_feed.h are up to date with feed_gen.py",
     "cmd": [PY, "model/p4_speed2_data.py", "--check"]},
    {"name": "market_regs",
     "about": "feed, class table, 3 lanes on the MMIO bus: decode, CFG/LEVEL/SIGNAL/TOUT per lane, whole run vs Python, STATUS bit0, START/CFG",
     "pre": [FEED_VECTORS, BOOK_VECTORS],
     "tb": "tb/mmio/tb_market_regs.v",
     "src": ["rtl/mmio/market_regs.v", "rtl/lanes/ema_unit.v", "rtl/lanes/mom_unit.v", "rtl/lanes/jump_unit.v", "rtl/lanes/risk_check.v", "rtl/feed/market_lanes.v", "rtl/feed/classifier.v", "rtl/feed/dispatcher.v",
             "rtl/periph/sync_fifo.v", "rtl/feed/feed_unit.v", "rtl/feed/feed_bram.v", "rtl/feed/msg_parser.v",
             "rtl/orderbook/order_book.v", "rtl/orderbook/book_side.v"]},
    {"name": "div_unit",
     "about": "divider: spec corner cases, exactly 33 cycles start->done every time, result held until ack, 30000 random",
     "tb": "tb/core/tb_div_unit.v", "src": ["rtl/core/Div_Unit.v", "rtl/core/Div_R4.v"], "inc": CORE_INC},
    {"name": "div_r4",
     "about": "Phase 3 radix-4 divider (core M): same checks as div_unit, exactly 17 cycles start->done, 100000 random",
     "tb": "tb/core/tb_div_unit.v", "src": ["rtl/core/Div_Unit.v", "rtl/core/Div_R4.v"], "inc": CORE_INC,
     "params": {"DIV_KIND": 1}},
    {"name": "core_directed",
     "about": "core vs ISS: 14 hand-written programs (forwarding, flush, branch to next, x0, MMIO, CSR, divide, cycle counter...)",
     "pre": [CORE_VECTORS],
     "tb": "tb/core/tb_core.v", "src": CORE_SRC, "inc": CORE_INC, "plusargs": ["SUITE=directed"]},
    {"name": "core_random",
     "about": "core vs ISS: 40 random programs (seed 1), regs + D-BRAM + MMIO writes must match",
     "pre": [CORE_VECTORS],
     "tb": "tb/core/tb_core.v", "src": CORE_SRC, "inc": CORE_INC, "plusargs": ["SUITE=random"]},
    {"name": "core_smoke",
     "about": "core vs ISS: the compiled C smoke program (incl. every DIV/REM corner case), exact cycle count",
     "pre": [CORE_VECTORS],
     "tb": "tb/core/tb_core.v", "src": CORE_SRC, "inc": CORE_INC, "plusargs": ["SUITE=smoke"]},
    {"name": "core_bench",
     "about": "core vs ISS: the 5 C benchmarks (add, sub, sort, fib, xor) + C library, exact cycle count",
     "pre": [CORE_VECTORS],
     "tb": "tb/core/tb_core.v", "src": CORE_SRC, "inc": CORE_INC, "plusargs": ["SUITE=bench"]},
    {"name": "py_bench_ref",
     "about": "benchmark answers: Python reference (hand-worked cases), generated C data current, program output matches",
     "pre": [CORE_VECTORS],
     "cmd": [PY, "model/tests/test_bench_ref.py"]},
    {"name": "soc",
     "about": "full system vs ISS: UART pin output, RX echo, counter, benchmarks, market_probe (all D-BRAM), book_demo, lanes_check; tri_hello, lane_demo, lane_demo2 and p4_demo on all three cores; p4_speed and p4_speed2 (the same program on two feeds) on core L",
     "pre": [CORE_VECTORS],
     "tb": "tb/top/tb_soc.v",
     "src": CORE_SRC + SOC_SRC,
     "inc": CORE_INC},
    {"name": "top_board",
     "about": "board top level through its pins: clock /2, reset button + lock, UART pins, LEDs; board_check, benchmarks, book_demo, tri_hello, lane_demo, lane_demo2, p4_demo, each run twice; LED4 = fail",
     "pre": [CORE_VECTORS],
     "tb": "tb/top/tb_top_board.v",
     "src": CORE_SRC + ["rtl/top/top_board.v"] + SOC_SRC,
     "inc": CORE_INC},
    {"name": "py_board_check",
     "about": "scripts/board_check.py against a pretend board: passes the right output, catches 1 wrong byte",
     "pre": [CORE_VECTORS],
     "cmd": [PY, "scripts/board_check.py", "--selftest"]},
    {"name": "py_multi_iss",
     "about": "three-core model: one shared access per cycle, longest waiting first then H > L > M, a wait costs one cycle, store + divide",
     "cmd": [PY, "model/tests/test_multi_iss.py"]},
    {"name": "arbiter3",
     "about": "3-way arbiter vs a model every cycle: one grant, longest waiting first, H > L > M, never more than 2 cycles waiting, 60000 random",
     "tb": "tb/mem/tb_arbiter3.v", "src": ["rtl/mem/arbiter3.v"]},
    {"name": "tri_core",
     "about": "three real cores + shared RAM vs the lockstep model: 13 cases, exact exit cycle and waits per core, regs, D-BRAMs, shared RAM",
     "pre": [TRI_VECTORS],
     "tb": "tb/top/tb_tri_core.v", "src": CORE_SRC + ["rtl/mem/shared_ram.v", "rtl/mem/arbiter3.v"],
     "inc": CORE_INC},
    {"name": "core_custom_l",
     "about": "Phase 3 core L (HAS_EMA=1) vs ISS: 5 directed + 10 random programs with ema.upd / ema.rd, exact cycles",
     "pre": [CORE_VECTORS],
     "tb": "tb/core/tb_core.v", "src": CORE_SRC, "inc": CORE_INC, "plusargs": ["SUITE=custom_l"],
     "params": {"HAS_EMA": 1}},
    {"name": "core_custom_m",
     "about": "Phase 3 core M (HAS_MAC=1, radix-4 divider) vs ISS: 4 directed + 10 random programs with mac.*, exact cycles",
     "pre": [CORE_VECTORS],
     "tb": "tb/core/tb_core.v", "src": CORE_SRC, "inc": CORE_INC, "plusargs": ["SUITE=custom_m"],
     "params": {"HAS_MAC": 1, "DIV_KIND": 1}},
    {"name": "core_r4",
     "about": "Phase 3 core M (radix-4 divider) vs ISS: the divide programs (directed div, cycle_read, smoke, 10 random), 17 cycles per divide",
     "pre": [CORE_VECTORS],
     "tb": "tb/core/tb_core.v", "src": CORE_SRC, "inc": CORE_INC, "plusargs": ["SUITE=r4"],
     "params": {"HAS_MAC": 1, "DIV_KIND": 1}},
    {"name": "core_custom_freeze",
     "about": "Phase 3 cores L and M: the custom_l and custom_m programs again with random pipeline freezes (30%)",
     "pre": [CORE_VECTORS],
     "tb": "tb/core/tb_core.v", "src": CORE_SRC, "inc": CORE_INC,
     "plusargs": ["SUITE=custom_lm", "FREEZE=30", "SEED=11"],
     "params": {"HAS_EMA": 1, "HAS_MAC": 1, "DIV_KIND": 1}},
    {"name": "core_freeze",
     "about": "core vs ISS: all 53 programs again with random pipeline freezes (30%, 1-4 cycles); results must not change",
     "pre": [CORE_VECTORS],
     "tb": "tb/core/tb_core.v", "src": CORE_SRC, "inc": CORE_INC,
     "plusargs": ["SUITE=all", "FREEZE=30", "SEED=7"]},
    {"name": "py_irq_model",
     "about": "Step 28: lane H's interrupt latch model: set / clear / enable, a jump on the clear's edge wins, reads",
     "cmd": [PY, "model/tests/test_irq_model.py"]},
    {"name": "core3",
     "about": "Step 28: core H's 3-stage core (rtl/core3) vs ISS: directed, 10 random, smoke, with its own timing model (1 cycle per taken branch, fill 2), exact cycles",
     "pre": [CORE_VECTORS],
     "tb": "tb/core/tb_core.v", "src": CORE_SRC, "inc": CORE_INC, "plusargs": ["SUITE=core3"],
     "params": {"CORE_KIND": 1}},
    {"name": "core3_freeze",
     "about": "Step 28: the 3-stage core's programs again with random pipeline freezes (30%); results must not change",
     "pre": [CORE_VECTORS],
     "tb": "tb/core/tb_core.v", "src": CORE_SRC, "inc": CORE_INC,
     "plusargs": ["SUITE=core3_all", "FREEZE=30", "SEED=13"], "params": {"CORE_KIND": 1}},
    {"name": "core3_irq",
     "about": "Step 28: the interrupt on the 3-stage core: 8 programs with a handler, jumps on chosen edges (branch, wrong path, divide, MMIO stall, MIE = 0, MEIE = 0, MPIE before mret, back to back, CSR); registers, memory, exact cycles = ISS",
     "pre": [CORE_VECTORS],
     "tb": "tb/core/tb_core.v", "src": CORE_SRC, "inc": CORE_INC, "plusargs": ["SUITE=irq"],
     "params": {"CORE_KIND": 1}},
    {"name": "soc_h3",
     "about": "Step 28: full system with core H = the 3-stage core + interrupt (CORE_H_KIND = 1): lane_demo3 (lane H polling vs interrupt) = three-core model byte for byte",
     "pre": [CORE_VECTORS],
     "tb": "tb/top/tb_soc.v", "src": CORE_SRC + SOC_SRC, "inc": CORE_INC,
     "plusargs": ["SOCLIST=soc_h3"], "params": {"CORE_H_KIND": 1}},
]


def find_vivado_bin():
    """folder with xvlog/xelab/xsim, or None"""
    if os.environ.get("VIVADO_BIN"):
        return os.environ["VIVADO_BIN"]
    exe = shutil.which("xvlog")
    if exe:
        return str(Path(exe).parent)
    patterns = ["C:/Xilinx/Vivado/*/bin", "D:/Xilinx/Vivado/*/bin", "C:/AMDDesignTools/*/Vivado/bin",
                "C:/Xilinx/*/Vivado/bin", "D:/Xilinx/*/Vivado/bin",          # 2024+ layout
                "C:/Vivado/*/Vivado/bin", "D:/Vivado/*/Vivado/bin",
                "/tools/Xilinx/Vivado/*/bin", "/opt/Xilinx/Vivado/*/bin", str(Path.home() / "Xilinx/Vivado/*/bin")]
    found = sorted(d for pat in patterns for d in glob.glob(pat))
    return found[-1] if found else None                     # newest version


def tool(bin_dir, name):
    """full path to a Vivado tool (xvlog.bat on Windows)"""
    for cand in (name + ".bat", name):
        p = Path(bin_dir) / cand
        if p.exists():
            return str(p)
    return name


def clean_env_for_vivado(bin_dir):
    """Environment for Vivado tools with a minimal PATH.
    Other programs on PATH (old 32-bit MinGW, msys, cygwin, Anaconda) ship DLLs with the
    same names Vivado uses; Windows then loads the wrong one and Vivado crashes
    (0xc000007b or EXCEPTION_ACCESS_VIOLATION). So Vivado only sees its own folder
    and Windows' system folders."""
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    if os.name == "nt":
        sysroot = os.environ.get("SystemRoot", r"C:\Windows")
        parts = [bin_dir, os.path.join(sysroot, "System32"), sysroot, os.path.join(sysroot, "System32", "Wbem")]
    else:
        parts = [bin_dir, "/usr/bin", "/bin"]
    env["PATH"] = os.pathsep.join(parts)
    return env


def run(cmd, timeout=600, cwd=ROOT, env=None):
    env = env or dict(os.environ, PYTHONDONTWRITEBYTECODE="1")   # never run stale cached Python
    # cmd.exe treats unquoted '=' as a separator in batch-file arguments.
    # Keep parameter overrides and plusargs intact through Vivado's .bat launchers.
    if os.name == "nt" and str(cmd[0]).lower().endswith((".bat", ".cmd")):
        quoted = []
        for arg in cmd:
            arg = str(arg)
            item = subprocess.list2cmdline([arg])
            if "=" in arg and not item.startswith('"'):
                item = '"' + item + '"'
            quoted.append(item)
        cmd = " ".join(quoted)
    t0 = time.time()
    try:
        p = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env)
        return p.returncode, p.stdout + p.stderr, time.time() - t0
    except subprocess.TimeoutExpired as e:
        out = (e.stdout or b"").decode(errors="replace") if isinstance(e.stdout, bytes) else (e.stdout or "")
        return 124, out + f"\nTIMEOUT after {timeout}s", time.time() - t0
    except FileNotFoundError as e:
        return 127, f"command not found: {e}", time.time() - t0


def run_test(t):
    log = []
    for pre in t.get("pre", []):
        code, out, _ = run(pre)
        log.append(f"$ {' '.join(map(str, pre))}\n{out}")
        if code != 0:
            return "FAIL", "\n".join(log), 0.0
    if "cmd" in t:
        code, out, dt = run(t["cmd"])
        log.append(out)
    elif SIM == "xsim":
        # Vivado simulator, no project needed: xvlog (compile) -> xelab (elaborate) -> xsim (run)
        work = ROOT / "build/xsim" / t["name"]
        work.mkdir(parents=True, exist_ok=True)
        top = Path(t["tb"]).stem
        files = [str(ROOT / f) for f in [t["tb"]] + t["src"]]
        incs = [x for d in ["rtl/include"] + t.get("inc", []) for x in ("-i", str(ROOT / d))]
        plus = [x for pa in t.get("plusargs", []) for x in ("-testplusarg", pa)]
        steps = [
            [tool(VIVADO, "xvlog")] + incs + files,
            # -mt off: xelab's multi-threaded compile crashes on some Windows setups
            [tool(VIVADO, "xelab"), "-mt", "off", "-debug", "off", top, "-s", top + "_sim"]
            + [x for k, v in t.get("params", {}).items() for x in ("-generic_top", f"{k}={v}")],
            # VECDIR is relative so paths with spaces don't matter: build/xsim/<name> -> SI
            [tool(VIVADO, "xsim"), top + "_sim", "-R", "-testplusarg", "VECDIR=../../../tb/vectors"] + plus,
        ]
        code, dt = 0, 0.0
        for i, st in enumerate(steps):
            code, out, dt = run(st, cwd=work, env=clean_env_for_vivado(VIVADO))
            log.append(f"$ {' '.join(st)}\n{out}\n[exit code {code}]")
            # Vivado's .bat wrappers on Windows don't always return a clean exit code,
            # so a step fails only if it printed an ERROR (or the tool couldn't start).
            # The test itself still has to print TEST PASSED to count as a pass.
            started_ok = code not in (124, 127)
            if not started_ok or "ERROR:" in out:
                return "FAIL", "\n".join(log), 0.0
        code = 0
    else:
        if not shutil.which("iverilog"):
            return "SKIP", "no Verilog simulator: install Vivado or Icarus Verilog", 0.0
        SIM_DIR.mkdir(parents=True, exist_ok=True)
        vvp = SIM_DIR / f"{t['name']}.vvp"
        incs = [x for d in ["rtl/include"] + t.get("inc", []) for x in ("-I", d)]
        top = Path(t["tb"]).stem
        params = [f"-P{top}.{k}={v}" for k, v in t.get("params", {}).items()]   # Phase 3 core options
        comp = ["iverilog", "-g2001", "-Wall"] + incs + params + ["-o", str(vvp), t["tb"]] + t["src"]
        code, out, _ = run(comp)
        log.append(f"$ {' '.join(comp)}\n{out}")
        if code != 0:
            return "FAIL", "\n".join(log), 0.0
        code, out, dt = run(["vvp", "-n", str(vvp), "+VECDIR=tb/vectors"] + ["+" + pa for pa in t.get("plusargs", [])])
        log.append(out)
    text = "\n".join(log)
    failed = "TEST FAILED" in text or code != 0
    if not failed and re.search(r"(?m)^0 passed, 0 failed, [1-9][0-9]* skipped", text):
        status = "SKIP"                 # a Python test file whose cases were all skipped
    elif not failed and "TEST PASSED" in text:
        status = "PASS"
    else:
        status = "FAIL"
    return status, text, dt


def write_vivado_tcl(check=False):
    """Make scripts/create_vivado_project.tcl with one simulation set per testbench.
    check=True: only compare with the file on disk (used by the 'vivado_tcl' test)."""
    rtl = sorted({f for t in TESTS for f in t.get("src", [])})
    lines = [
        "# GENERATED by: python scripts/run_tests.py --vivado-tcl   (do not edit by hand)",
        "# Creates a Vivado project with one simulation set per testbench.",
        "# Use: in Vivado's Tcl console:  source <path to SI>/scripts/create_vivado_project.tcl",
        "#      or from a terminal:       vivado -mode batch -source scripts/create_vivado_project.tcl",
        "# Then in Flow Navigator: right-click a sim_<name> set -> Make Active -> Run Simulation.",
        "# Each set runs until the testbench calls $finish; read TEST PASSED / TEST FAILED in the Tcl console.",
        "",
        "set root [file normalize [file join [file dirname [info script]] ..]]",
        "set proj_dir [file join $root vivado hft_sim]",
        "create_project hft_sim $proj_dir -part xc7a100tcsg324-1 -force",
        "set inc [list [file join $root rtl include] [file join $root rtl core] [file join $root rtl core3]]",
        "set_property include_dirs $inc [get_filesets sources_1]",
    ]
    if rtl:
        lines.append("add_files -fileset sources_1 [list " + " ".join(f"[file join $root {f}]" for f in rtl) + "]")
    lines += ["",
              "# run dir is vivado/hft_sim/hft_sim.sim/<set>/behav/xsim, six folders below SI",
              "set vecdir ../../../../../../tb/vectors", ""]
    for t in TESTS:
        if "tb" not in t:
            continue
        name, top = "sim_" + t["name"], Path(t["tb"]).stem
        lines += [
            f"# {t['name']}: {t['about']}",
            f"create_fileset -simset {name}",
            f"add_files -fileset {name} [file join $root {t['tb']}]",
            f"set_property include_dirs $inc [get_filesets {name}]",
            f"set_property top {top} [get_filesets {name}]",
            f"set_property top_lib xil_defaultlib [get_filesets {name}]",
            f"set_property -name {{xsim.simulate.runtime}} -value {{all}} -objects [get_filesets {name}]",
            f"set_property -name {{xsim.simulate.xsim.more_options}} -value \"-testplusarg VECDIR=$vecdir"
            + "".join(f" -testplusarg {pa}" for pa in t.get("plusargs", [])) + "\" "
            f"-objects [get_filesets {name}]",
        ]
        if t.get("params"):
            lines.append(f"set_property generic {{{' '.join(f'{k}={v}' for k, v in t['params'].items())}}} "
                         f"-objects [get_filesets {name}]")
        lines += [
            "",
        ]
    first = next(("sim_" + t["name"] for t in TESTS if "tb" in t), None)
    if first:
        lines.append(f"current_fileset -simset [get_filesets {first}]")
    lines.append('puts "Project created in $proj_dir. Pick a sim_* set and Run Simulation."')
    out = ROOT / "scripts/create_vivado_project.tcl"
    text = "\n".join(lines) + "\n"
    if check:
        if out.exists() and out.read_text() == text:
            print("create_vivado_project.tcl matches the test list")
            print("TEST PASSED")
            return 0
        print("create_vivado_project.tcl is out of date: run python scripts/run_tests.py --vivado-tcl")
        print("TEST FAILED")
        return 1
    out.write_text(text)
    print(f"wrote {out.relative_to(ROOT)}")
    return 0


SIM = None
VIVADO = None


def main():
    global SIM, VIVADO
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("filter", nargs="*", help="run only tests whose name contains one of these words")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("-v", "--verbose", action="store_true")
    ap.add_argument("--sim", choices=["xsim", "iverilog"], help="Verilog simulator (default: Vivado if found)")
    ap.add_argument("--vivado-tcl", action="store_true", help="write scripts/create_vivado_project.tcl and stop")
    ap.add_argument("--check-vivado-tcl", action="store_true", help=argparse.SUPPRESS)
    a = ap.parse_args()

    if a.vivado_tcl or a.check_vivado_tcl:
        sys.exit(write_vivado_tcl(check=a.check_vivado_tcl))
    VIVADO = find_vivado_bin()
    SIM = a.sim or ("xsim" if VIVADO else "iverilog")
    if SIM == "xsim" and not VIVADO:
        sys.exit("--sim xsim: Vivado not found; set VIVADO_BIN to its bin folder")
    print(f"Verilog simulator: {SIM}" + (f" ({VIVADO})" if SIM == "xsim" else ""))

    tests = [t for t in TESTS if not a.filter or any(f in t["name"] for f in a.filter)]
    if a.list:
        for t in TESTS:
            print(f"  {t['name']:<14} {t['about']}")
        return
    if not tests:
        sys.exit(f"no test matches {a.filter}; use --list")

    LOG_DIR.mkdir(parents=True, exist_ok=True)
    results = []
    for t in tests:
        print(f"  {t['name']:<14} ... ", end="", flush=True)
        status, text, dt = run_test(t)
        (LOG_DIR / f"{t['name']}.log").write_text(text)
        print(f"{status}  ({dt:.1f}s)")
        if a.verbose or status == "FAIL":
            print("    " + "\n    ".join(text.strip().splitlines()[-25:]))
        results.append((t["name"], status, t["about"]))

    n_fail = sum(s == "FAIL" for _, s, _ in results)
    n_skip = sum(s == "SKIP" for _, s, _ in results)
    summary = [f"{n}: {s}  - {about}" for n, s, about in results]
    summary.append(f"\n{len(results) - n_fail - n_skip} passed, {n_fail} failed, {n_skip} skipped")
    (ROOT / "results/test_summary.txt").write_text("\n".join(summary) + "\n")
    print(summary[-1].strip())
    print("logs: results/logs/   summary: results/test_summary.txt")
    sys.exit(1 if n_fail else 0)


if __name__ == "__main__":
    main()
