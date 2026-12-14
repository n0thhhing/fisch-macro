#!/usr/bin/env python3
"""Overnight analysis of one finished clip's time window, from the macro's --verbose log (cheap: no frame decoding).

  analyze.py <clip.fclip> [--evidence DIR] [--log LOGFILE] [--start HH:MM:SS --end HH:MM:SS]

Prints a compact report (a reel is PERFECT only if the fish never leaves the bar; any miss is an incident) (markdown). With --evidence DIR and incidents found, cuts a short clip around each incident into DIR
(see clipcut.py) and writes DIR/report.md + DIR/incidents.json. Exit code: 0 = clean window, 3 = incidents found.
Incident rules are in RULES below; change them here, not in the daemon.
"""
import sys, re, os, json, datetime, argparse, subprocess

RULES = dict(
    dash_speed=0.9,             # fish speed (track widths/s) above which a short miss is a fish dash, not a controller error
    dash_max_ms=500,
    perfect_reel_out_frames=2,  # a PERFECT reel never lets the fish leave the bar: this many frames outside (or a longer run) is a miss
    perfect_reel_out_ms=60,
    reel_in_bar_min=90,      # % of decisions with the fish inside the bar
    reel_max_seconds=25,
    reel_max_miss=0.30,      # fish further than this from the bar centre (track widths)
    cast_perfect_min=94,     # "Landed at N%": the top of the meter reads ~95
    cast_landed_floor=85,    # landing-based cast incident only below this (game verdict is the judge)
    cast_released_min=0.80,  # released below this fill = too early
    cast_hold_max=1.25,      # seconds held (a normal cast takes ~0.8)
    blocked_loop=3,          # this many dead casts within 20 s
    window_pad=10,           # seconds of clip kept before/after an incident
    max_windows=8,
)
LINE = re.compile(r"^\[v (\d\d):(\d\d):(\d\d)\] (.*)$")

def clip_start(path):
    m = re.search(r"clip-(\d{8})-(\d{6})", os.path.basename(path))
    return datetime.datetime.strptime(m.group(1) + m.group(2), "%Y%m%d%H%M%S")

def parse(log, day, t0, t1):
    out, prev = [], None
    for raw in open(log, errors="replace"):
        m = LINE.match(raw.strip())
        if not m: continue
        h, mi, s, text = int(m.group(1)), int(m.group(2)), int(m.group(3)), m.group(4)
        t = datetime.datetime.combine(day, datetime.time(h, mi, s))
        if prev and t < prev - datetime.timedelta(hours=1): day += datetime.timedelta(days=1); t += datetime.timedelta(days=1)
        prev = t
        if t0 - datetime.timedelta(seconds=3) <= t <= t1 + datetime.timedelta(seconds=3): out.append((t, text))
    return out

def analyze(events, t0):
    off = lambda t: (t - t0).total_seconds()
    reels, casts, incidents, dead, verdicts = [], [], [], [], []
    dashes = 0
    pending = None
    for t, x in events:
        m = re.match(r"reel summary: ([\d.]+) s, (\d+) decisions, fish in bar (\d+)%, max miss ([\d.]+), bar width ([\d.]+), inverted (\w+)(?:, out (\d+) frames, longest out (\d+) ms, first miss at ([\d.]+) s(?:, fish speed at miss ([\d.]+)(?:, min margin (-?[\d.]+), edge frames (\d+))?)?)?", x)
        if m:
            d, n, p, miss, w, inv = float(m[1]), int(m[2]), int(m[3]), float(m[4]), float(m[5]), m[6]
            out_f, out_ms, first = (int(m[7]), int(m[8]), float(m[9])) if m[7] else (0, 0, 0.0)
            speed = float(m[10]) if m[10] else 0.0
            margin = float(m[11]) if m[11] else None
            edge_frames = int(m[12]) if m[12] else None
            if off(t) - d < -2: continue   # started before this window (state carried over a stop/start): not a measurement of this clip
            reels.append(dict(margin=margin, edge=edge_frames, t=off(t), seconds=d, decisions=n, in_bar=p, max_miss=miss, width=w, out=out_f, perfect=not (out_f >= RULES["perfect_reel_out_frames"] or out_ms >= RULES["perfect_reel_out_ms"])))
            why = []
            if out_f >= RULES["perfect_reel_out_frames"] or out_ms >= RULES["perfect_reel_out_ms"]:
                if speed >= RULES["dash_speed"] and out_ms < RULES["dash_max_ms"]:
                    dashes += 1   # the fish moved faster than the bar can follow and the controller recovered quickly: not a tuning target
                else:
                    why.append(f"not perfect: fish left the bar for {out_f} frames (longest {out_ms} ms), first {first:.1f}s into the reel, bar width {w:.2f}, fish speed at the miss {speed:.2f}/s")
            if p < RULES["reel_in_bar_min"]: why.append(f"fish in bar only {p}%")
            if d > RULES["reel_max_seconds"]: why.append(f"reel took {d:.0f}s")
            if miss > RULES["reel_max_miss"]: why.append(f"fish {miss:.2f} from bar at worst")
            if inv == "yes": why.append("controls were inverted")
            if why: incidents.append(dict(t=off(t) - d, end=off(t), kind="reel", why="; ".join(why)))
            continue
        m = re.match(r"evt (catch|cast) result: (.*?)(?:  \[text: (.*)\])?$", x)
        if m:
            kind, verdict = m[1], m[2]
            verdicts.append((kind, verdict, off(t)))
            if kind == "catch":
                target = next((r for r in reversed(reels) if r["t"] <= off(t) + 0.5 and "game" not in r), None)
                if target is not None: target["game"] = verdict
                if verdict.startswith("LOST"): incidents.append(dict(t=off(t) - 12, end=off(t), kind="lost_fish", why="the game says the catch streak ended: the fish was lost"))
            else:
                target = next((c for c in reversed(casts) if c["t"] <= off(t) + 0.5 and "flash" not in c), None)
                if target is not None: target["flash"] = verdict == "PERFECT"
                if verdict.startswith("not perfect"): incidents.append(dict(t=off(t) - 3, end=off(t), kind="cast", why=f"game verdict: {verdict}"))
            continue
        m = re.match(r"cast held ([\d.]+) s, released at ([\d.]+)", x)
        if m:
            pending = dict(t=off(t), held=float(m[1]), released=float(m[2]), landed=None); casts.append(pending); continue
        m = re.match(r"evt Landed (?:at|max) (\d+)% \(released at (\d+)%", x)
        if m and pending and pending["landed"] is None:
            pending["landed"] = int(m[1])
            why = []
            # The "landed max" reading is only trustworthy near the release: far below it means another bar was read; and with few frames after
            # the release the top is often missed. The game's own PERFECT! verdict (when read) is the judge; this is the fallback.
            plausible = int(m[1]) >= int(m[2]) - 20
            if plausible and int(m[1]) < RULES["cast_landed_floor"]: why.append(f"landed {m[1]}% (released {pending['released']:.2f})")
            # a long hold or an early-looking release only matters when the cast did not land on the top (a hidden meter can take longer)
            if plausible and int(m[1]) < RULES["cast_landed_floor"]:
                if pending["held"] > RULES["cast_hold_max"]: why.append(f"held {pending['held']:.2f}s")
                if pending["released"] < RULES["cast_released_min"]: why.append("released early")
            if why: incidents.append(dict(t=pending["t"] - pending["held"], end=off(t), kind="cast", why="; ".join(why)))
            continue
        if x.startswith("evt Released on fallback") or x.startswith("evt Nothing after that cast"):
            dead.append(off(t))
            recent = [d for d in dead if off(t) - d <= 20]
            if len(recent) == RULES["blocked_loop"]: incidents.append(dict(t=recent[0] - 2, end=off(t), kind="cast_blocked", why=f"{len(recent)} dead casts within 20s"))
            continue
        for key in ("Recovery", "Stalled in", "Bar stuck", "Bar flying", "Reconnecting", "Screen capture lost", "No bite in"):
            if x.startswith("evt " + key):
                if not incidents or incidents[-1]["kind"] != "event" or off(t) - incidents[-1]["end"] > 10:
                    incidents.append(dict(t=off(t) - 8, end=off(t), kind="event", why=x[4:]))
                break
    for c in casts:
        if c.get("flash") is False and c["landed"] is not None and c["landed"] < RULES["cast_perfect_min"]:
            incidents.append(dict(t=c["t"] - c["held"], end=c["t"] + 2, kind="cast", why=f"no PERFECT! flash and landed {c['landed']}% (released {c['released']:.2f}, held {c['held']:.2f}s)"))
    return reels, casts, incidents, dashes, verdicts

def windows(incidents):
    pad, ws = RULES["window_pad"], []
    for i in sorted(incidents, key=lambda i: i["t"]):
        a, b = max(0, i["t"] - pad), i["end"] + pad
        if ws and a <= ws[-1][1] + 5: ws[-1][1] = max(ws[-1][1], b); ws[-1][2].append(i)
        else: ws.append([a, b, [i]])
    return ws[:RULES["max_windows"]]

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("clip"); ap.add_argument("--evidence"); ap.add_argument("--log")
    ap.add_argument("--start"); ap.add_argument("--end")
    a = ap.parse_args()
    t0 = clip_start(a.clip)
    t1 = datetime.datetime.fromtimestamp(os.path.getmtime(a.clip)) if os.path.exists(a.clip) else t0
    if a.start: t0 = datetime.datetime.combine(t0.date(), datetime.time.fromisoformat(a.start))
    if a.end: t1 = datetime.datetime.combine(t0.date(), datetime.time.fromisoformat(a.end))
    log = a.log or os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "logs", f"fisch-{t0:%Y%m%d}.log")
    events = parse(log, t0.date(), t0, t1)
    reels, casts, incidents, dashes, verdicts = analyze(events, t0)
    landed = [c for c in casts if c["landed"] is not None]
    perfect = sum(c["landed"] >= RULES["cast_perfect_min"] for c in landed)
    L = [f"# Window {t0:%H:%M:%S}-{t1:%H:%M:%S}  ({os.path.basename(a.clip)})",
         f"- reels: {len(reels)}, PERFECT (fish never left the bar): {sum(r['perfect'] for r in reels)}, avg fish-in-bar {sum(r['in_bar'] for r in reels)/max(1,len(reels)):.0f}%, worst {min([r['in_bar'] for r in reels] or [0])}%",
         f"- casts with a measured landing: {len(landed)}, perfect (>= {RULES['cast_perfect_min']}%): {perfect}",
         f"- fish dashes that briefly took the fish out of the bar (not counted as incidents): {dashes}",
         f"- game verdicts (read from the screen; 'caught, no banner read' is NOT proof of imperfection, the banner reader misses banners): catches {sum(1 for v in verdicts if v[0]=='catch' and v[1]=='PERFECT')} PERFECT / {sum(1 for v in verdicts if v[0]=='catch' and v[1].startswith('caught'))} caught-no-banner-read / {sum(1 for v in verdicts if v[0]=='catch' and v[1].startswith('LOST'))} LOST; casts {sum(1 for v in verdicts if v[0]=='cast' and v[1]=='PERFECT')} PERFECT / {sum(1 for v in verdicts if v[0]=='cast' and v[1].startswith('not perfect'))} not perfect / {sum(1 for v in verdicts if v[0]=='cast' and v[1].startswith('unknown'))} unread",
         "- game vs own measure (catches): " + ", ".join(f"{k}={v}" for k, v in sorted(__import__('collections').Counter(("game PERFECT" if str(r.get("game","")) == "PERFECT" else "game not perfect" if str(r.get("game","")).startswith("caught") else "game unread") + " / own " + ("perfect" if r["perfect"] else "miss") for r in reels).items())),
         "- game verdict vs how close the fish got to the bar's edge (mean min-margin / mean edge frames <0.04): " + "; ".join(
             f"{label}: n={len(g)}, margin {sum(r['margin'] for r in g)/len(g):.3f}, edge frames {sum(r['edge'] for r in g)/len(g):.0f}"
             for label, g in (("game PERFECT", [r for r in reels if r.get('margin') is not None and str(r.get('game','')) == 'PERFECT']),
                              ("game not perfect", [r for r in reels if r.get('margin') is not None and str(r.get('game','')).startswith('caught')])) if g) or "- (no margin data yet)",
         "- STRICT perfect reels (never left the bar AND min margin >= 0.03, which is where the game's banner starts to drop): " + (lambda m: f"{sum(1 for r in m if r['perfect'] and r['margin'] >= 0.03)} of {len(m)}")([r for r in reels if r.get('margin') is not None]),
         "- cast PERFECT! flashes: " + f"{sum(1 for c in casts if c.get('flash') is True)} seen, {sum(1 for c in casts if c.get('flash') is False)} not seen, of {len(casts)} casts",
         f"- incidents: {len(incidents)}"]
    ws = windows(incidents)
    for n, (s, e, inc) in enumerate(ws):
        L.append(f"## incident window {n}: clip {s:.0f}s-{e:.0f}s ({t0 + datetime.timedelta(seconds=s):%H:%M:%S})")
        L += [f"- {i['kind']} @ {i['t']:.0f}s: {i['why']}" for i in inc]
    report = "\n".join(L)
    print(report)
    if incidents and a.evidence:
        os.makedirs(a.evidence, exist_ok=True)
        open(os.path.join(a.evidence, "report.md"), "w").write(report + "\n")
        json.dump(dict(clip=a.clip, start=t0.isoformat(), incidents=incidents, windows=[[s, e] for s, e, _ in ws]), open(os.path.join(a.evidence, "incidents.json"), "w"), indent=1)
        cutter = os.path.join(os.path.dirname(os.path.abspath(__file__)), "clipcut.py")
        for n, (s, e, _) in enumerate(ws):
            subprocess.run([sys.executable, cutter, a.clip, os.path.join(a.evidence, f"inc{n}-{int(s)}s.fclip"), str(s), str(e)], check=False)
    sys.exit(3 if incidents else 0)

if __name__ == "__main__":
    main()
