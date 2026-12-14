import AppKit
import CoreGraphics
import ImageIO
import IOKit.pwr_mgt
import ScreenCaptureKit
import Vision
import VideoToolbox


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
nonisolated(unsafe) var clipFolder: String?
nonisolated(unsafe) var clipStartedAt = Date()
// FISCH_CLIP_MINUTES=N: close the clip and start a new one every N minutes (at a quiet moment), so a long unattended run produces
// finished, individually analysable clips instead of one that grows without end.
let clipMinutes = Double(ProcessInfo.processInfo.environment["FISCH_CLIP_MINUTES"] ?? "")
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
// Roblox owns more than one layer-0 window: macOS adds a small "window sharing" indicator while it is being captured, and it can be listed
// before the game. Taking the first one made the macro capture the 66x20 indicator (no meter ever seen), so take the largest.
func gameWindow(_ windows: [[String: Any]], pid: pid_t) -> [String: Any]? {
    func area(_ w: [String: Any]) -> CGFloat {
        guard let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b as CFDictionary) else { return 0 }
        return r.width * r.height
    }
    return windows.filter { $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0 }
        .max(by: { area($0) < area($1) })
}

func robloxWindow() -> (pid: pid_t, id: CGWindowID, frame: CGRect)? {
    guard let roblox = NSRunningApplication.runningApplications(withBundleIdentifier: "com.roblox.RobloxPlayer").first,
          let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
          let window = gameWindow(windows, pid: roblox.processIdentifier),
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
