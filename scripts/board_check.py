#!/usr/bin/env python3
"""
board_check.py - check the real board against the Python model (Step 6b).

    python scripts/board_check.py --list               # which serial ports are there
    python scripts/board_check.py --port COM5          # run the check (board_check program)
    python scripts/board_check.py --port COM5 --prog smoke
    python scripts/board_check.py --dry-run            # just print what the board should say
    python scripts/board_check.py --selftest           # test this script with a pretend board

What it does:
  1. opens the board's serial port (115200 baud, 8N1)
  2. asks you to press the red CPU RESET button, so the program starts from the top
  3. reads what the board prints and compares it, byte for byte, with what the
     Python model printed for the same program (tb/vectors/core/<prog>/exp_mmio.txt).
     For board_check that includes the measured cycle counts, so this also checks
     that the board takes exactly the number of cycles the model says.
  4. if the program receives bytes (rx_bytes.hex), sends them once the board is
     ready (after rx_wait.txt bytes of output) and checks the echo too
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
# what the board should do, from the model's files
# ---------------------------------------------------------------------------
def expected(prog):
    d = VEC / prog
    if not (d / "exp_mmio.txt").exists():
        sys.exit(f"{d / 'exp_mmio.txt'} not found. Run: python model/gen_core_vectors.py")
    out = bytearray()
    for line in (d / "exp_mmio.txt").read_text().splitlines():
        parts = line.split()
        if len(parts) == 3 and int(parts[0], 16) == UART_TX_ADDR:
            out.append(int(parts[2], 16) & 0xFF)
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
    return bytes(out), bytes(rx), wait


# ---------------------------------------------------------------------------
# talking to the board
# ---------------------------------------------------------------------------
def read_until(port, buf, want_len, timeout):
    """add bytes from the port to buf until it has want_len bytes or time runs out"""
    end = time.time() + timeout
    while len(buf) < want_len and time.time() < end:
        chunk = port.read(max(1, min(256, want_len - len(buf))))
        if chunk:
            buf.extend(chunk)
            end = max(end, time.time() + min(2.0, timeout))   # still talking: a bit more time
    return buf


def run_check(port, prog, exp, rx, wait, press_prompt=True, timeout=30.0, quiet_s=5.0):
    """returns (ok, what the board said)"""
    port.reset_input_buffer()
    if press_prompt:
        print("Press the red CPU RESET button on the board now ...", flush=True)
    got = bytearray()
    # skip anything before the program's first byte (e.g. the end of an earlier run)
    first = exp[:1]
    end = time.time() + timeout
    while time.time() < end:
        b = port.read(1)
        if b and b == first:
            got.extend(b)
            break
    if not got:
        return False, b""
    read_until(port, got, wait if rx else len(exp), quiet_s)
    if rx:
        if bytes(got[:wait]) == exp[:wait]:
            port.write(rx)
        read_until(port, got, len(exp), quiet_s)
    time.sleep(0.2)
    got.extend(port.read(4096))                     # anything extra is a mismatch too
    return bytes(got) == exp, bytes(got)


def show(text):
    return text.decode("ascii", errors="replace").replace("\r", "\\r")


def report(prog, exp, got):
    if got == exp:
        print(show(got), end="" if got.endswith(b"\n") else "\n")
        print(f"BOARD CHECK PASSED: {len(got)} bytes from the board, all exactly as the model says ({prog})")
        return True
    if not got:
        print("Nothing came from the board. Check: right COM port, board programmed, button pressed,")
        print("no other program holding the port.")
    else:
        print("The board said something different from the model:")
        for line in difflib.unified_diff(show(exp).splitlines(), show(got).splitlines(),
                                         "model", "board", lineterm="", n=1):
            print("  " + line)
        print(f"({len(got)} bytes from the board, {len(exp)} expected)")
    print("BOARD CHECK FAILED")
    return False


# ---------------------------------------------------------------------------
# a pretend board, so this script can be tested without hardware
# ---------------------------------------------------------------------------
class FakeBoard:
    """replays the expected output: the part before the RX bytes right away, the rest
    only after the RX bytes have been written. corrupt=i flips byte i."""
    def __init__(self, exp, rx, wait, corrupt=None, junk=b""):
        out = bytearray(exp)
        if corrupt is not None:
            out[corrupt] ^= 0x20
        self.first = junk + bytes(out[:wait] if rx else out)
        self.rest = bytes(out[wait:]) if rx else b""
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
    exp, rx, wait = expected("board_check")
    errors = 0
    cases = [("exact output", None, b"", True),
             ("junk before the reset", None, b"zz\x00", True),
             ("one byte wrong in the timings", wait - 40, b"", False),
             ("one byte wrong in the echo", len(exp) - 8, b"", False)]
    for name, corrupt, junk, want in cases:
        board = FakeBoard(exp, rx, wait, corrupt, junk)
        ok, got = run_check(board, "board_check", exp, rx, wait, press_prompt=False,
                            timeout=0.5, quiet_s=0.3)
        sent_ok = bytes(board.sent) == rx or not want
        good = ok == want and sent_ok
        print(f"{'ok  ' if good else 'FAIL'} {name}: check said {'pass' if ok else 'fail'}")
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
    ap.add_argument("--timeout", type=float, default=30.0, help="seconds to wait for the reset button")
    a = ap.parse_args()

    if a.selftest:
        sys.exit(selftest())
    exp, rx, wait = expected(a.prog)
    if a.dry_run:
        print(show(exp))
        if rx:
            print(f"(sends {len(rx)} bytes after the first {wait} bytes of output: {show(rx)!r})")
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
        ok, got = run_check(port, a.prog, exp, rx, wait, timeout=a.timeout)
    sys.exit(0 if report(a.prog, exp, got) else 1)


if __name__ == "__main__":
    main()
