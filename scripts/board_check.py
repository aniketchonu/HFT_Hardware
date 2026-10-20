#!/usr/bin/env python3
"""
board_check.py - check the real board against the Python model (Step 6b, 7; three
cores since Step 15).

    python scripts/board_check.py --list               # which serial ports are there
    python scripts/board_check.py --port COM5          # run the check (board_check program)
    python scripts/board_check.py --port COM5 --prog benchmarks --runs 2
    python scripts/board_check.py --port COM5 --prog tri_hello       # all three cores
    python scripts/board_check.py --port COM5 --prog lane_demo --runs 2   # three lanes trading
    python scripts/board_check.py --port COM5 --prog lane_demo2 --runs 2  # software vs lane hardware
    python scripts/board_check.py --dry-run            # just print what the board should say
    python scripts/board_check.py --selftest           # test this script with a pretend board

What it does:
  1. opens the board's serial port (115200 baud, 8N1)
  2. asks you to press the red CPU RESET button, so the program starts from the top
  3. reads what the board prints and compares it, byte for byte, with what the
     Python model printed for the same program (tb/vectors/core/<prog>/exp_mmio.txt,
     and m/ and h/ for cores M and H). The three cores share one UART: every piece
     of text comes as "L: ..." / "M: ..." / "H: ..." (rtl/periph/uart_merger.v), and
     this script puts each core's text back together and checks each one. For
     board_check that includes the measured cycle counts, so this also checks that
     the board takes exactly the number of cycles the model says.
  4. if the program receives bytes (rx_bytes.hex), sends them once the board is
     ready (after rx_wait.txt bytes of core L's text) and checks the echo too
  5. with --runs N, asks for the button N times and checks every run. Each run
     must print exactly the same bytes: pressing reset restarts the program
     without reloading the memories, so this shows a program doesn't depend on
     what the last run left behind (crt0.S puts .data back, Step 7)
Prints BOARD CHECK PASSED or BOARD CHECK FAILED (with the lines that differ).

Needs pyserial:  pip install pyserial
The port: Windows Device Manager -> Ports (COM & LPT) -> "USB Serial Port (COMx)".
The board shows up as two USB devices; the UART is usually the higher COM number.
Close any other terminal (PuTTY, Tera Term, Vivado's) that has the port open.
"""
import argparse
import difflib
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
VEC = ROOT / "tb/vectors/core"
UART_TX_ADDR = 0xF0000000
BAUD = 115200


# ---------------------------------------------------------------------------
# the UART format of the output merger (rtl/periph/uart_merger.v)
# ---------------------------------------------------------------------------
LANES = "LMH"


class Demux:
    """puts each core's text back together from the pieces on the pin:
    "X: " or "X+ " (X = L, M, H), text, then the line's own '\n' or the merger's "\r\n"
    (dropped). bad counts bytes that don't fit the format."""
    def __init__(self):
        self.text = [bytearray(), bytearray(), bytearray()]
        self.state, self.lane, self.cr, self.bad = 0, 0, False, 0

    def feed(self, data):
        for b in data:
            if self.state == 0:
                if chr(b) in LANES:
                    self.lane = LANES.index(chr(b))
                else:
                    self.bad += 1
                self.state = 1
            elif self.state == 1:
                self.bad += b not in b":+"
                self.state = 2
            elif self.state == 2:
                self.bad += b != 0x20
                self.state, self.cr = 3, False
            else:
                t = self.text[self.lane]
                if b == 0x0D:
                    if self.cr:
                        t.append(0x0D)
                    self.cr = True
                elif b == 0x0A:
                    if not self.cr:
                        t.append(0x0A)
                    self.state, self.cr = 0, False
                else:
                    if self.cr:
                        t.append(0x0D)
                    self.cr = False
                    t.append(b)
        return self


def encode(texts, piece=64):
    """what the merger would send for these texts (one core after the other piece by
    piece, in turn). Used by the self-test's pretend board."""
    pieces = [[], [], []]
    for k, t in enumerate(texts):
        cont, i = False, 0
        while i < len(t):
            j = t.find(b"\n", i)
            end = len(t) if j < 0 else j + 1
            chunk = t[i:min(end, i + piece)]
            whole = chunk.endswith(b"\n")
            pieces[k].append(LANES[k].encode() + (b"+ " if cont else b": ") + chunk + (b"" if whole else b"\r\n"))
            cont = not whole
            i += len(chunk)
    out = bytearray()
    while any(pieces):
        for k in range(3):
            if pieces[k]:
                out += pieces[k].pop(0)
    return bytes(out)


# ---------------------------------------------------------------------------
# what the board should do, from the model's files
# ---------------------------------------------------------------------------
def core_text(d):
    out = bytearray()
    for line in (d / "exp_mmio.txt").read_text().splitlines():
        parts = line.split()
        if len(parts) == 3 and int(parts[0], 16) == UART_TX_ADDR:
            out.append(int(parts[2], 16) & 0xFF)
    return bytes(out)


def expected(prog):
    """([text of core L, M, H] (None for a core the program doesn't use), rx bytes, rx_wait)"""
    d = VEC / prog
    if not (d / "exp_mmio.txt").exists():
        sys.exit(f"{d / 'exp_mmio.txt'} not found. Run: python model/gen_core_vectors.py")
    texts = [core_text(d)]
    for sub in ("m", "h"):
        texts.append(core_text(d / sub) if (d / sub / "exp_mmio.txt").exists() else None)
    rx = bytearray()
    if (d / "rx_bytes.hex").exists():
        for line in (d / "rx_bytes.hex").read_text().splitlines():
            line = line.strip()
            if not line or line.startswith("@"):
                continue
            v = int(line, 16)
            if v == 0x100:                          # end marker
                break
            rx.append(v)
    wait = 0
    if (d / "rx_wait.txt").exists():
        wait = int((d / "rx_wait.txt").read_text().split()[0])
    return texts, bytes(rx), wait


def lens(texts):
    return [len(t) if t is not None else 0 for t in texts]


# ---------------------------------------------------------------------------
# talking to the board
# ---------------------------------------------------------------------------
def read_while(port, dm, more, timeout):
    """feed the demux from the port while more() and time is left"""
    end = time.time() + timeout
    while more() and time.time() < end:
        chunk = port.read(256)
        if chunk:
            dm.feed(chunk)
            end = max(end, time.time() + min(2.0, timeout))   # still talking: a bit more time


def run_check(port, prog, texts, rx, wait, press_prompt=True, timeout=30.0, quiet_s=5.0, label=""):
    """returns (ok, [what each core said], format errors)"""
    port.reset_input_buffer()
    if press_prompt:
        print(f"Press the red CPU RESET button on the board now{label} ...", flush=True)
    # skip anything before the first piece of this run: a tag "X: "
    window = b""
    end = time.time() + timeout
    while time.time() < end:
        b = port.read(1)
        if not b:
            continue
        window = (window + b)[-3:]
        if len(window) == 3 and chr(window[0]) in LANES and window[1:] == b": ":
            break
    else:
        return False, [b"", b"", b""], 0
    dm = Demux().feed(window)
    want = lens(texts)
    if rx:
        read_while(port, dm, lambda: len(dm.text[0]) < wait, quiet_s)
        if bytes(dm.text[0][:wait]) == texts[0][:wait]:
            port.write(rx)
    read_while(port, dm, lambda: any(len(dm.text[k]) < want[k] for k in range(3)), quiet_s)
    time.sleep(0.2)
    dm.feed(port.read(4096))                        # anything extra is a mismatch too
    got = [bytes(t) for t in dm.text]
    ok = dm.bad == 0 and all(got[k] == (texts[k] or b"") for k in range(3))
    return ok, got, dm.bad


def show(text):
    return text.decode("ascii", errors="replace").replace("\r", "\\r")


def run_all(port_for_run, prog, texts, rx, wait, runs=1, press_prompt=True, timeout=30.0, quiet_s=5.0):
    """run the check `runs` times (reset button before each). port_for_run(k) gives the
    port for run k (the same real port every time; a fresh pretend board in the self-test).
    Returns (all runs ok, [(ok, texts, bad) of each run])."""
    results = []
    for k in range(runs):
        label = f" (run {k + 1} of {runs})" if runs > 1 else ""
        r = run_check(port_for_run(k), prog, texts, rx, wait, press_prompt, timeout, quiet_s, label)
        results.append(r)
        if not r[0]:
            break
    return len(results) == runs and all(r[0] for r in results), results


def report(prog, texts, result, runs=1):
    ok, got, bad = result
    n = sum(len(g) for g in got)
    if ok:
        for k in range(3):
            if texts[k] is not None:
                for line in show(got[k]).splitlines():
                    print(f"{LANES[k]}: {line}")
        times = f", {runs} runs, identical" if runs > 1 else ""
        cores = "".join(LANES[k] for k in range(3) if texts[k] is not None)
        print(f"BOARD CHECK PASSED: {n} bytes of text from the board (cores {cores}), "
              f"all exactly as the model says ({prog}{times})")
        return True
    if n == 0:
        print("Nothing came from the board. Check: right COM port, board programmed (with this program!),")
        print("button pressed, no other program holding the port.")
    else:
        if bad:
            print(f"{bad} bytes on the pin didn't fit the \"L: text\" format")
        for k in range(3):
            exp = texts[k] or b""
            if got[k] == exp:
                continue
            print(f"Core {LANES[k]} said something different from the model:")
            for line in difflib.unified_diff(show(exp).splitlines(), show(got[k]).splitlines(),
                                             "model", "board", lineterm="", n=1):
                print("  " + line)
            print(f"({len(got[k])} bytes from core {LANES[k]}, {len(exp)} expected)")
    print("BOARD CHECK FAILED")
    return False


# ---------------------------------------------------------------------------
# a pretend board, so this script can be tested without hardware
# ---------------------------------------------------------------------------
class FakeBoard:
    """replays the expected output in the merger's format: core L's text up to rx_wait
    right away, the rest only after the RX bytes have been written. corrupt=(core, i)
    flips byte i of that core's text."""
    def __init__(self, texts, rx, wait, corrupt=None, junk=b""):
        t = [bytearray(x or b"") for x in texts]
        if corrupt is not None:
            t[corrupt[0]][corrupt[1]] ^= 0x20
        t = [bytes(x) for x in t]
        if rx:
            self.first = junk + encode([t[0][:wait], b"", b""])
            self.rest = encode([t[0][wait:], t[1], t[2]])
        else:
            self.first, self.rest = junk + encode(t), b""
        self.rx, self.sent, self.queue = rx, bytearray(), bytearray(self.first)

    def reset_input_buffer(self):
        pass

    def read(self, n):
        chunk = bytes(self.queue[:n])
        del self.queue[:n]
        return chunk

    def write(self, data):
        self.sent.extend(data)
        if bytes(self.sent) == self.rx:
            self.queue.extend(self.rest)


def selftest():
    errors = 0
    # the format: pieces put back together give the text back, long lines split with "+"
    sample = [b"hello\n" + b"x" * 150 + b"\nend without newline", b"", b"\n\nM two empty lines\n"]
    dm = Demux().feed(encode(sample))
    good = [bytes(x) for x in dm.text] == sample and dm.bad == 0
    print(f"{'ok  ' if good else 'FAIL'} format: encode -> put back together gives the same text")
    errors += not good

    texts, rx, wait = expected("board_check")
    cases = [("exact output", None, b"", True),
             ("junk before the reset", None, b"zz\x00", True),
             ("one byte wrong in the timings", (0, wait - 40), b"", False),
             ("one byte wrong in the echo", (0, len(texts[0]) - 8), b"", False)]
    for name, corrupt, junk, want in cases:
        board = FakeBoard(texts, rx, wait, corrupt, junk)
        ok, _, _ = run_check(board, "board_check", texts, rx, wait, press_prompt=False, timeout=0.5, quiet_s=0.3)
        sent_ok = bytes(board.sent) == rx or not want
        good = ok == want and sent_ok
        print(f"{'ok  ' if good else 'FAIL'} board_check, {name}: check said {'pass' if ok else 'fail'}")
        errors += not good

    # benchmarks, two runs (Step 7): the second run must print exactly the same
    texts, rx, wait = expected("benchmarks")
    digit = texts[0].index(b" cycles") - 1             # last digit of the first cycle count
    cases = [("2 runs, both right", [None, None], True),
             ("2 runs, a cycle count wrong in run 1", [(0, digit), None], False),
             ("2 runs, a cycle count wrong in run 2 only", [None, (0, digit)], False),
             ("2 runs, last byte wrong in run 2 only", [None, (0, len(texts[0]) - 1)], False)]
    for name, corrupt, want in cases:
        boards = [FakeBoard(texts, rx, wait, c) for c in corrupt]
        ok, _ = run_all(lambda k: boards[k], "benchmarks", texts, rx, wait, runs=2, press_prompt=False,
                        timeout=0.5, quiet_s=0.3)
        good = ok == want
        print(f"{'ok  ' if good else 'FAIL'} benchmarks, {name}: check said {'pass' if ok else 'fail'}")
        errors += not good

    # three cores (Step 15): every core's text is checked
    if (VEC / "tri_hello" / "h" / "exp_mmio.txt").exists():
        texts, rx, wait = expected("tri_hello")
        cases = [("all three right", None, True),
                 ("one byte wrong in core M's text", (1, 5), False),
                 ("one byte wrong in core H's text", (2, len(texts[2]) - 2), False)]
        for name, corrupt, want in cases:
            board = FakeBoard(texts, rx, wait, corrupt)
            ok, _, _ = run_check(board, "tri_hello", texts, rx, wait, press_prompt=False, timeout=0.5, quiet_s=0.3)
            good = ok == want
            print(f"{'ok  ' if good else 'FAIL'} tri_hello, {name}: check said {'pass' if ok else 'fail'}")
            errors += not good
        # a core missing entirely
        board = FakeBoard([texts[0], texts[1], b""], rx, wait)
        ok, _, _ = run_check(board, "tri_hello", texts, rx, wait, press_prompt=False, timeout=0.5, quiet_s=0.3)
        print(f"{'ok  ' if not ok else 'FAIL'} tri_hello, core H silent: check said {'pass' if ok else 'fail'}")
        errors += ok
    # the three-lane demo (Step 16), two runs: a latency digit wrong in one core's text
    if (VEC / "lane_demo" / "h" / "exp_mmio.txt").exists():
        texts, rx, wait = expected("lane_demo")
        dig = texts[1].index(b" cycles") - 1           # core M: last digit of its latency total
        cases = [("2 runs, both right", [None, None], True),
                 ("2 runs, core M's latency wrong in run 2", [None, (1, dig)], False),
                 ("2 runs, core L's summary wrong in run 1", [(0, len(texts[0]) - 3), None], False)]
        for name, corrupt, want in cases:
            boards = [FakeBoard(texts, rx, wait, c) for c in corrupt]
            ok, _ = run_all(lambda k: boards[k], "lane_demo", texts, rx, wait, runs=2, press_prompt=False,
                            timeout=0.5, quiet_s=0.3)
            good = ok == want
            print(f"{'ok  ' if good else 'FAIL'} lane_demo, {name}: check said {'pass' if ok else 'fail'}")
            errors += not good
    # software vs lane hardware (Step 23), two runs: core L's summary table wrong in run 2
    if (VEC / "lane_demo2" / "h" / "exp_mmio.txt").exists():
        texts, rx, wait = expected("lane_demo2")
        tab = texts[0].index(b"hardware") + 20                # inside lane L's hardware row of the table
        cases = [("2 runs, both right", [None, None], True),
                 ("2 runs, core L's table wrong in run 2", [None, (0, tab)], False),
                 ("2 runs, core H's rejects wrong in run 1", [(2, texts[2].index(b"rejected") - 2), None], False)]
        for name, corrupt, want in cases:
            boards = [FakeBoard(texts, rx, wait, c) for c in corrupt]
            ok, _ = run_all(lambda k: boards[k], "lane_demo2", texts, rx, wait, runs=2, press_prompt=False,
                            timeout=0.5, quiet_s=0.3)
            good = ok == want
            print(f"{'ok  ' if good else 'FAIL'} lane_demo2, {name}: check said {'pass' if ok else 'fail'}")
            errors += not good
    print("TEST PASSED" if errors == 0 else "TEST FAILED")
    return 1 if errors else 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", help="serial port, e.g. COM5 (Windows) or /dev/ttyUSB1 (Linux)")
    ap.add_argument("--prog", default="board_check", help="program folder in tb/vectors/core (default board_check)")
    ap.add_argument("--list", action="store_true", help="list serial ports and stop")
    ap.add_argument("--dry-run", action="store_true", help="print what the board should print and stop")
    ap.add_argument("--selftest", action="store_true", help="test this script against a pretend board")
    ap.add_argument("--runs", type=int, default=1, help="press reset this many times, every run must match (default 1)")
    ap.add_argument("--timeout", type=float, default=30.0, help="seconds to wait for the reset button")
    a = ap.parse_args()

    if a.selftest:
        sys.exit(selftest())
    texts, rx, wait = expected(a.prog)
    if a.dry_run:
        for k in range(3):
            if texts[k] is not None:
                for line in show(texts[k]).splitlines():
                    print(f"{LANES[k]}: {line}")
        if rx:
            print(f"(sends {len(rx)} bytes after the first {wait} bytes of core L's text: {show(rx)!r})")
        return
    try:
        import serial                               # pyserial
        import serial.tools.list_ports
    except ImportError:
        sys.exit("pyserial is missing: pip install pyserial")
    if a.list:
        for p in serial.tools.list_ports.comports():
            print(f"{p.device:<14} {p.description}")
        return
    if not a.port:
        sys.exit("give the port with --port (see --list)")
    with serial.Serial(a.port, BAUD, bytesize=8, parity="N", stopbits=1, timeout=0.2) as port:
        ok, results = run_all(lambda k: port, a.prog, texts, rx, wait, runs=max(1, a.runs), timeout=a.timeout)
    for k, r in enumerate(results):
        if not r[0]:                                # the first run that went wrong
            if a.runs > 1:
                print(f"run {k + 1} of {a.runs}:")
            report(a.prog, texts, r)
            sys.exit(1)
    report(a.prog, texts, results[-1], len(results))
    sys.exit(0)


if __name__ == "__main__":
    main()
