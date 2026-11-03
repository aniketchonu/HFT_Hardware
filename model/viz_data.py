#!/usr/bin/env python3
"""
viz_data.py - the data behind tools/viz/hft_replay.html (the visual demo of p4_demo).

    python model/viz_data.py            # write the data into tools/viz/hft_replay.html
    python model/viz_data.py --check    # test: the page's data is up to date and lines up

The board prints only the moments a core acted ("R1 #5 +204 17472/17476 BUY -> ACCEPT
..."): the "+cycles" are TIN values (the lane's own time stamp of a book change, core
L / M / H's cycle counter) measured from the first book change that core noticed in that
round. To draw the whole market around those moments, this script runs p4_demo on the
three-core model (model/multi_iss.py, exactly as gen_core_vectors.py does), records
every book change of each lane (its TIN and the best bid / ask after it), and puts the
times on the same scale as the board: TIN - TIN of the first change the core noticed.

Checks (--check, and every time the data is written):
  every event the model's p4_demo prints sits on a recorded book change: a change with
  exactly that TIN, and the bid / ask the core printed is that change's best bid / ask
  (or a later one if the book moved again before the core read it, which is flagged)
  the expected text in the page (the Replay button) is exactly the model's text, which
  is what the board must print (board_check checks the board against the same text)

The page gets one JSON object between the markers /*VIZ_DATA*/ and /*END_VIZ_DATA*/.
"""
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hw_defs as H                                              # noqa: E402
from gen_core_vectors import CORE_OPTS, load_hex_words           # noqa: E402
from multi_iss import TriCore                                    # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
VEC = ROOT / "tb/vectors/core"
PAGE = ROOT / "tools/viz/hft_replay.html"
LANES = "LMH"
EV_RE = re.compile(r"^R(\d) #(\d+) \+(\d+) (\d+)/(\d+) (BUY|SELL) *-> (ACCEPT|REJECT) ?(.*)$")


class Recorder(list):
    """stands in for Market.tin_events[lane]: also keeps the best bid / ask and the run"""
    def __init__(self, market, lane, log):
        super().__init__()
        self.market, self.lane, self.log = market, lane, log

    def append(self, item):
        super().append(item)
        bp, _, ap, _ = self.market.books[self.lane].best()
        self.log.append((self.market.started, item[1], bp, ap))      # (START edge, TIN, bid, ask)


def load_text(d):
    """the text a core prints, from its expected MMIO writes (UART TX bytes)"""
    out = bytearray()
    for line in (d / "exp_mmio.txt").read_text().splitlines():
        a, _, v = line.split()
        if int(a, 16) == H.ADDR_UART + H.UART_TX_OFF:
            out.append(int(v, 16) & 0xFF)
    return out.decode()


def run_p4_demo():
    d = VEC / "p4_demo"
    prog = load_hex_words(d / "imem.hex")
    dmem = load_hex_words(d / "dmem.hex")
    feed = [int(x, 16) for x in (d / "feed.hex").read_text().split()]
    sim = TriCore([(prog, dmem)] * 3, feed=feed, options=CORE_OPTS)
    logs = [[], [], []]
    for lane in range(3):
        sim.market.tin_events[lane] = Recorder(sim.market, lane, logs[lane])
    sim.run()
    texts = [sim.cores[i].result.uart for i in range(3)]
    return logs, texts


def build():
    logs, texts = run_p4_demo()
    want = [load_text(VEC / "p4_demo"), load_text(VEC / "p4_demo/m"), load_text(VEC / "p4_demo/h")]
    problems = []
    for i in range(3):
        if texts[i] != want[i]:
            problems.append(f"core {LANES[i]}: the model's text differs from tb/vectors/core/p4_demo (run gen_core_vectors.py)")
    lanes = []
    for lane in range(3):
        starts = sorted({s for s, _, _, _ in logs[lane] if s is not None})
        events = {}
        for line in texts[lane].splitlines():
            m = EV_RE.match(line)
            if m:
                r, n, t, bid, ask, side, res, why = m.groups()
                events.setdefault(int(r), []).append({"n": int(n), "t": int(t), "bid": int(bid), "ask": int(ask),
                                                      "side": side, "ok": res == "ACCEPT"})
        rounds = []
        for r, start in enumerate(starts[:2], 1):
            ch = [(tin, bp, ap) for s, tin, bp, ap in logs[lane] if s == start]
            evs = events.get(r, [])
            # TIN of the first change the core noticed: the one that puts every event on a change
            tin0 = None
            for cand, _, _ in ch:
                tins = {tin: (bp, ap) for tin, bp, ap in ch}
                if all((cand + e["t"]) in tins for e in evs):
                    tin0 = cand
                    break
            if tin0 is None:
                problems.append(f"lane {LANES[lane]} round {r}: the printed events don't sit on recorded book changes")
                tin0 = ch[0][0] if ch else 0
            later = 0
            for e in evs:
                at = [(bp, ap) for tin, bp, ap in ch if tin == tin0 + e["t"]]
                after = [(bp, ap) for tin, bp, ap in ch if tin >= tin0 + e["t"]]
                if at and at[-1] != (e["bid"], e["ask"]):
                    if (e["bid"], e["ask"]) in after:
                        later += 1
                    else:
                        problems.append(f"lane {LANES[lane]} round {r} #{e['n']}: bid/ask {e['bid']}/{e['ask']} "
                                        f"is not the book at +{e['t']} ({at[-1][0]}/{at[-1][1]}) or after")
            rounds.append({"series": [[tin - tin0, bp, ap] for tin, bp, ap in ch],
                           "events": len(evs), "read_later": later})
        if len(starts) < 2:
            problems.append(f"lane {LANES[lane]}: fewer than 2 feed runs recorded")
        lanes.append({"lane": LANES[lane], "rounds": rounds})
    seg = load_text(VEC / "seg_demo") if (VEC / "seg_demo/exp_mmio.txt").exists() else ""
    data = {"source": "model/viz_data.py from tb/vectors/core/p4_demo (do not edit)",
            "lanes": lanes, "expected": {"p4_demo": want, "seg_demo": [seg, "", ""]}}
    return data, problems


def page_parts():
    text = PAGE.read_text()
    a = text.index("/*VIZ_DATA*/") + len("/*VIZ_DATA*/")
    b = text.index("/*END_VIZ_DATA*/")
    return text, a, b


def main():
    check = "--check" in sys.argv
    data, problems = build()
    blob = json.dumps(data, separators=(",", ":"))
    text, a, b = page_parts()
    for lane in data["lanes"]:
        for r, rd in enumerate(lane["rounds"], 1):
            print(f"lane {lane['lane']} round {r}: {len(rd['series'])} book changes, {rd['events']} printed events"
                  + (f" ({rd['read_later']} read after a later change)" if rd["read_later"] else ""))
    if problems:
        for p in problems:
            print("FAIL " + p)
        print("TEST FAILED")
        sys.exit(1)
    if check:
        if text[a:b] != blob:
            print("FAIL tools/viz/hft_replay.html has old data: run python model/viz_data.py")
            print("TEST FAILED")
            sys.exit(1)
        print("the page's data is up to date, every printed event sits on a recorded book change")
        print("TEST PASSED")
        return
    PAGE.write_text(text[:a] + blob + text[b:], newline="\n") if False else \
        open(PAGE, "w", newline="\n").write(text[:a] + blob + text[b:])
    print(f"wrote the data into {PAGE.relative_to(ROOT)} ({len(blob)} bytes)")


if __name__ == "__main__":
    main()
