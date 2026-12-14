import AppKit
import CoreGraphics
import ImageIO
import IOKit.pwr_mgt
import ScreenCaptureKit
import Vision
import VideoToolbox


// Built to keep running for hours: the Mac is kept awake while fishing, Roblox losing focus pauses and wins it back
// instead of stopping, a dead screen capture is restarted, and failed casts trigger recovery keypresses.
// --no-shakes: don't look for or press SHAKE buttons at all (the line is just cast and the reel is waited for).
// KNOWN ISSUE this works around: shake detection throws up false rings on busy scenery (a grassy hill at the end of the
// recorded route), see "Known issue: shake detection" in HANDOFF.md for what to fix.
let noShakes = CommandLine.arguments.contains("--no-shakes")
// --wander: now and then (every few seconds) steer the bar a little off the fish for about half a second, ending with the fish at or just
// past the bar's edge (never more than ~15% of the half-width beyond it), so the reel looks less mechanical. Skipped for narrow bars and while dodging red.
let wander = CommandLine.arguments.contains("--wander")
// --verbose: extra one-line logs for unattended runs (stage changes, cast hold/landing, per-reel summary, shake/stall events). Cheap: no
// per-frame output and no images saved, unlike FISCH_DEBUG.
let verbose = CommandLine.arguments.contains("--verbose")
// Prints a line and, under --verbose, repeats it timestamped as an `evt` line so the overnight analysis can place it in time.
func say(_ text: String) {
    print(text)
    vlog("evt " + text)
}
func vlog(_ text: @autoclosure () -> String) {
    guard verbose else { return }
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
    print("[v \(f.string(from: Date()))] \(text())")
}
let stallScale = Double(ProcessInfo.processInfo.environment["FISCH_STALL_SCALE"] ?? "") ?? 1 // test hook: shrinks the stall limits
let emptyLimit = Int(ProcessInfo.processInfo.environment["FISCH_EMPTY_LIMIT"] ?? "") ?? 8 // failed casts in a row before a recovery
nonisolated(unsafe) var sleepAssertions: [IOPMAssertionID] = []

func preventSleep(_ on: Bool) {
    for id in sleepAssertions { IOPMAssertionRelease(id) }
    sleepAssertions = []
    guard on else { return }
    for type in [kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionTypePreventUserIdleSystemSleep] {
        var id = IOPMAssertionID(0)
        if IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Fisch macro is fishing" as CFString, &id) == kIOReturnSuccess {
            sleepAssertions.append(id)
        }
    }
}

// A banner and a sound, so a stop in the middle of the night isn't silent.
func notify(_ text: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-e", "display notification \"\(text.replacingOccurrences(of: "\"", with: "'"))\" with title \"Fisch macro\" sound name \"Basso\""]
    try? process.run()
}

func residentMegabytes() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
}

func bringRobloxForward() {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    process.arguments = ["-b", "com.roblox.RobloxPlayer"]
    try? process.run()
}
