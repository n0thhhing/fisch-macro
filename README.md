# Fisch macro

macOS macro that auto-fishes Roblox "Fisch": reads the reel bar, cast meter and shake prompts from the window capture and steers the reel.
Input automation only (screen capture in, keyboard/mouse out): see HOW-IT-WORKS.md.

```
Sources/          the macro (Swift), one file per area, built together by build.sh
  Capture.swift       window capture (ScreenCaptureKit)
  ReelDetection.swift bar / fish / red-zone readers
  ReelSteering.swift  reel controller, bar physics
  CastShake.swift     cast meter, shake and catch-banner detection
  Recording.swift     clock, .fclip recording, replay
  Input.swift         keys and mouse, background mode (flashFront)
  Route.swift         walking back to the spot, rejoin
  Unattended.swift    sleep, keep-awake, notifications
  main.swift          command line modes and the fishing loop
build.sh          ./build.sh [out]  -> Fisch.new (whole-module, signed); then --self-test, back up, rm+cp to install
Fisch             the installed binary (never build over it while it runs)
Start.command     run the macro, logging to logs/
restart-macro.sh  safe restart between reels (recording on/off via logs/norecord, background mode via logs/background)
overnight.sh      30-minute daemon: health, clip analysis, alerts      watchdog.sh  health / rejoin
gui/              FischMenu: floating glass HUD (gui/build.sh, open -g gui/FischMenu.app)
tools/            analysis scripts (analyze.py, scan_clip.py, verify.sh ...); tools/data/ = recorded fish paths for --sim-reel
docs/             HANDOFF.md (how it works)
backups/bin/      older binaries     backups/src/  older source snapshots (incl. the pre-split single file)
recordings/       .fclip clips (recordings/live is where the macro records)       logs/  logs, alerts, scans
route.json, server.json   local settings (git-ignored)
```

Hotkey: `=` starts/stops; in background mode (logs/background exists) it is Control+Option+=.
Modes: `./Fisch --self-test`, `--replay <clip>`, `--sim-reel <paths.json>`, `--compare-clip`, `--clip-export`, `--cast-clip`, `--obs-clip`, `--cross-check` (always as the first argument).
