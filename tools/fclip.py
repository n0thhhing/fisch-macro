#!/usr/bin/env python3
"""Fast .fclip reader shared by the analysis tools. Skips the LZ4 crops, so a 2 GB clip indexes in seconds.
Format (see ClipWriter in Sources/Recording.swift): JSON lines; a "f" line is followed by the crops' bytes (sum of rect[4]).
  from fclip import read; hdr, frames, events = read(path)
  frames: [{t, stage, age, rects}], events: [{t, s}] (key N / mouse down|up / click x y / stage X), times in capture seconds."""
import json, mmap, sys

def read(path):
    hdr, frames, events = {}, [], []
    with open(path, "rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as m:
        at, n = 0, len(m)
        while at < n:
            end = m.find(b"\n", at)
            if end < 0: break
            try: o = json.loads(m[at:end])
            except ValueError: break  # truncated tail of a clip still being written
            at = end + 1
            k = o.get("k")
            if k == "h": hdr = {x: o[x] for x in ("w", "h")}
            elif k == "e": events.append({"t": o["t"], "s": o["s"]})
            elif k == "f":
                frames.append({"t": o["t"], "stage": o.get("stage", ""), "age": o.get("age", 0), "rects": [r[:4] for r in o["rects"]]})
                at += sum(r[4] for r in o["rects"])
    return hdr, frames, events

if __name__ == "__main__":
    h, fr, ev = read(sys.argv[1])
    print(h, len(fr), "frames", len(ev), "events")
    print("stages:", sorted({f["stage"] for f in fr}))
    print("first events:", ev[:12])
