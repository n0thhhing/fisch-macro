#!/usr/bin/env python3
"""Timeline of a clip (stage segments, inputs) plus disagreement flags against the live log's game verdicts.

  clipindex.py <clip.fclip> [--log logs/fisch-YYYYMMDD.log] [--json]

Segments come from the per-frame stage the macro stored. Verdicts ("evt catch result: ...", "evt Landed ...") are read from the live
--verbose log in the clip's wall-clock window (clip filename = start time, log lines have 1 s resolution, so matching is +-2 s).
Flags = places where the macro's own picture and the game's disagree; those are where detection needs work:
  reel-no-verdict   a reel segment ended and the game never showed a catch banner (lost fish, or banner not read)
  verdict-no-reel   the game showed a catch banner but no reel segment was seen just before it (reel missed or too short)
  short-reel        reel segment under 2 s (false start?)   cast-no-landed  casting segment with no 'Landed' line
  gap               frames missing > 100 ms inside a reel (the tracker was blind)
shortcut: verdict OCR is only available live (the clip stores detector crops, not the banner), so a clip with no log window gets no verdict flags."""
import sys, os, re, json, datetime, argparse
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fclip import read

LINE = re.compile(r"^\[v (\d\d):(\d\d):(\d\d)\] (.*)$")

def segments(frames):
    seg = []
    for f in frames:
        if seg and seg[-1]["stage"] == f["stage"] and f["t"] - seg[-1]["end"] < 1.0: seg[-1]["end"] = f["t"]; seg[-1]["frames"] += 1
        else: seg.append(dict(stage=f["stage"], start=f["t"], end=f["t"], frames=1))
    return seg

def log_window(log, start, end):
    out, prev, day = [], None, start.date()
    for raw in open(log, errors="replace"):
        m = LINE.match(raw.strip())
        if not m: continue
        t = datetime.datetime.combine(day, datetime.time(*map(int, m.groups()[:3])))
        if prev and t < prev - datetime.timedelta(hours=1): day += datetime.timedelta(days=1); t += datetime.timedelta(days=1)
        prev = t
        if start - datetime.timedelta(seconds=3) <= t <= end + datetime.timedelta(seconds=3): out.append(((t - start).total_seconds(), m.group(4)))
    return out

def index(path, log=None):
    _, frames, events = read(path)
    m = re.search(r"clip-(\d{8})-(\d{6})", os.path.basename(path))
    start = datetime.datetime.strptime(m.group(1) + m.group(2), "%Y%m%d%H%M%S") if m else None
    t0 = frames[0]["t"]; dur = frames[-1]["t"] - t0
    segs = segments(frames)
    for s in segs:
        s["start"] = round(s["start"] - t0, 2); s["end"] = round(s["end"] - t0, 2); s["dur"] = round(s["end"] - s["start"], 2)
        ks = [e for e in events if t0 + s["start"] <= e["t"] <= t0 + s["end"] and e["s"].startswith("space")]
        s["toggles"] = len(ks)
    flags = []
    ts = [f["t"] - t0 for f in frames]
    for s in segs:
        if s["stage"] == "reel":
            if s["dur"] < 2: flags.append(dict(at=s["start"], kind="short-reel", detail=f'{s["dur"]} s'))
            for a, b in zip(ts, ts[1:]):
                if s["start"] <= a <= s["end"] and b - a > 0.1: flags.append(dict(at=round(a, 2), kind="gap", detail=f"{(b - a) * 1000:.0f} ms no frame"))
    flags += [dict(at=round(e["t"] - t0, 2), kind="mark", detail="you pressed - here") for e in events if e["s"] == "mark"]
    verd = []
    if log and start and os.path.exists(log):
        win = log_window(log, start, start + datetime.timedelta(seconds=dur))
        if not win: flags.append(dict(at=0, kind="no-log", detail="no live-log lines in this clip's window: verdict flags skipped"))
        verd = [(t, x) for t, x in win if x.startswith("evt catch result")]
        landed = [t for t, x in win if x.startswith("evt Landed")]
        reels = [s for s in segs if s["stage"] == "reel" and s["dur"] >= 2]
        for s in (reels if win else []):  # a banner appears within a few seconds after the reel ends
            if not any(s["end"] - 2 <= t <= s["end"] + 8 for t, _ in verd) and s["end"] + 8 < dur:
                flags.append(dict(at=s["start"], kind="reel-no-verdict", detail=f'reel {s["start"]}-{s["end"]} s, no catch result in the log'))
        for t, x in verd:
            if win and not any(s["end"] - 8 <= t <= s["end"] + 8 for s in reels):
                flags.append(dict(at=round(t, 1), kind="verdict-no-reel", detail=x.split("[")[0].strip()))
        for s in segs:
            if win and s["stage"] == "casting" and s["end"] + 1 < dur and not any(s["start"] - 1 <= t <= s["end"] + 3 for t in landed):
                flags.append(dict(at=s["start"], kind="cast-no-landed", detail=f'casting {s["start"]}-{s["end"]} s'))
    flags.sort(key=lambda f: f["at"])
    return dict(clip=os.path.basename(path), duration=round(dur, 1), frames=len(frames),
                fps=round(len(frames) / dur, 1) if dur else 0, segments=segs,
                verdicts=[(round(t, 1), x.split("[")[0].replace("evt catch result: ", "").strip()) for t, x in verd], flags=flags)

if __name__ == "__main__":
    ap = argparse.ArgumentParser(); ap.add_argument("clip"); ap.add_argument("--log"); ap.add_argument("--json", action="store_true")
    a = ap.parse_args()
    r = index(a.clip, a.log)
    if a.json: print(json.dumps(r)); sys.exit()
    print(f'{r["clip"]}  {r["duration"]} s  {r["frames"]} frames ({r["fps"]} fps)')
    for s in r["segments"]:
        print(f'  {s["start"]:7.2f}-{s["end"]:7.2f}  {s["stage"]:8} {s["dur"]:6.2f}s  frames {s["frames"]:4}  key toggles {s["toggles"]}')
    if r["verdicts"]: print("verdicts:", r["verdicts"])
    print("flags:" if r["flags"] else "no flags")
    for f in r["flags"]: print(f'  {f["at"]:7.2f}  {f["kind"]:16} {f["detail"]}')
