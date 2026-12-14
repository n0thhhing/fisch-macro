#!/usr/bin/env python3
"""Cut a time window out of a .fclip without decoding it: clipcut.py in.fclip out.fclip START_S END_S (seconds from the clip's start).
Format: JSON lines ('h' header, 'e' events, 'f' frame header followed by the sum of its rects' byte counts)."""
import sys, json, mmap

def main():
    src, dst, a, b = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4])
    with open(src, "rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as m, open(dst, "wb") as out:
        pos, n, t0, header = 0, len(m), None, None
        wrote = 0
        while pos < n:
            end = m.find(b"\n", pos)
            if end < 0: break
            line = m[pos:end]
            try: rec = json.loads(line)
            except Exception: break  # truncated tail of a clip that was still being written
            size = sum(r[4] for r in rec["rects"]) if rec.get("k") == "f" else 0
            nxt = end + 1 + size
            if nxt > n: break
            k = rec.get("k")
            if k == "h":
                header = m[pos:end + 1]
            elif k in ("f", "e"):
                t = rec["t"]
                if t0 is None and k == "f": t0 = t
                if t0 is not None and a <= t - t0 <= b:
                    if wrote == 0 and header: out.write(header)
                    out.write(m[pos:nxt]); wrote += 1
            if t0 is not None and k in ("f", "e") and rec["t"] - t0 > b: break
            pos = nxt
    print(f"cut {dst}: {wrote} records")

main()
