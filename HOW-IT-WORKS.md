# How this works

This is an input-automation macro for the Roblox game Fisch, running on macOS. It plays the fishing
minigame by looking at the screen and pressing keys / clicking the mouse, the same way a person would.
It never touches the Roblox client, its memory, its files or its network traffic. Whether input automation counts as against the rules is a separate question, but it isn't an exploit in the injection sense.

## What it does

- **Sees the game only through screen capture.** Frames come from Apple's ScreenCaptureKit, the same API
  screen recorders use (`Sources/Capture.swift`). It reads pixel colours to find the reel bar, the fish
  and the on-screen buttons (`Sources/ReelDetection.swift`, `Sources/CastShake.swift`).
- **Acts only through normal keyboard and mouse events.** It creates standard macOS input events
  (`CGEvent`) and sends them to the Roblox window (`Sources/Input.swift`; the route replay in
  `Sources/Route.swift` sends recorded key presses, mouse moves and scrolls the same way). Roblox receives exactly what
  it would receive from a physical keyboard and mouse.
- **Plays the reel by steering the bar**, holding and releasing the mouse button to keep the bar over the
  fish (`Sources/ReelSteering.swift`).
- **Can run unattended.** It includes anti-idle input, rejoining the game through Roblox's own
  `roblox://` deep links and walking a recorded route back to the fishing spot (`Sources/Route.swift`),
  plus shell scripts that restart it if it stops (`overnight.sh`, `watchdog.sh`).

## What it does not do

- **No memory access.** No reading or writing of the Roblox process memory, and no `task_for_pid`,
  `mach_vm_*` or debugger attach.
- **No code injection.** No DLL or dylib injection, and no Lua or scripts run inside the game. An executor can be open separately; this never talks to one.
- **No client modification.** The Roblox app and its files are never changed.
- **No network tampering.** It doesn't intercept, read or send game traffic. Its only network call is an HTTP
  `HEAD` request to `https://www.roblox.com` to check the internet is up before rejoining
  (`Sources/Route.swift`, `internetReachable`).
- **Nothing beyond normal input.** It can only do what a player can do with a keyboard and mouse.
  It sees only what is on screen, and it has no teleports, speed changes or other game changes.

## How to check

Everything is in `Sources/`. Searching it for `task_for_pid`, `mach_vm`, `vm_read`, `ptrace`, `dlopen`
or `inject` finds nothing. The only places it sends input are the `CGEvent` calls in `Sources/Input.swift` and `Sources/Route.swift`.
