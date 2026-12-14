import AppKit
import CoreGraphics
import ImageIO
import IOKit.pwr_mgt
import ScreenCaptureKit
import Vision
import VideoToolbox


// The meter rises in steps of ~9% (…, 82, 90, 97%) and PERFECT is only the top step; the one below gives
// Amazing. A full meter reads ~0.95-0.97 (the cap and the gap under it never fill), so release on the top step.
let castTarget = 0.94

// A real cast meter climbs: at least 3 readings, a rise of 10%+, and mostly rising up to its highest point.
func meterClimbs(_ readings: [(value: Double, time: Double)]) -> Bool {
    let values = readings.map(\.value)
    guard values.count >= 3, zip(readings, readings.dropFirst()).allSatisfy({ $0.time < $1.time }),
          let top = values.indices.max(by: { values[$0] < values[$1] }),
          values[top] - (values.min() ?? 0) >= 0.1, top >= 2 else { return false }
    let steps = Array(zip(values[..<top], values[1...top]))
    return steps.filter { $1 > $0 }.count * 10 >= steps.count * 6
}

// Cast meter: thin bar beside the character with a green cap on top, white fill rising from the bottom,
// and a black outline. Measured from the bar itself, so camera angle and window size don't matter.
func castFill(_ image: CGImage) -> Double? { castFills(image).first?.fill }

// Every meter-like candidate in the frame (top to bottom). Catch-celebration graphics (XP bar, level number,
// weapon glow) can look like a meter in a single frame and sit above the real one, so the caster follows each
// candidate over time and locks onto the one whose fill actually rises.
struct CastMeter {
    let x: Int, y: Int, bottom: Int
    let fill: Double

    func distance(to other: CastMeter, scale: Int) -> Int? {
        let (dx, dy, db) = (abs(x - other.x), abs(y - other.y), abs(bottom - other.bottom))
        guard max(dx, dy, db) <= max(4, scale / 100) else { return nil }
        return dx + dy + db
    }
}

func castFills(_ image: CGImage) -> [CastMeter] {
    // Starts below the catch popup (XP bar and level number at ~21-27% of the height, which animate and "climb");
    // the meter's top has been at 33-48% in every recording.
    let region = CGRect(x: Int(Double(image.width) * 0.35), y: Int(Double(image.height) * 0.28),
                        width: Int(Double(image.width) * 0.40), height: Int(Double(image.height) * 0.57))
    guard let crop = image.cropping(to: region) else { return [] }
    var columns: [CastMeter] = []
    let (w, h) = (crop.width, crop.height)
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let maxLength = image.height * 2 / 5
    return pixels.withUnsafeMutableBytes { bytes in
        guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return [] }
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let i = (y * w + x) * 4
            return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
        }
        // The meter is see-through: over bright sky its cap fades to ~(92,123,85) and its track to ~(74,80,96).
        func green(_ x: Int, _ y: Int) -> Bool { let (r, g, b) = rgb(x, y); return g > 100 && g - r > 20 && g - b > 25 }
        // Fill is white with a moving gray shine band (down to ~130); the empty track is below 60.
        func white(_ x: Int, _ y: Int) -> Bool { let (r, g, b) = rgb(x, y); return min(r, g, b) > 110 && max(r, g, b) - min(r, g, b) < 30 }
        for y in 0..<h {
            for x in 2..<max(2, w - 2) where green(x, y) && (y == 0 || !green(x, y - 1)) {
                guard green(x - 1, y) || green(x + 1, y) else { continue }
                // The cap is only as wide as the bar (~8 px at 1x); wider green is scenery like fish-zone stripes.
                var (left, right) = (x, x)
                while left > 0, green(left - 1, y) { left -= 1 }
                while right < w - 1, green(right + 1, y) { right += 1 }
                guard right - left + 1 <= max(12, image.height / 60) else { continue }
                // Walk down the column: green cap, dark empty track, white fill, black outline.
                var row = y
                while row < h, green(x, row) { row += 1 }
                // The fill is the white run that ends on the bar's dark bottom outline.
                let start = row + max(2, h / 400) // the cap blends into the track over a row or two
                var (fillTop, bottom, runTop) = (-1, -1, -1)
                var r = start
                while r < h - 1, r - y <= maxLength {
                    if white(x, r) {
                        if runTop < 0 { runTop = r }
                    } else {
                        // Longest such run: small white bits under the bar (the character) can also end on dark.
                        // The bottom outline is see-through too (~118 over bright sky), so "clearly darker" is enough.
                        // Over very bright sky the outline vanishes into it; then the white fill itself ending in colour is the edge.
                        func edge(_ yy: Int) -> Bool {
                            guard yy < h else { return false }
                            let (a, b, c) = rgb(x, yy), (pa, pb, pc) = rgb(x, r - 1)
                            return max(a, b, c) < 125 || min(a, b, c) + 45 < min(pa, pb, pc)
                        }
                        if runTop >= 0, r - runTop > bottom - fillTop, edge(r) || edge(r + 1) || edge(r + 2) { (fillTop, bottom) = (runTop, r) }
                        runTop = -1
                    }
                    r += 1
                }
                // The bar is ~21% of the window tall.
                // Under ~6% is useless for timing and is what scenery slivers (green labels, weapon glow) produce.
                guard bottom - fillTop >= max(3, (bottom - y) / 16), fillTop >= start, bottom - y >= image.height / 18 else { continue }
                // Above the fill is the empty track: mostly darker than the fill (see-through, with stray effects
                // like smoke drifting over it). Scenery in between means this isn't the meter.
                let trackRows = start..<fillTop
                // Over bright blue sky the empty track is still ~(78,107,155): dark in its weakest channel, not in its strongest.
                let trackish = trackRows.filter { let (r, g, b) = rgb(x, $0); return (max(r, g, b) < 140 || min(r, g, b) < 100) && !white(x, $0) }.count
                guard trackish * 10 >= trackRows.count * 7 else { continue }
                // The fill is a narrow, straight vertical strip with the bar's outline on both sides, checked at three
                // heights: white scenery is wider and glows (e.g. a weapon) run diagonally.
                let reach = max(14, h / 60)
                func strip(at row: Int) -> Bool {
                    guard white(x, row) else { return false }
                    // Relative to the fill: over bright sky the see-through outline is still ~45+ darker than the fill.
                    let fillLow = { let (a, b, c) = rgb(x, row); return min(a, b, c) }()
                    func edge(_ step: Int) -> Bool {
                        var k = 1
                        while k <= reach, x + step * k > 0, x + step * k < w - 1,
                              { let (a, b, c) = rgb(x + step * k, row); return min(a, b, c) >= fillLow - 45 }() { k += 1 }
                        return k <= reach
                    }
                    return edge(-1) && edge(1)
                }
                let quarter = (bottom - fillTop) / 4
                guard strip(at: fillTop + quarter), strip(at: (fillTop + bottom) / 2), strip(at: bottom - 1 - quarter) else { continue }
                let (ax, ay) = (x + Int(region.minX), y + Int(region.minY))
                columns.append(CastMeter(x: ax, y: ay, bottom: bottom + Int(region.minY),
                                         fill: Double(bottom - fillTop) / Double(bottom - y)))
            }
        }
        var found: [CastMeter] = []
        let agreement = max(2, image.height / 300)
        for column in columns {
            let peers = columns.filter {
                abs($0.x - column.x) <= max(3, image.height / 170) &&
                abs($0.y - column.y) <= agreement && abs($0.bottom - column.bottom) <= agreement &&
                abs($0.fill - column.fill) <= 0.025
            }.sorted { $0.x < $1.x }
            guard Set(peers.map(\.x)).count >= 3 else { continue }
            let centre = peers[peers.count / 2]
            if !found.contains(where: { $0.distance(to: centre, scale: image.height) != nil }) {
                found.append(centre)
            }
        }
        return found
    }
}

// Finds the SHAKE button: a thin white ring with a dark rim just outside it and white "SHAKE" text in the middle.
// The disk itself is see-through, so it is matched by ring and text only, whatever is behind it.
func shakeButton(_ image: CGImage) -> CGPoint? {
    let (w, h) = (image.width, image.height)
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    return pixels.withUnsafeMutableBytes { bytes -> CGPoint? in
        guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        // Per pixel: darkest and brightest channel, plus whether it's a light neutral (ring, text).
        // The ring blurs to ~117 at 1x at night; over bright sand the see-through rim reaches ~95,
        // so the ring is told apart by contrast (30+ brighter than the rim) rather than a fixed cutoff.
        var lo = [UInt8](repeating: 0, count: w * h), hi = lo, mean = lo
        var light = [Bool](repeating: false, count: w * h)
        for i in 0..<(w * h) {
            let (r, g, b) = (bytes[i * 4], bytes[i * 4 + 1], bytes[i * 4 + 2])
            (lo[i], hi[i]) = (min(r, g, b), max(r, g, b))
            mean[i] = UInt8((Int(r) + Int(g) + Int(b)) / 3)
            light[i] = lo[i] > 80 && hi[i] - lo[i] < 60 // the thin ring picks up colour from red/orange scenes (~159,126,112)
        }
        // Ring radius is ~5.3% of window height; allow for other UI scales.
        let (rMin, rMax) = (max(6, h * 35 / 1000), max(10, h * 75 / 1000))
        let rim = max(2, rMax / 8)
        let thin = max(3, h / 300) // ring thickness allowance: ~1-2 px at 1x, more on retina captures
        let directions = (0..<24).map { (cos(Double($0) * .pi / 12), sin(Double($0) * .pi / 12)) }
        var best: (center: CGPoint, hits: Int)?
        // Skip Roblox's top bar (round menu buttons) and the hotbar: real shakes appeared at 18-82% of the height.
        for cy in stride(from: max(rMax + rim, h / 10), to: min(h - rMax - rim, h * 9 / 10), by: max(2, rMin / 4)) {
            for cx in stride(from: rMax + rim, to: w - rMax - rim, by: max(2, rMin / 4)) {
                // The weather/time icons beside the level and money counters (bottom right) are small rings too; real shakes
                // were never seen in that corner, and a false one makes the macro think the line is out when it never cast.
                if cx > w * 80 / 100, cy > h * 80 / 100 { continue }
                // Every light pixel with a clearly darker pixel just outside it is a ring candidate.
                var candidates: [[Int]] = []
                var misses = 0
                for (dx, dy) in directions {
                    func at(_ d: Int) -> Int { (cy + Int(dy * Double(d))) * w + cx + Int(dx * Double(d)) }
                    let found = (rMin...rMax).filter { d in
                        let i = at(d)
                        // Average brightness, so tinted scenes work: over lava the rim is ~(84,26,0), the ring ~(159,126,112).
                        func darker(_ o: Int) -> Bool { hi[o] < 130 && Int(mean[o]) + 40 < Int(mean[i]) }
                        // The ring is a thin line with dark on both sides: the rim outside and the disk inside.
                        // Thick bright bands (zone stripes, sand) don't have dark right behind them.
                        return light[i] && (d + 1...d + rim).contains { darker(at($0)) }
                            && (max(rMin, d - thin)...d).contains { darker(at($0)) }
                    }
                    if found.isEmpty { misses += 1; if misses > 6 { break } }
                    candidates.append(found)
                }
                guard misses <= 6 else { continue }
                // The ring is the one radius most directions agree on; text, sparkles and textured ground don't.
                // Grid centres are up to ~0.7 step off the true centre, so ring distances vary by that much.
                let slack = max(3, rMin / 4 * 3 / 4 + 2)
                guard let ringRadius = (rMin...rMax).max(by: { a, b in
                    candidates.filter { $0.contains { abs($0 - a) <= slack } }.count < candidates.filter { $0.contains { abs($0 - b) <= slack } }.count
                }) else { continue }
                var hits: [(Double, Double)] = []
                for ((dx, dy), found) in zip(directions, candidates) {
                    guard let d = found.min(by: { abs($0 - ringRadius) < abs($1 - ringRadius) }), abs(d - ringRadius) <= slack else { continue }
                    hits.append((Double(cx) + dx * Double(d), Double(cy) + dy * Double(d)))
                }
                guard hits.count >= 18, hits.count > best?.hits ?? 0 else { continue }
                // Refine to the middle of the ring hits.
                let center = CGPoint(x: hits.map(\.0).reduce(0, +) / Double(hits.count),
                                     y: hits.map(\.1).reduce(0, +) / Double(hits.count))
                let radius = hits.map { hypot($0.0 - center.x, $0.1 - center.y) }.reduce(0, +) / Double(hits.count)
                // A real ring is round: most hits sit at the same distance (stripes and edges don't).
                let round = hits.filter { abs(hypot($0.0 - center.x, $0.1 - center.y) - radius) < radius * 0.12 }.count
                // The disk darkens whatever is behind it, above and below the text.
                let inside = (0..<16).filter { k in
                    let angle = Double(k) * .pi / 8
                    guard abs(sin(angle)) > 0.5 else { return false }
                    let (x, y) = (Int(center.x + cos(angle) * radius * 0.55), Int(center.y + sin(angle) * radius * 0.55))
                    let i = (y * w + x) * 4
                    return max(bytes[i], bytes[i + 1], bytes[i + 2]) < 120
                }.count
                guard round >= 16, inside >= 8 else { continue } // 10 samples lie off the text band
                let (tx, ty) = (Int(radius * 0.6), max(1, Int(radius * 0.12)))
                var text = 0
                for y in (Int(center.y) - ty)...(Int(center.y) + ty) {
                    for x in (Int(center.x) - tx)...(Int(center.x) + tx) where light[y * w + x] { text += 1 }
                }
                if text * 25 >= (2 * tx + 1) * (2 * ty + 1) { best = (center, hits.count) } // text covers >= 4%
            }
        }
        return best?.center
    }
}

// Finds a harpoon gun's PULL! button: an opaque dark disk (brown or charcoal) inside a solid ring (orange, grey, or yellow/blue
// while hovered) with bright "PULL!" text across the middle. Unlike SHAKE the disk is opaque, so it is matched by a dark, even
// disk + a brighter ring all the way round + bright text. Works on a ~400 px tall copy for speed.
func pullButton(_ image: CGImage) -> CGPoint? {
    let f = max(1, image.height / 400)
    let (w, h) = (image.width / f, image.height / f)
    var px = [UInt8](repeating: 0, count: w * h * 4)
    let drawn = px.withUnsafeMutableBytes { bytes -> Bool in
        guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    guard drawn else { return nil }
    var lum = [Int](repeating: 0, count: w * h), top = lum
    for i in 0..<(w * h) {
        let (r, g, b) = (Int(px[i * 4]), Int(px[i * 4 + 1]), Int(px[i * 4 + 2]))
        lum[i] = (r + g + b) / 3; top[i] = max(r, g, b)
    }
    let angles = (0..<12).map { (cos(Double($0) * .pi / 6), sin(Double($0) * .pi / 6)) }
    let fine = (0..<24).map { (cos(Double($0) * .pi / 12), sin(Double($0) * .pi / 12)) }
    // Buttons measured ~5.8% of the height in radius; allow other UI scales.
    let (rMin, rMax) = (max(8, h * 35 / 1000), max(12, h * 80 / 1000))
    // Integral image of bright pixels (text is cream or white, >= 150), so the text test is O(1) and runs first.
    var sat = [Int](repeating: 0, count: (w + 1) * (h + 1))
    for y in 0..<h { var row = 0; for x in 0..<w { row += lum[y * w + x] >= 150 ? 1 : 0; sat[(y + 1) * (w + 1) + x + 1] = sat[y * (w + 1) + x + 1] + row } }
    func brightIn(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> Int { // inclusive box
        sat[(y1 + 1) * (w + 1) + x1 + 1] - sat[y0 * (w + 1) + x1 + 1] - sat[(y1 + 1) * (w + 1) + x0] + sat[y0 * (w + 1) + x0]
    }
    func at(_ cx: Int, _ cy: Int, _ a: (Double, Double), _ d: Double) -> Int { lum[(cy + Int(a.1 * d)) * w + cx + Int(a.0 * d)] }
    var best: (p: CGPoint, score: Int)?
    // Not over the hotbar (bottom ~13%): its dark slots with light borders and labels are the closest look-alike, and clicking
    // one would equip something. PULL! buttons were seen at 25-75% of the height.
    for cy in stride(from: rMax + 3, to: min(h - rMax - 3, h * 87 / 100), by: 2) {
        for cx in stride(from: rMax + 3, to: w - rMax - 3, by: 2) {
            radii: for r in rMin...rMax {
                // The text: a good share of bright pixels across the middle.
                let (tx, ty) = (r * 55 / 100, max(1, r * 15 / 100))
                let bright = brightIn(cx - tx, cy - ty, cx + tx, cy + ty)
                guard bright * 14 >= (2 * tx + 1) * (2 * ty + 1) else { continue }
                let disk = angles.map { at(cx, cy, $0, Double(r) * 0.8) }
                guard let lo = disk.min(), let hi = disk.max(), hi < 100, hi - lo < 35 else { continue }
                let base = disk.reduce(0, +) / disk.count
                // The ring: brighter than the disk in every direction (best of r-2...r+2 for ring thickness and grid offset), and
                // one even colour all the way round.
                var ringLo = 255, ringHi = 0, misses = 0, dLo = Int.max, dHi = 0
                for a in fine {
                    // The ring's own colour is the first bright pixel going out (not the brightest: bright sand just outside a
                    // thin grey ring made the ring look uneven and hid the button for over a second).
                    guard let d = (r - 2...r + 2).first(where: { at(cx, cy, a, Double($0)) >= base + 20 }) else {
                        misses += 1; if misses > 3 { continue radii }; continue
                    }
                    let v = at(cx, cy, a, Double(d))
                    ringLo = min(ringLo, v); ringHi = max(ringHi, v); dLo = min(dLo, d); dHi = max(dHi, d)
                }
                // Round: the ring starts at the same distance all the way round (a hotbar slot's square corners don't).
                guard dHi - dLo <= 2 else { continue }
                guard ringHi - ringLo < 150 else { continue }
                // The disk is opaque and even: 48 samples just inside the ring, all close to its colour (chat text on a dark
                // background passes a sparse check, not this one).
                var odd = 0 // a sparkle or two over the disk is fine
                for k in [0.72, 0.86] { for a in fine where abs(at(cx, cy, a, Double(r) * k) - base) >= 28 { odd += 1; if odd > 3 { continue radii } } }
                if bright > best?.score ?? 0 { best = (CGPoint(x: Double(cx * f), y: Double(cy * f)), bright) }
            }
        }
    }
    return best?.p
}

// Debug aid for tuning: FISCH_DEBUG=<folder> logs meter readings and saves frames around each cast.
let debugDir = ProcessInfo.processInfo.environment["FISCH_DEBUG"]

// Safe stops: SIGTERM/SIGUSR1 (and a first `=` press during a reel) ask the macro to stop AFTER the current reel; killing it mid-reel loses the fish
// and the catch streak. SIGKILL (or a second `=`) still stops at once.
nonisolated(unsafe) var stopRequested = false
nonisolated(unsafe) var stopRequestedAt = Date.distantPast
nonisolated(unsafe) var stopByKey = false // `=` asked for the stop: go idle (= starts again) instead of exiting; a signal clears it
nonisolated(unsafe) var signalSources: [DispatchSourceSignal] = []
func installStopSignals() {
    for sig in [SIGTERM, SIGUSR1] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler {
            if !stopRequested { stopRequestedAt = Date(); print("Stop requested: finishing the current reel first.") }
            stopRequested = true
            stopByKey = false
        }
        source.resume()
        signalSources.append(source)
    }
}
// Bytes really waiting on stdin. A closed pipe (the feeder that sent the start Return was killed) polls as readable but has none: that is not typing.
func terminalHasInput() -> Bool {
    var bytes: Int32 = 0
    guard ioctl(STDIN_FILENO, 0x4004667f /* FIONREAD */, &bytes) == 0 else { return false }
    return bytes > 0
}
// Another macro still finishing its reel must not be fought over the keys: wait for it (up to ~100 s) before starting.
func waitForOtherMacro() async {
    func others() -> Int {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-axo", "pid=,command="]
        let pipe = Pipe()
        task.standardOutput = pipe
        guard (try? task.run()) != nil else { return 0 }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        // Only another fishing macro counts: replays, simulators and checkers are also called Fisch but never touch the game.
        let offline = ["--replay", "--sim-reel", "--compare-clip", "--clip-export", "--cast-clip", "--self-test", "--check-", "--ocr-image"]
        return String(decoding: data, as: UTF8.self).split(separator: "\n").filter { line in
            let f = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard f.count == 2, let pid = Int32(f[0]), pid != getpid() else { return false }
            let cmd = f[1].trimmingCharacters(in: .whitespaces)
            return (cmd.split(separator: " ").first.map { $0 == "Fisch" || $0.hasSuffix("/Fisch") } ?? false) && !offline.contains { cmd.contains($0) }
        }.count
    }
    var waited = 0
    while others() > 0, waited < 100 {
        if waited == 0 { print("Another macro is still running (finishing its reel); waiting for it to exit.") }
        try? await Task.sleep(for: .seconds(1)); waited += 1
    }
}

// The game's own verdict on a reel, read from the screen after it ends (--verbose only): "PERFECT CATCH!" above the character, "You just caught ..."
// at the bottom, or "Your catch streak of N has ended." when the fish was lost. Text recognition runs off the main loop (~0.2 s per scan).
final class CatchScan: @unchecked Sendable {
    let mode: String // "reel" (catch banner, scanned a few times) or "cast" (the meter's PERFECT! flash: frames collected, read afterwards)
    init(mode: String) { self.mode = mode }
    private let lock = NSLock()
    private var until = 0.0, next = 0.0, busy = false, processed = false
    private var flags = Set<String>()
    private var words = Set<String>()
    private var collected: [CGImage] = []
    private(set) var active = false

    private var calls = 0
    private var scans = 0
    func begin() {
        lock.withLock {
            calls += 1
            if mode == "cast" && calls % 2 == 0 { active = false; return } // every other cast: the text recogniser is costly and the verdicts are statistics
            let now = hostTime()
            until = now + (mode == "cast" ? 0.58 : 3.2); next = now + (mode == "cast" ? 0.12 : 1.0); scans = 0
            busy = false; processed = false; flags = []; words = []; collected = []; active = true
        }
    }

    // Called every loop iteration; cheap unless a scan is due.
    func tick(latest: () -> CGImage?) {
        enum Job { case none, scan, collect, process, finish }
        let job: Job = lock.withLock {
            guard active else { return .none }
            let now = hostTime()
            if mode == "cast" {
                if now <= until { if now >= next && collected.count < 9 { next = now + 0.045; return .collect }; return .none }
                if !processed && !busy { processed = true; busy = true; return .process }
                return busy ? .none : .finish
            }
            if now > until { return busy ? .none : .finish }
            if busy || now < next { return .none }
            busy = true; next = now + 0.5; scans += 1; return .scan
        }
        switch job {
        case .none: return
        case .finish: finish()
        case .collect:
            if let image = latest().flatMap({ CatchScan.prepare($0, mode: mode) }) { lock.withLock { collected.append(image) } }
        case .scan:
            let wide = lock.withLock { scans == 3 }
            guard let image = latest().flatMap({ CatchScan.prepare($0, mode: mode, banner: !wide) }) else { lock.withLock { busy = false }; return }
            DispatchQueue.global(qos: .background).async {
                let (found, raw) = CatchScan.scanPrepared(image, mode: self.mode)
                self.lock.withLock { self.flags.formUnion(found); self.words.formUnion(raw); self.busy = false }
            }
        case .process:
            let images = lock.withLock { collected }
            DispatchQueue.global(qos: .background).async {
                var found = Set<String>(), raw = Set<String>()
                for image in images {
                    let (f, r) = CatchScan.scanPrepared(image, mode: self.mode)
                    found.formUnion(f); raw.formUnion(r)
                    if found.contains("perfect") { break }
                }
                self.lock.withLock { self.flags = found; self.words = raw; self.collected = []; self.busy = false }
            }
        }
    }

    private func finish() {
        let (result, seen): (String, String) = lock.withLock {
            active = false
            let seen = words.sorted().prefix(8).joined(separator: " | ")
            if mode == "cast" { return (flags.contains("perfect") ? "PERFECT" : (flags.isEmpty ? "no PERFECT! seen" : "not perfect: " + flags.sorted().joined(separator: ",")), seen) }
            if flags.contains("lost") { return ("LOST (streak ended)", seen) }
            if flags.contains("perfect") { return ("PERFECT", seen) }
            if flags.contains("caught") { return ("caught, not perfect", seen) }
            return ("unknown (no banner read)", seen)
        }
        vlog("evt \(mode == "cast" ? "cast" : "catch") result: \(result)  [text: \(seen)]")
    }

    static func read(_ image: CGImage) -> Set<String> { scan(image, mode: "reel").0 }

    // The region a verdict lives in, COPIED into a private bitmap. A cropped CGImage still points into the capture stream's frame buffer; holding
    // those while the slow text recogniser runs starved the stream of buffers ("Screen capture lost" every ~30 s). Copy and let the frame go.
    // `banner`: only the strip where "PERFECT CATCH!" floats (above the character), scaled up 2x: small and large text are read far more reliably than the full scene.
    static func prepare(_ image: CGImage, mode: String, banner: Bool = false) -> CGImage? {
        let (w, h) = (Double(image.width), Double(image.height))
        let rect = mode == "cast" ? castRegion(image.width, image.height)
            : (banner ? CGRect(x: w * 0.28, y: h * 0.32, width: w * 0.44, height: h * 0.20) : CGRect(x: w * 0.15, y: h * 0.25, width: w * 0.7, height: h * 0.67))
        let scale = banner ? 2 : 1
        guard let crop = image.cropping(to: rect),
              let ctx = CGContext(data: nil, width: crop.width * scale, height: crop.height * scale, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width * scale, height: crop.height * scale))
        return ctx.makeImage()
    }

    // Returns the verdict flags and the short texts seen (the cast labels are learned from these: "PERFECT!" and whatever the others are called).
    static func scan(_ image: CGImage, mode: String) -> (Set<String>, Set<String>) {
        guard let prepared = prepare(image, mode: mode) else { return ([], []) }
        return scanPrepared(prepared, mode: mode)
    }

    static func scanPrepared(_ target: CGImage, mode: String) -> (Set<String>, Set<String>) {
        let request = VNRecognizeTextRequest()
        // The cast verdict is small stylised text that the fast recogniser misses; the catch banner and "You just caught" are large.
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        // Vision skips text shorter than ~3% of the image height: the cast flash is small, so only the region around the character is read.
        if mode == "cast" { request.minimumTextHeight = 0.015 }
        guard (try? VNImageRequestHandler(cgImage: target, options: [:]).perform([request])) != nil else { return ([], []) }
        var out = Set<String>(), raw = Set<String>()
        var all = ""
        for o in request.results ?? [] {
            guard let line = o.topCandidates(1).first?.string else { continue }
            let y = 1 - o.boundingBox.midY // 0 = top
            // The recogniser sometimes returns Cyrillic look-alikes ("PERFECТI"): fold them to Latin before matching.
            let lookalike: [Character: Character] = ["А": "A", "В": "B", "Е": "E", "К": "K", "М": "M", "Н": "H", "О": "O", "Р": "P", "С": "C", "Т": "T", "Х": "X"]
            let letters = String(line.uppercased().map { lookalike[$0] ?? $0 }.filter { $0.isLetter })
            all += " " + line.uppercased()
            if mode == "cast" {
                // "PERFECT!" (just that) floats above the character a moment after the release; the previous catch's "PERFECT CATCH!" can
                // still be on screen, so a verdict line must be short. Only the upper screen counts (the hotbar says "Great Rod ...").
                guard y < 0.7 else { continue }
                if letters.hasPrefix("PERFECT") && !letters.contains("CATCH") && letters.count <= 9 { out.insert("perfect") }
                else if letters.count >= 3 && letters.count <= 8, ["GREAT", "GOOD", "NICE", "OKAY", "MISS", "BAD", "COOL", "FAIR", "DECENT"].contains(where: { letters.hasPrefix($0) }) { out.insert(String(letters.prefix(6)).lowercased()) }
                if line.count >= 3 && line.count <= 16 && (line.contains("!") || letters.hasPrefix("PERF")) { raw.insert(line) }
            } else {
                // "PERFECT CATCH!" is often broken up by the character's name tag drawn across it ("PERFE CATCH", "PERFEC TCATCH"): match the word before
                // CATCH to PERFECT with a small edit distance, and keep the raw CATCH lines to learn what else the game says (GOOD CATCH ...).
                if letters.contains("CATCH") && !letters.contains("JUSTCAUGHT") && letters.count <= 22 {
                    raw.insert(line)
                    if let range = letters.range(of: "CATCH") {
                        let before = String(letters[..<range.lowerBound])
                        if editDistance(before.isEmpty ? "" : String(before.suffix(9)), "PERFECT") <= 3 || letters.contains("PERFECT") { out.insert("perfect") }
                    }
                } else if letters.contains("PERFECT") && letters.count >= 12 { out.insert("perfect") }
            }
        }
        if mode == "reel" {
            if all.contains("JUST CAUGHT") { out.insert("caught") }
            if all.contains("STREAK") && all.contains("ENDED") { out.insert("lost") }
        }
        return (out, raw)
    }
}
func editDistance(_ a: String, _ b: String) -> Int {
    let (x, y) = (Array(a), Array(b))
    if x.isEmpty { return y.count }; if y.isEmpty { return x.count }
    var previous = Array(0...y.count)
    for i in 1...x.count {
        var current = [i] + Array(repeating: 0, count: y.count)
        for j in 1...y.count { current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1)) }
        previous = current
    }
    return previous[y.count]
}
nonisolated(unsafe) let catchScan = CatchScan(mode: "reel")
nonisolated(unsafe) let castScan = CatchScan(mode: "cast")

// --verbose evidence: the reel and cast regions of a frame as small PNGs in logs/shots/ (at most 60 per run), for looking at what the macro
// saw when something went wrong (e.g. it pressed cast while a reel was on screen).
nonisolated(unsafe) var verboseShots = 0
func vshot(_ image: CGImage, _ name: String) {
    guard verbose, verboseShots < 60 else { return }
    verboseShots += 1
    let f = DateFormatter(); f.dateFormat = "HHmmss"
    let stamp = f.string(from: Date())
    let (w, h) = (image.width, image.height)
    try? FileManager.default.createDirectory(atPath: "logs/shots", withIntermediateDirectories: true)
    for (label, rect) in [("reel", reelRegion(w, h)), ("cast", castRegion(w, h))] {
        guard let crop = image.cropping(to: rect),
              let out = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "logs/shots/\(stamp)-\(name)-\(label).png") as CFURL, "public.png" as CFString, 1, nil) else { continue }
        CGImageDestinationAddImage(out, crop, nil)
        CGImageDestinationFinalize(out)
    }
}

func saveDebug(_ image: CGImage, _ name: String) {
    guard let debugDir else { return }
    // Encoding a full-size PNG takes ~100 ms; doing it off the loop keeps debug runs timed like normal ones.
    DispatchQueue.global(qos: .utility).async {
        guard let out = CGImageDestinationCreateWithURL(URL(fileURLWithPath: debugDir).appendingPathComponent(name + ".png") as CFURL,
                                                        "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(out, image, nil)
        CGImageDestinationFinalize(out)
    }
}
