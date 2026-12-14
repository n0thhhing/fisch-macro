#!/usr/bin/env python3
"""Regression set of short clips around moments that mattered (a mark press, a flagged miss, a case you described).

  refset.py add <clip> <t_seconds> <label> [--pad 8]   cut clip[t-pad, t+pad] into recordings/ref/<label>.fclip and record its baseline
  refset.py check [--bin ./Fisch]                      replay every ref clip with the given binary; FAIL where it got worse than the baseline
  refset.py rebase [--bin ./Fisch]                     accept the current binary's results as the new baseline
Baseline (recordings/ref/baseline.json) = per reel: % of decisions with the fish in the bar and frames out, from the macro's own "reel summary".
shortcut: only reels that END inside the window are scored; pick t so a whole reel is in it (pad 8 gives ~16 s)."""
import sys, os, re, json, subprocess, argparse
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REF = os.path.join(ROOT, "recordings", "ref"); BASE = os.path.join(REF, "baseline.json")
SUM = re.compile(r"reel summary: ([\d.]+) s, (\d+) decisions, fish in bar (\d+)%.*?out (\d+) frames")

def score(binary, clip):
    out = subprocess.run([binary, "--replay", clip, "--verbose"], capture_output=True, text=True, errors="replace", cwd=ROOT).stdout
    return [dict(sec=float(m[0]), in_bar=int(m[2]), out=int(m[3])) for m in SUM.findall(out)]

def load(): return json.load(open(BASE)) if os.path.exists(BASE) else {}

if __name__ == "__main__":
    ap = argparse.ArgumentParser(); ap.add_argument("cmd", choices=["add", "check", "rebase"]); ap.add_argument("args", nargs="*")
    ap.add_argument("--pad", type=float, default=8); ap.add_argument("--bin", default=os.path.join(ROOT, "Fisch"))
    a = ap.parse_args(); os.makedirs(REF, exist_ok=True); base = load()
    if a.cmd == "add":
        clip, t, label = a.args[0], float(a.args[1]), a.args[2]
        dst = os.path.join(REF, label + ".fclip")
        subprocess.run([sys.executable, os.path.join(ROOT, "tools", "clipcut.py"), clip, dst, str(max(0, t - a.pad)), str(t + a.pad)], check=True)
        base[label] = score(a.bin, dst); json.dump(base, open(BASE, "w"), indent=1)
        print(label, "baseline:", base[label])
    elif a.cmd == "rebase":
        for label in base: base[label] = score(a.bin, os.path.join(REF, label + ".fclip"))
        json.dump(base, open(BASE, "w"), indent=1); print("rebased", len(base), "clips")
    else:
        bad = 0
        for label, was in base.items():
            now = score(a.bin, os.path.join(REF, label + ".fclip"))
            w_in, n_in = sum(r["in_bar"] for r in was), sum(r["in_bar"] for r in now)
            w_out, n_out = sum(r["out"] for r in was), sum(r["out"] for r in now)
            worse = len(now) < len(was) or (len(was) and (n_in < w_in - 2 * len(was) or n_out > w_out * 1.25 + 2))
            bad += worse
            print(f'{"FAIL" if worse else "ok  "} {label}: reels {len(was)}->{len(now)}, in-bar sum {w_in}->{n_in}, out frames {w_out}->{n_out}')
        print("REGRESSIONS" if bad else "ALL OK"); sys.exit(1 if bad else 0)
