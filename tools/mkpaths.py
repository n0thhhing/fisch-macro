#!/usr/bin/env python3
"""mkpaths.py <out.json> <clip>... : replay clips and save each reel's fish path (for ./Fisch --sim-reel)."""
import json, os, re, subprocess, sys, tempfile, shutil
out = sys.argv[1]; W = 1710 * 0.408
rx = re.compile(r'reel err\s+(-?[\d.]+)\s+vel\s+(-?[\d.]+)\s+hold (\d)\s+t ([\d.]+)\s+fish ([\d.]+)\s+bar ([\d.]+)\s+w ([\d.]+)')
paths = []
for clip in sys.argv[2:]:
    tmp = tempfile.mkdtemp(); cur = []
    def flush():
        global cur
        if len(cur) > 30:
            t0 = cur[0][3]
            paths.append(dict(clip=os.path.basename(clip), t=[r[3] - t0 for r in cur], fish=[r[4] / W for r in cur], w=sum(r[6] for r in cur) / len(cur) / W))
        cur = []
    p = subprocess.Popen(["./Fisch", "--replay", clip, "--verbose"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=dict(os.environ, FISCH_DEBUG=tmp), text=True, errors="replace")
    for line in p.stdout:
        m = rx.search(line)
        if m:
            r = tuple(map(float, m.groups()))
            if cur and (r[3] - cur[-1][3] > 1.0 or r[3] < cur[-1][3]): flush()
            cur.append(r)
        elif "Reel ended" in line: flush()
        if len(os.listdir(tmp)) > 300:
            for f in os.listdir(tmp):
                try: os.remove(os.path.join(tmp, f))
                except OSError: pass
    flush(); p.wait(); shutil.rmtree(tmp, ignore_errors=True)
json.dump(paths, open(out, "w")); print(len(paths), "reels")
