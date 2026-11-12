# Fisch macro: handoff

Project: `/Users/levi.napz/Projects/fisch-macro` (local git, no remote, never push). One Swift file, `Fisch.swift`
(~1700 lines), builds to the `Fisch` executable that `Start.command` runs. macOS only.
Build: `swiftc -O Fisch.swift -o /tmp/Fisch.new && /tmp/Fisch.new --self-test` (prints "Steering checks passed."),
then `rm Fisch && cp /tmp/Fisch.new Fisch` (never `cp` over a running binary: it gets SIGKILLed).

## What it does
Auto-fishes Roblox "Fisch": cast (hold the mouse, release at the top of a rising meter) -> click/Enter the SHAKE
buttons -> steer the reel minigame (hold/release the mouse to keep a bar under a fish marker) -> recast.
Captures the Roblox window with ScreenCaptureKit at 60 fps (1710x984 at 1x). Toggle with `=` inside Roblox.
Stages: `cast -> casting -> bite -> reel -> settle/casting`. `FISCH_DEBUG=<dir>` logs `  fill ...` and `  reel err ...`.

## Git history (all local)
- `63287b7` Baseline before detector changes
- `36f0f23` Removed the "10 empty casts in a row => stop" rule (it fired while the line was out)
- `30b45cb` Opt-in clip recording, offline replay (virtual clock, sends no input), clip export
Make later work in separate commits (state fixes, detector, tuning) so each can be reverted.

## Recording and replay (done, works)
```
FISCH_RECORD=recordings ./Fisch                          # records a .fclip per fishing session
./Fisch --record recordings 120                          # record 120 s with NO input sent (play by hand)
./Fisch --replay recordings/ancient-night-1.fclip        # replay offline; prints stage changes, "INPUT mouse down/up", clicks
./Fisch --clip-export recordings/X.fclip outdir [every]  # dump the stored crops as PNGs
```
- Clip format: JSON header line, then per frame a JSON line plus LZ4 crops (reel strip region always; cast region only
  around casts / when the reel reading is lost). `ClipWriter`/`ClipReader` in `Fisch.swift`.
- Replay uses `hostTime()`/`wallNow()` (virtual clock) instead of `CACurrentMediaTime()`/`Date()`. Shake buttons can't be
  re-detected (only crops are stored), so their results are stored as events `shake x y selected` and read back by `seeShake`.
- `recordings/` is gitignored (the clip is 2.6 GB). Real clip: `recordings/ancient-night-1.fclip` (151 s, Random Rod,
  dark "Ancient Isle", 14 casts, power-up boxes, shakes). Replay reproduced the live decisions.
- Frame age at reel decisions was median 8 ms, p95 14 ms live.

## Tracker implementation and replay results

The current build tracks the meter by cap, sides, and bottom, takes one observation
per meter per frame, and learns cast timing only after a matched landing. Reel
presence is tracked independently from the bar and fish readings. The controller
predicts for up to 100 ms without a trusted position, then releases and continues
looking. It needs at least four fresh absent observations spanning 200 ms before
ending the reel. The bar tracker uses local contrast across rows, a per-reel width
estimate, and the existing rod physics. If a distant candidate appears after
a gap, a second observation must confirm it before steering resumes.

Run from the project directory:

```sh
./Start.command --self-test
./Fisch --compare-clip recordings/ancient-night-1.fclip > /tmp/fisch-detectors.csv
./Fisch --replay recordings/ancient-night-1.fclip > /tmp/fisch-replay.log
./Fisch --record recordings 120
```

The comparison command runs the old and new reel detectors on the same frames
without tracking history and without sending input. The CSV reports the recorded
stage, normalized bar and fish positions and bar width, missing-reading status,
and detector runtime. Full replay exercises the state machine on a virtual clock.
It cannot measure what would have happened in Roblox in response to a changed input.

**Synthetic checks passed.** These cover same-frame meter climbs, reel geometry
over two backgrounds, visible track with unreadable fish, absent track, and a
resized narrow bar. Existing steering and physics checks also passed.

**Recorded footage.** The one available clip is 151.8 seconds of Random Rod at
Ancient Isle at night. The comparison covers all 6,281 frames. The baseline for
full replay is the source at `b2ab003` because the original `63287b7` predates
the replay command.

| Metric | Baseline | Updated |
| --- | ---: | ---: |
| Independent detector readings in 2,916 frames recorded during reel | 2,709 | 2,636 |
| Independent detector readings in 3,365 frames recorded outside reel | 35 | 22 |
| Detector runtime, p95 | 0.24 ms | 0.36 ms |
| Full replay steering decisions | 2,691 | 2,686 |
| Full replay decision frame age, median / p95 | 12 / 20 ms | 12 / 20 ms |
| Full replay reel starts / ends | 8 / 9 | 8 / 8 |

Recorded stage labels came from the original macro and include transition
frames. The counts show coverage and decision changes. Frame-by-frame position
and transition labels would be needed to report false detections, early
releases, or reacquisition latency as accuracy metrics. The updated replay had
six meter-based releases and two fallback releases. The baseline reported two
landings at 5–6% after releasing at 90–92%. The updated replay did not confirm
a landing, so its learned-clock fallback did not activate on this clip.

**Live validation still needed.** Record bright scenery and moving occlusions,
a stepped Plastic rod, a smooth Artisan rod, and a resize during a reel. Include
clean footage for each and reserve clips for verification. Check for correct
landing matches and learned timing, time to reacquire after an occlusion, and
the effect of UI scale changes. A fully obscured track can be indistinguishable
from a disappeared track in captured pixels.

## Original tracker brief
Goal: keep tracking when scenery moves behind the translucent reel bar / fish marker / cast meter; know when a reading
is unreliable; recover fast. Prefer NOT sending a wrong input over returning a position on every frame.

### 1. Cast meter requirements
In the `casting` stage, each `castFills` candidate is appended to a track's `readings` every loop pass; the code
guards with `frame.time > meterFrame`, but verify that one track gets at most one reading per unique frame and that
`meterClimbs` can't be satisfied by several values from one frame. Add a regression check in `--self-test`.
Track the meter as one object (cap + parallel sides + bottom, fill measured over several interior columns, agree
across columns), keep identity while it changes, sanity-check a sudden near-full jump (previous fill, elapsed time),
keep stepped (Plastic: +9% steps, release on the top step >= 0.94) and smooth (Artisan, ~3%/frame, release predictively:
`fill + rate*releaseLag >= 0.955`) meters working. Learn `releaseLag` and `fillTimes` only from clean casts with a
correctly matched landing. Keep the learned-clock fallback when the meter is hidden and the 3.5 s "nothing happened,
recast" retry.

### 2. Reel state requirements
- Separate: reliable reading / track visible but position unreadable / track confirmed gone. Currently `sample()` returns
  nil for all, and `stage == "reel" && now - lastSeen > 0.25` ends the reel and starts holding for a cast.
  Losing the fish or bar reading must NOT end the reel or start a cast. Only a fresh frame showing the track gone,
  for N consecutive fresh frames, ends it.
- Use only fresh frames for reel start/end (stale frame = capture problem, not a decision).
- Mouse policy while unreadable: predict only within a short bounded horizon, then release (never hold indefinitely,
  never cast by accident), keep searching.
- Only trusted readings may update history, bar width, rod physics (`fitBarPhysics`) and `reelTrim`.

### 3. Replace longest-bright-run reel detection (`steering`, `reelReading`, `sample`, `fishIcon`)
Measured on the real clip (1710x984, reel crop x 462..1248, y 757..885, strip 786 px wide):
- Track: dark rail ~13 px tall at strip y ~ 82..108 in the crop, ends at x~48 and x~740 with small triangular end caps
  outside it. Track is see-through (brightness 2..50 over dark ground, up to ~70 over bright scenery).
- Bar: solid white (>= 231) or dim (~183 when the fish is outside, brownish ~76,66,55 on some states), ~36 px tall,
  with 1 px lighter/darker edge rows. Width varies a lot (20 px to 540 px) with the rod's Control stat. Contains arrow
  icons (black) that cover only some rows; power-up boxes (dark square, saturated symbol) can sit on it.
- Fish marker: a 4-6 px wide vertical line, black (0..2) on Random Rod, blue-grey (~66,78,99) on others, spanning
  the whole track height and a few px beyond. Fish icon: light-grey fish (~165..200 neutral) about 50 x 60 px, centred
  within ~2 px of the marker, in the band above the track (y ~ 29..69 in the crop).
- Plan: find the track by rails/end caps/consistent height near the expected position (expected position = search start,
  reacquire after window size/UI scale changes); score "track present" independently of bar and fish. Find left/right
  bar edges by local contrast, voting across rows; handle bars touching the ends and boxes. Learn bar width per reel
  from clean frames, predict the next position from trusted history + rod physics (`predictReel`, `BarPhysics`) + input
  history, widen the search as uncertainty grows, require fresh visual confirmation for distant candidates. Score marker
  (vertical support) and icon (shape + alignment) independently; resolve disagreement by motion history. Allow real
  fast fish movement.
- Keep working: `reelDuty` (duty-cycle controller), `predictReel`, `fitBarPhysics`, `sentInputs` handling.

### 4. Tuning and verification
Compare baseline vs new on clips: clean, moving scenery, bright/dark backgrounds, catch popups, power-ups, brief and long
occlusions, window size/scale changes, fast fish, several rod widths, both cast-meter types. Metrics: false reel
starts/ends, accepted wrong positions, early releases, time to reacquire, valid readings rejected, detector runtime,
frame age at decision. Tune on some clips, hold out others. Report synthetic and real results separately. Need more real
clips: bright backgrounds, a stepped meter rod (Plastic), an Artisan rod, window resize, long occlusion. Baseline binary:
`git show 63287b7:Fisch.swift > /tmp/baseline.swift && swiftc -O /tmp/baseline.swift -o /tmp/Fisch.baseline`.
Final: rebuild `Fisch`, check `./Start.command` launches it, `--self-test` passes, list what still needs live testing.

## Gotchas (learned the hard way)
- Direct `postToPid` clicks do not register in Roblox; the macro presses SHAKE via Roblox UI navigation (`\` toggles it,
  Enter presses the selected button, only sent when the light-blue selection ring is visible) and falls back to clicks.
- Always-on-top floating windows over Roblox steal clicks and focus; the macro stops if Roblox loses focus.
- Two copies of `Fisch` running at once fight over `=` and the mouse. Check `pgrep -lx Fisch` first.
- The cast meter is see-through, so bright backgrounds fade its green cap; catch celebrations (XP bar, level number) look like
  meters for a frame. Region for the cast meter starts below 28% of window height.
- Live tests: use the user's open Roblox only if told; tell them to keep hands off; keep runs short; don't leave a macro running.
- BSD `sed` mangles multi-line inserts: use python for edits. Swift: avoid exclusivity violations on `sentInputs`.
- Anti-idle (mouse nudge + jump after 240 s of no input) and the `=` toggle already exist; don't remove them.
