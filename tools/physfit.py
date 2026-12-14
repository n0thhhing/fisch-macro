#!/usr/bin/env python3
"""Measure input->bar latency and fit the bar physics from real reels (pure python, no numpy).

  physfit.py <clip.fclip> [--replay LOG] [--bin ./Fisch]    (LOG = saved `Fisch --replay clip --verbose` output; made if absent)

Model (bar position in track widths, as the macro's BarPhysics): dv/dt = push*held(t-tau) - pull*(1-held(t-tau)) - drag*v.
Integrated over ~0.2 s windows so a 30 ms key toggle is used exactly (event times are exact, frames are only sampled):
  v(t1)-v(t0) = push*H - pull*(T-H) - drag*(x(t1)-x(t0)),   H = time held in [t0-tau, t1-tau].
tau is scanned in 2 ms steps (sub-frame) and refined by a parabola; the spread comes from resampling windows.
Windows touching a wall (bar within 0.04 of a track end) are dropped: wall bounces are not part of the model.
shortcut: velocity = 5-frame regression slope, so a very short fish-dash is smoothed; refine with --win if the data is clean."""
import sys, os, re, random, subprocess, bisect, json, argparse
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fclip import read

W = 1710 * 0.408  # track width in px, as scan_clip.py
ROW = re.compile(r'reel err\s+(-?[\d.]+)\s+vel\s+(-?[\d.]+)\s+hold (\d)\s+t ([\d.]+)\s+fish ([\d.]+)\s+bar ([\d.]+)\s+w ([\d.]+)')

def reels_from_log(text):
    reels, cur = [], []
    for line in text.splitlines():
        m = ROW.search(line)
        if m:
            _, _, _, t, fish, bar, w = map(float, m.groups())
            if cur and (t - cur[-1][0] > 1.5 or t < cur[-1][0]): reels.append(cur); cur = []
            cur.append((t, bar / W, fish / W, w / W))
        elif "Reel ended" in line and cur: reels.append(cur); cur = []
    if cur: reels.append(cur)
    return [r for r in reels if len(r) > 60]

def held_intervals(events):
    iv, start = [], None
    for e in events:
        if e["s"] == "space down" and start is None: start = e["t"]
        elif e["s"] == "space up" and start is not None: iv.append((start, e["t"])); start = None
    if start is not None: iv.append((start, float("inf")))
    return iv

class Held:
    def __init__(self, iv):
        self.s = [a for a, _ in iv]; self.e = [b for _, b in iv]
        self.cum = [0.0]
        for a, b in iv: self.cum.append(self.cum[-1] + (b - a if b != float("inf") else 1e6))
    def total(self, t):  # held time accumulated up to t
        i = bisect.bisect_right(self.s, t) - 1
        if i < 0: return 0.0
        return self.cum[i] + min(t, self.e[i]) - self.s[i]

def slope(pts):  # least-squares slope of x over t
    n = len(pts); mt = sum(p[0] for p in pts) / n; mx = sum(p[1] for p in pts) / n
    d = sum((p[0] - mt) ** 2 for p in pts)
    return sum((p[0] - mt) * (p[1] - mx) for p in pts) / d if d else 0.0

def windows(reel, span=0.2, k=2):
    """(t0, t1, v0, v1, x0, x1) on contiguous, wall-free stretches; v from a 2k+1-frame slope."""
    out, n = [], len(reel)
    def ok(i, j): return all(reel[q + 1][0] - reel[q][0] < 0.05 for q in range(i, j))
    def wall(i, j): return any(r[1] - r[3] / 2 < 0.04 or r[1] + r[3] / 2 > 0.96 for r in reel[i:j + 1])
    i = k
    while i < n - k:
        j = i
        while j < n - k and reel[j][0] - reel[i][0] < span: j += 1
        if j >= n - k: break
        if ok(i - k, j + k) and not wall(i - k, j + k):
            v = lambda c: slope([(r[0], r[1]) for r in reel[c - k:c + k + 1]])
            out.append((reel[i][0], reel[j][0], v(i), v(j), reel[i][1], reel[j][1]))
        i += 3
    return out

def solve3(A, b):
    M = [row[:] + [b[i]] for i, row in enumerate(A)]
    for c in range(3):
        p = max(range(c, 3), key=lambda r: abs(M[r][c]))
        if abs(M[p][c]) < 1e-12: return None
        M[c], M[p] = M[p], M[c]
        for r in range(3):
            if r != c:
                f = M[r][c] / M[c][c]; M[r] = [x - f * y for x, y in zip(M[r], M[c])]
    return [M[i][3] / M[i][i] for i in range(3)]

def fit(wins, held, tau):
    A = [[0.0] * 3 for _ in range(3)]; b = [0.0] * 3; rows = []
    for t0, t1, v0, v1, x0, x1 in wins:
        H = held.total(t1 - tau) - held.total(t0 - tau); T = t1 - t0
        f = (H, -(T - H), -(x1 - x0)); y = v1 - v0; rows.append((f, y))
        for p in range(3):
            b[p] += f[p] * y
            for q in range(3): A[p][q] += f[p] * f[q]
    sol = solve3(A, b)
    if sol is None: return None
    sse = sum((y - sum(s * x for s, x in zip(sol, f))) ** 2 for f, y in rows)
    return sol, sse

def best_tau(wins, held, lo=0.0, hi=0.30, step=0.002):
    res, tau = [], lo
    while tau <= hi + 1e-9:
        r = fit(wins, held, tau)
        if r: res.append((tau, r[1], r[0]))
        tau += step
    if not res: return None
    i = min(range(len(res)), key=lambda q: res[q][1])
    tau, _, sol = res[i]
    if 0 < i < len(res) - 1:  # parabolic refinement
        (t0, s0, _), (t1, s1, _), (t2, s2, _) = res[i - 1], res[i], res[i + 1]
        d = s0 - 2 * s1 + s2
        if d > 0: tau = t1 + step * 0.5 * (s0 - s2) / d
    r = fit(wins, held, tau)
    return tau, (r[0] if r else sol), (r[1] if r else None), res

def analyse(reels, events):
    held = Held(held_intervals(events)); allw = []; per = []
    for r in reels:
        w = windows(r); allw += w
        bt = best_tau(w, held) if len(w) > 15 else None
        per.append(None if not bt else dict(windows=len(w), tau_ms=round(bt[0] * 1000, 1), push=round(bt[1][0], 2), pull=round(bt[1][1], 2), drag=round(bt[1][2], 2)))
    if len(allw) < 30: return per, None
    bt = best_tau(allw, held)
    boot = []
    random.seed(1)
    for _ in range(150):
        s = [random.choice(allw) for _ in allw]
        b = best_tau(s, held, max(0, bt[0] - 0.04), bt[0] + 0.04)
        if b: boot.append(b[0] * 1000)
    boot.sort(); q = lambda p: boot[int(p * (len(boot) - 1))] if boot else float("nan")
    sol = bt[1]
    curve = [(round(t * 1000), round(s / bt[2], 3)) for t, s, _ in bt[3] if round(t * 1000) % 20 == 0]
    pooled = dict(windows=len(allw), tau_ms=round(bt[0] * 1000, 1), tau_ms_p5_p50_p95=[round(q(.05), 1), round(q(.5), 1), round(q(.95), 1)],
                  push=round(sol[0], 3), pull=round(sol[1], 3), drag=round(sol[2], 3),
                  rms_resid=round((bt[2] / len(allw)) ** 0.5, 4), sse_vs_tau_ms_rel=curve)
    return per, pooled

if __name__ == "__main__":
    ap = argparse.ArgumentParser(); ap.add_argument("clip"); ap.add_argument("--replay"); ap.add_argument("--bin", default="./Fisch")
    a = ap.parse_args()
    if a.replay and os.path.exists(a.replay): text = open(a.replay, errors="replace").read()
    else:
        import tempfile, shutil
        dbg = tempfile.mkdtemp(prefix="physfit")  # FISCH_DEBUG is what makes the replay print the per-frame "reel err" rows (and it saves frames here)
        text = subprocess.run([a.bin, "--replay", a.clip, "--verbose"], capture_output=True, text=True, errors="replace", env=dict(os.environ, FISCH_DEBUG=dbg)).stdout
        shutil.rmtree(dbg, ignore_errors=True)
        if a.replay: open(a.replay, "w").write(text)
    _, _, events = read(a.clip)
    per, pooled = analyse(reels_from_log(text), events)
    print(json.dumps(dict(clip=os.path.basename(a.clip), per_reel=per, pooled=pooled), indent=1))
