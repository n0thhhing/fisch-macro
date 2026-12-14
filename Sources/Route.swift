import AppKit
import CoreGraphics
import ImageIO
import IOKit.pwr_mgt
import ScreenCaptureKit
import Vision
import VideoToolbox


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
