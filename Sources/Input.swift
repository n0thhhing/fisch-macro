import AppKit
import CoreGraphics
import ImageIO
import IOKit.pwr_mgt
import ScreenCaptureKit
import Vision
import VideoToolbox


// Clicks must land on Roblox: always-on-top overlays (e.g. a floating chat window) would take focus and stop the macro.
func uncoveredPoint(in frame: CGRect, pid: pid_t) -> (point: CGPoint, covers: [CGRect]) {
    let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    // The list is front to back, so everything before Roblox's own window is on top of it.
    let above = windows.prefix { $0[kCGWindowOwnerPID as String] as? pid_t != pid }.compactMap { window -> (String, CGRect)? in
        guard let bounds = window[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary), rect.intersects(frame),
              (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              // Level 20+ is the Dock, menu bar and screen overlays, which let clicks through.
              (window[kCGWindowLayer as String] as? Int ?? 0) < 20 else { return nil }
        return (window[kCGWindowOwnerName as String] as? String ?? "another app", rect)
    }
    for (name, _) in above { print("Note: \(name) has a window over Roblox; shake buttons under it are clicked directly.") }
    let candidates = [(0.5, 0.5), (0.25, 0.5), (0.75, 0.5), (0.25, 0.75), (0.75, 0.75), (0.15, 0.6)]
    let points = candidates.map { CGPoint(x: frame.minX + frame.width * $0.0, y: frame.minY + frame.height * $0.1) }
    return (points.first { point in !above.contains { $0.1.contains(point) } } ?? points[0], above.map(\.1))
}

nonisolated(unsafe) var robloxWindowID: CGWindowID = 0

// FISCH_BACKGROUND=1 (logs/background): the macro leaves the Mac to you. Keys go straight to Roblox's process (they register while it is in the
// background), clicks and the focus guard are not needed for them, and the one thing that does need Roblox in front, a mouse press (the cast),
// brings it forward for ~0.3 s, presses, and hands focus and the cursor straight back. The release is posted to the process and works in the background.
let bgMode = ProcessInfo.processInfo.environment["FISCH_BACKGROUND"] == "1"
nonisolated(unsafe) var pendingGiveBack: (() -> Void)?

/// Blocks (up to `upTo` seconds) until you have not touched the keyboard, mouse or trackpad for `seconds`.
func waitForUserIdle(seconds: Double, upTo: Double) {
    let types: [CGEventType] = [.keyDown, .mouseMoved, .leftMouseDown, .scrollWheel, .rightMouseDown]
    let deadline = Date().addingTimeInterval(upTo)
    while Date() < deadline {
        let idle = types.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 99
        if idle >= seconds { return }
        usleep(100_000)
    }
}

/// Roblox forward for a moment; returns the call that gives focus and the cursor back.
func flashFront(_ pid: pid_t) -> () -> Void {
    let previous = NSWorkspace.shared.frontmostApplication
    let cursor = CGEvent(source: nil)?.location
    NSRunningApplication(processIdentifier: pid)?.activate()
    usleep(200_000)
    return {
        if let previous, previous.processIdentifier != pid { previous.activate() }
        usleep(40_000)
        if let cursor { CGWarpMouseCursorPosition(cursor) }
    }
}

func tagWindow(_ event: CGEvent?) {
    event?.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(robloxWindowID))
    event?.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(robloxWindowID))
    event?.setIntegerValueField(.mouseEventClickState, value: 1)
}

// Roblox UI navigation (toggled with \) puts a light-blue selection ring (~115,205,255) just outside the selected
// button. Enter then presses it, wherever it is on screen and whatever covers it.
func shakeSelected(_ image: CGImage, at centre: CGPoint) -> Bool {
    let r0 = Double(image.height) * 0.05 // ring radius ~52 px at 984 high; the selection band sits at ~1.05-1.35x
    let box = CGRect(x: centre.x - r0 * 1.6, y: centre.y - r0 * 1.6, width: r0 * 3.2, height: r0 * 3.2)
        .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height)).integral
    guard let crop = image.cropping(to: box) else { return false }
    let (w, h) = (crop.width, crop.height)
    var px = [UInt8](repeating: 0, count: w * h * 4)
    let drawn = px.withUnsafeMutableBytes { bytes -> Bool in
        guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    guard drawn else { return false }
    let (cx, cy) = (centre.x - box.minX, centre.y - box.minY)
    let hits = (0..<16).filter { k in
        let a = Double(k) * .pi / 8
        return stride(from: r0 * 0.95, through: r0 * 1.45, by: 1).contains { d in
            let (x, y) = (Int(cx + cos(a) * d), Int(cy + sin(a) * d))
            guard x >= 0, y >= 0, x < w, y < h else { return false }
            let i = (y * w + x) * 4
            let (r, g, b) = (Int(px[i]), Int(px[i + 1]), Int(px[i + 2]))
            return b > 200 && g > 150 && r < 170 && b - r > 70
        }
    }.count
    return hits >= 10
}

/// In background mode the stop/start hotkey is Control+Option+= (a bare = is typed in other apps).
func hotkeyModifiersDown() -> Bool {
    guard bgMode else { return true }
    let s = CGEventSourceStateID.combinedSessionState
    return (CGEventSource.keyState(s, key: 59) || CGEventSource.keyState(s, key: 62)) && (CGEventSource.keyState(s, key: 58) || CGEventSource.keyState(s, key: 61))
}

func pressKey(_ code: CGKeyCode, pid: pid_t) {
    if replayClock != nil { replayInput("key \(code)"); return }
    recordEvent("key \(code)")
    lastInputTime = Date()
    guard bgMode || NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        if bgMode { event?.postToPid(pid) } else { event?.post(tap: .cghidEventTap) }
        usleep(20_000)
    }
}

func click(at point: CGPoint, pid: pid_t, direct: Bool = false) async {
    if replayClock != nil { replayInput("click \(Int(point.x)) \(Int(point.y))"); return }
    recordEvent("click \(Int(point.x)) \(Int(point.y))")
    lastInputTime = Date()
    var giveBack: (() -> Void)?
    if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
        guard bgMode else { return }
        giveBack = flashFront(pid)
    }
    defer { giveBack?() }
    // Roblox reads input once per game frame, so move, press and release on separate frames.
    // `direct` sends the events to Roblox itself instead of the window under the cursor, for spots covered by
    // an always-on-top window (e.g. a floating chat window) that would otherwise take the click and the focus.
    func send(_ type: CGEventType) {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { return }
        event.flags = []
        if direct {
            // Tag the event with Roblox's window so it is handled as a click on that window, not dropped.
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(robloxWindowID))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(robloxWindowID))
            event.postToPid(pid)
        } else {
            event.post(tap: .cghidEventTap)
        }
    }
    if direct { CGWarpMouseCursorPosition(point) } // Roblox may read the cursor position itself
    send(.mouseMoved)
    try? await Task.sleep(for: .milliseconds(30))
    send(.leftMouseDown)
    try? await Task.sleep(for: .milliseconds(30))
    send(.leftMouseUp)
}

// Anti-idle: Roblox kicks after ~20 min without input. Every input the macro sends stamps this; if 4 minutes pass
// with none (macro stalled, stopped, or waiting at its prompt), a 1 px mouse nudge keeps the session alive.
nonisolated(unsafe) var lastInputTime = Date()

func startAntiIdle() {
    let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    timer.schedule(deadline: .now() + 30, repeating: 30)
    timer.setEventHandler {
        guard Date().timeIntervalSince(lastInputTime) >= 240, let here = CGEvent(source: nil)?.location else { return }
        // Nudge the real cursor 1 px and back (not in background mode: that cursor is yours).
        for point in (bgMode ? [] : [CGPoint(x: here.x + 1, y: here.y), here]) {
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
            usleep(50_000)
        }
        // And a jump (Space), but only into Roblox: in another app it would type a space.
        if let roblox = NSRunningApplication.runningApplications(withBundleIdentifier: "com.roblox.RobloxPlayer").first {
            pressKey(49, pid: roblox.processIdentifier) // does nothing unless Roblox is in front
        }
        lastInputTime = Date()
        print("Anti-idle: nudged the mouse and jumped.")
    }
    timer.resume()
    antiIdleTimer = timer
}
nonisolated(unsafe) var antiIdleTimer: DispatchSourceTimer?

func mouse(_ down: Bool, at point: CGPoint, pid: pid_t) {
    if replayClock != nil { replayInput(down ? "mouse down" : "mouse up"); return }
    recordEvent(down ? "mouse down" : "mouse up")
    lastInputTime = Date()
    let event = CGEvent(mouseEventSource: nil, mouseType: down ? .leftMouseDown : .leftMouseUp,
            mouseCursorPosition: point, mouseButton: .left)
    event?.flags = []
    if !down, let giveBack = pendingGiveBack { // the release of a press that brought Roblox forward: release, then hand focus back
        pendingGiveBack = nil
        tagWindow(event)
        event?.post(tap: .cghidEventTap); usleep(60_000)
        giveBack()
        return
    }
    if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
        event?.post(tap: .cghidEventTap)
    } else if bgMode && down {
        // Roblox cancels a held press when it loses focus, so it stays in front for the whole hold (~1 s) and gives focus back at the release.
        // The cast waits until you have been idle for a second (up to 6 s), so it never lands in the middle of your typing.
        waitForUserIdle(seconds: 1.0, upTo: 6)
        pendingGiveBack = flashFront(pid)
        tagWindow(event)
        let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)
        move?.post(tap: .cghidEventTap); usleep(60_000)
        event?.post(tap: .cghidEventTap)
    } else if !down {
        if let giveBack = pendingGiveBack {
            pendingGiveBack = nil
            tagWindow(event)
            event?.post(tap: .cghidEventTap); usleep(60_000)
            giveBack()
        } else {
            if bgMode { tagWindow(event) }
            event?.postToPid(pid)
        }
    }
}

func reelSpace(_ down: Bool, pid: pid_t) {
    let action = down ? "space down" : "space up"
    if replayClock != nil { replayInput(action); return }
    recordEvent(action)
    lastInputTime = Date()
    let event = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: down)
    event?.flags = []
    if bgMode {
        event?.postToPid(pid)
    } else if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
        event?.post(tap: .cghidEventTap)
    } else if !down {
        event?.postToPid(pid)
    }
}
