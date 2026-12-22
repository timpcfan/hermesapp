#!/usr/bin/env python3
"""Replay a collapse-probe log through the real `decide` logic and check it reproduces the flips
the device actually made.

A replay is only worth trusting if, run on the unmodified decision, it reproduces the recorded
answers exactly. Anything less and it cannot be used to predict what a changed decision would do.
"""
import re
import sys

EXPAND_THRESHOLD = 72.0
HYSTERESIS_MARGIN = 16.0
RETURN_TOLERANCE = 8.0
DEBOUNCE_MS = 120

LINE = re.compile(
    r"site=(?P<site>\S+) was=(?P<was>\S+) eff=(?P<eff>[-\d.e+]+) delta=(?P<delta>[-\d.e+]+) "
    r"later=(?P<later>\S+) elapsed=(?P<elapsed>\S+) "
    r"phone=(?P<phone>\d) settled=(?P<settled>\d) empty=(?P<empty>\d) fills=(?P<fills>\d) "
    r"kb=(?P<kb>\d) card=(?P<card>\d) listen=(?P<listen>\d) dict=(?P<dict>\d) "
    r"glide=(?P<glide>\d) user=(?P<user>\d) "
    r"(?:inter=(?P<inter>\d) )?raw=(?P<raw>[-\d.e+]+) inset=(?P<inset>[-\d.e+]+) cont=(?P<cont>[-\d.e+]+) "
    r"(?:working=(?P<working>\d) )?-> (?P<out>\S+)"
)


def collapse_threshold(delta):
    return max(EXPAND_THRESHOLD, max(0.0, delta) + HYSTERESIS_MARGIN)


def is_at_end(eff, later):
    return eff <= EXPAND_THRESHOLD and not later


def decide(s):
    """`ComposerCollapse.decide`, verbatim."""
    if not (s["phone"] and s["settled"] and not s["empty"] and s["fills"]
            and not s["kb"] and not s["card"] and not s["listen"]
            and not s["dict"] and not s["glide"] and not s["user"] and not s["inter"]):
        return False
    if is_at_end(s["eff"], s["later"]):
        return False
    if s["was"] == "collapsed":
        return s["later"] or s["eff"] > s["delta"] + RETURN_TOLERANCE
    thr = collapse_threshold(s["delta"])
    if not (s["later"] or s["eff"] > thr):
        return False
    if s["elapsed"] is not None and s["elapsed"] < DEBOUNCE_MS:
        return False
    return True


def load(path):
    rows = []
    for ln in open(path):
        m = LINE.search(ln)
        if not m:
            continue
        d = m.groupdict()
        rows.append({
            "site": d["site"], "was": d["was"],
            "eff": float(d["eff"]), "delta": float(d["delta"]),
            "later": d["later"] == "yes",
            "elapsed": None if d["elapsed"] == "nil" else int(d["elapsed"]),
            "phone": d["phone"] == "1", "settled": d["settled"] == "1",
            "empty": d["empty"] == "1", "fills": d["fills"] == "1",
            "kb": d["kb"] == "1", "card": d["card"] == "1",
            "listen": d["listen"] == "1", "dict": d["dict"] == "1",
            "glide": d["glide"] == "1", "user": d["user"] == "1", "inter": d["inter"] == "1",
            # Absent in logs taken before the field was added; None means "not recorded".
            "working": None if d.get("working") is None else d["working"] == "1",
            "raw": float(d["raw"]), "inset": float(d["inset"]), "cont": float(d["cont"]),
            "recorded": d["out"] == "COLLAPSE",
        })
    return rows


def main(path):
    rows = load(path)
    if not rows:
        print("no probe lines found - is this a log from the gate-recording probe?")
        return 2

    print(f"lines: {len(rows)}")

    # 1. Does the replay reproduce every recorded answer?
    wrong = [(i, r, decide(r)) for i, r in enumerate(rows) if decide(r) != r["recorded"]]
    print(f"\nreplay fidelity: {len(rows) - len(wrong)}/{len(rows)} answers reproduced")
    if wrong:
        print("  MISMATCHES (replay is NOT trustworthy):")
        for i, r, got in wrong[:10]:
            print(f"    line {i}: recorded={'COLLAPSE' if r['recorded'] else 'expand'} "
                  f"replay={'COLLAPSE' if got else 'expand'} site={r['site']} "
                  f"was={r['was']} eff={r['eff']:.2f} kb={r['kb']} settled={r['settled']} "
                  f"glide={r['glide']} elapsed={r['elapsed']}")
        return 1
    print("  exact - the replay can be used to predict a changed decision")

    # 2. Recorded flips, and how close together they came.
    # Report the decision that changed the bar. The next frame already has different geometry.
    flips = [i for i, row in enumerate(rows) if (row["was"] == "collapsed") != row["recorded"]]
    gaps = [flips[i] - flips[i - 1] for i in range(1, len(flips))]
    print(f"\nflips: {len(flips)}  (collapsed->expanded and back)")
    if gaps:
        print(f"  smallest gap: {min(gaps)} decisions")
        print(f"  {'OK - no per-frame flipping' if min(gaps) > 3 else 'OSCILLATION: flips within 3 decisions'}")

    exp = [rows[i] for i in flips if not rows[i]["recorded"]]
    col = [rows[i] for i in flips if rows[i]["recorded"]]
    if exp:
        print(f"  expand at raw = {[round(r['raw'], 2) for r in exp]}")
        print(f"  expand at eff = {[round(r['eff'], 2) for r in exp]}")
    if col:
        print(f"  collapse at raw = {[round(r['raw'], 2) for r in col]}")

    # 3. What the reader had to do to get the bar back.
    if exp:
        worst = min(r["raw"] for r in exp)
        print(f"\nto bring the bar back the reader pulled to raw = {worst:.1f} pt")
        if worst < 0:
            print(f"  that is {-worst:.0f} pt past the bottom (overscroll) - the 'one more hard pull'")
        else:
            print(f"  no overscroll needed")

    # 4. Finished replies and streaming ones leave different room under the last row, so they are
    # reported apart. `working` is absent in logs taken before the field was added.
    if any(r["working"] is None for r in rows):
        print("\nstreaming vs finished: not recorded in this log (older probe)")
    else:
        print("\nby reply state (working=streaming, idle=finished):")
        for label, want in (("streaming", True), ("finished", False)):
            sub = [r for r in rows if r["working"] == want]
            if not sub:
                print(f"  {label:>9}: no decisions recorded")
                continue
            sub_flips = [i for i in flips if rows[i]["working"] == want]
            sub_exp = [rows[i] for i in sub_flips if not rows[i]["recorded"]]
            line = f"  {label:>9}: {len(sub):>5} decisions, {len(sub_flips)} flips"
            if sub_exp:
                worst = min(r["raw"] for r in sub_exp)
                line += f", bar returns at raw = {worst:.1f}"
                line += f" ({-worst:.0f} pt past the bottom)" if worst < 0 else " (no overscroll)"
            print(line)
            cols = [rows[i] for i in sub_flips if rows[i]["recorded"]]
            if cols:
                print(f"             raw range {min(r['raw'] for r in sub):.0f}..{max(r['raw'] for r in sub):.0f}"
                      f", cont {sorted({round(r['cont']) for r in sub})}"
                      f", inset {sorted({round(r['inset']) for r in sub})[:4]}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "collapse-probe.log"))
