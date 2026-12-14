import AppKit
import CoreGraphics
import ImageIO
import IOKit.pwr_mgt
import ScreenCaptureKit
import Vision
import VideoToolbox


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
    // Bright scenery (a pale creature in the corner of the reel area) passes for an icon at the strip's very ends, where the real icon
    // rarely is: an icon away from the ends wins over a bigger cluster at an end.
    var best: (centre: Double, mass: Int)?, bestInner: (centre: Double, mass: Int)?
    let edge = Double(w) * 0.08
    var x = 0
    while x < counts.count {
        guard counts[x] >= 3 else { x += 1; continue }
        var end = x, mass = 0
        while end < counts.count, counts[end] >= 3 || (end + 1 < counts.count && counts[end + 1] >= 3) { mass += counts[end]; end += 1 }
        let width = end - x
        if Double(width) >= Double(w) * 0.015, Double(width) <= Double(w) * 0.07 {
            let centre = Double(x + end - 1) / 2
            if mass > best?.mass ?? 0 { best = (centre, mass) }
            if centre > edge, centre < Double(w) - edge, mass > bestInner?.mass ?? 0 { bestInner = (centre, mass) }
        }
        x = end + 1
    }
    return (bestInner ?? best)?.centre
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
nonisolated(unsafe) var fishCarryRun = 0 // consecutive readings that reused the last fish position because a swoosh effect hid the fish line
nonisolated(unsafe) var blockFallbackRun = 0 // consecutive readings that came from the last-resort black-block search (capped, so a false block cannot keep a reel alive)

/// Counters for the second reader (see crossRailReading); printed with the reel summary in --verbose.
nonisolated(unsafe) var crossStats = (agree: 0, overrides: 0, rescues: 0)

/// Reads a reel frame with the general reader and, when the frame shows the Seraphic rod's very specific bar, with a dedicated second reader
/// too. Where the two disagree the dedicated one wins (it measures the exact art, not heuristics); where the general reader loses the bar,
/// the dedicated one still reads it.
func observeReel(_ image: CGImage, expectedBar: Double? = nil, expectedWidth: Double? = nil,
                 expectedFish: Double? = nil, fishAge: Double = 0, minBarWidth: Double = 0, motionTolerance: Double = 0.07) -> ReelObservation {
    let general = observeReelGeneral(image, expectedBar: expectedBar, expectedWidth: expectedWidth, expectedFish: expectedFish, fishAge: fishAge,
                                     minBarWidth: minBarWidth, motionTolerance: motionTolerance)
    if let star = starRailReading(image) { return .reading(star) }
    guard let exact = crossRailReading(image, knownWidth: expectedWidth) else { return general }
    if let g = general.reading {
        if abs(g.bar - exact.bar) > 0.04 || abs(g.fish - exact.fish) > 0.04 || abs(g.barWidth - exact.barWidth) > 0.06 {
            crossStats.overrides += 1
            return .reading(exact)
        }
        crossStats.agree += 1
        return general
    }
    crossStats.rescues += 1
    return .reading(exact)
}

/// The Seraphic rod's bar: a black rail with a white cross at each end (the crosses are the track ends), a white rounded bar about half the
/// track long, and a thin white fish line standing taller than the bar (a black starburst is drawn over it). Everything is measured from
/// columns of near-white pixels: crosses and fish line are tall columns, the bar is a medium one. Returns nil unless the frame matches this art
/// exactly (both crosses, symmetric, one fish line, a bar of plausible length), so other rods fall through to the general reader.
func crossRailReading(_ image: CGImage, knownWidth: Double? = nil) -> ReelReading? {
    let region = reelRegion(image.width, image.height)
    guard let crop = image.cropping(to: region) else { return nil }
    let (w, h) = (crop.width, crop.height)
    guard w >= 300, h >= 60 else { return nil }
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
        guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    guard drawn else { return nil }
    var white = [Int](repeating: 0, count: w)   // near-white pixels per column
    var upper = [Int](repeating: 0, count: w)   // the same, only in the band above the bar, where just crosses, the fish line and scenery poles are white
    let (bandTop, bandBottom) = (Int(Double(h) * 0.505), Int(Double(h) * 0.585))
    for y in 0..<h {
        let row = y * w * 4
        for x in 0..<w where min(pixels[row + x * 4], pixels[row + x * 4 + 1], pixels[row + x * 4 + 2]) >= 225 {
            white[x] += 1
            if y >= bandTop && y < bandBottom { upper[x] += 1 }
        }
    }
    func runs(_ range: Range<Int>, atLeast: Int, atMost: Int = Int.max, gap: Int = 2) -> [ClosedRange<Int>] {
        var out: [ClosedRange<Int>] = [], start: Int?, last = 0
        for x in range {
            if white[x] >= atLeast && white[x] <= atMost {
                if start == nil { start = x }
                last = x
            } else if let s = start, x - last > gap { out.append(s...last); start = nil }
        }
        if let s = start { out.append(s...last) }
        return out
    }
    let baseline = white.sorted()[w / 2]
    let crossColumn = Int(Double(h) * 0.22), fishMin = Int(Double(h) * 0.52), crossCore = Int(Double(h) * 0.45)
    // Each cross: its tall core (columns standing at least 45% of the strip) in the outer fifth, then outward over its thin tips to the outer edge.
    // The bar can touch the inner side of a cross, so only the outward side is measured: that edge is the end of the track.
    func outerEdge(zone: Range<Int>, outward: Int) -> Int? {
        let core = zone.filter { white[$0] >= crossCore }
        guard let first = core.first, let last = core.last, last - first <= Int(Double(w) * 0.06) else { return nil }
        var x = outward < 0 ? first : last
        let tip = baseline + 10   // the tips thin out to the strip's own white level (rail outline, text), so measure above that
        while x + outward >= 0, x + outward < w, white[x + outward] >= tip { x += outward }
        return x
    }
    guard let leftEdge = outerEdge(zone: 0..<Int(Double(w) * 0.17), outward: -1),
          let rightEdge = outerEdge(zone: Int(Double(w) * 0.83)..<w, outward: 1) else { return nil }
    let start = leftEdge, end = rightEdge, span = Double(end - start)
    guard span >= Double(w) * 0.75, span <= Double(w) * 0.97, abs(Double(start) - Double(w - 1 - end)) <= Double(w) * 0.03 else { return nil }
    let margin = Int(Double(w) * 0.075)   // the cross arms reach about 0.06 of the strip inward
    let inner = (start + margin)..<(end - margin)
    // The fish line: a narrow run (about 6 px) of columns white all the way through the band above the bar. A 1 px white pole in the scenery is
    // white there too but never that wide, and the bar cannot hide the line since it is not in the band.
    let bandFull = Int(Double(bandBottom - bandTop) * 0.8)
    var fishRuns: [ClosedRange<Int>] = []
    var runStart: Int?
    for x in inner.lowerBound...inner.upperBound {
        let on = x < inner.upperBound && upper[x] >= bandFull
        if on { if runStart == nil { runStart = x } }
        else if let r = runStart { if x - r >= max(4, w / 200) && x - r <= Int(Double(w) * 0.03) { fishRuns.append(r...(x - 1)) }; runStart = nil }
    }
    guard fishRuns.count == 1, let fish = fishRuns.first else { return nil }
    let barColumns = inner.filter { white[$0] >= Int(Double(h) * 0.2) && white[$0] < fishMin }
    guard let first = barColumns.first, let last = barColumns.last else { return nil }
    var (barLeft, barRight) = (Double(first), Double(last))
    // At either end of the track the bar slides under a cross and only part of it shows: its length is then unreliable, so place it from the
    // visible edge with the length already known from earlier frames (without one, no reading).
    let clippedLeft = first <= inner.lowerBound + 1, clippedRight = last >= inner.upperBound - 2
    if clippedLeft != clippedRight || (clippedLeft && clippedRight) {
        guard !(clippedLeft && clippedRight), let known = knownWidth, known >= 0.3, known <= 0.8 else { return nil }
        if clippedRight { barRight = barLeft + known * span } else { barLeft = barRight - known * span }
    } else {
        guard barRight - barLeft >= span * 0.3, barRight - barLeft <= span * 0.8 else { return nil }
        if let known = knownWidth, abs((barRight - barLeft) / span - known) > 0.06 { return nil }
    }
    func position(_ x: Double) -> Double { (x - Double(start)) / span }
    return (position(Double(fish.lowerBound + fish.upperBound) / 2), position((barLeft + barRight) / 2), (barRight - barLeft) / span)
}

/// The star rod's track: a row of pale pink stars, a dark box for the bar (dark red, or black when the fish is in it; white outline) and a
/// thin white fish line standing taller than the box. Measured from pixel colours: the box is the one dark run (70..200 px of 786) across the
/// stars' middle rows, the fish is the one 3..12 px wide column of near-white pixels at least 42% of the strip tall. Returns nil unless the
/// frame is mostly pale stars (so other rods fall through to the other readers).
func starRailReading(_ image: CGImage) -> ReelReading? {
    let region = reelRegion(image.width, image.height)
    guard let crop = image.cropping(to: region) else { return nil }
    let (w, h) = (crop.width, crop.height)
    guard w >= 300, h >= 60 else { return nil }
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
        guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    guard drawn else { return nil }
    let (y0, y1) = (Int(Double(h) * 0.60), Int(Double(h) * 0.76))
    var white = [Int](repeating: 0, count: w), dark = [Int](repeating: 0, count: w)
    var pink = 0
    for y in 0..<h {
        let row = y * w * 4
        for x in 0..<w {
            let (r, g, b) = (Int(pixels[row + x * 4]), Int(pixels[row + x * 4 + 1]), Int(pixels[row + x * 4 + 2]))
            let (lo, hi) = (min(r, g, b), max(r, g, b))
            if lo >= 215 && hi - lo <= 14 { white[x] += 1 }
            if y >= y0 && y < y1 && hi < 175 { dark[x] += 1 }
            if r >= 200 && g >= 165 && g <= 230 && b >= 150 && b <= 220 && r - b >= 15 { pink += 1 }
        }
    }
    guard Double(pink) >= Double(w * h) * 0.10 else { return nil }
    let (lo, hi) = (Int(Double(w) * 0.05), Int(Double(w) * 0.95))
    var fish: [ClosedRange<Int>] = []
    var start: Int?
    for x in lo...hi {
        let on = x < hi && white[x] >= Int(Double(h) * 0.42)
        if on { if start == nil { start = x } }
        else if let s = start { if x - s >= 3 && x - s <= 12 { fish.append(s...(x - 1)) }; start = nil }
    }
    guard fish.count == 1, let line = fish.first else { return nil }
    let need = Int(Double(y1 - y0) * 0.8)
    var boxes: [ClosedRange<Int>] = []
    var (s, last, gap): (Int?, Int, Int) = (nil, 0, 0)
    for x in lo..<hi {
        if dark[x] >= need { if s == nil { s = x }; last = x; gap = 0 }
        else if let b = s { gap += 1; if gap > 10 { boxes.append(b...last); s = nil } }
    }
    if let b = s { boxes.append(b...last) }
    boxes = boxes.filter { Double($0.count) >= Double(w) * 0.07 && Double($0.count) <= Double(w) * 0.2 }
    guard boxes.count == 1, let box = boxes.first else { return nil }
    let (trackStart, span) = (Double(lo), Double(hi - lo))
    return ((Double(line.lowerBound + line.upperBound) / 2 - trackStart) / span,
            (Double(box.lowerBound + box.upperBound) / 2 - trackStart) / span, Double(box.count) / span)
}

func observeReelGeneral(_ image: CGImage, expectedBar: Double? = nil, expectedWidth: Double? = nil,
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
                // Dark rail on pale sand: its drop shadow sits between the rail and the scene, so compare the rail core
                // with both far sides instead.
                || (max(brightness(x, y - dy(8)), middle, brightness(x, y + dy(8))) < 80
                    && min(brightness(x, y - margin), brightness(x, y + margin)) >= middle + 70)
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
                && !whiteAt(x - dy(10), row - dy(26)) && !whiteAt(x + dy(10), row - dy(26)) && !whiteAt(x - dy(10), row + dy(26)) && !whiteAt(x + dy(10), row + dy(26))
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
    // The bar itself turns saturated blue (and narrower) for a while; that colour passes for a power-up symbol, and the "boxes" it makes hide
    // the bar's own edges. A box that overlaps a long, solid pure-blue stretch (the fish line and arrow only interrupt it briefly) is the bar.
    func blueBarStretches(_ rows: [[UInt8]]) -> [Range<Int>] {
        let n = rows.first.map { $0.count / 4 } ?? 0
        let blueCols = (0..<n).map { x in rows.filter { p in let (r, g, b) = (Int(p[x * 4]), Int(p[x * 4 + 1]), Int(p[x * 4 + 2])); return b >= 200 && b - max(r, g) >= 80 }.count >= rows.count - 1 }
        var out: [Range<Int>] = [], x = 0
        while x < n {
            guard blueCols[x] else { x += 1; continue }
            var end = x, gap = 0
            while end < n, gap <= 14 { if blueCols[end] { gap = 0 } else { gap += 1 }; end += 1 }
            end -= gap
            if end - x >= max(30, n / 20) { out.append(x..<end) }
            x = end + 1
        }
        return out
    }
    let blueStretches = blueBarStretches(rowPixels)
    let boxes = powerUpBoxes(rowPixels).filter { box in !blueStretches.contains { $0.overlaps(box) } }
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
    // The rail's own warmth (red minus blue): a brown inactive bar over warm scenery (sand) is no warmer than the scenery, but it is
    // clearly warmer than the grey rail it sits on.
    let railWarmth: Int = {
        let levels = ((left + probe)..<(right - probe)).map { x -> Int in let i = y * bytesPerRow + x * 4; return Int(pixels[i]) - Int(pixels[i + 2]) }.sorted()
        return levels[levels.count / 4]
    }()
    var bars: [(bar: Double, width: Double, score: Double)] = []
    for start in starts {
        for end in ends where end - start >= max(dy(15), Int(width * minBarWidth)) && Double(end - start) <= width * 0.94 {
            func isBar(_ x: Int) -> Bool {
                // Arrows cut through the middle rows, while the bar reaches the outer rows.
                let inside = rows.map { brightness(x, $0) }.sorted()[3]
                let outside = max(brightness(x, y - margin), brightness(x, y + margin))
                if inside >= 65 && (inside > outside + 15 || inside >= 150 || inside >= railLevel + 35) { return true }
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
                if rows.filter({ row in
                    let i = row * bytesPerRow + x * 4
                    return (54...145).contains(brightness(x, row)) && warmth(row) >= railWarmth + 18 && Int(pixels[i]) - Int(pixels[i + 1]) >= 15
                }).count >= 3 { return true }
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
                && !whiteNear(0, y - dy(38)) && !whiteNear(0, y + dy(38))
                // Beside the line, above and below where the note glyph can sit next to it (the glyph is short; wide white things are not).
                && !whiteNear(-dy(10), y - dy(26)) && !whiteNear(dy(10), y - dy(26)) && !whiteNear(-dy(10), y + dy(26)) && !whiteNear(dy(10), y + dy(26))
        }
        let lines = whites.splitIntoRuns().filter { $0.count >= 2 && $0.count <= dy(12) }
        let hint = expectedFish ?? 0.5
        if let line = lines.min(by: { abs(position($0[$0.count / 2]) - hint) < abs(position($1[$1.count / 2]) - hint) }),
           lines.count == 1 || expectedFish != nil {
            let railLevel = (left..<right).map { brightness($0, y) }.sorted()
            let rail = railLevel[railLevel.count / 2]
            // The gradient fades from pale to black (passing through the rail's own level), so a column is "in the bar" when it
            // is clearly paler or near-black.
            // On a dark rail the fade takes long to get below 11, so anything clearly under the rail's own level counts too.
            let darkBelow = max(11, min(rail - 4, 24))
            func darkColumn(_ x: Int) -> Bool { rows.filter { brightness(x, $0) < darkBelow || brightness(x, $0) > rail + 25 }.count >= 4 }
            // Outline: a pale 1-3 px edge with rail-dark ground just outside it, on most rows (the fish line is white and
            // far wider, so skip it).
            func outlineAt(_ x: Int) -> Bool {
                guard x - probe * 2 >= 0 else { return false }
                return rows.filter { brightness(x, $0) >= max(40, rail + 10) && brightness(x, $0) < 225 && brightness(x - probe * 2, $0) < 30 }.count >= 4
            }
            var lefts = (max(probe * 2, left - 1)..<(right - probe * 2)).filter { x in outlineAt(x) && !((line.first! - 3)...(line.last! + 3)).contains(x) }
            // Black bar on a grey rail (music rod over pale ground): the bar fades from the rail's own level at its left end to
            // black, but its right end is a sharp step. Find that step and measure leftwards to where the fade meets the rail.
            func edgeScan() -> (centre: Double, span: Double)? {
                let lineZone = (line.first! - 3)...(line.last! + 3)
                let ends = (max(probe * 4, left)..<(right - probe * 2)).filter { x in
                    rows.filter { brightness(x - probe, $0) <= 14 && brightness(x + probe, $0) + 6 >= rail && brightness(x + probe, $0) <= max(rail + 30, 160) }.count >= 4
                        && !lineZone.contains(x)
                }
                // Scenery (a boat's poles, rails) throws up steps too: judge every candidate end by whether a whole bar sits left of it.
                var found: [(centre: Double, span: Double, black: Int, scanned: Double)] = []
                for run in ends.splitIntoRuns() {
                    let r = run[run.count / 2]
                    var x = r, lastDim = r
                    while x > left - 2 {
                        if rows.filter({ brightness(x, $0) < rail - 4 }).count >= 4 || lineZone.contains(x) { lastDim = x }
                        else if lastDim - x > dy(30) { break }
                        x -= 1
                    }
                    let scanned = Double(r - lastDim) / width
                    let span = expectedWidth ?? scanned
                    // The bar's fade ends in solid black: a third of it must be black (the fish line and note glyph aside).
                    let black = (lastDim...r).filter { c in !lineZone.contains(c) && rows.filter { brightness(c, $0) <= 14 }.count >= 4 }.count
                    guard (0.07...0.25).contains(scanned), span >= 0.07, span <= 0.4, black * 100 >= (r - lastDim) * 35 else { continue }
                    let centre = position(r) - span / 2
                    guard expectedBar.map({ abs(centre - $0) <= motionTolerance }) ?? true else { continue }
                    found.append((centre, span, black * 1000 / max(1, r - lastDim), scanned))
                }
                let hint = expectedBar ?? darkSkinBar
                guard let best = found.min(by: { a, b in
                    if let hint { return abs(a.centre - hint) < abs(b.centre - hint) }
                    return a.black > b.black
                }) else { return nil }
                if expectedWidth == nil { darkSkinSpan = best.scanned }
                return (best.centre, best.span)
            }
            // Tried first only when no pale outline was found; otherwise after the outline candidates fail (scenery edges can
            // pass for outlines).
            let edgeBar = lefts.isEmpty ? edgeScan() : nil
            // Dim state (fish outside): no pale outline, just a near-black block against the rail's own level.
            // After a dropout the caller has no expectation any more: fall back on the last bar this rod showed.
            if lefts.isEmpty, edgeBar == nil, let expectedWidth = expectedWidth ?? darkSkinSpan, let expectedBar = expectedBar ?? darkSkinBar {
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
            if lefts.isEmpty, edgeBar == nil, line.first! - 8 > left, !darkColumn(line.first! - 8), !darkColumn(line.first! - 12),
               [dy(5), dy(9), dy(15), dy(40)].contains(where: { off in line.last! + off < right && (darkColumn(line.last! + off)
                   || rows.filter { brightness(line.last! + off, $0) > rail + 12 }.count >= 3) }) {
                lefts = [line.first!]
            }
            var bestBar = edgeBar
            // Last resort (black bar on a dark rail leaves nothing else to see): the white note glyph sits at the bar's centre.
            if lefts.isEmpty, bestBar == nil {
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
            if bestBar == nil, !lefts.isEmpty { bestBar = edgeScan() }
            // Last fallback for the black bar: its body is near-black on the rail's grey, with a sharp right end; the white note
            // glyph and the fish line cut it up but sit inside or against it. Take the one black block of about the known width (nearest
            // the expectation) and place the bar by that right end, since the left end fades into the rail.
            var usedFallback = false
            if bestBar == nil, expectedBar != nil, blockFallbackRun < 30 {
                let span = expectedWidth ?? darkSkinSpan ?? 0.147
                func blackish(_ x: Int) -> Bool { rows.filter { brightness(x, $0) <= 22 && brightness(x, $0) + 8 < rail }.count >= 4 }
                func whiteish(_ x: Int) -> Bool { rows.filter { brightness(x, $0) >= 200 }.count >= 2 }
                var blocks: [(left: Int, right: Int)] = []
                var start: Int?, lastBlack = 0
                for x in (left + probe)..<(right - probe) {
                    if blackish(x) { if start == nil { start = x }; lastBlack = x }
                    else if let st = start, x - lastBlack > 1 { blocks.append((st, lastBlack)); start = nil }
                }
                if let st = start { blocks.append((st, lastBlack)) }
                // The note glyph (or the fish line) splits the body: join blocks whose gap holds white and is no wider than a glyph.
                var joined: [(left: Int, right: Int)] = []
                for b in blocks {
                    if let prev = joined.last, b.left - prev.right <= dy(30), (prev.right...b.left).contains(where: whiteish) { joined[joined.count - 1].right = b.right }
                    else { joined.append(b) }
                }
                blocks = joined
                let hint = expectedBar ?? darkSkinBar
                let usable = blocks.filter { b in
                    let len = Double(b.right - b.left) / width
                    guard len >= span * 0.45, len <= span * 1.15 else { return false }
                    let centre = position(b.right) - span / 2
                    // A real bar ends sharply onto the rail's own level.
                    let beyond = min(right - probe - 1, b.right + dy(6))
                    return hint.map { abs(centre - $0) <= max(motionTolerance, 0.1) } ?? true
                        && rows.filter { brightness(beyond, $0) + 6 >= rail && brightness(beyond, $0) <= rail + 60 }.count >= 4
                }
                if usable.count == 1 || (hint != nil && !usable.isEmpty) {
                    let pick = usable.min { abs(position($0.right) - span / 2 - (hint ?? 0.5)) < abs(position($1.right) - span / 2 - (hint ?? 0.5)) }!
                    bestBar = (position(pick.right) - span / 2, span); usedFallback = true
                }
            }
            blockFallbackRun = usedFallback ? blockFallbackRun + 1 : 0
            if let bestBar {
                darkSkinBar = bestBar.centre
                return .reading((position(line[line.count / 2]), bestBar.centre, bestBar.span))
            }
        }
    }
    guard let bar = bars.max(by: { $0.score < $1.score }),
          !bars.contains(where: { abs($0.bar - bar.bar) > 0.045 && $0.score >= bar.score - 0.5 }) else { return trackFromLine ? .absent : .visible }

    let strip = CGRect(x: region.minX, y: region.minY + CGFloat(y - dy(20)), width: region.width, height: CGFloat(rail * 2))
    var icon = fishIcon(image, strip: strip).map { Int($0.rounded()) }.flatMap { x in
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
    // Bright scenery in the corner of the reel area passes for the icon, and once the fish is "there" a real marker elsewhere is
    // rejected for disagreeing with it. An icon at the very end of the track loses to a marker that is not beside it.
    if let at = icon, min(at - left, right - at) < Int(Double(right - left) * 0.05), !markerCentres.isEmpty,
       markerCentres.allSatisfy({ abs($0 - at) > dy(11) }) { icon = nil }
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
    } else if let expectedFish, fishAge < 0.5, fishCarryRun < 30 {
        // A swoosh effect can cover the fish line for ~0.5 s while the bar is plain to see: keep the fish where it was (it barely
        // moves meanwhile) rather than go blind. Capped, so a lost fish still ends the reel.
        fishCarryRun += 1
        return .reading((expectedFish, bar.bar, bar.width))
    } else {
        return .visible
    }
    fishCarryRun = 0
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
