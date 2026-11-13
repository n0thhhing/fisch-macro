import AppKit
import CoreGraphics
import ImageIO
import IOKit.pwr_mgt
import ScreenCaptureKit
import VideoToolbox

// MARK: - Window capture

// Continuous window capture; the loop reads the newest frame instead of requesting a screenshot each pass.
final class FrameStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var frame: (image: CGImage, time: Double)?
    private var failure: Error?
    private var stream: SCStream!

    init(filter: SCContentFilter, config: SCStreamConfiguration) throws {
        super.init()
        stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "fisch.frames"))
    }

    func start() async throws { try await stream.startCapture() }
    func stop() { stream.stopCapture { _ in } }

    // Throws once the stream has died, so the loop stops instead of acting on a stale frame.
    func latest() throws -> (image: CGImage, time: Double)? {
        try lock.withLock {
            if let failure { throw failure }
            return frame
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = buffer.imageBuffer else { return }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image)
        guard let image else { return }
        let time = buffer.presentationTimeStamp.seconds
        lock.withLock { frame = (image, time) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock { failure = error }
    }
}

// MARK: - Reel detection

// Sample a horizontal line through the reel track: a dark neutral track, the control bar and the fish marker.
// The bar changes colour with game state (white 241 while catching, ~196 at the edge, dim see-through
// brown when the fish is outside), so it is found as "not track, not marker" rather than by colour.
typealias ReelReading = (fish: Double, bar: Double, barWidth: Double) // pixel positions along the strip; fish - bar is the error

// One row: the bar centre plus every fish-marker candidate (blue-grey on most rods, black on some).
// Random Rod mastery power-up boxes (dark square, grey border, a bright saturated symbol: yellow arrows, orange
// "><", pink snowflake with green edges...) can sit on the track or on the bar. Nothing in the reel itself is that
// saturated (white, grey, olive, dark blue-grey), so find them by box-sized clusters of such colour on any strip
// row; returns column ranges padded to cover the whole box.
func powerUpBoxes(_ rows: [[UInt8]]) -> [Range<Int>] {
    guard let width = rows.first.map({ $0.count / 4 }) else { return [] }
    var hot = [Bool](repeating: false, count: width)
    for px in rows {
        for x in 0..<width {
            let (r, g, b) = (Int(px[x * 4]), Int(px[x * 4 + 1]), Int(px[x * 4 + 2]))
            let (hi, lo) = (max(r, g, b), min(r, g, b))
            if hi >= 150 && hi - lo >= 90 { hot[x] = true }
        }
    }
    let pad = max(6, width / 50)
    var zones: [Range<Int>] = []
    var x = 0
    while x < width {
        guard hot[x] else { x += 1; continue }
        var end = x
        while end < width, hot[end] || (end + 1 < width && hot[end + 1]) || (end + 2 < width && hot[end + 2]) { end += 1 }
        // Box-sized only: a wide stretch of saturated colour is scenery (lava) showing through, not a box.
        if end - x >= 3 && end - x <= width / 12 { zones.append(max(0, x - pad)..<min(width, end + pad)) }
        x = end + 1
    }
    return zones
}

func steering(_ pixels: [UInt8], boxes: [Range<Int>] = []) -> (bar: Double, markers: [Double], barWidth: Double)? {
    let width = pixels.count / 4
    var blueRuns: [Range<Int>] = []
    var blueStart: Int?
    var bar = [Bool](repeating: false, count: width)
    var dark = 0
    var isTrack = [Bool](repeating: false, count: width)
    for x in 0..<width {
        let (r, g, b) = (Int(pixels[x * 4]), Int(pixels[x * 4 + 1]), Int(pixels[x * 4 + 2]))
        // The fish marker is a dark blue-grey (~66-70, 73-78, 88-99); bluish snow is much brighter.
        // Some rods (e.g. Random Rod) draw it pure black instead; the track behind is never below ~18.
        let blue = (b > 75 && b > r + 15 && g > r + 5 && b < 115) || max(r, g, b) < 12
        // The track is see-through: ~13 over dark ground, up to ~48 over bright snow. Night water is bluer.
        // The dimmest bar (fish outside) is ~(76,66,55), so 55-60 separates them.
        let track = max(r, g, b) < 55 && b - r < 15
        if track { dark += 1 }
        isTrack[x] = track
        bar[x] = !blue && !track && max(r, g, b) >= 60
        if blue {
            if blueStart == nil { blueStart = x }
        } else if let start = blueStart {
            blueRuns.append(start..<x)
            blueStart = nil
        }
    }
    if let blueStart { blueRuns.append(blueStart..<width) }
    // A pure-black run only counts as the (Random Rod) marker if it stands out from both sides: on the bar or the
    // grey track it does; in pitch-black scenery everything is that dark.
    func brightness(_ x: Int) -> Int { x >= 0 && x < width ? Int(max(pixels[x * 4], pixels[x * 4 + 1], pixels[x * 4 + 2])) : 0 }
    blueRuns.removeAll { run in
        brightness(run.lowerBound + run.count / 2) < 12 && (brightness(run.lowerBound - 3) < 16 || brightness(run.upperBound + 2) < 16)
    }
    // A power-up box sitting on the bar splits it in two: if bar continues on both sides of a box, the box is bar.
    for box in boxes where box.lowerBound > 0 && box.upperBound < width && bar[box.lowerBound - 1] && bar[box.upperBound] {
        for x in box { bar[x] = true }
    }
    // Longest bar stretch, bridging small gaps where the marker or arrow icon sits on it.
    let bridge = max(2, width / 50)
    var best: Range<Int>?
    var start: Int?, lastBar = -bridge - 1
    for x in 0...width {
        if x < width, bar[x] {
            if start == nil || x - lastBar > bridge + 1 { start = x }
            lastBar = x
            if let s = start, (best?.count ?? 0) < x + 1 - s { best = s..<(x + 1) }
        }
    }
    // Bar width follows the rod's Control stat, so accept anything from a sliver to most of the track.
    guard let span = best, span.count >= max(8, width / 16), span.count <= width * 9 / 10,
          dark * 10 >= (width - span.count) * 7, // the rest of the strip is the dark track
          // ...and one continuous band, broken at most by the marker and the track's end caps.
          // Striped floors (fish-zone decals) alternate dark and light many times.
          trackBreaks(isTrack, outside: span) <= 3,
          // The bar is a solid block (icons and the marker are small); a line of text is mostly gaps.
          span.filter({ bar[$0] }).count * 4 >= span.count * 3,
          // Real markers are ~7-9 px of a ~700 px track; 16 px black floor stripes are not.
          // Runs touching the strip's ends are the track's end caps, not the fish.
          case let markers = blueRuns.filter({ run in (2...max(2, width / 50)).contains(run.count) && run.lowerBound > 0 && run.upperBound < width
                                               && !boxes.contains { $0.overlaps(run) } }) // a box's dark edges aren't the fish
              .map({ Double($0.lowerBound + $0.upperBound - 1) / 2 }) else { return nil }
    return (Double(span.lowerBound + span.upperBound - 1) / 2, markers, Double(span.count))
}

// Count the light interruptions (2+ px) in the dark track outside the bar.
func trackBreaks(_ isTrack: [Bool], outside bar: Range<Int>) -> Int {
    var breaks = 0, run = 0
    for x in isTrack.indices where !bar.contains(x) {
        if isTrack[x] { if run >= 2 { breaks += 1 }; run = 0 } else { run += 1 }
    }
    return breaks + (run >= 2 ? 1 : 0)
}

// Power-up box zones (strip columns) from the last strip read; the box's white timer bar above it can look like
// the fish icon, so sample() ignores icons over a box.
nonisolated(unsafe) var lastBoxZones: [Range<Int>] = []

// How many strip rows agreed on the last marker (sample() uses it to settle marker/icon disagreements).
nonisolated(unsafe) var lastMarkerRows = 0

// The fish marker is a full-height line, so pick the candidate found at the same spot on most rows;
// icons on the bar (like a black arrow) only cover some rows.
func reelReading(_ rows: [(bar: Double, markers: [Double], barWidth: Double)], width: Int = 100,
                 tall: ((Double) -> Bool)? = nil) -> ReelReading? {
    // The bar is one solid block, so most rows find it in the same place; scenery (text, stripes) disagrees.
    // Text or icons can cover a row or two, so a majority is enough; markers come only from agreeing rows.
    let tolerance = max(4, Double(width) / 70)
    func barSupport(_ b: Double) -> Int { rows.filter { abs($0.bar - b) <= tolerance }.count }
    guard let barGuess = rows.map(\.bar).max(by: { barSupport($0) < barSupport($1) }),
          barSupport(barGuess) * 2 > rows.count else { return nil }
    let rows = rows.filter { abs($0.bar - barGuess) <= tolerance }
    let barCentre = rows.map(\.bar).reduce(0, +) / Double(rows.count)
    let barWidth = rows.map(\.barWidth).sorted()[rows.count / 2]
    // The real marker is a tall line that rises above the track into the fish icon; the bar's arrow icons don't.
    // When some candidates are tall, keep only those (dark scenes give no contrast above, so keep all then).
    let every = rows.flatMap(\.markers)
    let tallOnes = tall.map { isTall in every.filter(isTall) } ?? []
    let all = tallOnes.isEmpty ? every : tallOnes
    let voters = tallOnes.isEmpty ? rows : rows.map { ($0.bar, $0.markers.filter { m in tallOnes.contains { abs($0 - m) <= 3 } }, $0.barWidth) }
    func support(_ x: Double) -> Int { voters.filter { $0.markers.contains { abs($0 - x) <= 3 } }.count }
    // No marker agreed on (e.g. a black marker over a dark track): report the bar with fish = NaN.
    guard let best = all.max(by: { support($0) < support($1) }), support(best) * 2 > rows.count else { return (.nan, barCentre, barWidth) }
    let near = all.filter { abs($0 - best) <= 3 }
    lastMarkerRows = support(best)
    return (near.reduce(0, +) / Double(near.count), barCentre, barWidth)
}

func sample(_ image: CGImage) -> ReelReading? {
    let rect = CGRect(x: Int(Double(image.width) * 0.296), y: Int(Double(image.height) * 0.842),
                      width: Int(Double(image.width) * 0.408), height: max(5, Int(Double(image.height) * 0.027)))
    // Two rows just above the strip, to check which marker candidates continue upward (see reelReading).
    let above = [4, 8].compactMap { up -> [UInt8]? in
        guard let row = image.cropping(to: CGRect(x: rect.minX, y: rect.minY - CGFloat(up), width: rect.width, height: 1)) else { return nil }
        var px = [UInt8](repeating: 0, count: row.width * 4)
        let drawn = px.withUnsafeMutableBytes { bytes -> Bool in
            guard let ctx = CGContext(data: bytes.baseAddress, width: row.width, height: 1, bitsPerComponent: 8, bytesPerRow: row.width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(row, in: CGRect(x: 0, y: 0, width: row.width, height: 1))
            return true
        }
        return drawn ? px : nil
    }
    func tall(_ x: Double) -> Bool {
        // Dark at the candidate and clearly darker than a little to either side, on either row above.
        above.contains { px in
            func bright(_ c: Int) -> Int? { c >= 0 && c < px.count / 4 ? Int(max(px[c * 4], px[c * 4 + 1], px[c * 4 + 2])) : nil }
            let c = Int(x.rounded())
            guard let mid = [c - 1, c, c + 1].compactMap(bright).min(), let l = bright(c - 8), let r = bright(c + 8) else { return false }
            return mid < 110 && mid + 30 < l && mid + 30 < r
        }
    }
    guard let strip = image.cropping(to: rect), let reading = readReelStrip(strip, tall: tall) else { return nil }
    // The light-grey fish icon above the marker is the backup when the marker is hidden (black marker over a
    // dark track), and the tie-breaker when they disagree: in recorded frames the icon was right every time.
    let markerRows = lastMarkerRows
    guard let icon = fishIcon(image, strip: rect), !lastBoxZones.contains(where: { $0.contains(Int(icon)) }) else {
        return reading.fish.isNaN ? nil : reading
    }
    if reading.fish.isNaN { return (icon, reading.bar, reading.barWidth) }
    if abs(icon - reading.fish) <= 10 { return reading }
    // They disagree. False readings sit at the strip's very ends (glows above it, the track's end caps),
    // so trust whichever is away from the ends; if that doesn't decide, a marker on 4+ rows beats the icon.
    let edge = Double(rect.width) * 0.035
    func inner(_ x: Double) -> Bool { x > edge && x < Double(rect.width) - edge }
    // The icon always sits right on the real marker; things that pass for a marker (power-up boxes, a black
    // marker blending into a dark track) have no icon. So an icon away from the strip's ends decides.
    if inner(icon) { return (icon, reading.bar, reading.barWidth) }
    return inner(reading.fish) || markerRows >= 4 ? reading : (icon, reading.bar, reading.barWidth)
}

// The fish icon sits right above the marker (centre within ~2 px), light grey (~175-220, near-neutral)
// on any background. Find an icon-sized cluster of such columns in the band above the reel strip.
func fishIcon(_ image: CGImage, strip: CGRect) -> Double? {
    let (x0, w) = (Int(strip.minX), Int(strip.width))
    let (top, bottom) = (Int(Double(image.height) * 0.795), Int(strip.minY))
    guard bottom > top, let band = image.cropping(to: CGRect(x: x0, y: top, width: w, height: bottom - top)) else { return nil }
    let h = band.height
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let counts = pixels.withUnsafeMutableBytes { bytes -> [Int] in
        guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return [] }
        ctx.draw(band, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (0..<w).map { x in
            (0..<h).filter { y in
                let i = (y * w + x) * 4
                let (lo, hi) = (min(bytes[i], bytes[i + 1], bytes[i + 2]), max(bytes[i], bytes[i + 1], bytes[i + 2]))
                return lo >= 165 && hi - lo <= 25
            }.count
        }
    }
    // Clusters of columns with some icon pixels; the icon is ~3.5% of the strip wide.
    var best: (centre: Double, mass: Int)?
    var x = 0
    while x < counts.count {
        guard counts[x] >= 3 else { x += 1; continue }
        var end = x, mass = 0
        while end < counts.count, counts[end] >= 3 || (end + 1 < counts.count && counts[end + 1] >= 3) { mass += counts[end]; end += 1 }
        let width = end - x
        if Double(width) >= Double(w) * 0.015, Double(width) <= Double(w) * 0.07, mass > best?.mass ?? 0 {
            best = (Double(x + end - 1) / 2, mass)
        }
        x = end + 1
    }
    return best?.centre
}

func readReelStrip(_ strip: CGImage, tall: ((Double) -> Bool)? = nil) -> ReelReading? {
    let stride = strip.width * 4
    var pixels = [UInt8](repeating: 0, count: stride * strip.height)
    let rows = pixels.withUnsafeMutableBytes { bytes -> [(bar: Double, markers: [Double], barWidth: Double)] in
        guard let ctx = CGContext(data: bytes.baseAddress, width: strip.width, height: strip.height,
                                  bitsPerComponent: 8, bytesPerRow: stride,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return [] }
        ctx.draw(strip, in: CGRect(x: 0, y: 0, width: strip.width, height: strip.height))
        let lines = (0..<5).map { index -> [UInt8] in
            let offset = ((index * 2 + 1) * strip.height / 10) * stride
            return Array(bytes[offset..<(offset + stride)])
        }
        let boxes = powerUpBoxes(lines)
        lastBoxZones = boxes
        return lines.compactMap { steering($0, boxes: boxes) }
    }
    guard rows.count >= 2 else { return nil }
    return reelReading(rows, width: strip.width, tall: tall)
}

// Reel coordinates are normalized to the detected track. Presence is independent of the
// moving pieces so an occluded fish cannot turn into a cast.
enum ReelObservation {
    case absent, uncertain, visible
    case reading(ReelReading)

    var trackVisible: Bool {
        switch self {
        case .reading, .visible: return true
        case .uncertain, .absent: return false
        }
    }

    var reading: ReelReading? {
        if case let .reading(value) = self { return value }
        return nil
    }
}

// A red hazard column (a translucent red band ~0.3 of the track wide that spans the whole strip) telegraphs where the bar
// will be hit and shrunk. Seen as a sharp, uniform jump of redness in the bands above and below the track.
// Returns its extent in track widths.
func redZone(_ image: CGImage) -> ClosedRange<Double>? {
    let region = reelRegion(image.width, image.height)
    guard let crop = image.cropping(to: region) else { return nil }
    let (w, h) = (crop.width, crop.height)
    guard w > 100, h > 40 else { return nil }
    var pixels = [UInt8](repeating: 0, count: w * 4 * h)
    let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
        guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    guard drawn else { return nil }
    let rows = [0.02, 0.05, 0.08, 0.11, 0.16, 0.90, 0.93, 0.96].map { min(h - 1, Int(Double(h) * $0)) }
    var redness = [Int](repeating: 0, count: w)
    for x in 0..<w {
        let values = rows.map { row -> Int in
            let i = row * w * 4 + x * 4
            return Int(pixels[i]) - (Int(pixels[i + 1]) + Int(pixels[i + 2])) / 2
        }.sorted()
        redness[x] = values[values.count / 2]
    }
    let base = redness.sorted()[w / 4]
    let hot = redness.map { $0 >= base + 45 }
    var best: Range<Int>?
    var x = 0
    while x < w {
        guard hot[x] else { x += 1; continue }
        var end = x
        while end < w, hot[end] { end += 1 }
        if end - x >= w * 13 / 100 && end - x <= w * 45 / 100, end - x > (best?.count ?? 0) { best = x..<end }
        x = end
    }
    guard let band = best else { return nil }
    let left = Int(Double(w) * 0.06), right = w - left - 1
    let span = Double(right - left)
    return (Double(band.lowerBound - left) / span)...(Double(band.upperBound - left) / span)
}

// Where to aim the bar: on the fish, but if a red zone is up, as far from it as still keeps the fish inside the bar.
func dodgeAim(fish: Double, width: Double, zone: ClosedRange<Double>?) -> Double {
    guard let zone, width > 0.05 else { return fish }
    let reach = max(0, width / 2 - 0.035)
    func overlap(_ centre: Double) -> Double { max(0, min(centre + width / 2, zone.upperBound) - max(centre - width / 2, zone.lowerBound)) }
    var best = (centre: fish, overlap: overlap(fish))
    for step in stride(from: -reach, through: reach, by: 0.01) where fish + step >= width / 2 && fish + step <= 1 - width / 2 { // the bar can't go past the walls
        let o = overlap(fish + step)
        if o < best.overlap - 0.002 || (abs(o - best.overlap) <= 0.002 && abs(step) < abs(best.centre - fish)) { best = (fish + step, o) }
    }
    return min(1, max(0, best.centre))
}

// Width of the last music-rod bar read cleanly (track widths); the same rod keeps the same bar size.
nonisolated(unsafe) var darkSkinSpan: Double?
nonisolated(unsafe) var darkSkinBar: Double? // where it was last seen

func observeReel(_ image: CGImage, expectedBar: Double? = nil, expectedWidth: Double? = nil,
                 expectedFish: Double? = nil, fishAge: Double = 0, minBarWidth: Double = 0, motionTolerance: Double = 0.07) -> ReelObservation {
    let region = reelRegion(image.width, image.height)
    guard let crop = image.cropping(to: region) else { return .uncertain }
    let (w, h) = (crop.width, crop.height)
    let scale = Double(image.height) / 984
    func dy(_ n: Double) -> Int { max(1, Int((n * scale).rounded())) }
    let bytesPerRow = w * 4
    var pixels = [UInt8](repeating: 0, count: bytesPerRow * h)
    let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
        guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    guard drawn, w > 50, h > dy(55) else { return .uncertain }
    func brightness(_ x: Int, _ y: Int) -> Int {
        let i = y * bytesPerRow + x * 4
        return Int(max(pixels[i], pixels[i + 1], pixels[i + 2]))
    }
    let mid = Int(Double(h) * 0.69)
    let rail = dy(14), margin = dy(23)
    let nominalInset = Int(Double(w) * 0.06)
    let step = max(2, w / 100)
    let columns = Array(stride(from: nominalInset, to: w - nominalInset, by: step))
    func capEvidence(x: Int, y: Int) -> Bool {
        func warmth(_ x: Int, _ y: Int) -> Int {
            let i = y * bytesPerRow + x * 4
            return Int(pixels[i]) - Int(pixels[i + 2])
        }
        let core = [-dy(2), 0, dy(2)].map { warmth(x + $0, y) }.min() ?? 0
        let outside = max(warmth(x, y - dy(8)), warmth(x, y + dy(8)))
        return core >= 15 && core >= outside + 12
    }
    let capInset = Int(Double(w) * 0.042)
    var best: (y: Int, votes: Int, score: Int, caps: Bool)?
    for y in Swift.stride(from: max(margin, mid - dy(12)), through: min(h - margin - 1, mid + dy(12)), by: dy(2)) {
        let caps = capEvidence(x: capInset, y: y) && capEvidence(x: w - 1 - capInset, y: y)
        var barColumns = [Bool](repeating: false, count: columns.count)
        let supported = columns.enumerated().map { index, x -> Bool in
            let middle = brightness(x, y)
            let outside = min(brightness(x, y - margin), brightness(x, y + margin))
            let top = brightness(x, y - rail), bottom = brightness(x, y + rail)
            // Over patterned floor one side of the rail can be as dark as the rail itself, so a very dark rail that
            // clearly stands out from the other side counts too.
            let darkRail = (max(top, middle, bottom) + 16 < outside && middle < 100)
                || (max(brightness(x, y - dy(8)), middle, brightness(x, y + dy(8))) < 36
                    && max(brightness(x, y - margin), brightness(x, y + margin)) >= middle + 40)
            let brightBar = min(top, middle, bottom) > outside + 30 && min(top, middle, bottom) >= 72
                && max(top, middle, bottom) - min(top, middle, bottom) < 30
            barColumns[index] = brightBar
            return darkRail || brightBar
        }
        let votes = supported.filter { $0 }.count
        let runs = zip(supported, supported.dropFirst()).filter { !$0 && $1 }.count
        // A solid bar block standing out from the scene is itself proof of the track, even when the rail and its end caps
        // vanish into pitch-black scenery (the bar turns dim olive and the rail is black on black there).
        // Only one solid block counts: scattered bright text or glow (the catch popup) is not a bar. The block's
        // ends must be sharp edges, and everything between them (bar arrows aside) must be bar.
        var (run, longest) = (0, 0)
        for on in barColumns { run = on ? run + 1 : 0; longest = max(longest, run) }
        var blockOnly = false
        if longest >= max(6, columns.count / 14), let first = barColumns.firstIndex(of: true), let last = barColumns.lastIndex(of: true) {
            let solid = barColumns[first...last].filter { $0 }.count
            func sharp(_ inner: Int, _ outer: Int) -> Bool {
                guard outer > 0, outer < columns.count - 1 else { return true } // against the end of the track
                // The edge can fall between two sampled columns: either of the next two being dark is enough.
                let farther = outer + (outer - inner)
                let reference = brightness(columns[inner], y)
                return brightness(columns[outer], y) + 40 < reference
                    || (columns.indices.contains(farther) && brightness(columns[farther], y) + 40 < reference)
            }
            blockOnly = solid * 10 >= (last - first + 1) * 7 && (last - first + 1) <= Int(Double(columns.count) * 0.94)
                && sharp(first, first - 1) && sharp(last, last + 1)
        }
        let score = votes - runs * 2 + (caps ? columns.count / 2 : 0) + (blockOnly ? columns.count / 3 : 0)
        if score > (best?.score ?? 0) { best = (y, votes, score, caps || blockOnly) }
    }
    // Music-rod skin over dark scenery: the rail is black on black and cannot be seen, but the fish is a pure-white
    // vertical line standing taller than the bar. Place the track from that line when the rail search finds nothing.
    var trackFromLine = false
    if best == nil || !(best!.caps || best!.votes * 100 >= columns.count * 45) {
        func whiteAt(_ x: Int, _ row: Int) -> Bool {
            guard x >= 0, x < w, row >= 0, row < h else { return false }
            let i = row * bytesPerRow + x * 4
            return min(pixels[i], pixels[i + 1], pixels[i + 2]) >= 225
        }
        // The fish line is a thin white stroke about 60 px tall with nothing white beside or beyond it; bright scenery
        // and text are wider or taller.
        func isolatedLine(_ x: Int, _ row: Int) -> Bool {
            (-dy(20)...dy(20)).allSatisfy { whiteAt(x, row + $0) } && !whiteAt(x, row - dy(38)) && !whiteAt(x, row + dy(38))
                && !whiteAt(x - dy(10), row) && !whiteAt(x + dy(10), row)
        }
        let lineRows = Swift.stride(from: max(margin, mid - dy(12)), through: min(h - margin - 1, mid + dy(12)), by: dy(2)).filter { row in
            let hits = (nominalInset..<(w - nominalInset)).filter { x in
                isolatedLine(x, row)
            }
            let runs = hits.splitIntoRuns().filter { $0.count >= 2 && $0.count <= dy(12) }
            return runs.count == 1 && hits.count <= dy(12)
        }
        if let row = lineRows.sorted()[safe: lineRows.count / 2] { best = (row, columns.count, columns.count, true); trackFromLine = true }
    }
    guard let track = best, track.caps || track.votes * 100 >= columns.count * 45 else {
        return (best?.votes ?? 0) * 100 >= columns.count * 30 ? .uncertain : .absent
    }
    let y = track.y
    let rows = [-12.0, -6, 0, 6, 12].map { $0 < 0 ? y - dy(-$0) : ($0 > 0 ? y + dy($0) : y) }
    let probe = dy(3)
    // Look for the rail terminating near each expected cap. Use the normalized inset when
    // the cap or the rail end blends into dark scenery.
    func endpoint(_ prior: Int, inward: Int) -> Int {
        let search = max(2, w / 65)
        let options = ((prior - search)...(prior + search)).filter { $0 - probe >= 0 && $0 + probe < w }
        func contrast(_ x: Int) -> Int {
            rows.map { brightness(x - inward * probe, $0) - brightness(x + inward * probe, $0) }
                .filter { $0 >= 16 }.reduce(0, +)
        }
        guard let edge = options.max(by: { contrast($0) < contrast($1) }), contrast(edge) >= 100 else { return prior }
        return edge
    }
    let left = endpoint(nominalInset, inward: 1), right = endpoint(w - nominalInset - 1, inward: -1)
    let width = Double(right - left)
    func position(_ x: Int) -> Double { Double(x - left) / width }
    let rowPixels = rows.map { Array(pixels[($0 * bytesPerRow)..<(($0 + 1) * bytesPerRow)]) }
    let boxes = powerUpBoxes(rowPixels)
    var starts = [left], ends = [right]
    for x in (left + probe)..<(right - probe) where !boxes.contains(where: { $0.contains(x) }) {
        let differences = rows.map { brightness(x + probe, $0) - brightness(x - probe, $0) }
        if differences.filter({ $0 >= 24 }).count >= 3 {
            if let last = starts.last, x - last <= probe * 2, last != left { starts[starts.count - 1] = (last + x + 1) / 2 }
            else { starts.append(x) }
        }
        if differences.filter({ $0 <= -24 }).count >= 3 {
            if let last = ends.last, x - last <= probe * 2, last != right { ends[ends.count - 1] = (last + x + 1) / 2 }
            else { ends.append(x) }
        }
    }
    // A power-up box can sit over one end of the bar and hide its edge. The bar keeps its width, so with one edge
    // seen and the other under a box, place the hidden edge from the known width.
    var hiddenStarts = Set<Int>(), hiddenEnds = Set<Int>()
    if let expectedWidth {
        let span = Int((expectedWidth * width).rounded())
        func underBox(_ x: Int) -> Bool { boxes.contains { ($0.lowerBound - probe)...($0.upperBound + probe) ~= x } }
        for start in starts where start + span < right && underBox(start + span) {
            ends.append(start + span); hiddenEnds.insert(start + span)
        }
        for end in ends where end - span > left && underBox(end - span) && !hiddenEnds.contains(end) {
            starts.append(end - span); hiddenStarts.insert(end - span)
        }
    }
    // The rail's own brightness, so a bar that is dull against equally dull scenery can still be told from the rail.
    let railLevel: Int = {
        let levels = ((left + probe)..<(right - probe)).map { brightness($0, y) }.sorted()
        return levels[levels.count / 4] // a low quartile: the bar and glints cover a minority of the rail
    }()
    var bars: [(bar: Double, width: Double, score: Double)] = []
    for start in starts {
        for end in ends where end - start >= max(dy(15), Int(width * minBarWidth)) && Double(end - start) <= width * 0.94 {
            func isBar(_ x: Int) -> Bool {
                // Arrows cut through the middle rows, while the bar reaches the outer rows.
                let inside = rows.map { brightness(x, $0) }.sorted()[3]
                let outside = max(brightness(x, y - margin), brightness(x, y + margin))
                if inside >= 65 && (inside > outside + 15 || inside >= 150 || inside >= railLevel + 45) { return true }
                // The inactive bar is brown even when the scenery above and below is brighter.
                func warmth(_ row: Int) -> Int {
                    let i = row * bytesPerRow + x * 4
                    return Int(pixels[i]) - Int(pixels[i + 2])
                }
                let outsideWarmth = max(0, warmth(y - margin), warmth(y + margin))
                // ...and olive-green when the fish is far outside it (over bright, bluish scenery it is darker than the sky).
                func greenness(_ row: Int) -> Int {
                    let i = row * bytesPerRow + x * 4
                    return Int(pixels[i + 1]) - Int(pixels[i + 2])
                }
                let outsideGreen = max(0, greenness(y - margin), greenness(y + margin))
                // Over bright red scenery the rows above and below are warmer than the bar, but the bar still keeps its
                // brown (green channel ~40) where the rail over the same scenery goes to near-black red (green ~10).
                func brownOverGlow(_ x: Int, _ row: Int) -> Bool {
                    let i = row * bytesPerRow + x * 4
                    let (r, g, b) = (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
                    return g >= 30 && r - b >= 25 && r > g + 15 && max(outsideWarmth, 0) >= 100
                }
                return rows.filter { row in
                    (54...145).contains(brightness(x, row)) && (warmth(row) >= outsideWarmth + 14 || greenness(row) >= outsideGreen + 14
                        || brownOverGlow(x, row))
                }.count >= 3
            }
            let inset = min(probe * 2, (end - start) / 4)
            guard hiddenStarts.contains(start) || isBar(start + inset), hiddenEnds.contains(end) || isBar(end - inset) else { continue }
            let samples = (1...15).map { start + (end - start) * $0 / 16 }
                .filter { x in !boxes.contains(where: { $0.contains(x) }) }
            let solid = samples.filter(isBar).count
            guard samples.count >= 7, solid * 4 >= samples.count * 3 else { continue }
            let outer = dy(12)
            let swallowedEdge = (start - outer > left && isBar(start - outer) ? 1 : 0) +
                (end + outer < right && isBar(end + outer) ? 1 : 0)
            let centre = (position(start) + position(end)) / 2
            let span = Double(end - start) / width
            let movement = expectedBar.map { abs(centre - $0) } ?? 0
            let widthError = expectedWidth.map { abs(span - $0) } ?? 0
            guard movement <= motionTolerance, widthError <= max(0.035, (expectedWidth ?? span) * 0.18) else { continue }
            bars.append((centre, span, Double(solid) / Double(samples.count) * 9 - Double(swallowedEdge) * 3 + span * 2 - movement * 24 - widthError * 40))
        }
    }
    // Music-rod skin: the bar is a near-black gradient box with a pale outline (darker than the rail, so the white-bar
    // search above finds nothing) and the fish is a pure-white vertical line that sticks out above and below it.
    if bars.isEmpty {
        let tall = [y - dy(22), y + dy(22)]
        let whites = ((left + probe)..<(right - probe)).filter { x in
            func white(_ row: Int) -> Bool {
                let i = row * bytesPerRow + x * 4
                return min(pixels[i], pixels[i + 1], pixels[i + 2]) >= 225
            }
            func whiteNear(_ dx: Int, _ row: Int) -> Bool {
                guard x + dx >= 0, x + dx < w, row >= 0, row < h else { return false }
                let i = row * bytesPerRow + (x + dx) * 4
                return min(pixels[i], pixels[i + 1], pixels[i + 2]) >= 225
            }
            return tall.allSatisfy(white) && rows.filter(white).count >= 3 && !boxes.contains(where: { $0.contains(x) })
                && !whiteNear(0, y - dy(38)) && !whiteNear(0, y + dy(38)) && !whiteNear(-dy(10), y) && !whiteNear(dy(10), y)
        }
        let lines = whites.splitIntoRuns().filter { $0.count >= 2 && $0.count <= dy(12) }
        let hint = expectedFish ?? 0.5
        if let line = lines.min(by: { abs(position($0[$0.count / 2]) - hint) < abs(position($1[$1.count / 2]) - hint) }),
           lines.count == 1 || expectedFish != nil {
            let railLevel = (left..<right).map { brightness($0, y) }.sorted()
            let rail = railLevel[railLevel.count / 2]
            // The gradient fades from pale to black (passing through the rail's own level), so a column is "in the bar" when it
            // is clearly paler or near-black.
            func darkColumn(_ x: Int) -> Bool { rows.filter { brightness(x, $0) < 11 || brightness(x, $0) > rail + 25 }.count >= 4 }
            // Outline: a pale 1-3 px edge with rail-dark ground just outside it, on most rows (the fish line is white and
            // far wider, so skip it).
            func outlineAt(_ x: Int) -> Bool {
                guard x - probe * 2 >= 0 else { return false }
                return rows.filter { brightness(x, $0) >= 40 && brightness(x, $0) < 225 && brightness(x - probe * 2, $0) < 30 }.count >= 4
            }
            var lefts = (max(probe * 2, left - 1)..<(right - probe * 2)).filter { x in outlineAt(x) && !((line.first! - 3)...(line.last! + 3)).contains(x) }
            // Dim state (fish outside): no pale outline, just a near-black block against the rail's own level.
            // After a dropout the caller has no expectation any more: fall back on the last bar this rod showed.
            if lefts.isEmpty, let expectedWidth = expectedWidth ?? darkSkinSpan, let expectedBar = expectedBar ?? darkSkinBar {
                let nearLeft = Double(left) + (expectedBar - expectedWidth / 2) * width
                let dimStart = (max(probe * 2, left - 1)..<(right - probe * 4)).filter { x in
                    rows.filter { brightness(x - probe, $0) + 6 >= rail && brightness(x + probe, $0) <= max(11, min(18, rail - 8)) }.count >= 4
                        && { () -> Bool in // the note glyph inside the bar is white, so most (not all) of the body must be black
                            let body = Int(expectedWidth * width) - 6
                            guard body > 12, x + body + 3 < right else { return false }
                            return (4..<body).filter { k in rows.filter { brightness(x + k, $0) <= 13 }.count >= 3 }.count * 10 >= (body - 4) * 6
                                && rows.filter { brightness(x + body + 10, $0) + 6 >= rail }.count >= 4 // rail-level ground past the bar's end
                        }()
                        && !((line.first! - 3)...(line.last! + 3)).contains(x)
                        && abs(Double(x) - nearLeft) <= width * motionTolerance // the black pole and scenery look alike
                }
                if let best = dimStart.min(by: { abs(Double($0) - nearLeft) < abs(Double($1) - nearLeft) }) { lefts = [best] }
            }
            // The fish line often sits on the bar's left edge and hides the outline: if the ground just left of it is plain
            // rail and the bar's dark body continues to its right, the line's own edge marks the bar's left end.
            if lefts.isEmpty, line.first! - 8 > left, !darkColumn(line.first! - 8), !darkColumn(line.first! - 12),
               [dy(5), dy(9), dy(15), dy(40)].contains(where: { off in line.last! + off < right && (darkColumn(line.last! + off)
                   || rows.filter { brightness(line.last! + off, $0) > rail + 12 }.count >= 3) }) {
                lefts = [line.first!]
            }
            var bestBar: (centre: Double, span: Double)?
            // Last resort (black bar on a dark rail leaves nothing else to see): the white note glyph sits at the bar's centre.
            if lefts.isEmpty {
                func glyphColumn(_ x: Int) -> Bool {
                    rows.filter { min(pixels[$0 * bytesPerRow + x * 4], pixels[$0 * bytesPerRow + x * 4 + 1], pixels[$0 * bytesPerRow + x * 4 + 2]) >= 200 }.count >= 1
                        && !((line.first! - 4)...(line.last! + 4)).contains(x)
                }
                let glyphs = ((left + probe)..<(right - probe)).filter(glyphColumn).splitIntoRuns().filter { $0.count >= 4 && $0.count <= dy(24) }
                let span = expectedWidth ?? darkSkinSpan ?? 0.147
                let hint = expectedBar ?? darkSkinBar
                let near = glyphs.map { position($0[$0.count / 2]) }.filter { hint == nil || abs($0 - hint!) <= motionTolerance }
                if near.count == 1 { bestBar = (near[0], span) }
            }
            for l in lefts {
                // Right edge: the dark interior (glyph aside) gives way to rail-level ground.
                var x = l + dy(15)
                var lastDark = l
                while x < right - probe, x - l <= Int(width * 0.6) {
                    if darkColumn(x) { lastDark = x } else if x - lastDark > dy(36) && !line.contains(x) && !(x - 1...x + 1).contains(where: { line.contains($0) }) { break }
                    x += 1
                }
                // Once the bar's width is known, the pale left outline alone places the bar.
                // Over dark scenery the rail is as dark as the bar body, so the scan runs on past the bar's end: then fall
                // back on the width seen last (this rod's bar is the same size every reel).
                let scanned = Double(lastDark - l) / width
                let cleanScan = (0.07...0.25).contains(scanned)
                let span = expectedWidth ?? (cleanScan ? scanned : (darkSkinSpan ?? 0.147))
                if expectedWidth == nil, cleanScan { darkSkinSpan = scanned }
                guard span >= 0.07, span <= 0.4 else { continue }
                let centre = position(l) + span / 2
                if let expectedBar, abs(centre - expectedBar) > motionTolerance { continue }
                // The bar's right half is near-black (its gradient or dim body); the glyph and the fish line are excluded.
                let bodyStart = l + Int(span * width * 0.55), bodyEnd = l + Int(span * width) - 3
                guard bodyEnd < right, bodyStart < bodyEnd else { continue }
                let body = (bodyStart...bodyEnd).filter { x in !((line.first! - 2)...(line.last! + 2)).contains(x) && rows.filter { brightness(x, $0) < 200 }.count >= 4 }
                guard body.count * 10 >= (bodyEnd - bodyStart + 1) * 5,
                      body.filter({ x in rows.filter { brightness(x, $0) <= 14 }.count >= 4 }).count * 10 >= body.count * 7 else { continue }
                if bestBar == nil { bestBar = (centre, span) } // leftmost outline: the note glyph inside the bar has edges too
            }
            if let bestBar {
                darkSkinBar = bestBar.centre
                return .reading((position(line[line.count / 2]), bestBar.centre, bestBar.span))
            }
        }
    }
    guard let bar = bars.max(by: { $0.score < $1.score }),
          !bars.contains(where: { abs($0.bar - bar.bar) > 0.045 && $0.score >= bar.score - 0.5 }) else { return trackFromLine ? .absent : .visible }

    let strip = CGRect(x: region.minX, y: region.minY + CGFloat(y - dy(20)), width: region.width, height: CGFloat(rail * 2))
    let icon = fishIcon(image, strip: strip).map { Int($0.rounded()) }.flatMap { x in
        (left...right).contains(x) && !boxes.contains(where: { $0.contains(x) }) ? x : nil
    }
    var markers: [Int] = []
    let markerProbe = dy(7)
    for x in (left + markerProbe)..<(right - markerProbe) where !boxes.contains(where: { $0.contains(x) }) {
        let support = rows.filter { row in
            let i = row * bytesPerRow + x * 4
            let (r, g, b) = (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
            let dark = max(r, g, b) < 14
            let blue = b > 68 && b < 120 && b > r + 14 && g > r + 4
            let l = brightness(x - markerProbe, row), right = brightness(x + markerProbe, row)
            return (dark && min(l, right) > max(r, g, b) + 10) ||
                (blue && min(abs(l - b), abs(right - b)) > 12)
        }.count
        if support >= 4 { markers.append(x) }
    }
    let groups = markers.splitIntoRuns()
    let markerCentres = groups.filter { $0.count >= max(1, dy(2) - 1) && $0.count <= dy(11) }
        .map { $0[$0.count / 2] }
    let fish: Double
    if let icon, let marker = markerCentres.min(by: { abs($0 - icon) < abs($1 - icon) }), abs(marker - icon) <= dy(11) {
        fish = position(marker)
    } else if let marker = markerCentres.min(by: {
        abs(position($0) - (expectedFish ?? bar.bar)) < abs(position($1) - (expectedFish ?? bar.bar))
    }), (icon == nil && markerCentres.count == 1) ||
                expectedFish.map({ prior in
                    let distance = abs(position(marker) - prior)
                    return distance < 0.045 && (icon.map { abs(position($0) - prior) > distance + 0.025 } ?? true)
                }) == true {
        fish = position(marker)
    } else if let icon, expectedFish.map({ abs(position(icon) - $0) < (markerCentres.isEmpty ? 0.12 : 0.04) })
                ?? markerCentres.isEmpty {
        fish = position(icon)
    } else {
        return .visible
    }
    // A fish never travels this far in one frame; a reading that does is a misdetected icon, so report nothing.
    if let expectedFish, abs(fish - expectedFish) > 0.12 + fishAge * 0.8 { return .visible }
    return .reading((fish, bar.bar, bar.width))
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

extension Array where Element == Int {
    fileprivate func splitIntoRuns() -> [[Int]] {
        var runs: [[Int]] = []
        for x in self {
            if runs.last?.last == x - 1 { runs[runs.count - 1].append(x) }
            else { runs.append([x]) }
        }
        return runs
    }
}

// MARK: - Reel steering

// Reel minigame, measured live: holding pushes the bar right at ~1.32 track-widths/s², releasing pulls it
// left at ~1.35, and input takes ~0.14 s (0.07-0.25 s) to act. Toggling fast with a held fraction averages
// out that uneven delay; the fraction rises with how far the fish leads and falls with the bar's speed.
// Rods differ (Artisan: ~+1.03 / -1.50), so `trim` (integral of the error) learns the hover level per reel.
// The error and speed fed in are *predicted* for when this input lands (see predictReel), so the gains can be
// stiff. Tuned in a simulator replaying recorded fish paths: on a bar of +-60 px the fish stays inside 82% of
// the time vs 73% with plain look-ahead (+-103 px: 96% vs 94%).
func reelDuty(error: Double, barSpeed: Double, trim: Double, barWidth: Double = 0.2, hover: Double = 0.505, fishSpeed: Double = 0) -> Double {
    // A narrow bar needs tighter centering and more braking to avoid oscillating across the fish.
    let gain = min(1.6, max(1, 0.2 / max(barWidth, 0.01)))
    // Follow a fish moving away. Keep full braking when it stops or turns toward the bar.
    let chaseSpeed = error * fishSpeed > 0 ? min(0.45, max(-0.45, fishSpeed)) : 0
    let relativeSpeed = barSpeed - chaseSpeed
    return min(1, max(0, hover + gain * (16 * error - 4 * sqrt(gain) * relativeSpeed) + trim))
}

// Where bar and fish will be when an input sent now reaches the game (~0.14 s), in track widths.
// Fits position and speed over the last readings, then plays forward the inputs already sent but not landed,
// using average rod physics (hold +1.18, release -1.42 track-widths/s^2; rods differ, `trim` absorbs the rest).
struct BarPhysics {
    var push = 1.18, pull = 1.42, drag = 1.0
    var hover: Double { pull / (push + pull) }
} // track widths/s^2, and 1/s

func advanceReelBar(_ bar: inout Double, speed: inout Double, from start: Double, to end: Double,
                    sent: [(t: Double, held: Bool)], physics: BarPhysics, barWidth: Double = 0) {
    let lag = 0.14
    var t = start
    while t < end {
        let dt = min(0.004, end - t)
        let held = sent.last { $0.t <= t - lag }?.held ?? false
        speed += ((held ? physics.push : -physics.pull) - physics.drag * speed) * dt
        bar += speed * dt
        let edge = barWidth / 2
        if bar < edge || bar > 1 - edge {
            bar = min(1 - edge, max(edge, bar))
            speed = 0
        }
        t += dt
    }
}

func wallBrake(bar: Double, speed: Double, width: Double, physics: BarPhysics) -> Double? {
    let edge = width / 2
    let clearance = speed > 0 ? 1 - edge - bar : bar - edge
    let deceleration = speed > 0 ? physics.pull : physics.push
    guard abs(speed) > 0.08, clearance <= speed * speed / (2 * max(0.25, deceleration * 0.8)) + 0.008 else { return nil }
    return speed > 0 ? 0 : 1
}

func predictReel(history: [(t: Double, bar: Double, fish: Double)], sent: [(t: Double, held: Bool)], now: Double,
                 physics: BarPhysics = BarPhysics(), barWidth: Double = 0) -> (error: Double, barSpeed: Double, brake: Double?, fishSpeed: Double) {
    let lag = 0.14
    guard let last = history.last else { return (0, 0, nil, 0) }
    var (bar, fish, barSpeed, fishSpeed) = (last.bar, last.fish, 0.0, 0.0)
    if history.count >= 3 {
        barSpeed = slope(history.map { ($0.t, $0.bar) })
        let fishPoints = history.map { (t: $0.t, y: $0.fish) }
        let fullSpeed = slope(fishPoints)
        let recentSpeed = slope(Array(fishPoints.suffix(3)))
        // Lead only as far as both windows agree. An old slope can point the wrong way at a turn.
        if fullSpeed * recentSpeed > 0 {
            fishSpeed = copysign(min(abs(fullSpeed), abs(recentSpeed), 2), recentSpeed)
        }
        let meanT = history.map(\.t).reduce(0, +) / Double(history.count)
        bar = history.map(\.bar).reduce(0, +) / Double(history.count) + barSpeed * (now - meanT)
        fish = last.fish + fishSpeed * max(0, now - last.t)
    }
    let immediateBrake = wallBrake(bar: bar, speed: barSpeed, width: barWidth, physics: physics)
    advanceReelBar(&bar, speed: &barSpeed, from: now, to: now + lag, sent: sent, physics: physics, barWidth: barWidth)
    let brake = wallBrake(bar: bar, speed: barSpeed, width: barWidth, physics: physics) ?? immediateBrake
    let edge = barWidth / 2
    let target = min(1 - edge, max(edge, fish + fishSpeed * lag))
    return (target - bar, barSpeed, brake, fishSpeed)
}

// Rods differ a lot (Plastic ~+1.32/-1.35, Artisan ~+1.03/-1.50, Random Rod ~+0.83/-0.80 with drag ~3/s),
// so measure the rod during the reel: fit acceleration over short windows of bar positions against how much
// of the window the button was held (0.14 s earlier) and the bar's speed. Returns nil until there's enough data.
func fitBarPhysics(_ bars: [(t: Double, bar: Double)], sent: [(t: Double, held: Bool)],
                   barWidth: Double = 0) -> BarPhysics? {
    let edge = max(0.06, barWidth / 2 + 0.02)
    var rows: [(held: Double, speed: Double, accel: Double)] = []
    var i = 0
    while i + 6 < bars.count {
        let window = Array(bars[i...(i + 6)])
        i += 3
        guard let first = window.first, let last = window.last, (0.08...0.24).contains(last.t - first.t),
              zip(window, window.dropFirst()).allSatisfy({ $1.t - $0.t <= 0.055 }),
              window.allSatisfy({ (edge...(1 - edge)).contains($0.bar) }) else { continue } // ends clamp the bar
        // Quadratic fit bar = a + b*t + c*t^2 via normal equations (3x3).
        let ts = window.map { $0.t - first.t }, ys = window.map(\.bar)
        func sum(_ f: (Int) -> Double) -> Double { (0..<ts.count).map(f).reduce(0, +) }
        let m = [[Double(ts.count), sum { ts[$0] }, sum { ts[$0] * ts[$0] }],
                 [sum { ts[$0] }, sum { ts[$0] * ts[$0] }, sum { pow(ts[$0], 3) }],
                 [sum { ts[$0] * ts[$0] }, sum { pow(ts[$0], 3) }, sum { pow(ts[$0], 4) }]]
        let r = [sum { ys[$0] }, sum { ts[$0] * ys[$0] }, sum { ts[$0] * ts[$0] * ys[$0] }]
        guard let q = solve3(m, r) else { continue }
        let mid = (ts.first! + ts.last!) / 2
        let steps = Array(stride(from: first.t, through: last.t, by: 0.01))
        let heldShare = Double(steps.filter { t in sent.last { $0.t <= t - 0.14 }?.held ?? false }.count) / Double(max(1, steps.count))
        let acceleration = 2 * q[2]
        guard abs(acceleration) <= 6 else { continue }
        rows.append((heldShare, q[1] + acceleration * mid, acceleration))
    }
    guard rows.count >= 25, rows.filter({ $0.held <= 0.35 }).count >= 4,
          rows.filter({ $0.held >= 0.65 }).count >= 4 else { return nil }
    // accel = -pull + (push + pull) * held - drag * speed
    let fit = solve3([[Double(rows.count), rows.map(\.held).reduce(0, +), rows.map(\.speed).reduce(0, +)],
                      [rows.map(\.held).reduce(0, +), rows.map { $0.held * $0.held }.reduce(0, +), rows.map { $0.held * $0.speed }.reduce(0, +)],
                      [rows.map(\.speed).reduce(0, +), rows.map { $0.held * $0.speed }.reduce(0, +), rows.map { $0.speed * $0.speed }.reduce(0, +)]],
                     [rows.map(\.accel).reduce(0, +), rows.map { $0.held * $0.accel }.reduce(0, +), rows.map { $0.speed * $0.accel }.reduce(0, +)])
    guard let fit else { return nil }
    let physics = BarPhysics(push: fit[0] + fit[1], pull: -fit[0], drag: -fit[2])
    // Reject nonsense from a bad patch of readings.
    guard (0.3...3).contains(physics.push), (0.3...3).contains(physics.pull), (-0.5...8).contains(physics.drag) else { return nil }
    return physics
}

func solve3(_ m: [[Double]], _ r: [Double]) -> [Double]? {
    var a = m, b = r
    for c in 0..<3 {
        guard let p = (c..<3).max(by: { abs(a[$0][c]) < abs(a[$1][c]) }), abs(a[p][c]) > 1e-12 else { return nil }
        a.swapAt(c, p); b.swapAt(c, p)
        for row in (c + 1)..<3 {
            let f = a[row][c] / a[c][c]
            for k in c..<3 { a[row][k] -= f * a[c][k] }
            b[row] -= f * b[c]
        }
    }
    var x = [0.0, 0.0, 0.0]
    for row in (0..<3).reversed() { x[row] = (b[row] - ((row + 1)..<3).map { a[row][$0] * x[$0] }.reduce(0, +)) / a[row][row] }
    return x
}

// Least-squares slope of y over t.
func slope(_ points: [(t: Double, y: Double)]) -> Double {
    let n = Double(points.count)
    let (mt, my) = (points.map(\.t).reduce(0, +) / n, points.map(\.y).reduce(0, +) / n)
    let den = points.map { ($0.t - mt) * ($0.t - mt) }.reduce(0, +)
    return den > 0 ? points.map { ($0.t - mt) * ($0.y - my) }.reduce(0, +) / den : 0
}

// MARK: - Cast and shake detection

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

// Debug aid for tuning: FISCH_DEBUG=<folder> logs meter readings and saves frames around each cast.
let debugDir = ProcessInfo.processInfo.environment["FISCH_DEBUG"]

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

// MARK: - Clock, recording and replay

// Replay runs the same loop on recorded frames with a virtual clock and sends no input.
nonisolated(unsafe) var replayClock: Double?
func hostTime() -> Double { replayClock ?? CACurrentMediaTime() }
func wallNow() -> Date { replayClock.map { Date(timeIntervalSinceReferenceDate: $0) } ?? Date() }
func replayInput(_ what: String) { print(String(format: "  %.3f INPUT %@", replayClock ?? 0, what)) }

protocol FrameSource {
    func latest() throws -> (image: CGImage, time: Double)?
    func stop()
}
extension FrameStream: FrameSource {}

// The parts of the window the reel and cast detectors read, as fractions of its size.
func reelRegion(_ w: Int, _ h: Int) -> CGRect {
    CGRect(x: Int(Double(w) * 0.27), y: Int(Double(h) * 0.77), width: Int(Double(w) * 0.46), height: Int(Double(h) * 0.13))
}
func castRegion(_ w: Int, _ h: Int) -> CGRect {
    CGRect(x: Int(Double(w) * 0.33), y: Int(Double(h) * 0.26), width: Int(Double(w) * 0.44), height: Int(Double(h) * 0.61))
}

// Opt-in clip recorder (FISCH_RECORD=<folder>, or --record). Every frame the loop decides on is stored once, cropped
// to the detector regions and LZ4-compressed on a background queue, with its capture time, the stage and the inputs
// sent. Format: one JSON line per record; a frame's line is followed by its compressed crops.
final class ClipWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "fisch.record", qos: .utility)
    private let lock = NSLock()
    private var pending = 0
    private var lastFrame = 0.0
    private(set) var dropped = 0
    private var wroteHeader = false
    let path: String

    init?(folder: String) {
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        path = folder + "/clip-" + stamp.string(from: Date()) + ".fclip"
        guard FileManager.default.createFile(atPath: path, contents: nil), let handle = FileHandle(forWritingAtPath: path) else { return nil }
        self.handle = handle
    }

    private func line(_ object: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        data.append(10)
        return data
    }

    func event(_ text: String, time: Double) {
        let data = line(["k": "e", "t": time, "s": text])
        queue.async { self.handle.write(data) }
    }

    // `age` = how old the frame was when the loop first read it; replay shows it to the loop that much later.
    func frame(_ image: CGImage, time: Double, stage: String, age: Double, rects: [CGRect]) {
        guard time > lastFrame, let source = image.dataProvider?.data, let base = CFDataGetBytePtr(source) else { return }
        lastFrame = time
        let backlog = lock.withLock { pending }
        guard backlog < 240 else { dropped += 1; return } // the disk can't keep up: lose frames, never stall the loop
        let (w, h, rowBytes) = (image.width, image.height, image.bytesPerRow)
        var crops: [(CGRect, Data)] = []
        for rect in rects {
            let r = rect.intersection(CGRect(x: 0, y: 0, width: w, height: h)).integral
            var data = Data(capacity: Int(r.width) * Int(r.height) * 4)
            for y in Int(r.minY)..<Int(r.maxY) { data.append(base + y * rowBytes + Int(r.minX) * 4, count: Int(r.width) * 4) }
            crops.append((r, data))
        }
        var header: [String: Any]?
        if !wroteHeader {
            wroteHeader = true
            header = ["k": "h", "w": w, "h": h, "info": image.bitmapInfo.rawValue,
                      "icc": (image.colorSpace?.copyICCData() as Data?)?.base64EncodedString() ?? ""]
        }
        lock.withLock { pending += 1 }
        queue.async {
            if let header { self.handle.write(self.line(header)) }
            let packed = crops.compactMap { rect, data in (try? (data as NSData).compressed(using: .lz4)).map { (rect, $0 as Data) } }
            self.handle.write(self.line(["k": "f", "t": time, "stage": stage, "age": age,
                                         "rects": packed.map { [Int($0.0.minX), Int($0.0.minY), Int($0.0.width), Int($0.0.height), $0.1.count] }]))
            for (_, data) in packed { self.handle.write(data) }
            self.lock.withLock { self.pending -= 1 }
        }
    }

    func finish() { queue.sync { try? self.handle.close() } }
}

nonisolated(unsafe) var clipWriter: ClipWriter?
func recordEvent(_ text: String) { clipWriter?.event(text, time: CACurrentMediaTime()) }

// A recorded clip, read back frame by frame. Crops are pasted onto a black window-sized canvas so the detectors
// see them at their original coordinates.
final class ClipReader: FrameSource {
    struct Frame { let time: Double; let stage: String; let age: Double; let rects: [(CGRect, Range<Int>)] }
    let data: Data
    var frames: [Frame] = []
    var events: [(time: Double, text: String)] = []
    var (width, height) = (0, 0)
    private var info: UInt32 = 0
    private var space = CGColorSpace(name: CGColorSpace.sRGB)!
    private var cache: (index: Int, image: CGImage)?
    private var shown = -1

    init?(path: String) {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else { return nil }
        self.data = data
        var at = data.startIndex
        while at < data.endIndex, let end = data[at...].firstIndex(of: 10) {
            guard let object = try? JSONSerialization.jsonObject(with: data[at..<end]) as? [String: Any], let kind = object["k"] as? String else { break }
            at = end + 1
            switch kind {
            case "h":
                (width, height) = (object["w"] as? Int ?? 0, object["h"] as? Int ?? 0)
                info = (object["info"] as? NSNumber)?.uint32Value ?? 0
                if let icc = (object["icc"] as? String).flatMap({ Data(base64Encoded: $0) }), let named = CGColorSpace(iccData: icc as CFData) { space = named }
            case "e":
                events.append((object["t"] as? Double ?? 0, object["s"] as? String ?? ""))
            default:
                var rects: [(CGRect, Range<Int>)] = []
                for r in object["rects"] as? [[Int]] ?? [] where r.count == 5 {
                    rects.append((CGRect(x: r[0], y: r[1], width: r[2], height: r[3]), at..<(at + r[4])))
                    at += r[4]
                }
                frames.append(Frame(time: object["t"] as? Double ?? 0, stage: object["stage"] as? String ?? "", age: object["age"] as? Double ?? 0.02, rects: rects))
            }
        }
        guard width > 0, !frames.isEmpty else { return nil }
    }

    func image(_ index: Int) -> CGImage? {
        if let cache, cache.index == index { return cache.image }
        var canvas = Data(count: width * height * 4)
        for (rect, range) in frames[index].rects {
            guard let raw = try? (data.subdata(in: range) as NSData).decompressed(using: .lz4) as Data else { return nil }
            let (x, y, w, h) = (Int(rect.minX), Int(rect.minY), Int(rect.width), Int(rect.height))
            guard raw.count == w * h * 4 else { return nil }
            for row in 0..<h { canvas.replaceSubrange(((y + row) * width + x) * 4..<((y + row) * width + x + w) * 4, with: raw[(row * w * 4)..<((row + 1) * w * 4)]) }
        }
        guard let provider = CGDataProvider(data: canvas as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        cache = (index, image)
        return image
    }

    // The newest frame the live loop would have had at the virtual time.
    func latest() throws -> (image: CGImage, time: Double)? {
        guard let clock = replayClock else { return nil }
        while shown + 1 < frames.count, frames[shown + 1].time + frames[shown + 1].age <= clock { shown += 1 }
        guard shown >= 0, let image = image(shown) else { return nil }
        return (image, frames[shown].time)
    }
    func stop() {}
    // Shake buttons the live run saw on this frame (the full window isn't recorded): "shake x y selected".
    func shake(at time: Double) -> (point: CGPoint, selected: Bool)? {
        events.first { abs($0.time - time) < 1e-6 && $0.text.hasPrefix("shake ") }.flatMap { event in
            let parts = event.text.split(separator: " ")
            guard parts.count == 4, let x = Double(parts[1]), let y = Double(parts[2]) else { return nil }
            return (CGPoint(x: x, y: y), parts[3] == "1")
        }
    }
}
nonisolated(unsafe) var clipReader: ClipReader?

// The shake button on this frame and whether UI navigation has it selected. Replay takes it from the recording.
func seeShake(_ frame: (image: CGImage, time: Double)) -> (point: CGPoint, selected: Bool)? {
    if let clip = clipReader { return clip.shake(at: frame.time) }
    guard let point = shakeButton(frame.image) else { return nil }
    let selected = shakeSelected(frame.image, at: point)
    clipWriter?.event("shake \(Int(point.x)) \(Int(point.y)) \(selected ? 1 : 0)", time: frame.time)
    return (point, selected)
}

// Roblox's game window, without bringing it to the front.
func robloxWindow() -> (pid: pid_t, id: CGWindowID, frame: CGRect)? {
    guard let roblox = NSRunningApplication.runningApplications(withBundleIdentifier: "com.roblox.RobloxPlayer").first,
          let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
          let window = windows.first(where: { $0[kCGWindowOwnerPID as String] as? pid_t == roblox.processIdentifier && $0[kCGWindowLayer as String] as? Int == 0 }),
          let bounds = window[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
          let id = window[kCGWindowNumber as String] as? CGWindowID else { return nil }
    return (roblox.processIdentifier, id, frame)
}

// --record <folder> [seconds]: watch the Roblox window and record a clip without sending any input (for example
// while playing by hand or while another copy of the macro runs).
@MainActor
func recordOnly(folder: String, seconds: Double) async {
    guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else { print("Missing Screen Recording permission."); return }
    guard let window = robloxWindow(), let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
          let game = content.windows.first(where: { $0.windowID == window.id }) else { print("Roblox window not found."); return }
    let config = SCStreamConfiguration()
    config.showsCursor = false
    config.pixelFormat = kCVPixelFormatType_32BGRA
    config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
    config.queueDepth = 5
    (config.width, config.height) = (Int(window.frame.width), Int(window.frame.height))
    guard let stream = try? FrameStream(filter: SCContentFilter(desktopIndependentWindow: game), config: config), (try? await stream.start()) != nil,
          let writer = ClipWriter(folder: folder) else { print("Could not start the recording."); return }
    print("Recording \(Int(seconds)) s to \(writer.path) ...")
    let start = CACurrentMediaTime()
    var (count, last) = (0, 0.0)
    while CACurrentMediaTime() - start < seconds {
        if let frame = try? stream.latest(), frame.time > last {
            last = frame.time
            count += 1
            writer.frame(frame.image, time: frame.time, stage: "", age: CACurrentMediaTime() - frame.time,
                         rects: [reelRegion(frame.image.width, frame.image.height), castRegion(frame.image.width, frame.image.height)])
        }
        try? await Task.sleep(for: .milliseconds(4))
    }
    stream.stop()
    writer.finish()
    print("Recorded \(count) frames (\(writer.dropped) dropped).")
}

// MARK: - Mouse input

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

func pressKey(_ code: CGKeyCode, pid: pid_t) {
    if replayClock != nil { replayInput("key \(code)"); return }
    recordEvent("key \(code)")
    lastInputTime = Date()
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
    for down in [true, false] {
        CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)?.post(tap: .cghidEventTap)
        usleep(20_000)
    }
}

func click(at point: CGPoint, pid: pid_t, direct: Bool = false) async {
    if replayClock != nil { replayInput("click \(Int(point.x)) \(Int(point.y))"); return }
    recordEvent("click \(Int(point.x)) \(Int(point.y))")
    lastInputTime = Date()
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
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
        // Nudge the real cursor 1 px and back.
        for point in [CGPoint(x: here.x + 1, y: here.y), here] {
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
    if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
        event?.post(tap: .cghidEventTap)
    } else if !down {
        event?.postToPid(pid)
    }
}

func reelSpace(_ down: Bool, pid: pid_t) {
    let action = down ? "space down" : "space up"
    if replayClock != nil { replayInput(action); return }
    recordEvent(action)
    lastInputTime = Date()
    let event = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: down)
    event?.flags = []
    if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
        event?.post(tap: .cghidEventTap)
    } else if !down {
        event?.postToPid(pid)
    }
}

// MARK: - Route to the fishing spot

// A recorded walk from spawn to the fishing spot (keys, mouse buttons, camera drags, scrolling), replayed after the macro
// rejoins the game. Mouse positions are stored relative to the Roblox window, so the window can sit anywhere.
struct RouteEvent: Codable {
    var t: Double
    var k: String        // key, mod, btn, move, scroll
    var c = 0            // key code, button (0 left, 1 right, 2 other) or held button for a move (-1 none)
    var d = false        // down
    var x = 0.0, y = 0.0 // window-relative position
    var dx = 0.0, dy = 0.0
}

let fischPlaceID = "16732694052" // Fisch, https://www.roblox.com/games/16732694052/Fisch
let programDirectory = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath().deletingLastPathComponent()
// Your private server: saved by `./Fisch --set-server <private server link>`, used by every rejoin.
struct PrivateServer: Codable { var placeID: String; var code: String; var share = false } // share: a roblox.com/share?code=…&type=Server link
let serverURL = programDirectory.appendingPathComponent("server.json")
func savedServer() -> PrivateServer? { (try? Data(contentsOf: serverURL)).flatMap { try? JSONDecoder().decode(PrivateServer.self, from: $0) } }
func parseServer(_ text: String) -> PrivateServer? {
    func first(_ pattern: String) -> String? {
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        return text[range].components(separatedBy: CharacterSet.decimalDigits.inverted).last(where: { !$0.isEmpty })
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    // Newer links: https://www.roblox.com/share?code=<hex>&type=Server
    if let range = text.range(of: "share\\?code=[0-9a-fA-F]+", options: .regularExpression), text.contains("type=Server") {
        return PrivateServer(placeID: fischPlaceID, code: String(text[range].dropFirst("share?code=".count)), share: true)
    }
    guard let code = first("(privateServerLinkCode|linkCode)=[0-9]+") ?? (trimmed.allSatisfy(\.isNumber) && !trimmed.isEmpty ? trimmed : nil) else { return nil }
    return PrivateServer(placeID: first("/games/[0-9]+") ?? fischPlaceID, code: code)
}

func routeURL(_ name: String) -> URL { programDirectory.appendingPathComponent(name + ".json") }
func hasRoute(_ name: String) -> Bool { FileManager.default.fileExists(atPath: routeURL(name).path) }

// The disconnect prompt, remembered as a small grey picture of the middle of the window, so a prompt that just sits there
// can be told apart from the game (see --record-route rejoin).
let promptTemplateURL = programDirectory.appendingPathComponent("rejoin-template.json")
struct PromptTemplate: Codable { var w: Int; var h: Int; var pixels: [UInt8] }

func centreThumbnail(_ image: CGImage) -> PromptTemplate? {
    let (w, h) = (48, 32)
    let crop = CGRect(x: Double(image.width) * 0.3, y: Double(image.height) * 0.3, width: Double(image.width) * 0.4, height: Double(image.height) * 0.4)
    guard let part = image.cropping(to: crop) else { return nil }
    var pixels = [UInt8](repeating: 0, count: w * h)
    let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
        guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    return drawn ? PromptTemplate(w: w, h: h, pixels: pixels) : nil
}

// Roblox's "Disconnected" dialog: a uniform dark-grey box (58,59,61) of a fixed shape (about 1.6 times as wide as tall)
// with a light Reconnect button at its lower right. It shows at different sizes (over the game, over the join screen),
// so it is found as the biggest such grey region and the button is located from the box's proportions.
// Returns the Reconnect button as a fraction of the window.
nonisolated(unsafe) var lastDialogSpot = CGPoint(x: 0.554, y: 0.604)
func locateDisconnectDialog(_ image: CGImage) -> CGPoint? {
    let (w, h) = (192, 128)
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
        guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    guard drawn else { return nil }
    var grey = [Bool](repeating: false, count: w * h)
    for i in 0..<(w * h) {
        let (r, g, b) = (Int(pixels[i * 4]), Int(pixels[i * 4 + 1]), Int(pixels[i * 4 + 2]))
        grey[i] = abs(r - 58) <= 3 && abs(g - 59) <= 3 && abs(b - 61) <= 3 // tight: the dim band around it is almost the same grey
    }
    // Biggest connected grey region.
    var seen = [Bool](repeating: false, count: w * h)
    var best: (area: Int, minX: Int, maxX: Int, minY: Int, maxY: Int)?
    for start in 0..<(w * h) where grey[start] && !seen[start] {
        var stack = [start]
        seen[start] = true
        var (area, minX, maxX, minY, maxY) = (0, w, 0, h, 0)
        while let cell = stack.popLast() {
            let (x, y) = (cell % w, cell / w)
            area += 1
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            for next in [cell - 1, cell + 1, cell - w, cell + w] where next >= 0 && next < w * h && grey[next] && !seen[next] {
                if abs(next % w - x) <= 1 { seen[next] = true; stack.append(next) }
            }
        }
        if area > (best?.area ?? 0) { best = (area, minX, maxX, minY, maxY) }
    }
    guard let box = best else { return nil }
    let (bw, bh) = (box.maxX - box.minX + 1, box.maxY - box.minY + 1)
    let (fw, fh) = (Double(bw) / Double(w), Double(bh) / Double(h))
    let aspect = fw * Double(image.width) / (fh * Double(image.height))
    guard (0.15...0.75).contains(fw), (0.18...0.75).contains(fh), (1.3...1.95).contains(aspect),
          Double(box.area) >= 0.55 * Double(bw * bh) else { return nil }
    // The Reconnect button: light, in the lower right of the box.
    var (light, total) = (0, 0)
    for y in (box.minY + bh * 78 / 100)...(box.minY + bh * 90 / 100) {
        for x in (box.minX + bw * 55 / 100)...(box.minX + bw * 93 / 100) where x < w && y < h {
            total += 1
            let i = (y * w + x) * 4
            if min(pixels[i], pixels[i + 1], pixels[i + 2]) >= 160 { light += 1 }
        }
    }
    guard total > 0, Double(light) / Double(total) >= 0.5 else { return nil }
    let spot = CGPoint(x: (Double(box.minX) + 0.73 * Double(bw)) / Double(w), y: (Double(box.minY) + 0.85 * Double(bh)) / Double(h))
    lastDialogSpot = spot
    return spot
}
func disconnectDialogShowing(_ image: CGImage) -> Bool { locateDisconnectDialog(image) != nil }

// After a rejoin Roblox sometimes stays on an empty dark window with a grey tile while the game's sound plays. Such a
// frame is flat (little variation around its average, ~7 against 17-50 in play) and, unlike any game scene, doesn't
// move at all between two looks a few seconds apart.
func grayThumbnail(_ image: CGImage) -> [UInt8]? {
    let (w, h) = (48, 32)
    var gray = [UInt8](repeating: 0, count: w * h)
    let drawn = gray.withUnsafeMutableBytes { bytes -> Bool in
        guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    return drawn ? gray : nil
}

func frameIsBlank(_ thumbnail: [UInt8], previous: [UInt8]?) -> Bool {
    let mean = Double(thumbnail.map(Int.init).reduce(0, +)) / Double(thumbnail.count)
    let deviation = thumbnail.map { abs(Double($0) - mean) }.reduce(0, +) / Double(thumbnail.count)
    guard deviation < 10 else { return false }
    guard let previous, previous.count == thumbnail.count else { return true } // no earlier look to compare with
    return Double(zip(thumbnail, previous).map { abs(Int($0) - Int($1)) }.reduce(0, +)) / Double(thumbnail.count) < 1.5
}

func looksLikePrompt(_ image: CGImage, template: PromptTemplate) -> Bool {
    guard let now = centreThumbnail(image), now.pixels.count == template.pixels.count else { return false }
    let difference = zip(now.pixels, template.pixels).map { abs(Int($0) - Int($1)) }.reduce(0, +)
    return Double(difference) / Double(now.pixels.count) < 14
}

nonisolated(unsafe) var routeEvents: [RouteEvent] = []
nonisolated(unsafe) var routeStart = 0.0
nonisolated(unsafe) var routeFrame = CGRect.zero
nonisolated(unsafe) var routeStopped = false
nonisolated(unsafe) var routeTap: CFMachPort?

let modifierMasks: [Int: CGEventFlags] = [56: .maskShift, 60: .maskShift, 59: .maskControl, 62: .maskControl,
                                          58: .maskAlternate, 61: .maskAlternate, 55: .maskCommand, 54: .maskCommand]

func routeCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent, _ info: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let routeTap { CGEvent.tapEnable(tap: routeTap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    let t = CACurrentMediaTime() - routeStart
    let frame = routeFrame
    let location = event.location
    let (x, y) = ((location.x - frame.minX) / max(1, frame.width), (location.y - frame.minY) / max(1, frame.height))
    let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
    switch type {
    case .keyDown, .keyUp:
        if code == 24 { if type == .keyDown { routeStopped = true }; break } // = finishes (and isn't part of the route)
        if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { routeEvents.append(RouteEvent(t: t, k: "key", c: code, d: type == .keyDown)) }
    case .flagsChanged:
        if let mask = modifierMasks[code] { routeEvents.append(RouteEvent(t: t, k: "mod", c: code, d: event.flags.contains(mask))) }
    case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
        let button = [.leftMouseDown, .leftMouseUp].contains(type) ? 0 : ([.rightMouseDown, .rightMouseUp].contains(type) ? 1 : 2)
        routeEvents.append(RouteEvent(t: t, k: "btn", c: button, d: [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type), x: x, y: y))
    case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
        let held = type == .leftMouseDragged ? 0 : (type == .rightMouseDragged ? 1 : (type == .otherMouseDragged ? 2 : -1))
        let (dx, dy) = (event.getDoubleValueField(.mouseEventDeltaX), event.getDoubleValueField(.mouseEventDeltaY))
        if let last = routeEvents.last, last.k == "move", last.c == held, t - last.t < 0.016 { // keep it to ~60 per second
            routeEvents[routeEvents.count - 1].dx += dx; routeEvents[routeEvents.count - 1].dy += dy
            routeEvents[routeEvents.count - 1].x = x; routeEvents[routeEvents.count - 1].y = y
        } else {
            routeEvents.append(RouteEvent(t: t, k: "move", c: held, x: x, y: y, dx: dx, dy: dy))
        }
    case .scrollWheel:
        routeEvents.append(RouteEvent(t: t, k: "scroll", dy: Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))))
    default: break
    }
    return Unmanaged.passUnretained(event)
}

// --record-route: walk from spawn to the fishing spot in Roblox; stand still for a second, then press Control+=.
@MainActor
func recordRoute(name: String = "route") async {
    guard CGPreflightListenEventAccess() || CGRequestListenEventAccess() else {
        print("Recording needs Input Monitoring permission (System Settings → Privacy & Security → Input Monitoring) for this terminal app.")
        return
    }
    guard let window = robloxWindow() else { print("Roblox window not found. Open the game at your spawn point first."); return }
    let mask: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown,
                               .otherMouseUp, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                      eventsOfInterest: mask.reduce(0) { $0 | (1 << $1.rawValue) }, callback: routeCallback, userInfo: nil) else {
        print("Could not start listening to input. Check Input Monitoring and Accessibility permissions.")
        return
    }
    routeTap = tap
    let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    NSRunningApplication(processIdentifier: window.pid)?.activate()
    print(name == "rejoin" ? "Have the disconnect prompt on screen in Roblox. Recording starts in 5 seconds..."
                           : "Make sure you are at your spawn point in Roblox. Recording starts in 5 seconds...")
    for n in stride(from: 5, through: 1, by: -1) { print("\(n)..."); try? await Task.sleep(for: .seconds(1)) }
    routeFrame = robloxWindow()?.frame ?? window.frame
    if name == "rejoin" {
        // Remember what the prompt looks like, for spotting it later.
        if let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
           let game = content.windows.first(where: { $0.windowID == window.id }) {
            let config = SCStreamConfiguration()
            (config.width, config.height) = (Int(window.frame.width), Int(window.frame.height))
            if let image = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: game), configuration: config),
               let template = centreThumbnail(image), let data = try? JSONEncoder().encode(template) {
                try? data.write(to: promptTemplateURL)
                print("Saved a picture of the prompt for spotting it later.")
            }
        }
    }
    routeEvents = []
    routeStopped = false
    routeStart = CACurrentMediaTime()
    print(name == "rejoin" ? "Recording: click through the prompt to get back into the game (Reconnect, or the Servers tab and a server), then press = to finish."
                           : "Recording: walk to your fishing spot, stand still for a second, then press = to finish.")
    while !routeStopped { try? await Task.sleep(for: .milliseconds(50)) }
    let end = CACurrentMediaTime() - routeStart
    // Drop the moment of reaching for the finish chord, then make sure every key and button that was pressed gets released.
    var events = routeEvents.filter { $0.t < end - 0.6 }
    var downKeys = Set<Int>(), downButtons = Set<Int>(), downMods = Set<Int>()
    for e in events {
        if e.k == "key" { if e.d { downKeys.insert(e.c) } else { downKeys.remove(e.c) } }
        if e.k == "mod" { if e.d { downMods.insert(e.c) } else { downMods.remove(e.c) } }
        if e.k == "btn" { if e.d { downButtons.insert(e.c) } else { downButtons.remove(e.c) } }
    }
    let tail = (events.last?.t ?? 0) + 0.05
    for c in downKeys { events.append(RouteEvent(t: tail, k: "key", c: c, d: false)) }
    for c in downMods { events.append(RouteEvent(t: tail, k: "mod", c: c, d: false)) }
    for c in downButtons { events.append(RouteEvent(t: tail, k: "btn", c: c, d: false, x: events.last?.x ?? 0.5, y: events.last?.y ?? 0.5)) }
    guard !events.isEmpty, name == "rejoin" || events.contains(where: { $0.k == "key" }) else { print("Nothing was recorded, so nothing was saved. (Is Input Monitoring on for this terminal?)"); return }
    try? JSONEncoder().encode(events).write(to: routeURL(name))
    print("Saved \(events.count) events (\(String(format: "%.1f", tail)) s) to \(routeURL(name).path).")
}

// Plays the recorded route into Roblox (which must be in front).
func playRoute(_ name: String = "route", frame: CGRect) async -> Bool {
    guard let data = try? Data(contentsOf: routeURL(name)), let events = try? JSONDecoder().decode([RouteEvent].self, from: data), !events.isEmpty else { return false }
    let start = CACurrentMediaTime()
    func point(_ e: RouteEvent) -> CGPoint { CGPoint(x: frame.minX + e.x * frame.width, y: frame.minY + e.y * frame.height) }
    for e in events.sorted(by: { $0.t < $1.t }) {
        let wait = e.t - (CACurrentMediaTime() - start)
        if wait > 0 { try? await Task.sleep(for: .milliseconds(Int(wait * 1000))) }
        switch e.k {
        case "key":
            CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(e.c), keyDown: e.d)?.post(tap: .cghidEventTap)
        case "mod":
            if let flag = modifierMasks[e.c], let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(e.c), keyDown: e.d) {
                event.type = .flagsChanged
                event.flags = e.d ? flag : []
                event.post(tap: .cghidEventTap)
            }
        case "btn":
            let types: [(down: CGEventType, up: CGEventType, button: CGMouseButton)] = [(.leftMouseDown, .leftMouseUp, .left), (.rightMouseDown, .rightMouseUp, .right), (.otherMouseDown, .otherMouseUp, .center)]
            let t = types[min(2, max(0, e.c))]
            let event = CGEvent(mouseEventSource: nil, mouseType: e.d ? t.down : t.up, mouseCursorPosition: point(e), mouseButton: t.button)
            event?.setIntegerValueField(.mouseEventClickState, value: 1)
            event?.post(tap: .cghidEventTap)
        case "move":
            let type: CGEventType = e.c == 0 ? .leftMouseDragged : (e.c == 1 ? .rightMouseDragged : (e.c == 2 ? .otherMouseDragged : .mouseMoved))
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point(e), mouseButton: e.c == 1 ? .right : (e.c == 2 ? .center : .left))
            event?.setDoubleValueField(.mouseEventDeltaX, value: e.dx)
            event?.setDoubleValueField(.mouseEventDeltaY, value: e.dy)
            event?.post(tap: .cghidEventTap)
        case "scroll":
            CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: Int32(e.dy), wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
        default: break
        }
    }
    return true
}

// True when the internet answers; rejoining while the Wi-Fi is down would only use up the reconnect attempts.
func internetReachable() async -> Bool {
    var request = URLRequest(url: URL(string: "https://www.roblox.com")!)
    request.httpMethod = "HEAD"
    request.timeoutInterval = 5
    guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
    return (response as? HTTPURLResponse) != nil
}

// Joins Fisch through Roblox's deep link, waits for the game to load, walks the recorded route and equips the rod.
func rejoinFisch(viaPrompt: Bool = false, dialog: Bool = false) async -> Bool {
    if viaPrompt, hasRoute("rejoin") || dialog {
        // The disconnect prompt is still up: click through it the way you did when recording (Reconnect, or Servers → a server),
        // or, with nothing recorded, just press Reconnect.
        bringRobloxForward()
        try? await Task.sleep(for: .seconds(2))
        guard let window = robloxWindow() else { return false }
        if hasRoute("rejoin") {
            print("Clicking through the disconnect prompt with the recorded steps.")
            _ = await playRoute("rejoin", frame: window.frame)
        } else {
            print("Pressing Reconnect on the disconnect dialog.")
            let f = window.frame
            await click(at: CGPoint(x: f.minX + f.width * lastDialogSpot.x, y: f.minY + f.height * lastDialogSpot.y), pid: window.pid)
        }
    } else {
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if let server = savedServer() {
            print("Joining your private server.")
            open.arguments = [server.share ? "roblox://navigation/share_links?code=\(server.code)&type=Server"
                                           : "roblox://placeId=\(server.placeID)&linkCode=\(server.code)"]
        } else {
            open.arguments = ["roblox://placeId=\(fischPlaceID)"]
        }
        try? open.run()
        var appeared = false
        for _ in 0..<60 { // up to 2 minutes for Roblox to start
            try? await Task.sleep(for: .seconds(2))
            if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.roblox.RobloxPlayer").isEmpty, robloxWindow() != nil { appeared = true; break }
        }
        guard appeared else { return false }
    }
    let loading = Double(ProcessInfo.processInfo.environment["FISCH_JOIN_WAIT"] ?? "") ?? 50
    print("Roblox is up; waiting \(Int(loading)) s for the game to load.")
    try? await Task.sleep(for: .seconds(loading))
    bringRobloxForward()
    try? await Task.sleep(for: .seconds(2))
    guard let window = robloxWindow() else { return false }
    if await playRoute("route", frame: window.frame) { print("Walked the recorded route.") }
    else { print("No route saved (record one with ./Fisch --record-route); fishing from wherever the game put the character.") }
    try? await Task.sleep(for: .milliseconds(1500))
    pressKey(18, pid: window.pid) // 1: equip the rod
    try? await Task.sleep(for: .seconds(1))
    return true
}

// MARK: - Unattended running

// Built to keep running for hours: the Mac is kept awake while fishing, Roblox losing focus pauses and wins it back
// instead of stopping, a dead screen capture is restarted, and failed casts trigger recovery keypresses.
// --no-shakes: don't look for or press SHAKE buttons at all (the line is just cast and the reel is waited for).
// KNOWN ISSUE this works around: shake detection throws up false rings on busy scenery (a grassy hill at the end of the
// recorded route), see "Known issue: shake detection" in HANDOFF.md for what to fix.
let noShakes = CommandLine.arguments.contains("--no-shakes")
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

// MARK: - Command line and fishing loop

@MainActor
func run() async {
    setvbuf(stdout, nil, _IOLBF, 0) // keep logs live when output goes to a file
    if CommandLine.arguments.contains("--self-test") {
        func px(_ rgb: [UInt8], _ n: Int) -> [UInt8] { Array(repeating: rgb + [255], count: n).flatMap { $0 } }
        func error(_ row: [UInt8]) -> Double? { steering(row).flatMap { reelReading([$0]) }.map { $0.fish - $0.bar }.flatMap { $0.isNaN ? nil : $0 } }
        let (track, blue) = ([UInt8]([12, 10, 11]), [UInt8]([64, 78, 99]))
        // Bar 40-59, marker 60-61 just right of it: offset (60+61-40-59)/2 = 11, for every bar colour.
        for barColour: [UInt8] in [[241, 241, 241], [196, 195, 195], [76, 66, 55]] {
            precondition(error(px(track, 40) + px(barColour, 20) + px(blue, 2) + px(track, 38)) == 11)
        }
        // Marker inside the bar: the bar still spans 40-59.
        precondition(error(px(track, 40) + px([241, 241, 241], 10) + px(blue, 2) + px([241, 241, 241], 8) + px(track, 40)) == 1)
        precondition(error(px(track, 40) + px(blue, 2) + px([241, 241, 241], 20) + px(track, 38)) == -11)
        precondition(error(px(track, 40) + px([241, 241, 241], 20) + px(track, 40)) == nil) // no marker
        let stripes = (0..<8).flatMap { _ in px(track, 3) + px([150, 140, 160], 2) } // striped floor decal
        precondition(error(stripes + px([241, 241, 241], 20) + px(blue, 2) + stripes + px(track, 2)) == nil)
        precondition(error(px([38, 40, 48], 40) + px([241, 241, 241], 20) + px(blue, 2) + px([38, 40, 48], 38)) == 11) // track over snow
        // Random Rod: black marker; a black arrow icon on the bar shows on some rows only.
        precondition(error(px([28, 24, 24], 10) + px([255, 255, 255], 20) + px([28, 24, 24], 40) + px([0, 0, 0], 2) + px([28, 24, 24], 28)) == 51)
        let plain = px([28, 24, 24], 10) + px([255, 255, 255], 20) + px([28, 24, 24], 40) + px([0, 0, 0], 2) + px([28, 24, 24], 28)
        let arrow = px([28, 24, 24], 10) + px([255, 255, 255], 4) + px([0, 0, 0], 2) + px([255, 255, 255], 14) + px([28, 24, 24], 40) + px([0, 0, 0], 2) + px([28, 24, 24], 28)
        let rows = [plain, arrow, plain, arrow, plain].compactMap { steering($0) }
        precondition(reelReading(rows).map { $0.fish - $0.bar } == 51) // marker at 70.5, bar 10-29; arrow ignored
        // Power-up box (dark, orange symbol) on the bar: bar still spans 10-49 and the box's dark edge isn't the fish.
        let boxRow = px([28, 24, 24], 10) + px([255, 255, 255], 12) + px([12, 10, 10], 4) + px([240, 140, 40], 4) + px([12, 10, 10], 4)
            + px([255, 255, 255], 16) + px([28, 24, 24], 20) + px([0, 0, 0], 2) + px([28, 24, 24], 28)
        let boxed = steering(boxRow, boxes: powerUpBoxes([boxRow]))
        precondition(boxed.flatMap { reelReading([$0]) }.map { $0.fish - $0.bar } == 41) // fish 70.5, bar centre 29.5
        precondition(error(px(track, 45) + px([241, 241, 241], 9) + px(blue, 2) + px(track, 44)) == 5.5) // narrow bar (low Control)
        precondition(error(px(track, 5) + px([241, 241, 241], 80) + px(blue, 2) + px(track, 13)) == 41) // wide bar (high Control)
        precondition(error(px([200, 190, 180], 98) + px(blue, 2)) == nil) // bright scene, no track
        precondition(error(px([20, 22, 62], 40) + px([241, 241, 241], 20) + px(blue, 2) + px([20, 22, 62], 38)) == nil) // night water
        precondition(error(px(track, 40) + px([241, 241, 241], 20) + px(blue, 12) + px(track, 28)) == nil) // marker too wide
        precondition(abs(reelDuty(error: 0, barSpeed: 0, trim: 0) - 0.505) < 1e-9) // hover in place
        precondition(reelDuty(error: 0.2, barSpeed: 0, trim: 0) == 1 && reelDuty(error: -0.2, barSpeed: 0, trim: 0) == 0)
        precondition(reelDuty(error: 0.05, barSpeed: 0.5, trim: 0, fishSpeed: 0.4) > 0.8)
        precondition(reelDuty(error: -0.05, barSpeed: -0.5, trim: 0, fishSpeed: -0.4) < 0.2)
        precondition(reelDuty(error: 0.05, barSpeed: 0.5, trim: 0, fishSpeed: -0.4) ==
                     reelDuty(error: 0.05, barSpeed: 0.5, trim: 0))
        precondition(reelDuty(error: 0.05, barSpeed: 0.5, trim: 0) < 0.505) // closing in fast: brake early
        precondition(abs(reelDuty(error: 0, barSpeed: 0, trim: 0.09) - 0.595) < 1e-9) // weak-push rod hovers higher
        precondition(reelReading(rows)?.barWidth == 20)
        precondition(reelDuty(error: 0.01, barSpeed: 0, trim: 0, barWidth: 0.05) >
                     reelDuty(error: 0.01, barSpeed: 0, trim: 0))
        precondition(reelDuty(error: 0.02, barSpeed: 0.08, trim: 0, barWidth: 0.05) < 0.505)
        // Bar still, nothing held for a while: in 0.14 s it sags 0.5 * 1.42 * 0.14^2 ~ 0.014 track widths.
        let still = (0..<5).map { (t: Double($0) * 0.02, bar: 0.5, fish: 0.5) }
        for (bar, fish, held) in [(0.1, 0.0, false), (0.9, 1.0, true)] {
            let pinned = predictReel(history: [(0, bar, fish)], sent: [(-1, held)], now: 0,
                                     barWidth: 0.2)
            precondition(abs(pinned.error) < 1e-9 && pinned.barSpeed == 0)
        }
        let physics = BarPhysics()
        precondition(wallBrake(bar: 0.84, speed: 0.5, width: 0.2, physics: physics) == 0)
        precondition(wallBrake(bar: 0.16, speed: -0.5, width: 0.2, physics: physics) == 1)
        precondition(dodgeAim(fish: 0.5, width: 0.4, zone: nil) == 0.5)
        precondition(dodgeAim(fish: 0.5, width: 0.4, zone: 0.55...0.85) < 0.5) // zone to the right: lean left, fish still inside
        precondition(dodgeAim(fish: 0.5, width: 0.4, zone: 0.15...0.45) > 0.5)
        precondition(abs(dodgeAim(fish: 0.5, width: 0.4, zone: 0.55...0.85) - 0.5) <= 0.2)
        precondition(wallBrake(bar: 0.5, speed: 0.5, width: 0.2, physics: physics) == nil)
        precondition(wallBrake(bar: 0.9, speed: 0.02, width: 0.2, physics: physics) == nil)
        let turn = [(0.0, 0.5, 0.3), (0.02, 0.5, 0.45), (0.04, 0.5, 0.60),
                    (0.06, 0.5, 0.58), (0.08, 0.5, 0.55)]
        let turning = predictReel(history: turn, sent: [], now: 0.08)
        precondition(turning.error > 0 && turning.error < 0.08)
        let sag = predictReel(history: still, sent: [(-1, false)], now: 0.08)
        precondition(abs(sag.error - 0.0139) < 0.001 && sag.barSpeed < 0)
        // A press already in flight is counted: same scene, held since 0.2 s ago -> bar rises instead.
        precondition(predictReel(history: still, sent: [(-1, false), (-0.2, true)], now: 0.08).error < 0)
        // Physics fit recovers a weak, draggy rod (push 0.8, pull 0.9, drag 3) from 4 s of toggling at 30 fps.
        var (pos, spd, simSent, simBars) = (0.5, 0.0, [(t: Double, held: Bool)](), [(t: Double, bar: Double)]())
        for step in 0..<4000 {
            let t = Double(step) * 0.001
            if step % 350 == 0 { simSent.append((t, (step / 350) % 2 == 0)) }
            let held = simSent.last { $0.t <= t - 0.14 }?.held ?? false
            spd += ((held ? 0.8 : -0.9) - 3 * spd) * 0.001
            pos += spd * 0.001
            if step % 33 == 0 { simBars.append((t, pos)) }
        }
        precondition(fitBarPhysics(simBars, sent: [(0, true)]) == nil)
        if let rod = fitBarPhysics(simBars, sent: simSent) {
            precondition(abs(rod.push - 0.8) < 0.15 && abs(rod.pull - 0.9) < 0.15 && abs(rod.drag - 3) < 1, "\(rod)")
        } else { preconditionFailure("physics fit failed") }
        precondition(abs(slope([(0, 1), (1, 3), (2, 5)]) - 2) < 1e-9)
        precondition(!meterClimbs([(0.1, 1), (0.2, 1), (0.35, 1)]))
        precondition(meterClimbs([(0.1, 0), (0.2, 1), (0.35, 2), (0.5, 3)]))      // real meter
        precondition(!meterClimbs([(0.1, 0), (0.1, 1), (0.1, 2), (0.11, 3)]))     // static XP bar
        precondition(!meterClimbs([(0.7, 0), (0.1, 1), (0.6, 2), (0.05, 3)]))     // flickering glow
        func reelFixture(width: Int, height: Int, bar: Range<Int>?, fish: Int?, background: UInt8,
                         railVisible: Bool = true, dim: Bool = false, caps: Bool = false) -> CGImage {
            let region = reelRegion(width, height)
            let scale = Double(height) / 984
            let originX = Int(region.minX), originY = Int(region.minY)
            let middle = Int(Double(region.height) * 0.69)
            var rgba = Data(repeating: background, count: width * height * 4)
            func paint(_ xs: Range<Int>, _ ys: Range<Int>, _ shade: UInt8) {
                for y in ys {
                    for x in xs {
                        let i = ((originY + middle + Int(Double(y) * scale)) * width + originX + x) * 4
                        rgba[i] = shade
                        rgba[i + 1] = shade == 92 ? 62 : (dim && shade == 83 ? 71 : shade)
                        rgba[i + 2] = shade == 92 ? 54 : (dim && shade == 83 ? 60 : shade)
                    }
                }
            }
            let inset = Int(region.width * 0.06)
            if railVisible { paint(inset..<(Int(region.width) - inset), -15..<16, 28) }
            if caps {
                let cap = Int(region.width * 0.042)
                for x in [cap, Int(region.width) - 1 - cap] { paint((x - 3)..<(x + 4), -3..<4, 92) }
            }
            if let bar { paint(bar, -18..<19, dim ? 83 : 219) }
            if let fish { paint((fish - 2)..<(fish + 3), -16..<16, 2) }
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!,
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                           provider: CGDataProvider(data: rgba as CFData)!, decode: nil, shouldInterpolate: false,
                           intent: .defaultIntent)!
        }
        for background: UInt8 in [85, 165] {
            let clean = reelFixture(width: 1710, height: 984, bar: 225..<535, fish: 388, background: background)
            guard let reading = observeReel(clean).reading else { preconditionFailure("Clean reel geometry") }
            precondition(abs(reading.fish - 0.493) < 0.025 && abs(reading.bar - 0.482) < 0.025)
            let covered = reelFixture(width: 1710, height: 984, bar: 225..<535, fish: nil, background: background)
            precondition(observeReel(covered).trackVisible && observeReel(covered).reading == nil)
            let gone = reelFixture(width: 1710, height: 984, bar: nil, fish: nil, background: background, railVisible: false)
            guard case .absent = observeReel(gone) else { preconditionFailure("Missing reel geometry") }
        }
        let darkReel = reelFixture(width: 1710, height: 984, bar: 270..<518, fish: 393,
                                   background: 0, railVisible: false, caps: true)
        precondition(observeReel(darkReel).reading.map { abs($0.barWidth - 0.355) < 0.03 } == true)
        let dimBar = reelFixture(width: 1710, height: 984, bar: 47..<300, fish: 610, background: 170, dim: true)
        precondition(parseServer("https://www.roblox.com/games/16732694052/Fisch?privateServerLinkCode=12345678901234567890")?.code == "12345678901234567890")
        precondition(parseServer("https://www.roblox.com/games/16732694052/Fisch?privateServerLinkCode=987")?.placeID == "16732694052")
        precondition(parseServer("https://www.roblox.com/share?code=ba284e76d460c84486545ff2a0344c45&type=Server")?.share == true)
        precondition(parseServer("roblox://placeId=5&linkCode=42")?.code == "42" && parseServer("not a link") == nil)
        // A prompt that sits on screen is recognized by the middle of the window; other pictures are not.
        let promptShot = reelFixture(width: 1710, height: 984, bar: nil, fish: nil, background: 90, railVisible: false)
        if let template = centreThumbnail(promptShot) {
            precondition(looksLikePrompt(promptShot, template: template))
            precondition(!looksLikePrompt(reelFixture(width: 1710, height: 984, bar: nil, fish: nil, background: 200, railVisible: false), template: template))
        } else { preconditionFailure("thumbnail") }
        // Pitch-black scenery: rail, end caps and marker are invisible, but a solid bar block still proves the track.
        precondition(observeReel(reelFixture(width: 1710, height: 984, bar: 270..<518, fish: nil, background: 0, railVisible: false)).trackVisible)
        guard case .absent = observeReel(reelFixture(width: 1710, height: 984, bar: nil, fish: nil, background: 0, railVisible: false)) else {
            preconditionFailure("Empty black scene must not look like a reel")
        }
        precondition(observeReel(dimBar).reading.map { abs($0.barWidth - 0.365) < 0.025 } == true)
        let resized = reelFixture(width: 1280, height: 720, bar: 165..<191, fish: 176, background: 130)
        precondition(observeReel(resized).reading.map { $0.barWidth < 0.07 } == true)
        print("Steering checks passed.")
        return
    }
    if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--compare-clip" {
        guard let clip = ClipReader(path: CommandLine.arguments[2]) else { exit(1) }
        let every = CommandLine.arguments.count >= 4 ? max(1, Int(CommandLine.arguments[3]) ?? 1) : 1
        print("frame,time,stage,age_ms,legacy,new,legacy_ms,new_ms")
        for i in stride(from: 0, to: clip.frames.count, by: every) {
            guard let image = clip.image(i) else { continue }
            let frame = clip.frames[i]
            let start = CACurrentMediaTime()
            let legacy = sample(image)
            let middle = CACurrentMediaTime()
            let observation = observeReel(image)
            let end = CACurrentMediaTime()
            let status: String
            switch observation {
            case .absent: status = "absent"
            case .uncertain: status = "uncertain"
            case .visible: status = "visible"
            case let .reading(value): status = String(format: "%.3f/%.3f/%.3f", value.bar, value.fish, value.barWidth)
            }
            let oldWidth = Double(image.width) * 0.408
            let old = legacy.map { String(format: "%.3f/%.3f/%.3f", $0.bar / oldWidth, $0.fish / oldWidth, $0.barWidth / oldWidth) } ?? ""
            print(String(format: "%d,%.3f,%@,%.2f,%@,%@,%.3f,%.3f", i, frame.time - clip.frames[0].time,
                         frame.stage, frame.age * 1000, old, status, (middle - start) * 1000, (end - middle) * 1000))
        }
        return
    }
    // --clip-export <clip> <folder> [every]: write the recorded crops as PNGs for inspection.
    if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--clip-export" {
        guard let clip = ClipReader(path: CommandLine.arguments[2]) else { print("Could not read the clip."); exit(1) }
        let (folder, every) = (CommandLine.arguments[3], CommandLine.arguments.count > 4 ? Int(CommandLine.arguments[4]) ?? 1 : 1)
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for index in stride(from: 0, to: clip.frames.count, by: max(1, every)) {
            guard let image = clip.image(index) else { continue }
            for (n, (rect, _)) in clip.frames[index].rects.enumerated() {
                let name = String(format: "%@/%05d_%@_%@.png", folder, index, n == 0 ? "reel" : "cast", clip.frames[index].stage)
                guard let crop = image.cropping(to: rect),
                      let out = CGImageDestinationCreateWithURL(URL(fileURLWithPath: name) as CFURL, "public.png" as CFString, 1, nil) else { continue }
                CGImageDestinationAddImage(out, crop, nil)
                CGImageDestinationFinalize(out)
            }
        }
        print("Exported \(clip.frames.count) frames; first at t=\(clip.frames[0].time).")
        return
    }
    // --sim-reel <fishpaths.json> [push pull drag]: closed-loop test of the real steering functions on recorded fish
    // paths, against a simulated bar (0.14 s input lag, walls). Prints how often the fish stayed inside the bar.
    if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--sim-reel" {
        guard let raw = FileManager.default.contents(atPath: CommandLine.arguments[2]),
              let reels = try? JSONSerialization.jsonObject(with: raw) as? [[String: Any]] else { print("Could not read the fish paths."); exit(1) }
        let args = CommandLine.arguments.dropFirst(3).compactMap(Double.init)
        let truth = args.count >= 3 ? BarPhysics(push: args[0], pull: args[1], drag: args[2]) : BarPhysics(push: 1.0, pull: 1.1, drag: 0.7)
        var (inside, total, exits, perfect) = (0, 0, 0, 0)
        for reel in reels {
            guard let ts = reel["t"] as? [Double], let fishes = reel["fish"] as? [Double], let width = reel["w"] as? Double, ts.count > 20 else { continue }
            let w = min(0.9, max(0.08, width))
            var (bar, speed, trim, acc, held) = (min(1 - w / 2, max(w / 2, fishes[0])), 0.0, 0.0, 0.0, false)
            var sent: [(t: Double, held: Bool)] = [(-1, false)]
            var history: [(t: Double, bar: Double, fish: Double)] = []
            var (n, ok, out, wasOut) = (0, 0, 0, false)
            var t = ts[0]
            for (i, ft) in ts.enumerated() {
                while t < ft { // integrate the bar to this frame
                    let dt = 0.001
                    let h = sent.last { $0.t <= t - 0.14 }?.held ?? false
                    speed += ((h ? truth.push : -truth.pull) - truth.drag * speed) * dt
                    bar += speed * dt
                    if bar < w / 2 || bar > 1 - w / 2 { bar = min(1 - w / 2, max(w / 2, bar)); speed = 0 }
                    t += dt
                }
                let fish = fishes[i]
                history.append((ft, bar, fish)); history.removeAll { ft - $0.t > 0.1 }
                let now = ft + 0.012
                let (error, barSpeed, brake, fishSpeed) = predictReel(history: history, sent: sent, now: now, physics: truth, barWidth: w)
                let duty = brake ?? reelDuty(error: error, barSpeed: barSpeed, trim: trim, barWidth: w, hover: truth.hover, fishSpeed: fishSpeed)
                if duty > 0 && duty < 1 && bar > w / 2 + 0.02 && bar < 1 - w / 2 - 0.02 { trim = min(0.4, max(-0.4, trim + 4 * error * 0.0167)) }
                acc += duty
                let hold = acc >= 0.5
                if hold { acc -= 1 }
                if hold != held { sent.append((now, hold)); held = hold; if sent.count > 60 { sent.removeFirst(30) } }
                if i > 10 { n += 1; let inb = abs(fish - bar) <= w / 2; if inb { ok += 1 }; if !inb && !wasOut { out += 1
                    if CommandLine.arguments.contains("-x") {
                        let past = fishes[max(0, i - 12)]
                        print(String(format: "  exit %@ t=%.2f w=%.2f fish %.2f (0.2s ago %.2f) bar %.2f vbar %+.2f", reel["clip"] as? String ?? "", ft, w, fish, past, bar, speed))
                    } }; wasOut = !inb }
            }
            inside += ok; total += n; exits += out; if out == 0 { perfect += 1 }
            if CommandLine.arguments.contains("-v") { print(String(format: "%@ w=%.2f %d frames inside %.1f%% exits %d", reel["clip"] as? String ?? "", w, n, 100 * Double(ok) / Double(max(1, n)), out)) }
        }
        print(String(format: "inside %.2f%% of %d frames, %d exits, %d of %d reels perfect", 100 * Double(inside) / Double(max(1, total)), total, exits, perfect, reels.count))
        return
    }
    // --cast-clip <clip>: every cast-meter candidate the detector sees, per frame (stage, x, top y, bottom y, fill).
    if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--cast-clip" {
        guard let clip = ClipReader(path: CommandLine.arguments[2]) else { print("Could not read the clip."); exit(1) }
        for (index, frame) in clip.frames.enumerated() where frame.rects.count > 1 {
            guard let image = clip.image(index) else { continue }
            let meters = castFills(image).map { String(format: "%d,%d-%d,%.3f", $0.x, $0.y, $0.bottom, $0.fill) }
            print("\(index) \(String(format: "%.3f", frame.time - clip.frames[0].time)) \(frame.stage) \(meters.joined(separator: " "))")
        }
        return
    }
    if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--record-route" {
        await recordRoute(name: CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "route")
        return
    }
    // --check-dialog <image>...: does each window screenshot show the Disconnected dialog?
    if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--check-blank" {
        for path in CommandLine.arguments.dropFirst(2) {
            guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
            print("\(path.split(separator: "/").last ?? "") \(grayThumbnail(image).map { frameIsBlank($0, previous: nil) } == true ? "blank" : "ok")")
        }
        return
    }
    if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--check-dialog" {
        for path in CommandLine.arguments.dropFirst(2) {
            guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
            print("\(path.split(separator: "/").last ?? "") \(locateDisconnectDialog(image).map { String(format: "yes, Reconnect at %.3f, %.3f", $0.x, $0.y) } ?? "no")")
        }
        return
    }
    if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--set-server" {
        guard let server = parseServer(CommandLine.arguments.dropFirst(2).joined(separator: " ")), let data = try? JSONEncoder().encode(server) else {
            print("That doesn't look like a private server link. Paste the whole link (it contains privateServerLinkCode=...).")
            exit(1)
        }
        try? data.write(to: serverURL)
        print("Saved. Rejoins will go to your private server (game \(server.placeID)).")
        return
    }
    if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--reconnect" {
        // Test the rejoin on demand: leaves the current game, rejoins Fisch, walks the route, equips the rod.
        print(await rejoinFisch(viaPrompt: CommandLine.arguments.contains("prompt")) ? "Rejoined." : "Could not rejoin.")
        return
    }
    if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--play-route" {
        guard let window = robloxWindow() else { print("Roblox window not found."); return }
        NSRunningApplication(processIdentifier: window.pid)?.activate()
        try? await Task.sleep(for: .seconds(1))
        let name = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "route"
        print(await playRoute(name, frame: window.frame) ? "Route played." : "No route saved yet: run ./Fisch --record-route \(name == "route" ? "" : name) first.")
        return
    }
    if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--record" {
        await recordOnly(folder: CommandLine.arguments[2], seconds: CommandLine.arguments.count > 3 ? Double(CommandLine.arguments[3]) ?? 60 : 60)
        return
    }
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--check-reel-image" {
        let url = URL(fileURLWithPath: CommandLine.arguments[2])
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let strip = image.cropping(to: CGRect(x: 23, y: 286, width: 1382, height: 52)),
              let error = readReelStrip(strip).map({ $0.fish - $0.bar }), abs(error - 13) <= 5 else {
            print("Could not read the reel marker from the supplied screenshot.")
            exit(1)
        }
        print("Reel screenshot check passed. Marker offset: \(error) px.")
        return
    }
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--check-cast-image" {
        let url = URL(fileURLWithPath: CommandLine.arguments[2])
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let fill = castFill(image) else { exit(1) }
        print("Cast fill: \(Int(fill * 100))%")
        return
    }
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--check-shake-selected" {
        let url = URL(fileURLWithPath: CommandLine.arguments[2])
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil), let button = shakeButton(image) else {
            print("No shake button found.")
            exit(1)
        }
        print("Shake at \(Int(button.x)), \(Int(button.y)): \(shakeSelected(image, at: button) ? "selected" : "not selected").")
        return
    }
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--check-shake-image" {
        let url = URL(fileURLWithPath: CommandLine.arguments[2])
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let button = shakeButton(image) else {
            print("No shake button found.")
            exit(1)
        }
        print("Shake button at \(Int(button.x)), \(Int(button.y)).")
        return
    }
    let replaying = CommandLine.arguments.count >= 3 && CommandLine.arguments[1] == "--replay"
    if replaying {
        guard let clip = ClipReader(path: CommandLine.arguments[2]) else { print("Could not read the clip."); exit(1) }
        clipReader = clip
        replayClock = clip.frames[0].time
        print("Replaying \(clip.frames.count) frames (\(String(format: "%.1f", clip.frames.last!.time - clip.frames[0].time)) s), \(clip.width)x\(clip.height). No input is sent.")
    }
    let screenAllowed = replaying || CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
    let accessibilityAllowed = replaying || AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    if !screenAllowed { print("Missing Screen Recording permission.") }
    if !accessibilityAllowed { print("Missing Accessibility permission.") }
    // The = toggle reads the keyboard; without this, switching away from Roblox still stops it.
    if !replaying && !(CGPreflightListenEventAccess() || CGRequestListenEventAccess()) {
        print("The = toggle needs Input Monitoring permission (System Settings → Privacy & Security).")
    }
    guard screenAllowed && accessibilityAllowed else {
        print("Enable the missing permission in System Settings → Privacy & Security, then quit and reopen the terminal app.")
        return
    }
    if !replaying { startAntiIdle() }

    let robloxID = "com.roblox.RobloxPlayer"
    var cast: CGPoint? = replaying ? CGPoint(x: 100, y: 100) : nil
    var targetPID: pid_t = 0
    var terminalInput = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    var idlePrompted = false
    var escWasDown = false
    var frames: FrameSource? = clipReader
    var shownStage = ""
    var frameAges: [Double] = []   // how old the frame was at each reel decision
    let capture = SCStreamConfiguration()
    capture.showsCursor = false
    capture.pixelFormat = kCVPixelFormatType_32BGRA
    capture.minimumFrameInterval = CMTime(value: 1, timescale: 60)
    capture.queueDepth = 5
    var held = false
    var stage = "cast"
    var since = Date()
    var lastSeen = Date()
    var reelObservationTime = -Double.infinity
    var missingTrackFrames = 0
    var firstMissingTrack = 0.0
    var reelWidth: Double?
    var pendingBar: (position: Double, width: Double)?
    var reelDimensions: (Int, Int)?
    var sawCastMeter = false
    var pressTime = 0.0
    var fills: [(value: Double, time: Double)] = []
    var castRetryUntil = Date()
    var windowFrame = CGRect.zero
    var lastShakeTime = 0.0
    var shakeCandidate: (x: Double, y: Double, t: Double)?
    var shakeStreak = 0
    var castShakeSeen: (x: Double, y: Double, at: Date)?
    var lastEnter = Date.distantPast
    var lastNavToggle = Date.distantPast
    var navToggles = 0
    var navOn = false                // our estimate of whether Roblox UI navigation is on
    var lastShakeClick: (x: Double, y: Double, at: Date)?
    var pendingFish: Double?
    var lastShakeCheck = Date()
    var covers: [CGRect] = []
    var castCount = 0
    var debugShots = 3
    var debugHold = 0
    // Learned per session: time from letting go to the game freezing the meter (any rod, any machine).
    var releaseLag = 0.05
    var fillTimes: [Double] = []   // seconds from charge start to a good release, learned per session
    var chargeStart = 0.0          // when the game started charging this cast (host time)
    var reelEndedHost = 0.0        // when the last reel ended, until the next cast shows its meter
    var postCatchDelays: [Double] = [] // how long after a catch the game took to accept a cast (catch popup/animation)
    var castPressesSinceReel = 0   // cast clicks since the last reel ended
    var settleWait = 0.4           // wait after a reel before the first cast click: learned, so clicks aren't wasted on the popup
    var untimedCast = false        // this cast was let go by clock or fallback, not on the meter
    var castActivity = false       // a shake or reel happened since the last cast
    var shakeClicks: [(x: Double, y: Double, n: Int)] = [] // clicks per spot this cast
    var releaseFill = 0.0
    var releaseRate = 0.0
    var releaseHost = 0.0
    var landing: [(time: Double, value: Double)] = []
    var landingFrame = 0.0
    var meterTracks: [(meter: CastMeter, readings: [(value: Double, time: Double)])] = []
    var meterLock: Int?
    var meterHeight = 0 // full meter height in px, learned from locked meters; a hidden top makes the visible bar shorter
    var pendingFillTime: Double?
    var meterFrame = 0.0
    var debugReelSaved = 0.0
    var reelCheckTime = 0.0
    var reelFrames = 0
    var reelStartFrames = 0
    var lastFrameTime = 0.0
    var reelHistory: [(t: Double, bar: Double, fish: Double)] = []
    var dutyAccumulator = 0.0
    var reelTrim = 0.0
    var controlsInverted = false   // some reels flip the controls (release moves the bar right): detected when the bar sits stuck away from the fish
    var stuckSince: Double?
    var awaySince: Double?
    var awayHoldoff = 0.0
    var lastZone: (range: ClosedRange<Double>, t: Double)?
    var lastRealFish: Double?
    var lastLogicalHold = false    // what the physics model believes was sent; the physical key is its opposite while inverted
    let recordedSpace: [(t: Double, held: Bool)] = clipReader?.events.compactMap { event in
        switch event.text {
        case "space down": return (event.time, true)
        case "space up": return (event.time, false)
        default: return nil
        }
    } ?? []
    var recordedSpaceCursor = 0
    var replaySpace: [(t: Double, held: Bool)] = []
    var sentInputs: [(t: Double, held: Bool)] = [(0, false)]
    var barLog: [(t: Double, bar: Double)] = []
    var rodPhysics = BarPhysics()
    var physicsFitTime = 0.0
    let heartbeatPath = ProcessInfo.processInfo.environment["FISCH_HEARTBEAT"]
    var lastHeartbeat = Date.distantPast
    var stats = (catches: 0, reels: 0, shakes: 0, recoveries: 0, captureRestarts: 0, restarts: 0)
    var autoRestart = false          // a stall was detected: stop and start again, like pressing = twice
    var autoTries = 0
    var lastAutoTry = Date.distantPast
    var stageSince = Date()
    var recentRestarts: [Date] = []
    var startedAt = Date()
    var lastStatus = Date()
    var emptyCasts = 0               // casts in a row where nothing happened (no shake, no reel)
    var recoveries = 0               // recovery attempts since the last successful reel
    var captureRestarts = 0
    var captureLost = false
    var lastFresh = 0.0
    var focusLostSince: Date?
    var lastReactivate = Date.distantPast

    // Stops fishing and says why (also as a notification, so a stop while you're away isn't silent).
    func halt(_ reason: String, saveScreen: Bool = false) {
        if saveScreen, let frame = try? frames?.latest(),
           let out = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "stuck.png") as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(out, frame.image, nil)
            CGImageDestinationFinalize(out)
        }
        if held {
            if stage == "reel" { reelSpace(false, pid: targetPID) } else if let cast { mouse(false, at: cast, pid: targetPID) }
        }
        held = false
        cast = nil
        frames?.stop()
        frames = nil
        clipWriter?.finish()
        clipWriter = nil
        preventSleep(false)
        print("Fishing stopped (\(reason)). \(stats.catches) fish, \(stats.reels) reels, \(stats.shakes) shakes, \(stats.recoveries) recoveries.")
        notify("Stopped: \(reason)")
    }

    var reconnectFailures = 0   // rejoin attempts since the last fish
    let promptTemplate: PromptTemplate? = (try? Data(contentsOf: promptTemplateURL)).flatMap { try? JSONDecoder().decode(PromptTemplate.self, from: $0) }
    var promptSince: Date?
    var blankSince: Date?
    var lastBlankThumbnail: [UInt8]?
    var lastBlankCheck = Date()
    var lastPromptCheck = Date()
    var reconnectCount = 0
    var lastAliveCheck = Date()

    // Rejoins Fisch through Roblox's deep link, waits for it to load, walks the recorded route to the fishing spot and
    // equips the rod. Returns false if Roblox never came back.
    func reconnect(_ reason: String, viaPrompt: Bool, dialog: Bool = false) async -> Bool {
        print("Reconnecting (\(reason)): rejoining Fisch...")
        notify("Reconnecting: \(reason)")
        if held { if stage == "reel" { reelSpace(false, pid: targetPID) } else if let cast { mouse(false, at: cast, pid: targetPID) } }
        held = false
        frames?.stop()
        frames = nil
        cast = nil
        return await rejoinFisch(viaPrompt: viaPrompt, dialog: dialog)
    }

    // Used where fishing would otherwise give up: a dropped connection looks exactly like "nothing works".
    // Gets back into the game, and keeps trying: each failed attempt (the join failed, the dialog came back, Roblox didn't start)
    // goes round again with a longer wait, alternating clicking through the prompt and the deep link. It gives up after 8
    // attempts in a row with no fish between them.
    func giveUpOrReconnect(_ reason: String, promptPossible: Bool = true, dialog: Bool = false) async {
        if let frame = try? frames?.latest(), let out = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "stuck.png") as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(out, frame.image, nil)
            CGImageDestinationFinalize(out)
        }
        while true {
            reconnectFailures += 1
            if reconnectFailures > 8 {
                halt("could not get back into the game after 8 attempts (\(reason))", saveScreen: false)
                return
            }
            if reconnectFailures > 1 {
                let wait = min(300.0, 15.0 * pow(2.0, Double(reconnectFailures - 2)))
                print("Waiting \(Int(wait)) s before trying again (attempt \(reconnectFailures)/8).")
                try? await Task.sleep(for: .seconds(wait))
            }
            if !(await internetReachable()) {
                print("No internet; waiting for it to come back before rejoining (up to 30 minutes).")
                var back = false
                for _ in 0..<360 {
                    try? await Task.sleep(for: .seconds(5))
                    if await internetReachable() { back = true; break }
                }
                guard back else { halt("the internet did not come back within 30 minutes"); return }
                print("Internet is back.")
            }
            // The deep link first: it is what `./Fisch --reconnect` does, and it works. Pressing Reconnect on the dialog tended to
            // leave Roblox on a blank window. If the link fails, the next attempt clicks through the prompt, and so on.
            let viaPrompt = promptPossible && (hasRoute("rejoin") || dialog) && reconnectFailures % 2 == 0
            reconnectCount += 1
            if await reconnect(reason, viaPrompt: viaPrompt, dialog: dialog) {
                autoRestart = true
                autoTries = 0
                recentRestarts = []
                recoveries = 0
                emptyCasts = 0
                captureRestarts = 0
                stage = "cast"
                return // if the join failed, the dialog shows up again and this runs again
            }
            print("That rejoin attempt failed.")
        }
    }

    func reopenCapture() async -> Bool {
        frames?.stop()
        frames = nil
        guard let window = robloxWindow(), let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let game = content.windows.first(where: { $0.windowID == window.id }) else { return false }
        robloxWindowID = window.id
        capture.width = Int(window.frame.width)
        capture.height = Int(window.frame.height)
        guard let stream = try? FrameStream(filter: SCContentFilter(desktopIndependentWindow: game), config: capture),
              (try? await stream.start()) != nil else { return false }
        frames = stream
        windowFrame = window.frame
        targetPID = window.pid
        return true
    }

    while true {
        if cast == nil {
            // Waiting: start on Return here, or on = pressed in Roblox; = stops it too. Neither Roblox nor Fisch uses =,
            // so the toggle never does anything in the game (Escape opens Roblox's menu; Fisch uses `).
            if !idlePrompted && !autoRestart {
                print("Equip your rod and face water. Press = in Roblox (or Return here) to start; type q and Return to quit.")
                idlePrompted = true
            }
            var start = false
            if autoRestart {
                if wallNow().timeIntervalSince(lastAutoTry) < 3 { try? await Task.sleep(for: .milliseconds(100)); continue }
                lastAutoTry = wallNow()
                autoTries += 1
                if autoTries > 10 {
                    autoRestart = false
                    print("Could not restart after 10 tries; press = in Roblox to start again.")
                    notify("Could not restart; press = in Roblox")
                    continue
                }
                bringRobloxForward()
                try? await Task.sleep(for: .milliseconds(400))
                start = true
            }
            if poll(&terminalInput, 1, 0) > 0 {
                guard let command = readLine(), command.lowercased() != "q" else { return }
                start = command.isEmpty
            }
            let escDown = CGEventSource.keyState(.combinedSessionState, key: 24) // kVK_ANSI_Equal (=)
            let robloxInFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == robloxID
            if escDown && !escWasDown && robloxInFront {
                start = true
            }
            escWasDown = escDown
            guard start else {
                try? await Task.sleep(for: .milliseconds(20))
                continue
            }
            idlePrompted = false
            let restarting = autoRestart
            guard let roblox = NSRunningApplication.runningApplications(withBundleIdentifier: robloxID).first,
                  roblox.activate() else {
                print("Could not focus Roblox. Open the game first.")
                continue
            }
            for _ in 0..<40 where NSWorkspace.shared.frontmostApplication?.processIdentifier != roblox.processIdentifier {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == roblox.processIdentifier,
                  let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
                  let window = windows.first(where: {
                      $0[kCGWindowOwnerPID as String] as? pid_t == roblox.processIdentifier &&
                      $0[kCGWindowLayer as String] as? Int == 0
                  }),
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else {
                print("Could not find the active Roblox window.")
                continue
            }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                guard let id = window[kCGWindowNumber as String] as? CGWindowID, { robloxWindowID = id; return true }(),
                      let game = content.windows.first(where: { $0.windowID == id }) else {
                    print("Roblox window is unavailable for capture.")
                    continue
                }
                capture.width = Int(frame.width)
                capture.height = Int(frame.height)
                let stream = try FrameStream(filter: SCContentFilter(desktopIndependentWindow: game), config: capture)
                try await stream.start()
                frames = stream
            } catch {
                print("Could not prepare Roblox capture: \(error.localizedDescription)")
                continue
            }
            targetPID = roblox.processIdentifier
            windowFrame = frame
            // shortcut: covering windows are checked once at start; restart if you move windows over Roblox.
            (cast, covers) = uncoveredPoint(in: frame, pid: roblox.processIdentifier)
            stage = "cast"
            reelHistory = []
            barLog = []
            reelWidth = nil
            reelStartFrames = 0
            missingTrackFrames = 0
            pendingFish = nil
            since = wallNow()
            castRetryUntil = wallNow() + 5
            if clipWriter == nil, let folder = ProcessInfo.processInfo.environment["FISCH_RECORD"] {
                clipWriter = ClipWriter(folder: folder)
                if let clipWriter { print("Recording to \(clipWriter.path)") }
            }
            autoRestart = false
            autoTries = 0
            stageSince = wallNow()
            if !replaying && restarting {
                preventSleep(true)
                captureLost = false
                lastFresh = hostTime()
                focusLostSince = nil
                emptyCasts = 0
            } else if !replaying {
                preventSleep(true)
                (stats, startedAt, lastStatus, emptyCasts, recoveries, captureRestarts) = ((0, 0, 0, 0, 0, 0), wallNow(), wallNow(), 0, 0, 0)
                captureLost = false
                lastFresh = hostTime()
                focusLostSince = nil
            }
            print(restarting ? "Restarted." : "Fishing started; the Mac stays awake and problems are retried. Press = again to stop.")
            if noShakes && !restarting { print("Shakes are OFF (--no-shakes): not looking for or pressing SHAKE buttons.") }
        }

        if let point = cast, !replaying {
            let closed = NSWorkspace.shared.frontmostApplication?.processIdentifier != targetPID
            // React to a new press only: the press that started fishing may still be held down.
            let escNow = CGEventSource.keyState(.combinedSessionState, key: 24) // kVK_ANSI_Equal (=)
            let escape = escNow && !escWasDown
            escWasDown = escNow
            let typed = !closed && !escape && poll(&terminalInput, 1, 0) > 0
            if closed && !escape {
                if focusLostSince == nil {
                    focusLostSince = wallNow()
                    if held { if stage == "reel" { reelSpace(false, pid: targetPID) } else { mouse(false, at: point, pid: targetPID) } }
                    held = false
                    print("Roblox lost focus to \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"); pausing and trying to bring it back.")
                }
                if wallNow().timeIntervalSince(focusLostSince ?? wallNow()) > 900 {
                    halt("Roblox has been out of focus for 15 minutes")
                    continue
                }
                if wallNow().timeIntervalSince(lastReactivate) > 4 {
                    lastReactivate = wallNow()
                    bringRobloxForward()
                }
                try? await Task.sleep(for: .milliseconds(250))
                continue
            }
            if !closed, focusLostSince != nil {
                focusLostSince = nil
                print("Roblox is back in front; resuming.")
                stage = "cast"
                since = wallNow()
                lastFresh = hostTime()
            }
            if closed || escape || typed {
                if held {
                    if stage == "reel" { reelSpace(false, pid: targetPID) }
                    else { mouse(false, at: point, pid: targetPID) }
                }
                held = false
                cast = nil
                frames?.stop()
                frames = nil
                clipWriter?.finish()
                if let clipWriter { print("Clip saved: \(clipWriter.path) (\(clipWriter.dropped) frames dropped)") }
                clipWriter = nil
                let ages = frameAges.sorted()
                if debugDir != nil, !ages.isEmpty { print(String(format: "Reel decisions: %d, frame age median %.0f ms, p95 %.0f ms.", ages.count, ages[ages.count / 2] * 1000, ages[ages.count * 95 / 100] * 1000)) }
                preventSleep(false)
                print("Fishing stopped (\(escape ? "=" : closed ? "Roblox lost focus to \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")" : "Terminal input")). \(stats.catches) fish, \(stats.reels) reels, \(stats.shakes) shakes, \(stats.recoveries) recoveries.")
                escWasDown = escNow // the same press must not start it again; wait for the key to come up
                if typed {
                    guard let command = readLine(), command.lowercased() != "q" else { return }
                }
                continue
            }
        }

        if captureLost, cast != nil, !replaying {
            captureLost = false
            captureRestarts += 1
            stats.captureRestarts += 1
            if captureRestarts > 5 { await giveUpOrReconnect("the screen capture could not be restored"); continue }
            print("Screen capture lost; restarting it (\(captureRestarts)/5).")
            if held {
                if stage == "reel" { reelSpace(false, pid: targetPID) } else if let cast { mouse(false, at: cast, pid: targetPID) }
            }
            held = false
            try? await Task.sleep(for: .seconds(3))
            if await reopenCapture() {
                stage = "cast"
                since = wallNow()
                lastFresh = hostTime()
                print("Screen capture restored.")
            } else {
                captureLost = true
            }
            continue
        }

        if cast != nil, !replaying, wallNow().timeIntervalSince(lastAliveCheck) > 2 {
            lastAliveCheck = wallNow()
            if NSRunningApplication.runningApplications(withBundleIdentifier: robloxID).isEmpty {
                await giveUpOrReconnect("Roblox closed", promptPossible: false)
                continue
            }
        }

        // A disconnect prompt that just sits there: same picture of the middle of the window for a long time.
        if cast != nil, !replaying, wallNow().timeIntervalSince(lastPromptCheck) > 2 {
            lastPromptCheck = wallNow()
            if let frame = try? frames?.latest(), hostTime() - frame.time < 0.5,
               disconnectDialogShowing(frame.image) || promptTemplate.map({ looksLikePrompt(frame.image, template: $0) }) == true {
                promptSince = promptSince ?? wallNow()
                if wallNow().timeIntervalSince(promptSince ?? wallNow()) > 12 {
                    promptSince = nil
                    await giveUpOrReconnect("the disconnect dialog has been showing for 12 s", dialog: true)
                    continue
                }
            } else {
                promptSince = nil
            }
        }

        // A window that stays blank (flat dark, nothing drawn) for long is a broken client: restart Roblox.
        if cast != nil, !replaying, wallNow().timeIntervalSince(lastBlankCheck) > 3 {
            lastBlankCheck = wallNow()
            if let frame = try? frames?.latest(), hostTime() - frame.time < 0.5, let thumbnail = grayThumbnail(frame.image),
               frameIsBlank(thumbnail, previous: lastBlankThumbnail) {
                lastBlankThumbnail = thumbnail
                blankSince = blankSince ?? wallNow()
                if wallNow().timeIntervalSince(blankSince ?? wallNow()) > 90 {
                    blankSince = nil
                    await giveUpOrReconnect("the Roblox window has been blank for 90 s", promptPossible: false)
                    continue
                }
            } else {
                blankSince = nil
                lastBlankThumbnail = (try? frames?.latest()).flatMap { grayThumbnail($0.image) }
            }
        }

        // Pressing = twice clears most stalls, so do exactly that when one stage has gone on far too long.
        if cast != nil, !replaying, focusLostSince == nil {
            let limit: Double = (stage == "reel" ? 180 : stage == "bite" ? 150 : 40) * stallScale
            let stalled = wallNow().timeIntervalSince(stageSince)
            if stalled > limit {
                recentRestarts.append(wallNow())
                recentRestarts.removeAll { wallNow().timeIntervalSince($0) > 900 }
                if recentRestarts.count > 5 {
                    await giveUpOrReconnect("it keeps stalling in \(stage)")
                    continue
                }
                print("Stalled in \(stage) for \(Int(stalled)) s; restarting (like pressing = twice).")
                stats.restarts += 1
                if held { if stage == "reel" { reelSpace(false, pid: targetPID) } else if let cast { mouse(false, at: cast, pid: targetPID) } }
                held = false
                frames?.stop()
                frames = nil
                cast = nil
                autoRestart = true
                autoTries = 0
                stage = "cast"
                continue
            }
        }

        if let point = cast, let reader = frames {
            let now = wallNow()
            // A stream that quietly stops delivering frames would stall the loop forever; treat it as a lost capture.
            if !replaying {
                if let latest = try? reader.latest(), hostTime() - latest.time < 0.5 { lastFresh = hostTime() }
                else if hostTime() - lastFresh > 10 { captureLost = true; continue }
            }
            if let clock = replayClock {
                while recordedSpaceCursor < recordedSpace.count, recordedSpace[recordedSpaceCursor].t <= clock {
                    replaySpace.append(recordedSpace[recordedSpaceCursor])
                    recordedSpaceCursor += 1
                }
                while replaySpace.count > 1, replaySpace[1].t < clock - 4 { replaySpace.removeFirst() }
            }
            // Only the input in the recording can explain motion in its frames.
            let physicalInputs = recordedSpace.isEmpty ? sentInputs : replaySpace
            if let writer = clipWriter, let frame = try? reader.latest() {
                let (w, h) = (frame.image.width, frame.image.height)
                // The cast region is only needed (and only stored) around casts and when the reel reading is lost.
                let casting = stage != "bite" && stage != "reel" || releaseHost > 0 || (stage == "reel" && now.timeIntervalSince(lastSeen) > 0.1)
                writer.frame(frame.image, time: frame.time, stage: stage, age: CACurrentMediaTime() - frame.time,
                             rects: casting ? [reelRegion(w, h), castRegion(w, h)] : [reelRegion(w, h)])
            }
            switch stage {
            case "cast":
                // Look before casting: a reel can already be running (macro restarted mid-catch).
                guard let frame = try? reader.latest() else {
                    if now.timeIntervalSince(since) >= 3 { captureLost = true }
                    break
                }
                guard hostTime() - frame.time < 0.2 else { break }
                let observation = observeReel(frame.image)
                if observation.trackVisible {
                    print("Reel already in progress; steering it.")
                    stage = "reel"
                    lastSeen = now
                    break
                }
                if case .uncertain = observation, now.timeIntervalSince(since) < 0.3 { break }
                sawCastMeter = false
                fills = []
                reelFrames = 0
                untimedCast = false
                meterTracks = []
                meterLock = nil
                pendingFillTime = nil
                debugHold = 0
                if navOn { // a shake sequence that ended without a reel: don't cast with UI navigation still on
                    pressKey(42, pid: targetPID)
                    navOn = false
                    try? await Task.sleep(for: .milliseconds(120))
                }
                mouse(true, at: point, pid: targetPID)
                held = true
                pressTime = hostTime()
                chargeStart = pressTime // a fresh press starts the charge
                if reelEndedHost > 0 { castPressesSinceReel += 1 }
                since = now
                stage = "casting"
            case "casting":
                // A shake button means the line is already out (the cast went through without a readable meter):
                // stop waiting for a meter and go click it. Checked every 0.25 s; the detector is too slow per frame.
                // A button only counts when the same spot shows it on two checks in a row: textured scenery (a grassy hill) throws
                // up a different false ring every frame, which used to end the cast before it started.
                var shakeConfirmed = false
                if !noShakes, now.timeIntervalSince(lastShakeCheck) >= 0.25, let frame = try? reader.latest() {
                    if let shake = seeShake(frame) {
                        if let prev = castShakeSeen, now.timeIntervalSince(prev.at) <= 0.6, hypot(prev.x - shake.point.x, prev.y - shake.point.y) <= 12 {
                            shakeConfirmed = true
                        } else {
                            castShakeSeen = (shake.point.x, shake.point.y, now)
                        }
                    } else {
                        castShakeSeen = nil
                    }
                }
                if shakeConfirmed {
                    lastShakeCheck = now
                    castShakeSeen = nil
                    print("Shake showing; the line is out.")
                    if held { mouse(false, at: point, pid: targetPID) }
                    held = false
                    since = wallNow()
                    stage = "bite"
                    reelStartFrames = 0
                    navToggles = 0
                    castCount += 1
                    shakeClicks = []
                    break
                } else if now.timeIntervalSince(lastShakeCheck) >= 0.25 {
                    lastShakeCheck = now
                }
                // A brief reel misread can land here mid-reel: go back to steering if the reel is really still up.
                // Needs 6 frames in a row: the reel flickers as it closes, and each bounce would restart the cast.
                if let frame = try? reader.latest(), frame.time > reelCheckTime {
                    reelCheckTime = frame.time
                    reelFrames = hostTime() - frame.time < 0.2 && observeReel(frame.image).reading != nil ? reelFrames + 1 : 0
                    if reelFrames >= 6 { // a fading reel shows for a few frames after the catch; don't bounce back into it
                        if held { mouse(false, at: point, pid: targetPID) }
                        held = false
                        stage = "reel"
                        lastSeen = now
                        break
                    }
                }
                var ready = false
                if debugDir != nil, let frame = try? reader.latest(), frame.time - pressTime >= 0.1 * Double(debugHold) {
                    saveDebug(frame.image, "cast\(castCount + 1)_hold\(debugHold)")
                    debugHold += 1
                }
                // Only frames captured after the press, each read once, so the fill rate is real. Follow every
                // meter-like candidate by position and lock onto the one that climbs (the real meter rises steadily;
                // celebration graphics sit still or jump around).
                if let frame = try? reader.latest(), frame.time >= pressTime, frame.time > meterFrame {
                    meterFrame = frame.time
                    var candidates = castFills(frame.image).map { c -> CastMeter in
                        let h = c.bottom - c.y
                        // Something covering the top (a popup) shortens the bar and inflates the fill: rescale to full height.
                        guard meterHeight > 0, h < meterHeight * 94 / 100, h > meterHeight / 2 else { return c }
                        return CastMeter(x: c.x, y: c.bottom - meterHeight, bottom: c.bottom, fill: c.fill * Double(h) / Double(meterHeight))
                    }
                    let order = meterTracks.indices.sorted { ($0 == meterLock ? 0 : 1, $0) < ($1 == meterLock ? 0 : 1, $1) }
                    for i in order {
                        let meter = meterTracks[i].meter
                        let matches = candidates.indices.compactMap { j in
                            meter.distance(to: candidates[j], scale: frame.image.height).map { (j, $0) }
                        }
                        guard let match = matches.min(by: { $0.1 < $1.1 }) else { continue }
                        let candidate = candidates.remove(at: match.0)
                        if let last = meterTracks[i].readings.last, candidate.fill >= castTarget,
                           candidate.fill - last.value > 0.10 + 3.5 * (frame.time - last.time) { continue }
                        meterTracks[i].meter = candidate
                        meterTracks[i].readings.append((candidate.fill, frame.time))
                    }
                    meterTracks.append(contentsOf: candidates.map { ($0, [($0.fill, frame.time)]) })
                    // Jittering scenery can pass the climb test early; the real meter rises far more, so switch to it.
                    func rise(_ i: Int) -> Double {
                        let values = meterTracks[i].readings.map(\.value)
                        return (values.max() ?? 0) - (values.min() ?? 0)
                    }
                    if let best = meterTracks.indices.filter({ meterClimbs(meterTracks[$0].readings) }).max(by: { rise($0) < rise($1) }),
                       meterLock == nil || (best != meterLock && rise(best) >= rise(meterLock!) + 0.1) {
                        meterLock = best
                    }
                }
                if let lock = meterLock, case let track = meterTracks[lock],
                   let fill = track.readings.last?.value, track.readings.last?.time == meterFrame, fills.last?.time != meterFrame {
                    fills = track.readings
                    meterHeight = track.meter.bottom - track.meter.y
                    sawCastMeter = true
                    if reelEndedHost > 0 {
                        // First cast since the catch to show a meter. If it needed retries, the time it took is how long the
                        // popup blocks casting: wait that long next time. If it worked first go, probe a little sooner.
                        if castPressesSinceReel > 1 {
                            postCatchDelays.append(min(4, max(0, chargeStart - reelEndedHost)))
                            if postCatchDelays.count > 5 { postCatchDelays.removeFirst() }
                            settleWait = min(3, max(settleWait, postCatchDelays.sorted()[postCatchDelays.count / 2] - 0.2))
                        } else {
                            settleWait = max(0.4, settleWait - 0.15)
                        }
                        reelEndedHost = 0
                        castPressesSinceReel = 0
                    }
                    if debugDir != nil { print(String(format: "  fill %.3f  t+%.3f", fill, meterFrame - pressTime)) }
                    // The meter falls back after peaking; once it's dropping, the best moment has passed.
                    // Only trust a drop near the top that lasts two readings: catch effects cause one-frame misreads.
                    let peak = fills.map(\.value).max() ?? fill
                    // Falling = 3 readings in a row, each lower, a real drop, all well below the peak (see-through
                    // meters jitter). The peak must have been climbed into: a lone high first reading is a leftover
                    // frozen meter from the previous cast, not this one.
                    let last3 = fills.suffix(3).map(\.value)
                    let peakAt = fills.firstIndex { $0.value == peak } ?? 0
                    let climbed = peakAt >= 2 && fills[peakAt - 2].value < fills[peakAt - 1].value && fills[peakAt - 1].value < peak
                    let falling = climbed && peak >= 0.7 && last3.count == 3 && last3[0] > last3[1] && last3[1] > last3[2]
                        && last3[0] - last3[2] >= 0.04 && last3.allSatisfy { $0 < peak - 0.08 }
                    // Smooth meters (Artisan: ~+3%/frame, top held only ~0.07 s) need releasing just before the top so the
                    // release lands on it; stepped meters (Plastic: +9% every ~0.09 s) are released on the top step.
                    let recent = fills.suffix(4).map(\.value)
                    let smooth = recent.count == 4 && zip(recent, recent.dropFirst()).allSatisfy { $0 < $1 }
                    let rate = smooth ? slope(fills.suffix(4).map { ($0.time, $0.value) }) : 0
                    ready = fill + rate * releaseLag >= castTarget + 0.015 || (!smooth && fill >= castTarget) || falling
                } else if sawCastMeter, fills.count >= 4, let last = fills.last, hostTime() - last.time > 0.1, hostTime() - last.time < 0.9,
                          case let recent = Array(fills.suffix(4)), zip(recent, recent.dropFirst()).allSatisfy({ $0.value < $1.value }),
                          case let rate = slope(recent.map { ($0.time, $0.value) }), rate > 0.3, last.value > 0.4 {
                    // Something covers the meter mid-climb (the bar vanishes): carry on at the speed it was rising.
                    ready = last.value + rate * (hostTime() - last.time + releaseLag) >= castTarget + 0.015
                }
                let waited = wallNow().timeIntervalSince(since)
                // The meter fills in about the same time every cast with a given rod, so once a few visible casts
                // have taught that time, a hidden meter (a bright caught fish shown right over it) is timed by clock.
                let sortedFills = fillTimes.sorted()
                let learned = sortedFills.count >= 2 ? sortedFills[sortedFills.count / 2] : nil
                if !sawCastMeter, let learned, hostTime() - chargeStart >= learned - releaseLag {
                    print(String(format: "Released on learned timing (%.2f s; meter hidden).", learned))
                    untimedCast = true
                } else if !sawCastMeter && learned == nil && waited >= 0.6 && wallNow() < castRetryUntil {
                    // Click likely landed during the catch animation; let go and try again shortly.
                    mouse(false, at: point, pid: targetPID)
                    held = false
                    stage = "settle"
                    since = wallNow()
                    break
                }
                // Slow rods can take over a second to fill, so once the meter is seen only give up if it vanishes.
                let meterLost = sawCastMeter && hostTime() - (fills.last?.time ?? 0) > 0.4
                guard untimedCast || ready || meterLost || waited >= (sawCastMeter ? 4 : (learned == nil ? 0.8 : 2.5)) else { break }
                if untimedCast {
                    // already reported above
                } else if ready, let last = fills.last {
                    print("Released at \(Int(last.value * 100))%.")
                    // Learn how long the meter takes to reach its top, from casts seen from near empty (charge began at
                    // our press). Projected from the meter's own speed, not from when we let go, so the clock can't
                    // drift along with our release decisions.
                    let rate = fills.count >= 4 ? slope(fills.suffix(4).map { ($0.time, $0.value) }) : 0
                    if let first = fills.first, first.value < 0.4, rate > 0.3 {
                        pendingFillTime = last.time - pressTime + max(0, castTarget + 0.015 - last.value) / rate
                    }
                } else {
                    untimedCast = true
                    print("Released on fallback.")
                    if !sawCastMeter {
                        print("No cast meter appeared. If the rod did not cast, equip it in Roblox and restart fishing.")
                    }
                }
                mouse(false, at: point, pid: targetPID)
                held = false
                releaseHost = ready && !untimedCast ? hostTime() : 0
                releaseFill = fills.last?.value ?? 0
                releaseRate = fills.count >= 4 ? slope(fills.suffix(4).map { ($0.time, $0.value) }) : 0
                landing = []
                landingFrame = 0
                since = wallNow()
                stage = "bite"
                reelStartFrames = 0
                navToggles = 0
                castCount += 1
                shakeClicks = []
                castActivity = false
                debugShots = debugDir == nil ? 3 : 0
            case "bite", "reel":
                // After letting go the meter freezes where the game registered the release. Reading that tells us
                // the real input lag; learn it from casts that missed the top (a hit on the top hides the exact lag).
                if releaseHost > 0, let frame = try? reader.latest(), frame.time > landingFrame {
                    landingFrame = frame.time
                    if hostTime() - releaseHost > 0.5 {
                        releaseHost = 0
                    } else if frame.time >= releaseHost, let lock = meterLock,
                              let value = castFills(frame.image).first(where: {
                                  meterTracks[lock].meter.distance(to: $0, scale: frame.image.height) != nil
                              })?.fill {
                        landing.append((frame.time, value))
                        let last3 = landing.suffix(3)
                        if last3.count == 3, last3.allSatisfy({ abs($0.value - value) < 0.006 }), let first = last3.first {
                            // Real delay = how far the meter kept moving after we let go, over its speed. (Timing the
                            // freeze overstates it: the freeze is only seen a few frames later.)
                            let rising = releaseRate > 0.3 && value >= releaseFill - 0.02
                            let lag = rising ? max(0, (value - releaseFill) / releaseRate) : first.time - releaseHost
                            print(String(format: "Landed at %d%% (released at %d%%, delay %.0f ms).", Int(value * 100), Int(releaseFill * 100), lag * 1000))
                            // A "landing" far below where we let go is some other bar seen after the cast, not this one.
                            let plausible = value > releaseFill - 0.3
                            if plausible, let pendingFillTime {
                                fillTimes.append(pendingFillTime)
                                if fillTimes.count > 9 { fillTimes.removeFirst() }
                            }
                            if value < castTarget, rising, plausible { releaseLag = min(0.12, 0.6 * releaseLag + 0.4 * lag) }
                            // Landed below where we let go: the meter had already peaked and was falling, so we
                            // let go too late. Lead a little more next time.
                            if value < castTarget, plausible, value < releaseFill - 0.02 { releaseLag = min(0.12, releaseLag + 0.03) }
                            releaseHost = 0
                        }
                    }
                }
                if debugShots < 3, now.timeIntervalSince(since) >= 0.35 * Double(debugShots),
                   let frame = try? reader.latest() {
                    saveDebug(frame.image, "cast\(castCount)_\(debugShots)")
                    debugShots += 1
                }
                do {
                    // A reel must show on 3 frames in a row before it counts as started: a white flash or scenery can
                    // pass for one for a frame, and a false start ends in "holding into the next cast" mid-bite.
                    let latest = try reader.latest()
                    var seen: ReelReading?
                    if let frame = latest, frame.time > reelObservationTime, hostTime() - frame.time < 0.2 {
                        if frame.time - reelObservationTime > 0.15 {
                            pendingBar = nil
                            missingTrackFrames = 0
                            reelStartFrames = 0
                            pendingFish = nil
                        }
                        reelObservationTime = frame.time
                        let dimensions = (frame.image.width, frame.image.height)
                        if reelDimensions.map({ $0 != dimensions }) ?? true {
                            reelDimensions = dimensions
                            reelWidth = nil
                            reelHistory = []
                            barLog = []
                            pendingFish = nil
                            reelStartFrames = 0
                            missingTrackFrames = 0
                        }
                        let last = reelHistory.last
                        let age = last.map { frame.time - $0.t } ?? 0
                        let expectedBar = last.map {
                            var bar = $0.bar
                            var speed = slope(reelHistory.map { ($0.t, $0.bar) })
                            advanceReelBar(&bar, speed: &speed, from: $0.t, to: $0.t + min(0.12, age),
                                           sent: physicalInputs, physics: rodPhysics, barWidth: reelWidth ?? 0)
                            return min(1, max(0, bar))
                        }
                        let observation = observeReel(frame.image,
                                                      expectedBar: age < 0.18 ? expectedBar : nil,
                                                      expectedWidth: age < 0.35 ? reelWidth : nil, expectedFish: age < 0.5 ? last?.fish : nil, fishAge: age, minBarWidth: 0.035, // a red-zone hit leaves a bar ~0.05 wide; thin scenery slivers (~0.02) still are not bars
                                                     
                                                      motionTolerance: 0.04 + min(age, 0.18) * 1.8)
                        seen = observation.reading
                        if let reading = seen, let last, age >= 0.18,
                           abs(reading.bar - last.bar) > 0.10 ||
                               reelWidth.map({ abs(reading.barWidth - $0) > max(0.035, $0 * 0.18) }) == true {
                            if let pending = pendingBar, abs(pending.position - reading.bar) < 0.035,
                               abs(pending.width - reading.barWidth) < 0.035 {
                                reelWidth = nil
                                reelHistory = []
                                barLog = []
                                pendingBar = nil
                            } else {
                                pendingBar = (reading.bar, reading.barWidth)
                                seen = nil
                            }
                        } else {
                            pendingBar = nil
                        }
                        if seen == nil { pendingFish = nil }
                        if case .absent = observation {
                            if missingTrackFrames == 0 { firstMissingTrack = frame.time }
                            missingTrackFrames += 1
                        } else {
                            missingTrackFrames = 0
                        }
                        if stage == "bite" { reelStartFrames = seen == nil ? 0 : reelStartFrames + 1 }
                    }
                    if let frame = latest, let reading = seen, stage == "reel" || reelStartFrames >= 3 {
                        if frame.time > lastFrameTime {
                            let dt = min(0.05, frame.time - lastFrameTime)
                            lastFrameTime = frame.time
                            if stage != "reel" {
                                reelHistory = []; dutyAccumulator = 0; reelTrim = 0
                                sentInputs = [(frame.time, held)]; barLog = []; reelWidth = nil; pendingFish = nil; controlsInverted = false; stuckSince = nil; awaySince = nil; awayHoldoff = 0; lastLogicalHold = held; lastZone = nil; lastRealFish = nil
                            }
                            let width = Double(frame.image.width) * 0.408
                            let (bar, realFish) = (reading.bar, reading.fish)
                            if let zone = redZone(frame.image) { lastZone = (zone, frame.time) }
                            let zoneNow = lastZone.flatMap { frame.time - $0.t < 0.15 ? $0.range : nil }
                            let fish = dodgeAim(fish: realFish, width: reelWidth ?? reading.barWidth, zone: zoneNow)
                            if let last = reelHistory.last, let lastReal = lastRealFish, abs(realFish - lastReal) > 0.2, frame.time - last.t < 0.15,
                               pendingFish.map({ abs($0 - fish) < 0.03 }) != true {
                                pendingFish = fish
                                if held, hostTime() - last.t > 0.10 {
                                    reelSpace(false, pid: targetPID)
                                    held = false
                                    sentInputs.append((hostTime(), false))
                                }
                                break
                            }
                            pendingFish = nil
                            reelWidth = reelWidth.map { 0.9 * $0 + 0.1 * reading.barWidth } ?? reading.barWidth
                            // Keep stationary samples so a stopped fish no longer extrapolates its old speed.
                            lastRealFish = realFish
                            reelHistory.append((frame.time, bar, fish))
                            reelHistory.removeAll { frame.time - $0.t > 0.1 }
                            let hostNow = hostTime()
                            frameAges.append(hostNow - frame.time)
                            if frameAges.count > 20000 { frameAges.removeFirst(10000) }
                            // Learn this rod's physics from the last 3 s, refreshed twice a second; the rod is kept
                            // between reels so later reels start from what was learned.
                            barLog.append((frame.time, bar))
                            barLog.removeAll { frame.time - $0.t > 3.5 }
                            if hostNow - physicsFitTime > 0.75, let fitted = fitBarPhysics(barLog, sent: physicalInputs, barWidth: reelWidth ?? 0) {
                                physicsFitTime = hostNow
                                rodPhysics = BarPhysics(push: 0.85 * rodPhysics.push + 0.15 * fitted.push,
                                                        pull: 0.85 * rodPhysics.pull + 0.15 * fitted.pull,
                                                        drag: 0.85 * rodPhysics.drag + 0.15 * fitted.drag)
                                if debugDir != nil { print(String(format: "  rod physics push %.2f pull %.2f drag %.2f", rodPhysics.push, rodPhysics.pull, rodPhysics.drag)) }
                            }
                            let (error, barSpeed, brake, fishSpeed) = predictReel(history: reelHistory, sent: physicalInputs, now: hostNow, physics: rodPhysics, barWidth: reelWidth ?? 0)
                            let duty = brake ?? reelDuty(error: error, barSpeed: barSpeed, trim: reelTrim,
                                                        barWidth: reelWidth ?? reading.barWidth, hover: rodPhysics.hover, fishSpeed: fishSpeed)
                            // Learn the trim only while not maxed out, so it can't wind up during a long chase.
                            let edge = (reelWidth ?? reading.barWidth) / 2
                            if duty > 0 && duty < 1 && bar > edge + 0.02 && bar < 1 - edge - 0.02 { reelTrim = min(0.4, max(-0.4, reelTrim + 4 * error * dt)) }
                            dutyAccumulator += duty
                            let shouldHold = dutyAccumulator >= 0.5
                            if shouldHold { dutyAccumulator -= 1 }
                            if debugDir != nil {
                                print(String(format: "  reel err %6.1f  vel %7.1f  hold %d  t %.3f  fish %.1f  bar %.1f  w %.1f",
                                             (fish - bar) * width, barSpeed * width, shouldHold ? 1 : 0, frame.time, fish * width, bar * width, (reelWidth ?? reading.barWidth) * width))
                                if frame.time - debugReelSaved >= 0.5 {
                                    saveDebug(frame.image, String(format: "reel%d_%.2f", castCount, frame.time))
                                    debugReelSaved = frame.time
                                }
                            }
                            // Stuck away from the fish with the bar not moving: the controls may be inverted for this reel. Flip, and flip
                            // back if that does not free it either.
                            let barWidthNow = reelWidth ?? reading.barWidth
                            // Flying away from the fish and speeding up while the model says the command should be braking it: the
                            // key mapping is flipped (a hit by a hazard did this). Persistent for 0.28 s, since a normal reversal
                            // needs ~0.14 s of input lag to bite.
                            if hostNow > awayHoldoff && error * barSpeed < 0 && abs(barSpeed) > 0.3 && abs(fish - bar) > barWidthNow / 2 + 0.03 {
                                if awaySince == nil { awaySince = hostNow }
                                if hostNow - (awaySince ?? hostNow) > 0.28 {
                                    controlsInverted.toggle()
                                    awaySince = hostNow
                                    awayHoldoff = hostNow + 0.7 // the flip needs the input lag plus time to turn the bar around
                                    stuckSince = nil
                                    print("Bar flying away from the fish; trying \(controlsInverted ? "inverted" : "normal") controls.")
                                }
                            } else { awaySince = nil }
                            if abs(fish - bar) > barWidthNow / 2 + 0.06 && abs(barSpeed) < 0.15 {
                                if stuckSince == nil { stuckSince = hostNow }
                                if hostNow - (stuckSince ?? hostNow) > 0.8 {
                                    controlsInverted.toggle()
                                    stuckSince = hostNow
                                    awayHoldoff = hostNow + 0.7
                                    print("Bar stuck away from the fish; trying \(controlsInverted ? "inverted" : "normal") controls.")
                                }
                            } else { stuckSince = nil }
                            let physical = shouldHold != controlsInverted
                            if shouldHold != lastLogicalHold {
                                sentInputs.append((hostNow, shouldHold))
                                lastLogicalHold = shouldHold
                                // Keep the last 3 s of inputs (for the physics fit) plus the one before (its state still applies).
                                if let firstRecent = sentInputs.firstIndex(where: { hostNow - $0.t <= 4 }), firstRecent > 1 {
                                    sentInputs.removeFirst(firstRecent - 1)
                                }
                            }
                            if physical != held { reelSpace(physical, pid: targetPID) }
                            held = physical
                        }
                        if stage == "bite", navOn {
                            // With UI navigation on, Space and Enter press whatever is selected (a hotbar slot: it unequips the rod
                            // or equips something else), so switch it off before steering the reel.
                            pressKey(42, pid: targetPID)
                            navOn = false
                            try? await Task.sleep(for: .milliseconds(120))
                        }
                        if stage == "bite" { print("Reel bar detected."); castActivity = true; emptyCasts = 0; stats.reels += 1; recoveries = 0; captureRestarts = 0; reconnectFailures = 0 }
                        stage = "reel"
                        lastSeen = now
                    } else if stage == "reel" && missingTrackFrames >= 4 &&
                                reelObservationTime - firstMissingTrack >= 0.20 &&
                                hostTime() - reelObservationTime < 0.10 {
                        if held { reelSpace(false, pid: targetPID) }
                        held = false
                        stats.catches += 1; print("Reel ended; waiting to recast.")
                        missingTrackFrames = 0
                        reelHistory = []
                        barLog = []
                        reelWidth = nil
                        pendingFish = nil
                        since = now
                        castRetryUntil = now + 5
                        reelEndedHost = hostTime()
                        castPressesSinceReel = 0
                        stage = "settle"
                    } else if stage == "reel" {
                        // Predict only on fresh frames and for a short gap. Predicted positions never train the controller.
                        let time = hostTime()
                        var shouldHold = lastLogicalHold
                        if let last = reelHistory.last, time - last.t <= 0.10 {
                            if latest?.time == reelObservationTime, reelObservationTime > lastFrameTime {
                                lastFrameTime = reelObservationTime
                                let (error, speed, brake, fishSpeed) = predictReel(history: reelHistory, sent: physicalInputs, now: time, physics: rodPhysics, barWidth: reelWidth ?? 0)
                                dutyAccumulator += brake ?? reelDuty(error: error, barSpeed: speed, trim: reelTrim,
                                                                     barWidth: reelWidth ?? 0.2, hover: rodPhysics.hover, fishSpeed: fishSpeed)
                                shouldHold = dutyAccumulator >= 0.5
                                if shouldHold { dutyAccumulator -= 1 }
                            }
                        } else if now.timeIntervalSince(lastSeen) > 0.10 {
                            shouldHold = false
                        }
                        let physical = shouldHold != controlsInverted
                        if shouldHold != lastLogicalHold {
                            sentInputs.append((time, shouldHold))
                            lastLogicalHold = shouldHold
                        }
                        if physical != held {
                            reelSpace(physical, pid: targetPID)
                            held = physical
                        }
                    } else if !noShakes, stage == "bite", let frame = try reader.latest(), frame.time > lastShakeTime,
                              let shake = seeShake(frame) {
                        let button = shake.point
                        // Click only a button seen in the same place on two frames: glare and scenery can pass for
                        // one for a single frame.
                        // Three frames in a row, in the same place: one or two can be glare, and textured scenery throws up a
                        // different false ring each frame.
                        if let prev = shakeCandidate, frame.time > prev.t, frame.time - prev.t <= 0.25, hypot(prev.x - button.x, prev.y - button.y) <= 12 {
                            shakeStreak += 1
                        } else {
                            shakeStreak = 1
                        }
                        shakeCandidate = (button.x, button.y, frame.time)
                        guard shakeStreak >= 3 else { break }
                        shakeCandidate = nil
                        shakeStreak = 0
                        // Prefer Roblox UI navigation: Enter presses the selected shake, so background and covering
                        // windows don't matter. Enter is only sent while the shake shows the selection ring, so it
                        // can never press another button (like the menu). If navigation won't select it, click.
                        if shake.selected {
                            navOn = true // the selection ring is only there while UI navigation is on
                            if now.timeIntervalSince(lastEnter) >= 0.12 {
                                pressKey(36, pid: targetPID) // Return
                                lastEnter = now
                                stats.shakes += 1; print("Shake pressed with Enter at \(Int(button.x)), \(Int(button.y)).")
                                castActivity = true; emptyCasts = 0
                                lastShakeTime = hostTime()
                            }
                            break
                        }
                        // A shake still in the same spot well after we clicked it means the click didn't land (e.g. a
                        // window over Roblox): go back to trying keyboard navigation instead of stalling.
                        if let clicked = lastShakeClick, hypot(clicked.x - button.x, clicked.y - button.y) <= 12,
                           now.timeIntervalSince(clicked.at) > 0.8 {
                            navToggles = 0
                            lastShakeClick = nil
                        }
                        if navToggles < 2 && now.timeIntervalSince(lastNavToggle) > 0.35 {
                            pressKey(42, pid: targetPID) // \ toggles UI navigation; a second try covers it having been on
                            navOn.toggle()
                            navToggles += 1
                            lastNavToggle = now
                            break
                        }
                        // Real shakes move once pressed. One still in place after 3 clicks can't be hit (or isn't a
                        // shake): leave it; the fish still bites without it.
                        let spot = shakeClicks.firstIndex { hypot($0.x - button.x, $0.y - button.y) <= 20 }
                        if let spot, shakeClicks[spot].n >= 3 { break }
                        if let spot { shakeClicks[spot].n += 1 } else { shakeClicks.append((button.x, button.y, 1)) }
                        let scale = windowFrame.width / Double(frame.image.width)
                        let target = CGPoint(x: windowFrame.minX + button.x * scale, y: windowFrame.minY + button.y * scale)
                        // Under another window (e.g. a floating chat window), a normal click would hit that window and
                        // steal focus, so send it straight to Roblox instead.
                        let covered = covers.contains(where: { $0.contains(target) })
                        stats.shakes += 1; print("Shake clicked at \(Int(button.x)), \(Int(button.y))\(covered ? " (direct, under another window)" : "").")
                        castActivity = true; emptyCasts = 0
                        saveDebug(frame.image, "shake\(castCount)_\(Int(button.x))_\(Int(button.y))")
                        await click(at: target, pid: targetPID, direct: covered)
                        if lastShakeClick.map({ hypot($0.x - button.x, $0.y - button.y) > 12 }) ?? true {
                            lastShakeClick = (button.x, button.y, now)
                        }
                        // Ignore frames captured before this click so a fading button isn't clicked twice.
                        lastShakeTime = hostTime()
                    } else if stage == "bite" && untimedCast && !castActivity && now.timeIntervalSince(since) > 3.5 {
                        // An untimed cast may not have thrown at all (often the case right after a catch): shakes
                        // follow a real throw within ~2 s, so nothing (no shake, no reel) after 3.5 s means cast again.
                        print("Nothing after that cast; casting again.")
                        emptyCasts += 1
                        stage = "cast"
                    } else if stage == "bite" && now.timeIntervalSince(since) > 90 {
                        print("No bite in 90 s; casting again.")
                        emptyCasts += 1
                        stage = "cast"
                    }
                    // Many casts in a row with nothing happening (a normal catch costs 1-3): the rod got unequipped or a menu
                    // or popup is in the way. Alternate re-equipping (1) and Escape; if that doesn't help, stop and say so.
                    if stage == "cast", emptyCasts >= emptyLimit {
                        emptyCasts = 0
                        recoveries += 1
                        stats.recoveries += 1
                        if recoveries > 5 {
                            await giveUpOrReconnect("casts keep failing")
                            continue
                        }
                        let rodKey = recoveries % 2 == 1
                        print("Recovery \(recoveries)/5: casts keep failing, pressing \(rodKey ? "1 to re-equip the rod" : "Escape to close any menu").")
                        pressKey(rodKey ? 18 : 53, pid: targetPID)
                        try? await Task.sleep(for: .milliseconds(900))
                    }
                } catch {
                    print("Screen capture error: \(error.localizedDescription)")
                    captureLost = true
                }
            case "settle" where now.timeIntervalSince(since) >= settleWait:
                // Recast as soon as the reel UI is gone; casting retries if the click is swallowed.
                guard let frame = try? reader.latest(), hostTime() - frame.time < 0.2 else { break }
                if observeReel(frame.image).trackVisible {
                    // The minigame is still on: go back to steering instead of casting into it.
                    stage = "reel"
                    lastSeen = now
                } else {
                    stage = "cast"
                }
            default:
                break
            }
        }
        if cast != nil, !replaying, wallNow().timeIntervalSince(lastStatus) >= 600 {
            lastStatus = wallNow()
            let up = Int(wallNow().timeIntervalSince(startedAt))
            print(String(format: "Status: up %dh %02dm, %d fish, %d reels, %d casts, %d shakes, %d recoveries, %d capture restarts, %d restarts, %d reconnects, %.0f MB.",
                         up / 3600, up % 3600 / 60, stats.catches, stats.reels, castCount, stats.shakes, stats.recoveries, stats.captureRestarts, stats.restarts, reconnectCount, residentMegabytes()))
        }
        if let heartbeatPath, wallNow().timeIntervalSince(lastHeartbeat) >= 5 {
            try? stage.write(toFile: heartbeatPath, atomically: true, encoding: .utf8)
            lastHeartbeat = wallNow()
        }
        if stage != shownStage {
            stageSince = wallNow()
            if replaying || debugDir != nil { print(String(format: "  %.3f stage %@ -> %@", hostTime(), shownStage, stage)) }
            recordEvent("stage \(stage)")
            shownStage = stage
        }
        if let clip = clipReader, let clock = replayClock {
            replayClock = clock + 0.010
            if clock > clip.frames.last!.time + 0.5 {
                let ages = frameAges.sorted()
                if !ages.isEmpty { print(String(format: "Reel decisions: %d, frame age median %.0f ms, p95 %.0f ms.", ages.count, ages[ages.count / 2] * 1000, ages[ages.count * 95 / 100] * 1000)) }
                print("Replay finished.")
                return
            }
        } else {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

await run()
