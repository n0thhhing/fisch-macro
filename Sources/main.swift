import AppKit
import CoreGraphics
import ImageIO
import IOKit.pwr_mgt
import ScreenCaptureKit
import Vision
import VideoToolbox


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
        // The Seraphic bar: white crosses at both track ends, a white bar, a taller white fish line.
        func crossFixture(bar: ClosedRange<Int>, fish: Int, crosses: Bool = true) -> CGImage {
            let width = 1710, height = 984
            let region = reelRegion(width, height)
            let (rw, rh) = (Int(region.width), Int(region.height))
            var rgba = Data(repeating: 70, count: width * height * 4)
            func paint(_ xs: ClosedRange<Int>, _ ys: Range<Int>, _ shade: UInt8) {
                for y in ys { for x in xs { let i = ((Int(region.minY) + y) * width + Int(region.minX) + x) * 4; rgba[i] = shade; rgba[i + 1] = shade; rgba[i + 2] = shade } }
            }
            let (top, bottom) = (Int(Double(rh) * 0.2), Int(Double(rh) * 0.8))
            paint(Int(Double(rw) * 0.03)...(rw - 1 - Int(Double(rw) * 0.03)), Int(Double(rh) * 0.45)..<Int(Double(rh) * 0.85), 8) // the black rail
            if crosses {
                let c = Int(Double(rw) * 0.06)
                paint(c...(c + Int(Double(rw) * 0.04)), top..<bottom, 255)
                paint((rw - 1 - c - Int(Double(rw) * 0.04))...(rw - 1 - c), top..<bottom, 255)
            }
            paint(bar, Int(Double(rh) * 0.6)..<Int(Double(rh) * 0.85), 255)
            paint((fish - 2)...(fish + 3), Int(Double(rh) * 0.19)..<Int(Double(rh) * 0.83), 255)
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                           provider: CGDataProvider(data: rgba as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        }
        let railWidth = Int(reelRegion(1710, 984).width)
        let trackStart = Double(railWidth) * 0.06, trackLength = Double(railWidth) * (1 - 0.12) // cross outer edges
        func expected(_ x: Double) -> Double { (x - trackStart) / trackLength }
        let seraph = crossRailReading(crossFixture(bar: 208...579, fish: 395))
        precondition(seraph.map { abs($0.fish - expected(395.5)) < 0.015 && abs($0.bar - expected(393.5)) < 0.015 && abs($0.barWidth - 371.0 / trackLength) < 0.02 } == true)
        precondition(crossRailReading(crossFixture(bar: 208...579, fish: 395, crosses: false)) == nil)   // a rail without crosses is not this bar
        precondition(crossRailReading(crossFixture(bar: 520...(railWidth - 60), fish: 600)) == nil)      // the bar is under the right cross: no length known, no reading
        let underCross = crossRailReading(crossFixture(bar: 520...(railWidth - 60), fish: 600), knownWidth: 0.55)
        precondition(underCross.map { abs($0.barWidth - 0.55) < 0.001 && abs($0.bar - (expected(520) + 0.275)) < 0.01 } == true)
        print("Steering checks passed.")
        return
    }
    // --cross-check <clip>: the general reader against the dedicated Seraphic-bar reader on every reel frame.
    if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--cross-check" {
        guard let clip = ClipReader(path: CommandLine.arguments[2]) else { exit(1) }
        var (both, agree, onlyExact, onlyGeneral, neither, shown, crossMisread) = (0, 0, 0, 0, 0, 0, 0)
        for i in 0..<clip.frames.count where clip.frames[i].stage == "reel" || clip.frames[i].stage == "bite" {
            guard let image = clip.image(i) else { continue }
            let g = observeReelGeneral(image, minBarWidth: 0.035).reading, e = crossRailReading(image, knownWidth: CommandLine.arguments.contains("-w") ? 0.55 : nil)
            switch (g, e) {
            case let (g?, e?):
                both += 1
                if abs(g.bar - e.bar) <= 0.03 && abs(g.fish - e.fish) <= 0.03 && abs(g.barWidth - e.barWidth) <= 0.05 { agree += 1 }
                else if g.fish > 0.95 && e.fish < 0.9 && abs(g.bar - e.bar) <= 0.03 { crossMisread += 1 } // the general reader took the right-hand cross for the fish
                else if shown < 12 { shown += 1; print(String(format: "%d differ: general bar %.3f fish %.3f w %.3f | exact bar %.3f fish %.3f w %.3f", i, g.bar, g.fish, g.barWidth, e.bar, e.fish, e.barWidth)) }
            case (nil, _?): onlyExact += 1; if shown < 12 { shown += 1; print("\(i) only the dedicated reader sees it") }
            case let (g?, nil): onlyGeneral += 1; if CommandLine.arguments.contains("-g"), onlyGeneral <= 14 || onlyGeneral % 40 == 0 { print(String(format: "%d only general: bar %.3f fish %.3f w %.3f", i, g.bar, g.fish, g.barWidth)) }
            default: neither += 1
            }
        }
        print("general reader took the end cross for the fish on \(crossMisread) frames")
        print("frames: both \(both) (agree \(agree)), only dedicated \(onlyExact), only general \(onlyGeneral), neither \(neither)")
        return
    }
    // --obs-clip <clip> <from> <to>: the live reader (with last-reading expectations, like the reel loop) on each frame in the range.
    if CommandLine.arguments.count >= 5, CommandLine.arguments[1] == "--obs-clip" {
        guard let clip = ClipReader(path: CommandLine.arguments[2]), let a = Int(CommandLine.arguments[3]), let b = Int(CommandLine.arguments[4]) else { exit(1) }
        var last: ReelReading?
        var lastTime = 0.0
        var widthMemory: Double?
        for i in a...min(b, clip.frames.count - 1) {
            guard let image = clip.image(i) else { continue }
            let t = clip.frames[i].time
            let age = last == nil ? 0 : t - lastTime
            let o = observeReel(image, expectedBar: age < 0.18 ? last?.bar : nil, expectedWidth: age < 0.35 ? widthMemory : nil,
                                expectedFish: age < 0.5 ? last?.fish : nil, fishAge: age, minBarWidth: 0.035, motionTolerance: 0.04 + min(age, 0.18) * 1.8)
            if let r = o.reading { last = r; lastTime = t; widthMemory = widthMemory.map { 0.9 * $0 + 0.1 * r.barWidth } ?? r.barWidth
                print(String(format: "%d bar %.3f fish %.3f w %.3f", i, r.bar, r.fish, r.barWidth)) }
            else { print("\(i) \(o.trackVisible ? "visible-no-reading" : "none")") }
        }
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
        let span = (ProcessInfo.processInfo.environment["FISCH_EXPORT_RANGE"] ?? "").split(separator: ",").compactMap { Int($0) } // optional "from,to" frame indices
        for index in stride(from: span.count == 2 ? span[0] : 0, to: span.count == 2 ? min(span[1] + 1, clip.frames.count) : clip.frames.count, by: max(1, every)) {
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
        let mp = (ProcessInfo.processInfo.environment["FISCH_MODEL_PHYS"] ?? "").split(separator: ",").compactMap { Double($0) }
        let model = mp.count == 3 ? BarPhysics(push: mp[0], pull: mp[1], drag: mp[2]) : truth // what the controller believes (default: the truth)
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
                    if bar < w / 2 || bar > 1 - w / 2 { bar = min(1 - w / 2, max(w / 2, bar)); speed = -speed * truthRestitution }
                    t += dt
                }
                let fish = fishes[i]
                history.append((ft, bar, fish)); history.removeAll { ft - $0.t > 0.1 }
                let now = ft + 0.012
                let (error, barSpeed, brake, fishSpeed) = predictReel(history: history, sent: sent, now: now, physics: model, barWidth: w)
                let duty = brake ?? reelDuty(error: error, barSpeed: barSpeed, trim: trim, barWidth: w, hover: model.hover, fishSpeed: fishSpeed)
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
    // --check-catch-image <png>...: what the catch-result reader sees (perfect / caught / lost) in a window screenshot.
    if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--check-catch-image" {
        for path in CommandLine.arguments.dropFirst(2) {
            guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
            let reel = CatchScan.scan(image, mode: "reel").0.sorted(), cast = CatchScan.scan(image, mode: "cast")
            print("\(path.split(separator: "/").last ?? "") reel \(reel) cast \(cast.0.sorted()) text \(cast.1.sorted())")
        }
        return
    }
    // --ocr-image <png>...: every text line the recogniser reads, with its position (0-1, origin top-left) — for locating on-screen verdicts.
    if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--ocr-image" {
        for path in CommandLine.arguments.dropFirst(2) {
            guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .fast
            request.usesLanguageCorrection = false
            _ = try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            for o in request.results ?? [] {
                guard let t = o.topCandidates(1).first?.string else { continue }
                print(String(format: "%@ x %.2f y %.2f  %@", path.split(separator: "/").last.map(String.init) ?? "", o.boundingBox.midX, 1 - o.boundingBox.midY, t))
            }
        }
        return
    }
    // --check-pull-image <png>...: where the harpoon PULL! button detector sees a button, if anywhere.
    if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--check-pull-image" {
        for path in CommandLine.arguments.dropFirst(2) {
            guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { print("\(path): unreadable"); continue }
            let t = hostTime()
            let p = pullButton(image)
            print("\((path as NSString).lastPathComponent): \(p.map { "PULL at \(Int($0.x)), \(Int($0.y))" } ?? "none") (\(Int((hostTime() - t) * 1000)) ms)")
        }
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
    if !replaying { startAntiIdle(); installStopSignals() }

    let robloxID = "com.roblox.RobloxPlayer"
    var cast: CGPoint? = replaying ? CGPoint(x: 100, y: 100) : nil
    var targetPID: pid_t = 0
    var terminalInput = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    var idlePrompted = false
    var escWasDown = false
    var markWasDown = false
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
    var widerProbe: (width: Double, agree: Int)?   // a wider bar seen without the width expectation, and in how many probes in a row
    var probeCounter = 0
    var reelDimensions: (Int, Int)?
    var sawCastMeter = false
    var pressTime = 0.0
    var fills: [(value: Double, time: Double)] = []
    var castRetryUntil = Date()
    var windowFrame = CGRect.zero
    var lastShakeTime = 0.0
    // Harpoon gun: PULL! buttons instead of a reel bar. Checked 4x a second until one is seen, then every frame.
    var harpoon = false
    var pullSeenAt = 0.0           // hostTime of the last PULL! seen this catch (0 = none yet)
    var lastPullCheck = Date.distantPast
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
    var landingMax = 0.0 // highest meter value seen after the release (verbose evidence of where the cast landed)
    var meterTracks: [(meter: CastMeter, readings: [(value: Double, time: Double)])] = []
    var meterLock: Int?
    var meterBottom = 0 // where the learned meter ends: a covered meter keeps its bottom, a different meter does not
    var meterHeight = 0 // full meter height in px, learned from locked meters; a hidden top makes the visible bar shorter
    var recentMeterHeights: [Int] = []   // meter heights of the last casts: their median is the rod's real meter, so a glowing ring or a prop that climbs like a meter is not mistaken for it
    var pendingFillTime: Double?
    var meterFrame = 0.0
    var debugReelSaved = 0.0
    var reelCheckTime = 0.0
    var reelFrames = 0
    var reelStartFrames = 0
    var lastFrameTime = 0.0
    var reelHistory: [(t: Double, bar: Double, fish: Double)] = []
    var dutyAccumulator = 0.0
    var blindTick = 0.0
    var reelTrim = 0.0
    var controlsInverted = false   // some reels flip the controls (release moves the bar right): detected when the bar sits stuck away from the fish
    var stuckSince: Double?
    var awaySince: Double?
    var awayHoldoff = 0.0
    var lastZone: (range: ClosedRange<Double>, t: Double)?
    var lastRealFish: Double?
    var wanderStart = 0.0, wanderEnd = 0.0, wanderNext = 0.0, wanderOffset = 0.0
    var reelNeedsReset = true
    var vReel = (frames: 0, inBar: 0, started: 0.0, maxErr: 0.0, out: 0, outSince: 0.0, longest: 0.0, firstMiss: 0.0, missSpeed: 0.0, lastFish: -1.0, lastFishT: 0.0, speeds: [Double](), missT: 0.0, minMargin: 9.0, edge: 0) // verbose per-reel summary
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
        say("Reconnecting (\(reason)): rejoining Fisch...")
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
            let escDown = CGEventSource.keyState(.combinedSessionState, key: 24) && hotkeyModifiersDown() // kVK_ANSI_Equal (=)
            let robloxInFront = bgMode || NSWorkspace.shared.frontmostApplication?.bundleIdentifier == robloxID
            if escDown && !escWasDown && robloxInFront {
                start = true
            }
            escWasDown = escDown
            guard start else {
                try? await Task.sleep(for: .milliseconds(20))
                continue
            }
            idlePrompted = false
            if !replaying { await waitForOtherMacro() }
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
                  let window = gameWindow(windows, pid: roblox.processIdentifier),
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
                clipFolder = folder
                clipStartedAt = Date()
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
            if wander && !restarting { print("Wander is ON (--wander): the bar will now and then drift slightly off the fish.") }
            if noShakes && !restarting { print("Shakes are OFF (--no-shakes): not looking for or pressing SHAKE buttons.") }
        }

        if let point = cast, !replaying {
            let closed = !bgMode && NSWorkspace.shared.frontmostApplication?.processIdentifier != targetPID
            // React to a new press only: the press that started fishing may still be held down.
            let escNow = CGEventSource.keyState(.combinedSessionState, key: 24) && hotkeyModifiersDown() // kVK_ANSI_Equal (=)
            var escape = escNow && !escWasDown
            escWasDown = escNow
            // `-` marks "something looked wrong here": a timestamped event in the clip and a log line, found later by tools/clipindex.py.
            let markNow = CGEventSource.keyState(.combinedSessionState, key: 27) // kVK_ANSI_Minus
            if markNow && !markWasDown { recordEvent("mark"); say("MARK pressed.") }
            markWasDown = markNow
            // `=` during a reel: stop after the reel (a second press stops at once). Anything else stops at once.
            if escape && stage == "reel" && !stopRequested {
                stopRequested = true; stopByKey = true; stopRequestedAt = Date(); escape = false
                print("Stopping after this reel (press = again to stop right now).")
            }
            let typed = !closed && !escape && poll(&terminalInput, 1, 0) > 0 && terminalHasInput()
            if stopRequested, !closed {
                // Reel and cast hold are the only moments a stop costs something; the 90 s cap covers a reel that never ends.
                let safe = stage == "settle" // only between a catch and the next cast: while a cast waits for its bite a fish can take it any second (that lost the streak at a 03:23 stop)
                if (safe || Date().timeIntervalSince(stopRequestedAt) > 90) && stopByKey {
                    stopRequested = false; stopByKey = false; escape = true // the normal stop below: back to waiting for =
                } else if safe || Date().timeIntervalSince(stopRequestedAt) > 90 {
                    if held { if stage == "reel" { reelSpace(false, pid: targetPID) } else { mouse(false, at: point, pid: targetPID) } }
                    held = false
                    frames?.stop()
                    clipWriter?.finish()
                    if let clipWriter { print("Clip saved: \(clipWriter.path) (\(clipWriter.dropped) frames dropped)") }
                    preventSleep(false)
                    print("Fishing stopped (requested, \(safe ? "between reels" : "after the 90 s limit")). \(stats.catches) fish, \(stats.reels) reels, \(stats.shakes) shakes, \(stats.recoveries) recoveries.")
                    exit(0)
                }
            }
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
                if stopByKey { stopRequested = false; stopByKey = false } // a second = (stop now) must not leave the request armed for the next start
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
            say("Screen capture lost; restarting it (\(captureRestarts)/5).")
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
                say("Stalled in \(stage) for \(Int(stalled)) s; restarting (like pressing = twice).")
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

        if verbose && !replaying { catchScan.tick { (try? frames?.latest())?.image }; castScan.tick { (try? frames?.latest())?.image } }
        if !replaying, let writer = clipWriter, let folder = clipFolder, let clipMinutes, -clipStartedAt.timeIntervalSinceNow > clipMinutes * 60,
           stage == "settle" || stage == "cast" {
            writer.finish()
            print("Clip saved: \(writer.path) (\(writer.dropped) frames dropped)")
            clipWriter = ClipWriter(folder: folder)
            clipStartedAt = Date()
            if let clipWriter { print("Recording to \(clipWriter.path)") }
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
                    reelNeedsReset = true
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
                vlog("cast press (reel check: \(observation), settleWait \(String(format: "%.1f", settleWait)))")
                vshot(frame.image, "press")
                mouse(true, at: point, pid: targetPID)
                held = true
                pressTime = hostTime()
                chargeStart = pressTime // a fresh press starts the charge
                if reelEndedHost > 0 { castPressesSinceReel += 1 }
                since = now
                stage = "casting"
            case "casting":
                // The harpoon gun throws on a plain click (no cast meter): let go right away instead of waiting for a meter.
                if harpoon {
                    guard hostTime() - pressTime >= 0.08 else { break }
                    if held { mouse(false, at: point, pid: targetPID) }
                    held = false
                    untimedCast = true
                    since = wallNow()
                    stage = "bite"
                    reelStartFrames = 0
                    castCount += 1
                    castActivity = false
                    break
                }
                // A shake button means the line is already out (the cast went through without a readable meter):
                // stop waiting for a meter and go click it. Checked every 0.25 s; the detector is too slow per frame.
                // A button only counts when the same spot shows it on two checks in a row: textured scenery (a grassy hill) throws
                // up a different false ring every frame, which used to end the cast before it started.
                var shakeConfirmed = false
                // While the button is still held nothing has been thrown, so a "shake" then is scenery (it ended casts at 0.38 s).
                if !noShakes, !held, now.timeIntervalSince(lastShakeCheck) >= 0.25, let frame = try? reader.latest() {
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
                        reelNeedsReset = true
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
                        // Only a meter with the learned bottom (same place on screen) can be a covered one; a meter of another size
                        // (camera or window changed) would be mis-scaled by the old height.
                        guard meterHeight > 0, abs(c.bottom - meterBottom) <= 8, h < meterHeight * 94 / 100, h > meterHeight / 2 else { return c }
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
                    // Once the rod's meter height is known (5+ casts), only a candidate of about that height (within 30%) can be the meter.
                    let trusted: Int? = recentMeterHeights.count >= 5 ? recentMeterHeights.sorted()[recentMeterHeights.count / 2] : nil
                    func plausible(_ i: Int) -> Bool {
                        guard let trusted else { return true }
                        return abs((meterTracks[i].meter.bottom - meterTracks[i].meter.y) - trusted) * 100 <= trusted * 30
                    }
                    var climbing = meterTracks.indices.filter { meterClimbs(meterTracks[$0].readings) }
                    if climbing.contains(where: plausible) { climbing = climbing.filter(plausible) }
                    if let best = climbing.max(by: { rise($0) < rise($1) }),
                       meterLock == nil || (best != meterLock && (rise(best) >= rise(meterLock!) + 0.1 || (!plausible(meterLock!) && plausible(best)))) {
                        meterLock = best
                    }
                }
                if let lock = meterLock, case let track = meterTracks[lock],
                   let fill = track.readings.last?.value, track.readings.last?.time == meterFrame, fills.last?.time != meterFrame {
                    fills = track.readings
                    meterHeight = track.meter.bottom - track.meter.y
                    meterBottom = track.meter.bottom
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
                    // A real meter climbs about 1-2 per second: a jump between readings (an occluded or leftover meter) would
                    // project a top that is far away and release early, so only trust a rate made of plausible steps.
                    let steady = zip(fills.suffix(4), fills.suffix(4).dropFirst()).allSatisfy { $1.time > $0.time && ($1.value - $0.value) / ($1.time - $0.time) <= 3.0 }
                    let smooth = recent.count == 4 && steady && zip(recent, recent.dropFirst()).allSatisfy { $0 < $1 }
                    let rate = smooth ? slope(fills.suffix(4).map { ($0.time, $0.value) }) : 0
                    ready = fill + rate * releaseLag >= castTarget + 0.015 || (!smooth && fill >= castTarget) || falling
                } else if sawCastMeter, fills.count >= 4, let last = fills.last, hostTime() - last.time > 0.1, hostTime() - last.time < 0.9,
                          case let recent = Array(fills.suffix(4)), zip(recent, recent.dropFirst()).allSatisfy({ $0.value < $1.value }),
                          case let rate = slope(recent.map { ($0.time, $0.value) }), rate > 0.3, rate <= 3.0, last.value > 0.4 {
                    // Something covers the meter mid-climb (the bar vanishes): carry on at the speed it was rising.
                    ready = last.value + rate * (hostTime() - last.time + releaseLag) >= castTarget + 0.015
                }
                let waited = wallNow().timeIntervalSince(since)
                // The meter fills in about the same time every cast with a given rod, so once a few visible casts
                // have taught that time, a hidden meter (a bright caught fish shown right over it) is timed by clock.
                let sortedFills = fillTimes.sorted()
                let learned = sortedFills.count >= 2 ? sortedFills[sortedFills.count / 2] : nil
                // Also when the meter was seen climbing and then got covered (a catch popup over it): without this the cast
                // was held until the 'meter lost' timeout and landed long after the top.
                let meterHidden = !sawCastMeter || hostTime() - (fills.last?.time ?? 0) > 0.15
                if meterHidden, let learned, hostTime() - chargeStart >= learned - releaseLag {
                    print(String(format: "Released on learned timing (%.2f s; meter hidden).", learned))
                    untimedCast = true
                } else if !sawCastMeter && learned == nil && waited >= 0.6 && wallNow() < castRetryUntil {
                    // Click likely landed during the catch animation; let go and try again shortly, and wait longer
                    // next time (a long catch card blocks casting for seconds; waiting costs less than another dead press).
                    mouse(false, at: point, pid: targetPID)
                    held = false
                    settleWait = min(3, settleWait + 0.4)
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
                    recentMeterHeights.append(meterHeight); if recentMeterHeights.count > 9 { recentMeterHeights.removeFirst() }
                    vlog(String(format: "cast held %.2f s, released at %.3f (rate %.2f/s, releaseLag %.3f, meterHeight %d)", hostTime() - pressTime, last.value, fills.count >= 4 ? slope(fills.suffix(4).map { ($0.time, $0.value) }) : 0, releaseLag, meterHeight))
                    // Learn how long the meter takes to reach its top, from casts seen from near empty (charge began at
                    // our press). Projected from the meter's own speed, not from when we let go, so the clock can't
                    // drift along with our release decisions.
                    let rate = fills.count >= 4 ? slope(fills.suffix(4).map { ($0.time, $0.value) }) : 0
                    if let first = fills.first, first.value < 0.4, rate > 0.3 {
                        pendingFillTime = last.time - pressTime + max(0, castTarget + 0.015 - last.value) / rate
                    }
                } else {
                    untimedCast = true
                    say("Released on fallback.")
                    if let frame = try? reader.latest() { vshot(frame.image, "fallback") }
                    if !sawCastMeter {
                        print("No cast meter appeared. If the rod did not cast, equip it in Roblox and restart fishing.")
                    }
                }
                mouse(false, at: point, pid: targetPID)
                held = false
                if verbose && !replaying { castScan.begin() }
                releaseHost = ready && !untimedCast ? hostTime() : 0
                releaseFill = fills.last?.value ?? 0
                releaseRate = fills.count >= 4 ? slope(fills.suffix(4).map { ($0.time, $0.value) }) : 0
                landing = []
                landingFrame = 0
                landingMax = 0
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
                        if landingMax > 0 { vlog("evt Landed max \(Int(landingMax * 100))% (released at \(Int(releaseFill * 100))%)"); landingMax = 0 }
                        releaseHost = 0
                    } else if frame.time >= releaseHost, let lock = meterLock,
                              let value = castFills(frame.image).first(where: {
                                  meterTracks[lock].meter.distance(to: $0, scale: frame.image.height) != nil
                              })?.fill {
                        landing.append((frame.time, value))
                        landingMax = max(landingMax, value)
                        let last3 = landing.suffix(3)
                        if last3.count == 3, last3.allSatisfy({ abs($0.value - value) < 0.006 }), let first = last3.first {
                            // Real delay = how far the meter kept moving after we let go, over its speed. (Timing the
                            // freeze overstates it: the freeze is only seen a few frames later.)
                            let rising = releaseRate > 0.3 && value >= releaseFill - 0.02
                            let lag = rising ? max(0, (value - releaseFill) / releaseRate) : first.time - releaseHost
                            say(String(format: "Landed at %d%% (released at %d%%, delay %.0f ms).", Int(value * 100), Int(releaseFill * 100), lag * 1000))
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
                            landingMax = 0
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
                        // The width expectation can lock onto half of a gradient bar (the black music-rod bar reads as two ~0.10 halves, and the
                        // reading flips between them as the prediction moves). Every 3rd frame look again without it; a wider bar that contains
                        // this one, with the same fish, on 2 probes in a row replaces it.
                        probeCounter += 1
                        if let narrow = seen, reelWidth != nil, age < 0.18, probeCounter % 3 == 0 {
                            if let wide = observeReel(frame.image, expectedBar: expectedBar, expectedFish: age < 0.5 ? last?.fish : nil, fishAge: age, minBarWidth: 0.035,
                                                      motionTolerance: 0.04 + min(age, 0.18) * 1.8).reading,
                               wide.barWidth > narrow.barWidth * 1.25, wide.barWidth < 0.30, abs(wide.bar - narrow.bar) < wide.barWidth / 2,
                               abs(wide.fish - narrow.fish) < 0.03 {
                                let agree = widerProbe.map { abs($0.width - wide.barWidth) < 0.02 ? $0.agree + 1 : 1 } ?? 1
                                widerProbe = (wide.barWidth, agree)
                                if agree >= 2 { seen = wide; reelWidth = wide.barWidth; widerProbe = nil; pendingBar = nil }
                            } else { widerProbe = nil }
                        }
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
                    var pull: CGPoint?
                    if stage == "bite", seen == nil, harpoon || now.timeIntervalSince(lastPullCheck) >= 0.25,
                       let frame = latest, frame.time > lastShakeTime, hostTime() - frame.time < 0.2 {
                        lastPullCheck = now
                        pull = pullButton(frame.image)
                    }
                    if let frame = latest, let reading = seen, stage == "reel" || reelStartFrames >= 3 {
                        if frame.time > lastFrameTime {
                            let dt = min(0.05, frame.time - lastFrameTime)
                            lastFrameTime = frame.time
                            // Entering the reel from cast/casting/settle skips the bite stage, so the old reel's state (above all
                            // lastLogicalHold: a stale "held" means the press is never sent) must be cleared here too.
                            if stage != "reel" || reelNeedsReset {
                                reelNeedsReset = false
                                vReel = (0, 0, 0, 0, 0, 0, 0, 0, 0, -1, 0, [], 0, 9, 0)
                                darkSkinBar = nil
                                reelHistory = []; dutyAccumulator = 0; reelTrim = 0
                                sentInputs = [(frame.time, held)]; barLog = []; reelWidth = nil; pendingFish = nil; controlsInverted = false; stuckSince = nil; awaySince = nil; awayHoldoff = 0; lastLogicalHold = held; lastZone = nil; lastRealFish = nil; wanderNext = 0; wanderEnd = 0
                            }
                            let width = Double(frame.image.width) * 0.408
                            let (bar, realFish) = (reading.bar, reading.fish)
                            if let zone = redZone(frame.image) { lastZone = (zone, frame.time) }
                            let zoneNow = lastZone.flatMap { frame.time - $0.t < 0.15 ? $0.range : nil }
                            var fish = dodgeAim(fish: realFish, width: reelWidth ?? reading.barWidth, zone: zoneNow)
                            if wander, zoneNow == nil {
                                let barWide = reelWidth ?? reading.barWidth
                                if wanderNext == 0 { wanderNext = frame.time + Double.random(in: 2.5...5) }
                                if frame.time >= wanderNext, frame.time >= wanderEnd, barWide >= 0.09 {
                                    wanderStart = frame.time
                                    wanderEnd = frame.time + Double.random(in: 0.35...0.7)
                                    wanderOffset = (Bool.random() ? 1 : -1) * Double.random(in: 0.7...1.15) * barWide / 2
                                    wanderNext = wanderEnd + Double.random(in: 3...9)
                                    if debugDir != nil { print(String(format: "  wander %+.3f for %.2f s", wanderOffset, wanderEnd - wanderStart)) }
                                }
                                if frame.time < wanderEnd {
                                    let p = (frame.time - wanderStart) / (wanderEnd - wanderStart)
                                    fish = min(0.97, max(0.03, fish + wanderOffset * sin(Double.pi * p)))
                                }
                            }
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
                            if verbose {
                                if vReel.started == 0 { vReel.started = wallNow().timeIntervalSince1970 }
                                vReel.frames += 1
                                if vReel.lastFish >= 0, frame.time > vReel.lastFishT {
                                    vReel.speeds.append(abs(fish - vReel.lastFish) / (frame.time - vReel.lastFishT))
                                    if vReel.speeds.count > 8 { vReel.speeds.removeFirst() }
                                }
                                (vReel.lastFish, vReel.lastFishT) = (fish, frame.time)
                                // How close the fish got to the bar's edge (margin > 0 = inside): the game's PERFECT CATCH may be stricter than "never left".
                                let margin = (reelWidth ?? reading.barWidth) / 2 - abs(fish - bar)
                                vReel.minMargin = min(vReel.minMargin, margin)
                                if margin >= 0 && margin < 0.04 { vReel.edge += 1 }
                                if abs(fish - bar) <= (reelWidth ?? reading.barWidth) / 2 {
                                    vReel.inBar += 1
                                    vReel.outSince = 0
                                } else {
                                    vReel.out += 1
                                    if vReel.outSince == 0 { vReel.outSince = frame.time }
                                    vReel.longest = max(vReel.longest, frame.time - vReel.outSince)
                                    if vReel.firstMiss == 0 { vReel.firstMiss = wallNow().timeIntervalSince1970 - vReel.started; vReel.missT = frame.time }
                                }
                                vReel.maxErr = max(vReel.maxErr, abs(fish - bar))
                                // The fish speed that matters is the one during the first 0.25 s of the miss (a dash starts from standstill).
                                if vReel.missT > 0, frame.time - vReel.missT <= 0.25, let sp = vReel.speeds.last { vReel.missSpeed = max(vReel.missSpeed, sp) }
                            }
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
                                    say("Bar flying away from the fish; trying \(controlsInverted ? "inverted" : "normal") controls.")
                                }
                            } else { awaySince = nil }
                            if abs(fish - bar) > barWidthNow / 2 + 0.06 && abs(barSpeed) < 0.15 {
                                if stuckSince == nil { stuckSince = hostNow }
                                if hostNow - (stuckSince ?? hostNow) > 0.8 {
                                    controlsInverted.toggle()
                                    stuckSince = hostNow
                                    awayHoldoff = hostNow + 0.7
                                    say("Bar stuck away from the fish; trying \(controlsInverted ? "inverted" : "normal") controls.")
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
                        if verbose && !replaying { catchScan.begin() }
                        if verbose, vReel.frames > 0 {
                            vlog(String(format: "reel summary: %.1f s, %d decisions, fish in bar %d%%, max miss %.2f, bar width %.2f, inverted %@, out %d frames, longest out %.0f ms, first miss at %.1f s, fish speed at miss %.2f, min margin %.3f, edge frames %d",
                                        wallNow().timeIntervalSince1970 - vReel.started, vReel.frames, 100 * vReel.inBar / vReel.frames, vReel.maxErr,
                                        reelWidth ?? 0, controlsInverted ? "yes" : "no", vReel.out, vReel.longest * 1000, vReel.firstMiss, vReel.missSpeed, vReel.minMargin, vReel.edge)
                                 + (crossStats.agree + crossStats.overrides + crossStats.rescues > 0 ? ", exact reader: agreed \(crossStats.agree), corrected \(crossStats.overrides), rescued \(crossStats.rescues)" : ""))
                            crossStats = (0, 0, 0)
                        }
                        vReel = (0, 0, 0, 0, 0, 0, 0, 0, 0, -1, 0, [], 0, 9, 0)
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
                            // Bar hidden for a moment (a boss fish hides the UI for ~0.5 s): hover instead of releasing, because a
                            // release lets the bar fall at 500 px/s and takes ~1 s to win back. Pulse at the rod's hover level, ticked per 17 ms.
                            // Track fully gone: it is most likely the reel ending (the end is confirmed after 0.20 s), and a hover pulse
                            // now would press Space on the ground = a jump. Only pulse for a boss-fish hide that outlasts that.
                            let trackGoneFor = missingTrackFrames > 0 ? reelObservationTime - firstMissingTrack : 0
                            if now.timeIntervalSince(lastSeen) < 1.5 {
                                if (missingTrackFrames == 0 || trackGoneFor > 0.30) && time - blindTick >= 0.017 {
                                    blindTick = time; dutyAccumulator += rodPhysics.hover
                                    shouldHold = dutyAccumulator >= 0.5
                                    if shouldHold { dutyAccumulator -= 1 }
                                }
                            } else { shouldHold = false }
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
                    } else if let pull, let frame = latest {
                        // Harpoon PULL! button: click it. Buttons drift (~200 px/s at 1x) but a click lands ~60 ms after the frame,
                        // well inside the button. shortcut: no drift prediction, add one if clicks start missing.
                        harpoon = true
                        if pullSeenAt == 0 { stats.reels += 1; print("Harpoon PULL! minigame started.") }
                        pullSeenAt = hostTime()
                        let scale = windowFrame.width / Double(frame.image.width)
                        let target = CGPoint(x: windowFrame.minX + pull.x * scale, y: windowFrame.minY + pull.y * scale)
                        let covered = covers.contains(where: { $0.contains(target) })
                        vlog("pull click at \(Int(pull.x)), \(Int(pull.y))\(covered ? " (direct)" : "")")
                        castActivity = true; emptyCasts = 0; recoveries = 0
                        since = wallNow()
                        await click(at: target, pid: targetPID, direct: covered)
                        lastShakeTime = hostTime() // ignore frames from before the click
                    } else if stage == "bite", pullSeenAt > 0, hostTime() - pullSeenAt > 2.0 {
                        // No PULL! for 2 s (they come back within ~0.5 s while the fish is on): the catch is over.
                        pullSeenAt = 0
                        stats.catches += 1; print("Harpoon catch ended; waiting to recast.")
                        since = now
                        castRetryUntil = now + 5
                        reelEndedHost = hostTime()
                        castPressesSinceReel = 0
                        stage = "settle"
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
                        stats.shakes += 1; say("Shake clicked at \(Int(button.x)), \(Int(button.y))\(covered ? " (direct, under another window)" : "").")
                        castActivity = true; emptyCasts = 0
                        saveDebug(frame.image, "shake\(castCount)_\(Int(button.x))_\(Int(button.y))")
                        await click(at: target, pid: targetPID, direct: covered)
                        if lastShakeClick.map({ hypot($0.x - button.x, $0.y - button.y) > 12 }) ?? true {
                            lastShakeClick = (button.x, button.y, now)
                        }
                        // Ignore frames captured before this click so a fading button isn't clicked twice.
                        lastShakeTime = hostTime()
                    } else if stage == "bite" && untimedCast && !castActivity && now.timeIntervalSince(since) > (harpoon ? 15 : 3.5) {
                        // An untimed cast may not have thrown at all (often the case right after a catch): shakes
                        // follow a real throw within ~2 s, so nothing (no shake, no reel) after 3.5 s means cast again.
                        say("Nothing after that cast; casting again.")
                        emptyCasts += 1
                        stage = "cast"
                    } else if stage == "bite" && now.timeIntervalSince(since) > 45 { // bites arrive within ~15 s; a cast that fell short waited 90 s for nothing
                        say("No bite in 45 s; casting again.")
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
                        say("Recovery \(recoveries)/5: casts keep failing, pressing \(rodKey ? "1 to re-equip the rod" : "Escape to close any menu").")
                        func brightness() -> Double? {
                            guard let g = (try? reader.latest()).flatMap({ grayThumbnail($0.image) }) else { return nil }
                            return Double(g.map(Int.init).reduce(0, +)) / Double(g.count)
                        }
                        let before = brightness()
                        pressKey(rodKey ? 18 : 53, pid: targetPID)
                        try? await Task.sleep(for: .milliseconds(900))
                        // Escape opens Roblox's menu when none was open, and its dim overlay stalls everything: close it again.
                        if !rodKey, let before, let after = brightness(), after < before * 0.75 {
                            print("Escape opened the Roblox menu; closing it.")
                            pressKey(53, pid: targetPID)
                            try? await Task.sleep(for: .milliseconds(600))
                        }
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
                    reelNeedsReset = true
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
            vlog("stage \(shownStage) -> \(stage)")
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
