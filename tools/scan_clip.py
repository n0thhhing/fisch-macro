#!/usr/bin/env python3
"""Replay one clip and list every episode where the fish left the bar, with a cause guess.
usage: scan_clip.py <clip> [binary]   -> one JSON line on stdout: {"clip", "reels":[{start,len,frames,out_frames,episodes:[...]}]}"""
import json, os, re, subprocess, sys, tempfile, shutil
clip = sys.argv[1]; exe = sys.argv[2] if len(sys.argv) > 2 else "./Fisch"
tmp = tempfile.mkdtemp(prefix="scan")
env = dict(os.environ, FISCH_DEBUG=tmp)
p = subprocess.Popen([exe, "--replay", clip, "--verbose"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env, text=True, errors="replace")
rx = re.compile(r'reel err\s+(-?[\d.]+)\s+vel\s+(-?[\d.]+)\s+hold (\d)\s+t ([\d.]+)\s+fish ([\d.]+)\s+bar ([\d.]+)\s+w ([\d.]+)')
W = 1710 * 0.408
reels = []; cur = []
def close_reel():
    global cur
    if len(cur) < 5: cur = []; return
    eps = []; i = 0; n = len(cur)
    while i < n:
        err, vel, hold, t, fish, bar, w = cur[i]
        if abs(err) > w / 2:
            j = i
            while j + 1 < n and abs(cur[j + 1][0]) > cur[j + 1][6] / 2 and cur[j + 1][3] - cur[j][3] < 0.1: j += 1
            dur = cur[j][3] - t + 0.017
            if dur >= 0.05 and not (j == n - 1 and False):
                # context
                prev = [r for r in cur[max(0, i - 30):i]]
                gap = max([b[3] - a[3] for a, b in zip(cur[max(0, i - 40):i], cur[max(0, i - 39):i + 1])] or [0])
                fs = [(r[3], r[4]) for r in cur[max(0, i - 15):i + 1]]
                fspeed = abs(fs[-1][1] - fs[0][1]) / W / max(1e-3, fs[-1][0] - fs[0][0]) if len(fs) > 1 else 0
                bn = bar / W; hw = w / W / 2
                wall = bn - hw < 0.04 or bn + hw > 0.96
                worst = max(abs(r[0]) for r in cur[i:j + 1]) / W
                cause = "blind" if gap > 0.1 else "dash" if fspeed > 0.9 else "wall" if wall else "tracking"
                eps.append(dict(t=round(t - cur[0][3], 2), dur=round(dur, 2), worst=round(worst, 2), fspeed=round(fspeed, 2), gap=round(gap, 2), cause=cause,
                                at_end=(j >= n - 3)))
            i = j + 1
        else: i += 1
    out = sum(1 for r in cur if abs(r[0]) > r[6] / 2)
    reels.append(dict(start=round(cur[0][3], 1), len=round(cur[-1][3] - cur[0][3], 1), frames=len(cur), out=out, eps=eps)); cur = []
last = None
for line in p.stdout:
    m = rx.search(line)
    if m:
        r = tuple(map(float, m.groups()))
        if cur and (r[3] - cur[-1][3] > 1.5 or r[3] < cur[-1][3]): close_reel()
        cur.append(r)
    elif "Reel ended" in line: close_reel()
    if len(os.listdir(tmp)) > 400:
        for f in os.listdir(tmp):
            try: os.remove(os.path.join(tmp, f))
            except OSError: pass
close_reel(); p.wait(); shutil.rmtree(tmp, ignore_errors=True)
print(json.dumps(dict(clip=os.path.basename(clip), reels=reels)))
