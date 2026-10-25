#!/usr/bin/env python3
"""
p4_demo_ref.py - inputs, right answers and cycle predictions for sw/programs/p4_demo
(Phase 4 mini demo, docs/PHASE4_MINI_DEMO_SPEC.md).

  p4_data.h  kernel inputs: lane L / M / H's best bid and ask after every update of
             its stock (3 / 6 / 9) in the demo feed (Python lanes model; updates with
             an empty side left out, as in the trading rounds), and the decisions
             Python works out from them with the same rules (buys, sells, hash of the
             sequence) - written again here, not taken from the C code.
  p4_pred.h  for every timed window (C kernel, hardware kernel) of every core: the
             instructions, taken branches / jumps, MMIO reads, divides and shared-RAM
             wait cycles between its two cycles() loads, counted by running the
             compiled program on the three-core model with the real core options
             (L ema, M mac + radix-4 divide, H plain). The model only counts; the
             prediction is the timing formula on the counts:
                 ins + 2 x br + rd + P x div + wait     (P = 33 on L / H, 17 on M)
             (cross-checked against the model's own cycle difference.)

Pass 1 compiles with a zero p4_pred.h of the same shape and counts; pass 2 writes the
real numbers, compiles again and requires the same instruction image and counts (the
numbers are volatile data, so the code can't depend on them).

    python model/p4_demo_ref.py          # write both headers (needs the RISC-V compiler)
    python model/p4_demo_ref.py --check  # fail if anything is stale (see check())
"""
import argparse
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from book_model import Book                                 # noqa: E402
from lanes_model import DEPTHS                              # noqa: E402
import lane_demo_ref                                        # noqa: E402
import hw_defs as H                                         # noqa: E402
from rv32im_iss import load_hex_words                       # noqa: E402
from multi_iss import TriCore                               # noqa: E402
from gen_core_vectors import CORE_OPTS, demo_feed           # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
PROG = "p4_demo"
SRC = ROOT / "sw/programs" / PROG
DATA_H = SRC / "p4_data.h"
PRED_H = SRC / "p4_pred.h"
VEC = ROOT / "tb/vectors/core" / PROG
BUILD = ROOT / "build" / PROG
MASK = 0xFFFFFFFF
SYMS = lane_demo_ref.SYMS                 # (3, 6, 9): lane_demo2's stocks
NAMES = "LMH"
WINDOWS = (2, 2, 1)                       # timed windows per core: C + HW on L and M, C only on H
FIELDS = ("ins", "br", "rd", "div", "dcost", "wait", "cyc")
BUY, SELL = 1, 2
WARM = 3                                  # first index that may decide (p4_demo.c K_WARM)


# ---------------------------------------------------------------- kernel inputs + Python decisions
def kernel_inputs():
    """[(bids, asks)] per lane: the best prices after every update of the lane's book"""
    sim = lane_demo_ref.lanes()           # the run lane_demo2's expected books come from
    books = [Book(depth=d, sym=s) for d, s in zip(DEPTHS, SYMS)]
    out = [([], []), ([], []), ([], [])]
    for _, lane, m in sim.applied:
        books[lane].apply(m.mtype, m.side, m.symbol, m.price, m.qty)
        bid, _, ask, _ = books[lane].best()
        if bid and ask:
            out[lane][0].append(bid)
            out[lane][1].append(ask)
    for lane in range(3):                 # the book here must end as the lanes model's
        if books[lane].best() != sim.books[lane].best():
            raise SystemExit(f"lane {NAMES[lane]}: replayed book differs from the lanes model")
    return out


def s32(v):
    v &= MASK
    return v - (1 << 32) if v & 0x80000000 else v


def decide(lane, bids, asks):
    """the kernel's rules (p4_demo.c kl_c / km_c / kh_c), in Python"""
    m = [b + a for b, a in zip(bids, asks)]
    sp = [a - b for b, a in zip(bids, asks)]
    n = len(m)
    d = [0] * n
    if lane == 0:                         # EMA k 5 of mid2 x 256, margin 48 x 16
        avg = m[0] << 8
        for i in range(1, n):
            x = m[i] << 8
            avg = (avg + (s32(x - avg) >> 5)) & MASK
            dev = s32(x - avg)
            if i >= WARM:
                d[i] = SELL if dev > 768 else BUY if dev < -768 else 0
    elif lane == 1:                       # slope of the last 16, threshold 680
        for i in range(15, n):
            s = sum((2 * j - 15) * m[i - 15 + j] for j in range(16))
            d[i] = BUY if s > 680 else SELL if s < -680 else 0
    else:                                 # spread >= 6; |step| > 40 -> sit out 3
        pv, cl = m[0], 0
        for i in range(n):
            step = m[i] - pv
            pv = m[i]
            if step > 40 or step < -40:
                cl = 3
            elif cl:
                cl -= 1
            elif i >= WARM and sp[i] >= 6:
                d[i] = BUY if step < 0 else SELL if step > 0 else 0
    h = 0
    for v in d:
        h = (h * 31 + v) & MASK
    return h, d.count(BUY), d.count(SELL)


def render_data():
    inp = kernel_inputs()
    nmax = max(len(b) for b, _ in inp)
    dec = [decide(i, *inp[i]) for i in range(3)]

    def rows(k):
        return "".join("    {" + ", ".join(str(v) for v in inp[i][k] + [0] * (nmax - len(inp[i][k]))) + "},\n"
                       for i in range(3))
    return ("/* GENERATED by model/p4_demo_ref.py - do not edit. Remake: python model/p4_demo_ref.py */\n"
            "/* p4_demo's kernel inputs (best bid / ask after every update of stocks 3 / 6 / 9 in the\n"
            "   demo feed, Python lanes model) and the decisions Python works out from them. */\n"
            "#ifndef P4_DATA_H\n#define P4_DATA_H\n\n#include <stdint.h>\n\n"
            f"#define K_NMAX {nmax}u\n"
            f"static const uint32_t k_n[3] = {{{', '.join(str(len(b)) for b, _ in inp)}}};\n"
            f"static const uint16_t k_bid[3][K_NMAX] = {{\n{rows(0)}}};\n"
            f"static const uint16_t k_ask[3][K_NMAX] = {{\n{rows(1)}}};\n"
            f"static const uint32_t k_hash[3] = {{{', '.join(f'0x{h:08X}u' for h, _, _ in dec)}}};\n"
            f"static const uint32_t k_buys[3] = {{{', '.join(str(b) for _, b, _ in dec)}}};\n"
            f"static const uint32_t k_sells[3] = {{{', '.join(str(s) for _, _, s in dec)}}};\n"
            "\n#endif\n")


# ---------------------------------------------------------------- window counts from the model
def dcost(i):
    """cycles a divide costs beyond 1 on core i: the options hft_soc builds the cores with"""
    return CORE_OPTS[i].get("div_penalty", 33)


def window_counts(imem, dmem, pass1=False):
    """run the program on the three-core model; counts[core][window] = dict of the totals
    between the window's two cycles() loads (each also checked against the model's own
    cycle difference). pass1: p4_pred.h is still zeros, so the only checks allowed to fail
    are the program's "cycles = prediction" ones (and the cores' final PASS lines)."""
    sim = TriCore([(imem, dmem)] * 3, feed=demo_feed(), options=CORE_OPTS)
    snaps = [[], [], []]
    lo = H.ADDR_CYCLE + H.CYCLE_LO_OFF
    for i, c in enumerate(sim.cores):
        def hook(addr, c=c, i=i):
            if addr == lo:                # a cycles() load, before it is counted
                r = c.result
                snaps[i].append((r.steps, r.taken, r.mmio_reads, r.divs, c.extra_cycles, c.model_cycles()))
            return None                   # the normal model answers the read
        c.mmio_read_hook = hook
    sim.run()
    counts = []
    for i in range(3):
        c = sim.cores[i]
        fails = [l for l in c.result.uart.splitlines() if l.startswith("FAIL ")]
        allowed = pass1 and all(l.startswith("FAIL kernel ") and "cycles = prediction" in l for l in fails)
        if c.result.reason != "exit" or (c.result.exit_code != 0 and not allowed) \
                or (allowed and c.result.exit_code != len(fails)):
            raise SystemExit(f"core {NAMES[i]}: {c.result.reason} / exit code {c.result.exit_code}\n{c.result.uart}")
        if len(snaps[i]) != 2 * WINDOWS[i]:
            raise SystemExit(f"core {NAMES[i]}: {len(snaps[i])} cycles() reads, want {2 * WINDOWS[i]} "
                             "(only run_kernel may read the counter)")
        per = []
        for w in range(WINDOWS[i]):
            a, b = snaps[i][2 * w], snaps[i][2 * w + 1]
            v = dict(ins=b[0] - a[0], br=b[1] - a[1], rd=b[2] - a[2], div=b[3] - a[3], dcost=dcost(i),
                     wait=b[4] - a[4])
            v["cyc"] = v["ins"] + 2 * v["br"] + v["rd"] + v["dcost"] * v["div"] + v["wait"]
            if v["cyc"] != b[5] - a[5]:
                raise SystemExit(f"core {NAMES[i]} window {w}: formula {v['cyc']} != model {b[5] - a[5]}")
            per.append(v)
        counts.append(per)
    return counts


def render_pred(counts):
    lines = []
    for i in range(3):
        ws = []
        for w in range(2):
            v = counts[i][w] if counts is not None and w < WINDOWS[i] else None
            ws.append("{" + ", ".join(str(v[f] if v else 0) for f in FIELDS) + "}")
        lines.append(f"    {{{', '.join(ws)}}},   /* core {NAMES[i]}: C kernel, HW kernel */\n")
    return ("/* GENERATED by model/p4_demo_ref.py - do not edit. Remake: python model/p4_demo_ref.py */\n"
            "/* p4_demo's timed windows (first cycles() load up to the second): counts of this exact\n"
            "   binary from the three-core model. Per window: instructions, taken branches + jumps,\n"
            "   MMIO reads (the first cycles() load included), divides, cycles per divide beyond 1,\n"
            "   shared-RAM wait cycles, and ins + 2 br + rd + P div + wait (p4_demo.c works the\n"
            "   prediction out itself from the counts; the last number is for reading only). */\n"
            "#ifndef P4_PRED_H\n#define P4_PRED_H\n\n#include <stdint.h>\n\n"
            "/* volatile: read at run time, so the code is the same whatever the numbers are */\n"
            f"static const volatile uint32_t p4_dcost[3] = {{{', '.join(str(dcost(i)) for i in range(3))}}};\n"
            "static const volatile uint32_t p4_pred[3][2][7] = {\n" + "".join(lines) + "};\n"
            "\n#endif\n")



# ---------------------------------------------------------------- build + main
def compile_prog():
    r = subprocess.run([sys.executable, str(ROOT / "scripts/build_sw.py"), PROG], cwd=ROOT,
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"compile failed\n{r.stdout}{r.stderr}")
    return load_hex_words(BUILD / "imem.hex"), load_hex_words(BUILD / "dmem.hex")


def trim(words):
    w = list(words)
    while w and w[-1] == 0:
        w.pop()
    return w


def write(path, text):
    path.write_bytes(text.encode())
    print(f"wrote {path.relative_to(ROOT)}")


def show(counts):
    for i in range(3):
        for w in range(WINDOWS[i]):
            v = counts[i][w]
            print(f"  core {NAMES[i]} {'C ' if w == 0 else 'HW'}: ins {v['ins']} br {v['br']} rd {v['rd']} "
                  f"div {v['div']} (x{v['dcost']}) wait {v['wait']} -> {v['cyc']} cycles")


def generate():
    write(DATA_H, render_data())
    write(PRED_H, render_pred(None))                      # pass 1: same shape, zeros
    imem1, dmem1 = compile_prog()
    counts = window_counts(imem1, dmem1, pass1=True)
    write(PRED_H, render_pred(counts))                    # pass 2: the real numbers
    imem2, dmem2 = compile_prog()
    if imem2 != imem1:
        raise SystemExit("pass 2 changed the instruction image: the predictions are not independent of the code")
    if window_counts(imem2, dmem2) != counts:
        raise SystemExit("pass 2 changed the window counts")
    print("pass 2: same instructions, same counts")
    show(counts)
    print("next: python model/gen_core_vectors.py   (saves the p4_demo image + the model's answers)")
    return 0


def check():
    """FAILED if any of: p4_data.h differs from the feed model; p4_pred.h differs from the
    counts of the saved image in tb/vectors/core/p4_demo (the image the simulations and the
    board build use), re-counted now on the model; a window's formula total differs from the
    model's cycles; or (when a compiler is there) the source compiles to another image."""
    errors = 0
    if not DATA_H.exists() or DATA_H.read_text() != render_data():
        print("p4_data.h is out of date")
        errors += 1
    if not (VEC / "imem.hex").exists():
        print(f"{VEC.relative_to(ROOT)} missing: run python model/gen_core_vectors.py")
        errors += 1
    else:
        imem, dmem = load_hex_words(VEC / "imem.hex"), load_hex_words(VEC / "dmem.hex")
        counts = window_counts(imem, dmem)
        if not PRED_H.exists() or PRED_H.read_text() != render_pred(counts):
            print("p4_pred.h does not match the counts of the saved image")
            errors += 1
        show(counts)
        try:
            fresh, fresh_d = compile_prog()
            if trim(fresh) != trim(imem) or trim(fresh_d) != trim(dmem):
                print("the source compiles to a different image than tb/vectors/core/p4_demo")
                errors += 1
        except SystemExit as e:
            if "No RISC-V compiler" not in str(e):
                raise
            print("(no RISC-V compiler: source vs saved image not compared)")
    if not errors:
        print("p4_demo inputs and predictions are up to date")
    print("TEST PASSED" if not errors else "TEST FAILED")
    return 1 if errors else 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--check", action="store_true")
    a = ap.parse_args()
    return check() if a.check else generate()


if __name__ == "__main__":
    sys.exit(main())

